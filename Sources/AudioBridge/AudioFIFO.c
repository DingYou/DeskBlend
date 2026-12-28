#include "AudioBridge.h"
#include <math.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

enum { Capacity = 9600, PacketFrames = 480 };

struct DBAudioFIFO {
    _Atomic uint64_t write;
    _Atomic uint64_t read;
    _Atomic uint64_t dropped;
    _Atomic bool trackSilence;
    unsigned channels;
    uint8_t silent[Capacity];
    int16_t samples[];
};

DBAudioFIFORef DBAudioFIFOCreate(unsigned channels) {
    if (channels != 1 && channels != 2) return NULL;
    DBAudioFIFORef f = calloc(1, sizeof(*f) + Capacity * channels * sizeof(int16_t));
    if (f) f->channels = channels;
    return f;
}

void DBAudioFIFOFree(DBAudioFIFORef f) {
    free(f);
}

void DBAudioFIFOTrackSilence(DBAudioFIFORef f, bool enabled) {
    atomic_store_explicit(&f->trackSilence, enabled, memory_order_release);
}

unsigned DBAudioFIFOAvailable(DBAudioFIFORef f) {
    uint64_t read = atomic_load_explicit(&f->read, memory_order_relaxed);
    return (unsigned)(atomic_load_explicit(&f->write, memory_order_acquire) - read);
}

uint64_t DBAudioFIFODropped(DBAudioFIFORef f) {
    return atomic_load_explicit(&f->dropped, memory_order_relaxed);
}

bool DBAudioFIFOWrite(DBAudioFIFORef f, const int16_t *source, unsigned frames) {
    uint64_t write = atomic_load_explicit(&f->write, memory_order_relaxed);
    uint64_t used = write - atomic_load_explicit(&f->read, memory_order_acquire);
    if (frames > Capacity - used) {
        atomic_fetch_add_explicit(&f->dropped, frames, memory_order_relaxed);
        return false;
    }
    if (atomic_load_explicit(&f->trackSilence, memory_order_acquire)) {
        for (unsigned i = 0; i < frames; i++) {
            unsigned offset = (unsigned)((write + i) % Capacity);
            f->silent[offset] = 1;
            for (unsigned channel = 0; channel < f->channels; channel++) {
                if (source[i * f->channels + channel] != 0) f->silent[offset] = 0;
            }
        }
    }
    unsigned offset = write % Capacity;
    unsigned first = frames < Capacity - offset ? frames : Capacity - offset;
    size_t bytes = sizeof(int16_t) * f->channels;
    memcpy(f->samples + offset * f->channels, source, first * bytes);
    if (frames > first) memcpy(f->samples, source + first * f->channels, (frames - first) * bytes);
    atomic_store_explicit(&f->write, write + frames, memory_order_release);
    return true;
}

bool DBAudioFIFORead(DBAudioFIFORef f, int16_t *dest, unsigned frames) {
    if (DBAudioFIFOAvailable(f) < frames) return false;
    uint64_t read = atomic_load_explicit(&f->read, memory_order_relaxed);
    unsigned offset = read % Capacity;
    unsigned first = frames < Capacity - offset ? frames : Capacity - offset;
    size_t bytes = sizeof(int16_t) * f->channels;
    memcpy(dest, f->samples + offset * f->channels, first * bytes);
    if (frames > first) memcpy(dest + first * f->channels, f->samples, (frames - first) * bytes);
    atomic_store_explicit(&f->read, read + frames, memory_order_release);
    return true;
}

bool DBAudioFIFOPacketSilent(DBAudioFIFORef f) {
    if (!atomic_load_explicit(&f->trackSilence, memory_order_acquire)) return false;
    if (DBAudioFIFOAvailable(f) < PacketFrames) return false;
    uint64_t read = atomic_load_explicit(&f->read, memory_order_relaxed);
    unsigned offset = read % Capacity;
    unsigned first = PacketFrames < Capacity - offset ? PacketFrames : Capacity - offset;
    return !memchr(f->silent + offset, 0, first) && !memchr(f->silent, 0, PacketFrames - first);
}

bool DBAudioFIFOConsumeSilentPacket(DBAudioFIFORef f) {
    if (!DBAudioFIFOPacketSilent(f)) return false;
    uint64_t read = atomic_load_explicit(&f->read, memory_order_relaxed);
    atomic_store_explicit(&f->read, read + PacketFrames, memory_order_release);
    return true;
}

void DBAudioFIFOTrim(DBAudioFIFORef f, unsigned maxFrames, unsigned keepFrames) {
    unsigned available = DBAudioFIFOAvailable(f);
    if (available <= maxFrames || keepFrames > maxFrames) return;
    unsigned stale = available - keepFrames;
    atomic_fetch_add_explicit(&f->read, stale, memory_order_release);
    atomic_fetch_add_explicit(&f->dropped, stale, memory_order_relaxed);
}
struct DBAudioConverter {
    DBAudioFIFORef fifo;
    double rate;
    double phase;
    double level;
    float previous[2];
    float next[2];
    int16_t chunk[480 * 2];
    unsigned offset;
    bool started;
};

DBAudioConverterRef DBAudioConverterCreate(DBAudioFIFORef f, double rate) {
    if (!isfinite(rate) || rate < 8000 || rate > 384000) return NULL;
    DBAudioConverterRef c = calloc(1, sizeof(*c));
    if (c) {
        c->rate = rate;
        c->fifo = f;
        c->offset = 480;
    }
    return c;
}

void DBAudioConverterFree(DBAudioConverterRef c) {
    free(c);
}

static inline float limit(float sample) {
    return isfinite(sample) ? fminf(1.f, fmaxf(-1.f, sample)) : 0;
}

static inline float blend(float a, float b, double fraction) {
    return a + (b - a) * (float)fraction;
}

void DBAudioEncode(DBAudioConverterRef c, const float *left, const float *right,
                   unsigned stride, unsigned frames) {
    unsigned channels = c->fifo->channels, used = 0;
    double step = c->rate / 48000.;
    for (unsigned i = 0; i < frames; i++) {
        float samples[2] = { limit(left[i * stride]), limit(right[i * stride]) };
        if (channels == 1) samples[0] = (samples[0] + samples[1]) * .5f;
        if (!c->started) {
            memcpy(c->previous, samples, sizeof(samples));
            c->started = true;
        }
        while (c->phase < 1) {
            for (unsigned ch = 0; ch < channels; ch++) {
                float sample = blend(c->previous[ch], samples[ch], c->phase);
                c->chunk[used * channels + ch] = (int16_t)lrintf(sample * 32767.f);
            }
            if (++used == 480) {
                DBAudioFIFOWrite(c->fifo, c->chunk, used);
                used = 0;
            }
            c->phase += step;
        }
        c->phase -= 1;
        memcpy(c->previous, samples, sizeof(samples));
    }
    if (used) DBAudioFIFOWrite(c->fifo, c->chunk, used);
}

static bool nextFrame(DBAudioConverterRef c, float sample[2]) {
    if (c->offset == 480) {
        if (!DBAudioFIFORead(c->fifo, c->chunk, 480)) return false;
        c->offset = 0;
    }
    unsigned channels = c->fifo->channels;
    int16_t *frame = c->chunk + (c->offset++) * channels;
    sample[0] = (float)frame[0] / 32768.f;
    sample[1] = (float)frame[channels - 1] / 32768.f;
    return true;
}

void DBAudioRender(DBAudioConverterRef c, float *data, unsigned channels, unsigned frames,
                   float gain, bool mix) {
    if (!mix) memset(data, 0, frames * channels * sizeof(float));
    // A typical 512-frame device callback consumes more than one packet.
    // Reserve the next callback plus scheduling and network jitter.
    unsigned callback = (unsigned)ceil(frames * 48000. / c->rate);
    unsigned reserve = callback + 480 > 4 * 480 ? callback + 480 : 4 * 480;
    DBAudioFIFOTrim(c->fifo, reserve + 4 * 480, reserve);
    if (!c->started) {
        if (DBAudioFIFOAvailable(c->fifo) < reserve) return;
        if (!nextFrame(c, c->previous) || !nextFrame(c, c->next)) return;
        c->phase = 0;
        c->level = reserve;
        c->started = true;
    }
    // The two devices have independent clocks. Follow only sustained changes
    // in occupancy. Ignore one packet of ordinary jitter in either direction.
    double level = DBAudioFIFOAvailable(c->fifo) + 480 - c->offset;
    c->level += (level - c->level) * fmin(1., frames / c->rate);
    double error = c->level - reserve;
    double excess = copysign(fmax(0., fabs(error) - 480.), error);
    double correction = fmin(.001, fmax(-.001, excess * .000001));
    double step = 48000. / c->rate * (1. + correction);
    for (unsigned i = 0; i < frames; i++) {
        while (c->phase >= 1) {
            memcpy(c->previous, c->next, sizeof(c->previous));
            if (!nextFrame(c, c->next)) { c->started = false; return; }
            c->phase -= 1;
        }
        float l = blend(c->previous[0], c->next[0], c->phase);
        float r = blend(c->previous[1], c->next[1], c->phase);
        if (channels == 1) l = (l + r) * .5f;
        data[0] = limit(data[0] + l * gain);
        if (channels > 1) data[1] = limit(data[1] + r * gain);
        data += channels;
        c->phase += step;
    }
}

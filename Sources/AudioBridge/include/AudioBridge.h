#pragma once

#include <stdbool.h>
#include <stdint.h>

#pragma clang assume_nonnull begin

// One producer, one consumer. All lengths are 48 kHz frames (not bytes).
typedef struct DBAudioFIFO *DBAudioFIFORef;
DBAudioFIFORef _Nullable DBAudioFIFOCreate(unsigned channels);
void DBAudioFIFOFree(DBAudioFIFORef fifo);
void DBAudioFIFOTrackSilence(DBAudioFIFORef fifo, bool enabled);
unsigned DBAudioFIFOAvailable(DBAudioFIFORef fifo);
uint64_t DBAudioFIFODropped(DBAudioFIFORef fifo);
bool DBAudioFIFOWrite(DBAudioFIFORef fifo, const int16_t *interleaved, unsigned frames);
bool DBAudioFIFORead(DBAudioFIFORef fifo, int16_t *interleaved, unsigned frames);
bool DBAudioFIFOPacketSilent(DBAudioFIFORef fifo);
// Consumer only. Leave the read cursor unchanged for mixed or partial packets.
bool DBAudioFIFOConsumeSilentPacket(DBAudioFIFORef fifo);
void DBAudioFIFOTrim(DBAudioFIFORef fifo, unsigned maxFrames, unsigned keepFrames);

// Each converter belongs to a single real-time callback. The caller owns the FIFO.
typedef struct DBAudioConverter *DBAudioConverterRef;
DBAudioConverterRef _Nullable DBAudioConverterCreate(DBAudioFIFORef fifo, double deviceRate);
void DBAudioConverterFree(DBAudioConverterRef converter);
void DBAudioEncode(DBAudioConverterRef converter, const float *left, const float *right,
                   unsigned stride, unsigned frames);
void DBAudioRender(DBAudioConverterRef converter, float *data, unsigned channels, unsigned frames,
                   float gain, bool mix);

typedef struct DBAudioStream *DBAudioStreamRef;
typedef void (^DBAudioDeviceVisitor)(const char *uid, const char *name, bool builtIn, bool bluetooth,
                                     bool input, bool output, bool isDefaultOutput);
void DBAudioEnumerate(DBAudioDeviceVisitor visit);

DBAudioStreamRef _Nullable DBAudioOpenPlayer(const char *uid, DBAudioFIFORef incoming,
                                              DBAudioFIFORef _Nullable local, float volume, int32_t *error);
DBAudioStreamRef _Nullable DBAudioOpenMicrophone(const char *uid, DBAudioFIFORef fifo, int32_t *error);
DBAudioStreamRef _Nullable DBAudioOpenSystem(int32_t excludedPID, DBAudioFIFORef fifo, int32_t *error);
bool DBAudioStreamHealthy(DBAudioStreamRef stream);
void DBAudioStreamVolume(DBAudioStreamRef stream, float gain);
void DBAudioStreamClose(DBAudioStreamRef stream);

// The public input taps an isolated instance of the same signed executable.
// A connected, inherited local socket is the only PCM path into that process.
typedef struct DBPublisher *DBPublisherRef;
void DBAudioRemoveOrphans(void);
int32_t DBAudioPublisherMain(void);
DBPublisherRef _Nullable DBAudioPublisherStart(void);
int32_t DBAudioPublisherPID(DBPublisherRef publisher);
// -1 failed, 0 starting, 1 published, 2 in use
int32_t DBAudioPublisherStatus(DBPublisherRef publisher);
bool DBAudioPublisherFeed(DBPublisherRef publisher, const int16_t * _Nullable frame);
void DBAudioPublisherClose(DBPublisherRef publisher);

#pragma clang assume_nonnull end

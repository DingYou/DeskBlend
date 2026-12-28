#import "Hardware.h"
#import <unistd.h>

enum { MaxFrames = 8192 };

// No locks, allocations, I/O to the network or Objective-C on the render threads.
struct DBAudioStream {
    DBObject device;
    AudioUnit unit;
    AudioDeviceIOProcID reader;
    struct DBTap tap;
    DBAudioConverterRef converter;
    DBAudioConverterRef local;
    double rate;
    unsigned channels;
    _Atomic float gain;
    _Atomic bool failed;
    float input[MaxFrames * 2];
};

static OSStatus render(void *context, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *time,
                       UInt32 bus, UInt32 frames, AudioBufferList *buffers) {
    DBAudioStreamRef stream = context;
    if (!buffers || buffers->mNumberBuffers != 1 || !buffers->mBuffers[0].mData ||
        buffers->mBuffers[0].mDataByteSize < (size_t)frames * stream->channels * sizeof(float)) {
        atomic_store(&stream->failed, true);
        return kAudio_ParamError;
    }
    float *samples = buffers->mBuffers[0].mData;
    float gain = atomic_load_explicit(&stream->gain, memory_order_relaxed);
    DBAudioRender(stream->converter, samples, stream->channels, frames, gain, false);
    if (stream->local) DBAudioRender(stream->local, samples, stream->channels, frames, 1, true);
    return noErr;
}

static OSStatus capture(void *context, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *time,
                        UInt32 bus, UInt32 frames, AudioBufferList *unused) {
    DBAudioStreamRef stream = context;
    if (frames > MaxFrames) { atomic_store(&stream->failed, true); return kAudio_ParamError; }
    AudioBufferList buffers = {
        .mNumberBuffers = 1,
        .mBuffers = {{stream->channels, (UInt32)(frames * stream->channels * sizeof(float)), stream->input}}
    };
    OSStatus status = AudioUnitRender(stream->unit, flags, time, 1, frames, &buffers);
    if (status) { atomic_store(&stream->failed, true); return status; }
    DBAudioEncode(stream->converter, stream->input, stream->input + stream->channels - 1, stream->channels,
                  buffers.mBuffers[0].mDataByteSize / (stream->channels * sizeof(float)));
    return noErr;
}

static OSStatus readTap(AudioDeviceID device, const AudioTimeStamp *now, const AudioBufferList *input,
                        const AudioTimeStamp *inputTime, AudioBufferList *output,
                        const AudioTimeStamp *outputTime, void *context) {
    DBAudioStreamRef stream = context;
    if (!input || !input->mNumberBuffers) return noErr;
    const AudioBuffer *first = &input->mBuffers[0];
    if (!first->mData || !first->mDataByteSize) return noErr;
    const float *left = first->mData, *right = left;
    unsigned stride = first->mNumberChannels;
    if (!stride || stride > 2) { atomic_store(&stream->failed, true); return noErr; }
    if (stride == 2) right++;
    else if (input->mNumberBuffers > 1) {
        const AudioBuffer *second = &input->mBuffers[1];
        if (!second->mData || second->mDataByteSize < first->mDataByteSize || second->mNumberChannels != 1)
            return noErr;
        right = second->mData;
    }
    DBAudioEncode(stream->converter, left, right, stride, first->mDataByteSize / (stride * sizeof(float)));
    return noErr;
}

static DBAudioStreamRef makeStream(DBObject device, DBAudioFIFORef fifo, int32_t *error) {
    *error = kAudioHardwareBadDeviceError;
    if (!device) return NULL;
    DBAudioStreamRef stream = calloc(1, sizeof(*stream));
    if (!stream) return NULL;
    stream->device = device;
    stream->rate = dbRate(device);
    stream->converter = DBAudioConverterCreate(fifo, stream->rate);
    if (!stream->converter) { free(stream); return NULL; }
    return stream;
}

static DBAudioStreamRef openHAL(const char *uid, bool input, DBAudioFIFORef fifo,
                                DBAudioFIFORef local, float volume, int32_t *error) {
    DBObject device = dbDevice(@(uid));
    *error = kAudioHardwareBadDeviceError;
    if (!dbPhysical(device)) return NULL;
    unsigned count = dbChannels(device, input ? Input : Output);
    if (!count) return NULL;
    DBAudioStreamRef stream = makeStream(device, fifo, error);
    if (!stream) return NULL;
    stream->channels = MIN(count, 2);
    atomic_init(&stream->gain, volume);
    if (local && !(stream->local = DBAudioConverterCreate(local, stream->rate))) {
        DBAudioStreamClose(stream);
        return NULL;
    }

    AudioComponentDescription description = {
        .componentType = kAudioUnitType_Output,
        .componentSubType = kAudioUnitSubType_HALOutput,
        .componentManufacturer = kAudioUnitManufacturer_Apple
    };
    AudioComponent component = AudioComponentFindNext(NULL, &description);
    if (!component || (*error = AudioComponentInstanceNew(component, &stream->unit))) goto failed;
    AudioUnit unit = stream->unit;
    // Never enable the input bus just because a headphone is full duplex.
    UInt32 in = input, out = !input;
    if ((*error = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1,
                                       &in, sizeof(in))) ||
        (*error = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0,
                                       &out, sizeof(out))) ||
        (*error = AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                       &device, sizeof(device)))) goto failed;
    AudioStreamBasicDescription format = {
        .mSampleRate = stream->rate, .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagsNativeFloatPacked, .mBitsPerChannel = 32,
        .mChannelsPerFrame = stream->channels, .mFramesPerPacket = 1,
        .mBytesPerFrame = (UInt32)(sizeof(float) * stream->channels),
        .mBytesPerPacket = (UInt32)(sizeof(float) * stream->channels)
    };
    AudioUnitScope scope = input ? kAudioUnitScope_Output : kAudioUnitScope_Input;
    AURenderCallbackStruct callback = { input ? capture : render, stream };
    AudioUnitPropertyID callbackKey = input ? kAudioOutputUnitProperty_SetInputCallback :
                                               kAudioUnitProperty_SetRenderCallback;
    if ((*error = AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, scope, input ? 1 : 0,
                                       &format, sizeof(format))) ||
        (*error = AudioUnitSetProperty(unit, callbackKey, input ? kAudioUnitScope_Global : kAudioUnitScope_Input,
                                       0, &callback, sizeof(callback))) ||
        (*error = AudioUnitInitialize(unit)) ||
        (*error = AudioOutputUnitStart(unit))) goto failed;
    return stream;
failed:
    DBAudioStreamClose(stream);
    return NULL;
}

DBAudioStreamRef DBAudioOpenPlayer(const char *uid, DBAudioFIFORef incoming, DBAudioFIFORef local,
                                    float volume, int32_t *error) {
    return openHAL(uid, false, incoming, local, volume, error);
}

DBAudioStreamRef DBAudioOpenMicrophone(const char *uid, DBAudioFIFORef fifo, int32_t *error) {
    return openHAL(uid, true, fifo, NULL, 1, error);
}

DBAudioStreamRef dbOpenTapReader(DBObject device, DBAudioFIFORef fifo, int32_t *error) {
    DBAudioStreamRef stream = makeStream(device, fifo, error);
    if (!stream) return NULL;
    AudioStreamBasicDescription format = {0};
    if ((*error = dbRead(device, kAudioDevicePropertyStreamFormat, Input, &format, sizeof(format))) ||
        format.mFormatID != kAudioFormatLinearPCM || !(format.mFormatFlags & kAudioFormatFlagIsFloat) ||
        format.mBitsPerChannel != 32 || format.mSampleRate != stream->rate ||
        (*error = AudioDeviceCreateIOProcID(device, readTap, stream, &stream->reader)) ||
        (*error = AudioDeviceStart(device, stream->reader))) {
        if (!*error) *error = kAudioFormatUnsupportedDataFormatError;
        DBAudioStreamClose(stream);
        return NULL;
    }
    return stream;
}

DBAudioStreamRef DBAudioOpenSystem(int32_t excludedPID, DBAudioFIFORef fifo, int32_t *error) {
    DBObject own = dbProcess(getpid());
    DBObject helper = excludedPID > 0 ? dbProcess(excludedPID) : 0;
    if (!own || (excludedPID > 0 && !helper)) { *error = kAudioHardwareBadObjectError; return NULL; }
    NSArray *excluded = helper ? @[@(own), @(helper)] : @[@(own)];
    CATapDescription *description = [[CATapDescription alloc] initStereoGlobalTapButExcludeProcesses:excluded];
    description.name = @"DeskBlend 共享输出";
    description.privateTap = YES;
    description.processRestoreEnabled = NO;
    description.muteBehavior = CATapMutedWhenTapped;
    struct DBTap tap = {0};
    NSString *uid = [@"local.deskblend.audio.output." stringByAppendingString:NSUUID.UUID.UUIDString];
    *error = dbMakeTap(&tap, description, uid);
    DBAudioStreamRef stream = *error ? NULL : dbOpenTapReader(tap.aggregate, fifo, error);
    if (stream) stream->tap = tap;
    else dbDestroyTap(&tap);
    return stream;
}

bool DBAudioStreamHealthy(DBAudioStreamRef stream) {
    if (atomic_load(&stream->failed) || !dbNumber(stream->device, kAudioDevicePropertyDeviceIsAlive) ||
        dbRate(stream->device) != stream->rate) return false;
    if (!stream->unit) return true;
    DBObject current = 0;
    UInt32 size = sizeof(current);
    return !AudioUnitGetProperty(stream->unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global,
                                 0, &current, &size) && current == stream->device;
}

void DBAudioStreamVolume(DBAudioStreamRef stream, float gain) {
    atomic_store_explicit(&stream->gain, gain, memory_order_relaxed);
}

void DBAudioStreamClose(DBAudioStreamRef stream) {
    if (stream->reader) {
        AudioDeviceStop(stream->device, stream->reader);
        AudioDeviceDestroyIOProcID(stream->device, stream->reader);
    }
    dbDestroyTap(&stream->tap);
    if (stream->unit) {
        AudioOutputUnitStop(stream->unit);
        AudioUnitUninitialize(stream->unit);
        AudioComponentInstanceDispose(stream->unit);
    }
    if (stream->converter) DBAudioConverterFree(stream->converter);
    if (stream->local) DBAudioConverterFree(stream->local);
    free(stream);
}

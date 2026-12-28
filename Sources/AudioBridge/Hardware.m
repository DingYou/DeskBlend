#import "Hardware.h"

OSStatus dbRead(DBObject object, DBSelector selector, DBScope scope, void *output, UInt32 size) {
    AudioObjectPropertyAddress key = address(selector, scope);
    return AudioObjectGetPropertyData(object, &key, 0, NULL, &size, output);
}

UInt32 dbNumber(DBObject object, DBSelector selector) {
    UInt32 value = 0;
    return dbRead(object, selector, Global, &value, sizeof(value)) ? 0 : value;
}

NSString *dbString(DBObject object, DBSelector selector) {
    CFStringRef value = NULL;
    return dbRead(object, selector, Global, &value, sizeof(value)) ? nil : CFBridgingRelease(value);
}

NSArray<NSNumber *> *dbObjects(DBObject object, DBSelector selector) {
    AudioObjectPropertyAddress key = address(selector, Global);
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(object, &key, 0, NULL, &size) || !size) return @[];
    DBObject *values = calloc(1, size);
    if (!values) return @[];
    NSMutableArray *result = [NSMutableArray array];
    if (!AudioObjectGetPropertyData(object, &key, 0, NULL, &size, values)) {
        for (unsigned i = 0; i < size / sizeof(*values); ++i) [result addObject:@(values[i])];
    }
    free(values);
    return result;
}

unsigned dbChannels(DBObject device, DBScope scope) {
    AudioObjectPropertyAddress key = address(kAudioDevicePropertyStreamConfiguration, scope);
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(device, &key, 0, NULL, &size) || size < sizeof(UInt32)) return 0;
    AudioBufferList *buffers = calloc(1, size);
    if (!buffers) return 0;
    unsigned result = 0;
    if (!AudioObjectGetPropertyData(device, &key, 0, NULL, &size, buffers)) {
        for (unsigned i = 0; i < buffers->mNumberBuffers; ++i) result += buffers->mBuffers[i].mNumberChannels;
    }
    free(buffers);
    return result;
}

DBObject dbDevice(NSString *uid) {
    AudioObjectPropertyAddress key = address(kAudioHardwarePropertyTranslateUIDToDevice, Global);
    UInt32 size = sizeof(DBObject);
    DBObject device = 0;
    CFStringRef ref = (__bridge CFStringRef)uid;
    OSStatus error = AudioObjectGetPropertyData(System, &key, sizeof(ref), &ref, &size, &device);
    return !error && device && [dbString(device, kAudioDevicePropertyDeviceUID) isEqual:uid] ? device : 0;
}

DBObject dbProcess(pid_t pid) {
    AudioObjectPropertyAddress key = address(kAudioHardwarePropertyTranslatePIDToProcessObject, Global);
    UInt32 size = sizeof(DBObject);
    DBObject process = 0;
    OSStatus error = AudioObjectGetPropertyData(System, &key, sizeof(pid), &pid, &size, &process);
    return !error && process && dbNumber(process, kAudioProcessPropertyPID) == (UInt32)pid ? process : 0;
}

double dbRate(DBObject device) {
    Float64 rate = 0;
    return dbRead(device, kAudioDevicePropertyNominalSampleRate, Global, &rate, sizeof(rate)) ? 0 : rate;
}

bool dbPhysical(DBObject device) {
    if (!device || !dbNumber(device, kAudioDevicePropertyDeviceIsAlive) ||
        dbNumber(device, kAudioDevicePropertyIsHidden)) return false;
    switch (dbNumber(device, kAudioDevicePropertyTransportType)) {
        case kAudioDeviceTransportTypeUnknown:
        case kAudioDeviceTransportTypeAggregate:
        case kAudioDeviceTransportTypeVirtual:
        case kAudioDeviceTransportTypeAirPlay:
            return false;
        default: return true;
    }
}

void DBAudioEnumerate(DBAudioDeviceVisitor visit) {
    @autoreleasepool {
        DBObject current = dbNumber(System, kAudioHardwarePropertyDefaultOutputDevice);
        for (NSNumber *number in dbObjects(System, kAudioHardwarePropertyDevices)) {
            DBObject device = number.unsignedIntValue;
            if (!dbPhysical(device)) continue;
            NSString *uid = dbString(device, kAudioDevicePropertyDeviceUID);
            NSString *name = dbString(device, kAudioObjectPropertyName);
            UInt32 kind = dbNumber(device, kAudioDevicePropertyTransportType);
            if (!uid.length || !name.length || [uid hasPrefix:@"local.deskblend.audio."]) continue;
            visit(uid.UTF8String, name.UTF8String, kind == kAudioDeviceTransportTypeBuiltIn,
                  kind == kAudioDeviceTransportTypeBluetooth || kind == kAudioDeviceTransportTypeBluetoothLE,
                  dbChannels(device, Input) > 0, dbChannels(device, Output) > 0, device == current);
        }
    }
}

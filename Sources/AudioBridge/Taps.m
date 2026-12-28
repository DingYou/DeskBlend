#import "Hardware.h"
#import <unistd.h>

static CATapDescription *tapDescription(DBObject tap) {
    CATapDescription * __unsafe_unretained result = nil;
    return dbRead(tap, kAudioTapPropertyDescription, Global, &result, sizeof(result)) ? nil : result;
}

bool dbTapMatches(DBObject tap, NSArray<NSNumber *> *owners, NSUUID *uuid) {
    CATapDescription *value = tapDescription(tap);
    return value && value.mono && !value.exclusive && !value.privateTap &&
        value.muteBehavior == CATapMuted && [value.UUID isEqual:uuid] &&
        [value.processes isEqual:owners];
}

OSStatus dbMakeTap(struct DBTap *route, CATapDescription *description, NSString *uid) {
    OSStatus status = AudioHardwareCreateProcessTap(description, &route->tap);
    if (status) return status;
    NSString *tapUID = dbString(route->tap, kAudioTapPropertyUID);
    CATapDescription *value = tapDescription(route->tap);
    if (!tapUID || !value || value.privateTap != description.privateTap ||
        value.muteBehavior != description.muteBehavior || value.mono != description.mono ||
        value.exclusive != description.exclusive ||
        ![[NSSet setWithArray:value.processes] isEqual:[NSSet setWithArray:description.processes]]) {
        return kAudioHardwareIllegalOperationError;
    }
    NSDictionary *settings = @{
        @kAudioAggregateDeviceNameKey: description.name,
        @kAudioAggregateDeviceUIDKey: uid,
        @kAudioAggregateDeviceIsPrivateKey: @(description.privateTap),
        @kAudioAggregateDeviceIsStackedKey: @NO,
        @kAudioAggregateDeviceTapListKey: @[@{
            @kAudioSubTapUIDKey: tapUID,
            @kAudioSubTapDriftCompensationKey: @YES
        }]
    };
    status = AudioHardwareCreateAggregateDevice((__bridge CFDictionaryRef)settings, &route->aggregate);
    if (status) return status;
    // Device publication is asynchronous in the HAL.
    for (int attempts = 0; attempts < 50; attempts++) {
        if (dbChannels(route->aggregate, Input) && !dbChannels(route->aggregate, Output) &&
            [dbString(route->aggregate, kAudioDevicePropertyDeviceUID) isEqual:uid]) return noErr;
        usleep(10000);
    }
    return kAudioHardwareBadDeviceError;
}

void dbDestroyTap(struct DBTap *route) {
    if (route->aggregate) AudioHardwareDestroyAggregateDevice(route->aggregate);
    if (route->tap) AudioHardwareDestroyProcessTap(route->tap);
    *route = (struct DBTap){0};
}

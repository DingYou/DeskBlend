#pragma once

#import "AudioBridge.h"
#import <AudioToolbox/AudioToolbox.h>
#import <CoreAudio/AudioHardwareTapping.h>
#import <CoreAudio/CATapDescription.h>
#import <Foundation/Foundation.h>
#import <stdatomic.h>

typedef AudioObjectID DBObject;
typedef AudioObjectPropertySelector DBSelector;
typedef AudioObjectPropertyScope DBScope;

enum {
    System = kAudioObjectSystemObject,
    Global = kAudioObjectPropertyScopeGlobal,
    Input = kAudioObjectPropertyScopeInput,
    Output = kAudioObjectPropertyScopeOutput
};

static inline AudioObjectPropertyAddress address(DBSelector selector, DBScope scope) {
    return (AudioObjectPropertyAddress){selector, scope, kAudioObjectPropertyElementMain};
}

OSStatus dbRead(DBObject object, DBSelector selector, DBScope scope, void *output, UInt32 size);
UInt32 dbNumber(DBObject object, DBSelector selector);
NSString *dbString(DBObject object, DBSelector selector);
NSArray<NSNumber *> *dbObjects(DBObject object, DBSelector selector);
unsigned dbChannels(DBObject device, DBScope scope);
DBObject dbDevice(NSString *uid);
DBObject dbProcess(pid_t pid);
double dbRate(DBObject device);
bool dbPhysical(DBObject device);
struct DBTap {
    DBObject tap, aggregate;
};
OSStatus dbMakeTap(struct DBTap *route, CATapDescription *description, NSString *uid);
void dbDestroyTap(struct DBTap *route);
bool dbTapMatches(DBObject tap, NSArray<NSNumber *> *owners, NSUUID *uuid);
DBAudioStreamRef dbOpenTapReader(DBObject device, DBAudioFIFORef fifo, int32_t *error);

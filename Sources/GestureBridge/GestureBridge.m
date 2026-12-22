#import "GestureBridge.h"
#import <Carbon/Carbon.h>

bool DBIsSecureInput(void) { return IsSecureEventInputEnabled(); }

#import <Foundation/Foundation.h>
#import <dlfcn.h>
#import <mach/mach_time.h>

// Only this bridge speaks the undocumented runtime ABI. Never deserialize opaque
// remote events or allow the wire format to specify an Objective-C selector.
@protocol DBEventBuilder
- (instancetype)initWithType:(uint32_t)type timestamp:(uint64_t)stamp senderID:(uint64_t)sender;
- (void)setOptions:(uint32_t)bits;
- (void)setIntegerValue:(NSInteger)value forField:(uint32_t)field;
- (void)setDoubleValue:(double)value forField:(uint32_t)field;
- (void)appendEvent:(id)other;
@end

static Class eventClass;
static void *(*copyPayload)(CGEventRef);
static void (*attachPayload)(CGEventRef, void *);
static uint32_t (*readType)(void *);
static uint16_t (*readPhase)(void *);
static NSInteger (*readInteger)(void *, uint32_t);
static double (*readDouble)(void *, uint32_t);
static CFArrayRef (*childrenOf)(void *);

bool DBHIDAvailable(void) {
    static dispatch_once_t once;
    static bool available;
    dispatch_once(&once, ^{
        void *sky = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY);
        void *kit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY);
        if (!sky || !kit) return;
        eventClass = NSClassFromString(@"HIDEvent");
        copyPayload = dlsym(RTLD_DEFAULT, "CGEventCopyIOHIDEvent");
        attachPayload = dlsym(sky, "SLEventSetIOHIDEvent");
        readType = dlsym(kit, "IOHIDEventGetType");
        readPhase = dlsym(kit, "IOHIDEventGetPhase");
        readInteger = dlsym(kit, "IOHIDEventGetIntegerValue");
        readDouble = dlsym(kit, "IOHIDEventGetDoubleValue");
        childrenOf = dlsym(kit, "IOHIDEventGetChildren");
        available = eventClass && copyPayload && attachPayload && readType && readPhase &&
            readInteger && readDouble && childrenOf &&
            [eventClass instancesRespondToSelector:@selector(initWithType:timestamp:senderID:)] &&
            [eventClass instancesRespondToSelector:@selector(setOptions:)] &&
            [eventClass instancesRespondToSelector:@selector(setIntegerValue:forField:)] &&
            [eventClass instancesRespondToSelector:@selector(setDoubleValue:forField:)] &&
            [eventClass instancesRespondToSelector:@selector(appendEvent:)];
    });
    return available;
}

void *DBCopyHID(CGEventRef event) {
    return DBHIDAvailable() ? copyPayload(event) : NULL;
}

void *DBCreateHID(uint32_t kind, uint16_t phase) {
    if (!DBHIDAvailable()) return NULL;
    id<DBEventBuilder> obj = [(id<DBEventBuilder>)[eventClass alloc]
        initWithType:kind timestamp:mach_absolute_time() senderID:0];
    [obj setOptions:(uint32_t)phase << 24];
    return (__bridge_retained void *)obj;
}

bool DBAttachHID(CGEventRef event, void *hid) {
    if (!DBHIDAvailable()) return false;
    attachPayload(event, hid);
    return true;
}
void DBReleaseHID(void *hid) { CFRelease(hid); }
uint32_t DBHIDKind(void *hid) { return readType(hid); }
uint16_t DBHIDPhase(void *hid) { return readPhase(hid); }
double DBReadField(void *hid, uint32_t key, bool integer) {
    return integer ? (double)readInteger(hid, key) : readDouble(hid, key);
}
void DBWriteField(void *hid, uint32_t key, double value, bool integer) {
    id<DBEventBuilder> obj = (__bridge id)hid;
    if (integer) [obj setIntegerValue:(NSInteger)value forField:key];
    else [obj setDoubleValue:value forField:key];
}
void *DBChildAt(void *hid, int index) {
    CFArrayRef children = childrenOf(hid);
    if (!children || index < 0 || index >= CFArrayGetCount(children)) return NULL;
    return (void *)CFArrayGetValueAtIndex(children, index);
}
void DBAppendChild(void *parent, void *child) {
    [(__bridge id<DBEventBuilder>)parent appendEvent:(__bridge id)child];
}

#import <CoreGraphics/CoreGraphics.h>
#include <stdbool.h>
bool DBIsSecureInput(void);

/// All pointers returned by Create or Copy must be released with DBReleaseHID.
bool DBHIDAvailable(void);
void * _Nullable DBCopyHID(CGEventRef _Nonnull event);
void * _Nullable DBCreateHID(uint32_t kind, uint16_t phase);
bool DBAttachHID(CGEventRef _Nonnull event, void * _Nonnull hid);
void DBReleaseHID(void * _Nonnull hid);
uint32_t DBHIDKind(void * _Nonnull hid);
uint16_t DBHIDPhase(void * _Nonnull hid);
double DBReadField(void * _Nonnull hid, uint32_t key, bool integer);
void DBWriteField(void * _Nonnull hid, uint32_t key, double value, bool integer);
void * _Nullable DBChildAt(void * _Nonnull hid, int index);
void DBAppendChild(void * _Nonnull parent, void * _Nonnull child);

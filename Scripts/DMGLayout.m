// Write the disk's icon view without relying on a Finder session on the signing runner.
// A single Finder metadata leaf contains the root view and two icon positions.
#import <Foundation/Foundation.h>
#import <CoreServices/CoreServices.h>

static void word(NSMutableData *data, uint32_t value) {
    uint32_t big = CFSwapInt32HostToBig(value);
    [data appendBytes:&big length:4];
}

static void key(NSMutableData *data, NSString *name, const char *code) {
    word(data, (uint32_t)name.length);
    [data appendData:[name dataUsingEncoding:NSUTF16BigEndianStringEncoding]];
    [data appendBytes:code length:8];
}

static void settings(NSMutableData *data, const char *code, NSDictionary *values) {
    NSData *plist = [NSPropertyListSerialization dataWithPropertyList:values
        format:NSPropertyListBinaryFormat_v1_0 options:0 error:NULL];
    key(data, @".", code);
    word(data, (uint32_t)plist.length);
    [data appendData:plist];
}

static void icon(NSMutableData *data, NSString *name, uint32_t x) {
    key(data, name, "Ilocblob");
    word(data, 16);
    word(data, x); word(data, 156);
    word(data, 0xffffffff); word(data, 0xffff0000);
}

// Finder's backgroundImageAlias field still stores a Carbon AliasRecord.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
static NSData *background(NSString *path) {
    FSRef file;
    AliasHandle alias;
    if (FSPathMakeRef((const UInt8 *)path.fileSystemRepresentation, &file, NULL) ||
        FSNewAliasMinimal(&file, &alias)) return nil;
    NSMutableData *record = [NSMutableData dataWithBytes:*alias length:GetAliasSize(alias)];
    DisposeHandle((Handle)alias);
    // Alias v2 appends tagged fields to its 150-byte header. Keep the volume
    // identity and relative path, but omit the builder's mount path (19) and
    // the nested alias to its temporary, writable disk image (20).
    if (record.length < 150 || OSReadBigInt16(record.bytes, 6) != 2) return nil;
    for (NSUInteger offset = 150; offset + 4 <= record.length;) {
        uint16_t tag = OSReadBigInt16(record.bytes, offset);
        NSUInteger length = OSReadBigInt16(record.bytes, offset + 2);
        NSUInteger size = 4 + length + (length % 2);
        if (offset + size > record.length) return nil;
        if (tag == 19 || tag == 20) {
            [record replaceBytesInRange:NSMakeRange(offset, size) withBytes:NULL length:0];
        } else {
            offset += size;
        }
    }
    OSWriteBigInt16(record.mutableBytes, 4, (uint16_t)record.length);
    return record;
}
#pragma clang diagnostic pop

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc != 2) return 1;
        NSString *volume = [NSString stringWithUTF8String:argv[1]];
        NSData *image = background([volume stringByAppendingPathComponent:@".background.tiff"]);
        if (!image) return 1;
        const uint32_t count = 6;
        NSMutableData *leaf = [NSMutableData data];
        word(leaf, 0); word(leaf, count);
        settings(leaf, "bwspblob", @{
            @"ShowStatusBar": @NO, @"ShowToolbar": @NO, @"ShowTabView": @NO,
            @"ContainerShowSidebar": @NO, @"ShowSidebar": @NO,
            @"WindowBounds": @"{{270, 300}, {600, 386}}"
        });
        settings(leaf, "icvpblob", @{
            @"viewOptionsVersion": @1, @"backgroundType": @2, @"backgroundImageAlias": image,
            @"backgroundColorRed": @1.0, @"backgroundColorGreen": @1.0, @"backgroundColorBlue": @1.0,
            @"arrangeBy": @"none", @"gridOffsetX": @0.0, @"gridOffsetY": @0.0, @"gridSpacing": @100.0,
            @"iconSize": @112.0, @"textSize": @13.0, @"labelOnBottom": @YES,
            @"showIconPreview": @NO, @"showItemInfo": @NO
        });
        key(leaf, @".", "vSrnlong"); word(leaf, 1);
        key(leaf, @".", "vstltype"); [leaf appendBytes:"icnv" length:4];
        // Finder sorts records by filename, independently of icon positions.
        icon(leaf, @"Applications", 444);
        icon(leaf, @"DeskBlend.app", 156);
        if (leaf.length > 2048) return 1;

        // Bud1 block offsets are relative to byte 4. Block 1 is the B-tree
        // header at 64, block 2 the leaf at 2048, block 0 the allocator at 4096.
        NSMutableData *store = [NSMutableData data];
        word(store, 1); [store appendBytes:"Bud1" length:4];
        word(store, 4096); word(store, 2048); word(store, 4096);
        store.length = 4 + 64;
        word(store, 2); word(store, 0); word(store, count); word(store, 1); word(store, 4096);
        store.length = 4 + 2048;
        [store appendData:leaf];
        store.length = 4 + 4096;
        word(store, 3); word(store, 0);
        word(store, 4096 | 11); word(store, 64 | 5); word(store, 2048 | 11);
        store.length = 4 + 4096 + 8 + 256 * 4;
        word(store, 1); [store appendBytes:"\x04" "DSDB" length:5]; word(store, 1);
        for (int power = 0; power < 32; power++) {
            if (power == 5) { word(store, 2); word(store, 32); word(store, 96); }
            else if (power == 11) { word(store, 1); word(store, 6144); }
            else if (power < 7 || power == 12 || power == 31) word(store, 0);
            else { word(store, 1); word(store, 1u << power); }
        }
        store.length = 4 + 4096 + 2048;
        return [store writeToFile:[volume stringByAppendingPathComponent:@".DS_Store"] atomically:YES] ? 0 : 1;
    }
}

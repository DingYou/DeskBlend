#import "Hardware.h"
#import <fcntl.h>
#import <libproc.h>
#import <poll.h>
#import <sys/socket.h>
#import <sys/stat.h>
#import <unistd.h>

static NSString *const micName = @"DeskBlend 麦克风";

static NSString *micUID(void) {
    return [NSString stringWithFormat:@"local.deskblend.audio.input.v1.%u", getuid()];
}

static NSUUID *micTapID(void) {
    NSString *uuid = [NSString stringWithFormat:@"9B4C4E56-EA45-499B-A873-DB01%08X", getuid()];
    return [[NSUUID alloc] initWithUUIDString:uuid];
}

// Core Audio may outlive a killed publisher. Hold a per-user lock across
// cleanup AND publication, so a second launch cannot retire a live bridge.
static int acquireLock(void) {
    NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:@"local.deskblend.audio.lock"];
    int fd = open(path.fileSystemRepresentation, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0600);
    if (fd < 0) return -1;
    struct stat info;
    if (fstat(fd, &info) || !S_ISREG(info.st_mode) || info.st_uid != getuid() || flock(fd, LOCK_EX | LOCK_NB)) {
        close(fd);
        return -1;
    }
    return fd;
}

static bool ownsAggregate(DBObject device, NSString *uid, NSArray<NSString *> *expectedTaps) {
    if (![dbString(device, kAudioDevicePropertyDeviceUID) isEqual:uid] ||
        dbNumber(device, kAudioDevicePropertyTransportType) != kAudioDeviceTransportTypeAggregate ||
        dbObjects(device, kAudioAggregateDevicePropertyActiveSubDeviceList).count) return false;
    CFArrayRef array = NULL;
    if (dbRead(device, kAudioAggregateDevicePropertyTapList, Global, &array, sizeof(array)) || !array) return false;
    NSArray *taps = CFBridgingRelease(array);
    return [taps isEqual:expectedTaps];
}

static DBObject ownTap(NSUUID *uuid) {
    for (NSNumber *number in dbObjects(System, kAudioHardwarePropertyTapList)) {
        DBObject tap = number.unsignedIntValue;
        if ([dbString(tap, kAudioTapPropertyUID) isEqual:uuid.UUIDString]) return tap;
    }
    return 0;
}

static bool removeOrphans(void) {
    NSUUID *uuid = micTapID();
    NSString *uid = micUID();
    struct DBTap route = {ownTap(uuid), dbDevice(uid)};
    if (!route.tap && !route.aggregate) return true;
    if (route.aggregate && !ownsAggregate(route.aggregate, uid, @[uuid.UUIDString])) return false;
    if (route.tap) {
        CATapDescription * __unsafe_unretained value = nil;
        if (dbRead(route.tap, kAudioTapPropertyDescription, Global, &value, sizeof(value)) ||
            ![value.UUID isEqual:uuid] || ![value.name isEqual:micName] || value.privateTap ||
            value.exclusive || !value.mono || value.muteBehavior != CATapMuted) return false;
    }
    dbDestroyTap(&route);
    for (int i = 0; i < 40; i++) {
        if (!dbDevice(micUID()) && !ownTap(uuid)) return true;
        usleep(10000);
    }
    return false;
}

void DBAudioRemoveOrphans(void) {
    @autoreleasepool {
        int fd = acquireLock();
        if (fd >= 0) { removeOrphans(); close(fd); }
    }
}

static bool checkParent(pid_t parent) {
    char childPath[PROC_PIDPATHINFO_MAXSIZE], parentPath[PROC_PIDPATHINFO_MAXSIZE];
    int type = 0;
    socklen_t size = sizeof(type);
    struct sockaddr_storage address;
    socklen_t length = sizeof(address);
    return parent > 1 && proc_pidpath(getpid(), childPath, sizeof(childPath)) > 0 &&
        proc_pidpath(parent, parentPath, sizeof(parentPath)) > 0 && !strcmp(childPath, parentPath) &&
        !getsockopt(STDIN_FILENO, SOL_SOCKET, SO_TYPE, &type, &size) && type == SOCK_DGRAM &&
        !getpeername(STDIN_FILENO, (struct sockaddr *)&address, &length) && address.ss_family == AF_UNIX;
}

static NSString *builtInCarrier(void) {
    __block NSString *uid = nil;
    DBAudioEnumerate(^(const char *value, const char *name, bool builtin, bool bluetooth,
                       bool input, bool output, bool current) {
        if (builtin && output && !uid) uid = @(value);
    });
    return uid;
}

// Only this process ever renders voice. Its fixed, always-muted mono tap
// cannot include the ordinary stereo player or any other application.
static int publish(pid_t parent) {
    if (!removeOrphans()) return 2;
    NSString *carrier = builtInCarrier();
    DBObject owner = dbProcess(getpid());
    if (!owner || !carrier) return 3;
    NSArray<NSNumber *> *owners = @[@(owner)];
    NSUUID *uuid = micTapID();
    NSString *uid = micUID();
    NSArray<NSString *> *expectedTaps = @[uuid.UUIDString];
    CATapDescription *description = [[CATapDescription alloc] initMonoMixdownOfProcesses:owners];
    description.name = micName;
    description.UUID = uuid;
    description.privateTap = NO;
    description.muteBehavior = CATapMuted;
    description.processRestoreEnabled = NO;
    struct DBTap route = {0};
    int failed = dbMakeTap(&route, description, uid) != noErr;
    DBAudioFIFORef fifo = NULL;
    DBAudioStreamRef player = NULL;
    double nextCheck = 0;
    bool checkedForFrame = false;
    while (!failed && getppid() == parent) {
        @autoreleasepool {
            double now = NSProcessInfo.processInfo.systemUptime;
            if (now >= nextCheck) {
                // Only the immediately preceding write can cover this maintenance
                // check. A late wake or an idle poll needs a fresh description.
                if (((!checkedForFrame || now - nextCheck >= .08) && !dbTapMatches(route.tap, owners, uuid)) ||
                    !ownsAggregate(route.aggregate, uid, expectedTaps)) { failed = 4; break; }
                bool reading = dbNumber(route.aggregate, kAudioDevicePropertyDeviceIsRunningSomewhere) != 0;
                if (!reading && player) {
                    DBAudioStreamClose(player);
                    DBAudioFIFOFree(fifo);
                    player = NULL;
                    fifo = NULL;
                }
                if (reading && !player) {
                    int32_t error = 0;
                    fifo = DBAudioFIFOCreate(1);
                    if (!fifo || !(player = DBAudioOpenPlayer(carrier.UTF8String, fifo, NULL, 1, &error))) {
                        failed = 5;
                        break;
                    }
                }
                if (player && !DBAudioStreamHealthy(player)) { failed = 6; break; }
                uint8_t status = reading ? 2 : 1;
                if (send(STDIN_FILENO, &status, 1, MSG_DONTWAIT) < 0 && errno != EAGAIN && errno != ENOBUFS) break;
                nextCheck = now + .08;
            }
            checkedForFrame = false;
            struct pollfd fd = {STDIN_FILENO, POLLIN, 0};
            int result = poll(&fd, 1, 80);
            if (result < 0 && errno == EINTR) continue;
            if (!result) continue;
            if (result < 0 || fd.revents & (POLLERR | POLLHUP | POLLNVAL)) break;
            int16_t samples[480];
            ssize_t count = recv(STDIN_FILENO, samples, sizeof(samples), 0);
            if (count == 1 && *(uint8_t *)samples == 0) break;
            if (count == 1 && *(uint8_t *)samples == 1) {
                // Do not replay samples buffered before mute or a source change.
                if (player) {
                    DBAudioStreamClose(player);
                    DBAudioFIFOFree(fifo);
                    player = NULL;
                    fifo = NULL;
                    nextCheck = 0;
                }
                continue;
            }
            if (count != sizeof(samples)) { failed = 7; break; }
            if (!player) continue;
            if (!dbTapMatches(route.tap, owners, uuid)) { failed = 8; break; }
            DBAudioFIFOWrite(fifo, samples, 480);
            checkedForFrame = true;
        }
    }
    if (player) DBAudioStreamClose(player);
    if (fifo) DBAudioFIFOFree(fifo);
    dbDestroyTap(&route);
    return failed;
}

int32_t DBAudioPublisherMain(void) {
    @autoreleasepool {
        pid_t parent = getppid();
        if (!checkParent(parent)) return 1;
        int lock = acquireLock();
        if (lock < 0) return 2;
        int result = publish(parent);
        close(lock);
        return result;
    }
}

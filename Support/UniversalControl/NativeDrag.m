// Runs as the logged-in user, never as the privileged keyboard service.
// Own the native switch only for the lifetime of a pipe from BetterGestures.
#import "NativeDragPlatform.h"
#import <notify.h>
#import <os/log.h>
#import <poll.h>
#import <signal.h>
#import <sys/file.h>
#import <sys/stat.h>
#import <unistd.h>

// Missing flags must stay missing after a temporary Mac-wide change.
static NSArray<NSNumber *> *snapshot(void) {
    return @[@(readDragPreference(BuiltInDrag)), @(readDragPreference(BluetoothDrag)),
             @(readDragPreference(HostDrag))];
}

static BOOL validSnapshot(NSArray *values) {
    if (![values isKindOfClass:NSArray.class] || values.count != 3) return NO;
    for (id flag in values) {
        if (![@[@(DragMissing), @0, @1] containsObject:flag]) return NO;
    }
    return [values[BuiltInDrag] integerValue] == 1;
}

static void pump(void) {
    @autoreleasepool { [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]]; }
}

static BOOL restore(id<DragSettings> settings, NSURL *file, NSArray<NSNumber *> *saved) {
    if (!validSnapshot(saved)) return NO;
    // If another dragging style has been selected while away, leave it alone.
    if (readDragPreference(OtherDraggingStyle) != 1) {
        for (unsigned i = 0; i < 3; ++i) {
            if (!settings.threeFingerDrag) [settings setThreeFingerDrag:YES];
            BOOL bluetooth = restoreDragPreference(BluetoothDrag, saved[BluetoothDrag].integerValue);
            BOOL host = restoreDragPreference(HostDrag, saved[HostDrag].integerValue);
            // Leave the journal for a fresh recovery process on either failure.
            if (!bluetooth || !host) return NO;
            pump();
            if (settings.threeFingerDrag && [snapshot() isEqual:saved]) break;
        }
        if (!settings.threeFingerDrag || ![snapshot() isEqual:saved]) return NO;
    }
    return [NSFileManager.defaultManager removeItemAtURL:file error:nil];
}

static volatile sig_atomic_t stopping;
static void finish(int sig) { (void)sig; stopping = 1; }

static BOOL pointerAway(int token) {
    uint64_t bits = 0;
    return notify_get_state(token, &bits) == NOTIFY_STATUS_OK && bits < 4 && (bits & 2);
}

// No polling while idle. Either the parent closing its pipe or the pointer
// returning to the Mac ends the override, including after a parent crash.
static BOOL stillAway(int token, int changes, int timeout) {
    struct pollfd sources[] = {{ STDIN_FILENO, POLLIN, 0 }, { changes, POLLIN, 0 }};
    int ready = poll(sources, 2, timeout);
    if (ready < 0 || stopping || sources[0].revents || (sources[1].revents & ~POLLIN)) return NO;
    if (sources[1].revents & POLLIN) {
        uint32_t note = 0;
        if (read(changes, &note, sizeof(note)) != sizeof(note)) return NO;
    }
    return pointerAway(token);
}

static int run(BOOL recoverOnly) {
    if (getuid() == 0 || getuid() != geteuid()) return 1;
    struct stat input;
    if (!recoverOnly && (fstat(STDIN_FILENO, &input) || !S_ISFIFO(input.st_mode))) return 1;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *directory = dragSupportDirectory();
    NSURL *file = [directory URLByAppendingPathComponent:@"NativeDragRestore.plist"];
    if (recoverOnly && ![fm fileExistsAtPath:file.path]) return 0;
    if (![fm createDirectoryAtURL:directory withIntermediateDirectories:YES
                       attributes:@{NSFilePosixPermissions: @0700} error:nil]) return 2;
    int lock = open(directory.fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (lock < 0 || flock(lock, LOCK_EX)) return 2;
    id<DragSettings> settings = settingsBackend();
    if (!settings) return 3;
    if ([fm fileExistsAtPath:file.path]) {
        NSArray *previous = [NSArray arrayWithContentsOfURL:file error:nil];
        if (!restore(settings, file, previous)) return 4;
    }
    if (recoverOnly || !settings.threeFingerDrag ||
        readDragPreference(OtherDraggingStyle) == 1) return 0;
    int token = -1, changes = -1;
    NSString *name = dragFocusName();
    if (notify_register_file_descriptor(name.UTF8String, &changes, 0, &token) != NOTIFY_STATUS_OK) return 5;
    NSArray *saved = snapshot();
    if (!validSnapshot(saved) || !stillAway(token, changes, 0)) return 0;
    if (![saved writeToURL:file error:nil]) return 6;
    os_log_t log = os_log_create("dev.ozberk.BetterGestures", "native-drag");
    int result = 0;
    @try {
        if (stillAway(token, changes, 0)) {
            [settings setThreeFingerDrag:NO];
            // Allow delayed preference propagation without holding the
            // switch off after a quick return or a request to stop.
            result = 7;
            for (unsigned attempt = 0; attempt < 30; ++attempt) {
                pump();
                if (!stillAway(token, changes, 0)) {
                    result = 0;
                    break;
                }
                if (!settings.threeFingerDrag && [snapshot() isEqual:@[@0,@0,@0]]) {
                    result = 0;
                    os_log_debug(log, "Suspended macOS three-finger drag");
                    while (!stopping && stillAway(token, changes, -1)) {}
                    break;
                }
            }
        }
    } @finally {
        if (!restore(settings, file, saved)) result = 8;
        else os_log_debug(log, "Released macOS three-finger drag override");
        notify_cancel(token);
    }
    return result;
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc != 2 || (strcmp(argv[1], "--hold") && strcmp(argv[1], "--recover"))) return 1;
        struct sigaction action = {0};
        action.sa_handler = finish;
        sigaction(SIGTERM, &action, NULL);
        sigaction(SIGINT, &action, NULL);
        sigaction(SIGHUP, &action, NULL);
        return run(!strcmp(argv[1], "--recover"));
    }
}

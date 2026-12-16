// Replaces NativeDragPlatform.m at link time. Only this fixture knows about
// the marker files. The production app has no test mode or injected paths.
#import "NativeDragPlatform.h"
#import <signal.h>
#import <unistd.h>

static BOOL marker(NSString *name) {
    return [NSFileManager.defaultManager fileExistsAtPath:name];
}

static NSString *flags(void) {
    NSString *text = [NSString stringWithContentsOfFile:@"values" encoding:NSUTF8StringEncoding error:nil];
    if (text.length != 3) abort();
    return text;
}

static void save(NSString *text) {
    if (![text writeToFile:@"values" atomically:YES encoding:NSUTF8StringEncoding error:nil]) abort();
}

@interface FixtureSettings : NSObject <DragSettings>
@end
@implementation FixtureSettings
- (BOOL)threeFingerDrag { return readDragPreference(BuiltInDrag) == 1; }
- (void)setThreeFingerDrag:(BOOL)enabled {
    if (!enabled && marker(@"failure")) return;
    save(enabled ? @"111" : @"000");
    if (marker(@"trace")) {
        NSString *trace = [NSString stringWithContentsOfFile:@"trace" encoding:NSUTF8StringEncoding error:nil];
        NSString *next = [trace stringByAppendingString:enabled ? @"1" : @"0"];
        if (![next writeToFile:@"trace" atomically:YES encoding:NSUTF8StringEncoding error:nil]) abort();
        // Exit at the worst point, with the switch already off and no cleanup.
        if ([next isEqualToString:@"0"]) kill(getpid(), SIGKILL);
    }
}
@end

id<DragSettings> settingsBackend(void) { return [FixtureSettings new]; }

NSInteger readDragPreference(DragPreference preference) {
    if (preference == OtherDraggingStyle) return marker(@"manual");
    switch ([flags() characterAtIndex:preference]) {
        case '1': return 1;
        case '0': return 0;
        case '-': return DragMissing;
        default: return DragInvalid;
    }
}

BOOL restoreDragPreference(DragPreference preference, NSInteger original) {
    NSMutableString *text = [flags() mutableCopy];
    NSString *flag = original == DragMissing ? @"-" : original ? @"1" : @"0";
    [text replaceCharactersInRange:NSMakeRange(preference, 1) withString:flag];
    save(text);
    // Simulate a cache that agrees with the request even though persistence failed.
    return !marker(preference == BluetoothDrag ? @"bluetooth-sync-failure" : @"host-sync-failure");
}

NSURL *dragSupportDirectory(void) {
    return [NSURL fileURLWithPath:@"isolated" isDirectory:YES];
}

NSString *dragFocusName(void) {
    return [NSString stringWithFormat:@"user.uid.%u.dev.ozberk.BetterGestures.Fixture.%d", getuid(), getppid()];
}

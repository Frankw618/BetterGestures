#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#include <unistd.h>

// All generated keys are consumed here. No fixture shortcut reaches an app menu.
static const uint64_t eventPrefix = 0x4247462800000000ULL;
static NSString *directory;
static FILE *receipts;
static NSDictionary *request;
static BOOL isHost;
static NSWindow *normalWindow, *siblingWindow, *sheetWindow;
static NSPanel *panel;
static NSRunningApplication *previous;
static BOOL terminating;

@interface AcceptancePanel : NSPanel @end
@implementation AcceptancePanel
- (BOOL)canBecomeKeyWindow { return YES; }
- (BOOL)canBecomeMainWindow { return NO; }
@end

@interface AcceptanceView : NSView @end
@implementation AcceptanceView
- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)isAccessibilityElement { return YES; }
- (NSString *)accessibilityRole { return NSAccessibilityGroupRole; }
- (NSString *)accessibilityLabel { return @"Focus acceptance custom responder"; }
@end

static NSString *path(NSString *name) { return [directory stringByAppendingPathComponent:name]; }
static NSDictionary *readJSON(NSString *name) {
    NSData *data = [NSData dataWithContentsOfFile:path(name)];
    return data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
}
static void writeJSON(NSString *name, NSDictionary *value) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:value options:NSJSONWritingSortedKeys error:nil];
    [data writeToFile:path(name) options:NSDataWritingAtomic error:nil];
}
static void appendReceipt(NSDictionary *value) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:value options:NSJSONWritingSortedKeys error:nil];
    if (data) { fwrite(data.bytes, 1, data.length, receipts); fputc('\n', receipts); fflush(receipts); }
}
static NSTextField *field(NSWindow *window) {
    NSTextField *view = [[NSTextField alloc] initWithFrame:NSMakeRect(20, 36, 300, 28)];
    view.stringValue = @"Controlled receiver — generated keys are swallowed";
    [window.contentView addSubview:view];
    return view;
}
static NSWindow *newWindow(NSRect rect, NSString *title) {
    NSWindow *window = [[NSWindow alloc] initWithContentRect:rect
        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable backing:NSBackingStoreBuffered defer:NO];
    window.title = title;
    window.releasedWhenClosed = NO;
    window.animationBehavior = NSWindowAnimationBehaviorNone;
    return window;
}
static void clearWindows(void) {
    if (normalWindow.attachedSheet) [normalWindow endSheet:normalWindow.attachedSheet];
    for (NSWindow *window in @[normalWindow, siblingWindow, sheetWindow, panel]) [window orderOut:nil];
}

static NSRunningApplication *fixtureApplication(pid_t pid) {
    NSRunningApplication *application = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
    NSString *bundle = application.bundleURL.URLByStandardizingPath.path;
    if ([bundle isEqualToString:path(@"Host.app")] || [bundle isEqualToString:path(@"Receiver.app")]) return application;
    return nil;
}

static void publishReady(NSDictionary *value, NSWindow *target, NSView *pointView, NSDate *deadline) {
    if (![request[@"trial"] isEqual:value[@"trial"]]) return;
    NSString *scenario = value[@"scenario"];
    NSWindow *expected = [scenario isEqualToString:@"sibling"] ? siblingWindow : target;
    pid_t desiredForeground = [scenario isEqualToString:@"panel"] ? [readJSON(@"host.json")[@"pid"] intValue] : getpid();
    NSRect inWindow = [pointView convertRect:pointView.bounds toView:nil];
    NSRect screen = [target convertRectToScreen:inWindow];
    NSPoint screenPoint = NSMakePoint(NSMidX(screen), NSMidY(screen));
    NSInteger hitWindow = [NSWindow windowNumberAtPoint:screenPoint belowWindowWithWindowNumber:0];
    BOOL settled = NSApp.keyWindow == expected &&
        NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier == desiredForeground &&
        hitWindow == target.windowNumber;
    if (!settled && deadline.timeIntervalSinceNow > 0) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            // Dismissing a previous sheet can resign key status on a later main-loop turn.
            // Retry only fixture setup, without activating the nonactivating panel's app.
            if (NSApp.keyWindow != expected &&
                NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier == desiredForeground) {
                [expected makeKeyWindow];
                if (expected == target) {
                    [target makeFirstResponder:[scenario isEqualToString:@"empty"] ? nil : pointView];
                }
            }
            publishReady(value, target, pointView, deadline);
        });
        return;
    }
    CGFloat quartzY = CGDisplayBounds(CGMainDisplayID()).size.height - NSMidY(screen);
    writeJSON(@"ready.json", @{@"trial": value[@"trial"], @"scenario": scenario,
        @"pid": @(getpid()), @"window": @(target.windowNumber), @"setupReady": @(settled),
        @"keyWindow": @(NSApp.keyWindow.windowNumber), @"expectedKeyWindow": @(expected.windowNumber),
        @"expectedIsKeyWindow": @(expected.isKeyWindow),
        @"hitWindow": @(hitWindow),
        @"foregroundPID": @(NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier),
        @"expectedForegroundPID": @(desiredForeground), @"x": @(NSMidX(screen)), @"y": @(quartzY)});
}

static void setup(NSDictionary *value) {
    request = value;
    clearWindows();
    NSString *scenario = value[@"scenario"];
    NSWindow *target = normalWindow;
    NSView *pointView = normalWindow.contentView;
    normalWindow.contentView = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 360, 150)];
    if ([scenario isEqualToString:@"panel"]) {
        target = panel;
        panel.contentView = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 360, 150)];
        pointView = field(panel);
        [panel orderFrontRegardless];
        [panel makeKeyWindow];
        [panel makeFirstResponder:pointView];
    } else {
        [normalWindow makeKeyAndOrderFront:nil];
        if ([scenario isEqualToString:@"sheet"]) {
            sheetWindow.contentView = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 360, 120)];
            pointView = field(sheetWindow);
            [NSAnimationContext beginGrouping];
            NSAnimationContext.currentContext.duration = 0;
            [normalWindow beginSheet:sheetWindow completionHandler:nil];
            [NSAnimationContext endGrouping];
            target = sheetWindow;
            [sheetWindow makeKeyWindow];
            [sheetWindow makeFirstResponder:pointView];
        } else if ([scenario isEqualToString:@"empty"]) {
            pointView = normalWindow.contentView;
            [normalWindow makeFirstResponder:nil];
        } else if ([scenario isEqualToString:@"custom"]) {
            AcceptanceView *view = [[AcceptanceView alloc] initWithFrame:NSMakeRect(15, 20, 330, 100)];
            [normalWindow.contentView addSubview:view];
            pointView = view;
            [normalWindow makeFirstResponder:view];
        } else {
            pointView = field(normalWindow);
            [normalWindow makeFirstResponder:pointView];
            if ([scenario isEqualToString:@"sibling"]) [siblingWindow makeKeyAndOrderFront:nil];
        }
    }
    publishReady(value, target, pointView, [NSDate dateWithTimeIntervalSinceNow:1]);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc != 3) return 2;
        directory = [NSString stringWithUTF8String:argv[1]];
        isHost = strcmp(argv[2], "host") == 0;
        NSApplication *app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyRegular];
        NSDictionary *original = readJSON(@"original-foreground.json");
        NSRunningApplication *originalApplication = [NSRunningApplication runningApplicationWithProcessIdentifier:[original[@"pid"] intValue]];
        if ([originalApplication.bundleURL.URLByStandardizingPath.path isEqualToString:original[@"bundleURL"]]) previous = originalApplication;
        NSScreen *screen = NSScreen.mainScreen;
        NSRect visible = screen.visibleFrame;
        CGFloat width = 360, x = NSMidX(visible) - width / 2, y = NSMidY(visible) - 75;
        normalWindow = newWindow(NSMakeRect(x, y, width, 150), isHost ? @"BetterGestures · Focus test host" : @"BetterGestures · Focus test receiver");
        if (isHost) {
            [field(normalWindow) setStringValue:@"Host stays active while another process owns panel focus"];
            [app finishLaunching];
            [normalWindow makeKeyAndOrderFront:nil];
            [app activate];
            writeJSON(@"host.json", @{@"pid": @(getpid()), @"previousPID": @(previous.processIdentifier)});
        } else {
            receipts = fopen(path(@"receipts.jsonl").fileSystemRepresentation, "a");
            if (!receipts) return 3;
            siblingWindow = newWindow(NSMakeRect(x + width + 12 < NSMaxX(visible) - 180 ? x + width + 12 : x - 192, y, 180, 100), @"Same-process sibling");
            field(siblingWindow);
            sheetWindow = newWindow(NSMakeRect(x, y, width, 120), @"Controlled sheet");
            panel = [[AcceptancePanel alloc] initWithContentRect:NSMakeRect(x, y, width, 150)
                styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskNonactivatingPanel
                backing:NSBackingStoreBuffered defer:NO];
            panel.title = @"Nonactivating panel · separate process";
            panel.releasedWhenClosed = NO;
            panel.animationBehavior = NSWindowAnimationBehaviorNone;
            panel.hidesOnDeactivate = NO;
            panel.becomesKeyOnlyIfNeeded = NO;
            panel.level = NSFloatingWindowLevel;
            [app finishLaunching];
            writeJSON(@"receiver.json", @{@"pid": @(getpid())});
            [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown | NSEventMaskKeyUp | NSEventMaskFlagsChanged
                handler:^NSEvent *(NSEvent *event) {
                CGEventRef cg = event.CGEvent;
                uint64_t tag = cg ? CGEventGetIntegerValueField(cg, kCGEventSourceUserData) : 0;
                if ((tag & 0xffffffff00000000ULL) != eventPrefix) return event;
                appendReceipt(@{@"trial": @(tag & 0xffffffffULL), @"type": @(event.type),
                    @"window": @(event.windowNumber), @"keyWindow": @(NSApp.keyWindow.windowNumber),
                    @"keyCode": @(event.keyCode), @"flags": @(event.modifierFlags),
                    @"sourcePID": @(CGEventGetIntegerValueField(cg, kCGEventSourceUnixProcessID)),
                    @"foregroundPID": @(NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier),
                    @"uptime": @(NSProcessInfo.processInfo.systemUptime)});
                return nil;
            }];
        }
        __block NSInteger last = -1, lastYield = -1, lastActivate = -1;
        NSDate *limit = [NSDate dateWithTimeIntervalSinceNow:90];
        [NSTimer scheduledTimerWithTimeInterval:0.01 repeats:YES block:^(NSTimer *timer) {
            if ([[NSFileManager defaultManager] fileExistsAtPath:path(@"done")] || limit.timeIntervalSinceNow <= 0) {
                if (terminating) return;
                terminating = YES;
                if (NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier == getpid() && previous && !previous.terminated) {
                    [app yieldActivationToApplication:previous];
                    BOOL allowed = [previous activateFromApplication:NSRunningApplication.currentApplication options:0];
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 150 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                        writeJSON(@"restoration.json", @{@"fromPID": @(getpid()), @"expectedPID": @(previous.processIdentifier),
                            @"requestAllowed": @(allowed), @"foregroundPID": @(NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier)});
                        [app terminate:nil];
                    });
                } else {
                    [app terminate:nil];
                }
                return;
            }
            NSDictionary *activation = readJSON(@"activation.json");
            NSInteger activationTrial = [activation[@"trial"] integerValue];
            pid_t desiredPID = [activation[@"pid"] intValue];
            NSRunningApplication *desired = fixtureApplication(desiredPID);
            if (activation && desired && NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier == getpid() && desiredPID != getpid() && activationTrial != lastYield) {
                lastYield = activationTrial;
                [app yieldActivationToApplication:desired];
                writeJSON(@"activation-yielded.json", @{@"trial": @(activationTrial), @"fromPID": @(getpid()), @"toPID": @(desiredPID)});
            }
            if (activation && desiredPID == getpid() && activationTrial != lastActivate) {
                NSDictionary *yielded = readJSON(@"activation-yielded.json");
                if ([yielded[@"trial"] integerValue] == activationTrial && [yielded[@"toPID"] intValue] == getpid()) {
                    NSRunningApplication *donor = fixtureApplication([yielded[@"fromPID"] intValue]);
                    if (donor) {
                        lastActivate = activationTrial;
                        [NSRunningApplication.currentApplication activateFromApplication:donor options:0];
                        [normalWindow makeKeyAndOrderFront:nil];
                    }
                } else if (NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier == getpid()) {
                    lastActivate = activationTrial;
                    [normalWindow makeKeyAndOrderFront:nil];
                }
            }
            if (!isHost) {
                NSDictionary *value = readJSON(@"request.json");
                NSInteger trial = [value[@"trial"] integerValue];
                if (value && trial != last) { last = trial; setup(value); }
            }
        }];
        [app run];
        if (receipts) fclose(receipts);
    }
    return 0;
}

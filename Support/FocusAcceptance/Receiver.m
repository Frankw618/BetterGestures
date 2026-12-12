#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#include <unistd.h>
#include <time.h>

// All generated keys are consumed here. No fixture shortcut reaches an app menu.
static const uint64_t eventPrefix = 0x4247462900000000ULL;
static NSString *directory;
static FILE *receipts;
static NSDictionary *request;
static BOOL isHost;
static NSWindow *normalWindow, *siblingWindow, *sheetWindow;
static NSPanel *panel;
static NSModalSession modalSession;
static NSRunningApplication *previous;
static BOOL terminating;

static BOOL noFocusedElement(void) { return [request[@"scenario"] hasPrefix:@"noValue"]; }
static BOOL blocksTargetFocus(void) {
    NSString *scenario = request[@"scenario"];
    return scenario && [@[@"noValue-blocked", @"noValue-sheet-parent", @"noValue-panel-sibling"] containsObject:scenario];
}
static BOOL panelScenario(NSString *scenario) {
    return [@[@"panel", @"noValue-panel", @"noValue-panel-t"] containsObject:scenario];
}
static BOOL siblingScenario(NSString *scenario) {
    return [scenario isEqualToString:@"sibling"] || [scenario isEqualToString:@"noValue-sibling"] ||
        [scenario isEqualToString:@"noValue-blocked"];
}

// Exercise the real AppKit AX server. The sender independently verifies the system-wide
// and application AX errors; returning nil here alone never counts as a reproduced noValue.
@interface AcceptanceApplication : NSApplication @end
@implementation AcceptanceApplication
- (id)accessibilityApplicationFocusedUIElement {
    return noFocusedElement() ? nil : [super accessibilityApplicationFocusedUIElement];
}
- (NSArray *)accessibilityWindows {
    if ([request[@"scenario"] isEqualToString:@"noValue-unlisted"]) return nil;
    return [super accessibilityWindows];
}
@end

@interface AcceptanceWindow : NSWindow @end
@implementation AcceptanceWindow
- (BOOL)canBecomeKeyWindow { return self == normalWindow && blocksTargetFocus() ? NO : [super canBecomeKeyWindow]; }
- (BOOL)canBecomeMainWindow { return self == normalWindow && blocksTargetFocus() ? NO : [super canBecomeMainWindow]; }
@end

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
    NSWindow *window = [[AcceptanceWindow alloc] initWithContentRect:rect
        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable backing:NSBackingStoreBuffered defer:NO];
    window.title = title;
    window.releasedWhenClosed = NO;
    window.animationBehavior = NSWindowAnimationBehaviorNone;
    return window;
}
static void endModalSession(void) {
    if (modalSession) {
        [NSApp endModalSession:modalSession];
        modalSession = NULL;
    }
}
static void clearWindows(void) {
    endModalSession();
    if (normalWindow.attachedSheet) [normalWindow endSheet:normalWindow.attachedSheet];
    for (NSWindow *window in @[normalWindow, siblingWindow, sheetWindow, panel]) [window orderOut:nil];
}

static NSRunningApplication *fixtureApplication(pid_t pid) {
    NSRunningApplication *application = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
    NSString *bundle = application.bundleURL.URLByStandardizingPath.path;
    if ([bundle isEqualToString:path(@"Host.app")] || [bundle isEqualToString:path(@"Receiver.app")]) return application;
    return nil;
}

static void publishReady(NSDictionary *value, NSWindow *target, NSView *pointView, NSDate *deadline, BOOL confirmed) {
    if (![request[@"trial"] isEqual:value[@"trial"]]) return;
    NSString *scenario = value[@"scenario"];
    NSWindow *expected = siblingScenario(scenario) ? siblingWindow : target;
    if ([scenario isEqualToString:@"noValue-sheet-parent"]) expected = sheetWindow;
    if ([scenario isEqualToString:@"noValue-panel-sibling"]) expected = panel;
    pid_t desiredForeground = panelScenario(scenario) ? [readJSON(@"host.json")[@"pid"] intValue] : getpid();
    NSRect inWindow = [pointView convertRect:pointView.bounds toView:nil];
    NSRect screen = [target convertRectToScreen:inWindow];
    NSPoint screenPoint = NSMakePoint(NSMidX(screen), NSMidY(screen));
    NSInteger hitWindow = [NSWindow windowNumberAtPoint:screenPoint belowWindowWithWindowNumber:0];
    BOOL settled = NSApp.keyWindow == expected &&
        (![scenario isEqualToString:@"noValue-modal"] || NSApp.modalWindow == target) &&
        NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier == desiredForeground &&
        hitWindow == target.windowNumber;
    if (settled && siblingScenario(scenario) && !confirmed && deadline.timeIntervalSinceNow > 0) {
        // An earlier order-out can assign key status again on a later run-loop turn.
        // Validate the setup twice before the sender starts measuring the gesture.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 45 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            publishReady(value, target, pointView, deadline, YES);
        });
        return;
    }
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
            publishReady(value, target, pointView, deadline, NO);
        });
        return;
    }
    CGFloat quartzY = CGDisplayBounds(CGMainDisplayID()).size.height - NSMidY(screen);
    writeJSON(@"ready.json", @{@"trial": value[@"trial"], @"scenario": scenario,
        @"pid": @(getpid()), @"window": @(target.windowNumber), @"setupReady": @(settled),
        @"keyWindow": @(NSApp.keyWindow.windowNumber), @"expectedKeyWindow": @(expected.windowNumber),
        @"modalWindow": @(NSApp.modalWindow.windowNumber),
        @"expectedIsKeyWindow": @(expected.isKeyWindow),
        @"hitWindow": @(hitWindow),
        @"foregroundPID": @(NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier),
        @"expectedForegroundPID": @(desiredForeground), @"x": @(NSMidX(screen)), @"y": @(quartzY),
        @"localX": @(NSMidX(inWindow)), @"localY": @(NSMidY(inWindow))});
}

static void setup(NSDictionary *value) {
    request = value;
    clearWindows();
    NSString *scenario = value[@"scenario"];
    NSWindow *target = normalWindow;
    NSView *pointView;
    normalWindow.contentView = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 360, 150)];
    if (panelScenario(scenario)) {
        target = panel;
        [panel setFrame:normalWindow.frame display:NO];
        panel.contentView = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 360, 150)];
        pointView = field(panel);
        [panel orderFrontRegardless];
        [panel makeKeyWindow];
        [panel makeFirstResponder:pointView];
    } else {
        // Do not enqueue two competing key-window transitions during sibling setup.
        if (siblingScenario(scenario)) [normalWindow orderFront:nil];
        else [normalWindow makeKeyAndOrderFront:nil];
        if ([@[@"sheet", @"noValue-sheet-parent", @"noValue-sheet"] containsObject:scenario]) {
            sheetWindow.contentView = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 360, 120)];
            pointView = field(sheetWindow);
            [NSAnimationContext beginGrouping];
            NSAnimationContext.currentContext.duration = 0;
            [normalWindow beginSheet:sheetWindow completionHandler:nil];
            [NSAnimationContext endGrouping];
            target = sheetWindow;
            [sheetWindow makeKeyWindow];
            [sheetWindow makeFirstResponder:pointView];
            if ([scenario isEqualToString:@"noValue-sheet-parent"]) {
                target = normalWindow;
                pointView = [[NSView alloc] initWithFrame:NSMakeRect(10, 2, 20, 12)];
                [normalWindow.contentView addSubview:pointView];
            }
        } else if ([scenario isEqualToString:@"noValue-modal"]) {
            target = siblingWindow;
            pointView = target.contentView.subviews.firstObject;
            [target makeKeyAndOrderFront:nil];
            [target makeFirstResponder:pointView];
            modalSession = [NSApp beginModalSessionForWindow:target];
        } else if ([scenario isEqualToString:@"noValue-panel-sibling"]) {
            pointView = field(normalWindow);
            [panel setFrameOrigin:NSMakePoint(normalWindow.frame.origin.x, normalWindow.frame.origin.y + 220)];
            [panel orderFrontRegardless];
            [panel makeKeyWindow];
            [panel makeFirstResponder:panel.contentView.subviews.firstObject];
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
            if (siblingScenario(scenario)) [siblingWindow makeKeyAndOrderFront:nil];
        }
    }
    publishReady(value, target, pointView, [NSDate dateWithTimeIntervalSinceNow:1], NO);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc != 3) return 2;
        directory = [NSString stringWithUTF8String:argv[1]];
        isHost = strcmp(argv[2], "host") == 0;
        NSApplication *app = [AcceptanceApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyRegular];
        NSDictionary *original = readJSON(@"original-foreground.json");
        NSRunningApplication *originalApplication = [NSRunningApplication runningApplicationWithProcessIdentifier:[original[@"pid"] intValue]];
        if ([originalApplication.bundleURL.URLByStandardizingPath.path isEqualToString:original[@"bundleURL"]]) previous = originalApplication;
        NSScreen *screen = NSScreen.mainScreen;
        NSRect visible = screen.visibleFrame;
        CGFloat width = 360, x = NSMidX(visible) - width / 2, y = NSMidY(visible) - 75;
        normalWindow = newWindow(NSMakeRect(x, y, width, 150), isHost ? @"BetterGestures · Focus test host" : @"BetterGestures · Focus test receiver");
        siblingWindow = newWindow(NSMakeRect(x + width + 12 < NSMaxX(visible) - 180 ? x + width + 12 : x - 192, y, 180, 100), @"Same-process sibling");
        field(siblingWindow);
        sheetWindow = newWindow(NSMakeRect(x, y, width, 120), @"Controlled sheet");
        NSRect panelRect = isHost ? NSMakeRect(x, y + 210, width, 100) : NSMakeRect(x, y, width, 150);
        panel = [[AcceptancePanel alloc] initWithContentRect:panelRect
            styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskNonactivatingPanel
            backing:NSBackingStoreBuffered defer:NO];
        panel.title = @"Nonactivating panel · separate process";
        panel.releasedWhenClosed = NO;
        panel.animationBehavior = NSWindowAnimationBehaviorNone;
        panel.hidesOnDeactivate = NO;
        panel.becomesKeyOnlyIfNeeded = NO;
        panel.level = NSFloatingWindowLevel;
        field(panel);
        receipts = fopen(path(isHost ? @"host-receipts.jsonl" : @"receipts.jsonl").fileSystemRepresentation, "a");
        if (!receipts) return 3;
        if (isHost) {
            [field(normalWindow) setStringValue:@"Host stays active while another process owns panel focus"];
            [app finishLaunching];
            [normalWindow makeKeyAndOrderFront:nil];
            [app activate];
            writeJSON(@"host.json", @{@"pid": @(getpid()), @"previousPID": @(previous.processIdentifier)});
        } else {
            [app finishLaunching];
            writeJSON(@"receiver.json", @{@"pid": @(getpid())});
        }
        [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown | NSEventMaskKeyUp | NSEventMaskFlagsChanged |
                NSEventMaskLeftMouseDown | NSEventMaskLeftMouseUp
                handler:^NSEvent *(NSEvent *event) {
                uint64_t monitorEntry = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
                CGEventRef cg = event.CGEvent;
                uint64_t tag = cg ? CGEventGetIntegerValueField(cg, kCGEventSourceUserData) : 0;
                if ((tag & 0xffffffff00000000ULL) != eventPrefix) return event;
                BOOL click = event.type == NSEventTypeLeftMouseDown || event.type == NSEventTypeLeftMouseUp;
                appendReceipt(@{@"trial": @(tag & 0xffffffffULL), @"type": @(event.type),
                    @"window": @(event.windowNumber), @"keyWindow": @(NSApp.keyWindow.windowNumber), @"receiverPID": @(getpid()),
                    @"keyCode": @(click ? -1 : event.keyCode), @"clickCount": @(click ? event.clickCount : 0),
                    @"flags": @(event.modifierFlags),
                    @"sourcePID": @(CGEventGetIntegerValueField(cg, kCGEventSourceUnixProcessID)),
                    @"foregroundPID": @(NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier),
                    @"uptime": @(NSProcessInfo.processInfo.systemUptime), @"monitorEntryNS": @(monitorEntry)});
                return nil;
            }];
        __block NSInteger last = -1, lastYield = -1, lastActivate = -1, lastHostRequest = -1, lastAudit = -1;
        NSDate *limit = [NSDate dateWithTimeIntervalSinceNow:180];
        [NSTimer scheduledTimerWithTimeInterval:0.01 repeats:YES block:^(NSTimer *timer) {
            if ([[NSFileManager defaultManager] fileExistsAtPath:path(@"done")] || limit.timeIntervalSinceNow <= 0) {
                if (terminating) return;
                terminating = YES;
                endModalSession();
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
            // Service AppKit's actual modal session without blocking trial requests or cleanup.
            if (modalSession && [app runModalSession:modalSession] != NSModalResponseContinue) {
                endModalSession();
            }
            NSDictionary *activation = readJSON(@"activation.json");
            NSInteger activationTrial = [activation[@"trial"] integerValue];
            if (modalSession && activation && activationTrial != [request[@"trial"] integerValue]) endModalSession();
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
            } else {
                NSDictionary *value = readJSON(@"host-request.json");
                NSInteger serial = [value[@"serial"] integerValue];
                if (value && serial != lastHostRequest) {
                    lastHostRequest = serial;
                    request = value;
                    if ([value[@"scenario"] isEqualToString:@"noValue-host-panel"]) {
                        [panel orderFrontRegardless];
                        [panel makeKeyWindow];
                        [panel makeFirstResponder:panel.contentView.subviews.firstObject];
                    } else {
                        [panel orderOut:nil];
                    }
                    writeJSON(@"host-ready.json", @{@"serial": @(serial), @"pid": @(getpid()),
                        @"panelWindow": @(panel.windowNumber), @"keyWindow": @(NSApp.keyWindow.windowNumber),
                        @"panelIsKey": @(panel.isKeyWindow),
                        @"foregroundPID": @(NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier)});
                }
            }
            NSDictionary *audit = readJSON(@"audit-request.json");
            NSInteger auditSerial = [audit[@"serial"] integerValue];
            if (audit && auditSerial != lastAudit) {
                lastAudit = auditSerial;
                writeJSON(isHost ? @"host-state.json" : @"receiver-state.json", @{@"serial": @(auditSerial),
                    @"pid": @(getpid()), @"keyWindow": @(NSApp.keyWindow.windowNumber),
                    @"modalWindow": @(NSApp.modalWindow.windowNumber),
                    @"normalWindow": @(normalWindow.windowNumber), @"panelWindow": @(panel.windowNumber),
                    @"panelIsKey": @(panel.isKeyWindow), @"blocksTargetFocus": @(blocksTargetFocus()),
                    @"foregroundPID": @(NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier)});
            }
        }];
        [app run];
        if (receipts) fclose(receipts);
    }
    return 0;
}

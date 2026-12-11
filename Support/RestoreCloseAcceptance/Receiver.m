#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <unistd.h>

static NSString *directory, *role, *behavior;
static NSMutableDictionary<NSString *, NSWindow *> *windows;
static NSMutableDictionary<NSString *, NSDictionary *> *closedWindows;
static NSWindow *sheet;
static NSMutableArray<NSWindow *> *retiredTargets;
static const uint32_t editorPrefix = 0x42474540;
static uint64_t hostClickTag;
static __weak NSWindow *lastKey;
static __weak NSWindow *withdrawingWindow;
static uint64_t withdrawalTag;
static NSInteger delayMS, command, tabCount, activeTab;
static NSInteger generation;
static uint64_t receiptTag;
static NSRunningApplication *priorApp;
static BOOL ending;
static BOOL threeWindows, ambiguousNativeTab, thirdNativeTab;
static double lifetime;

static NSString *file(NSString *name) { return [directory stringByAppendingPathComponent:name]; }
static NSDictionary *readFile(NSString *name) {
    NSData *bytes = [NSData dataWithContentsOfFile:file(name)];
    return bytes ? [NSJSONSerialization JSONObjectWithData:bytes options:0 error:nil] : nil;
}
static void writeFile(NSString *name, NSDictionary *value) {
    NSData *bytes = [NSJSONSerialization dataWithJSONObject:value options:NSJSONWritingSortedKeys error:nil];
    [bytes writeToFile:file(name) options:NSDataWritingAtomic error:nil];
}
static double now(void) { return NSProcessInfo.processInfo.systemUptime; }
static void record(NSString *kind, NSWindow *window, uint64_t tag, NSEvent *keyEvent) {
    NSString *name = [role stringByAppendingString:@"-events.jsonl"];
    FILE *stream = fopen(file(name).fileSystemRepresentation, "a");
    if (!stream) return;
    NSMutableDictionary *event = [@{@"kind":kind, @"id":@(window.windowNumber), @"tag":@(tag),
        @"time":@(now()), @"front":@(NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier),
        @"pid":@(getpid()), @"hidKeys":@(CGEventSourceCounterForEventType(kCGEventSourceStateHIDSystemState,kCGEventKeyDown)),
        @"hidLeft":@(CGEventSourceCounterForEventType(kCGEventSourceStateHIDSystemState,kCGEventLeftMouseDown))} mutableCopy];
    if (keyEvent) {
        event[@"keyCode"] = @(keyEvent.keyCode);
        event[@"flags"] = @(keyEvent.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask);
        event[@"sourcePID"] = @(CGEventGetIntegerValueField(keyEvent.CGEvent,kCGEventSourceUnixProcessID));
    }
    NSData *data = [NSJSONSerialization dataWithJSONObject:event options:NSJSONWritingSortedKeys error:nil];
    fwrite(data.bytes, 1, data.length, stream); fputc('\n', stream); fclose(stream);
}
static void logEvent(NSString *kind, NSWindow *window, uint64_t tag) { record(kind,window,tag,nil); }

@interface TrialWindow : NSWindow
- (void)applyTrialClose:(id)sender;
@end

@implementation TrialWindow
- (void)sendEvent:(NSEvent *)event {
    if (hostClickTag && event.type == NSEventTypeLeftMouseDown && self == windows[@"two"]) {
        NSTextField *field = self.contentView.subviews.firstObject;
        NSPoint point = [field convertPoint:event.locationInWindow fromView:nil];
        if (NSPointInRect(point, field.bounds)) {
            logEvent(@"editorClick", self, hostClickTag);
            hostClickTag = 0;
        }
    }
    if ((event.type == NSEventTypeKeyDown || event.type == NSEventTypeKeyUp) && event.keyCode == 0 && event.CGEvent) {
        uint64_t tag = CGEventGetIntegerValueField(event.CGEvent,kCGEventSourceUserData);
        if ((tag >> 32) == 0x42475239) {
            if (event.type == NSEventTypeKeyDown) logEvent(@"restoredWindowKey",self,tag);
            return;
        }
    }
    [super sendEvent:event];
}
- (BOOL)performKeyEquivalent:(NSEvent *)event {
    CGEventRef cg = event.CGEvent;
    uint64_t tag = cg ? CGEventGetIntegerValueField(cg,kCGEventSourceUserData) : 0;
    if ([behavior isEqual:@"windowHandlerBinding"] && tag >> 32 == 0x42475239 &&
        event.type == NSEventTypeKeyDown && (event.modifierFlags & NSEventModifierFlagCommand) &&
        (event.keyCode == 13 || event.keyCode == 17)) {
        record(@"bindingHandler", self, tag, event);
        return YES;
    }
    if (![behavior hasPrefix:@"windowHandler"] || tag >> 32 != 0x42475239 || event.type != NSEventTypeKeyDown ||
        event.keyCode != 13 || !(event.modifierFlags & NSEventModifierFlagCommand))
        return [super performKeyEquivalent:event];

    // This is the actual AppKit window handling the key equivalent. Delayed app work
    // acts on that captured recipient, even if the frontmost app or key window changes.
    logEvent(@"windowHandler", self, tag);
    if ([behavior isEqual:@"windowHandlerIgnore"]) return YES;
    if ([behavior hasPrefix:@"windowHandlerWithdrawing"] && self == windows[@"two"]) {
        withdrawingWindow = self;
        [windows[@"one"] makeKeyAndOrderFront:nil];
        logEvent(@"withdrawing", self, tag);
        if (![behavior isEqual:@"windowHandlerWithdrawing"]) {
            withdrawalTag = tag;
            return YES; // Wait for the trial to observe the router's read-only retry.
        }
    }
    NSInteger epoch = generation;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delayMS * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        if (epoch != generation) { logEvent(@"resetAfterFailedTrial",self,tag); return; }
        if (withdrawingWindow == self) withdrawingWindow = nil;
        receiptTag = tag;
        [self applyTrialClose:nil];
        receiptTag = 0;
    });
    return YES;
}
- (BOOL)isAccessibilityFocused {
    return [behavior isEqual:@"profile"] ? NO : [super isAccessibilityFocused];
}
- (void)applyTrialClose:(id)sender {
    logEvent(@"handled", self, receiptTag);
    if ([behavior isEqual:@"ignore"]) return;
    if ([behavior isEqual:@"sheet"] || [behavior isEqual:@"windowHandlerWithdrawingSheet"]) {
        sheet = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 140, 60)
            styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:NO];
        sheet.title = @"Save this test document?";
        [self beginSheet:sheet completionHandler:nil];
        logEvent(@"sheet", self, receiptTag);
        return;
    }
    if ([behavior isEqual:@"tab"] && self == windows[@"two"] && tabCount > 1) {
        NSTabView *view = (NSTabView *)self.contentView.subviews.firstObject;
        [view removeTabViewItem:view.selectedTabViewItem];
        tabCount = view.numberOfTabViewItems;
        activeTab = [view.selectedTabViewItem.identifier integerValue];
        logEvent(@"tabClosed", self, receiptTag);
        return;
    }
    NSString *key = [windows allKeysForObject:self].firstObject;
    NSInteger windowID = self.windowNumber;
    [self performClose:nil];
    logEvent(@"closed", self, receiptTag);
    if ([behavior isEqual:@"retainedClose"] || [behavior isEqual:@"windowHandlerRetained"] || [behavior isEqual:@"windowHandlerDelay"]) return;
    if (key && !self.visible) {
        closedWindows[key] = @{@"id":@(windowID), @"visible":@NO, @"minimized":@NO};
        [windows removeObjectForKey:key];
    }
}
@end

// Defer the actual responder-chain action while keeping the application responsive to AX requests.
// This intentionally models an application which chooses the first responder when handling a queued command.
@interface TrialApplication : NSApplication
@end
@implementation TrialApplication
- (NSArray *)accessibilityWindows {
    NSArray *all = [super accessibilityWindows];
    if (!withdrawingWindow) return all;
    NSMutableArray *listed = [all mutableCopy];
    [listed removeObject:withdrawingWindow];
    return listed;
}
- (id)accessibilityApplicationFocusedUIElement {
    return [behavior isEqual:@"profile"] ? nil : [super accessibilityApplicationFocusedUIElement];
}
- (void)sendEvent:(NSEvent *)event {
    CGEventRef cg = event.CGEvent;
    uint64_t tag = cg ? CGEventGetIntegerValueField(cg, kCGEventSourceUserData) : 0;
    if (cg && tag >> 32 == editorPrefix && event.type == NSEventTypeKeyDown)
        record(@"editorKey",self.keyWindow,tag,event);
    if ((tag >> 32) != 0x42475239) { [super sendEvent:event]; return; }
    record(event.type == NSEventTypeKeyDown ? @"down" : (event.type == NSEventTypeKeyUp ? @"up" : @"modifier"), self.keyWindow, tag, event);
    if ([behavior hasPrefix:@"windowHandler"]) {
        [super sendEvent:event];
        return;
    }
    if ((event.type == NSEventTypeKeyDown || event.type == NSEventTypeKeyUp) && event.keyCode == 0) {
        [super sendEvent:event];
        return;
    }
    if (event.type == NSEventTypeKeyDown && event.keyCode == 13 && (event.modifierFlags & NSEventModifierFlagCommand)) {
        logEvent(@"queued", self.keyWindow, tag);
        NSInteger atDispatch = generation;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delayMS * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            if (generation != atDispatch) { logEvent(@"resetAfterFailedTrial",nil,tag); return; }
            receiptTag = tag;
            // Native nil-target resolution reaches whichever window owns the first responder now.
            BOOL delivered = [self sendAction:@selector(applyTrialClose:) to:nil from:self];
            // Some apps complete commands even after deactivation. Model that separately when AppKit
            // has no key window. The recipient follows real key-window notifications, not the test tag.
            if (!delivered && !self.active && !self.keyWindow && lastKey.visible) {
                logEvent(@"inactiveLastKey", lastKey, tag);
                delivered = [self sendAction:@selector(applyTrialClose:) to:lastKey from:self];
            }
            if (!delivered) logEvent(@"unhandled", self.keyWindow, tag);
            receiptTag = 0;
        });
    }
}
@end

static void createWindow(NSInteger index) {
    NSRect available = NSScreen.screens.firstObject.visibleFrame;
    NSInteger row = [role isEqual:@"receiver"] ? 0 : ([role isEqual:@"host"] ? 1 : 2);
    CGFloat height = MIN(110, (available.size.height - 110) / 3);
    CGFloat width = MIN(290, (available.size.width - 90) / (threeWindows ? 3 : 2));
    NSString *key = @[@"one",@"two",@"three",@"four"][index];
    NSRect rect = NSMakeRect(NSMinX(available)+20+index*(width+20),
        NSMaxY(available)-40-(row+1)*(height+32), width,height);
    NSWindowStyleMask style = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable;
    if ([behavior isEqual:@"windowHandlerNativeTabs"]) style |= NSWindowStyleMaskResizable;
    TrialWindow *w = [[TrialWindow alloc] initWithContentRect:rect styleMask:style
        backing:NSBackingStoreBuffered defer:NO];
    w.title = [NSString stringWithFormat:@"Restore test %@ %@", role, key];
    w.releasedWhenClosed = NO; w.animationBehavior = NSWindowAnimationBehaviorNone;
    w.tabbingMode = NSWindowTabbingModeDisallowed;
    NSTextField *f = [[NSTextField alloc] initWithFrame:NSMakeRect(10,20,width-20,26)];
    f.stringValue = w.title; [w.contentView addSubview:f]; [w makeFirstResponder:f];
    windows[key] = w;
    [w orderFrontRegardless];
}

static void resetWindows(BOOL onlyTarget) {
    generation++;
    withdrawingWindow = nil;
    withdrawalTag = 0;
    if (sheet.sheetParent) [sheet.sheetParent endSheet:sheet];
    [sheet orderOut:nil]; sheet = nil;
    for (NSWindow *w in windows.allValues) [w orderOut:nil];
    windows = [NSMutableDictionary dictionary];
    closedWindows = [NSMutableDictionary dictionary];
    retiredTargets = [NSMutableArray array];
    if (!onlyTarget) createWindow(0);
    createWindow(1);
    if (threeWindows) createWindow(2);
    if ([behavior isEqual:@"windowHandlerNativeTabs"]) {
        NSWindow *selected = windows[@"two"], *otherTab = windows[@"three"];
        selected.tabbingMode = otherTab.tabbingMode = NSWindowTabbingModePreferred;
        selected.tabbingIdentifier = otherTab.tabbingIdentifier = @"restore-test-native-tabs";
        [selected addTabbedWindow:otherTab ordered:NSWindowAbove];
        if (thirdNativeTab) {
            createWindow(3);
            NSWindow *fourth = windows[@"four"];
            fourth.tabbingIdentifier = selected.tabbingIdentifier;
            fourth.tabbingMode = NSWindowTabbingModePreferred;
            [selected addTabbedWindow:fourth ordered:NSWindowBelow];
        }
        selected.tabGroup.selectedWindow = selected;
        if (ambiguousNativeTab) {
            createWindow(3);
            NSWindow *unrelated = windows[@"four"];
            unrelated.title = otherTab.title;
            [unrelated setFrame:selected.frame display:YES];
            [unrelated orderOut:nil];
        }
        [selected makeKeyAndOrderFront:nil];
    } else if ([behavior isEqual:@"windowHandlerOverlap"]) {
        [windows[@"one"] setFrame:windows[@"two"].frame display:YES];
        [windows[@"two"] makeKeyAndOrderFront:nil];
    }
    tabCount = 0; activeTab = 0;
    if ([behavior isEqual:@"tab"]) {
        NSView *content = windows[@"two"].contentView;
        for (NSView *subview in content.subviews.copy) [subview removeFromSuperview];
        NSTabView *tabs = [[NSTabView alloc] initWithFrame:content.bounds];
        for (NSInteger i=1; i<=2; i++) {
            NSTabViewItem *item = [[NSTabViewItem alloc] initWithIdentifier:@(i)];
            item.label = [NSString stringWithFormat:@"Sample %ld", (long)i];
            [tabs addTabViewItem:item];
        }
        [content addSubview:tabs]; [tabs selectTabViewItemAtIndex:1];
        tabCount = 2; activeTab = 2;
    }
}
static NSDictionary *snapshot(void) {
    NSMutableDictionary *items = closedWindows.mutableCopy ?: [NSMutableDictionary dictionary];
    for (NSString *key in windows) {
        NSWindow *w = windows[key]; NSRect f = w.frame;
        NSMutableDictionary *row = [@{@"id":@(w.windowNumber), @"visible":@(w.visible), @"minimized":@(w.miniaturized), @"retained":@YES,
            @"x":@(NSMidX(f)), @"y":@(CGDisplayBounds(CGMainDisplayID()).size.height-NSMidY(f))} mutableCopy];
        if ([behavior isEqual:@"windowHandlerNativeTabs"] || [behavior isEqual:@"windowHandlerOverlap"]) {
            NSMutableArray *members = [NSMutableArray array];
            for (NSWindow *member in w.tabbedWindows) [members addObject:@(member.windowNumber)];
            row[@"nativeTabMembers"] = members;
            row[@"frame"] = NSStringFromRect(f);
        }
        if ([key isEqual:@"two"]) {
            NSTextField *field = w.contentView.subviews.firstObject;
            if ([field isKindOfClass:NSTextField.class]) {
                row[@"text"] = field.currentEditor.string ?: field.stringValue;
                row[@"fieldFocused"] = @(field.currentEditor && w.firstResponder == field.currentEditor);
            }
        }
        items[key] = row;
    }
    return @{@"pid":@(getpid()), @"command":@(command), @"time":@(now()), @"windows":items,
        @"front":@(NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier),
        @"key":@(NSApp.keyWindow.windowNumber), @"sheet":@(sheet.sheetParent != nil),
        @"sheetParent":@(sheet.sheetParent.windowNumber), @"sheetNumber":@(sheet.windowNumber),
        @"tabs":@(tabCount), @"activeTab":@(activeTab)};
}
static NSRunningApplication *fixturePID(NSNumber *number) {
    NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:number.intValue];
    NSArray *bundles = @[@"Host.app", @"Receiver.app", @"Third.app"];
    for (NSString *bundle in bundles) if ([app.bundleURL.path isEqual:file(bundle)]) return app;
    return nil;
}
int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc != 3) return 2;
        directory = @(argv[1]); role = @(argv[2]);
        TrialApplication *app = [TrialApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyRegular];
        NSDictionary *original = readFile(@"original.json");
        priorApp = [NSRunningApplication runningApplicationWithProcessIdentifier:[original[@"pid"] intValue]];
        if (![priorApp.bundleURL.path isEqual:original[@"path"]]) priorApp = nil;
        behavior = @"close"; [app finishLaunching]; lifetime = now() + 180;
        [NSNotificationCenter.defaultCenter addObserverForName:NSWindowDidBecomeKeyNotification object:nil queue:nil
            usingBlock:^(NSNotification *note) {
                if ([note.object isKindOfClass:TrialWindow.class]) {
                    lastKey = note.object;
                    logEvent(@"becameKey",lastKey,0);
                }
            }];
        // Give LaunchServices a real window on the Host's initial launch. Starting an
        // empty AppKit process can otherwise leave the original application frontmost.
        if ([role isEqual:@"host"]) {
            resetWindows(NO);
            [windows[@"two"] makeKeyAndOrderFront:nil];
            NSRunningApplication *front = NSWorkspace.sharedWorkspace.frontmostApplication;
            if (app.active || (front && priorApp && front.processIdentifier == priorApp.processIdentifier &&
                [front.bundleURL.path isEqual:priorApp.bundleURL.path])) [app activateIgnoringOtherApps:YES];
        }
        NSString *stateName = [role stringByAppendingString:@"-state.json"];
        NSString *requestName = [role stringByAppendingString:@"-command.json"];
        __block NSInteger lastYield = -1;
        [NSTimer scheduledTimerWithTimeInterval:0.015 repeats:YES block:^(NSTimer *timer) {
            if (ending) return;
            if ([NSFileManager.defaultManager fileExistsAtPath:file(@"done")] || now() >= lifetime) {
                ending = YES;
                if (NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier == getpid() && priorApp && !priorApp.terminated) {
                    [app yieldActivationToApplication:priorApp];
                    [priorApp activateFromApplication:NSRunningApplication.currentApplication options:0];
                }
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,100*NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ [app terminate:nil]; });
                return;
            }
            NSDictionary *req = readFile(requestName);
            if (req && [req[@"id"] integerValue] > command) {
                command = [req[@"id"] integerValue];
                NSString *op = req[@"op"];
                if ([op isEqual:@"reset"]) {
                    behavior = req[@"behavior"]; delayMS = [req[@"delay"] integerValue];
                    threeWindows = [req[@"threeWindows"] boolValue];
                    ambiguousNativeTab = [req[@"ambiguousNativeTab"] boolValue];
                    thirdNativeTab = [req[@"thirdNativeTab"] boolValue];
                    resetWindows([req[@"onlyTarget"] boolValue]);
                } else if ([op isEqual:@"clickEditor"] && app.active && app.keyWindow == windows[@"two"]) {
                    NSWindow *w = windows[@"two"];
                    NSTextField *field = w.contentView.subviews.firstObject;
                    if ([field isKindOfClass:NSTextField.class] && [w makeFirstResponder:nil]) {
                        hostClickTag = [req[@"tag"] unsignedLongLongValue];
                        logEvent(w.firstResponder == field.currentEditor && field.currentEditor ? @"fieldStillFocused" : @"fieldUnfocused",w,hostClickTag);
                        NSPoint point = [field convertPoint:NSMakePoint(5,NSMidY(field.bounds)) toView:nil];
                        for (NSNumber *type in @[@(NSEventTypeLeftMouseDown), @(NSEventTypeLeftMouseUp)]) {
                            NSEvent *e = [NSEvent mouseEventWithType:type.integerValue location:point modifierFlags:0 timestamp:now()
                                windowNumber:w.windowNumber context:nil eventNumber:(NSInteger)(hostClickTag & INT32_MAX)
                                clickCount:1 pressure:1];
                            [app postEvent:e atStart:NO];
                        }
                    }
                } else if ([op isEqual:@"handling"]) {
                    behavior = req[@"behavior"];
                } else if ([op isEqual:@"changePresentation"] && [role isEqual:@"receiver"] && app.active) {
                    NSWindow *w = windows[req[@"window"]];
                    if (w && app.keyWindow == w) {
                        w.title = @"Renamed surviving sample";
                        [w setFrameOrigin:NSMakePoint(NSMinX(w.frame)+23,NSMinY(w.frame)+11)];
                        logEvent(@"presentationChanged",w,[req[@"tag"] unsignedLongLongValue]);
                    }
                } else if ([op isEqual:@"manualClose"] && [role isEqual:@"receiver"] && app.active) {
                    NSWindow *w = windows[req[@"window"]];
                    if (w && app.keyWindow == w) {
                        logEvent(@"manualClose",w,[req[@"tag"] unsignedLongLongValue]);
                        [w performClose:nil];
                    }
                } else if ([op isEqual:@"completeWithdrawal"] && withdrawingWindow &&
                           withdrawalTag && withdrawalTag == [req[@"tag"] unsignedLongLongValue]) {
                    TrialWindow *recipient = (TrialWindow *)withdrawingWindow;
                    withdrawingWindow = nil;
                    receiptTag = withdrawalTag;
                    withdrawalTag = 0;
                    if ([behavior isEqual:@"windowHandlerWithdrawingSheet"]) [recipient makeKeyAndOrderFront:nil];
                    [recipient applyTrialClose:nil];
                    receiptTag = 0;
                } else if ([op isEqual:@"reopenTarget"] && !windows[@"two"].visible) {
                    if ([req[@"replace"] boolValue]) {
                        if (windows[@"two"]) [retiredTargets addObject:windows[@"two"]];
                        createWindow(1);
                    }
                    [windows[@"two"] orderFrontRegardless];
                } else if ([op isEqual:@"select"]) [windows[req[@"window"]] makeKeyAndOrderFront:nil];
                else if ([op isEqual:@"activate"]) {
                    NSRunningApplication *donor = fixturePID(req[@"donor"]);
                    if (donor && donor.processIdentifier != getpid()) [NSRunningApplication.currentApplication activateFromApplication:donor options:0];
                    else [app activate];
                    [windows[req[@"window"]] makeKeyAndOrderFront:nil];
                } else if ([op isEqual:@"yield"] && command != lastYield) {
                    NSRunningApplication *to = fixturePID(req[@"to"]);
                    if (to) [app yieldActivationToApplication:to]; lastYield = command;
                } else if ([op isEqual:@"withdraw"]) {
                    NSWindow *window = windows[req[@"window"]];
                    [window orderOut:nil];
                    logEvent(@"orderedOut",window,0);
                } else if ([op isEqual:@"retire"]) {
                    NSString *key = req[@"window"];
                    NSWindow *w = windows[key];
                    NSInteger windowID = w.windowNumber;
                    [w performClose:nil];
                    if (!w.visible) {
                        closedWindows[key] = @{@"id":@(windowID), @"visible":@NO, @"minimized":@NO};
                        [windows removeObjectForKey:key];
                    }
                } else if ([op isEqual:@"dismissSheet"] && sheet.sheetParent) {
                    [sheet.sheetParent endSheet:sheet];
                    [sheet orderOut:nil]; sheet = nil;
                }
            }
            writeFile(stateName, snapshot());
        }];
        [app run];
    }
    return 0;
}

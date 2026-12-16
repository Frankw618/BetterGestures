#import "NativeDragPlatform.h"
#import <dlfcn.h>
#import <unistd.h>

@protocol SystemDragSettings <DragSettings>
+ (instancetype)sharedInstance;
- (void)setShouldSyncChangesToCloud:(BOOL)on;
- (BOOL)shouldSyncChangesToCloud;
- (void)setAllowToCoalesce:(BOOL)enabled;
@end

// The same backend used by the macOS Accessibility pane. Changing only the
// built-in trackpad domain leaves the host's native dragging action enabled.
id<DragSettings> settingsBackend(void) {
    if (!dlopen("/System/Library/PrivateFrameworks/PreferencePanesSupport.framework/PreferencePanesSupport",
                RTLD_LOCAL | RTLD_LAZY)) return nil;
    Class cls = NSClassFromString(@"MTTGestureBackEnd");
    if (![cls respondsToSelector:@selector(sharedInstance)]) return nil;
    NSObject<SystemDragSettings> *settings = [(Class<SystemDragSettings>)cls sharedInstance];
    if (![settings respondsToSelector:@selector(threeFingerDrag)] ||
        ![settings respondsToSelector:@selector(setThreeFingerDrag:)] ||
        ![settings respondsToSelector:@selector(setShouldSyncChangesToCloud:)] ||
        ![settings respondsToSelector:@selector(shouldSyncChangesToCloud)] ||
        ![settings respondsToSelector:@selector(setAllowToCoalesce:)]) return nil;
    [settings setShouldSyncChangesToCloud:NO];
    [settings setAllowToCoalesce:NO];
    return settings.shouldSyncChangesToCloud ? nil : settings;
}

NSURL *dragSupportDirectory(void) {
    NSURL *base = [NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory
                                                     inDomains:NSUserDomainMask].firstObject;
    return [base URLByAppendingPathComponent:@"BetterGestures" isDirectory:YES];
}

NSString *dragFocusName(void) {
    return [NSString stringWithFormat:@"user.uid.%u.com.apple.universalcontrol.inputstate", getuid()];
}

typedef struct { CFStringRef domain, key, host; } Location;

static Location location(DragPreference preference) {
    const CFStringRef builtin = CFSTR("com.apple.AppleMultitouchTrackpad");
    const CFStringRef drag = CFSTR("TrackpadThreeFingerDrag");
    switch (preference) {
        case BuiltInDrag:
            return (Location){builtin, drag, kCFPreferencesAnyHost};
        case BluetoothDrag:
            return (Location){CFSTR("com.apple.driver.AppleBluetoothMultitouch.trackpad"), drag, kCFPreferencesAnyHost};
        case HostDrag:
            return (Location){kCFPreferencesAnyApplication, CFSTR("com.apple.trackpad.threeFingerDragGesture"),
                              kCFPreferencesCurrentHost};
        case OtherDraggingStyle:
            return (Location){builtin, CFSTR("Dragging"), kCFPreferencesAnyHost};
    }
}

NSInteger readDragPreference(DragPreference preference) {
    Location p = location(preference);
    id flag = CFBridgingRelease(CFPreferencesCopyValue(p.key, p.domain, kCFPreferencesCurrentUser, p.host));
    if (!flag) return DragMissing;
    if (![flag isKindOfClass:NSNumber.class]) return DragInvalid;
    // Never replace a non-boolean preference with a guessed value.
    if (CFGetTypeID((__bridge CFTypeRef)flag) != CFBooleanGetTypeID()) return DragInvalid;
    return [flag boolValue];
}

BOOL restoreDragPreference(DragPreference preference, NSInteger original) {
    BOOL modified = readDragPreference(preference) != original;
    Location p = location(preference);
    if (modified) {
        CFPropertyListRef flag = original == DragMissing ? NULL : (original ? kCFBooleanTrue : kCFBooleanFalse);
        CFPreferencesSetValue(p.key, flag, p.domain, kCFPreferencesCurrentUser, p.host);
    }
    // A failed write can still be visible in the process's preference cache.
    if (!CFPreferencesSynchronize(p.domain, kCFPreferencesCurrentUser, p.host)) return NO;
    if (modified && preference == BluetoothDrag) {
        void *h = dlopen("/System/Library/PrivateFrameworks/BezelServices.framework/BezelServices",
                         RTLD_LOCAL | RTLD_LAZY);
        void (*changed)(CFStringRef) = h ? dlsym(h, "BSKernelPreferenceChanged") : NULL;
        if (changed) changed(p.domain);
    }
    return YES;
}

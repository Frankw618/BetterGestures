#import <AppKit/AppKit.h>

BOOL BGHasControl(NSWindow * _Nonnull window, NSString * _Nonnull identifier);
BOOL BGPressControl(NSWindow * _Nonnull window, NSString * _Nonnull identifier);
NSArray<NSString *> * _Nonnull BGControlText(NSWindow * _Nonnull window, NSString * _Nonnull identifier);

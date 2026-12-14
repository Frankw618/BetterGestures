#pragma once
#import <Foundation/Foundation.h>

// Linked to macOS in the app and to file-backed preferences in the worker tests.
// These indices also describe the recovery file written since build 64.
typedef NS_ENUM(NSUInteger, DragPreference) {
    BuiltInDrag, BluetoothDrag, HostDrag, OtherDraggingStyle
};
enum { DragMissing = -1, DragInvalid = -2 };

@protocol DragSettings
@property BOOL threeFingerDrag;
@end

id<DragSettings> settingsBackend(void);
NSInteger readDragPreference(DragPreference preference);
void restoreDragPreference(DragPreference preference, NSInteger original);
NSURL *dragSupportDirectory(void);
NSString *dragFocusName(void);

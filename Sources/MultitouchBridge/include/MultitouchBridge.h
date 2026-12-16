// small c bridge to the private MultitouchSupport.framework.
// listens to ALL connected multitouch devices (built-in trackpad + magic trackpad).
#ifndef MultitouchBridge_h
#define MultitouchBridge_h

#include <stdbool.h>
#include <stdint.h>

#define MTB_MAX_DEVICES 8

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    int32_t identifier;
    int32_t state;      // 0 notTracking … 7 outOfRange (MTTouchState)
    float x, y;         // normalized 0...1, y grows upward
    float vx, vy;       // normalized units / s
    float pressure;
} MTBTouch;

typedef struct {
    uint64_t deviceID;
    int32_t familyID;
    bool builtIn;
    bool hasUniqueHardwareID; // synthetic ids separate touch streams but cannot identify HID button events
    int32_t surfaceWidth;   // 0.01 mm
    int32_t surfaceHeight;
} MTBDeviceInfo;

/// Ordered recognition stage. Touches are borrowed for the call. An optional work item
/// is completed on the original callback thread after yielding the next frame.
typedef void *(*MTBFrameHandler)(void *context, uint64_t deviceID, bool builtIn, const MTBTouch *touches,
                                 int count, double timestamp, int frame);
typedef void (*MTBCompleteFrame)(void *item);

/// called on the main queue when a device is added or removed.
typedef void (*MTBDevicesChangedHandler)(void *context);

/// false if the framework can't be loaded.
bool MTBIsAvailable(void);

/// starts listening to every current device (stops running ones first). returns how many started.
int MTBStart(MTBFrameHandler handler, MTBCompleteFrame complete, void *context);

/// Retry previously enumerated devices without restarting working listeners.
void MTBRetryFailedDevices(void);
int MTBFailedDeviceCount(void);

/// stops every device. once it returns the handler isn't called anymore.
void MTBStop(void);

/// writes the devices being listened to into `out`, returns the total count.
int MTBGetDevices(MTBDeviceInfo *out, int capacity);

/// Install both IOKit notifications on the main thread. A failed attempt
/// retains no callback or context and can be retried.
bool MTBObserveDeviceChanges(MTBDevicesChangedHandler handler, void *context);

#ifdef __cplusplus
}
#endif

#endif

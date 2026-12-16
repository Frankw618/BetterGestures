// Exercise the production callback and device lifecycle with inert MT devices.
#include <IOKit/IOKitLib.h>
#include <assert.h>
#include <stdatomic.h>
#include <stdio.h>

// Fail either half of a registration without opening an IOKit port.
static int port, failedStep, registrationStep, released, destroyed, attached, changes;
static kern_return_t notification(CFDictionaryRef matching, io_iterator_t *iterator) {
    CFRelease(matching);
    if (++registrationStep == failedStep) return KERN_FAILURE;
    *iterator = registrationStep;
    return KERN_SUCCESS;
}
#define IONotificationPortCreate(...) (failedStep ? (IONotificationPortRef)&port : NULL)
#define IONotificationPortDestroy(...) ((void)++destroyed)
#define IONotificationPortSetDispatchQueue(...) ((void)++attached)
#define IOServiceAddMatchingNotification(port, kind, matching, callback, context, iterator) notification(matching, iterator)
#define IOObjectRelease(...) ((void)++released)
#define IOIteratorNext(...) IO_OBJECT_NULL
#include "../../Sources/MultitouchBridge/MultitouchBridge.c"

static void notify(void *context) { changes++; }
static void testRegistration(void) {
    for (failedStep = 0; failedStep <= 2; failedStep++) {
        registrationStep = 0;
        assert(!MTBObserveDeviceChanges(notify, &port));
        assert(!changedHandler && !changedContext && !attached);
    }
    assert(destroyed == 2 && released == 1);
    registrationStep = 0;
    assert(MTBObserveDeviceChanges(notify, &port));
    assert(changedHandler == notify && changedContext == &port && attached == 1 && !changes);
    assert(!MTBObserveDeviceChanges(notify, NULL) && attached == 1);
    puts("Hotplug observer: failed port, partial registration cleanup and retry passed");
}

_Static_assert(sizeof(MTTouch) == 96, "Preserve the private contact array stride");

static int handles[4], starts[4], stops[4];
static int deviceIndex(MTDeviceRef d) { return (int)((int *)d - handles); }
static CFMutableArrayRef listDevices(void) {
    CFMutableArrayRef list = CFArrayCreateMutable(NULL, 4, NULL);
    for (int i = 0; i < 4; i++) CFArrayAppendValue(list, handles + i);
    return list;
}
static int getID(MTDeviceRef d, uint64_t *id) {
    int i = deviceIndex(d);
    *id = i == 1 ? 12 : 99;
    return i == 2 ? -1 : 0; // #0/#3 duplicate; #2 unknown; #1 is reliable
}
static void reg(MTDeviceRef d, MTContactCallback callback) {}
static bool isBuiltIn(MTDeviceRef d) { return deviceIndex(d) == 0; }
static int fakeStart(MTDeviceRef d, int mode) {
    int i = deviceIndex(d);
    return ++starts[i] == 1 && i == 1 ? -1 : 0;
}
static int fakeStop(MTDeviceRef d) { stops[deviceIndex(d)]++; return 0; }
static dispatch_semaphore_t preparingAction, otherDeviceProcessed, releaseAction, drainFinished;
static atomic_int decisions;
static void *recognize(void *ctx, uint64_t id, bool builtIn, const MTBTouch *touches, int count, double time, int frame) {
    assert(ctx == handles);
    assert(builtIn == (frame == 1));
    atomic_fetch_add(&decisions, 1);
    if (frame == 1) {
        assert(count == 2 && touches[0].identifier == 1);
        assert(touches[1].identifier == 2 && touches[1].state == 4);
        assert(touches[1].x == 0.25f && touches[1].y == 0.75f);
        assert(touches[1].vx == -0.5f && touches[1].vy == 0.125f && touches[1].pressure == 15.0f);
        return handles;
    }
    assert(frame == 2);
    dispatch_semaphore_signal(otherDeviceProcessed);
    return NULL;
}
static void captureAction(void *work) {
    assert(work == handles);
    // Access to the device table and other touch frames remains available during a capture.
    assert(MTBGetDevices(NULL, 0) == 4);
    dispatch_semaphore_signal(preparingAction);
    assert(dispatch_semaphore_wait(releaseAction, dispatch_time(DISPATCH_TIME_NOW, 3*NSEC_PER_SEC)) == 0);
}
static void waitFor(dispatch_semaphore_t sem) {
    assert(dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 3*NSEC_PER_SEC)) == 0);
}
int main(void) {
    testRegistration();
    loadFramework();
    MT = (typeof(MT)){.loaded = true, .createList = listDevices, .registerCallback = reg,
                      .unregisterCallback = reg, .start = fakeStart, .stop = fakeStop, .getDeviceID = getID,
                      .isBuiltIn = isBuiltIn};
    assert(MTBStart(recognize, captureAction, handles) == 3);
    assert(MTBFailedDeviceCount() == 1);
    MTBDeviceInfo advertised[4];
    assert(MTBGetDevices(advertised, 4) == 3);
    MTBRetryFailedDevices();
    assert(starts[0] == 1 && starts[1] == 2 && stops[0] == 0);
    assert(MTBGetDevices(advertised, 4) == 4 && MTBFailedDeviceCount() == 0);
    assert(advertised[1].deviceID == 12);
    for (int i = 0; i < 4; i++) assert(advertised[i].hasUniqueHardwareID == (i == 1));
    for (int i = 0; i < 4; i++) {
        assert(advertised[i].deviceID != 0 && advertised[i].deviceID != 99);
        for (int j = 0; j < i; j++) assert(advertised[i].deviceID != advertised[j].deviceID);
    }
    MTTouch malformed[MAX_TOUCHES + 1] = {0};
    contactCallback(handles, NULL, 3, 0, 99);
    contactCallback(handles, malformed, -1, 0, 99);
    contactCallback(handles, malformed, MAX_TOUCHES + 1, 0, 99);
    assert(atomic_load(&decisions) == 0);
    preparingAction = dispatch_semaphore_create(0);
    otherDeviceProcessed = dispatch_semaphore_create(0);
    releaseAction = dispatch_semaphore_create(0);
    drainFinished = dispatch_semaphore_create(0);
    dispatch_queue_t workers = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
    dispatch_async(workers, ^{
        MTTouch raw[] = {
            {.identifier = 1},
            {.identifier = 2, .state = 4, .normalizedPosition = {{0.25f, 0.75f}, {-0.5f, 0.125f}}, .pressure = 15.0f},
        };
        contactCallback(handles, raw, 2, 0, 1);
    });
    waitFor(preparingAction);
    dispatch_async(workers, ^{ contactCallback(handles + 1, NULL, 0, 0.01, 2); });
    waitFor(otherDeviceProcessed);
    dispatch_async(workers, ^{ MTBStop(); dispatch_semaphore_signal(drainFinished); });
    assert(dispatch_semaphore_wait(drainFinished, dispatch_time(DISPATCH_TIME_NOW, 10*NSEC_PER_MSEC)) != 0);
    dispatch_semaphore_signal(releaseAction);
    waitFor(drainFinished);
    contactCallback(handles, NULL, 0, 0.02, 3);
    assert(atomic_load(&decisions) == 2 && MTBGetDevices(NULL, 0) == 0);
    for (int i = 0; i < 4; i++) assert(stops[i] == 1);
    puts("Hardware bridge: isolated device retry, unique IDs, ordered recognition, concurrent capture and drain passed");
}

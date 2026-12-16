#include "MultitouchBridge.h"

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <pthread.h>

// Keep the complete private MTTouch layout for array indexing, including fields not copied
// into MTBTouch. Layout from OpenMultitouchSupport (OpenMTInternal.h), verified on macOS 26.
typedef struct { float x, y; } MTPoint;
typedef struct { MTPoint position, velocity; } MTVector;
typedef struct {
    int frame;
    double timestamp;
    int identifier;
    int state;
    int fingerId;
    int handId;
    MTVector normalizedPosition;
    float total;
    float pressure;
    float angle;
    float majorAxis;
    float minorAxis;
    MTVector absolutePosition;
    int field14;
    int field15;
    float density;
} MTTouch;

typedef void *MTDeviceRef;
typedef void (*MTContactCallback)(MTDeviceRef, MTTouch *, int, double, int);

// Resolve this private framework at runtime so missing entry points can be handled.
static struct {
    bool loaded;
    CFMutableArrayRef (*createList)(void);
    void (*registerCallback)(MTDeviceRef, MTContactCallback);
    void (*unregisterCallback)(MTDeviceRef, MTContactCallback);
    int (*start)(MTDeviceRef, int);
    int (*stop)(MTDeviceRef);
    bool (*isRunning)(MTDeviceRef);
    bool (*isBuiltIn)(MTDeviceRef);
    int (*getDeviceID)(MTDeviceRef, uint64_t *);
    int (*getFamilyID)(MTDeviceRef, int *);
    int (*getSurfaceDimensions)(MTDeviceRef, int *, int *);
} MT;

static void loadFramework(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *h = dlopen("/System/Library/PrivateFrameworks/MultitouchSupport.framework/MultitouchSupport", RTLD_NOW);
        if (!h) return;
        MT.createList = dlsym(h, "MTDeviceCreateList");
        MT.registerCallback = dlsym(h, "MTRegisterContactFrameCallback");
        MT.unregisterCallback = dlsym(h, "MTUnregisterContactFrameCallback");
        MT.start = dlsym(h, "MTDeviceStart");
        MT.stop = dlsym(h, "MTDeviceStop");
        MT.isRunning = dlsym(h, "MTDeviceIsRunning");
        MT.isBuiltIn = dlsym(h, "MTDeviceIsBuiltIn");
        MT.getDeviceID = dlsym(h, "MTDeviceGetDeviceID");
        MT.getFamilyID = dlsym(h, "MTDeviceGetFamilyID");
        MT.getSurfaceDimensions = dlsym(h, "MTDeviceGetSensorSurfaceDimensions");
        MT.loaded = MT.createList && MT.registerCallback && MT.unregisterCallback && MT.start && MT.stop;
    });
}

#define MAX_TOUCHES 32

// Protect only bookkeeping. Swift recognition and action preparation run outside this lock.
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t progress = PTHREAD_COND_INITIALIZER;
static uint64_t nextFrame, nextToRecognize;
static unsigned inFlight;
static MTBFrameHandler frameHandler;
static MTBCompleteFrame completeFrame;
static void *frameContext;
static CFMutableArrayRef deviceList;  // holds the MTDeviceRefs
static MTDeviceRef devices[MTB_MAX_DEVICES];
static MTBDeviceInfo infos[MTB_MAX_DEVICES];
static bool active[MTB_MAX_DEVICES];
static int deviceCount;

static void contactCallback(MTDeviceRef device, MTTouch *touches, int count, double timestamp, int frame) {
    // Only an actual zero-contact frame means every finger lifted. A missing or
    // truncated buffer cannot safely finish a tap or release a drag.
    if (count < 0 || count > MAX_TOUCHES || (count > 0 && !touches)) return;
    pthread_mutex_lock(&lock);
    int index = 0;
    while (index < deviceCount && (devices[index] != device || !active[index])) index++;
    if (index == deviceCount || !frameHandler) { pthread_mutex_unlock(&lock); return; }
    uint64_t id = infos[index].deviceID, ticket = nextFrame++;
    bool builtIn = infos[index].builtIn;
    MTBFrameHandler handler = frameHandler;
    MTBCompleteFrame complete = completeFrame;
    void *context = frameContext;
    inFlight++;
    while (ticket != nextToRecognize) pthread_cond_wait(&progress, &lock);
    pthread_mutex_unlock(&lock);

    MTBTouch out[MAX_TOUCHES];
    for (int i = 0; i < count; i++) {
        const MTTouch *t = &touches[i];
        out[i] = (MTBTouch){
            .identifier = t->identifier,
            .state = t->state,
            .x = t->normalizedPosition.position.x,
            .y = t->normalizedPosition.position.y,
            .vx = t->normalizedPosition.velocity.x,
            .vy = t->normalizedPosition.velocity.y,
            .pressure = t->pressure,
        };
    }
    void *item = handler(context, id, builtIn, out, count, timestamp, frame);
    pthread_mutex_lock(&lock);
    nextToRecognize++;
    if (!item) inFlight--;
    pthread_cond_broadcast(&progress);
    pthread_mutex_unlock(&lock);
    if (!item) return;
    complete(item);

    pthread_mutex_lock(&lock);
    if (--inFlight == 0) pthread_cond_broadcast(&progress);
    pthread_mutex_unlock(&lock);
}

bool MTBIsAvailable(void) {
    loadFramework();
    return MT.loaded;
}

void MTBStop(void) {
    if (!MTBIsAvailable()) return;

    // empty the table first, then call MTDeviceStop outside the lock, otherwise it can deadlock
    // with a callback waiting on the lock.
    pthread_mutex_lock(&lock);
    CFMutableArrayRef list = deviceList;
    MTDeviceRef stopping[MTB_MAX_DEVICES];
    int n = 0;
    for (int i = 0; i < deviceCount; i++) if (active[i]) stopping[n++] = devices[i];
    deviceList = NULL;
    deviceCount = 0;
    frameHandler = NULL;
    frameContext = NULL;
    while (inFlight) pthread_cond_wait(&progress, &lock);
    pthread_mutex_unlock(&lock);

    for (int i = 0; i < n; i++) {
        MT.unregisterCallback(stopping[i], contactCallback);
        if (!MT.isRunning || MT.isRunning(stopping[i])) MT.stop(stopping[i]);
    }
    if (list) CFRelease(list);
}

// All start/stop/retry operations are owned by the main thread.
void MTBRetryFailedDevices(void) {
    for (int i = 0; i < deviceCount; i++) {
        pthread_mutex_lock(&lock);
        bool start = !active[i];
        active[i] = true; // accept the first frame, even if it arrives inside MT.start
        pthread_mutex_unlock(&lock);
        if (!start) continue;
        MTDeviceRef d = devices[i];
        MT.registerCallback(d, contactCallback);
        if (MT.start(d, 0) == 0) continue;
        pthread_mutex_lock(&lock);
        active[i] = false;
        pthread_mutex_unlock(&lock);
        MT.unregisterCallback(d, contactCallback);
    }
}

int MTBFailedDeviceCount(void) {
    pthread_mutex_lock(&lock);
    int count = 0;
    for (int i = 0; i < deviceCount; i++) if (!active[i]) count++;
    pthread_mutex_unlock(&lock);
    return count;
}

int MTBStart(MTBFrameHandler handler, MTBCompleteFrame complete, void *context) {
    if (!MTBIsAvailable()) return 0;
    MTBStop();
    if (!handler || !complete) return 0;

    CFMutableArrayRef list = MT.createList();
    if (!list) return 0;
    int total = (int)CFArrayGetCount(list);
    int n = 0;

    pthread_mutex_lock(&lock);
    deviceList = list;
    for (int i = 0; i < total && n < MTB_MAX_DEVICES; i++) {
        MTDeviceRef d = (MTDeviceRef)CFArrayGetValueAtIndex(list, i);
        MTBDeviceInfo info = {0};
        if (!MT.getDeviceID || MT.getDeviceID(d, &info.deviceID) != 0) info.deviceID = 0;
        if (MT.getFamilyID) MT.getFamilyID(d, &info.familyID);
        // a magic mouse is a multitouch device too; fingers resting on it shouldn't count as trackpad gestures.
        if (info.familyID == 112 || info.familyID == 113) continue;
        if (MT.isBuiltIn) info.builtIn = MT.isBuiltIn(d);
        if (MT.getSurfaceDimensions) MT.getSurfaceDimensions(d, &info.surfaceWidth, &info.surfaceHeight);
        devices[n] = d;
        infos[n] = info;
        active[n] = false;
        n++;
    }
    // Never merge recognizers for devices with missing or duplicate IDs. Reserve
    // all genuine IDs first; ambiguous IDs must not claim clicks from either device.
    bool synthetic[MTB_MAX_DEVICES] = {false};
    for (int i = 0; i < n; i++) {
        synthetic[i] = !infos[i].deviceID;
        for (int j = 0; j < n; j++) {
            if (i != j && infos[i].deviceID == infos[j].deviceID) synthetic[i] = true;
        }
        infos[i].hasUniqueHardwareID = !synthetic[i];
    }
    uint64_t fallback = UINT64_MAX;
    for (int i = 0; i < n; i++) if (synthetic[i]) {
        for (int j = 0; j < n; j++) {
            if (fallback == infos[j].deviceID) { fallback--; j = -1; }
        }
        infos[i].deviceID = fallback--;
    }
    deviceCount = n;
    frameHandler = handler;
    completeFrame = complete;
    frameContext = context;
    pthread_mutex_unlock(&lock);

    MTBRetryFailedDevices();
    return n - MTBFailedDeviceCount();
}

int MTBGetDevices(MTBDeviceInfo *out, int capacity) {
    pthread_mutex_lock(&lock);
    int n = 0;
    for (int i = 0; i < deviceCount; i++) if (active[i]) {
        if (n < capacity && out) out[n] = infos[i];
        n++;
    }
    pthread_mutex_unlock(&lock);
    return n;
}

// MARK: - plug/unplug

static MTBDevicesChangedHandler changedHandler;
static void *changedContext;

static void serviceCallback(void *refcon, io_iterator_t iterator) {
    // the iterator has to be drained to re-arm the notification.
    bool changed = false;
    io_object_t service;
    while ((service = IOIteratorNext(iterator))) {
        IOObjectRelease(service);
        changed = true;
    }
    if (changed && changedHandler && refcon) changedHandler(changedContext);
}

static bool observeService(IONotificationPortRef port, const io_name_t kind, io_iterator_t *iterator) {
    CFMutableDictionaryRef matching = IOServiceMatching("AppleMultitouchDevice");
    return matching && IOServiceAddMatchingNotification(port, kind, matching, serviceCallback,
                                                        (void *)1, iterator) == KERN_SUCCESS && *iterator;
}

bool MTBObserveDeviceChanges(MTBDevicesChangedHandler handler, void *context) {
    if (!handler || changedHandler) return false;
    IONotificationPortRef port = IONotificationPortCreate(kIOMainPortDefault);
    if (!port) return false;
    io_iterator_t added = IO_OBJECT_NULL, removed = IO_OBJECT_NULL;
    if (!observeService(port, kIOFirstMatchNotification, &added) ||
        !observeService(port, kIOTerminatedNotification, &removed)) {
        if (added) IOObjectRelease(added);
        if (removed) IOObjectRelease(removed);
        IONotificationPortDestroy(port);
        return false;
    }
    changedHandler = handler;
    changedContext = context;
    IONotificationPortSetDispatchQueue(port, dispatch_get_main_queue());
    // Arm both iterators without announcing devices already present.
    serviceCallback(NULL, added);
    serviceCallback(NULL, removed);
    return true;
}

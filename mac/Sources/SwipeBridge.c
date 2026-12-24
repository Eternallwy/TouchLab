#include "SwipeBridge.h"
#include <ApplicationServices/ApplicationServices.h>
#include <dlfcn.h>
#include <mach/mach_time.h>
#include <math.h>
#include <dispatch/dispatch.h>

// Isolate the undocumented Dock event ABI. No hard-coded object layouts,
// event taps, keyboard shortcuts or global hooks. OS 28+ must be revalidated.
typedef CFTypeRef HID;
typedef struct {
    HID (*make)(CFAllocatorRef, uint32_t, uint64_t, uint32_t);
    void (*integer)(HID, uint32_t, CFIndex);
    void (*number)(HID, uint32_t, double);
    void (*append)(HID, HID, uint32_t);
    CFIndex (*getInteger)(HID, uint32_t);
    double (*getNumber)(HID, uint32_t);
    uint32_t (*phase)(HID);
    void (*attach)(CGEventRef, HID);
    HID (*copy)(CGEventRef);
} API;
static API api;
static void resolve(void *unused) {
    void *io = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LOCAL|RTLD_LAZY);
    void *sl = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LOCAL|RTLD_LAZY);
    if (!io || !sl) return;
    api.make = dlsym(io, "IOHIDEventCreate");
    api.integer = dlsym(io, "IOHIDEventSetIntegerValue");
    api.number = dlsym(io, "IOHIDEventSetDoubleValue");
    api.append = dlsym(io, "IOHIDEventAppendEvent");
    api.getInteger = dlsym(io, "IOHIDEventGetIntegerValue");
    api.getNumber = dlsym(io, "IOHIDEventGetDoubleValue");
    api.phase = dlsym(io, "IOHIDEventGetPhase");
    api.attach = dlsym(sl, "SLEventSetIOHIDEvent");
    api.copy = dlsym(sl, "SLEventCopyIOHIDEvent");
}
int tl_modern(void) {
    if (__builtin_available(macOS 28, *)) return -1;
    if (__builtin_available(macOS 27, *)) return 1;
    return 0;
}
enum { swipeType=23, velocityType=9, motion=(23<<16)+1, distance=(23<<16)+2,
       flavor=(23<<16)+5, vx=9<<16, vy=(9<<16)+1 };
static int payload(CGEventRef event, int axis, int stage, double amount, double speed) {
    static dispatch_once_t once;
    dispatch_once_f(&once, NULL, resolve);
    if (!api.make || !api.integer || !api.number || !api.append || !api.attach ||
        !api.copy || !api.phase || !api.getInteger || !api.getNumber) return 2;
    uint64_t now = mach_absolute_time();
    HID root = api.make(NULL, swipeType, now, (uint32_t)stage<<24);
    if (!root) return 3;
    api.integer(root, motion, axis);
    api.integer(root, flavor, 3);
    api.number(root, distance, amount);
    if (stage == 4 || stage == 8) {
        HID v = api.make(NULL, velocityType, now, 0);
        if (!v) { CFRelease(root); return 3; }
        api.number(v, axis == 1 ? vx : vy, speed);
        api.append(root,v,0);
        CFRelease(v);
    }
    api.attach(event,root);
    // Verify a fresh copy from the event, not the original HID object.
    HID saved = api.copy(event);
    int rc = 0;
    if (!saved) rc = 4;
    else {
        if (api.getInteger(saved,motion) != axis) rc = 5;
        else if (api.getInteger(saved,flavor) != 3) rc = 6;
        else if (fabs(api.getNumber(saved,distance)-amount)>0.0001) rc = 7;
        else if (api.phase(saved)!=(uint32_t)stage) rc = 8;
        CFRelease(saved);
    }
    CFRelease(root);
    return rc;
}
static void legacy(CGEventRef e, int axis, int stage, double amount, double speed) {
    union { float f; uint32_t i; } position = { .f=(float)amount }, direction = { .i=axis };
    CGEventSetIntegerValueField(e,41,33231);
    CGEventSetIntegerValueField(e,110,swipeType);
    CGEventSetIntegerValueField(e,132,stage);
    CGEventSetIntegerValueField(e,134,stage);
    CGEventSetDoubleValueField(e,124,amount);
    CGEventSetIntegerValueField(e,135,position.i);
    CGEventSetDoubleValueField(e,119,direction.f);
    CGEventSetDoubleValueField(e,139,direction.f);
    CGEventSetIntegerValueField(e,123,axis);
    CGEventSetIntegerValueField(e,165,axis);
    if (stage==4 || stage==8) CGEventSetDoubleValueField(e,axis==1?129:130,speed);
}
static int swipe(int axis, int stage, double progress, double speed, int action, const CGPoint *target) {
    if ((axis!=1 && axis!=2) || (stage!=1 && stage!=2 && stage!=4 && stage!=8) ||
        !isfinite(progress) || fabs(progress)>1.0 || !isfinite(speed) ||
        fabs(speed)>10 || (action!=0 && action!=1)) return 1;
    int modern = tl_modern();
    if (modern<0) return 10;
    CGEventRef e=CGEventCreate(NULL), companion=NULL;
    if (!e) return 3;
    CGEventSetType(e,(CGEventType)30);
    CGEventSetFlags(e,0);
    int rc=0;
    if (modern) rc=payload(e,axis,stage,progress,speed);
    else {
        legacy(e,axis,stage,progress,speed);
        companion=CGEventCreate(NULL);
        if (!companion) rc=3;
        else {
            CGEventSetType(companion,(CGEventType)29);
            CGEventSetIntegerValueField(companion,41,33231);
            if (CGEventGetIntegerValueField(e,132)!=stage ||
                fabs(CGEventGetDoubleValueField(e,124)-progress)>0.0001) rc=4;
        }
    }
    // Set the location on the actual events, including the legacy companion.
    // A warp or a synthetic mouse move here would steal another display's focus.
    if (!rc && target) {
        CGEventSetLocation(e,*target);
        if (companion) CGEventSetLocation(companion,*target);
        if (!CGPointEqualToPoint(CGEventGetLocation(e),*target) ||
            (companion && !CGPointEqualToPoint(CGEventGetLocation(companion),*target))) rc=11;
    }
    if (!rc && action==1) {
        if (!CGPreflightPostEventAccess()) rc=9;
        else {
            CGEventPost(kCGSessionEventTap,e);
            if (companion) CGEventPost(kCGSessionEventTap,companion);
        }
    }
    if(companion) CFRelease(companion);
    CFRelease(e);
    return rc;
}

int tl_swipe(int axis, int stage, double progress, double speed, int action) {
    return swipe(axis,stage,progress,speed,action,NULL);
}

int tl_swipe_at(int axis, int stage, double progress, double speed, int action, double x, double y) {
    if (!isfinite(x) || !isfinite(y) || fabs(x)>1000000 || fabs(y)>1000000) return 1;
    CGPoint target=CGPointMake(x,y);
    return swipe(axis,stage,progress,speed,action,&target);
}

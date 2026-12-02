// The VM has no backlight, but its brightness value (BackBoardServices) can be set and read.
// Control Center's slider is made live; what the value becomes is written where the bridge
// reads it, so the iPhone 4 follows. The iPhone 4's light sensor drives Auto-Brightness by
// setting the same value, so the sliders move by themselves.
#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <math.h>
#include <objc/runtime.h>
#include <objc/message.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#define LEVEL "/var/mobile/Library/Caches/i4brightness"
static float (*get)(void);
static void (*set)(float, int);
static float level = -1;              // the last value seen or set here
static float offset, automatic = -1;  // a level picked by hand is kept as a difference, as iOS does
static float ramp = -1;               // where an automatic change is heading
static void write_(float v) {
    FILE *f = fopen(LEVEL, "w");
    if (f) { fprintf(f, "%.3f\n", v); fclose(f); }
}
// Auto-brightness: the bridge writes what the phone's light sensor reads.
static void ambient(void) {
    FILE *f = fopen("/var/mobile/Library/Caches/i4lux", "r");
    if (!f) return;
    double lux = -1;
    int n = fscanf(f, "%lf", &lux);
    fclose(f);
    if (n != 1 || lux < 0) return;
    Boolean exists = 0;
    CFPreferencesAppSynchronize(CFSTR("com.apple.backboardd"));       // Settings changes it
    Boolean on = CFPreferencesGetAppBooleanValue(CFSTR("BKEnableALS"), CFSTR("com.apple.backboardd"), &exists);
    if (exists && !on) { automatic = -1; offset = 0; ramp = -1; return; }   // switched off
    float next = fminf(1, 0.12f + 0.88f * (float)(log10(1 + lux) / 3.5));
    if (automatic >= 0 && fabsf(next - automatic) < 0.04f) return;
    automatic = next;
    ramp = fminf(1, fmaxf(0.03f, automatic + offset));
}
// Control Center's module: it reads and writes the same value, and its slider is moved along.
static __weak id module;
static float current(id self, SEL c) { module = self; return get(); }
static void picked(id self, SEL c, float v) { module = self; set(v < 0 ? 0 : v > 1 ? 1 : v, 1); }
static void move(float v) {
    id m = module;
    for (const char *name = "sliderView"; m; name = NULL) {
        id target = name && [m respondsToSelector:sel_registerName(name)] ? ((id (*)(id, SEL))objc_msgSend)(m, sel_registerName(name)) : m;
        SEL s = sel_registerName("setValue:");
        Method method = class_getInstanceMethod(object_getClass(target), s);
        char type[4] = "";
        if (method) method_getArgumentType(method, 2, type, sizeof type);
        if (type[0] == 'f') ((void (*)(id, SEL, float))objc_msgSend)(target, s, v);
        else if (type[0] == 'd') ((void (*)(id, SEL, double))objc_msgSend)(target, s, v);
        if (!name) break;
    }
}
// Ten times a second: pick up a slider moved by hand, and glide towards an automatic target.
static void tick(void) {
    float now = get();
    if (level >= 0 && fabsf(now - level) > 0.004f) {          // changed elsewhere: by hand
        level = now; ramp = -1;
        if (automatic >= 0) offset = now - automatic;
        write_(now);
        move(now);
        return;
    }
    if (ramp >= 0) {
        float step = ramp - now;
        now = fabsf(step) < 0.025f ? ramp : now + (step > 0 ? 0.025f : -0.025f);
        if (now == ramp) ramp = -1;
        set(now, 1);
        level = get();
        write_(level);
        move(level);
    } else if (level < 0) { level = now; write_(now); }
}
static BOOL canAdjust(id self, SEL c) { return YES; }
__attribute__((constructor)) static void start(void) {
    if (strcmp(getprogname(), "SpringBoard")) return;
    void *services = dlopen("/System/Library/PrivateFrameworks/BackBoardServices.framework/BackBoardServices", 2);
    get = dlsym(services, "BKSDisplayBrightnessGetCurrent");
    set = dlsym(services, "BKSDisplayBrightnessSet");
    if (!get || !set) return;
    static dispatch_source_t fast, slow, hook;
    fast = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(fast, dispatch_time(DISPATCH_TIME_NOW, 4 * NSEC_PER_SEC), NSEC_PER_SEC / 10, NSEC_PER_SEC / 50);
    dispatch_source_set_event_handler(fast, ^{ tick(); });
    dispatch_resume(fast);
    slow = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(slow, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), NSEC_PER_SEC, NSEC_PER_SEC / 5);
    dispatch_source_set_event_handler(slow, ^{ ambient(); });
    dispatch_resume(slow);
    // Control Center's modules are loaded when first needed: look until the class is there.
    hook = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(hook, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), NSEC_PER_SEC, NSEC_PER_SEC / 5);
    dispatch_source_set_event_handler(hook, ^{
        Method m = class_getInstanceMethod(objc_getClass("CCUIDisplayModuleViewController"), sel_registerName("_canAdjustBrightness"));
        if (!m) return;
        method_setImplementation(m, (IMP)canAdjust);
        Class k = objc_getClass("CCUIDisplayModuleViewController");
        const char *getters[] = { "_backlightLevel", "currentBrightness" };
        for (int i = 0; i < 2; i++) if ((m = class_getInstanceMethod(k, sel_registerName(getters[i])))) method_setImplementation(m, (IMP)current);
        if ((m = class_getInstanceMethod(k, sel_registerName("_setBacklightLevel:")))) method_setImplementation(m, (IMP)picked);
        dispatch_source_cancel(hook);
    });
    dispatch_resume(hook);
}

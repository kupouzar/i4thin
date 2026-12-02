// The virtual iPhone has no LED. SpringBoard's flashlight (Control Center, lock screen)
// is made to work all the same, and its level written where the bridge reads it: the
// iPhone 4's LED follows.
#import <Foundation/Foundation.h>
#include <objc/runtime.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#define LEVEL "/var/mobile/Library/Caches/i4flash"
static float level;
static void store(float v) {
    FILE *f = fopen(LEVEL, "w");
    if (f) { fprintf(f, "%.2f\n", v); fclose(f); }
}
static void set(id self, float v) {
    v = v < 0 ? 0 : v > 1 ? 1 : v;
    [self willChangeValueForKey:@"flashlightLevel"];      // the button watches this
    level = v;
    [self didChangeValueForKey:@"flashlightLevel"];
    store(v);
}
static BOOL yes(id self, SEL c) { return YES; }
static BOOL no(id self, SEL c) { return NO; }
static float current(id self, SEL c) { return level; }
static BOOL setLevel(id self, SEL c, float v, NSError **error) { set(self, v); return YES; }
static BOOL powerOn(id self, SEL c, NSError **error) { if (level == 0) set(self, 1); return YES; }
static void powerOff(id self, SEL c) { set(self, 0); }
static void replace(Class k, const char *name, IMP imp) {
    Method m = k ? class_getInstanceMethod(k, sel_registerName(name)) : NULL;
    if (m) method_setImplementation(m, imp);
}
__attribute__((constructor)) static void start(void) {
    if (strcmp(getprogname(), "SpringBoard")) return;
    Class k = objc_getClass("AVFlashlight");
    replace(object_getClass(k), "hasFlashlight", (IMP)yes);
    replace(k, "isAvailable", (IMP)yes);
    replace(k, "isOverheated", (IMP)no);
    replace(k, "flashlightLevel", (IMP)current);
    replace(k, "setFlashlightLevel:withError:", (IMP)setLevel);
    replace(k, "turnPowerOnWithError:", (IMP)powerOn);
    replace(k, "turnPowerOff", (IMP)powerOff);
    store(0);                                             // off after a respring
}

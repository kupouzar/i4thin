// The iPhone 4's battery, mirrored: the bridge writes "percent state" (0 on battery,
// 1 charging, 2 full) to a file. SpringBoard puts that in place of the virtual battery
// where it publishes the status bar's data, and tells apps through a notify state.
#import <Foundation/Foundation.h>
#include <objc/runtime.h>
#include <objc/message.h>
#include <notify.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#define STATE_FILE "/var/mobile/Library/Caches/i4battery"
#define NOTE "local.i4.battery"
static int percent = -1, state = 0, inSpringBoard;
static int token = -1;
// Apps cannot read SpringBoard's file: they get the same three facts from the notify state.
static int current(int *p, int *s) {
    if (inSpringBoard) { *p = percent; *s = state; return percent >= 0; }
    uint64_t v = 0;
    if (token < 0 && notify_register_check(NOTE, &token) != NOTIFY_STATUS_OK) return 0;
    if (notify_get_state(token, &v) != NOTIFY_STATUS_OK || !(v >> 16)) return 0;
    *p = v & 0xff; *s = (v >> 8) & 0xff;
    return 1;
}
static IMP swap(const char *cls, const char *sel, IMP imp) {
    Class k = objc_getClass(cls);
    Method m = k ? class_getInstanceMethod(k, sel_registerName(sel)) : NULL;
    return m ? method_setImplementation(m, imp) : NULL;
}
// UIDevice, in apps and in SpringBoard.
static float (*oldLevel)(id, SEL);
static float newLevel(id self, SEL c) { int p, s; float real = oldLevel(self, c); return real >= 0 && current(&p, &s) ? p / 100.f : real; }
static long (*oldDeviceState)(id, SEL);
static long newDeviceState(id self, SEL c) { int p, s; long real = oldDeviceState(self, c); return real && current(&p, &s) ? (s == 1 ? 2 : s == 2 ? 3 : 1) : real; }
// The percentage written beside the icon is its own string in the status bar data: put our
// number in place of the digits, keeping the language's way of writing it.
static NSString *rewrite(NSString *s) {
    int p, st;
    if (!s || !current(&p, &st)) return s;
    NSRange r = [s rangeOfString:@"[0-9]+" options:NSRegularExpressionSearch];
    return r.location == NSNotFound ? s : [s stringByReplacingCharactersInRange:r withString:[NSString stringWithFormat:@"%d", p]];
}
static NSString *(*oldDetail)(id, SEL), *(*oldViewDetail)(id, SEL);
static NSString *newDetail(id self, SEL c) { return rewrite(oldDetail(self, c)); }
static NSString *newViewDetail(id self, SEL c) { return rewrite(oldViewDetail(self, c)); }
// SpringBoard: the published status data and what its own screens ask.
static void (*oldSetPercent)(id, SEL, unsigned long);
static void newSetPercent(id self, SEL c, unsigned long v) { oldSetPercent(self, c, percent >= 0 ? (unsigned long)percent : v); }
static void (*oldSetCharging)(id, SEL, unsigned long);
static void newSetCharging(id self, SEL c, unsigned long v) { oldSetCharging(self, c, percent >= 0 ? (unsigned long)state : v); }
static __weak id provider;
static void (*oldUpdate)(id, SEL);
static void newUpdate(id self, SEL c) { provider = self; oldUpdate(self, c); }
static float (*oldCapacity)(id, SEL);
static float newCapacity(id self, SEL c) { return percent >= 0 ? percent / 100.f : oldCapacity(self, c); }
static int (*oldCapacityPercent)(id, SEL);
static int newCapacityPercent(id self, SEL c) { return percent >= 0 ? percent : oldCapacityPercent(self, c); }
static BOOL (*oldCharging)(id, SEL), (*oldAC)(id, SEL), (*oldFull)(id, SEL), (*oldExternal)(id, SEL);
static BOOL newCharging(id self, SEL c) { return percent >= 0 ? state == 1 : oldCharging(self, c); }
static BOOL newAC(id self, SEL c) { return percent >= 0 ? state != 0 : oldAC(self, c); }
static BOOL newFull(id self, SEL c) { return percent >= 0 ? state == 2 : oldFull(self, c); }
static BOOL newExternal(id self, SEL c) { return percent >= 0 ? state != 0 : oldExternal(self, c); }
static void read_(void) {
    FILE *f = fopen(STATE_FILE, "r");
    if (!f) return;
    int p, s, n = fscanf(f, "%d %d", &p, &s);
    fclose(f);
    if (n != 2 || p < 0 || p > 100 || s < 0 || s > 2 || (p == percent && s == state)) return;
    percent = p; state = s;
    if (token < 0) notify_register_check(NOTE, &token);
    notify_set_state(token, (uint64_t)p | (uint64_t)s << 8 | 1ull << 16);
    notify_post(NOTE);
    id u = provider;
    if (u) ((void (*)(id, SEL))objc_msgSend)(u, sel_registerName("_updateData"));
    FILE *log = fopen("/var/mobile/Library/Caches/i4battery.log", "w");
    if (log) { fprintf(log, "percent %d state %d, provider %s\n", p, s, u ? "refreshed" : "not seen"); fclose(log); }
}
__attribute__((constructor)) static void start(void) {
#ifdef I4_APPS
    if (!strcmp(getprogname(), "SpringBoard")) return;
#endif
    inSpringBoard = !strcmp(getprogname(), "SpringBoard");
    oldLevel = (void *)swap("UIDevice", "batteryLevel", (IMP)newLevel);
    oldDeviceState = (void *)swap("UIDevice", "batteryState", (IMP)newDeviceState);
    oldDetail = (void *)swap("STStatusBarDataBatteryEntry", "detailString", (IMP)newDetail);
    oldViewDetail = (void *)swap("_UIStatusBarDataBatteryEntry", "detailString", (IMP)newViewDetail);
    if (!inSpringBoard) return;
    oldSetPercent = (void *)swap("STMutableBatteryStatusDomainData", "setPercentCharge:", (IMP)newSetPercent);
    oldSetCharging = (void *)swap("STMutableBatteryStatusDomainData", "setChargingState:", (IMP)newSetCharging);
    oldUpdate = (void *)swap("SBSystemStatusBatteryDataProvider", "_updateData", (IMP)newUpdate);
    oldCapacity = (void *)swap("SBUIController", "batteryCapacity", (IMP)newCapacity);
    oldCapacityPercent = (void *)swap("SBUIController", "batteryCapacityAsPercentage", (IMP)newCapacityPercent);
    oldCharging = (void *)swap("SBUIController", "isBatteryCharging", (IMP)newCharging);
    oldAC = (void *)swap("SBUIController", "isOnAC", (IMP)newAC);
    oldFull = (void *)swap("SBUIController", "isFullyCharged", (IMP)newFull);
    oldExternal = (void *)swap("SBUIController", "isConnectedToExternalChargingSource", (IMP)newExternal);
    static dispatch_source_t timer;
    timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), NSEC_PER_SEC, NSEC_PER_SEC / 5);
    dispatch_source_set_event_handler(timer, ^{ read_(); });
    dispatch_resume(timer);
}

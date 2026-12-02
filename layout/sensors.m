// The iPhone 4's proximity sensor and compass for the virtual iPhone.
// Apps: UIDevice proximity and CLLocationManager heading are answered from notify states.
// SpringBoard: turns the files the bridge writes into those states. An app that wants the
// proximity sensor tells the bridge ("i4p1", repeated while it does), which turns it on.
#import <Foundation/Foundation.h>
#include <objc/runtime.h>
#include <objc/message.h>
#include <dlfcn.h>
#include <math.h>
#include <arpa/inet.h>
#include <mach-o/dyld.h>
#include <notify.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>
#ifndef I4_PORT
#define I4_PORT 8102
#endif
#define NEAR "local.i4.proximity"
#define HEADING "local.i4.heading"
static int nearToken = -1, headingToken = -1;
static uint64_t state(const char *name, int *token) {
    uint64_t v = 0;
    if (*token < 0 && notify_register_check(name, token) != NOTIFY_STATUS_OK) return 0;
    notify_get_state(*token, &v);
    return v;
}
static id send0(id o, const char *sel) { return o ? ((id (*)(id, SEL))objc_msgSend)(o, sel_registerName(sel)) : nil; }
static IMP swap(Class k, const char *sel, IMP imp) {
    Method m = k ? class_getInstanceMethod(k, sel_registerName(sel)) : NULL;
    return m ? method_setImplementation(m, imp) : NULL;
}

// MARK: proximity
static int wanted;
static dispatch_source_t beat;
static void say(char what, int value) {
    int s = socket(AF_INET, SOCK_DGRAM, 0);
    if (s < 0) return;
    struct sockaddr_in a = {0};
    a.sin_len = sizeof a; a.sin_family = AF_INET; a.sin_port = htons(I4_PORT);
    inet_pton(AF_INET, "192.168.64.1", &a.sin_addr);
    char m[4] = { 'i', '4', what, value };
    sendto(s, m, 4, 0, (struct sockaddr *)&a, sizeof a);
    close(s);
}
static void tell(int on) { say('p', on ? 1 : 0); }

// MARK: which sensors an app uses
// The iPhone 4 is slow: it runs its GPS, gyroscope and compass only while an app in front asks
// for them ("i4d" and 1 location, 2 motion, 4 heading added up, repeated while so).
static int using, movingKinds;
static int inFront(void) {
    id app = send0((id)objc_getClass("UIApplication"), "sharedApplication");
    return app && ((long (*)(id, SEL))objc_msgSend)(app, sel_registerName("applicationState")) != 2;
}
static void use(int bit, int on) {
    int now = on ? using | bit : using & ~bit;
    if (now == using) return;
    using = now;
    dispatch_async(dispatch_get_main_queue(), ^{
        static dispatch_source_t beat;
        if (inFront()) say('d', using);
        if (beat) return;
        beat = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        dispatch_source_set_timer(beat, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), 2 * NSEC_PER_SEC, NSEC_PER_SEC / 5);
        dispatch_source_set_event_handler(beat, ^{ if (using && inFront()) say('d', using); });
        dispatch_resume(beat);
    });
}
// Each of these methods is passed on as it is (none has more than three arguments); bit > 0 means
// the kind starts, below that it stops.
static struct { const char *cls, *name; int bit; void *(*old)(id, SEL, void *, void *, void *); } watched[] = {
    { "CLLocationManager", "startUpdatingLocation", 1 }, { "CLLocationManager", "requestLocation", 1 },
    { "CLLocationManager", "stopUpdatingLocation", -1 },
    { "CLLocationUpdater", "resume", 1 }, { "CLLocationUpdater", "pause", -1 }, { "CLLocationUpdater", "invalidate", -1 },
    { "CMMotionManager", "startDeviceMotionUpdates", 0x10 }, { "CMMotionManager", "startDeviceMotionUpdatesToQueue:withHandler:", 0x10 },
    { "CMMotionManager", "startDeviceMotionUpdatesUsingReferenceFrame:", 0x10 },
    { "CMMotionManager", "startDeviceMotionUpdatesUsingReferenceFrame:toQueue:withHandler:", 0x10 }, { "CMMotionManager", "stopDeviceMotionUpdates", -0x10 },
    { "CMMotionManager", "startAccelerometerUpdates", 0x20 }, { "CMMotionManager", "startAccelerometerUpdatesToQueue:withHandler:", 0x20 }, { "CMMotionManager", "stopAccelerometerUpdates", -0x20 },
    { "CMMotionManager", "deviceMotion", 0x10 }, { "CMMotionManager", "accelerometerData", 0x20 }, { "CMMotionManager", "gyroData", 0x40 },     // asked for without us seeing the start
    { "CMMotionManager", "startGyroUpdates", 0x40 }, { "CMMotionManager", "startGyroUpdatesToQueue:withHandler:", 0x40 }, { "CMMotionManager", "stopGyroUpdates", -0x40 },
};
static void *watch(id self, SEL c, void *a, void *b, void *d) {
    for (unsigned i = 0; i < sizeof watched / sizeof *watched; i++) {
        if (!watched[i].old || strcmp(watched[i].name, sel_getName(c))) continue;
        int bit = watched[i].bit, on = bit > 0, kind = on ? bit : -bit;
        if (kind == 1) use(1, on);
        else { movingKinds = on ? movingKinds | kind : movingKinds & ~kind; use(2, movingKinds != 0); }
        return watched[i].old(self, c, a, b, d);
    }
    return NULL;
}
// Motion only from the main queue: vphone's own motion library replaces those methods as they load,
// without calling what was there, so this has to come after it.
static void watchInApp(int late) {
    if (!strcmp(getprogname(), "SpringBoard")) return;
    for (unsigned i = 0; i < sizeof watched / sizeof *watched; i++)
        if (!watched[i].old && (late || strcmp(watched[i].cls, "CMMotionManager"))) watched[i].old = (void *)swap(objc_getClass(watched[i].cls), watched[i].name, (IMP)watch);
}
// The "iOS 7" and "Video" icons (ios7/): SpringBoard passes a tap on to the bridge ("i4x" and 1 or 2).
static void relayIcon(const char *name, int value) {
    int t;
    notify_register_dispatch(name, &t, dispatch_get_main_queue(), ^(int token) {
        int s = socket(AF_INET, SOCK_DGRAM, 0);
        if (s < 0) return;
        struct sockaddr_in a = {0};
        a.sin_len = sizeof a; a.sin_family = AF_INET; a.sin_port = htons(I4_PORT);
        inet_pton(AF_INET, "192.168.64.1", &a.sin_addr);
        char m[4] = { 'i', '4', 'x', value };
        sendto(s, m, 4, 0, (struct sockaddr *)&a, sizeof a);
        close(s);
    });
}
static void iconRelays(void) { relayIcon("local.i4.leave", 1); relayIcon("local.i4.video", 2); }
static void (*oldEnable)(id, SEL, BOOL);
static void newEnable(id self, SEL c, BOOL on) {
    oldEnable(self, c, on);
    wanted = on; tell(on);
}
static BOOL enabled(id self, SEL c) { return wanted; }
static BOOL (*oldState)(id, SEL);
static BOOL nearNow(id self, SEL c) { return wanted && (state(NEAR, &nearToken) == 1 || oldState(self, c)); }
static void proximityInApp(void) {
    Class k = objc_getClass("UIDevice");
    if (!k || oldEnable) return;
    oldEnable = (void *)swap(k, "setProximityMonitoringEnabled:", (IMP)newEnable);
    swap(k, "isProximityMonitoringEnabled", (IMP)enabled);
    oldState = (void *)swap(k, "proximityState", (IMP)nearNow);
    int t;
    notify_register_dispatch(NEAR, &t, dispatch_get_main_queue(), ^(int token) {
        if (!wanted) return;
        id device = send0((id)objc_getClass("UIDevice"), "currentDevice");
        [[NSNotificationCenter defaultCenter] postNotificationName:@"UIDeviceProximityStateDidChangeNotification" object:device];
    });
    // Repeated so the bridge notices when the app is gone.
    beat = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(beat, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), 2 * NSEC_PER_SEC, NSEC_PER_SEC / 5);
    dispatch_source_set_event_handler(beat, ^{
        if (!wanted) return;
        id app = send0((id)objc_getClass("UIApplication"), "sharedApplication");
        if (app && ((long (*)(id, SEL))objc_msgSend)(app, sel_registerName("applicationState")) != 2) tell(1);    // not in the background
    });
    dispatch_resume(beat);
}

// MARK: compass
// state: bit 63 valid, bits 0-15 magnetic tenths of a degree, 16-31 true (0xffff unknown), 32-47 accuracy
static char headingTimer;
static double field(id self, SEL c) { return 0; }
static double magnetic(id self, SEL c) { return (state(HEADING, &headingToken) & 0xffff) / 10.0; }
static double truth(id self, SEL c) { uint64_t t = (state(HEADING, &headingToken) >> 16) & 0xffff; return t == 0xffff ? -1 : t / 10.0; }
static double accuracy(id self, SEL c) { return (state(HEADING, &headingToken) >> 32) & 0xffff; }
static id stamp(id self, SEL c) { return [NSDate date]; }
static id makeHeading(void) {
    static Class k;
    if (!k) {
        k = objc_allocateClassPair(objc_getClass("CLHeading"), "I4Heading", 0);
        const char *names[] = { "magneticHeading", "trueHeading", "headingAccuracy", "x", "y", "z", "timestamp" };
        IMP imps[] = { (IMP)magnetic, (IMP)truth, (IMP)accuracy, (IMP)field, (IMP)field, (IMP)field, (IMP)stamp };
        for (int i = 0; i < 7; i++) class_addMethod(k, sel_registerName(names[i]), imps[i], i == 6 ? "@16@0:8" : "d16@0:8");
        objc_registerClassPair(k);
    }
    return [k new];
}
static BOOL available(id self, SEL c) { return YES; }
static void stopHeading(id self, SEL c) {
    use(4, 0);
    dispatch_source_t t = objc_getAssociatedObject(self, &headingTimer);
    if (t) dispatch_source_cancel(t);
    objc_setAssociatedObject(self, &headingTimer, nil, OBJC_ASSOCIATION_RETAIN);
}
static void startHeading(id self, SEL c) {
    if (objc_getAssociatedObject(self, &headingTimer)) return;
    use(4, 1);
    __weak id manager = self;
    __block uint64_t last = 0;
    dispatch_source_t t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(t, DISPATCH_TIME_NOW, NSEC_PER_SEC / 10, NSEC_PER_SEC / 50);
    dispatch_source_set_event_handler(t, ^{
        uint64_t now = state(HEADING, &headingToken);
        id m = manager;
        if (!(now >> 63) || now == last) return;
        last = now;
        id delegate = send0(m, "delegate");
        SEL s = sel_registerName("locationManager:didUpdateHeading:");
        if ([delegate respondsToSelector:s]) ((void (*)(id, SEL, id, id))objc_msgSend)(delegate, s, m, makeHeading());
    });
    objc_setAssociatedObject(self, &headingTimer, t, OBJC_ASSOCIATION_RETAIN);
    dispatch_resume(t);
}
static id heading(id self, SEL c) { return state(HEADING, &headingToken) >> 63 ? makeHeading() : nil; }
static void compassInApp(void) {
    static int done;
    Class k = objc_getClass("CLLocationManager");
    if (done || !k) return;
    done = 1;
    swap(object_getClass(k), "headingAvailable", (IMP)available);
    swap(k, "startUpdatingHeading", (IMP)startHeading);
    swap(k, "stopUpdatingHeading", (IMP)stopHeading);
    swap(k, "heading", (IMP)heading);
}
// MARK: Settings
// The virtual iPhone reports no light sensor, so Settings leaves out its Auto-Brightness switch
// (Accessibility > Display & Text Size). Add it, wired to the page's own getter and setter;
// brightness.m follows what it is set to.
static id (*oldSpecifiers)(id, SEL);
static id specifiers(id self, SEL c) {
    NSArray *all = oldSpecifiers(self, c);
    Class k = objc_getClass("PSSpecifier");
    if (!all || !k) return all;
    for (id s in all) if ([send0(s, "identifier") isEqual:@"I4AutoBrightness"]) return all;
    id group = ((id (*)(id, SEL))objc_msgSend)((id)k, sel_registerName("emptyGroupSpecifier"));
    SEL make = sel_registerName("preferenceSpecifierNamed:target:set:get:detail:cell:edit:");
    id row = ((id (*)(id, SEL, id, id, SEL, SEL, Class, long, Class))objc_msgSend)((id)k, make, @"Auto-Brightness", self,
        sel_registerName("setAutoBrightnessEnabled:specifier:"), sel_registerName("autoBrightnessEnabled:"), Nil, 6 /* switch */, Nil);
    ((void (*)(id, SEL, id))objc_msgSend)(row, sel_registerName("setIdentifier:"), @"I4AutoBrightness");
    NSMutableArray *more = [all mutableCopy];
    [more addObject:group];
    [more addObject:row];
    [self setValue:more forKey:@"_specifiers"];
    return more;
}
static void switchInSettings(void) {
    Class k = objc_getClass("AXDisplayController");
    if (oldSpecifiers || strcmp(getprogname(), "Preferences") || !k) return;
    oldSpecifiers = (void *)swap(k, "specifiers", (IMP)specifiers);
}
// Display & Brightness only moves its slider when CoreBrightness says so, which it does not
// here: watch the value and tell the page's manager that it changed.
static __weak id brightnessManager;
static id (*oldBacklight)(id, SEL, id);
static id backlight(id self, SEL c, id specifier) { brightnessManager = self; return oldBacklight(self, c, specifier); }
static void sliderInSettings(void) {
    Class k = objc_getClass("DBSBrightnessManager");
    if (oldBacklight || strcmp(getprogname(), "Preferences") || !k) return;
    oldBacklight = (void *)swap(k, "backlightValue:", (IMP)backlight);
    static float (*get)(void);
    get = dlsym(dlopen("/System/Library/PrivateFrameworks/BackBoardServices.framework/BackBoardServices", 2), "BKSDisplayBrightnessGetCurrent");
    if (!oldBacklight || !get) return;
    static dispatch_source_t timer;
    static float last = -1;
    timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(timer, DISPATCH_TIME_NOW, NSEC_PER_SEC / 5, NSEC_PER_SEC / 20);
    dispatch_source_set_event_handler(timer, ^{
        id m = brightnessManager;
        float now = get();
        if (!m || fabsf(now - last) < 0.005f) return;
        last = now;
        SEL s = sel_registerName("brightnessChangedExternally");
        if ([m respondsToSelector:s]) ((void (*)(id, SEL))objc_msgSend)(m, s);
    });
    dispatch_resume(timer);
}
// MARK: Siri
// Siri does not work in the virtual iPhone and the request for permission is never answered:
// apps that wait for it (setup pages) stay stuck. Answer "denied" if nothing else does.
static void (*oldSiri)(id, SEL, void (^)(long));
static void siri(id self, SEL c, void (^handler)(long)) {
    __block int answered = 0;
    void (^once)(long) = ^(long status) {
        dispatch_async(dispatch_get_main_queue(), ^{ if (!answered++ && handler) handler(status); });
    };
    oldSiri(self, c, once);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ once(2 /* denied */); });
}
static void siriInApp(void) {
    Class k = objc_getClass("INPreferences");
    if (oldSiri || !k) return;
    oldSiri = (void *)swap(object_getClass(k), "requestSiriAuthorization:", (IMP)siri);
}
static void added(const struct mach_header *h, intptr_t slide) { siriInApp(); compassInApp(); watchInApp(0); switchInSettings(); sliderInSettings();
    // A framework loaded later has its classes only after this: look once more then.
    static int again;
    if (!again && strcmp(getprogname(), "SpringBoard")) { again = 1; dispatch_async(dispatch_get_main_queue(), ^{ again = 0; watchInApp(1); }); }
}

// MARK: SpringBoard: files to notify states
static void publish(const char *name, int *token, uint64_t v) {
    if (*token < 0) notify_register_check(name, token);
    notify_set_state(*token, v);
    notify_post(name);
}
static void relay(void) {
    static dispatch_source_t timer;
    static uint64_t lastNear, lastHeading;
    timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), NSEC_PER_SEC / 10, NSEC_PER_SEC / 50);
    dispatch_source_set_event_handler(timer, ^{
        FILE *f = fopen("/var/mobile/Library/Caches/i4proximity", "r");
        if (f) {
            uint64_t v = fgetc(f) == '1';
            fclose(f);
            if (v != lastNear) { lastNear = v; publish(NEAR, &nearToken, v); }
        }
        f = fopen("/var/mobile/Library/Caches/i4heading", "r");
        if (f) {
            double m, t, a;
            if (fscanf(f, "%lf %lf %lf", &m, &t, &a) == 3 && m >= 0 && m <= 360) {
                uint64_t v = 1ull << 63 | (uint64_t)(m * 10) | (uint64_t)(t < 0 ? 0xffff : (int)(t * 10)) << 16 | (uint64_t)(a < 0 ? 0 : (int)a) << 32;
                if (v != lastHeading) { lastHeading = v; publish(HEADING, &headingToken, v); }
            }
            fclose(f);
        }
    });
    dispatch_resume(timer);
}
__attribute__((constructor)) static void start(void) {
#ifdef I4_APPS
    if (!strcmp(getprogname(), "SpringBoard")) return;
#endif
    if (!strcmp(getprogname(), "SpringBoard")) { relay(); iconRelays(); }
    dispatch_async(dispatch_get_main_queue(), ^{ proximityInApp(); compassInApp(); watchInApp(1); siriInApp(); });
    _dyld_register_func_for_add_image(added);
}

// Tells the Mac when something in the virtual iPhone asks for haptic feedback: the VM
// has no motor, so i4bridge passes it to the iPhone 4. A datagram to the host, nothing
// else in it than how long to buzz.
#import <Foundation/Foundation.h>
#include <objc/runtime.h>
#include <objc/message.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <unistd.h>
#include <dlfcn.h>
#include <CoreGraphics/CGGeometry.h>
#include <stdio.h>
#include <string.h>

#ifndef I4_PORT
#define I4_PORT 8102
#endif
static void buzz(unsigned char ms) {
    static int s = -1;
    if (s < 0) s = socket(AF_INET, SOCK_DGRAM, 0);
    struct sockaddr_in a = { 0 };
    a.sin_len = sizeof a; a.sin_family = AF_INET; a.sin_port = htons(I4_PORT);
    a.sin_addr.s_addr = inet_addr("192.168.64.1");      // the Mac, on the VM's NAT network
    unsigned char m[4] = { 'i', '4', 'h', ms };
    sendto(s, m, sizeof m, MSG_DONTWAIT, (struct sockaddr *)&a, sizeof a);
}
// Every UIKit feedback generator, public (impact, success/error, selection) or private
// (switches, long press, drag, edges...), passes through one of two methods of the base
// class. With no haptic hardware UIKit goes no further, so these are the places to look.
static void feedback(unsigned char ms) {
    static CFAbsoluteTime last;                  // one action can pass both
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - last > 0.08) { last = now; buzz(ms); }
}
static unsigned char lengthFor(id generator) {
    const char *name = class_getName(object_getClass(generator));
    if (strstr(name, "Notification") || strstr(name, "EventBehavior")) {       // which one buzzes long
        FILE *f = fopen("/var/mobile/Library/Caches/i4haptic.log", "a");
        if (f) { fprintf(f, "%.2f long buzz: %s in %s\n", CFAbsoluteTimeGetCurrent(), name, getprogname()); fclose(f); }
    }
    return strstr(name, "Notification") || strstr(name, "EventBehavior") ? 90 : strstr(name, "Selection") ? 10 : 30;
}
static void (*origUpdate)(id, SEL, SEL);
static void update(id self, SEL c, SEL what) {
    // Preparing and releasing a generator come through here too; only actions buzz.
    const char *s = sel_getName(what);
    if (strcasestr(s, "occurred") || strcasestr(s, "changed") || strcasestr(s, "playEvent")) feedback(lengthFor(self));
    origUpdate(self, c, what);
}
static void (*origPlayFeedback)(id, SEL, id, double, double *, BOOL, CGPoint);
static void playFeedback(id self, SEL c, id what, double interval, double *since, BOOL regular, CGPoint p) {
    feedback(lengthFor(self));
    origPlayFeedback(self, c, what, interval, since, regular, p);
}

// The classic vibrations are C calls into AudioToolbox: replaced in the app's own images.
typedef uint32_t SoundID;
static void (*realSound)(SoundID), (*realAlert)(SoundID), (*realPattern)(SoundID, id, NSDictionary *);
static void pattern(NSDictionary *d) {
    NSArray *steps = [d isKindOfClass:[NSDictionary class]] ? d[@"VibePattern"] : nil;
    int64_t at = 0;
    for (NSUInteger i = 0; i + 1 < steps.count && i < 80; i += 2) {
        BOOL on = [steps[i] boolValue]; int ms = [steps[i + 1] intValue];
        for (int done = 0; on && done < ms && done < 5000; done += 250) {
            unsigned char piece = ms - done > 250 ? 250 : ms - done;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (at + done) * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ buzz(piece); });
        }
        at += ms;
    }
}
static void mySound(SoundID s) { if (s == 4095) buzz(250); realSound(s); }
static void myAlert(SoundID s) { if (s == 4095) buzz(250); realAlert(s); }
static void myPattern(SoundID s, id x, NSDictionary *options) { pattern(options); realPattern(s, x, options); }
struct interpose { const void *replacement, *replacee; };
extern const struct mach_header *_dyld_get_image_header(uint32_t);
extern uint32_t _dyld_image_count(void);
extern const char *_dyld_get_image_name(uint32_t);
static void interposeSounds(void) {
    void (*dynamic)(const struct mach_header *, const struct interpose *, size_t) = dlsym(RTLD_DEFAULT, "dyld_dynamic_interpose");
    realSound = dlsym(RTLD_DEFAULT, "AudioServicesPlaySystemSound");
    realAlert = dlsym(RTLD_DEFAULT, "AudioServicesPlayAlertSound");
    realPattern = dlsym(RTLD_DEFAULT, "AudioServicesPlaySystemSoundWithVibration");
    if (!dynamic || !realSound || !realAlert || !realPattern) return;
    struct interpose list[] = { { (void *)mySound, (void *)realSound }, { (void *)myAlert, (void *)realAlert }, { (void *)myPattern, (void *)realPattern } };
    for (uint32_t i = 0; i < _dyld_image_count(); i++) {
        const char *path = _dyld_get_image_name(i);
        if (path && strstr(path, "/containers/Bundle/Application/")) dynamic(_dyld_get_image_header(i), list, 3);
    }
}

// The keyboard's feedback: one generator does click and haptic. "KeyboardVisceral" is the
// Sounds & Haptics > Keyboard Feedback > Haptic switch.
static void key(void) {
    Boolean found = false;
    Boolean on = CFPreferencesGetAppBooleanValue(CFSTR("KeyboardVisceral"), CFSTR("com.apple.keyboard.preferences"), &found);
    // One press calls the generator several times: one buzz for it.
    static CFAbsoluteTime last;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (on && found && now - last > 0.12) { last = now; buzz(15); }
}
static void (*origKey)(id, SEL, NSInteger);
static void keyAction(id self, SEL c, NSInteger a) { key(); origKey(self, c, a); }
static void (*origKeyAt)(id, SEL, NSInteger, CGPoint);
static void keyActionAt(id self, SEL c, NSInteger a, CGPoint p) { key(); origKeyAt(self, c, a, p); }
static void (*origKeyLen)(id, SEL, NSInteger, NSInteger, CGPoint);
static void keyActionLen(id self, SEL c, NSInteger a, NSInteger n, CGPoint p) { key(); origKeyLen(self, c, a, n, p); }
static void swap(const char *cls, const char *name, IMP imp, void *orig) {
    Class k = objc_getClass(cls);
    Method m = k ? class_getInstanceMethod(k, sel_registerName(name)) : NULL;
    if (m) *(IMP *)orig = method_setImplementation(m, imp);
}
// Alarms, timers and notifications play a TLAlert with a vibration. The VM cannot
// vibrate, so buzz the phone while one with a vibration pattern plays.
static dispatch_source_t ringing;
static void quiet(void) { if (ringing) { dispatch_source_cancel(ringing); ringing = nil; } }
static void note(const char *what, long kind) {
    FILE *f = fopen("/var/mobile/Library/Caches/i4haptic.log", "a");
    if (f) { fprintf(f, "%.2f %s %ld\n", CFAbsoluteTimeGetCurrent(), what, kind); fclose(f); }
}
// Returns whether this alert is the one that vibrates now. A timer also plays a second,
// silent alert and gets an immediate "completed 5" while it goes on ringing, so only
// stopPlayingAlerts, or the vibrating alert ending any other way, stops the buzzing.
static id vibrating;
static void ring(id alert) {
    SEL v = sel_registerName("vibrationIdentifier"), t = sel_registerName("type");
    NSString *pattern = [alert respondsToSelector:v] ? ((id (*)(id, SEL))objc_msgSend)(alert, v) : nil;
    long type = [alert respondsToSelector:t] ? ((long (*)(id, SEL))objc_msgSend)(alert, t) : -1;
    note(pattern.length ? "alert" : "alert without vibration", type);
    // Which pattern and tone: needed to look the real rhythm up in ToneLibrary.
    FILE *f = fopen("/var/mobile/Library/Caches/i4haptic.log", "a");
    SEL tone = sel_registerName("toneIdentifier");
    NSString *toneName = [alert respondsToSelector:tone] ? ((id (*)(id, SEL))objc_msgSend)(alert, tone) : nil;
    if (f) { fprintf(f, "  vibration %s tone %s\n", pattern.UTF8String ?: "-", toneName.UTF8String ?: "-"); fclose(f); }
    if (!pattern.length || [pattern hasSuffix:@"none"] || [pattern hasSuffix:@"None"]) return;
    quiet();
    vibrating = alert;
    __block int left = 60;                      // at most a minute, should the end go unseen
    ringing = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(ringing, DISPATCH_TIME_NOW, NSEC_PER_SEC, 20 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(ringing, ^{ if (--left < 0) quiet(); else buzz(250); });
    dispatch_resume(ringing);
}
static void (*origPlay)(id, SEL, id, void (^)(long, NSError *));
static void playAlert(id self, SEL c, id alert, void (^done)(long, NSError *)) {
    dispatch_async(dispatch_get_main_queue(), ^{ ring(alert); });
    void (^wrapped)(long, NSError *) = ^(long how, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{ note("completed", how); if (alert == vibrating && how != 5) quiet(); });
        if (done) done(how, error);
    };
    origPlay(self, c, alert, wrapped);
}
static BOOL (*origStop)(id, SEL, id, id, long);
static BOOL stopAlerts(id self, SEL c, id alerts, id options, long how) {
    dispatch_async(dispatch_get_main_queue(), ^{ note("stop", how); quiet(); });
    return origStop(self, c, alerts, options, how);
}
static void installAlerts(void) {
    static int done;
    if (done || strcmp(getprogname(), "SpringBoard") || !objc_getClass("TLAlertController")) return;
    done = 1;
    swap("TLAlertController", "playAlert:withCompletionHandler:", (IMP)playAlert, &origPlay);
    swap("TLAlertController", "stopPlayingAlerts:withOptions:playbackCompletionType:", (IMP)stopAlerts, &origStop);
    note("alert hooks", origPlay && origStop);
}
static void install(void) {
    static int done;
    if (done || !objc_getClass("UIImpactFeedbackGenerator")) return;
    done = 1;
    swap("UIFeedbackGenerator", "_clientDidUpdateGeneratorWithSelector:", (IMP)update, &origUpdate);
    swap("UIFeedbackGenerator", "_playFeedback:withMinimumIntervalPassed:since:prefersRegularPace:atLocation:", (IMP)playFeedback, &origPlayFeedback);
    swap("_UIKBFeedbackGenerator", "actionOccurred:", (IMP)keyAction, &origKey);
    swap("_UIKBFeedbackGenerator", "actionOccurred:atLocation:", (IMP)keyActionAt, &origKeyAt);
    swap("_UIKBFeedbackGenerator", "actionOccurred:textLength:atLocation:", (IMP)keyActionLen, &origKeyLen);
}
__attribute__((constructor)) static void start(void) {
#ifdef I4_APPS
    if (!strcmp(getprogname(), "SpringBoard")) return;    // it has the copy in libhapticsfix: not twice
#endif
    install();
    // UIKit may not be loaded yet when the hook comes in.
    dispatch_async(dispatch_get_main_queue(), ^{ install(); installAlerts(); interposeSounds(); });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 8 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ installAlerts(); });
}

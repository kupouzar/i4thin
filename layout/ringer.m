// The iPhone 4's ring/silent switch, mirrored: the bridge writes "0" or "1" (silent)
// to a file, and SpringBoard sets its ringer to match.
#import <Foundation/Foundation.h>
#include <objc/runtime.h>
#include <objc/message.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
static void note(const char *fmt, const char *s) {
    FILE *f = fopen("/var/mobile/Library/Caches/i4ringer.log", "a");
    if (f) { fprintf(f, fmt, s); fclose(f); }
}
static id send0(id o, const char *sel) {
    SEL s = sel_registerName(sel);
    return o && [o respondsToSelector:s] ? ((id (*)(id, SEL))objc_msgSend)(o, s) : nil;
}
static void apply(BOOL silent) {
    id app = send0((id)objc_getClass("UIApplication"), "sharedApplication");
    id ringer = send0(app, "ringerControl");
    SEL set = sel_registerName("setRingerMuted:withFeedback:reason:clientType:");
    Method m = ringer ? class_getInstanceMethod(object_getClass(ringer), set) : NULL;
    if (!m || method_getNumberOfArguments(m) != 6) { note("no ringer interface%s\n", ""); return; }
    char reason[8] = "", type[8] = "";
    method_getArgumentType(m, 4, reason, sizeof reason); method_getArgumentType(m, 5, type, sizeof type);
    note("signature %s", method_getTypeEncoding(m)); note(" -> %s\n", silent ? "silent" : "ring");
    // Only call with the argument kinds this expects: an object and an integer.
    if (reason[0] != '@' || !strchr("iIqQ", type[0])) return;
    ((void (*)(id, SEL, BOOL, BOOL, NSString *, unsigned long))objc_msgSend)(ringer, set, silent, YES, @"i4thin", 0);
    // iOS shows its ringer pill for the hardware switch only: put it up the same way it does.
    Class hudClass = objc_getClass("SBRingerHUDViewController");
    SEL make = sel_registerName("initWithActivatedForPreviewing:"), up = sel_registerName("ringerHUDViewControllerWantsToBePresented:"),
        down = sel_registerName("ringerHUDViewControllerWantsToBeDismissed:");
    static id shown;
    if (!hudClass || ![ringer respondsToSelector:up] || ![hudClass instancesRespondToSelector:make]) { note("no ringer pill%s\n", ""); return; }
    if (shown && [ringer respondsToSelector:down]) ((void (*)(id, SEL, id))objc_msgSend)(ringer, down, shown);
    shown = ((id (*)(id, SEL, BOOL))objc_msgSend)([hudClass alloc], make, NO);
    ((void (*)(id, SEL, id))objc_msgSend)(shown, sel_registerName("setDelegate:"), ringer);
    ((void (*)(id, SEL, id))objc_msgSend)(ringer, up, shown);
    id held = shown;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if (shown == held && [ringer respondsToSelector:down]) { ((void (*)(id, SEL, id))objc_msgSend)(ringer, down, held); shown = nil; }
    });
    // Its picture and words follow the state: ask once it is on screen.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 5), dispatch_get_main_queue(), ^{
        SEL state = sel_registerName("_updateStateAnimated:invert:");
        if (shown == held && [held respondsToSelector:state]) ((void (*)(id, SEL, BOOL, BOOL))objc_msgSend)(held, state, YES, NO);
        // Without the hardware switch it cannot tell which way things stand: say so ourselves.
        id pill = send0(held, "pillView");
        if (pill) ((void (*)(id, SEL, unsigned long))objc_msgSend)(pill, sel_registerName("setState:"), silent ? 1 : 2);   // Silent Mode On / Off
    });
    note("pill asked for%s\n", "");
}
__attribute__((constructor)) static void start(void) {
    if (strcmp(getprogname(), "SpringBoard")) return;
    static dispatch_source_t timer;
    static int last = -1;
    timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), NSEC_PER_SEC / 2, NSEC_PER_SEC / 10);
    dispatch_source_set_event_handler(timer, ^{
        FILE *f = fopen("/var/mobile/Library/Caches/i4ringer", "r");
        if (!f) return;
        int c = fgetc(f); fclose(f);
        int silent = c == '1';
        if (silent != last) { last = silent; apply(silent); }
    });
    dispatch_resume(timer);
}

// SpringBoard add-on: while i4thin is in front and alive, the Home and volume buttons
// go to the virtual iPhone. Everything else is untouched.
#import <UIKit/UIKit.h>
#include <notify.h>
#include <objc/runtime.h>
#include <objc/message.h>
#include <time.h>
#include <dlfcn.h>

static BOOL forApp(void) {
    id springboard = [UIApplication sharedApplication];
    SEL front = sel_registerName("_accessibilityFrontMostApplication");
    if (![springboard respondsToSelector:front]) return NO;
    id app = ((id (*)(id, SEL))objc_msgSend)(springboard, front);
    SEL ident = sel_registerName("bundleIdentifier");
    if (![app respondsToSelector:ident]) ident = sel_registerName("displayIdentifier");
    if (![app respondsToSelector:ident]) return NO;
    if (![((id (*)(id, SEL))objc_msgSend)(app, ident) isEqual:@"local.i4thin"]) return NO;
    Class lock = objc_getClass("SBLockScreenManager");
    if (lock) {
        id manager = ((id (*)(id, SEL))objc_msgSend)((id)lock, sel_registerName("sharedInstance"));
        SEL locked = sel_registerName("isUILocked");
        if ([manager respondsToSelector:locked] && ((BOOL (*)(id, SEL))objc_msgSend)(manager, locked)) return NO;
    }
    // The app stamps the time every second. If it hangs, Home works as usual again.
    static int token = -1;
    if (token < 0 && notify_register_check("local.i4thin.alive", &token) != NOTIFY_STATUS_OK) return NO;
    uint64_t stamp = 0;
    notify_get_state(token, &stamp);
    return (uint64_t)time(NULL) - stamp <= 3;
}
static BOOL (*origClick)(id, SEL);
static BOOL click(id self, SEL cmd) {
    if (forApp()) { notify_post("local.i4thin.home"); return YES; }
    return origClick(self, cmd);
}
static BOOL (*origDouble)(id, SEL);
static BOOL doubleTap(id self, SEL cmd) {
    if (forApp()) { notify_post("local.i4thin.switcher"); return YES; }
    return origDouble(self, cmd);
}
// Volume buttons are read from the HID system, which reports press and release; the virtual
// iPhone does its own repeating. SpringBoard's own handling is swallowed.
typedef void *HIDClient, *HIDEvent;
static BOOL hidSeen;
static void ringer(BOOL muted);
// The ring/silent switch as the HID system reports it (usage Telephony/0x2E). In Guided Access
// the phone ignores the switch, so this is the only word of it. Value 1 is taken to mean
// "ring"; whenever SpringBoard itself reacts (outside Guided Access) that is checked and kept.
static int switchValue = -1;
static CFAbsoluteTime switchAt;
static void ringSwitch(int value) {
    switchValue = value; switchAt = CFAbsoluteTimeGetCurrent();
    static int guided = -1;
    if (guided < 0) notify_register_check("local.i4thin.guided", &guided);
    uint64_t state = 0; notify_get_state(guided, &state);
    NSLog(@"i4thin home: ring switch %d, guided %d", value, (int)state);
    if (state == 1 && forApp()) ringer((value != 0) == [[NSUserDefaults standardUserDefaults] boolForKey:@"i4thinSwitchInverted"]);
}
// Which hardware key went by, for the app to pass to the Mac's log: finds out what a button
// sends without a cable.
static void tellKey(long page, long usage, long down) {
    static int token = -1;
    if (token < 0) notify_register_check("local.i4thin.key", &token);
    notify_set_state(token, (uint64_t)(page & 0xffff) << 32 | (uint64_t)(usage & 0xffff) << 8 | (down != 0));
    notify_post("local.i4thin.key");
}
static int (*eventType)(HIDEvent);
static long (*eventValue)(HIDEvent, uint32_t);
static void hidEvent(void *target, void *refcon, void *service, HIDEvent event) {
    if (eventType(event) != 3) return;                       // keyboard
    long page = eventValue(event, 3 << 16), usage = eventValue(event, 3 << 16 | 1), down = eventValue(event, 3 << 16 | 2);
    tellKey(page, usage, down);
    if (page == 0x0B && usage == 0x2E) { ringSwitch((int)down); return; }
    // In Guided Access the phone itself ignores the lock button (unless that option is on), so it
    // can lock the virtual iPhone instead. Outside Guided Access it is left to this phone.
    if (page == 0x0C && usage == 0x30) {
        static int guided_ = -1;
        if (guided_ < 0) notify_register_check("local.i4thin.guided", &guided_);
        uint64_t state = 0; notify_get_state(guided_, &state);
        static int told_ = 0;
        if (told_ < 12) { told_++; NSLog(@"i4thin home: lock key %s, guided %d", down ? "down" : "up", (int)state); }
        if (!down && state == 1 && forApp()) notify_post("local.i4thin.power");
        return;
    }
    // In Guided Access the Home press never reaches SpringBoard's handler, only this level.
    if (page == 0x0C && usage == 0x40) {
        static int guided = -1;
        if (guided < 0) notify_register_check("local.i4thin.guided", &guided);
        uint64_t state = 0; notify_get_state(guided, &state);
        static int told_ = 0;
        if (told_ < 12) { told_++; NSLog(@"i4thin home: home key %s, guided %d", down ? "down" : "up", (int)state); }
        if (!down && state == 1 && forApp()) {
            notify_post("local.i4thin.home");
        }
        return;
    }
    if (page != 0x0C || (usage != 0xE9 && usage != 0xEA)) return;
    static int told = 0;
    if (told < 12) { told++; NSLog(@"i4thin home: volume key %lx %s", usage, down ? "down" : "up"); }
    hidSeen = YES;
    // Press and release are passed on as they are. A release goes even if the app has just left
    // the front, so the virtual button never stays down.
    static BOOL sent[2];
    int i = usage == 0xE9 ? 0 : 1;
    if (down && forApp()) { sent[i] = YES; notify_post(i ? "local.i4thin.voldown.down" : "local.i4thin.volup.down"); }
    else if (!down && sent[i]) { sent[i] = NO; notify_post(i ? "local.i4thin.voldown.up" : "local.i4thin.volup.up"); }
}
static void watchKeys(void) {
    void *iokit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW);
    HIDClient (*create)(CFAllocatorRef) = dlsym(iokit, "IOHIDEventSystemClientCreate");
    void (*schedule)(HIDClient, CFRunLoopRef, CFStringRef) = dlsym(iokit, "IOHIDEventSystemClientScheduleWithRunLoop");
    void (*callback)(HIDClient, void *, void *, void *) = dlsym(iokit, "IOHIDEventSystemClientRegisterEventCallback");
    eventType = dlsym(iokit, "IOHIDEventGetType");
    eventValue = dlsym(iokit, "IOHIDEventGetIntegerValue");
    if (!create || !schedule || !callback || !eventType || !eventValue) { NSLog(@"i4thin home: no HID events"); return; }
    HIDClient client = create(kCFAllocatorDefault);
    if (!client) return;
    schedule(client, CFRunLoopGetMain(), kCFRunLoopCommonModes);
    callback(client, (void *)hidEvent, NULL, NULL);
    NSLog(@"i4thin home: watching volume keys");
}
// Until a HID event has been seen, SpringBoard's own press still gives one step.
static void (*origUp)(id, SEL);
static void volumeUp(id self, SEL cmd) {
    if (!forApp()) { origUp(self, cmd); return; }
    if (!hidSeen) notify_post("local.i4thin.volup");
}
static void (*origDown)(id, SEL);
static void volumeDown(id self, SEL cmd) {
    if (!forApp()) { origDown(self, cmd); return; }
    if (!hidSeen) notify_post("local.i4thin.voldown");
}
// The ring/silent switch: remembered where the app can read it, and announced.
static void ringer(BOOL muted) {
    static int token = -1;
    if (token < 0) notify_register_check("local.i4thin.ringer", &token);
    notify_set_state(token, muted ? 2 : 1);
    notify_post("local.i4thin.ringer");
}
// This phone's Wi-Fi bars for the virtual iPhone's status bar: state 1 none, 2 + bars otherwise.
static void publishWifi(void) {
    static int token = -1; static uint64_t last;
    if (token < 0) notify_register_check("local.i4thin.wifi", &token);
    Class k = objc_getClass("SBWiFiManager");
    SEL shared = sel_registerName("sharedInstance"), bars = sel_registerName("signalStrengthBars"), joined = sel_registerName("isAssociated");
    if (!k || ![k respondsToSelector:shared]) return;
    id m = ((id (*)(id, SEL))objc_msgSend)((id)k, shared);
    if (![m respondsToSelector:bars] || ![m respondsToSelector:joined]) return;
    uint64_t now = 1;
    if (((BOOL (*)(id, SEL))objc_msgSend)(m, joined)) { int n = ((int (*)(id, SEL))objc_msgSend)(m, bars); now = 2 + (n < 0 ? 0 : n > 3 ? 3 : n); }
    if (now == last) return;
    last = now;
    notify_set_state(token, now); notify_post("local.i4thin.wifi");
}
static void (*origRinger)(id, SEL, BOOL);
static void setRinger(id self, SEL cmd, BOOL muted) {
    origRinger(self, cmd, muted); ringer(muted);
    if (switchValue >= 0 && CFAbsoluteTimeGetCurrent() - switchAt < 1)
        [[NSUserDefaults standardUserDefaults] setBool:(switchValue != 0) == (muted != 0) forKey:@"i4thinSwitchInverted"];
}
// The ringer switch's overlay stays away over the app: the virtual iPhone shows its own.
static void (*origHUD)(id, SEL, id, double);
static void presentHUD(id self, SEL c, id view, double delay) {
    if (forApp() && strstr(class_getName(object_getClass(view)), "Ringer")) return;
    origHUD(self, c, view, delay);
}
// Control Center and Notification Center stay shut over the app, so its swipes reach the
// virtual iPhone. Each of these starts one of the two.
static void (*origCCBegin)(id, SEL, CGPoint);
static void ccBegin(id self, SEL c, CGPoint p) { if (!forApp()) origCCBegin(self, c, p); }
static void (*origCCPresent)(id, SEL, BOOL);
static void ccPresent(id self, SEL c, BOOL a) { if (!forApp()) origCCPresent(self, c, a); }
static void (*origNCBegin)(id, SEL, CGPoint);
static void ncBegin(id self, SEL c, CGPoint p) { if (!forApp()) origNCBegin(self, c, p); }
static void (*origNCPresent)(id, SEL, BOOL);
static void ncPresent(id self, SEL c, BOOL a) { if (!forApp()) origNCPresent(self, c, a); }
static void hook(const char *cls, const char *name, IMP replacement, void *original) {
    Method m = class_getInstanceMethod(objc_getClass(cls), sel_registerName(name));
    if (m) *(IMP *)original = method_setImplementation(m, replacement);
    else NSLog(@"i4thin home: %s has no %s", cls, name);
}
// Guided Access shows "Guided Access is enabled. Triple-click the home button to exit."
// on every Home press. While i4thin is in front that press is the virtual iPhone's, so the
// notice is hidden. Found by its wording, whichever process and view draws it.
static BOOL appInGuidedAccess(void) {
    static int alive = -1, guided = -1;
    if (alive < 0) notify_register_check("local.i4thin.alive", &alive);
    if (guided < 0) notify_register_check("local.i4thin.guided", &guided);
    uint64_t stamp = 0, state = 0;
    notify_get_state(alive, &stamp); notify_get_state(guided, &state);
    return state == 1 && (uint64_t)time(NULL) - stamp <= 3;
}
static void hideNotice(UILabel *label, NSString *text) {
    if (![text isKindOfClass:[NSString class]]) return;
    if ([text rangeOfString:@"Triple-click" options:NSCaseInsensitiveSearch].location == NSNotFound || !appInGuidedAccess()) return;
    // The label may not be in its banner yet: look once it is.
    dispatch_async(dispatch_get_main_queue(), ^{
        UIView *v = label;
        while (v.superview && ![v.superview isKindOfClass:[UIWindow class]] && v.superview.bounds.size.height < 240) v = v.superview;
        NSLog(@"i4thin home: hiding notice in %s (%s)", class_getName([v class]), class_getName([v.window class]));
        v.hidden = YES; v.alpha = 0; label.hidden = YES;
    });
}
static void (*origText)(id, SEL, NSString *);
static void setText(UILabel *self, SEL c, NSString *text) { origText(self, c, text); hideNotice(self, text); }
static void (*origAttributed)(id, SEL, NSAttributedString *);
static void setAttributed(UILabel *self, SEL c, NSAttributedString *text) { origAttributed(self, c, text); hideNotice(self, text.string); }

@interface WifiTimer : NSObject @end
@implementation WifiTimer
+ (void)tick { publishWifi(); }
@end
__attribute__((constructor)) static void start(void) {
    // SpringBoard's classes exist by the time the main queue runs.
    dispatch_async(dispatch_get_main_queue(), ^{
        hook("UILabel", "setText:", (IMP)setText, &origText);
        hook("UILabel", "setAttributedText:", (IMP)setAttributed, &origAttributed);
        // The other process this loads into only needs the notice hidden.
        if (![[[NSBundle mainBundle] bundleIdentifier] isEqualToString:@"com.apple.springboard"]) { NSLog(@"i4thin home: notice filter ready"); return; }
        hook("SBUIController", "clickedMenuButton", (IMP)click, &origClick);
        hook("SBUIController", "handleMenuDoubleTap", (IMP)doubleTap, &origDouble);
        hook("VolumeControl", "increaseVolume", (IMP)volumeUp, &origUp);
        hook("VolumeControl", "decreaseVolume", (IMP)volumeDown, &origDown);
        hook("SBMediaController", "setRingerMuted:", (IMP)setRinger, &origRinger);
        hook("SBHUDController", "presentHUDView:autoDismissWithDelay:", (IMP)presentHUD, &origHUD);
        watchKeys();
        [NSTimer scheduledTimerWithTimeInterval:2 target:[WifiTimer class] selector:@selector(tick) userInfo:nil repeats:YES];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            Class media = objc_getClass("SBMediaController");
            id shared = media ? ((id (*)(id, SEL))objc_msgSend)((id)media, sel_registerName("sharedInstance")) : nil;
            if ([shared respondsToSelector:sel_registerName("isRingerMuted")])
                ringer(((BOOL (*)(id, SEL))objc_msgSend)(shared, sel_registerName("isRingerMuted")));
        });
        hook("SBControlCenterController", "beginTransitionWithTouchLocation:", (IMP)ccBegin, &origCCBegin);
        hook("SBControlCenterController", "presentAnimated:", (IMP)ccPresent, &origCCPresent);
        hook("SBNotificationCenterController", "beginPresentationWithTouchLocation:", (IMP)ncBegin, &origNCBegin);
        hook("SBNotificationCenterController", "presentAnimated:", (IMP)ncPresent, &origNCPresent);
        NSLog(@"i4thin home: ringer %p", origRinger);
        NSLog(@"i4thin home: ready (%p %p %p %p) panels (%p %p %p %p)", origClick, origDouble, origUp, origDown,
              origCCBegin, origCCPresent, origNCBegin, origNCPresent);
    });
}

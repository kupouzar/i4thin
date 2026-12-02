// With an app in landscape the virtual iPhone still draws a portrait status bar down one side:
// the app switcher's window keeps one for the front app even when that app hides it. iPhones
// show none in landscape, so keep it hidden while the front app is turned.
#import <Foundation/Foundation.h>
#include <objc/runtime.h>
#include <objc/message.h>
#include <string.h>
#include <stdlib.h>
static id send0(id o, const char *s) { return o && [o respondsToSelector:sel_registerName(s)] ? ((id (*)(id, SEL))objc_msgSend)(o, sel_registerName(s)) : nil; }
static void apply(void) {
    id app = send0((id)objc_getClass("UIApplication"), "sharedApplication");
    SEL turned = sel_registerName("_frontMostAppOrientation");
    if (![app respondsToSelector:turned]) return;
    long o = ((long (*)(id, SEL))objc_msgSend)(app, turned);
    int hide = (o == 3 || o == 4) && send0(app, "_accessibilityFrontMostApplication");
    static int hiding;
    if (!hide && !hiding) return;
    hiding = hide;
    Class wrapper = objc_getClass("UIStatusBar_Base"), switcher = objc_getClass("SBMainSwitcherWindow");
    NSMutableArray *queue = [NSMutableArray array];
    for (id scene in [send0(app, "connectedScenes") allObjects])
        for (id window in (NSArray *)send0(scene, "windows")) if ([window isKindOfClass:switcher]) [queue addObject:window];
    for (NSUInteger i = 0; i < queue.count && i < 1500; i++) {
        id view = queue[i];
        if ([view isKindOfClass:wrapper]) { ((void (*)(id, SEL, BOOL))objc_msgSend)(view, sel_registerName("setHidden:"), hide); continue; }
        [queue addObjectsFromArray:(NSArray *)send0(view, "subviews")];
    }
}
__attribute__((constructor)) static void start(void) {
    if (strcmp(getprogname(), "SpringBoard")) return;
    static dispatch_source_t timer;
    timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), NSEC_PER_SEC / 5, NSEC_PER_SEC / 20);
    dispatch_source_set_event_handler(timer, ^{ apply(); });
    dispatch_resume(timer);
}

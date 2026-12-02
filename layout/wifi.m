// The iPhone 4's Wi-Fi signal in the virtual iPhone's status bar (which is on Ethernet and shows
// none). The bridge writes the bars, 0 to 3, or -1 for no Wi-Fi, to a file; SpringBoard publishes
// them the way it does its own. Only the status bar: Settings and the network itself are untouched.
#import <Foundation/Foundation.h>
#include <objc/runtime.h>
#include <objc/message.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
static id publisher;
static int shown = -1;
static id ours(int bars) {
    id d = [objc_getClass("STMutableWifiStatusDomainData") new];
    ((void (*)(id, SEL, BOOL))objc_msgSend)(d, sel_registerName("setWifiActive:"), bars >= 0);
    ((void (*)(id, SEL, NSUInteger))objc_msgSend)(d, sel_registerName("setSignalStrengthBars:"), bars < 0 ? 0 : (NSUInteger)bars);
    return d;
}
static void show(int bars) {
    Class k = objc_getClass("STWifiStatusDomainPublisher"), d = objc_getClass("STMutableWifiStatusDomainData");
    SEL set = sel_registerName("setData:");
    if (!k || ![d instancesRespondToSelector:sel_registerName("setSignalStrengthBars:")] || ![d instancesRespondToSelector:sel_registerName("setWifiActive:")] || ![k instancesRespondToSelector:set]) return;
    if (!publisher) publisher = [k new];
    ((void (*)(id, SEL, id))objc_msgSend)(publisher, set, ours(bars));
}
__attribute__((constructor)) static void start(void) {
    if (strcmp(getprogname(), "SpringBoard")) return;
    static dispatch_source_t timer;
    timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 6 * NSEC_PER_SEC), NSEC_PER_SEC, NSEC_PER_SEC / 5);
    dispatch_source_set_event_handler(timer, ^{
        FILE *f = fopen("/var/mobile/Library/Caches/i4wifi", "r");
        if (!f) return;
        int bars = -1;
        if (fscanf(f, "%d", &bars) != 1 || bars < -1 || bars > 3) bars = -1;
        fclose(f);
        if (bars != shown) { shown = bars; show(bars); }
    });
    dispatch_resume(timer);
}

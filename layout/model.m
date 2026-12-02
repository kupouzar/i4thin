// Cosmetic, Settings app only: General > About says "iPhone 4". Nothing else on the system
// sees this; apps and the system keep the real model.
#import <Foundation/Foundation.h>
#include <objc/runtime.h>
#include <objc/message.h>
#include <mach-o/dyld.h>
#include <stdlib.h>
#include <string.h>
static id (*oldGetter)(id, SEL);
static id getter(id self, SEL c) {
    NSString *key = [((id (*)(id, SEL))objc_msgSend)(self, sel_registerName("identifier")) description];
    if ([key isEqualToString:@"ProductModelName"]) return @"iPhone 4";
    if ([key isEqualToString:@"ProductModel"]) return @"A1332";
    return oldGetter(self, c);
}
static void hook(void) {
    Class k = objc_getClass("PSSpecifier");
    if (oldGetter || !k) return;
    Method m = class_getInstanceMethod(k, sel_registerName("performGetter"));
    if (m) oldGetter = (void *)method_setImplementation(m, (IMP)getter);
}
static void loaded(const struct mach_header *h, intptr_t slide) { hook(); }
__attribute__((constructor)) static void start(void) {
    if (strcmp(getprogname(), "Preferences")) return;
    _dyld_register_func_for_add_image(loaded);
}

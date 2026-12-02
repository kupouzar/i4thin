// SpringBoard's home grid for a 320x480-point screen. iOS picks the smallest
// layout it knows, which has more rows than 480 points can hold.
#include <objc/runtime.h>
#include <objc/message.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
typedef struct { double top, left, bottom, right; } Insets;
typedef struct { double w, h; } Size;
static void note(const char *fmt, double a, double b, double c, double d) {
    FILE *f = fopen("/var/mobile/Library/Caches/i4layout.log", "a");
    if (f) { fprintf(f, fmt, a, b, c, d); fclose(f); }
}
static const unsigned long kRows = 4;
static void (*origRows)(id, SEL, unsigned long);
static void rows(id s, SEL c, unsigned long n) { note("rows %.0f\n", n, 0, 0, 0); origRows(s, c, n > kRows ? kRows : n); }
static void (*origInsets)(id, SEL, Insets);
static void insets(id s, SEL c, Insets i) { note("insets t%.1f l%.1f b%.1f r%.1f\n", i.top, i.left, i.bottom, i.right); origInsets(s, c, i); }
static void (*origList)(id, SEL, Size);
static void list(id s, SEL c, Size z) { note("listSize %.1f x %.1f\n", z.w, z.h, 0, 0); origList(s, c, z); }
static void swap(Class k, const char *name, IMP imp, void *orig) {
    Method m = class_getInstanceMethod(k, sel_registerName(name));
    if (m) *(IMP *)orig = method_setImplementation(m, imp); else note("missing method\n", 0, 0, 0, 0);
}
__attribute__((constructor)) static void start(void) {
    const char *p = getprogname();
    if (!p || strcmp(p, "SpringBoard")) return;
    Class k = objc_getClass("SBIconListGridLayoutConfiguration");
    if (!k) { note("no class\n", 0, 0, 0, 0); return; }
    swap(k, "setNumberOfPortraitRows:", (IMP)rows, &origRows);
    swap(k, "setPortraitLayoutInsets:", (IMP)insets, &origInsets);
    swap(k, "setListSizeForIconSpacingCalculation:", (IMP)list, &origList);
}

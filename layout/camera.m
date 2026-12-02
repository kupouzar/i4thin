// The iPhone 4's camera as the virtual iPhone's camera.
// Apps: while a capture session with a camera runs, tell the bridge ("i4v1" back, "i4v2"
// front, repeated). SpringBoard: take the JPEG frames the bridge passes on and publish them
// where vphone's virtual camera reads frames (VCamFrameProtocol.h). That file belongs to
// root; SpringBoard replaces it with its own, so cameracaptured must start after it.
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>
#include <objc/runtime.h>
#include <objc/message.h>
#include <arpa/inet.h>
#include <fcntl.h>
#include <mach-o/dyld.h>
#include <notify.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <unistd.h>
#include "VCamFrameProtocol.h"
#ifndef I4_PORT
#define I4_PORT 8102
#endif
#ifndef I4_CAMERA_PORT
#define I4_CAMERA_PORT 8106
#endif
#define PHOTO "local.i4.photo"
#define WHOLE "/var/mobile/Media/DCIM/.i4photo.jpg"
static id send0(id o, const char *sel) { return o && [o respondsToSelector:sel_registerName(sel)] ? ((id (*)(id, SEL))objc_msgSend)(o, sel_registerName(sel)) : nil; }

// MARK: apps: is a camera running?
// Not by -startRunning alone: with vphone's virtual camera Camera.app is told the session
// already runs and never calls it. A session counts from when it gets a camera input until
// it is stopped or gone, while the app is in front.
static void tell(int what) {
    int s = socket(AF_INET, SOCK_DGRAM, 0);
    if (s < 0) return;
    struct sockaddr_in a = {0};
    a.sin_len = sizeof a; a.sin_family = AF_INET; a.sin_port = htons(I4_PORT);
    inet_pton(AF_INET, "192.168.64.1", &a.sin_addr);
    char m[4] = { 'i', '4', 'v', what };
    sendto(s, m, 4, 0, (struct sockaddr *)&a, sizeof a);
    close(s);
}
// 0 no camera in the session, 1 back, 2 front
static int cameraOf(id session) {
    for (id input in (NSArray *)send0(session, "inputs")) {
        id device = send0(input, "device");
        SEL has = sel_registerName("hasMediaType:"), position = sel_registerName("position");
        if (device && ((BOOL (*)(id, SEL, id))objc_msgSend)(device, has, @"vide"))
            return ((long (*)(id, SEL))objc_msgSend)(device, position) == 2 ? 2 : 1;
    }
    return 0;
}
static NSHashTable *sessions;                     // weak; main thread only
// vphone has one virtual camera for both sides, and Camera.app does not ask for it again when
// it flips: take the side from the app's own configuration (0 back, otherwise front).
static long side = -1;
static void (*oldConfigure)(id, SEL, id);
static __weak id viewfinder;
static long cameraMode;                       // 0 photo, 1 video, others
static void newConfigure(id self, SEL c, id configuration) {
    viewfinder = self;
    SEL s = sel_registerName("device"), how = sel_registerName("mode");
    if ([configuration respondsToSelector:how]) cameraMode = ((long (*)(id, SEL))objc_msgSend)(configuration, how);
    if ([configuration respondsToSelector:s]) {
        long d = ((long (*)(id, SEL))objc_msgSend)(configuration, s);
        if (d == 0 || d == 1) side = d;       // other values also pass here and are not a side
    }
    oldConfigure(self, c, configuration);
}
static dispatch_source_t beat;
static void lampOff(void);
static void report(void) {
    id app = send0((id)objc_getClass("UIApplication"), "sharedApplication");
    int what = 0;
    if (!app || ((long (*)(id, SEL))objc_msgSend)(app, sel_registerName("applicationState")) == 0)
        for (id session in [sessions allObjects]) { int c = cameraOf(session); if (c) what = c; }
    if (what && side >= 0) what = side == 0 ? 1 : 2;
    static int last;
    if (!what && last) lampOff();              // the app is no longer in front
    if (what || last) tell(what);
    last = what;
}
static void watch(id session, int add) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!sessions) sessions = [NSHashTable weakObjectsHashTable];
        if (add) [sessions addObject:session]; else [sessions removeObject:session];
        if (!beat) {
            beat = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
            dispatch_source_set_timer(beat, DISPATCH_TIME_NOW, NSEC_PER_SEC / 2, NSEC_PER_SEC / 10);
            dispatch_source_set_event_handler(beat, ^{ report(); });
            dispatch_resume(beat);
        } else report();
    });
}
static void (*oldStart)(id, SEL), (*oldStop)(id, SEL), (*oldAdd)(id, SEL, id), (*oldAddAlone)(id, SEL, id);
static void newStart(id self, SEL c) { oldStart(self, c); watch(self, 1); }
static void newStop(id self, SEL c) { oldStop(self, c); watch(self, 0); }
static void newAdd(id self, SEL c, id input) { oldAdd(self, c, input); watch(self, 1); }
static void newAddAlone(id self, SEL c, id input) { oldAddAlone(self, c, input); watch(self, 1); }
static IMP swapIn(Class k, const char *name, IMP imp) {
    Method m = class_getInstanceMethod(k, sel_registerName(name));
    return m ? method_setImplementation(m, imp) : NULL;
}
static void inApp(void) {
    Class k = objc_getClass("AVCaptureSession");
    if (oldStart || !k) return;
    oldStart = (void *)swapIn(k, "startRunning", (IMP)newStart);
    oldStop = (void *)swapIn(k, "stopRunning", (IMP)newStop);
    oldAdd = (void *)swapIn(k, "addInput:", (IMP)newAdd);
    oldAddAlone = (void *)swapIn(k, "addInputWithNoConnections:", (IMP)newAddAlone);
}
// Camera lays out for a taller screen: on 320x480 points an opaque black mask covers everything
// below 270, though the picture behind it runs to the bottom. Hide it (the app keeps putting
// its frame back, so moving it does not last).
static void unmask(void) {
    id app = send0((id)objc_getClass("UIApplication"), "sharedApplication");
    NSMutableArray *queue = [NSMutableArray array];
    for (id window in (NSArray *)send0(app, "windows")) [queue addObject:window];
    Class reticle = objc_getClass("CAMViewfinderReticleView");
    for (NSUInteger i = 0; i < queue.count && i < 60; i++) {
        id view = queue[i];
        if (![view isKindOfClass:reticle]) { [queue addObjectsFromArray:(NSArray *)send0(view, "subviews")]; continue; }
        SEL get = sel_registerName("frame"), bounds = sel_registerName("bounds"), hide = sel_registerName("setHidden:");
        CGRect all = ((CGRect (*)(id, SEL))objc_msgSend)(view, bounds);
        for (id mask in (NSArray *)send0(view, "subviews")) {
            CGRect f = ((CGRect (*)(id, SEL))objc_msgSend)(mask, get);
            if (f.size.width >= all.size.width && f.origin.y > all.size.height / 2.5 && f.size.height > 100)
                ((void (*)(id, SEL, BOOL))objc_msgSend)(mask, hide, YES);
        }
    }
}
// The shutter: the preview frames are small. Ask the iPhone 4 for a full still ("i4s1") and
// let the photo be made only once it has arrived in the shared memory (vphone's camera hook
// builds the photo from whatever is there), or after a few seconds without it.
static NSString *const wholeLock = @"i4 whole photo";
static NSData *wholePhoto;
static NSData *(*oldFile)(id, SEL);
static NSData *newFile(id self, SEL c) {
    NSData *theirs = oldFile(self, c), *whole;
    @synchronized (wholeLock) { whole = wholePhoto; }
    return whole.length > 1000 ? whole : theirs;
}
static int flashWanted = 1;                // as the bridge takes it: 1 off, 2 on, 3 automatic
static void afterStill(void (^take)(void)) {
    static int token = -1;
    if (token < 0) notify_register_check(PHOTO, &token);
    uint64_t before = 0, now = 0;
    notify_get_state(token, &before);
    int s = socket(AF_INET, SOCK_DGRAM, 0);
    struct sockaddr_in a = {0};
    a.sin_len = sizeof a; a.sin_family = AF_INET; a.sin_port = htons(I4_PORT);
    inet_pton(AF_INET, "192.168.64.1", &a.sin_addr);
    char m[4] = { 'i', '4', 's', flashWanted };
    if (s >= 0) { sendto(s, m, 4, 0, (struct sockaddr *)&a, sizeof a); close(s); }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        uint64_t seen = before;
        struct stat old = {0}, now = {0};
        stat(WHOLE, &old);
        for (int i = 0; i < 120 && seen == before; i++) { usleep(50000); notify_get_state(token, &seen); }
        // The virtual camera's own frame is at most 1600 x 1200: what is saved is the photo itself.
        NSData *whole = nil;
        if (seen != before && !stat(WHOLE, &now) && (now.st_mtimespec.tv_sec != old.st_mtimespec.tv_sec || now.st_mtimespec.tv_nsec != old.st_mtimespec.tv_nsec))
            whole = [NSData dataWithContentsOfFile:@WHOLE];
        dispatch_async(dispatch_get_main_queue(), ^{ @synchronized (wholeLock) { wholePhoto = whole; } take(); });
    });
}
static void (*oldPhoto)(id, SEL, id, id);
// The flash setting: Camera keeps the one the user picked in its viewfinder, other apps put it
// into the settings. Apple's order is off, on, automatic.
static void readFlash(id settings) {
    SEL s = sel_registerName("flashMode"), desired = sel_registerName("_desiredFlashMode");
    long mode = settings && [settings respondsToSelector:s] ? ((long (*)(id, SEL))objc_msgSend)(settings, s) : 0;
    id v = viewfinder;
    if (mode <= 0 && v && [v respondsToSelector:desired]) mode = ((long (*)(id, SEL))objc_msgSend)(v, desired);
    flashWanted = side == 1 ? 1 : mode == 1 ? 2 : mode == 2 ? 3 : 1;             // the front camera has none
}
static void newPhoto(id self, SEL c, id settings, id delegate) { readFlash(settings); afterStill(^{ oldPhoto(self, c, settings, delegate); }); }
static void (*oldBegin)(id, SEL, id, id);
static void newBegin(id self, SEL c, id settings, id delegate) { readFlash(settings); oldBegin(self, c, settings, delegate); }
static void (*oldCommit)(id, SEL, intptr_t);
static void newCommit(id self, SEL c, intptr_t uid) { afterStill(^{ oldCommit(self, c, uid); }); }
// iOS 26 keeps the flash in a menu (PHOTO tapped again): a button of its own at the top left.
// Auto, on, off by turns; in video mode the lamp, on or off.
static id flashButton;
static long number(id o, const char *sel) { SEL s = sel_registerName(sel); return o && [o respondsToSelector:s] ? ((long (*)(id, SEL))objc_msgSend)(o, s) : 0; }
static long flashState(void) { return number(viewfinder, cameraMode == 1 ? "_desiredTorchMode" : "_desiredFlashMode"); }
static void paintFlash(void) {
    static long shown = -1;
    long now = flashState() + 10 * cameraMode;
    if (now == shown) return;
    shown = now;
    const char *name = flashState() == 1 ? "bolt.fill" : flashState() == 2 ? "bolt.badge.a.fill" : "bolt.slash.fill";
    id image = ((id (*)(id, SEL, id))objc_msgSend)((id)objc_getClass("UIImage"), sel_registerName("systemImageNamed:"), @(name));
    ((void (*)(id, SEL, id, unsigned long))objc_msgSend)(flashButton, sel_registerName("setImage:forState:"), image, 0);
    id colour = send0((id)objc_getClass("UIColor"), flashState() == 1 ? "yellowColor" : "whiteColor");
    ((void (*)(id, SEL, id))objc_msgSend)(flashButton, sel_registerName("setTintColor:"), colour);
}
@interface I4Flash : NSObject @end
@implementation I4Flash
+ (void)tapped {
    id v = viewfinder;
    long now = flashState(), next = cameraMode == 1 ? (now ? 0 : 1) : now == 2 ? 1 : now == 1 ? 0 : 2;
    SEL torch = sel_registerName("_setDesiredTorchMode:"), flash = sel_registerName("handleUserChangedToFlashMode:");
    if (cameraMode == 1 && [v respondsToSelector:torch]) ((void (*)(id, SEL, long))objc_msgSend)(v, torch, next);
    else if (cameraMode == 0 && [v respondsToSelector:flash]) ((void (*)(id, SEL, long))objc_msgSend)(v, flash, next);
    paintFlash();
}
@end
static void keepFlashButton(void) {
    id v = viewfinder, view = send0(v, "view");
    if (!view) return;
    BOOL wanted = side != 1 && cameraMode <= 1;
    if (!flashButton) {
        flashButton = ((id (*)(id, SEL, long))objc_msgSend)((id)objc_getClass("UIButton"), sel_registerName("buttonWithType:"), 1);
        ((void (*)(id, SEL, CGRect))objc_msgSend)(flashButton, sel_registerName("setFrame:"), CGRectMake(10, 10, 48, 48));
        id black = ((id (*)(id, SEL, double))objc_msgSend)(send0((id)objc_getClass("UIColor"), "blackColor"), sel_registerName("colorWithAlphaComponent:"), 0.35);
        ((void (*)(id, SEL, id))objc_msgSend)(flashButton, sel_registerName("setBackgroundColor:"), black);
        ((void (*)(id, SEL, double))objc_msgSend)(send0(flashButton, "layer"), sel_registerName("setCornerRadius:"), 24);
        ((void (*)(id, SEL, id, SEL, unsigned long))objc_msgSend)(flashButton, sel_registerName("addTarget:action:forControlEvents:"), [I4Flash class], sel_registerName("tapped"), 1 << 6);
    }
    if (send0(flashButton, "superview") != view) ((void (*)(id, SEL, id))objc_msgSend)(view, sel_registerName("addSubview:"), flashButton);
    ((void (*)(id, SEL, BOOL))objc_msgSend)(flashButton, sel_registerName("setHidden:"), !wanted);
    if (wanted) paintFlash();
}
static BOOL flashUsable(id self, SEL c, long mode) { return NO; }         // "unavailable": no
static BOOL flashEnabled(id self, SEL c) { return YES; }
static void inCamera(void) {
    if (strcmp(getprogname(), "Camera")) return;
    // After vphone's own camera hooks are in, so that ours runs first.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        Class out = objc_getClass("AVCapturePhotoOutput");
        if (!out || oldPhoto) return;
        oldPhoto = (void *)swapIn(out, "capturePhotoWithSettings:delegate:", (IMP)newPhoto);
        oldCommit = (void *)swapIn(out, "commitMomentCaptureToPhotoWithUniqueID:", (IMP)newCommit);
        oldFile = (void *)swapIn(objc_getClass("AVCapturePhoto"), "fileDataRepresentation", (IMP)newFile);
        oldBegin = (void *)swapIn(out, "beginMomentCaptureWithSettings:delegate:", (IMP)newBegin);
    });
    Class viewfinder = objc_getClass("CAMViewfinderViewController");
    // Camera asks once whether the flash may be used and was told no: the menu then ignores a tap on it.
    if (viewfinder) { swapIn(viewfinder, "_isFlashUnavailableForMode:", (IMP)flashUsable); swapIn(viewfinder, "_shouldEnableFlashButton", (IMP)flashEnabled); }
    if (viewfinder && !oldConfigure) oldConfigure = (void *)swapIn(viewfinder, "_setCurrentGraphConfiguration:", (IMP)newConfigure);
    static dispatch_source_t timer;
    timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), NSEC_PER_SEC / 10, NSEC_PER_SEC / 50);
    dispatch_source_set_event_handler(timer, ^{ unmask(); keepFlashButton(); });
    dispatch_resume(timer);
}
// MARK: apps: the LED
// The virtual camera says it has no flash or lamp. Say it has both at the back and pass the
// lamp on ("i4t" and the level); the flash goes with the photo.
static float lampLevel;
static void lamp(float v) {
    lampLevel = v < 0 ? 0 : v > 1 ? 1 : v;
    int s = socket(AF_INET, SOCK_DGRAM, 0);
    if (s < 0) return;
    struct sockaddr_in a = {0};
    a.sin_len = sizeof a; a.sin_family = AF_INET; a.sin_port = htons(I4_PORT);
    inet_pton(AF_INET, "192.168.64.1", &a.sin_addr);
    char m[4] = { 'i', '4', 't', (char)(uint8_t)(lampLevel * 255) };
    sendto(s, m, 4, 0, (struct sockaddr *)&a, sizeof a);
    close(s);
}
static void lampOff(void) { if (lampLevel > 0) lamp(0); }
static BOOL isBack(id device) { return ((long (*)(id, SEL))objc_msgSend)(device, sel_registerName("position")) != 2 && side != 1; }
static BOOL ledYes(id self, SEL c) { return isBack(self); }
static BOOL ledMode(id self, SEL c, long mode) { return mode == 0 || isBack(self); }
static float ledLevel(id self, SEL c) { return lampLevel; }
static long ledNow(id self, SEL c) { return lampLevel > 0; }
static void ledSet(id self, SEL c, long mode) { lamp(mode == 1 ? 1 : 0); }          // automatic stays off: nothing here measures light
static BOOL ledSetLevel(id self, SEL c, float v, NSError **e) { lamp(v); return YES; }
static void flashSet(id self, SEL c, long mode) { }
static id flashModes(id self, SEL c) { return @[ @0, @1, @2 ]; }
static void ledInApp(void) {
    static int done;
    Class k = objc_getClass("AVCaptureFigVideoDevice");
    if (done || !k) return;
    done = 1;
    for (int i = 0; i < 4; i++) swapIn(k, (const char *[]){ "hasFlash", "isFlashAvailable", "hasTorch", "isTorchAvailable" }[i], (IMP)ledYes);
    swapIn(k, "isFlashModeSupported:", (IMP)ledMode); swapIn(k, "isTorchModeSupported:", (IMP)ledMode);
    swapIn(k, "setFlashMode:", (IMP)flashSet);
    swapIn(k, "torchLevel", (IMP)ledLevel); swapIn(k, "torchMode", (IMP)ledNow); swapIn(k, "isTorchActive", (IMP)ledNow);
    swapIn(k, "setTorchMode:", (IMP)ledSet); swapIn(k, "setTorchModeOnWithLevel:error:", (IMP)ledSetLevel);
    swapIn(objc_getClass("AVCapturePhotoOutput"), "supportedFlashModes", (IMP)flashModes);
}
static void added(const struct mach_header *h, intptr_t slide) { inApp(); ledInApp(); }

// MARK: SpringBoard: frames into the shared memory
#ifndef I4_APPS          // left out of the apps' copy: it must not ask them for ImageIO
static void note(const char *what, long a) {
    FILE *f = fopen("/var/mobile/Library/Caches/i4camera.log", "a");
    if (f) { if (ftell(f) < 100000) fprintf(f, "%s %ld\n", what, a); fclose(f); }
}
static uint8_t *shared;
static int mapShared(void) {
    struct stat st;
    if (stat(VPHONE_VCAM_DIRECTORY, &st)) return 0;
    if (lstat(VPHONE_VCAM_SHM_PATH, &st) || st.st_uid != getuid() || !S_ISREG(st.st_mode)) unlink(VPHONE_VCAM_SHM_PATH);
    int fd = open(VPHONE_VCAM_SHM_PATH, O_RDWR | O_CREAT | O_NOFOLLOW, 0644);
    if (fd < 0 || ftruncate(fd, VPHONE_VCAM_SHM_TOTAL_SIZE)) { if (fd >= 0) close(fd); return 0; }
    fchmod(fd, 0644);
    void *p = mmap(NULL, VPHONE_VCAM_SHM_TOTAL_SIZE, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    close(fd);
    if (p == MAP_FAILED) return 0;
    shared = p;
    return 1;
}
static void publish(const uint8_t *jpeg, size_t n, int still) {
    static uint64_t hold, stills;          // a full still stays put while the photo is made from it
    static int photoToken = -1;
    CFDataRef data = CFDataCreateWithBytesNoCopy(NULL, jpeg, n, kCFAllocatorNull);
    CGImageSourceRef source = CGImageSourceCreateWithData(data, NULL);
    CGImageRef image = source ? CGImageSourceCreateImageAtIndex(source, 0, NULL) : NULL;
    size_t w = image ? CGImageGetWidth(image) : 0, h = image ? CGImageGetHeight(image) : 0, row = w * 4;
    if (!still && clock_gettime_nsec_np(CLOCK_UPTIME_RAW) < hold) w = 0;
    if (image && w && row * h <= VPHONE_VCAM_SHM_MAX_PIXELS) {
        vphone_vcam_shm_header_t *header = (vphone_vcam_shm_header_t *)shared;
        _Atomic uint64_t *seq = (_Atomic uint64_t *)&header->seq;
        uint64_t writing = (atomic_load(seq) | 1) + 2;
        atomic_store(seq, writing);
        CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
        CGContextRef c = CGBitmapContextCreate(shared + VPHONE_VCAM_SHM_HEADER_SIZE, w, h, 8, row, rgb, kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little);   // BGRA
        CGContextDrawImage(c, CGRectMake(0, 0, w, h), image);
        CGContextRelease(c); CGColorSpaceRelease(rgb);
        header->width = (uint32_t)w; header->height = (uint32_t)h; header->bytes_per_row = (uint32_t)row;
        header->pixel_format = 0x42475241;      // 'BGRA'
        header->timestamp_ns = clock_gettime_nsec_np(CLOCK_REALTIME);
        header->frame_index++;
        header->pixels_length = (uint32_t)(row * h);
        atomic_store(seq, writing + 1);
        notify_post(VPHONE_VCAM_NOTIFY_NAME);
        if (still) {
            hold = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + 12 * NSEC_PER_SEC / 10;
            if (photoToken < 0) notify_register_check(PHOTO, &photoToken);
            // The camera daemon copies the frame on the notification above: give it a moment.
            usleep(80000);
            notify_set_state(photoToken, ++stills + clock_gettime_nsec_np(CLOCK_UPTIME_RAW));
            notify_post(PHOTO);
        }
    }
    if (image) CGImageRelease(image);
    if (source) CFRelease(source);
    CFRelease(data);
}
static int readAll(int s, uint8_t *p, size_t n) {
    while (n) { ssize_t r = recv(s, p, n, 0); if (r <= 0) return 0; p += r; n -= r; }
    return 1;
}
static void *receive(void *unused) {
    uint8_t *buf = malloc(4 << 20);
    while (!mapShared()) sleep(3);
    note("shared memory ready", 0);
    for (;;) {
        int s = socket(AF_INET, SOCK_STREAM, 0);
        struct sockaddr_in a = {0};
        a.sin_len = sizeof a; a.sin_family = AF_INET; a.sin_port = htons(I4_CAMERA_PORT);
        inet_pton(AF_INET, "192.168.64.1", &a.sin_addr);
        if (s >= 0 && !connect(s, (struct sockaddr *)&a, sizeof a)) {
            note("connected to the bridge", 0);
            long frames = 0;
            uint8_t head[4];
            while (readAll(s, head, 4)) {
                uint32_t n = (uint32_t)head[0] << 24 | (uint32_t)head[1] << 16 | (uint32_t)head[2] << 8 | head[3];
                int still = n >> 31, whole = n >> 30 & 1;
                n &= 0x3fffffff;
                if (n < 4 || n > (4 << 20) || !readAll(s, buf, n)) break;
                if (whole) {                                  // the photo itself, for the Camera app to save
                    FILE *f = fopen(WHOLE ".new", "w");
                    if (f) { size_t w = fwrite(buf, 1, n, f); fclose(f); if (w == n) rename(WHOLE ".new", WHOLE); }
                    continue;
                }
                @autoreleasepool { publish(buf, n, still); }
                if (!(frames++ % 100)) note("frame", frames);
            }
        }
        if (s >= 0) close(s);
        sleep(2);
    }
}
#endif
__attribute__((constructor)) static void start(void) {
    if (!strcmp(getprogname(), "SpringBoard")) {
#ifndef I4_APPS
        pthread_t t;
        if (!pthread_create(&t, NULL, receive, NULL)) pthread_detach(t);
#endif
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{ inApp(); ledInApp(); inCamera(); });
    _dyld_register_func_for_add_image(added);
}

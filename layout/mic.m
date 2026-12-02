// The virtual iPhone's microphone is the iPhone 4's. Loaded into audiomxd by a weak load
// command added to vphone's virtio-snd plugin: its input stream no longer starts the
// virtio device (so the Mac's microphone is never opened) but asks the bridge for sound
// while it runs. The request ("i4m 1", repeated) is also what turns the phone's mic on.
#import <Foundation/Foundation.h>
#include <objc/runtime.h>
#include <objc/message.h>
#include <arpa/inet.h>
#include <errno.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>
#ifndef I4_MIC_PORT
#define I4_MIC_PORT 8103
#endif
#define RING 48000u                    // one second of 48 kHz mono
#define LEAD 2880u                     // 60 ms before playing out
#define MOST 9600u                     // never more than 200 ms behind
static float ring[RING];
static _Atomic uint32_t written, taken;            // frame counts since start
static _Atomic int generation;                     // the network thread of the current run
static _Atomic int running;
static double halRate = 48000, phase;
static uint32_t channels = 2;
static int primed;
static void note(const char *fmt, long a, long b) {
    FILE *f = fopen("/var/mobile/i4mic.log", "a");
    if (!f) return;
    if (ftell(f) < 200000) { fprintf(f, "%ld ", (long)time(NULL)); fprintf(f, fmt, a, b); fputc('\n', f); }
    fclose(f);
}
static void *receive(void *arg) {
    int mine = (int)(intptr_t)arg, s = socket(AF_INET, SOCK_DGRAM, 0);
    struct sockaddr_in to = {0};
    to.sin_len = sizeof to; to.sin_family = AF_INET; to.sin_port = htons(I4_MIC_PORT);
    inet_pton(AF_INET, "192.168.64.1", &to.sin_addr);
    if (s < 0 || connect(s, (struct sockaddr *)&to, sizeof to)) { note("socket failed, errno %ld%.0ld", errno, 0); if (s >= 0) close(s); return NULL; }
    struct timeval tv = { 0, 100000 };
    setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
    uint64_t asked = 0; long packets = 0; int refused = 0;
    int16_t buf[2048];
    while (atomic_load(&generation) == mine) {
        uint64_t now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        if (now - asked > 200000000ull) {
            asked = now;
            if (send(s, "i4m 1", 5, 0) < 0 && !refused++) note("send failed, errno %ld%.0ld", errno, 0);
        }
        ssize_t n = recv(s, buf, sizeof buf, 0);
        if (n < 0 && errno != EAGAIN) usleep(100000);
        if (n < 2) continue;
        uint32_t w = atomic_load(&written);
        for (int i = 0; i < n / 2; i++) ring[w++ % RING] = buf[i] / 32768.f;
        atomic_store(&written, w);
        packets++;
    }
    send(s, "i4m 0", 5, 0);
    close(s);
    note("stopped: %ld packets, %ld frames played", packets, (long)atomic_load(&taken));
    return NULL;
}
// The I/O thread: resample from 48 kHz to whatever rate the stream runs at; silence until primed.
static void fill(float *out, uint32_t frames) {
    uint32_t w = atomic_load(&written), r = atomic_load(&taken);
    if (w - r > MOST) r = w - LEAD;
    if (!primed && w - r >= LEAD) primed = 1;
    double step = 48000.0 / halRate;
    for (uint32_t i = 0; i < frames; i++) {
        float v = 0;
        if (primed && w - r >= 2) {
            v = ring[r % RING] + (ring[(r + 1) % RING] - ring[r % RING]) * (float)phase;
            phase += step;
            while (phase >= 1) { phase -= 1; r++; }
        } else primed = 0;
        for (uint32_t c = 0; c < channels; c++) *out++ = v;
    }
    atomic_store(&taken, r);
}
static void toSuper(id self, const char *sel) {
    struct objc_super s = { self, class_getSuperclass(objc_getClass("VPVirtIOSoundInputStream")) };
    ((void (*)(struct objc_super *, SEL))objc_msgSendSuper)(&s, sel_registerName(sel));
}
static void startStream(id self, SEL cmd) {
    id format = ((id (*)(id, SEL))objc_msgSend)(self, sel_registerName("physicalFormat"));
    halRate = ((double (*)(id, SEL))objc_msgSend)(format, sel_registerName("sampleRate"));
    channels = ((uint32_t (*)(id, SEL))objc_msgSend)(format, sel_registerName("channelsPerFrame"));
    uint32_t bytes = ((uint32_t (*)(id, SEL))objc_msgSend)(format, sel_registerName("bytesPerFrame"));
    note("start: %ld Hz, %ld channels", (long)halRate, channels);
    if (halRate < 8000 || !channels || bytes != channels * 4) { note("unexpected format, %ld bytes a frame%.0ld", bytes, 0); channels = 0; }
    int (^block)(uint32_t, const void *, void *, void *, uint32_t) = ^int(uint32_t n, const void *cycle, void *main, void *other, uint32_t client) {
        if (channels) fill(main, n); else memset(main, 0, n * bytes);
        return 0;
    };
    ((void (*)(id, SEL, id))objc_msgSend)(self, sel_registerName("setReadInputBlock:"), block);
    if (!atomic_exchange(&running, 1)) {
        atomic_store(&written, 0); atomic_store(&taken, 0); primed = 0; phase = 0;
        int mine = atomic_fetch_add(&generation, 1) + 1;
        pthread_t t;
        if (!pthread_create(&t, NULL, receive, (void *)(intptr_t)mine)) pthread_detach(t);
    }
    toSuper(self, "startStream");
}
static void stopStream(id self, SEL cmd) {
    atomic_store(&running, 0);
    atomic_fetch_add(&generation, 1);
    toSuper(self, "stopStream");
}
__attribute__((constructor)) static void start(void) {
    Class k = objc_getClass("VPVirtIOSoundInputStream");
    Method a = k ? class_getInstanceMethod(k, sel_registerName("startStream")) : NULL;
    Method b = k ? class_getInstanceMethod(k, sel_registerName("stopStream")) : NULL;
    if (a && b) { method_setImplementation(a, (IMP)startStream); method_setImplementation(b, (IMP)stopStream); }
    note("loaded, input stream hooked: %ld%.0ld", a && b, 0);
}

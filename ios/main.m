// i4thin: shows the virtual iPhone on the iPhone 4. H.264 from i4bridge, decoded
// by the hardware (VideoToolbox, private before iOS 8), drawn with OpenGL ES 2.
#import <UIKit/UIKit.h>
#import <CoreLocation/CoreLocation.h>
#import <CoreMotion/CoreMotion.h>
#import <AVFoundation/AVFoundation.h>
#import <MediaPlayer/MediaPlayer.h>
#import <AudioToolbox/AudioToolbox.h>
#import <QuartzCore/QuartzCore.h>
#import <OpenGLES/EAGL.h>
#import <OpenGLES/EAGLDrawable.h>
#import <OpenGLES/ES2/gl.h>
#import <OpenGLES/ES2/glext.h>
#import <CoreMedia/CoreMedia.h>
#import <ImageIO/ImageIO.h>
#import <CoreVideo/CoreVideo.h>
#include <mach/mach.h>
#include <sched.h>
#include <sys/resource.h>
#include <dlfcn.h>
#include <notify.h>
#include <time.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <pthread.h>
#include <sys/socket.h>
#include <unistd.h>
#include <stdarg.h>
#include <stdio.h>
#include <arpa/inet.h>
#include "config.h"   // I4_HOST, I4_PORT, I4_KEY: written by build.sh
// Where the bridge is: what build.sh put in, unless changed on the settings screen.
static char cfgHost[128] = I4_HOST, cfgPort[8] = I4_PORT, cfgKey[96] = I4_KEY;

static int sock = -1;
static pthread_mutex_t sendLock = PTHREAD_MUTEX_INITIALIZER, drawLock = PTHREAD_MUTEX_INITIALIZER;
static volatile int paused = 0;

static volatile int usbActive = 0;
// jpegMode: the H.264 decoder refused, so use the bridge's browser channel (a WebSocket of JPEGs).
static volatile int jpegMode = 0;
static void sendBytes(const void *p, size_t n) {
    size_t o = 0; while (o < n) { ssize_t r = send(sock, (const char *)p + o, n - o, 0); if (r <= 0) break; o += r; }
}
static void sendFix(void);
static void sendBattery(int always);
static void microphone(int on);
static void useCamera(int which);
static void takeStill(int flash);
static volatile int binaryStills;                      // the Mac takes the photo as bytes (a third less than text)
static volatile int motionAgain = 1;              // a new connection wants the pose even if still
static volatile int micWanted;
static void sendLine(const char *s) {
    pthread_mutex_lock(&sendLock);
    if (sock >= 0) {
        size_t n = strlen(s);
        if (!jpegMode) sendBytes(s, n);
        else {
            if (n && s[n - 1] == '\n') n--;
            if (n < 126) { unsigned char f[132] = { 0x81, 0x80 | n, 0, 0, 0, 0 }; memcpy(f + 6, s, n); sendBytes(f, 6 + n); }   // zero mask
        }
    }
    pthread_mutex_unlock(&sendLock);
}

// Diagnostics in Documents/log.txt (pull: ./log.sh) and the last line for the screen.
static char note[160];
static void logf_(const char *fmt, ...) {
    va_list a; va_start(a, fmt); vsnprintf(note, sizeof note, fmt, a); va_end(a);
    NSString *bundle = [[NSBundle mainBundle] bundlePath];
    // Outside the sandbox (installed in /Applications) the log goes where USB file access can read it.
    NSString *p = [bundle hasPrefix:@"/Applications/"] ? @"/var/mobile/Media/i4thin.log"
        : [[bundle stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"Documents/log.txt"];
    FILE *f = fopen([p fileSystemRepresentation], "a");
    if (f) { fprintf(f, "%.3f %s\n", CFAbsoluteTimeGetCurrent(), note); fclose(f); }
    NSLog(@"i4thin: %s", note);
}

// MARK: decoder
typedef struct { void (*cb)(void *, void *, OSStatus, uint32_t, CVImageBufferRef); void *ref; } VTCallback;
static OSStatus (*vtCreate)(CFAllocatorRef, CMFormatDescriptionRef, CFDictionaryRef, CFDictionaryRef, const VTCallback *, void **);
static OSStatus (*vtDecode)(void *, CMSampleBufferRef, uint32_t, void *, uint32_t *);
static void (*vtInvalidate)(void *);
static void *session;
static CMFormatDescriptionRef format;
static CVPixelBufferRef decoded;

static void output(void *ref, void *frame, OSStatus status, uint32_t flags, CVImageBufferRef image) {
    static int told = 0;
    if (told < 1) { told++; logf_("output %d, image %p, type %08x", (int)status, image, image ? (unsigned)CVPixelBufferGetPixelFormatType(image) : 0); }
    if (status == 0 && image) { if (decoded) CVPixelBufferRelease(decoded); decoded = CVPixelBufferRetain(image); }
}
static double refusedAt;
static int configure(const uint8_t *avcC, size_t n) {
    if (refusedAt && CFAbsoluteTimeGetCurrent() - refusedAt < 5) return 0;   // the answer will not change that fast
    if (session) { vtInvalidate(session); CFRelease(session); session = NULL; }
    if (format) { CFRelease(format); format = NULL; }
    NSDictionary *atoms = [NSDictionary dictionaryWithObject:[NSData dataWithBytes:avcC length:n] forKey:@"avcC"];
    NSDictionary *ext = [NSDictionary dictionaryWithObject:atoms forKey:(id)kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms];
    OSStatus r = CMVideoFormatDescriptionCreate(NULL, 'avc1', 640, 960, (CFDictionaryRef)ext, &format);
    logf_("format %d, avcC %zu bytes: %02x %02x %02x %02x %02x %02x", (int)r, n, avcC[0], avcC[1], avcC[2], avcC[3], avcC[4], avcC[5]);
    if (r) return 0;
    // What the decoder accepts differs between iOS versions, so try in order of preference.
    NSDictionary *surface = [NSDictionary dictionary];
    NSNumber *yes = [NSNumber numberWithBool:YES];
    id format_ = (id)kCVPixelBufferPixelFormatTypeKey, surface_ = (id)kCVPixelBufferIOSurfacePropertiesKey, gles_ = (id)kCVPixelBufferOpenGLESCompatibilityKey;
    NSArray *choices = [NSArray arrayWithObjects:
        [NSDictionary dictionaryWithObjectsAndKeys:[NSNumber numberWithUnsignedInt:'420v'], format_, surface, surface_, yes, gles_, nil],
        [NSDictionary dictionaryWithObjectsAndKeys:[NSNumber numberWithUnsignedInt:'420f'], format_, surface, surface_, yes, gles_, nil],
        [NSDictionary dictionaryWithObjectsAndKeys:[NSNumber numberWithUnsignedInt:'BGRA'], format_, surface, surface_, yes, gles_, nil],
        [NSDictionary dictionaryWithObjectsAndKeys:[NSNumber numberWithUnsignedInt:'420v'], format_, nil],
        [NSDictionary dictionary], nil];
    VTCallback cb = { output, NULL };
    for (NSUInteger i = 0; i < [choices count]; i++) {
        r = vtCreate(NULL, format, NULL, (CFDictionaryRef)[choices objectAtIndex:i], &cb, &session);
        logf_("decoder choice %d: %d", (int)i, (int)r);
        if (r == 0 && session) return 1;
        session = NULL;
    }
    refusedAt = CFAbsoluteTimeGetCurrent();
    return 0;
}
int sandbox_check(pid_t pid, const char *operation, int type, ...);
// Logs which variants of session creation the decoder accepts, for diagnosis.
static void probe(void) {
    static int done = 0;
    if (done || !format) return;
    done = 1;
    FILE *f = fopen("/var/mobile/Library/i4thin-probe", "w");
    logf_("probe: sandboxed %d, outside write %d, uid %d, active %d", sandbox_check(getpid(), NULL, 0), f != NULL, getuid(),
          (int)[[UIApplication sharedApplication] applicationState]);
    if (f) { fclose(f); unlink("/var/mobile/Library/i4thin-probe"); }
    VTCallback cb = { output, NULL };
    NSDictionary *sized = [NSDictionary dictionaryWithObjectsAndKeys:[NSNumber numberWithInt:640], (id)kCVPixelBufferWidthKey,
        [NSNumber numberWithInt:960], (id)kCVPixelBufferHeightKey, [NSNumber numberWithUnsignedInt:'420v'], (id)kCVPixelBufferPixelFormatTypeKey, nil];
    NSDictionary *spec = [NSDictionary dictionaryWithObject:[NSNumber numberWithBool:YES] forKey:@"EnableHardwareAcceleratedVideoDecoder"];
    void *s2 = NULL;
    OSStatus r = vtCreate(NULL, format, NULL, NULL, &cb, &s2); logf_("probe no attributes: %d", (int)r);
    r = vtCreate(NULL, format, NULL, (CFDictionaryRef)sized, &cb, &s2); logf_("probe sized: %d", (int)r);
    r = vtCreate(NULL, format, (CFDictionaryRef)spec, (CFDictionaryRef)sized, &cb, &s2); logf_("probe hardware spec: %d", (int)r);
    // A small baseline stream tells apart "this stream" from "any stream".
    static const uint8_t small[] = { 1, 0x42, 0xe0, 0x1e, 0xff, 0xe1, 0, 8, 0x67, 0x42, 0xe0, 0x1e, 0xda, 0x02, 0x80, 0xf6, 1, 0, 4, 0x68, 0xce, 0x3c, 0x80 };
    CMFormatDescriptionRef other = NULL;
    NSDictionary *atoms = [NSDictionary dictionaryWithObject:[NSData dataWithBytes:small length:sizeof small] forKey:@"avcC"];
    NSDictionary *ext = [NSDictionary dictionaryWithObject:atoms forKey:(id)kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms];
    if (!CMVideoFormatDescriptionCreate(NULL, 'avc1', 640, 480, (CFDictionaryRef)ext, &other)) {
        r = vtCreate(NULL, other, NULL, NULL, &cb, &s2); logf_("probe 640x480 baseline: %d", (int)r);
        CFRelease(other);
    }
}

static int decode(uint8_t *au, size_t n) {
    CMBlockBufferRef block = NULL; CMSampleBufferRef sample = NULL; uint32_t info = 0; int ok = 0;
    if (!session) return 0;
    if (CMBlockBufferCreateWithMemoryBlock(NULL, NULL, n, NULL, NULL, 0, n, 1 /* allocate now */, &block) == 0 &&
        CMBlockBufferReplaceDataBytes(au, block, 0, n) == 0 &&
        CMSampleBufferCreate(NULL, block, 1, NULL, NULL, format, 1, 0, NULL, 1, &n, &sample) == 0)
    {
        static int errors = 0;
        OSStatus r = vtDecode(session, sample, 0, NULL, &info);
        if (r && errors < 20) { errors++; logf_("decode %d", (int)r); }
        ok = r == 0;
    }
    if (sample) CFRelease(sample);
    if (block) CFRelease(block);
    return ok;
}

// MARK: screen
@interface GLView : UIView @end
static GLView *screenView;
UIViewController *wifiScreen(void);                // wifi.m
UIView *noWifiMark(UIView *status);
static UILabel *status, *hint;                      // hint: shown while Volume Down opens the menu
static UIActivityIndicatorView *spinner;           // turns while there is no picture
static EAGLContext *gl;
static CVOpenGLESTextureCacheRef cache;
static GLuint rb;

static GLuint rgbProgram, yuvProgram;
static GLuint program(const char *vs, const char *fs) {
    GLuint v = glCreateShader(GL_VERTEX_SHADER), f = glCreateShader(GL_FRAGMENT_SHADER), p = glCreateProgram();
    glShaderSource(v, 1, &vs, NULL); glCompileShader(v); glShaderSource(f, 1, &fs, NULL); glCompileShader(f);
    glAttachShader(p, v); glAttachShader(p, f); glBindAttribLocation(p, 0, "p"); glBindAttribLocation(p, 1, "t");
    glLinkProgram(p);
    GLint ok = 0; glGetProgramiv(p, GL_LINK_STATUS, &ok);
    if (!ok) logf_("shader link failed");
    return p;
}
static CVOpenGLESTextureRef texture(CVPixelBufferRef image, int unit, GLenum format_, int w, int h, int plane) {
    CVOpenGLESTextureRef t = NULL;
    CVReturn r = CVOpenGLESTextureCacheCreateTextureFromImage(NULL, cache, image, NULL, GL_TEXTURE_2D,
        format_ == 0x80E1 ? GL_RGBA : format_, w, h, format_, GL_UNSIGNED_BYTE, plane, &t);
    if (r || !t) { static int told = 0; if (told < 5) { told++; logf_("texture %d", (int)r); } return NULL; }
    glActiveTexture(GL_TEXTURE0 + unit); glBindTexture(CVOpenGLESTextureGetTarget(t), CVOpenGLESTextureGetName(t));
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR); glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
    glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE); glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
    return t;
}
static void setupGL(void) {
    gl = [[EAGLContext alloc] initWithAPI:2];
    [EAGLContext setCurrentContext:gl];
    GLuint fb; glGenFramebuffers(1, &fb); glBindFramebuffer(0x8D40, fb);
    glGenRenderbuffers(1, &rb); glBindRenderbuffer(0x8D41, rb);
    [gl renderbufferStorage:0x8D41 fromDrawable:(CAEAGLLayer *)[screenView layer]];
    glFramebufferRenderbuffer(0x8D40, 0x8CE0, 0x8D41, rb);
    glViewport(0, 0, 640, 960);
    const char *vs = "attribute vec2 p; attribute vec2 t; varying mediump vec2 v; void main(){ v=t; gl_Position=vec4(p,0.0,1.0); }";
    rgbProgram = program(vs, "varying mediump vec2 v; uniform sampler2D s; void main(){ gl_FragColor=texture2D(s,v); }");
    yuvProgram = program(vs, "precision mediump float; varying mediump vec2 v; uniform sampler2D s; uniform sampler2D c;"
        "void main(){ mediump float y=1.164*texture2D(s,v).r-0.073; mediump vec2 u=texture2D(c,v).ra-0.5;"
        "mediump vec2 rb=u.yx*vec2(1.793,2.112)+y;"           // two at a time, which this GPU does in one step
        "gl_FragColor=vec4(rb.x, y-0.213*u.x-0.533*u.y, rb.y, 1.0); }");
    glUseProgram(yuvProgram); glUniform1i(glGetUniformLocation(yuvProgram, "c"), 1);
    CVOpenGLESTextureCacheCreate(NULL, NULL, gl, NULL, &cache);
}
static void draw(CVPixelBufferRef image) {
    static const GLfloat pos[8] = { -1, -1, 1, -1, -1, 1, 1, 1 }, tex[8] = { 0, 1, 1, 1, 0, 0, 1, 0 };
    pthread_mutex_lock(&drawLock);
    if (!paused) {
        [EAGLContext setCurrentContext:gl];
        int w = (int)CVPixelBufferGetWidth(image), h = (int)CVPixelBufferGetHeight(image);
        BOOL planar = CVPixelBufferIsPlanar(image);
        CVOpenGLESTextureRef first = texture(image, 0, planar ? GL_LUMINANCE : 0x80E1 /* BGRA */, w, h, 0);
        CVOpenGLESTextureRef second = planar ? texture(image, 1, GL_LUMINANCE_ALPHA, w / 2, h / 2, 1) : NULL;
        if (first && (!planar || second)) {
            glClear(GL_COLOR_BUFFER_BIT);          // or this GPU first reads the old picture back from memory
            glUseProgram(planar ? yuvProgram : rgbProgram);
            glVertexAttribPointer(0, 2, GL_FLOAT, 0, 0, pos); glEnableVertexAttribArray(0);
            glVertexAttribPointer(1, 2, GL_FLOAT, 0, 0, tex); glEnableVertexAttribArray(1);
            glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
            [gl presentRenderbuffer:GL_RENDERBUFFER];
        }
        if (first) CFRelease(first);
        if (second) CFRelease(second);
        CVOpenGLESTextureCacheFlush(cache, 0);
        [EAGLContext setCurrentContext:nil];
    }
    pthread_mutex_unlock(&drawLock);
}

// The decoded frames waiting to be shown, oldest first; past two the oldest goes. Two that came
// together (Wi-Fi bunches them) are then both shown, one screen refresh apart, for at most one
// refresh of delay. Nothing waits on a clock here: that was tried, and the delay grew.
#define HELD 3
static volatile int heldMost = 2;                      // Video settings: 1 least delay, 3 smoothest
static pthread_mutex_t nextLock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t nextReady = PTHREAD_COND_INITIALIZER;
static CVPixelBufferRef held[HELD];
static int heldCount, nextBlack, drawn, dropped;
static double drawingTime, drawWorst;
static int drawnSince; static double drawSince;        // for the line sent to the Mac
static void show_(CVPixelBufferRef image, int black) {
    if (image) CVPixelBufferRetain(image);
    pthread_mutex_lock(&nextLock);
    while (heldCount && (black || heldCount >= heldMost)) {
        CVPixelBufferRelease(held[0]);
        memmove(held, held + 1, --heldCount * sizeof held[0]);
        if (!black) dropped++;
    }
    if (image) held[heldCount++] = image;
    nextBlack = black;
    pthread_cond_signal(&nextReady);
    pthread_mutex_unlock(&nextLock);
}
void *CVPixelBufferGetIOSurface(CVPixelBufferRef);      // in iOS 4 and later, not in this SDK's headers
static void urgent(const char *what) {
    struct sched_param p = { .sched_priority = 50 };      // the main thread has 47, others 31
    int r = pthread_setschedparam(pthread_self(), SCHED_RR, &p);
    if (r) logf_("%s: priority not raised (%d)", what, r);
}
// Direct drawing (a switch in settings): the decoded frame itself becomes a layer's picture and
// iOS puts it on the screen, with no OpenGL pass of ours. Not documented for this, so off by default.
static CALayer *directLayer;
static volatile int directOn;
static int emptyRefreshes;                             // refreshes with nothing new while the picture moved
static void direct(CVPixelBufferRef image) {
    static CVPixelBufferRef shown[3];                      // what the screen may still be reading
    pthread_mutex_lock(&drawLock);
    if (!paused) {
        [CATransaction begin]; [CATransaction setDisableActions:YES];
        directLayer.hidden = NO;
        directLayer.contents = image ? (id)CVPixelBufferGetIOSurface(image) : nil;
        [CATransaction commit]; [CATransaction flush];
    }
    pthread_mutex_unlock(&drawLock);
    if (shown[2]) CVPixelBufferRelease(shown[2]);
    shown[2] = shown[1]; shown[1] = shown[0]; shown[0] = image ? CVPixelBufferRetain(image) : NULL;
}
// Shows the oldest waiting frame, if there is one.
static int paintNext(void) {
    static int wasDirect;
    pthread_mutex_lock(&nextLock);
    CVPixelBufferRef image = NULL; int black = nextBlack;
    if (heldCount) { image = held[0]; memmove(held, held + 1, --heldCount * sizeof held[0]); }
    nextBlack = 0;
    pthread_mutex_unlock(&nextLock);
    if (!image && !black) return 0;
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    double t = CFAbsoluteTimeGetCurrent();
    int now_ = directOn && (!image || CVPixelBufferGetIOSurface(image));
    if (wasDirect && !now_) { [CATransaction begin]; [CATransaction setDisableActions:YES]; directLayer.contents = nil; directLayer.hidden = YES; [CATransaction commit]; [CATransaction flush]; }
    wasDirect = now_;
    if (image) {
        if (now_) direct(image); else draw(image);
        CVPixelBufferRelease(image); drawn++; drawnSince++;
        double took = CFAbsoluteTimeGetCurrent() - t; drawingTime += took; drawSince += took; if (took > drawWorst) drawWorst = took;
    }
    else if (now_) direct(NULL);
    else {
        pthread_mutex_lock(&drawLock);
        if (!paused) { [EAGLContext setCurrentContext:gl]; glClearColor(0, 0, 0, 1); glClear(GL_COLOR_BUFFER_BIT); [gl presentRenderbuffer:GL_RENDERBUFFER]; [EAGLContext setCurrentContext:nil]; }
        pthread_mutex_unlock(&drawLock);
    }
    [pool release];
    return 1;
}
// OpenGL drawing: as soon as there is a frame; putting it on the screen waits for the refresh itself.
static void *painter(void *unused) {
    urgent("drawing");
    for (;;) {
        pthread_mutex_lock(&nextLock);
        while (directOn || (!heldCount && !nextBlack)) pthread_cond_wait(&nextReady, &nextLock);
        pthread_mutex_unlock(&nextLock);
        paintNext();
    }
}
// Direct drawing has no such wait: handing frames over as they arrived put two into one refresh and
// none into the next, which looked choppy. So one frame goes at each refresh of the screen.
@interface Refresh : NSObject @end
@implementation Refresh
- (void)tick:(CADisplayLink *)l {
    static double lastPaint;
    if (!directOn) return;
    double now = CFAbsoluteTimeGetCurrent();
    if (paintNext()) lastPaint = now;
    else if (now - lastPaint < 0.07) emptyRefreshes++;
}
- (void)run {
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    urgent("direct drawing");
    [[CADisplayLink displayLinkWithTarget:self selector:@selector(tick:)] addToRunLoop:[NSRunLoop currentRunLoop] forMode:NSDefaultRunLoopMode];
    for (;;) { NSAutoreleasePool *inner = [[NSAutoreleasePool alloc] init]; [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:1]]; [inner release]; }
    [pool release];
}
@end
static void setDirect(int on) {
    static int started;
    if (on && !started) { started = 1; [NSThread detachNewThreadSelector:@selector(run) toTarget:[[Refresh alloc] init] withObject:nil]; }
    pthread_mutex_lock(&nextLock);
    directOn = on;
    pthread_cond_signal(&nextReady);
    pthread_mutex_unlock(&nextLock);
}
static void drawJPEG(const uint8_t *p, size_t n) {
    static uint8_t *pixels;
    static GLuint tex_;
    static const GLfloat pos[8] = { -1, -1, 1, -1, -1, 1, 1, 1 }, tex[8] = { 0, 1, 1, 1, 0, 0, 1, 0 };
    if (!pixels) pixels = malloc(640 * 960 * 4);
    NSData *data = [NSData dataWithBytesNoCopy:(void *)p length:n freeWhenDone:NO];
    CGImageRef image = [[UIImage imageWithData:data] CGImage];
    if (!image) return;
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef c = CGBitmapContextCreate(pixels, 640, 960, 8, 640 * 4, space, kCGImageAlphaNoneSkipLast | kCGBitmapByteOrder32Big);
    CGContextSetBlendMode(c, kCGBlendModeCopy);
    CGContextDrawImage(c, CGRectMake(0, 0, 640, 960), image);
    CGContextRelease(c); CGColorSpaceRelease(space);
    pthread_mutex_lock(&drawLock);
    if (!paused) {
        [EAGLContext setCurrentContext:gl];
        glActiveTexture(GL_TEXTURE0);
        if (!tex_) {
            glGenTextures(1, &tex_); glBindTexture(GL_TEXTURE_2D, tex_);
            glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR); glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
            glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE); glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
            glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA, 640, 960, 0, GL_RGBA, GL_UNSIGNED_BYTE, NULL);
        }
        glBindTexture(GL_TEXTURE_2D, tex_);
        glTexSubImage2D(GL_TEXTURE_2D, 0, 0, 0, 640, 960, GL_RGBA, GL_UNSIGNED_BYTE, pixels);
        glUseProgram(rgbProgram);
        glVertexAttribPointer(0, 2, GL_FLOAT, 0, 0, pos); glEnableVertexAttribArray(0);
        glVertexAttribPointer(1, 2, GL_FLOAT, 0, 0, tex); glEnableVertexAttribArray(1);
        glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
        [gl presentRenderbuffer:GL_RENDERBUFFER];
        [EAGLContext setCurrentContext:nil];
    }
    pthread_mutex_unlock(&drawLock);
}

// MARK: sound
// A ring filled by the network thread and drained by an AudioQueue. Playing starts
// (and restarts after a gap) only once `cushion` is buffered, which rides out jitter;
// past `most` (a burst) the oldest sound is skipped, so delay stays small.
#define RING (48000 * 2)                    // samples: one second of stereo
static int16_t ring[RING];
static unsigned ringHead, ringCount, soundRate;
static unsigned cushion, most, priming = 1, gaps, skips;
static pthread_mutex_t soundLock = PTHREAD_MUTEX_INITIALIZER;
static AudioQueueRef output_;
static void fill(void *ref, AudioQueueRef q, AudioQueueBufferRef b) {
    int16_t *out = b->mAudioData; unsigned n = b->mAudioDataBytesCapacity / 2;
    pthread_mutex_lock(&soundLock);
    if (priming && ringCount >= cushion) priming = 0;
    if (!priming && ringCount < n) { priming = 1; gaps++; }
    for (unsigned i = 0; i < n; i++) {
        if (!priming && ringCount) { out[i] = ring[ringHead]; ringHead = (ringHead + 1) % RING; ringCount--; }
        else out[i] = 0;
    }
    pthread_mutex_unlock(&soundLock);
    b->mAudioDataByteSize = n * 2;
    AudioQueueEnqueueBuffer(q, b, 0, NULL);
}
static void startSound(unsigned rate) {
    if (output_) { AudioQueueDispose(output_, 1); output_ = NULL; }
    soundRate = rate;
    pthread_mutex_lock(&soundLock); ringCount = 0; priming = 1; pthread_mutex_unlock(&soundLock);
    AudioStreamBasicDescription f = { rate, kAudioFormatLinearPCM, kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked, 4, 1, 4, 2, 16, 0 };
    if (AudioQueueNewOutput(&f, fill, NULL, NULL, NULL, 0, &output_)) { logf_("sound: no output"); output_ = NULL; return; }
    for (int i = 0; i < 3; i++) {
        AudioQueueBufferRef b;
        if (!AudioQueueAllocateBuffer(output_, rate / 100 * 4, &b)) fill(NULL, output_, b);     // 10 ms each
    }
    logf_("sound: %u Hz, start %d", rate, (int)AudioQueueStart(output_, NULL));
}
// The microphone, only while the virtual iPhone records: 20 ms of 48 kHz mono per "m <base64>" line.
static AudioQueueRef input_;
static void recorded(void *u, AudioQueueRef q, AudioQueueBufferRef b, const AudioTimeStamp *t, UInt32 n, const AudioStreamPacketDescription *d) {
    if (!micWanted) return;
    // About once a second while recording: how loud it is, to tell silence from nothing at all.
    static int buffers, peak;
    for (unsigned i = 0; i < b->mAudioDataByteSize / 2; i++) { int v = abs(((int16_t *)b->mAudioData)[i]); if (v > peak) peak = v; }
    if (buffers++ % 50 == 0) { logf_("microphone: buffer %d, peak %d", buffers, peak); peak = 0; }
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    NSString *line = [NSString stringWithFormat:@"m %@\n", [[NSData dataWithBytes:b->mAudioData length:b->mAudioDataByteSize] base64EncodedStringWithOptions:0]];
    sendLine([line UTF8String]);
    [pool release];
    AudioQueueEnqueueBuffer(q, b, 0, NULL);
}
static void microphone(int on) {                  // main thread
    micWanted = on;
    AVAudioSession *session = [AVAudioSession sharedInstance];
    if (!on) {
        if (!input_) return;
        AudioQueueStop(input_, 1); AudioQueueDispose(input_, 1); input_ = NULL;
        [session setCategory:AVAudioSessionCategoryPlayback error:NULL];
        soundRate = 0;                            // the output queue starts over on the new route
        logf_("microphone off");
        return;
    }
    if (input_) return;
    [session requestRecordPermission:^(BOOL ok) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!ok) { logf_("microphone: not allowed (Settings > Privacy > Microphone)"); return; }
            if (!micWanted || input_) return;
            [session setCategory:AVAudioSessionCategoryPlayAndRecord withOptions:AVAudioSessionCategoryOptionDefaultToSpeaker error:NULL];
            soundRate = 0;
            AudioStreamBasicDescription f = { 48000, kAudioFormatLinearPCM, kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked, 2, 1, 2, 1, 16, 0 };
            if (AudioQueueNewInput(&f, recorded, NULL, NULL, NULL, 0, &input_)) { logf_("microphone: no input"); input_ = NULL; return; }
            for (int i = 0; i < 4; i++) {
                AudioQueueBufferRef b;
                if (!AudioQueueAllocateBuffer(input_, 1920, &b)) AudioQueueEnqueueBuffer(input_, b, 0, NULL);
            }
            logf_("microphone on, start %d", (int)AudioQueueStart(input_, NULL));
        });
    }];
}
// The virtual iPhone's flashlight, on this phone's LED. 0 is off.
static void torch(int level) {                    // main thread
    AVCaptureDevice *d = [AVCaptureDevice defaultDeviceWithMediaType:AVMediaTypeVideo];
    if (![d hasTorch] || ![d lockForConfiguration:NULL]) return;
    if (level) [d setTorchModeOnWithLevel:level / 255.f error:NULL];
    else [d setTorchMode:AVCaptureTorchModeOff];
    [d unlockForConfiguration];
}
static void sound(const uint8_t *p, size_t n) {
    if (n < 8) return;
    unsigned rate = (unsigned)p[0] << 24 | p[1] << 16 | p[2] << 8 | p[3];
    if (!output_ || rate != soundRate) startSound(rate);
    const int16_t *in = (const int16_t *)(p + 4);
    unsigned count = (unsigned)(n - 4) / 4 * 2;
    pthread_mutex_lock(&soundLock);
    for (unsigned i = 0; i < count && ringCount < RING; i++) { ring[(ringHead + ringCount) % RING] = in[i]; ringCount++; }
    // Over the cable the jitter is tiny; Wi-Fi needs a deeper cushion.
    // Wi-Fi delivers in bursts: hold more there before playing, so a late packet is not heard.
    cushion = rate * (usbActive ? 30 : 200) / 1000 * 2;
    most = cushion + rate / (usbActive ? 10 : 4) * 2;
    if (ringCount > most) { unsigned keep = cushion; ringHead = (ringHead + ringCount - keep) % RING; ringCount = keep; skips++; }
    unsigned level = ringCount;
    pthread_mutex_unlock(&soundLock);
    static double told;
    double now = CFAbsoluteTimeGetCurrent();
    if (now - told > 5) { told = now; logf_("sound: %u ms buffered, %u gaps, %u skips", level / 2 * 1000 / rate, gaps, skips); }
}

static void sendTurn(void);
static void sendRinger(void);
static void leaveApp(void);
static void useSensors(int which);
static void sendTune(void);
static void sendWifi(void);
static void showVideoSettings(void);
static int sensorsUsed = 7;

// MARK: vibration
// Private, but there since iOS 6: a vibration of a chosen length (the public one is 0.4 s).
void AudioServicesPlaySystemSoundWithVibration(SystemSoundID sound, id unknown, NSDictionary *options);
static void vibrate(unsigned ms) {
    NSDictionary *pattern = [NSDictionary dictionaryWithObjectsAndKeys:
        [NSArray arrayWithObjects:[NSNumber numberWithBool:YES], [NSNumber numberWithUnsignedInt:ms], nil], @"VibePattern",
        [NSNumber numberWithInt:1], @"Intensity", nil];
    AudioServicesPlaySystemSoundWithVibration(kSystemSoundID_Vibrate, nil, pattern);
}

int wg_proxy_start(const char *conf, const char *target, int port, char *why, size_t size);
int wg_proxy_up(void);
// The profile from the Mac and the Mac's address inside the VPN (an address, never a name:
// names of the home network mean nothing there).
static NSString *vpnProfileText(void) { return [[NSUserDefaults standardUserDefaults] stringForKey:@"wireguard"]; }
static NSString *vpnMacDefault(NSString *conf) {       // with nothing typed in the settings
    for (NSString *l in [conf componentsSeparatedByString:@"\n"])
        if ([l hasPrefix:@"# i4thin-mac ="]) {
            NSString *m = [[l substringFromIndex:14] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (m.length) return m;
        }
    return @I4_VPN_MAC;
}
static NSString *vpnMac(NSString *conf) {
    NSString *typed = [[NSUserDefaults standardUserDefaults] stringForKey:@"vpnmac"];
    return typed.length ? typed : vpnMacDefault(conf);
}
static int vpnOn(void) { return [[NSUserDefaults standardUserDefaults] boolForKey:@"vpn"] && vpnProfileText(); }

// MARK: network
static int readAll(int fd, void *p, size_t n) {
    size_t o = 0;
    while (o < n) { ssize_t r = recv(fd, (char *)p + o, n - o, 0); if (r <= 0) return 0; o += r; }
    return 1;
}
static char dialled[200];                         // what the last attempt met, for the screen
static int dialHost(const char *host, const char *port);
// The name or address from the settings; with none set there, the Mac's address at build time
// is the second try, in case the name does not resolve.
// With no address set: the Mac's name, then the address that last worked, then the one it had
// when the app was built.
static int dial(const char *port) {
    if (vpnOn()) {                                 // the VPN switch: through the tunnel and nothing else
        NSString *conf = vpnProfileText(), *mac = vpnMac(conf);
        char why[160] = "";
        int local = wg_proxy_start([conf UTF8String], [mac UTF8String], atoi(port), why, sizeof why);
        if (!local) { snprintf(dialled, sizeof dialled, "%s", why); return -1; }
        char text[8]; snprintf(text, sizeof text, "%d", local);
        return dialHost("127.0.0.1", text);
    }
    int fd = dialHost(cfgHost, port);
    if (fd < 0 && !strcmp(cfgHost, I4_HOST)) {
        NSString *last = [[NSUserDefaults standardUserDefaults] stringForKey:@"lastAddress"];
        if (last.length) fd = dialHost([last UTF8String], port);
        if (fd < 0 && I4_LAN_IP[0]) fd = dialHost(I4_LAN_IP, port);
    }
    if (fd >= 0) {
        struct sockaddr_in peer; socklen_t n = sizeof peer; char text[32];
        if (!getpeername(fd, (struct sockaddr *)&peer, &n) && peer.sin_family == AF_INET && inet_ntop(AF_INET, &peer.sin_addr, text, sizeof text) && ntohl(peer.sin_addr.s_addr) >> 24 != 127)
            [[NSUserDefaults standardUserDefaults] setObject:[NSString stringWithUTF8String:text] forKey:@"lastAddress"];
    }
    return fd;
}
static int dialHost(const char *host, const char *port) {
    struct addrinfo hints = { 0 }, *list = NULL, *a;
    hints.ai_family = AF_INET; hints.ai_socktype = 1;
    int failed = getaddrinfo(host, port, &hints, &list);
    if (failed) { snprintf(dialled, sizeof dialled, "%s:%s\nname not found", host, port); return -1; }
    int fd = -1;
    for (a = list; a; a = a->ai_next) {
        fd = socket(a->ai_family, a->ai_socktype, a->ai_protocol);
        if (fd < 0) continue;
        struct timeval tv = { 5, 0 };
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof tv);
        // Never wait more than 3 seconds on one address (an unreachable one can hold for a minute).
        int flags = fcntl(fd, F_GETFL), ok = 0;
        fcntl(fd, F_SETFL, flags | O_NONBLOCK);
        if (connect(fd, a->ai_addr, a->ai_addrlen) == 0) ok = 1;
        else if (errno == EINPROGRESS) {
            fd_set w; FD_ZERO(&w); FD_SET(fd, &w);
            struct timeval wait = { 3, 0 };
            int err = ETIMEDOUT; socklen_t len = sizeof err;
            if (select(fd + 1, NULL, &w, NULL, &wait) > 0) getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len);
            if (!err) ok = 1; else errno = err;
        }
        if (ok) { fcntl(fd, F_SETFL, flags); break; }
        snprintf(dialled, sizeof dialled, "%s:%s\n%s", host, port, strerror(errno));
        close(fd); fd = -1;
    }
    freeaddrinfo(list);
    if (fd >= 0) { int one = 1; setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one); setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one); }
    return fd;
}

// The cable: the bridge connects to this loopback port through usbmuxd. A waiting
// connection takes over from Wi-Fi.
static volatile int usbPending = -1;
static void *usbListen(void *unused) {
    int l = socket(AF_INET, SOCK_STREAM, 0), one = 1;
    setsockopt(l, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
    struct sockaddr_in a = { 0 };
    a.sin_len = sizeof a; a.sin_family = AF_INET; a.sin_port = htons(8101); a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (bind(l, (struct sockaddr *)&a, sizeof a) || listen(l, 2)) { logf_("usb: cannot listen"); return NULL; }
    for (;;) {
        int fd = accept(l, NULL, NULL);
        if (fd < 0) { sleep(1); continue; }
        if (paused || jpegMode || usbActive || usbPending >= 0) { close(fd); continue; }
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one); setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
        pthread_mutex_lock(&sendLock);
        usbPending = fd;
        if (sock >= 0) shutdown(sock, SHUT_RDWR);       // drop Wi-Fi
        pthread_mutex_unlock(&sendLock);
    }
}

@interface Net : NSObject @end
static CGFloat brightnessTarget = -1, brightnessAwake = -1;
// The virtual screen is off: darken this one, as far as software can, until it is on again.
static void doze(BOOL on) {
    UIScreen *screen = [UIScreen mainScreen];
    if (on && brightnessAwake < 0) {
        brightnessTarget = -1; brightnessAwake = screen.brightness; screen.brightness = 0;
    } else if (!on && brightnessAwake >= 0) { screen.brightness = brightnessAwake; brightnessAwake = -1; }
}
@implementation Net
- (void)sleep:(id)x { doze(YES); }
- (void)wake:(id)x { doze(NO); }
- (void)brightness:(NSNumber *)v {
    static NSTimer *glide;
    brightnessTarget = [v unsignedCharValue] / 255.0f;
    if (!glide) glide = [[NSTimer scheduledTimerWithTimeInterval:1.0 / 60 target:self selector:@selector(glide:) userInfo:nil repeats:YES] retain];
}
- (void)glide:(NSTimer *)t {
    UIScreen *screen = [UIScreen mainScreen];
    if (brightnessTarget < 0) return;
    CGFloat now = screen.brightness, step = (brightnessTarget - now) * 0.2f;
    if (step < 0.002f && step > -0.002f) { screen.brightness = brightnessTarget; brightnessTarget = -1; return; }
    screen.brightness = now + step;
}
// One connection of the JPEG channel, until it drops.
- (void)pictures:(uint8_t *)buf {
    char hello[512]; snprintf(hello, sizeof hello, "GET /ws?k=%s HTTP/1.1\r\nHost: %s:8099\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
        "Sec-WebSocket-Version: 13\r\nSec-WebSocket-Key: aTR0aGluaTR0aGluaTR0aA==\r\n\r\n", cfgKey, cfgHost);
    pthread_mutex_lock(&sendLock); sendBytes(hello, strlen(hello)); pthread_mutex_unlock(&sendLock);
    char tail[4] = { 0 };
    for (int i = 0; memcmp(tail, "\r\n\r\n", 4); i++) {
        memmove(tail, tail + 1, 3);
        if (i > 4096 || !readAll(sock, tail + 3, 1)) return;
    }
    int frames = 0; double since = CFAbsoluteTimeGetCurrent();
    for (;;) {
        uint8_t h[8];
        if (!readAll(sock, h, 2)) return;
        uint64_t n = h[1] & 127;
        if (n == 126) { if (!readAll(sock, h + 2, 2)) return; n = h[2] << 8 | h[3]; }
        else if (n == 127) { if (!readAll(sock, h, 8)) return; n = (uint64_t)h[5] << 16 | h[6] << 8 | h[7]; }
        if (n > (4 << 20) || !readAll(sock, buf, (size_t)n)) return;
        if (n < 4 || buf[0] != 0xff) continue;
        NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
        drawJPEG(buf, (size_t)n);
        [pool release];
        sendLine("a");
        if (!frames++) [self show:nil];
        double now = CFAbsoluteTimeGetCurrent();
        if (frames % 100 == 0) { logf_("pictures: %.1f per second", 100 / (now - since)); since = now; }
    }
}
- (void)say:(NSString *)text {
    [status setText:text]; [status setHidden:text == nil]; [hint setHidden:text == nil];
    if (text) [spinner startAnimating]; else [spinner stopAnimating];
}
- (void)show:(NSString *)text { [self performSelectorOnMainThread:@selector(say:) withObject:text waitUntilDone:NO]; }
- (void)run {
    urgent("video");
    uint8_t *buf = malloc(4 << 20);
    setupGL();
    [EAGLContext setCurrentContext:nil];
    pthread_t drawingThread; pthread_create(&drawingThread, NULL, painter, NULL);
    pthread_t listener; pthread_create(&listener, NULL, usbListen, NULL);
    for (;;) {
        if (paused) { usleep(200000); continue; }
        NSAutoreleasePool *outer = [[NSAutoreleasePool alloc] init];
        pthread_mutex_lock(&sendLock);
        int fd = usbPending; usbPending = -1; usbActive = fd >= 0;
        pthread_mutex_unlock(&sendLock);
        if (fd < 0) fd = dial(jpegMode ? "8099" : cfgPort);
        if (fd < 0) { [self show:[NSString stringWithFormat:@"Looking for the Mac\n%s", dialled]]; sleep(1); [outer release]; continue; }
        if (vpnOn() && !usbActive) [self show:@"Connecting through the VPN"];
        pthread_mutex_lock(&sendLock);
        sock = fd;
        if (!jpegMode) { char hello_[128]; snprintf(hello_, sizeof hello_, "k %s\n", cfgKey); sendBytes(hello_, strlen(hello_)); }    // before anyone else can send
        pthread_mutex_unlock(&sendLock);
        logf_("connected over %s", usbActive ? "USB" : "Wi-Fi");
        if (jpegMode) {
            // The browser channel only sends when the picture changes or is first asked for: wait without timing out.
            [self pictures:buf];
            pthread_mutex_lock(&sendLock); sock = -1; close(fd); pthread_mutex_unlock(&sendLock);
            [self show:@"Disconnected"]; sleep(1); [outer release]; continue;
        }
        binaryStills = 0;
        sendLine("s\n");                       // sound as well
        sendTune();
        sendTurn();
        sendRinger();
        sendWifi();
        motionAgain = 1;
        // Location and battery live on the main thread.
        dispatch_async(dispatch_get_main_queue(), ^{ sendFix(); sendBattery(1); });
        [self show:@"Waiting for the picture"];
        int showing = 0;
        for (;;) {
            uint8_t h[5];
            if (!readAll(fd, h, 5)) break;
            uint32_t n = (uint32_t)h[0] << 24 | (uint32_t)h[1] << 16 | (uint32_t)h[2] << 8 | h[3];
            if (n < 2 || n > (4 << 20) || !readAll(fd, buf, n - 1)) break;
            NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
            if (h[4] == 1) {
                if (!configure(buf, n - 1)) { probe(); jpegMode = 1; logf_("using the picture channel"); [pool release]; break; }
            }
            else if (h[4] == 3) sound(buf, n - 1);
            else if (h[4] == 11 && usbActive) {          // the WireGuard profile, from the Mac over the cable
                NSString *profile = [[[NSString alloc] initWithBytes:buf length:n - 1 encoding:NSUTF8StringEncoding] autorelease];
                if (profile && [profile rangeOfString:@"PrivateKey"].location != NSNotFound) {
                    [[NSUserDefaults standardUserDefaults] setObject:profile forKey:@"wireguard"];
                    [[NSUserDefaults standardUserDefaults] synchronize];
                    logf_("VPN profile stored (%lu bytes)", (unsigned long)(n - 1));
                    sendLine("l VPN profile stored on the phone\n");
                }
            }
            else if (h[4] == 14) binaryStills = buf[0];               // what the Mac understands
            else if (h[4] == 13) { int which = buf[0]; dispatch_async(dispatch_get_main_queue(), ^{ useSensors(which); }); }     // what apps in the virtual iPhone are using
            else if (h[4] == 12) { int which = buf[0]; dispatch_async(dispatch_get_main_queue(), ^{ if (which == 2) showVideoSettings(); else leaveApp(); }); }     // the icons in the virtual iPhone
            else if (h[4] == 10) { int which = buf[0], flash = n > 2 ? buf[1] : 0; dispatch_async(dispatch_get_main_queue(), ^{ if (which == 3) takeStill(flash); else useCamera(which); }); }
            else if (h[4] == 9) { [[[UIApplication sharedApplication] delegate] performSelectorOnMainThread:@selector(proximity:) withObject:[NSNumber numberWithBool:buf[0] != 0] waitUntilDone:NO]; }
            else if (h[4] == 8) { int level = buf[0]; dispatch_async(dispatch_get_main_queue(), ^{ torch(level); }); }
            else if (h[4] == 7) { int on = buf[0]; micWanted = on; dispatch_async(dispatch_get_main_queue(), ^{ microphone(on); }); }
            else if (h[4] == 6) {                          // virtual screen off / on
                if (buf[0]) [self performSelectorOnMainThread:@selector(sleep:) withObject:nil waitUntilDone:YES];
                if (buf[0]) show_(NULL, 1);                    // black
                else [self performSelectorOnMainThread:@selector(wake:) withObject:nil waitUntilDone:NO];
            }
            else if (h[4] == 5) [self performSelectorOnMainThread:@selector(brightness:) withObject:[NSNumber numberWithUnsignedChar:buf[0]] waitUntilDone:NO];
            else if (h[4] == 4) { NSAutoreleasePool *p = [[NSAutoreleasePool alloc] init]; vibrate(buf[0]); [p release]; }
            else if (h[4] == 2) {
                double t0 = CFAbsoluteTimeGetCurrent();
                // Gaps between arriving frames, while they flow: what choppiness is made of.
                static double arrived, worst; static int late, seen;
                if (arrived && t0 - arrived < 0.5) { double gap = t0 - arrived; if (gap > worst) worst = gap; if (gap > 0.07) late++; seen++; }
                arrived = t0;
                int ok = decode(buf + 1, n - 2) && decoded;
                double t1 = CFAbsoluteTimeGetCurrent();
                sendLine("a\n");                       // ask for the next frame while this one is drawn
                // Every 100 frames, for the Mac's log: how evenly they came, and what this phone spent on them.
                static double decodeSince, decodeWorst, began; static struct rusage used; static host_cpu_load_info_data_t ticks;
                decodeSince += t1 - t0; if (t1 - t0 > decodeWorst) decodeWorst = t1 - t0;
                if (seen >= 100) {
                    struct rusage now; getrusage(RUSAGE_SELF, &now);
                    host_cpu_load_info_data_t t_ = { { 0 } }; mach_msg_type_number_t tn = HOST_CPU_LOAD_INFO_COUNT; unsigned busy = 0, all_ = 0;
                    host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, (host_info_t)&t_, &tn);
                    for (int i = 0; i < CPU_STATE_MAX; i++) { unsigned d_ = t_.cpu_ticks[i] - ticks.cpu_ticks[i]; all_ += d_; if (i != CPU_STATE_IDLE) busy += d_; }
                    ticks = t_;
                    #define SEC(x) ((x).tv_sec + (x).tv_usec / 1e6)
                    double cpu = began ? 100 * (SEC(now.ru_utime) + SEC(now.ru_stime) - SEC(used.ru_utime) - SEC(used.ru_stime)) / (t1 - began) : 0;
                    char line[256]; snprintf(line, sizeof line, "l %s: of 100 frames %d came over 70 ms after the one before, worst %.0f ms, %d dropped; decode %.1f (worst %.0f) ms, draw %.1f (worst %.0f) ms x%d%s, %d refreshes empty, CPU %.0f%% of %.0f%%, sensors %d%s",
                        usbActive ? "USB" : vpnOn() ? "VPN" : "Wi-Fi", late, worst * 1000, dropped, 10 * decodeSince, decodeWorst * 1000, drawnSince ? 1000 * drawSince / drawnSince : 0, drawWorst * 1000, drawnSince, directOn ? " direct" : "", emptyRefreshes, cpu, all_ ? 100.0 * busy / all_ : 0, sensorsUsed, jpegMode ? "" : "\n");
                    sendLine(line);
                    seen = late = dropped = 0; worst = 0; decodeSince = decodeWorst = 0; drawnSince = 0; drawSince = drawWorst = 0; emptyRefreshes = 0; began = t1; used = now;
                }
                if (ok) {
                    show_(decoded, 0);
                    if (!showing) { showing = 1; [self show:nil]; }
                } else if (session) sendLine("i\n");
                // Every 5 s: where the time went, for ./log.sh.
                static int frames; static double since, decoding;
                frames++; decoding += t1 - t0;
                if (!since) since = t0;
                if (t0 - since > 5) {
                    logf_("video: %.1f fps, decode %.1f ms, shown %.1f fps, draw %.1f ms, %s", frames / (t0 - since), 1000 * decoding / frames, drawn / (t0 - since), drawn ? 1000 * drawingTime / drawn : 0, usbActive ? "USB" : "Wi-Fi");
                    frames = 0; decoding = 0; drawn = 0; drawingTime = 0; since = t0;
                }
            }
            [pool release];
        }
        pthread_mutex_lock(&sendLock); sock = -1; close(fd); usbActive = 0; pthread_mutex_unlock(&sendLock);
        micWanted = 0; dispatch_async(dispatch_get_main_queue(), ^{ useCamera(0); microphone(0); torch(0); [[UIDevice currentDevice] setProximityMonitoringEnabled:NO]; });
        if (usbPending < 0) { [self show:@"Disconnected"]; sleep(1); }
        [outer release];
    }
}
@end

// MARK: touch
static void normalVolume(void);
static void ownAutoBrightness(int hold);
// 1 finger: touch. 2: pinch/rotate. 3: tap = Home, hold = app switcher.
// 4: tap = lock the virtual iPhone, hold 1.5 s = quit the app.
// 3 fingers dragged up or down: this iPhone's screen brightness.
static int mode = 0;
static char last[64];
static double downAt;
static CGFloat dragFrom, brightnessFrom;

@implementation GLView
+ (Class)layerClass { return [CAEAGLLayer class]; }
- (int)fingers:(UIEvent *)e into:(char *)out count:(int *)count {
    int live = 0, used = 0, len = 0;
    out[0] = 0;
    for (UITouch *t in [e allTouches]) {
        if ([t phase] >= UITouchPhaseEnded) continue;   // ended or cancelled
        live++;
        if (used < 2) {
            CGPoint p = [t locationInView:self];
            len += snprintf(out + len, 64 - len, "%s%.4f %.4f", used ? " " : "", p.x / 320.0, p.y / 480.0);
            used++;
        }
    }
    *count = live;
    return used;
}
- (void)emit:(const char *)kind phase:(const char *)phase {
    char line[96]; snprintf(line, sizeof line, "%s %s %s\n", kind, phase, last); sendLine(line);
}
- (void)lift { if (mode == 1) [self emit:"t" phase:"u"]; if (mode == 2) [self emit:"p" phase:"u"]; }
- (void)update:(UIEvent *)e began:(BOOL)began {
    char now[64]; int n; [self fingers:e into:now count:&n];
    if (n == 0) {
        [self lift];
        if (mode == 4) {
            if (CFAbsoluteTimeGetCurrent() - downAt > 1.5) { normalVolume(); ownAutoBrightness(0); exit(0); }
            sendLine("b power\n");
        }
        if (mode == 3) {
            sendLine("b home\n");
            if (CFAbsoluteTimeGetCurrent() - downAt > 0.6) { usleep(120000); sendLine("b home\n"); }
        }
        mode = 0;
        return;
    }
    if (mode == -1) return;
    if (n >= 3) {
        CGFloat y = 0; int live = 0;
        for (UITouch *t in [e allTouches]) if ([t phase] < UITouchPhaseEnded) { y += [t locationInView:self].y; live++; }
        y /= live ? live : 1;
        if (mode != 3 && mode != 4 && mode != 5) { [self lift]; downAt = CFAbsoluteTimeGetCurrent(); mode = 3; dragFrom = y; brightnessFrom = [[UIScreen mainScreen] brightness]; }
        if (n >= 4) mode = 4;
        else if (mode == 3 && (y - dragFrom > 25 || dragFrom - y > 25)) mode = 5;
        if (mode == 5 && n == 3) {
            CGFloat b = brightnessFrom + (dragFrom - y) / 300;
            [[UIScreen mainScreen] setBrightness:b < 0 ? 0 : b > 1 ? 1 : b];
        }
        return;
    }
    if (mode == 3 || mode == 4 || mode == 5) return;
    if (n == 1) {
        if (mode == 2) { [self lift]; mode = -1; return; }
        const char *phase = mode == 1 ? "m" : "d";
        if (mode == 0 && !began) return;
        memcpy(last, now, 64); mode = 1; [self emit:"t" phase:phase];
    } else if (n == 2) {
        const char *phase = mode == 2 ? "m" : "d";
        if (mode == 1) [self lift];
        memcpy(last, now, 64); mode = 2; [self emit:"p" phase:phase];
    }
}
- (void)touchesBegan:(NSSet *)t withEvent:(UIEvent *)e { [self update:e began:YES]; }
- (void)touchesMoved:(NSSet *)t withEvent:(UIEvent *)e { [self update:e began:NO]; }
- (void)touchesEnded:(NSSet *)t withEvent:(UIEvent *)e { [self update:e began:NO]; }
- (void)touchesCancelled:(NSSet *)t withEvent:(UIEvent *)e { [self lift]; mode = 0; }
@end

// MARK: app
// The Home button arrives from the SpringBoard add-on (tweak/home.m).
static void pressed(CFNotificationCenterRef center, void *observer, CFStringRef name, const void *object, CFDictionaryRef info) {
    sendLine(jpegMode ? "b home" : "b home\n");
    if (CFStringCompare(name, CFSTR("local.i4thin.switcher"), 0) == kCFCompareEqualTo) { usleep(120000); sendLine(jpegMode ? "b home" : "b home\n"); }
}
// Volume Down just after the app opens brings up the server settings instead of reaching the
// virtual iPhone; the rest of the time it is an ordinary volume button.
static double settingsUntil;
static int forSettings;                            // swallow the release too
static void volume(CFNotificationCenterRef center, void *observer, CFStringRef name, const void *object, CFDictionaryRef info) {
    // local.i4thin.volup[.down|.up]; the bare name is a single press (no HID events seen yet).
    NSString *n = (NSString *)name;
    BOOL up = [n rangeOfString:@"volup"].location != NSNotFound;
    // Just after the app comes to the front (a fresh start or back from the background), and any
    // time there is no picture.
    if (!up && (forSettings || CFAbsoluteTimeGetCurrent() < settingsUntil || [spinner isAnimating])) {
        if (!forSettings) {
            settingsUntil = 0;
            logf_("volume down: opening settings");
            [(id)[[UIApplication sharedApplication] delegate] performSelectorOnMainThread:NSSelectorFromString(@"settings") withObject:nil waitUntilDone:NO];
        }
        forSettings = [n hasSuffix:@".down"];
        return;
    }
    char line[24];
    if ([n hasSuffix:@".down"]) snprintf(line, sizeof line, "v %c 1", up ? 'u' : 'd');
    else if ([n hasSuffix:@".up"]) snprintf(line, sizeof line, "v %c 0", up ? 'u' : 'd');
    else snprintf(line, sizeof line, "b %s", up ? "volup" : "voldown");
    if (!jpegMode) strcat(line, "\n");
    sendLine(line);
}
// While the app is in front the phone plays at full volume, so the virtual iPhone's
// volume is the only control; the phone's own setting comes back afterwards.
static float volumeBefore = -1;
static MPVolumeView *hiddenSlider;             // its presence keeps iOS from showing a volume overlay
static void fullVolume(void) {
    MPMusicPlayerController *player = [MPMusicPlayerController applicationMusicPlayer];
    if (volumeBefore < 0) volumeBefore = player.volume;
    player.volume = 1.0f;
    logf_("volume: %.2f, was %.2f", player.volume, volumeBefore);
}
static void normalVolume(void) {
    doze(NO);
    if (volumeBefore >= 0) [MPMusicPlayerController applicationMusicPlayer].volume = volumeBefore;
    volumeBefore = -1;
}
// The way the phone is held, as the guest's interface degrees. The app itself stays
// portrait: the bridge sends a landscape picture turned to match.
static void sendRinger(void) {
    static int token = -1;
    if (token < 0) notify_register_check("local.i4thin.ringer", &token);
    uint64_t state = 0; notify_get_state(token, &state);
    if (!state) return;                          // the add-on has not reported yet
    char line[8]; snprintf(line, sizeof line, "q %d%s", state == 2, jpegMode ? "" : "\n"); sendLine(line);
}
static void sendWifi(void) {
    static int token = -1;
    if (token < 0) notify_register_check("local.i4thin.wifi", &token);
    uint64_t v = 0; notify_get_state(token, &v);
    if (!v) return;                                        // the add-on has not reported yet
    char line[16]; snprintf(line, sizeof line, "w %d%s", v < 2 ? -1 : (int)v - 2, jpegMode ? "" : "\n"); sendLine(line);
}
static void wifiChanged(CFNotificationCenterRef center, void *observer, CFStringRef name, const void *object, CFDictionaryRef info) { sendWifi(); }
static void keyPassed(CFNotificationCenterRef center, void *observer, CFStringRef name, const void *object, CFDictionaryRef info) {
    static int token = -1;
    if (token < 0) notify_register_check("local.i4thin.key", &token);
    uint64_t v = 0; notify_get_state(token, &v);
    char line[64]; snprintf(line, sizeof line, "l key %x/%x %d%s", (int)(v >> 32), (int)(v >> 8) & 0xffff, (int)(v & 1), jpegMode ? "" : "\n");
    if (!jpegMode) sendLine(line);
}
static void ringerChanged(CFNotificationCenterRef center, void *observer, CFStringRef name, const void *object, CFDictionaryRef info) { sendRinger(); }
static int turned = 0;
static void sendTurn(void) {
    char line[16]; snprintf(line, sizeof line, "r %d%s", turned, jpegMode ? "" : "\n"); sendLine(line);
}
// Where the phone is, for the virtual iPhone: "g lat lon altitude hacc vacc speed".
static CLLocationManager *gps;
static CLLocation *fix;
static void sendFix(void) {
    if (!fix) return;
    char line[160]; snprintf(line, sizeof line, "g %.7f %.7f %.1f %.1f %.1f %.1f%s", fix.coordinate.latitude, fix.coordinate.longitude,
                             fix.altitude, fix.horizontalAccuracy, fix.verticalAccuracy, fix.speed, jpegMode ? "" : "\n");
    sendLine(line);
}
// The percentage iOS shows. UIDevice only reports it in steps of 5%, so ask the power sources.
static int exactPercent(void) {
    static CFTypeRef (*info)(void);
    static CFArrayRef (*list)(CFTypeRef);
    static CFDictionaryRef (*describe)(CFTypeRef, CFTypeRef);
    if (!info) {
        void *kit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", 2);
        info = dlsym(kit, "IOPSCopyPowerSourcesInfo");
        list = dlsym(kit, "IOPSCopyPowerSourcesList");
        describe = dlsym(kit, "IOPSGetPowerSourceDescription");
    }
    if (!info || !list || !describe) return -1;
    int percent = -1;
    CFTypeRef blob = info();
    CFArrayRef all = blob ? list(blob) : NULL;
    if (all && CFArrayGetCount(all)) {
        NSDictionary *d = (NSDictionary *)describe(blob, CFArrayGetValueAtIndex(all, 0));
        double now = [[d objectForKey:@"Current Capacity"] doubleValue], max = [[d objectForKey:@"Max Capacity"] doubleValue];
        if (max > 0) percent = (int)(now * 100 / max + 0.5);
    }
    if (all) CFRelease(all);
    if (blob) CFRelease(blob);
    return percent < 0 || percent > 100 ? -1 : percent;
}
// The battery, to the percent where the registry has it: "e percent state", state 0 on battery, 1 charging, 2 full on power.
static void sendBattery(int always) {
    static int lastLevel = -1, lastState = -1;
    UIDevice *d = [UIDevice currentDevice];
    int level = exactPercent();
    if (level < 0) level = d.batteryLevel < 0 ? -1 : (int)(d.batteryLevel * 100 + 0.5f);
    if (level < 0) return;
    int state = d.batteryState == UIDeviceBatteryStateCharging ? 1 : d.batteryState == UIDeviceBatteryStateFull ? 2 : 0;
    if (!always && level == lastLevel && state == lastState) return;
    if (level != lastLevel || state != lastState) logf_("battery %d%% (UIDevice %.0f%%), state %d", level, d.batteryLevel * 100, state);
    lastLevel = level; lastState = state;
    char line[32]; snprintf(line, sizeof line, "e %d %d%s", level, state, jpegMode ? "" : "\n"); sendLine(line);
}
// How the phone is held and turned, 15 times a second while it moves: "o roll pitch yaw x y z"
// in degrees and radians per second.
static CMMotionManager *motion;
static float sentMotion[6];
static void startMotion(void) {
    if (motion.deviceMotionActive) return;
    if (!motion) { motion = [[CMMotionManager alloc] init]; motion.deviceMotionUpdateInterval = 1.0 / 15; }
    if (!motion.deviceMotionAvailable) return;
    [motion startDeviceMotionUpdatesUsingReferenceFrame:CMAttitudeReferenceFrameXArbitraryZVertical toQueue:[NSOperationQueue mainQueue]
                                            withHandler:^(CMDeviceMotion *d, NSError *e) {
        if (!d) return;
        float v[6] = { d.attitude.roll * 57.29578f, d.attitude.pitch * 57.29578f, d.attitude.yaw * 57.29578f,
                       d.rotationRate.x, d.rotationRate.y, d.rotationRate.z };
        int moved = motionAgain;
        for (int i = 0; i < 6; i++) {
            if (i >= 3 && fabsf(v[i]) < 0.06f) v[i] = 0;                       // sensor noise at rest
            if (fabsf(v[i] - sentMotion[i]) > (i < 3 ? 1.0f : 0.05f)) moved = 1;
        }
        if (!moved) return;
        motionAgain = 0; memcpy(sentMotion, v, sizeof v);
        char line[128]; snprintf(line, sizeof line, "o %.2f %.2f %.2f %.3f %.3f %.3f%s", v[0], v[1], v[2], v[3], v[4], v[5], jpegMode ? "" : "\n");
        sendLine(line);
    }];
}
// 1 location, 2 motion, 4 heading: they cost this phone a lot, so they run only while an app in the
// virtual iPhone asks. Location stays on roughly (from Wi-Fi, not GPS) for weather and the like.
// Everything is on until the Mac says otherwise, for a bridge that does not.
static void useSensors(int which) {
    sensorsUsed = which;
    if (paused) return;
    gps.desiredAccuracy = which & 1 ? kCLLocationAccuracyNearestTenMeters : kCLLocationAccuracyKilometer;
    gps.distanceFilter = which & 1 ? 5 : 100;
    if (which & 1) sendFix();
    if (which & 2) startMotion(); else [motion stopDeviceMotionUpdates];
    if (which & 4) [gps startUpdatingHeading]; else [gps stopUpdatingHeading];
}
// Ambient light, from the sensor's own events (there is no public way to read it): "u lux".
static void light(void *target, void *refcon, void *service, void *event) {
    static int (*type)(void *); static long (*value)(void *, uint32_t);
    if (!type) {
        void *kit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", 2);
        type = dlsym(kit, "IOHIDEventGetType");
        value = dlsym(kit, "IOHIDEventGetIntegerValue");
    }
    if (!type || !value || type(event) != 12) return;          // ambient light
    static long sent = -1; static double at;
    long lux = value(event, 12 << 16);
    double now = CFAbsoluteTimeGetCurrent();
    if (lux < 0 || (sent >= 0 && (now - at < 1 || labs(lux - sent) <= sent / 6 + 3))) return;
    if (sent < 0) logf_("light: first reading %ld lux", lux);
    sent = lux; at = now;
    char line[32]; snprintf(line, sizeof line, "u %ld%s", lux, jpegMode ? "" : "\n"); sendLine(line);
}
static void startLight(void) {
    void *kit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", 2);
    void *(*create)(CFAllocatorRef) = dlsym(kit, "IOHIDEventSystemClientCreate");
    void (*match)(void *, CFDictionaryRef) = dlsym(kit, "IOHIDEventSystemClientSetMatching");
    CFArrayRef (*services)(void *) = dlsym(kit, "IOHIDEventSystemClientCopyServices");
    void (*set)(void *, CFStringRef, CFTypeRef) = dlsym(kit, "IOHIDServiceClientSetProperty");
    void (*schedule)(void *, CFRunLoopRef, CFStringRef) = dlsym(kit, "IOHIDEventSystemClientScheduleWithRunLoop");
    void (*callback)(void *, void *, void *, void *) = dlsym(kit, "IOHIDEventSystemClientRegisterEventCallback");
    if (!create || !match || !services || !set || !schedule || !callback) { logf_("light: no interface"); return; }
    void *client = create(NULL);
    if (!client) { logf_("light: no client"); return; }
    match(client, (CFDictionaryRef)@{ @"PrimaryUsagePage": @0xff00, @"PrimaryUsage": @4 });
    CFArrayRef found = services(client);
    CFIndex n = found ? CFArrayGetCount(found) : 0;
    for (CFIndex i = 0; i < n; i++) set((void *)CFArrayGetValueAtIndex(found, i), CFSTR("ReportInterval"), (CFTypeRef)@1000000);
    logf_("light: %ld sensor services", (long)n);
    schedule(client, CFRunLoopGetMain(), kCFRunLoopCommonModes);
    callback(client, light, NULL, NULL);
}
// While the app is in front the virtual iPhone decides the brightness (its own Auto-Brightness
// switch included), so this phone's automatic brightness is off, and put back afterwards.
static int automaticOn(void) {
    CFPreferencesAppSynchronize(CFSTR("com.apple.backboardd"));
    Boolean exists = 0, on = CFPreferencesGetAppBooleanValue(CFSTR("BKEnableALS"), CFSTR("com.apple.backboardd"), &exists);
    return exists ? on : 1;
}
static void ownAutoBrightness(int hold) {
    void *services = dlopen("/System/Library/PrivateFrameworks/BackBoardServices.framework/BackBoardServices", 2);
    void (*set)(Boolean) = dlsym(services, "BKSDisplayBrightnessSetAutoBrightnessEnabled");
    if (!set) { logf_("auto brightness: no interface"); return; }
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];       // remembered, in case the app is killed
    if (hold) {
        if (automaticOn()) [d setBool:YES forKey:@"restoreAutoBrightness"];
        [d synchronize];
        set(0);
        logf_("auto brightness of this phone: now %s", automaticOn() ? "still on" : "off");
    } else if ([d boolForKey:@"restoreAutoBrightness"]) {
        set(1);
        [d removeObjectForKey:@"restoreAutoBrightness"]; [d synchronize];
    }
}
// Close the app, putting the phone's own volume, brightness and sensor back first.
static void leaveApp(void) { normalVolume(); ownAutoBrightness(0); [[UIDevice currentDevice] setProximityMonitoringEnabled:NO]; exit(0); }
// The camera, only while an app in the virtual iPhone uses it: small JPEGs as "j <base64>"
// lines, at most 10 a second. 0 off, 1 back, 2 front. This phone has one core and one
// connection: pictures are small, encoded at low priority, and never queue up ahead of touches.
// Server address, port and key. Reached with the button on the connecting screen.
void wg_bench(char *out, size_t size);           // vpn/bench.c
int wg_test(const char *conf, const char *target, int count, char *out, size_t size);     // vpn/tunnel.c
static void loadSettings(void) {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    NSString *h = [d stringForKey:@"host"], *p = [d stringForKey:@"port"], *k = [d stringForKey:@"key"];
    strlcpy(cfgHost, h.length ? [h UTF8String] : I4_HOST, sizeof cfgHost);
    strlcpy(cfgPort, p.length ? [p UTF8String] : I4_PORT, sizeof cfgPort);
    strlcpy(cfgKey, k.length ? [k UTF8String] : I4_KEY, sizeof cfgKey);
}
// Video settings, sent to the Mac as they change: "y <tenths of Mbit/s, 0 automatic> <most fps> <adapt> <sharpen> <colours>".
// Stored so that an empty store means the defaults.
static int tuning(NSString *key, int otherwise) { id v = [[NSUserDefaults standardUserDefaults] objectForKey:key]; return v ? [v intValue] : otherwise; }
static void sendTune(void) {
    char line[48];
    snprintf(line, sizeof line, "y %d %d %d %d %d%s", tuning(@"videoRate", 0), tuning(@"videoFps", 60), tuning(@"videoAdapt", 1), tuning(@"videoSharpen", 1), tuning(@"videoLook", 0), jpegMode ? "" : "\n");
    sendLine(line);
}
@interface VideoSettings : UIViewController { UISlider *rate; UILabel *rateLabel; UISegmentedControl *most, *buffer, *look; UISwitch *adapt, *sharpen, *directDrawing; } @end
@implementation VideoSettings
- (BOOL)prefersStatusBarHidden { return YES; }
- (UILabel *)label:(NSString *)text y:(CGFloat)y {
    UILabel *l = [[[UILabel alloc] initWithFrame:CGRectMake(16, y, 224, 24)] autorelease];
    l.text = text; l.font = [UIFont systemFontOfSize:15]; l.backgroundColor = [UIColor clearColor];
    [self.view addSubview:l];
    return l;
}
- (UISwitch *)toggle:(int)on y:(CGFloat)y {
    UISwitch *s = [[[UISwitch alloc] initWithFrame:CGRectMake(253, y, 0, 0)] autorelease];
    s.on = on; [s addTarget:self action:@selector(changed) forControlEvents:UIControlEventValueChanged];
    [self.view addSubview:s];
    return s;
}
- (UISegmentedControl *)choice:(NSArray *)items y:(CGFloat)y {
    UISegmentedControl *c = [[[UISegmentedControl alloc] initWithItems:items] autorelease];
    c.frame = CGRectMake(16, y, 288, 29);
    [c addTarget:self action:@selector(changed) forControlEvents:UIControlEventValueChanged];
    [self.view addSubview:c];
    return c;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithWhite:0.95 alpha:1];
    UIButton *done = [UIButton buttonWithType:UIButtonTypeSystem], *reset = [UIButton buttonWithType:UIButtonTypeSystem];
    done.frame = CGRectMake(220, 8, 84, 36); reset.frame = CGRectMake(16, 8, 120, 36);
    [done setTitle:@"Done" forState:UIControlStateNormal]; [reset setTitle:@"Defaults" forState:UIControlStateNormal];
    done.titleLabel.font = [UIFont boldSystemFontOfSize:18]; reset.titleLabel.font = [UIFont systemFontOfSize:18];
    [done addTarget:self action:@selector(done) forControlEvents:UIControlEventTouchUpInside];
    [reset addTarget:self action:@selector(reset) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:done]; [self.view addSubview:reset];
    rateLabel = [self label:@"" y:46];
    rate = [[[UISlider alloc] initWithFrame:CGRectMake(16, 68, 288, 30)] autorelease];
    rate.minimumValue = 1; rate.maximumValue = 16; rate.continuous = YES;      // 1 is automatic
    [rate addTarget:self action:@selector(moving) forControlEvents:UIControlEventValueChanged];
    [rate addTarget:self action:@selector(changed) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside];
    [self.view addSubview:rate];
    [self label:@"Most frames a second" y:104];
    most = [self choice:@[ @"30", @"45", @"60" ] y:128];
    [self label:@"Frames waiting (fewer: less delay)" y:164];
    buffer = [self choice:@[ @"1", @"2", @"3" ] y:188];
    [self label:@"Colours" y:224];
    look = [self choice:@[ @"All", @"Grey", @"Few", @"Game Boy" ] y:248];
    [self label:@"Lower rate when slow" y:294]; adapt = [self toggle:0 y:290];
    [self label:@"Sharpen when still" y:334]; sharpen = [self toggle:0 y:330];
    [self label:@"Direct drawing (test)" y:374]; directDrawing = [self toggle:0 y:370];
    UILabel *note = [self label:@"Changes apply at once. Bitrate and the frame limit are set on the Mac; restart the bridge on the Mac once after updating." y:392];
    note.frame = CGRectMake(16, 408, 288, 60); note.numberOfLines = 0; note.font = [UIFont systemFontOfSize:13]; note.textColor = [UIColor darkGrayColor];
    [self fill];
}
- (void)fill {
    int r = tuning(@"videoRate", 0), f = tuning(@"videoFps", 60);
    rate.value = r ? r / 10.0f : 1;
    most.selectedSegmentIndex = f <= 30 ? 0 : f <= 45 ? 1 : 2;
    buffer.selectedSegmentIndex = tuning(@"videoBuffer", 2) - 1;
    look.selectedSegmentIndex = MIN(3, MAX(0, tuning(@"videoLook", 0)));
    adapt.on = tuning(@"videoAdapt", 1); sharpen.on = tuning(@"videoSharpen", 1); directDrawing.on = directOn;
    [self moving];
}
- (void)moving { rateLabel.text = rate.value < 1.5f ? @"Bitrate: automatic" : [NSString stringWithFormat:@"Bitrate: %.0f Mbit/s", roundf(rate.value)]; }
- (void)changed {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    [d setInteger:rate.value < 1.5f ? 0 : (int)roundf(rate.value) * 10 forKey:@"videoRate"];
    [d setInteger:most.selectedSegmentIndex == 0 ? 30 : most.selectedSegmentIndex == 1 ? 45 : 60 forKey:@"videoFps"];
    [d setInteger:buffer.selectedSegmentIndex + 1 forKey:@"videoBuffer"];
    [d setInteger:look.selectedSegmentIndex forKey:@"videoLook"];
    [d setBool:adapt.on forKey:@"videoAdapt"]; [d setBool:sharpen.on forKey:@"videoSharpen"]; [d setBool:directDrawing.on forKey:@"direct"];
    [d synchronize];
    heldMost = (int)buffer.selectedSegmentIndex + 1;
    if (directDrawing.on != directOn) setDirect(directDrawing.on);
    sendTune();
}
- (void)reset {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    for (NSString *k in @[ @"videoRate", @"videoFps", @"videoBuffer", @"videoAdapt", @"videoSharpen", @"videoLook", @"direct" ]) [d removeObjectForKey:k];
    [d synchronize]; heldMost = 2; setDirect(0); sendTune(); [self fill];
}
- (void)done { [self dismissViewControllerAnimated:YES completion:nil]; }
@end
@interface Settings : UIViewController <UITextFieldDelegate> { UITextField *fields[4]; UISwitch *vpnSwitch; } @end
@implementation Settings
- (BOOL)prefersStatusBarHidden { return YES; }
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithWhite:0.95 alpha:1];
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    NSString *keys[4] = { @"host", @"port", @"key", @"vpnmac" }, *titles[4] = { @"Address (empty: find the Mac at home)", @"Port (empty: 8100)", @"Key (empty: the built-in one)", @"Mac's VPN IP (used with VPN on)" };
    NSString *hints[4] = { @I4_HOST, @I4_PORT, @"", vpnMacDefault(vpnProfileText()) };
    for (int i = 0; i < 4; i++) {
        UILabel *l = [[[UILabel alloc] initWithFrame:CGRectMake(16, 6 + 52 * i, 288, 16)] autorelease];
        l.text = titles[i]; l.font = [UIFont systemFontOfSize:13]; l.textColor = [UIColor darkGrayColor]; l.backgroundColor = [UIColor clearColor];
        UITextField *f = [[[UITextField alloc] initWithFrame:CGRectMake(16, 23 + 52 * i, 288, 31)] autorelease];
        f.borderStyle = UITextBorderStyleRoundedRect; f.autocapitalizationType = UITextAutocapitalizationTypeNone; f.autocorrectionType = UITextAutocorrectionTypeNo;
        f.keyboardType = i == 1 || i == 3 ? UIKeyboardTypeNumbersAndPunctuation : UIKeyboardTypeURL; f.returnKeyType = UIReturnKeyDone; f.delegate = self;
        f.placeholder = hints[i]; f.text = [d stringForKey:keys[i]]; f.secureTextEntry = i == 2; f.clearButtonMode = UITextFieldViewModeWhileEditing;
        fields[i] = f;
        [self.view addSubview:l]; [self.view addSubview:f];
    }
    UIButton *save = [UIButton buttonWithType:UIButtonTypeSystem], *cancel = [UIButton buttonWithType:UIButtonTypeSystem];
    save.frame = CGRectMake(210, 220, 94, 40); cancel.frame = CGRectMake(16, 220, 94, 40);
    UIButton *quit = [UIButton buttonWithType:UIButtonTypeSystem];
    quit.frame = CGRectMake(113, 220, 94, 40);
    [quit setTitle:@"Exit app" forState:UIControlStateNormal];
    quit.titleLabel.font = [UIFont systemFontOfSize:18];
    [quit setTitleColor:[UIColor redColor] forState:UIControlStateNormal];
    [quit addTarget:self action:@selector(quit) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:quit];
    [save setTitle:@"Save" forState:UIControlStateNormal]; [cancel setTitle:@"Cancel" forState:UIControlStateNormal];
    save.titleLabel.font = [UIFont boldSystemFontOfSize:18]; cancel.titleLabel.font = [UIFont systemFontOfSize:18];
    [save addTarget:self action:@selector(save) forControlEvents:UIControlEventTouchUpInside];
    [cancel addTarget:self action:@selector(cancel) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:save]; [self.view addSubview:cancel];
    UILabel *vpnLabel = [[[UILabel alloc] initWithFrame:CGRectMake(16, 272, 200, 30)] autorelease];
    vpnLabel.text = @"Connect through VPN"; vpnLabel.backgroundColor = [UIColor clearColor];
    [self.view addSubview:vpnLabel];
    vpnSwitch = [[[UISwitch alloc] initWithFrame:CGRectMake(253, 272, 0, 0)] autorelease];
    vpnSwitch.on = vpnOn() != 0; vpnSwitch.enabled = vpnProfileText() != nil;
    [self.view addSubview:vpnSwitch];
    UILabel *profile = [[[UILabel alloc] initWithFrame:CGRectMake(16, 306, 288, 80)] autorelease];
    profile.numberOfLines = 0; profile.font = [UIFont systemFontOfSize:13]; profile.textColor = [UIColor darkGrayColor]; profile.backgroundColor = [UIColor clearColor];
    NSString *conf = vpnProfileText();
    profile.text = !conf ? @"No VPN profile yet: put phone.conf on the Mac and connect the cable."
        : [NSString stringWithFormat:@"With VPN on, the app connects only to the Mac's VPN IP; the home address is ignored. Takes effect on Save.%@",
           wg_proxy_up() ? @" The tunnel is up." : @""];
    [self.view addSubview:profile];
    UIButton *wifi = [UIButton buttonWithType:UIButtonTypeSystem];
    wifi.frame = CGRectMake(16, 432, 140, 40);
    [wifi setTitle:@"Wi-Fi networks" forState:UIControlStateNormal];
    wifi.titleLabel.font = [UIFont systemFontOfSize:18];
    [wifi addTarget:self action:@selector(wifi) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:wifi];
    UIButton *video = [UIButton buttonWithType:UIButtonTypeSystem];
    video.frame = CGRectMake(164, 432, 140, 40);
    [video setTitle:@"Video settings" forState:UIControlStateNormal];
    video.titleLabel.font = [UIFont systemFontOfSize:18];
    [video addTarget:self action:@selector(video) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:video];
}
- (BOOL)textFieldShouldReturn:(UITextField *)f { [f resignFirstResponder]; return YES; }
- (void)cancel { [self dismissViewControllerAnimated:YES completion:nil]; }
- (void)video { [self.view endEditing:YES]; [self presentViewController:[[[VideoSettings alloc] init] autorelease] animated:YES completion:nil]; }
- (void)wifi { [self.view endEditing:YES]; [self presentViewController:wifiScreen() animated:YES completion:nil]; }
- (void)quit { leaveApp(); }
- (void)save {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    NSString *keys[4] = { @"host", @"port", @"key", @"vpnmac" };
    for (int i = 0; i < 4; i++) [d setObject:[fields[i].text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] ?: @"" forKey:keys[i]];
    if (vpnSwitch.enabled) [d setBool:vpnSwitch.on forKey:@"vpn"];
    [d synchronize];
    loadSettings();
    logf_("server set to %s port %s", cfgHost, cfgPort);
    pthread_mutex_lock(&sendLock); if (sock >= 0) shutdown(sock, SHUT_RDWR); pthread_mutex_unlock(&sendLock);   // connect afresh
    [self cancel];
}
@end
@interface Camera : NSObject <AVCaptureVideoDataOutputSampleBufferDelegate> @end
static AVCaptureSession *capture;
static int cameraOn;
static volatile int shooting;
@implementation Camera
- (void)captureOutput:(AVCaptureOutput *)o didOutputSampleBuffer:(CMSampleBufferRef)sample fromConnection:(AVCaptureConnection *)c {
    static double last; static int count;
    if (shooting) return;                          // a photo goes first
    double now = CFAbsoluteTimeGetCurrent();
    // At most 10 a second, and never more than half this phone's one core spent on the preview.
    static double spent;
    if (now - last < MAX(0.1, 2 * spent)) return;
    // A picture still on its way: drop this one before spending anything on it.
    pthread_mutex_lock(&sendLock);
    int waiting = 0; socklen_t size = sizeof waiting;
    if (sock >= 0) getsockopt(sock, SOL_SOCKET, SO_NWRITE, &waiting, &size);
    pthread_mutex_unlock(&sendLock);
    if (waiting > 4096) return;
    last = now;
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    CVImageBufferRef image = CMSampleBufferGetImageBuffer(sample);
    CVPixelBufferLockBaseAddress(image, kCVPixelBufferLock_ReadOnly);
    size_t w = CVPixelBufferGetWidth(image), h = CVPixelBufferGetHeight(image);
    // The session runs at the photo size all the time (see useCamera), so make the preview's size here:
    // each point is the mean of four, which is quick and not jagged.
    static uint32_t *small; static size_t column[800];
    size_t oh = MIN(h, (size_t)(usbActive ? 640 : 480)), ow = MIN(sizeof column / sizeof *column, w * oh / h);
    if (!small) small = malloc(800 * 800 * 4);
    if (ow * oh > 800 * 800) { ow = 360; oh = 480; }
    for (size_t x = 0; x < ow; x++) column[x] = MIN(x * w / ow, w - 2);
    const uint8_t *base = CVPixelBufferGetBaseAddress(image); size_t rowBytes = CVPixelBufferGetBytesPerRow(image);
    for (size_t y = 0; y < oh; y++) {
        const uint32_t *a = (const uint32_t *)(base + MIN(y * h / oh, h - 2) * rowBytes), *b = (const uint32_t *)((const uint8_t *)a + rowBytes);
        uint32_t *to = small + y * ow;
        for (size_t x = 0; x < ow; x++) {
            size_t k = column[x];
            to[x] = ((a[k] >> 2) & 0x3f3f3f3f) + ((a[k + 1] >> 2) & 0x3f3f3f3f) + ((b[k] >> 2) & 0x3f3f3f3f) + ((b[k + 1] >> 2) & 0x3f3f3f3f);
        }
    }
    CVPixelBufferUnlockBaseAddress(image, kCVPixelBufferLock_ReadOnly);
    CGColorSpaceRef rgb = CGColorSpaceCreateDeviceRGB();
    CGContextRef bitmap = CGBitmapContextCreate(small, ow, oh, 8, ow * 4, rgb, kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little);
    CGImageRef picture = bitmap ? CGBitmapContextCreateImage(bitmap) : NULL;
    NSData *jpeg = picture ? UIImageJPEGRepresentation([UIImage imageWithCGImage:picture], usbActive ? 0.55f : 0.45f) : nil;
    if (picture) CGImageRelease(picture);
    if (bitmap) CGContextRelease(bitmap);
    CGColorSpaceRelease(rgb);
    spent = CFAbsoluteTimeGetCurrent() - now;
    if (jpeg && !jpegMode) {
        NSString *line = [NSString stringWithFormat:@"j %@\n", [jpeg base64EncodedStringWithOptions:0]];
        sendLine([line UTF8String]);
        if (!(count++ % 100)) logf_("camera: picture %d, %lu x %lu, %lu bytes, %.0f ms to make", count, (unsigned long)ow, (unsigned long)oh, (unsigned long)jpeg.length, spent * 1000);
    }
    [pool release];
}
@end
// A full still for the virtual iPhone's shutter. The session always runs at the photo size:
// switching to it for each shot took seconds and started focusing anew, so photos came out blurred.
static AVCaptureStillImageOutput *stills;
static AVCaptureDevice *shootingDevice;
// In pieces, so that touches get through between them.
static void sendStill(NSData *full) {
    if (binaryStills) {
        for (NSUInteger at = 0; at < full.length; at += 16000) {
            NSUInteger n = MIN((NSUInteger)16000, full.length - at);
            char head[24]; int k = snprintf(head, sizeof head, "Q %lu\n", (unsigned long)n);
            pthread_mutex_lock(&sendLock);
            if (sock >= 0) { sendBytes(head, k); sendBytes((const char *)full.bytes + at, n); }
            pthread_mutex_unlock(&sendLock);
        }
    } else {
        NSString *text = [full base64EncodedStringWithOptions:0];
        for (NSUInteger at = 0; at < text.length; at += 24000) {
            NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
            sendLine([[NSString stringWithFormat:@"q %@\n", [text substringWithRange:NSMakeRange(at, MIN((NSUInteger)24000, text.length - at))]] UTF8String]);
            [pool release];
        }
    }
    sendLine("p\n");
}
static void shot(AVCaptureSession *session, double began, double ready, int flash) {
    AVCaptureConnection *c = [stills connectionWithMediaType:AVMediaTypeVideo];
    if (!c || capture != session) { shooting = 0; [session release]; return; }
    if (c.isVideoOrientationSupported) c.videoOrientation = AVCaptureVideoOrientationPortrait;
    [stills captureStillImageAsynchronouslyFromConnection:c completionHandler:^(CMSampleBufferRef sample, NSError *error) {
        double taken = CFAbsoluteTimeGetCurrent();
        NSData *full = sample ? [[AVCaptureStillImageOutput jpegStillImageNSDataRepresentation:sample] retain] : nil;
        [session release];
        if (!full || jpegMode) { [full release]; shooting = 0; logf_("camera still failed"); sendLine("l still: failed\n"); return; }
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{
            double fromHere = CFAbsoluteTimeGetCurrent();
            sendStill(full);                                  // and no preview pictures meanwhile
            char line[200]; snprintf(line, sizeof line, "l still: waited %.0f ms for focus, capture %.0f ms, send %.0f ms, %lu KB, flash %d, %s%s\n",
                (ready - began) * 1000, (taken - ready) * 1000, (CFAbsoluteTimeGetCurrent() - fromHere) * 1000, (unsigned long)full.length / 1024, flash, usbActive ? "USB" : "Wi-Fi", binaryStills ? "" : ", as text");
            sendLine(line); logf_("%s", line + 2);
            [full release];
            shooting = 0;
        });
    }];
}
// Focusing is always on; if it is just moving the lens, let it finish (a second at most).
static void whenSharp(AVCaptureSession *session, double began, int flash) {
    double waited = CFAbsoluteTimeGetCurrent() - began;
    if (capture == session && waited < 1.0 && shootingDevice.isAdjustingFocus)
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.03 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ whenSharp(session, began, flash); });
    else shot(session, began, CFAbsoluteTimeGetCurrent(), flash);
}
static void takeStill(int flash) {                   // main thread; flash 0 off, 1 on, 2 automatic
    if (!capture || !stills || shooting) return;
    shooting = 1;
    AVCaptureFlashMode wanted = flash == 1 ? AVCaptureFlashModeOn : flash == 2 ? AVCaptureFlashModeAuto : AVCaptureFlashModeOff;
    if (shootingDevice.hasFlash && [shootingDevice isFlashModeSupported:wanted] && [shootingDevice lockForConfiguration:NULL]) {
        shootingDevice.flashMode = wanted;
        [shootingDevice unlockForConfiguration];
    }
    whenSharp([capture retain], CFAbsoluteTimeGetCurrent(), flash);
}
static void useCamera(int which) {                   // main thread
    static dispatch_queue_t queue;
    static Camera *taker;
    if (which == cameraOn) return;
    cameraOn = which;
    if (!queue) {
        queue = dispatch_queue_create("i4.camera", NULL); taker = [[Camera alloc] init];
        dispatch_set_target_queue(queue, dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_LOW, 0));
    }
    if (capture) { [capture stopRunning]; [capture release]; capture = nil; }
    if (!which) { logf_("camera off"); return; }
    AVCaptureDevice *device = nil;
    for (AVCaptureDevice *d in [AVCaptureDevice devicesWithMediaType:AVMediaTypeVideo])
        if (d.position == (which == 2 ? AVCaptureDevicePositionFront : AVCaptureDevicePositionBack)) device = d;
    AVCaptureDeviceInput *input = device ? [AVCaptureDeviceInput deviceInputWithDevice:device error:NULL] : nil;
    shootingDevice = device; shooting = 0;
    if (!input) { logf_("camera: not available"); return; }
    capture = [[AVCaptureSession alloc] init];
    capture.sessionPreset = [capture canSetSessionPreset:AVCaptureSessionPresetPhoto] ? AVCaptureSessionPresetPhoto : AVCaptureSessionPreset640x480;
    capture.automaticallyConfiguresApplicationAudioSession = NO;      // sound and microphone are ours
    [capture addInput:input];
    AVCaptureVideoDataOutput *output = [[[AVCaptureVideoDataOutput alloc] init] autorelease];
    output.videoSettings = [NSDictionary dictionaryWithObject:[NSNumber numberWithUnsignedInt:kCVPixelFormatType_32BGRA] forKey:(id)kCVPixelBufferPixelFormatTypeKey];
    output.alwaysDiscardsLateVideoFrames = YES;
    [output setSampleBufferDelegate:taker queue:queue];
    [capture addOutput:output];
    // The virtual camera shows frames as they come: send them the way the phone is held upright.
    AVCaptureConnection *connection = [output connectionWithMediaType:AVMediaTypeVideo];
    if (connection.isVideoOrientationSupported) connection.videoOrientation = AVCaptureVideoOrientationPortrait;
    [stills release];
    stills = [[AVCaptureStillImageOutput alloc] init];
    @try { stills.outputSettings = @{ AVVideoCodecKey: AVVideoCodecJPEG, AVVideoQualityKey: @0.8 }; }      // the Mac makes it smaller anyway
    @catch (NSException *e) { stills.outputSettings = @{ AVVideoCodecKey: AVVideoCodecJPEG }; }
    if ([capture canAddOutput:stills]) [capture addOutput:stills];
    [capture startRunning];
    if ([device lockForConfiguration:NULL]) {
        if ([device isFocusModeSupported:AVCaptureFocusModeContinuousAutoFocus]) device.focusMode = AVCaptureFocusModeContinuousAutoFocus;
        if ([device isExposureModeSupported:AVCaptureExposureModeContinuousAutoExposure]) device.exposureMode = AVCaptureExposureModeContinuousAutoExposure;
        // No faster than the preview needs; slower is left to the dark.
        for (AVFrameRateRange *r in device.activeFormat.videoSupportedFrameRateRanges)
            if (r.minFrameRate <= 15 && r.maxFrameRate >= 15) { device.activeVideoMinFrameDuration = CMTimeMake(1, 15); break; }
        [device unlockForConfiguration];
    }
    logf_("camera on (%s)", which == 2 ? "front" : "back");
}
static void power(CFNotificationCenterRef center, void *observer, CFStringRef name, const void *object, CFDictionaryRef info) {
    sendLine(jpegMode ? "b power" : "b power\n");
}
static void alive(void) {
    static int token = -1;
    if (token < 0) notify_register_check("local.i4thin.alive", &token);
    notify_set_state(token, (uint64_t)time(NULL));
}
@interface Screen : UIViewController @end
@implementation Screen
- (BOOL)prefersStatusBarHidden { return YES; }
@end
static void showVideoSettings(void) { [(id)[[UIApplication sharedApplication] delegate] performSelector:NSSelectorFromString(@"videoSettings")]; }
@interface App : NSObject <UIApplicationDelegate, CLLocationManagerDelegate> { UIWindow *window; } @end
@implementation App
- (void)videoSettings { if (!window.rootViewController.presentedViewController) [window.rootViewController presentViewController:[[[VideoSettings alloc] init] autorelease] animated:YES completion:nil]; }
- (void)settings { if (!window.rootViewController.presentedViewController) [window.rootViewController presentViewController:[[[Settings alloc] init] autorelease] animated:YES completion:nil]; }
- (void)locationManager:(CLLocationManager *)m didUpdateHeading:(CLHeading *)h {
    if (h.headingAccuracy < 0) return;
    char line[64]; snprintf(line, sizeof line, "c %.1f %.1f %.0f%s", h.magneticHeading, h.trueHeading, h.headingAccuracy, jpegMode ? "" : "\n");
    sendLine(line);
}
// The virtual iPhone asks for the proximity sensor; iOS here then darkens the screen itself.
- (void)proximity:(NSNumber *)on {
    [[UIDevice currentDevice] setProximityMonitoringEnabled:[on boolValue]];
    logf_("proximity %s", [on boolValue] ? "on" : "off");
    if (![on boolValue]) sendLine(jpegMode ? "x 0" : "x 0\n");
}
- (void)nearby:(NSNotification *)n {
    sendLine([[UIDevice currentDevice] proximityState] ? (jpegMode ? "x 1" : "x 1\n") : (jpegMode ? "x 0" : "x 0\n"));
}
- (void)locationManager:(CLLocationManager *)m didUpdateLocations:(NSArray *)all {
    CLLocation *l = [all lastObject];
    if (l.horizontalAccuracy < 0) return;
    if (!fix) logf_("location: first fix, %.0f m", l.horizontalAccuracy);
    [fix release]; fix = [l retain];
    sendFix();
}
- (void)locationManager:(CLLocationManager *)m didFailWithError:(NSError *)e { logf_("location error %d", (int)e.code); }
- (void)turn {
    UIDeviceOrientation o = [[UIDevice currentDevice] orientation];
    int d = o == UIDeviceOrientationPortrait ? 0 : o == UIDeviceOrientationLandscapeRight ? 90     // Home button left
        : o == UIDeviceOrientationLandscapeLeft ? 270 : -1;                                        // flat or upside down: keep
    if (d >= 0 && d != turned) { turned = d; logf_("turned %d", d); sendTurn(); }
}
- (void)keepalive {
    static int beats;
    if (++beats % 10 == 0) sendWifi();              // again now and then, should the Mac have cleared it late
    static int beat = 0;
    alive();
    // The add-on needs to know: in Guided Access it reads the Home button another way.
    static int guided = -1;
    if (guided < 0) notify_register_check("local.i4thin.guided", &guided);
    notify_set_state(guided, UIAccessibilityIsGuidedAccessEnabled() ? 1 : 0);
    sendBattery(0);
    if (++beat % 5 == 0) sendLine(jpegMode ? "k" : "n\n");
}
- (BOOL)application:(UIApplication *)a didFinishLaunchingWithOptions:(NSDictionary *)o {
    void *vt = dlopen("/System/Library/PrivateFrameworks/VideoToolbox.framework/VideoToolbox", 2);
    if (!vt) vt = dlopen("/System/Library/Frameworks/VideoToolbox.framework/VideoToolbox", 2);
    vtCreate = dlsym(vt, "VTDecompressionSessionCreate");
    vtDecode = dlsym(vt, "VTDecompressionSessionDecodeFrame");
    vtInvalidate = dlsym(vt, "VTDecompressionSessionInvalidate");
    [[AVAudioSession sharedInstance] setCategory:AVAudioSessionCategoryPlayback error:NULL];
    [[AVAudioSession sharedInstance] setPreferredIOBufferDuration:0.005 error:NULL];
    [[AVAudioSession sharedInstance] setActive:YES error:NULL];
    CGRect full = [[UIScreen mainScreen] bounds];
    window = [[UIWindow alloc] initWithFrame:full];
    screenView = [[GLView alloc] initWithFrame:full];
    [screenView setContentScaleFactor:2];
    [screenView setMultipleTouchEnabled:YES];
    [[screenView layer] setOpaque:YES];
    CGRect middle = { { 0, 200 }, { 320, 80 } };
    status = [[UILabel alloc] initWithFrame:middle];
    [status setTextColor:[UIColor lightGrayColor]]; [status setBackgroundColor:[UIColor clearColor]];
    [status setTextAlignment:1]; [status setNumberOfLines:0];
    [status setText:vtCreate && vtDecode ? @"Looking for the Mac" : @"No video decoder"];
    [screenView addSubview:status];
    hint = [[UILabel alloc] initWithFrame:CGRectMake(0, 430, 320, 30)];
    [hint setTextColor:[UIColor grayColor]]; [hint setBackgroundColor:[UIColor clearColor]];
    [hint setTextAlignment:1]; [hint setFont:[UIFont systemFontOfSize:15]];
    [hint setText:@"Press \u2296 for menu"];
    [screenView addSubview:hint];
    directLayer = [[CALayer layer] retain];
    directLayer.frame = full; directLayer.opaque = YES; directLayer.hidden = YES; directLayer.contentsGravity = kCAGravityResize;
    directLayer.backgroundColor = [UIColor blackColor].CGColor;
    [screenView.layer insertSublayer:directLayer atIndex:0];
    [screenView addSubview:noWifiMark(status)];
    spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleWhiteLarge];
    spinner.center = CGPointMake(160, 180);
    spinner.hidesWhenStopped = YES;
    [screenView addSubview:spinner];
    if (vtCreate && vtDecode) [spinner startAnimating];
    loadSettings();
    setDirect([[NSUserDefaults standardUserDefaults] boolForKey:@"direct"]);
    heldMost = MIN(3, MAX(1, tuning(@"videoBuffer", 2)));
    UIViewController *root = [[Screen alloc] init];
    [root setView:screenView];
    [window setRootViewController:root];
    [window makeKeyAndVisible];
    [a setStatusBarHidden:YES withAnimation:UIStatusBarAnimationNone];
    [[UIApplication sharedApplication] setIdleTimerDisabled:YES];
    [NSTimer scheduledTimerWithTimeInterval:1 target:self selector:@selector(keepalive) userInfo:nil repeats:YES];
    alive();
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), NULL, pressed, CFSTR("local.i4thin.home"), NULL, 0);
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), NULL, pressed, CFSTR("local.i4thin.switcher"), NULL, 0);
    hiddenSlider = [[MPVolumeView alloc] initWithFrame:CGRectMake(-1000, -1000, 100, 20)];
    [screenView addSubview:hiddenSlider];
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), NULL, volume, CFSTR("local.i4thin.volup"), NULL, 0);
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), NULL, volume, CFSTR("local.i4thin.voldown"), NULL, 0);
    for (NSString *n in [NSArray arrayWithObjects:@"local.i4thin.volup.down", @"local.i4thin.volup.up", @"local.i4thin.voldown.down", @"local.i4thin.voldown.up", nil])
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), NULL, volume, (CFStringRef)n, NULL, 0);
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), NULL, ringerChanged, CFSTR("local.i4thin.ringer"), NULL, 0);
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), NULL, keyPassed, CFSTR("local.i4thin.key"), NULL, 0);
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), NULL, wifiChanged, CFSTR("local.i4thin.wifi"), NULL, 0);
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), NULL, power, CFSTR("local.i4thin.power"), NULL, 0);
    [[UIDevice currentDevice] beginGeneratingDeviceOrientationNotifications];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(turn) name:UIDeviceOrientationDidChangeNotification object:nil];
    [[UIDevice currentDevice] setBatteryMonitoringEnabled:YES];
    gps = [[CLLocationManager alloc] init];
    gps.delegate = self;
    gps.desiredAccuracy = kCLLocationAccuracyNearestTenMeters;
    gps.distanceFilter = 5;
    gps.pausesLocationUpdatesAutomatically = NO;
    [gps startUpdatingLocation];
    gps.headingFilter = 2;
    useSensors(sensorsUsed);
    startLight();
    ownAutoBrightness(1);
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(nearby:) name:UIDeviceProximityStateDidChangeNotification object:nil];
    if (vtCreate && vtDecode) [NSThread detachNewThreadSelector:@selector(run) toTarget:[[Net alloc] init] withObject:nil];
    return YES;
}
- (void)applicationWillResignActive:(UIApplication *)a {
    // No GL work may happen in the background.
    normalVolume();
    [gps stopUpdatingLocation];
    [motion stopDeviceMotionUpdates];
    [gps stopUpdatingHeading];
    useCamera(0);
    ownAutoBrightness(0);
    microphone(0);
    pthread_mutex_lock(&drawLock); paused = 1; if (gl) { [EAGLContext setCurrentContext:gl]; glFinish(); [EAGLContext setCurrentContext:nil]; } pthread_mutex_unlock(&drawLock);
    pthread_mutex_lock(&sendLock); if (sock >= 0) shutdown(sock, 2); pthread_mutex_unlock(&sendLock);
}
- (void)applicationDidBecomeActive:(UIApplication *)a { settingsUntil = CFAbsoluteTimeGetCurrent() + 5; [a setStatusBarHidden:YES withAnimation:UIStatusBarAnimationNone]; paused = 0; fullVolume(); [gps startUpdatingLocation]; useSensors(sensorsUsed); ownAutoBrightness(1); }
@end

int main(int argc, char **argv) {
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    int r = UIApplicationMain(argc, argv, nil, @"App");
    [pool release];
    return r;
}

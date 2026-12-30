// Bloodstream's macOS layer: screen capture, changed-tile JPEG encoding, input, clipboard.
//
// Threads:
//   caller   the Blood event loop. Nothing it calls here waits on capture or encoding.
//   ctlQ     starts, stops and supervises the capture stream.
//   sampleQ  receives frames and keeps only the newest one.
//   encQ     turns the newest frame into one message, when the event loop asked for one.
// A finished message is parked in gOut and announced with one byte on a pipe.
#import <ApplicationServices/ApplicationServices.h>
#import <Cocoa/Cocoa.h>
#import <CoreMedia/CoreMedia.h>
#import <ImageIO/ImageIO.h>
#import <IOKit/pwr_mgt/IOPMLib.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <VideoToolbox/VideoToolbox.h>
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <ifaddrs.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <os/lock.h>
#include <mach-o/dyld.h>
#include <signal.h>
#include <spawn.h>
#include <stdatomic.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <unistd.h>

// macOS sometimes hangs when capture is stopped and started in quick succession, so capture
// outlives a viewer by this many seconds and a reconnect finds it already running.
#define LINGER 60

enum { BLOCK = 64, MAX_RECT_ROWS = 4, MAX_RECTS = 400 };

typedef struct { uint16_t x, y, w, h; } Rect16;

static dispatch_queue_t ctlQ, sampleQ, encQ;
static int gWake[2] = {-1, -1};

// Guarded by gLock.
static os_unfair_lock gLock = OS_UNFAIR_LOCK_INIT;
static CVPixelBufferRef gLatest;
static BOOL gPending, gFull, gRefine;
static BOOL gVideo, gEncoding;  // gEncoding: a video frame is inside the encoder.
static uint32_t gKbps = 12000, gSerial;  // gSerial counts captured frames.
static uint32_t gQuality = 70, gEpoch;  // gEpoch changes with the viewer.
static NSMutableData *gOut;

// ctlQ only.
static SCStream *gStream;
static id gSink;
static BOOL gWanted, gStarting, gCursor;
static uint32_t gScale = 100, gGen;
static size_t gPixW, gPixH;
static CGDirectDisplayID gDisplay;
static CFAbsoluteTime gStartedAt, gRetryAt, gStopBy, gIdleAt;
static IOPMAssertionID gAwake;
static _Atomic(int) gCapturing;
static int gFailedStarts;

// encQ only.
static uint8_t *gPrev, *gBlockQ;
static size_t gPrevW, gPrevH;
static uint32_t gSeq;
static VTCompressionSessionRef gVT;
static size_t gVTW, gVTH;
static uint32_t gVTKbps, gVTSerial, gSettle;
static int64_t gVTTime;
static CFAbsoluteTime gFreshAt;

static void schedule_encode(void);
static void start_stream(void);

static void wake_loop(void) {
    char b = 1;
    (void)!write(gWake[1], &b, 1);
}

// ---------------------------------------------------------------- capture

@interface BloodstreamSink : NSObject <SCStreamOutput, SCStreamDelegate>
@property(nonatomic) uint32_t gen;
@end

@implementation BloodstreamSink
- (void)stream:(SCStream *)s didOutputSampleBuffer:(CMSampleBufferRef)sb ofType:(SCStreamOutputType)t {
    if (t != SCStreamOutputTypeScreen || !CMSampleBufferIsValid(sb)) return;
    NSArray *att = (__bridge NSArray *)CMSampleBufferGetSampleAttachmentsArray(sb, false);
    NSNumber *status = [att.firstObject objectForKey:SCStreamFrameInfoStatus];
    if (status == nil || status.integerValue != SCFrameStatusComplete) return;
    CVPixelBufferRef pb = CMSampleBufferGetImageBuffer(sb);
    if (!pb) return;
    CVPixelBufferRetain(pb);
    os_unfair_lock_lock(&gLock);
    CVPixelBufferRef old = gLatest;
    gLatest = pb;
    gSerial++;
    os_unfair_lock_unlock(&gLock);
    if (old) CVPixelBufferRelease(old);
    schedule_encode();
}
- (void)stream:(SCStream *)s didStopWithError:(NSError *)e {
    uint32_t gen = self.gen;
    dispatch_async(ctlQ, ^{
        if (gen != gGen) return;
        fprintf(stderr, "bloodstream: capture stopped: %s\n", e.localizedDescription.UTF8String);
        gStream = nil; gSink = nil; gStarting = NO; gCapturing = 0;
        gRetryAt = CFAbsoluteTimeGetCurrent() + 0.5;
        wake_loop();
    });
}
@end

static void drop_latest(void) {
    os_unfair_lock_lock(&gLock);
    CVPixelBufferRef old = gLatest;
    gLatest = NULL;
    os_unfair_lock_unlock(&gLock);
    if (old) CVPixelBufferRelease(old);
}

static void stop_stream(void) {
    gGen++;
    SCStream *s = gStream;
    gStream = nil; gSink = nil; gStarting = NO; gCapturing = 0;
    if (s) {
        gStopBy = CFAbsoluteTimeGetCurrent() + 3;  // Do not start again until stopped, or this long.
        uint32_t gen = gGen;
        [s stopCaptureWithCompletionHandler:^(NSError *e) {
            (void)e;
            dispatch_async(ctlQ, ^{
                if (gen != gGen) return;
                gStopBy = 0;
                start_stream();
            });
        }];
    }
    drop_latest();
}

static void display_pixels(CGDirectDisplayID d, size_t *w, size_t *h) {
    CGDisplayModeRef m = CGDisplayCopyDisplayMode(d);
    *w = m ? CGDisplayModeGetPixelWidth(m) : CGDisplayPixelsWide(d);
    *h = m ? CGDisplayModeGetPixelHeight(m) : CGDisplayPixelsHigh(d);
    if (m) CGDisplayModeRelease(m);
}

static SCStreamConfiguration *stream_config(void) {
    SCStreamConfiguration *cfg = [SCStreamConfiguration new];
    cfg.width = MAX((size_t)2, gPixW * gScale / 100) & ~(size_t)1;
    cfg.height = MAX((size_t)2, gPixH * gScale / 100) & ~(size_t)1;
    cfg.pixelFormat = kCVPixelFormatType_32BGRA;
    cfg.colorSpaceName = kCGColorSpaceSRGB;
    cfg.minimumFrameInterval = CMTimeMake(1, 60);
    cfg.queueDepth = 5;
    cfg.showsCursor = gCursor;
    cfg.scalesToFit = YES;
    return cfg;
}

// Changes size or cursor on the running stream.
static void apply_config(void) {
    uint32_t gen = gGen;
    [gStream updateConfiguration:stream_config() completionHandler:^(NSError *e) {
        if (!e) return;
        dispatch_async(ctlQ, ^{
            if (gen != gGen) return;
            fprintf(stderr, "bloodstream: capture settings refused, restarting: %s\n", e.localizedDescription.UTF8String);
            stop_stream();
        });
    }];
}

static void start_stream(void) {
    CFAbsoluteTime t = CFAbsoluteTimeGetCurrent();
    if (!gWanted || gStarting || gStream || t < gStopBy || t < gRetryAt) return;
    if (!CGPreflightScreenCaptureAccess()) { gRetryAt = CFAbsoluteTimeGetCurrent() + 1; return; }
    gStarting = YES;
    gStartedAt = CFAbsoluteTimeGetCurrent();
    uint32_t gen = ++gGen;
    [SCShareableContent getShareableContentWithCompletionHandler:^(SCShareableContent *c, NSError *e) {
        dispatch_async(ctlQ, ^{
            if (gen != gGen) return;
            CGDirectDisplayID want = CGMainDisplayID();
            SCDisplay *disp = nil;
            for (SCDisplay *d in c.displays) if (d.displayID == want) disp = d;
            if (!disp) disp = c.displays.firstObject;
            if (!disp) {
                fprintf(stderr, "bloodstream: no display: %s\n", e ? e.localizedDescription.UTF8String : "none attached");
                gStarting = NO; gRetryAt = CFAbsoluteTimeGetCurrent() + 1;
                return;
            }
            gDisplay = disp.displayID;
            display_pixels(gDisplay, &gPixW, &gPixH);
            SCStreamConfiguration *cfg = stream_config();
            uint32_t askedScale = gScale;
            BOOL askedCursor = gCursor;
            BloodstreamSink *sink = [BloodstreamSink new];
            sink.gen = gen;
            SCContentFilter *f = [[SCContentFilter alloc] initWithDisplay:disp excludingWindows:@[]];
            SCStream *s = [[SCStream alloc] initWithFilter:f configuration:cfg delegate:sink];
            NSError *err = nil;
            if (![s addStreamOutput:sink type:SCStreamOutputTypeScreen sampleHandlerQueue:sampleQ error:&err]) {
                gStarting = NO; gRetryAt = CFAbsoluteTimeGetCurrent() + 1;
                return;
            }
            gStream = s; gSink = sink;
            [s startCaptureWithCompletionHandler:^(NSError *se) {
                dispatch_async(ctlQ, ^{
                    if (gen != gGen) return;
                    gStarting = NO;
                    if (se) {
                        fprintf(stderr, "bloodstream: capture failed: %s\n", se.localizedDescription.UTF8String);
                        gStream = nil; gSink = nil;
                        gRetryAt = CFAbsoluteTimeGetCurrent() + 1;
                    } else {
                        gCapturing = 1;
                        if (gCursor != askedCursor || gScale != askedScale) apply_config();
                    }
                    wake_loop();
                });
            }];
        });
    }];
}

// A running process may never notice that a permission was just allowed; a fresh one does. So ask
// a child, and if it has more than we do, leave: launchd starts Bloodstream again and the viewer reconnects.
static int allowed_now(void) {
    return (CGPreflightScreenCaptureAccess() ? 1 : 0) | (AXIsProcessTrusted() ? 2 : 0);
}

static void check_newly_allowed(int have) {
    char path[4096];
    uint32_t n = sizeof path;
    if (_NSGetExecutablePath(path, &n) != 0) return;
    char *argv[] = {path, "allowed", NULL};
    extern char **environ;
    pid_t pid;
    if (posix_spawn(&pid, path, NULL, NULL, argv, environ) != 0) return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        int st = 0;
        while (waitpid(pid, &st, 0) < 0 && errno == EINTR) {}
        // The child exits with 16 + its permission bits.
        int got = WIFEXITED(st) ? WEXITSTATUS(st) : 0;
        if ((got & 16) && (got & 3 & ~have)) {
            fprintf(stderr, "bloodstream: a permission was allowed, restarting\n");
            exit(75);
        }
    });
}

// Once a second: restart capture that died, hung while starting, or whose display changed.
static void supervise(void) {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    static unsigned tick;
    if (++tick % 4 == 0) {
        int have = allowed_now();
        if (have != 3) check_newly_allowed(have);
    }
    if (!gWanted) {
        if ((gStream || gStarting) && now > gIdleAt + LINGER) stop_stream();
        return;
    }
    if (gStarting && now - gStartedAt > 5) {
        fprintf(stderr, "bloodstream: capture start timed out, retrying\n");
        gFailedStarts++;
        stop_stream();
    }
    if (gStream && !gStarting) {
        os_unfair_lock_lock(&gLock);
        BOOL picture = gLatest != NULL;
        os_unfair_lock_unlock(&gLock);
        if (picture) gFailedStarts = 0;
        else if (now - gStartedAt > 5) {
            fprintf(stderr, "bloodstream: capture started but sent no picture, retrying\n");
            gFailedStarts++;
            stop_stream();
            return;
        }
        size_t w, h;
        display_pixels(CGMainDisplayID(), &w, &h);
        if (CGMainDisplayID() != gDisplay || w != gPixW || h != gPixH) stop_stream();
    }
    if (gFailedStarts >= 3) {
        fprintf(stderr, "bloodstream: capture keeps failing, restarting\n");
        exit(75);
    }
    if (!gStream && !gStarting) start_stream();
}

// ---------------------------------------------------------------- encoding

static void put16(NSMutableData *d, uint16_t v) { [d appendBytes:&v length:2]; }
static void put32(NSMutableData *d, uint32_t v) { [d appendBytes:&v length:4]; }

static NSData *jpeg(const uint8_t *px, size_t stride, Rect16 r, uint32_t q, BOOL half) {
    static CGColorSpaceRef cs;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB); });
    CGDataProviderRef dp = CGDataProviderCreateWithData(NULL, px + r.y * stride + r.x * 4,
                                                       (r.h - 1) * stride + r.w * 4, NULL);
    CGImageRef img = CGImageCreate(r.w, r.h, 8, 32, stride, cs,
                                   (CGBitmapInfo)kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little,
                                   dp, NULL, false, kCGRenderingIntentDefault);
    CGDataProviderRelease(dp);
    if (!img) return nil;
    NSMutableData *out = [NSMutableData data];
    CGImageDestinationRef dst = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)out, CFSTR("public.jpeg"), 1, NULL);
    BOOL ok = NO;
    if (dst) {
        NSMutableDictionary *opt = [@{(__bridge id)kCGImageDestinationLossyCompressionQuality : @(q / 100.0)} mutableCopy];
        if (half) opt[(__bridge id)kCGImageDestinationImageMaxPixelSize] = @(MAX(1, MAX(r.w, r.h) / 2));
        CGImageDestinationAddImage(dst, img, (__bridge CFDictionaryRef)opt);
        ok = CGImageDestinationFinalize(dst);
        CFRelease(dst);
    }
    CGImageRelease(img);
    return ok ? out : nil;
}

static size_t collect_rects(const uint8_t *dirty, size_t cols, size_t rows, size_t W, size_t H, Rect16 *out) {
    size_t n = 0, open = 0;
    for (size_t r = 0; r < rows; r++) {
        size_t rowStart = n;
        for (size_t c = 0; c < cols;) {
            if (!dirty[r * cols + c]) { c++; continue; }
            size_t e = c + 1;
            while (e < cols && (dirty[r * cols + e] || (e + 1 < cols && dirty[r * cols + e + 1]))) e++;
            uint16_t x = c * BLOCK, w = MIN(e * BLOCK, W) - c * BLOCK;
            uint16_t y = r * BLOCK, h = MIN((r + 1) * BLOCK, H) - r * BLOCK;
            BOOL merged = NO;
            for (size_t k = open; k < rowStart; k++) {
                if (out[k].x == x && out[k].w == w && out[k].y + out[k].h == y && out[k].h < MAX_RECT_ROWS * BLOCK) {
                    out[k].h += h; merged = YES; break;
                }
            }
            if (!merged) {
                if (n == MAX_RECTS) return 0;
                out[n++] = (Rect16){x, y, w, h};
            }
            c = e;
        }
        if (rowStart > 64) open = rowStart - 64;
    }
    return n;
}

static void encode_video(void);

static void encode_now(void) {
    os_unfair_lock_lock(&gLock);
    if (gVideo) {
        os_unfair_lock_unlock(&gLock);
        encode_video();
        return;
    }
    BOOL go = gPending && gLatest && gOut == nil, full = gFull, refine = gRefine;
    uint32_t q = gQuality, epoch = gEpoch;
    CVPixelBufferRef pb = go ? CVPixelBufferRetain(gLatest) : NULL;
    os_unfair_lock_unlock(&gLock);
    if (!pb) return;

    CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
    const uint8_t *px = CVPixelBufferGetBaseAddress(pb);
    size_t W = CVPixelBufferGetWidth(pb), H = CVPixelBufferGetHeight(pb), stride = CVPixelBufferGetBytesPerRow(pb);
    size_t cols = (W + BLOCK - 1) / BLOCK, rows = (H + BLOCK - 1) / BLOCK;
    if (W != gPrevW || H != gPrevH || !gPrev) {
        free(gPrev); free(gBlockQ);
        gPrev = malloc(W * H * 4); gBlockQ = calloc(cols * rows, 1);
        gPrevW = W; gPrevH = H; full = YES;
    }
    uint8_t *dirty = calloc(cols * rows, 1);
    uint8_t *prev = gPrev, *blockQ = gBlockQ;
    __block _Atomic(int) changed = 0;
    if (px && prev && dirty) {
        dispatch_apply(rows, DISPATCH_APPLY_AUTO, ^(size_t r) {
            size_t y1 = MIN((r + 1) * BLOCK, H);
            for (size_t c = 0; c < cols; c++) {
                BOOL d = full;
                size_t off = c * BLOCK * 4, len = (MIN((c + 1) * BLOCK, W) - c * BLOCK) * 4;
                for (size_t y = r * BLOCK; !d && y < y1; y++) d = memcmp(px + y * stride + off, prev + y * W * 4 + off, len) != 0;
                if (d) { dirty[r * cols + c] = 1; changed = 1; }
            }
        });
        uint32_t useQ = q;
        if (!changed && refine) {
            useQ = 90;
            for (size_t i = 0; i < cols * rows; i++) if (blockQ[i] < 85) { dirty[i] = 1; changed = 1; }
        }
        // Much of the screen is moving on a link that cannot carry it sharp: halve the detail for
        // now. The low blockQ makes the next refine pass sharpen it.
        size_t moving = 0;
        for (size_t i = 0; i < cols * rows; i++) moving += dirty[i];
        BOOL half = useQ < 70 && moving * 100 > cols * rows * 15;
        if (changed) {
            Rect16 *rects = malloc(sizeof(Rect16) * MAX_RECTS);
            size_t n = collect_rects(dirty, cols, rows, W, H, rects);
            if (n == 0) {  // Too scattered: send whole bands instead.
                for (size_t y = 0; y < H; y += BLOCK * 2) rects[n++] = (Rect16){0, y, W, MIN((size_t)BLOCK * 2, H - y)};
            }
            void **parts = calloc(n, sizeof(void *));
            dispatch_apply(n, DISPATCH_APPLY_AUTO, ^(size_t i) {
                @autoreleasepool { parts[i] = (void *)CFBridgingRetain(jpeg(px, stride, rects[i], useQ, half)); }
            });
            NSMutableData *msg = [NSMutableData data];
            uint8_t head[2] = {1, full ? 1 : 0};
            [msg appendBytes:head length:2];
            put32(msg, ++gSeq);
            put16(msg, W); put16(msg, H);
            size_t good = 0;
            for (size_t i = 0; i < n; i++) good += parts[i] != NULL;
            put16(msg, good);
            for (size_t i = 0; i < n; i++) {
                if (!parts[i]) continue;  // Left out of prev, so it is still dirty next time.
                NSData *j = CFBridgingRelease(parts[i]);
                Rect16 r = rects[i];
                put16(msg, r.x); put16(msg, r.y); put16(msg, r.w); put16(msg, r.h);
                put32(msg, (uint32_t)j.length);
                [msg appendData:j];
                for (size_t y = r.y; y < (size_t)r.y + r.h; y++) memcpy(prev + y * W * 4 + r.x * 4, px + y * stride + r.x * 4, r.w * 4);
                for (size_t by = r.y / BLOCK; by * BLOCK < (size_t)r.y + r.h; by++)
                    for (size_t bx = r.x / BLOCK; bx * BLOCK < (size_t)r.x + r.w; bx++) blockQ[by * cols + bx] = half ? 20 : useQ;
            }
            free(parts); free(rects);
            os_unfair_lock_lock(&gLock);
            // A new viewer, or a request for a full picture, may have arrived while this was encoding.
            if (epoch == gEpoch) {
                gOut = msg; gPending = NO; gRefine = NO;
                if (full) gFull = NO;
            }
            BOOL stale = epoch != gEpoch;
            os_unfair_lock_unlock(&gLock);
            if (stale) schedule_encode(); else wake_loop();
        }
    }
    free(dirty);
    CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferRelease(pb);
}

// ---------------------------------------------------------------- video

// One H.264 frame, announced like a picture: [2][flags bit0 key][seq u32][W u16][H u16]
// [n u16][avcC, n bytes][the frame, length-prefixed NAL units]. avcC comes with key frames only.
static void video_done(void *u, void *epochp, OSStatus st, VTEncodeInfoFlags info, CMSampleBufferRef sb) {
    (void)u;
    uint32_t epoch = (uint32_t)(uintptr_t)epochp;
    @autoreleasepool {
        NSMutableData *msg = nil;
        BOOL key = NO;
        CMBlockBufferRef bb = st == noErr && sb && !(info & kVTEncodeInfo_FrameDropped) ? CMSampleBufferGetDataBuffer(sb) : NULL;
        if (bb) {
            NSArray *att = (__bridge NSArray *)CMSampleBufferGetSampleAttachmentsArray(sb, false);
            key = ![[att.firstObject objectForKey:(__bridge id)kCMSampleAttachmentKey_NotSync] boolValue];
            CMFormatDescriptionRef fd = CMSampleBufferGetFormatDescription(sb);
            CMVideoDimensions dim = CMVideoFormatDescriptionGetDimensions(fd);
            NSData *avcc = nil;
            if (key) {
                NSDictionary *atoms = (__bridge NSDictionary *)CMFormatDescriptionGetExtension(fd, kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms);
                avcc = atoms[@"avcC"];
            }
            size_t len = CMBlockBufferGetDataLength(bb);
            msg = [NSMutableData dataWithCapacity:len + 128];
            uint8_t head[2] = {2, key ? 1 : 0};
            [msg appendBytes:head length:2];
            put32(msg, 0);  // The sequence number goes in once the frame is accepted.
            put16(msg, dim.width); put16(msg, dim.height);
            put16(msg, avcc.length);
            if (avcc) [msg appendData:avcc];
            size_t at = msg.length;
            [msg increaseLengthBy:len];
            if (CMBlockBufferCopyDataBytes(bb, 0, len, (uint8_t *)msg.mutableBytes + at) != noErr) msg = nil;
        }
        os_unfair_lock_lock(&gLock);
        gEncoding = NO;
        if (msg && epoch == gEpoch) {
            uint32_t seq = ++gSeq;
            [msg replaceBytesInRange:NSMakeRange(2, 4) withBytes:&seq];
            gOut = msg; gPending = NO;
            if (key) gFull = NO;
        } else if (epoch == gEpoch) {
            gFull = YES;  // A lost frame breaks the ones after it: start over from a key frame.
        }
        os_unfair_lock_unlock(&gLock);
        if (msg) wake_loop();
        schedule_encode();
    }
}

static void close_video(void) {
    if (!gVT) return;
    VTCompressionSessionInvalidate(gVT);
    CFRelease(gVT);
    gVT = NULL;
}

static BOOL open_video(size_t W, size_t H) {
    close_video();
    // The low-latency rate control is made for this, but not every size is accepted.
    for (int low = 1; low >= 0 && !gVT; low--) {
        NSDictionary *spec = low ? @{(__bridge id)kVTVideoEncoderSpecification_EnableLowLatencyRateControl : @YES} : @{};
        OSStatus st = VTCompressionSessionCreate(NULL, (int32_t)W, (int32_t)H, kCMVideoCodecType_H264, (__bridge CFDictionaryRef)spec, NULL, NULL, video_done, NULL, &gVT);
        if (st != noErr) { fprintf(stderr, "bloodstream: video encoder (low latency %d): %d\n", low, (int)st); gVT = NULL; }
    }
    if (!gVT) return NO;
    VTSessionSetProperty(gVT, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue);
    VTSessionSetProperty(gVT, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse);
    VTSessionSetProperty(gVT, kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_High_AutoLevel);
    VTSessionSetProperty(gVT, kVTCompressionPropertyKey_ExpectedFrameRate, (__bridge CFTypeRef)@60);
    VTSessionSetProperty(gVT, kVTCompressionPropertyKey_MaxKeyFrameInterval, (__bridge CFTypeRef)@1000000);
    VTSessionSetProperty(gVT, kVTCompressionPropertyKey_ColorPrimaries, kCMFormatDescriptionColorPrimaries_ITU_R_709_2);
    VTSessionSetProperty(gVT, kVTCompressionPropertyKey_TransferFunction, kCMFormatDescriptionTransferFunction_ITU_R_709_2);
    VTSessionSetProperty(gVT, kVTCompressionPropertyKey_YCbCrMatrix, kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2);
    VTCompressionSessionPrepareToEncodeFrames(gVT);
    gVTW = W; gVTH = H; gVTKbps = 0;
    return YES;
}

enum { SETTLE = 12 };  // A picture that stopped changing is sent this many more times, to sharpen.

static void encode_video(void) {
    os_unfair_lock_lock(&gLock);
    BOOL full = gFull, fresh = gSerial != gVTSerial;
    BOOL go = gPending && gLatest && gOut == nil && !gEncoding && (full || fresh || gSettle < SETTLE);
    uint32_t kbps = gKbps, epoch = gEpoch, serial = gSerial;
    CVPixelBufferRef pb = go ? CVPixelBufferRetain(gLatest) : NULL;
    // While things move, the next real frame is moments away: do not spend the slot on a repeat.
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    BOOL wait = go && !full && !fresh && now - gFreshAt < 0.06;
    if (wait) go = NO;
    if (go) gEncoding = YES;
    os_unfair_lock_unlock(&gLock);
    if (wait) {
        if (pb) CVPixelBufferRelease(pb);
        static BOOL waiting;
        if (!waiting) {
            waiting = YES;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 60 * NSEC_PER_MSEC), encQ, ^{ waiting = NO; schedule_encode(); });
        }
        return;
    }
    if (fresh && go) gFreshAt = now;
    if (!pb) return;
    size_t W = CVPixelBufferGetWidth(pb), H = CVPixelBufferGetHeight(pb);
    BOOL ok = YES;
    if (!gVT || W != gVTW || H != gVTH) ok = open_video(W, H);
    if (ok) {
        if (kbps != gVTKbps) {
            VTSessionSetProperty(gVT, kVTCompressionPropertyKey_AverageBitRate, (__bridge CFTypeRef)@((int64_t)kbps * 1000));
            gVTKbps = kbps;
        }
        gSettle = fresh || full ? 0 : gSettle + 1;
        gVTSerial = serial;
        NSDictionary *opt = full ? @{(__bridge id)kVTEncodeFrameOptionKey_ForceKeyFrame : @YES} : nil;
        OSStatus st = VTCompressionSessionEncodeFrame(gVT, pb, CMTimeMake(gVTTime++, 60), kCMTimeInvalid, (__bridge CFDictionaryRef)opt, (void *)(uintptr_t)epoch, NULL);
        if (st != noErr) { fprintf(stderr, "bloodstream: video frame refused: %d\n", (int)st); close_video(); ok = NO; }
    }
    if (!ok) {
        os_unfair_lock_lock(&gLock);
        gEncoding = NO; gFull = YES;
        os_unfair_lock_unlock(&gLock);
    }
    CVPixelBufferRelease(pb);
}

static void schedule_encode(void) {
    static _Atomic(int) queued;
    if (atomic_exchange(&queued, 1)) return;
    dispatch_async(encQ, ^{
        atomic_store(&queued, 0);
        @autoreleasepool { encode_now(); }
    });
}

// ---------------------------------------------------------------- called from Blood

int32_t bloodstream_init(void) {
    signal(SIGPIPE, SIG_IGN);
    if (pipe(gWake) != 0) return -1;
    for (int i = 0; i < 2; i++) {
        fcntl(gWake[i], F_SETFL, fcntl(gWake[i], F_GETFL) | O_NONBLOCK);
        fcntl(gWake[i], F_SETFD, FD_CLOEXEC);
    }
    dispatch_queue_attr_t hi = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
    ctlQ = dispatch_queue_create("bloodstream.control", hi);
    sampleQ = dispatch_queue_create("bloodstream.sample", hi);
    encQ = dispatch_queue_create("bloodstream.encode", hi);
    static dispatch_source_t timer;
    timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, ctlQ);
    dispatch_source_set_timer(timer, DISPATCH_TIME_NOW, NSEC_PER_SEC, NSEC_PER_SEC / 10);
    dispatch_source_set_event_handler(timer, ^{ @autoreleasepool { supervise(); } });
    dispatch_resume(timer);
    return gWake[0];
}

void bloodstream_drain_wake(void) {
    char b[64];
    while (read(gWake[0], b, sizeof b) > 0) {}
}

void bloodstream_capture(int32_t on, int32_t cursor, uint32_t scale) {
    dispatch_async(ctlQ, ^{
        uint32_t s = MIN(MAX(scale, 25u), 100u);
        BOOL same = gCursor == (cursor != 0) && gScale == s;
        gWanted = on != 0;
        if (gWanted) { gCursor = cursor != 0; gScale = s; }
        if (!gWanted) {
            gIdleAt = CFAbsoluteTimeGetCurrent();
            if (gAwake) { IOPMAssertionRelease(gAwake); gAwake = 0; }
            return;
        }
        if (!gAwake) {
            IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep, kIOPMAssertionLevelOn, CFSTR("Bloodstream viewer connected"), &gAwake);
            IOPMAssertionID wake = 0;
            IOPMAssertionDeclareUserActivity(CFSTR("Bloodstream viewer connected"), kIOPMUserActiveLocal, &wake);
        }
        if (!same && gCapturing) apply_config();
        start_stream();
    });
}

void bloodstream_request(uint32_t quality, int32_t full, int32_t refine) {
    os_unfair_lock_lock(&gLock);
    gPending = YES;
    gQuality = MIN(MAX(quality, 10u), 95u);
    gFull = gFull || full; gRefine = refine != 0;
    os_unfair_lock_unlock(&gLock);
    schedule_encode();
}

// Chooses video or pictures for the current viewer, and the video's bit rate.
void bloodstream_video(int32_t on, uint32_t kbps) {
    os_unfair_lock_lock(&gLock);
    gVideo = on != 0;
    gKbps = MIN(MAX(kbps, 500u), 80000u);
    os_unfair_lock_unlock(&gLock);
}

// Forgets a request and any parked message, for when the viewer changes.
void bloodstream_reset(void) {
    os_unfair_lock_lock(&gLock);
    gPending = NO; gFull = NO; gRefine = NO; gOut = nil;
    gEpoch++;
    os_unfair_lock_unlock(&gLock);
}

uint32_t bloodstream_pending_len(void) {
    os_unfair_lock_lock(&gLock);
    uint32_t n = (uint32_t)gOut.length;
    os_unfair_lock_unlock(&gLock);
    return n;
}

uint32_t bloodstream_take(uint8_t *out, size_t cap) {
    os_unfair_lock_lock(&gLock);
    NSMutableData *m = gOut;
    if (m && m.length <= cap) gOut = nil; else m = nil;
    os_unfair_lock_unlock(&gLock);
    if (!m) return 0;
    memcpy(out, m.bytes, m.length);
    return (uint32_t)m.length;
}

// 1 screen recording allowed, 2 accessibility allowed, 4 capturing now.
uint32_t bloodstream_status(void) {
    return (uint32_t)allowed_now() | (gCapturing ? 4 : 0);
}

void bloodstream_ask_permissions(void) {
    if (!CGPreflightScreenCaptureAccess()) CGRequestScreenCaptureAccess();
    if (!AXIsProcessTrusted()) AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)@{(__bridge id)kAXTrustedCheckOptionPrompt : @YES});
}

// ---------------------------------------------------------------- input

static CGPoint gAt;
static int32_t gHeld;  // Buttons down, one bit each.
static bool gKeys[128];

static CGEventSourceRef source(void) {
    static CGEventSourceRef s;
    if (!s) { s = CGEventSourceCreate(kCGEventSourceStateHIDSystemState); CGEventSourceSetLocalEventsSuppressionInterval(s, 0); }
    return s;
}

static CGEventFlags flags_of(uint32_t m) {
    return ((m & 1) ? kCGEventFlagMaskShift : 0) | ((m & 2) ? kCGEventFlagMaskControl : 0) |
           ((m & 4) ? kCGEventFlagMaskAlternate : 0) | ((m & 8) ? kCGEventFlagMaskCommand : 0);
}

static CGPoint to_point(uint32_t x, uint32_t y) {
    CGRect b = CGDisplayBounds(CGMainDisplayID());
    return CGPointMake(b.origin.x + MIN(x, 65535u) / 65535.0 * (b.size.width - 1),
                       b.origin.y + MIN(y, 65535u) / 65535.0 * (b.size.height - 1));
}

void bloodstream_move(uint32_t x, uint32_t y, uint32_t mods) {
    CGPoint p = to_point(x, y);
    CGEventType t = (gHeld & 1) ? kCGEventLeftMouseDragged : (gHeld & 2) ? kCGEventRightMouseDragged : (gHeld & 4) ? kCGEventOtherMouseDragged : kCGEventMouseMoved;
    CGMouseButton b = (gHeld & 1) ? kCGMouseButtonLeft : (gHeld & 2) ? kCGMouseButtonRight : (gHeld & 4) ? kCGMouseButtonCenter : kCGMouseButtonLeft;
    CGEventRef e = CGEventCreateMouseEvent(source(), t, p, b);
    if (!e) return;
    CGEventSetIntegerValueField(e, kCGMouseEventDeltaX, (int64_t)(p.x - gAt.x));
    CGEventSetIntegerValueField(e, kCGMouseEventDeltaY, (int64_t)(p.y - gAt.y));
    CGEventSetFlags(e, flags_of(mods));
    CGEventPost(kCGHIDEventTap, e);
    CFRelease(e);
    gAt = p;
}

static void button(uint32_t b, bool down, uint32_t clicks, uint32_t mods) {
    static const CGEventType D[3] = {kCGEventLeftMouseDown, kCGEventRightMouseDown, kCGEventOtherMouseDown};
    static const CGEventType U[3] = {kCGEventLeftMouseUp, kCGEventRightMouseUp, kCGEventOtherMouseUp};
    static const CGMouseButton B[3] = {kCGMouseButtonLeft, kCGMouseButtonRight, kCGMouseButtonCenter};
    if (b > 2) return;
    if (down) gHeld |= 1 << b;
    else if (!(gHeld & (1 << b))) return;
    else gHeld &= ~(1 << b);
    CGEventRef e = CGEventCreateMouseEvent(source(), down ? D[b] : U[b], gAt, B[b]);
    if (!e) return;
    CGEventSetIntegerValueField(e, kCGMouseEventClickState, MIN(MAX(clicks, 1u), 3u));
    CGEventSetFlags(e, flags_of(mods));
    CGEventPost(kCGHIDEventTap, e);
    CFRelease(e);
}

void bloodstream_button(uint32_t b, int32_t down, uint32_t clicks, uint32_t mods) { button(b, down != 0, clicks, mods); }

void bloodstream_scroll(int32_t dx, int32_t dy, uint32_t mods) {
    CGEventRef e = CGEventCreateScrollWheelEvent(source(), kCGScrollEventUnitPixel, 2, dy, dx);
    if (!e) return;
    CGEventSetFlags(e, flags_of(mods));
    CGEventPost(kCGHIDEventTap, e);
    CFRelease(e);
}

void bloodstream_key(uint32_t code, int32_t down, uint32_t mods) {
    if (code > 127 || (!down && !gKeys[code])) return;
    CGEventRef e = CGEventCreateKeyboardEvent(source(), (CGKeyCode)code, down != 0);
    if (!e) return;
    CGEventFlags f = flags_of(mods);
    if (code >= 123 && code <= 126) f |= kCGEventFlagMaskNumericPad | kCGEventFlagMaskSecondaryFn;
    if (down && gKeys[code]) CGEventSetIntegerValueField(e, kCGKeyboardEventAutorepeat, 1);
    CGEventSetFlags(e, f);
    CGEventPost(kCGHIDEventTap, e);
    CFRelease(e);
    gKeys[code] = down != 0;
}

void bloodstream_text(const uint8_t *s, size_t n) {
    @autoreleasepool {
        NSString *t = [[NSString alloc] initWithBytes:s length:n encoding:NSUTF8StringEncoding];
        for (NSUInteger i = 0; i < t.length;) {
            NSRange r = [t rangeOfComposedCharacterSequencesForRange:NSMakeRange(i, MIN((NSUInteger)16, t.length - i))];
            UniChar u[64];
            NSUInteger len = MIN(r.length, (NSUInteger)64);
            [t getCharacters:u range:NSMakeRange(r.location, len)];
            for (int down = 1; down >= 0; down--) {
                CGEventRef e = CGEventCreateKeyboardEvent(source(), 0, down);
                if (!e) continue;
                CGEventSetFlags(e, 0);
                CGEventKeyboardSetUnicodeString(e, len, u);
                CGEventPost(kCGHIDEventTap, e);
                CFRelease(e);
            }
            i = r.location + r.length;
        }
    }
}

// Lets go of everything, so a dropped connection never leaves a key or button stuck.
void bloodstream_release_all(void) {
    for (uint32_t k = 0; k < 128; k++) if (gKeys[k]) bloodstream_key(k, 0, 0);
    for (uint32_t b = 0; b < 3; b++) if (gHeld & (1 << b)) button(b, false, 1, 0);
}

// ---------------------------------------------------------------- clipboard

static NSInteger gClipSeen = -1;

void bloodstream_clip_mark(void) { @autoreleasepool { gClipSeen = NSPasteboard.generalPasteboard.changeCount; } }

void bloodstream_clip_set(const uint8_t *s, size_t n) {
    @autoreleasepool {
        NSString *t = [[NSString alloc] initWithBytes:s length:n encoding:NSUTF8StringEncoding];
        if (!t) return;
        NSPasteboard *pb = NSPasteboard.generalPasteboard;
        [pb clearContents];
        [pb setString:t forType:NSPasteboardTypeString];
        gClipSeen = pb.changeCount;
    }
}

// New clipboard text since the last call; 0 when nothing new. Password-manager entries are skipped.
uint32_t bloodstream_clip_take(uint8_t *out, size_t cap) {
    @autoreleasepool {
        NSPasteboard *pb = NSPasteboard.generalPasteboard;
        if (pb.changeCount == gClipSeen) return 0;
        gClipSeen = pb.changeCount;
        for (NSString *t in pb.types)
            if ([t isEqualToString:@"org.nspasteboard.ConcealedType"] || [t isEqualToString:@"org.nspasteboard.TransientType"]) return 0;
        NSData *d = [[pb stringForType:NSPasteboardTypeString] dataUsingEncoding:NSUTF8StringEncoding];
        if (!d.length || d.length > cap) return 0;
        memcpy(out, d.bytes, d.length);
        return (uint32_t)d.length;
    }
}

// ---------------------------------------------------------------- sockets

void bloodstream_tune_socket(int32_t fd) {
    int one = 1, idle = 5, snd = 512 * 1024, low = 64 * 1024;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
    setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &one, sizeof one);
    setsockopt(fd, IPPROTO_TCP, TCP_KEEPALIVE, &idle, sizeof idle);
    setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &snd, sizeof snd);
    setsockopt(fd, IPPROTO_TCP, TCP_NOTSENT_LOWAT, &low, sizeof low);
}

static bool local_v4(uint32_t a) {
    return (a >> 24) == 127 || (a >> 24) == 10 || (a >> 20) == 0xAC1 || (a >> 16) == 0xC0A8 || (a >> 16) == 0xA9FE;
}

// An identifier for the peer's address, or 0 when it is not on this machine's own network.
uint64_t bloodstream_local_peer(int32_t fd) {
    struct sockaddr_storage ss;
    socklen_t n = sizeof ss;
    if (getpeername(fd, (struct sockaddr *)&ss, &n) != 0) return 0;
    if (ss.ss_family == AF_INET) {
        uint32_t a = ntohl(((struct sockaddr_in *)&ss)->sin_addr.s_addr);
        return local_v4(a) ? (1ull << 32 | a) : 0;
    }
    if (ss.ss_family != AF_INET6) return 0;
    struct in6_addr a = ((struct sockaddr_in6 *)&ss)->sin6_addr;
    if (IN6_IS_ADDR_V4MAPPED(&a)) {
        uint32_t v = ntohl(*(uint32_t *)&a.s6_addr[12]);
        return local_v4(v) ? (1ull << 32 | v) : 0;
    }
    uint64_t hi, lo;
    memcpy(&hi, a.s6_addr, 8); memcpy(&lo, a.s6_addr + 8, 8);
    bool ok = IN6_IS_ADDR_LOOPBACK(&a) || IN6_IS_ADDR_LINKLOCAL(&a) || (a.s6_addr[0] & 0xfe) == 0xfc;
    struct ifaddrs *list = NULL;
    if (!ok && getifaddrs(&list) == 0) {  // A global address counts when it shares our Wi-Fi's /64.
        for (struct ifaddrs *i = list; i && !ok; i = i->ifa_next) {
            if (!i->ifa_addr || i->ifa_addr->sa_family != AF_INET6 || strncmp(i->ifa_name, "en", 2) != 0) continue;
            ok = memcmp(&((struct sockaddr_in6 *)i->ifa_addr)->sin6_addr, &a, 8) == 0;
        }
        freeifaddrs(list);
    }
    uint64_t id = (hi * 0x9E3779B97F4A7C15ull) ^ lo;
    return ok ? (id | 1ull << 63) : 0;
}

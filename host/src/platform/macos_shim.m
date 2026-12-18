// macOS adapter: CGVirtualDisplay (private API) + ScreenCaptureKit + VideoToolbox + CGEvent.
// Exports a C ABI for Rust (src/platform/macos.rs).
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <CoreAudio/CoreAudio.h>
#include <dns_sd.h>
#import <CoreAudio/AudioHardwareTapping.h>
#import <CoreAudio/CATapDescription.h>
#import <VideoToolbox/VideoToolbox.h>
#include <mach/mach_time.h>
#include <stdatomic.h>
#include <pthread.h>

typedef void (*ipd_config_cb)(void *ctx, const uint8_t *sps, size_t sps_len, const uint8_t *pps, size_t pps_len);
// ltr: the encoder's long-term reference token of this frame (-1: not one); recovery: encoded after a
// refresh request and refers only to an acknowledged long-term reference
typedef void (*ipd_frame_cb)(void *ctx, const uint8_t *data, size_t len, uint64_t capture_us, int keyframe, int64_t ltr, int recovery);
// the top bit of the source refcon (capture time, µs) marks a frame encoded with ForceLTRRefresh
#define IPD_REFRESH_BIT (1ULL << 63)

// ---------- time ----------
static uint64_t machToUs(uint64_t t) {
    static mach_timebase_info_data_t tb;
    if (tb.denom == 0) mach_timebase_info(&tb);
    return t * tb.numer / tb.denom / 1000;
}
uint64_t ipd_mac_now_us(void) { return machToUs(mach_absolute_time()); }

void ipd_mac_run_main_loop(void) { CFRunLoopRun(); }

// ---------- CGVirtualDisplay (private CoreGraphics classes) ----------
// Classes are looked up via NSClassFromString; the interfaces are declared only for the signatures.
@interface CGVirtualDisplayDescriptor : NSObject
- (void)setDispatchQueue:(dispatch_queue_t)q;
- (void)setQueue:(dispatch_queue_t)q;
@property (strong, nonatomic) NSString *name;
@property (nonatomic) unsigned int maxPixelsWide;
@property (nonatomic) unsigned int maxPixelsHigh;
@property (nonatomic) CGSize sizeInMillimeters;
@property (nonatomic) unsigned int productID;
@property (nonatomic) unsigned int vendorID;
@property (nonatomic) unsigned int serialNum;
@end
@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(unsigned int)w height:(unsigned int)h refreshRate:(double)r;
@end
@interface CGVirtualDisplaySettings : NSObject
@property (strong, nonatomic) NSArray *modes;
@property (nonatomic) unsigned int hiDPI;
@end
@interface CGVirtualDisplay : NSObject
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)d;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)s;
@property (readonly, nonatomic) unsigned int displayID;
@end

static id gVirtualDisplay; // keep a reference, otherwise the display disappears

static BOOL selectMode(uint32_t did, uint32_t w, uint32_t h, BOOL hidpi, NSMutableString *log) {
    NSDictionary *opts = @{(__bridge NSString *)kCGDisplayShowDuplicateLowResolutionModes: @YES};
    NSArray *modes = CFBridgingRelease(CGDisplayCopyAllDisplayModes(did, (__bridge CFDictionaryRef)opts));
    size_t wantPx = hidpi ? w * 2 : w;
    for (id m in modes) {
        CGDisplayModeRef mode = (__bridge CGDisplayModeRef)m;
        if (CGDisplayModeGetWidth(mode) == w && CGDisplayModeGetHeight(mode) == h && CGDisplayModeGetPixelWidth(mode) == wantPx) {
            CGDisplayConfigRef cfg;
            if (CGBeginDisplayConfiguration(&cfg) != kCGErrorSuccess) return NO;
            CGConfigureDisplayWithDisplayMode(cfg, did, mode, NULL);
            // Permanently: macOS remembers the mode for this display (by vendor/product/serial) and does not
            // revert it to the old "2048×1536 without HiDPI" a few seconds after it appears.
            return CGCompleteDisplayConfiguration(cfg, kCGConfigurePermanently) == kCGErrorSuccess;
        }
    }
    [log appendFormat:@"mode %ux%u%s not found among %lu; ", w, h, hidpi ? " HiDPI" : "", (unsigned long)modes.count];
    return NO;
}

// ---- mode watchdog: if the system resets HiDPI, put it back ----
static uint32_t gWatchDid, gWantW, gWantH;
static BOOL gWantHiDPI;
static CFAbsoluteTime gLastFix;
static dispatch_source_t gModeTimer; // keep the fallback timer alive

static BOOL modeIsWanted(uint32_t did) {
    CGDisplayModeRef m = CGDisplayCopyDisplayMode(did);
    if (!m) return YES;
    BOOL ok = CGDisplayModeGetWidth(m) == gWantW && CGDisplayModeGetHeight(m) == gWantH &&
              CGDisplayModeGetPixelWidth(m) == (gWantHiDPI ? gWantW * 2 : gWantW);
    CGDisplayModeRelease(m);
    return ok;
}

static CFAbsoluteTime gWrongSince; // when the display was first seen in a wrong mode (0 = it is fine)

static void checkMode(void) {
    if (!gWatchDid || modeIsWanted(gWatchDid)) { gWrongSince = 0; return; }
    CGRect b = CGDisplayBounds(gWatchDid);
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    // A display that reports a tiny size is in the middle of a reconfiguration. Reconfiguring it then
    // crashed WindowServer once (assert creating a menu-bar surface, 2026-12-12): leave it alone.
    if (b.size.width < 64 || b.size.height < 64) { gWrongSince = 0; return; }
    // only act on a wrong mode that has lasted: transient states during reconfiguration pass by themselves
    if (!gWrongSince) { gWrongSince = now; return; }
    if (now - gWrongSince < 2) return;
    if (now - gLastFix < 5) return; // do not fight the system in a loop
    gLastFix = now;
    gWrongSince = 0;
    fprintf(stderr, "display mode was reset by the system (%.0fx%.0f) — restoring %ux%u%s\n",
            b.size.width, b.size.height, gWantW, gWantH, gWantHiDPI ? " HiDPI" : "");
    NSMutableString *log = [NSMutableString string];
    if (!selectMode(gWatchDid, gWantW, gWantH, gWantHiDPI, log)) fprintf(stderr, "failed: %s\n", log.UTF8String);
}

static void reconfigured(CGDirectDisplayID d, CGDisplayChangeSummaryFlags f, void *u) {
    if (d != gWatchDid || (f & kCGDisplayBeginConfigurationFlag)) return;
    // let the system finish its reconfiguration, then check
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{ checkMode(); });
}

uint32_t ipd_mac_display_create(uint32_t w, uint32_t h, int hidpi, uint32_t refresh, char *info, size_t infoLen) {
    @autoreleasepool {
        NSMutableString *log = [NSMutableString string];
        Class DescC = NSClassFromString(@"CGVirtualDisplayDescriptor");
        Class DispC = NSClassFromString(@"CGVirtualDisplay");
        Class SetC = NSClassFromString(@"CGVirtualDisplaySettings");
        Class ModeC = NSClassFromString(@"CGVirtualDisplayMode");
        if (!DescC || !DispC || !SetC || !ModeC) {
            snprintf(info, infoLen, "CGVirtualDisplay is not available on this macOS version");
            return 0;
        }
        CGVirtualDisplayDescriptor *desc = [[DescC alloc] init];
        if ([desc respondsToSelector:@selector(setDispatchQueue:)]) [desc setDispatchQueue:dispatch_get_main_queue()];
        else [desc setQueue:dispatch_get_main_queue()];
        desc.name = @"iPad Display";
        desc.maxPixelsWide = w * 2;
        desc.maxPixelsHigh = h * 2;
        desc.sizeInMillimeters = CGSizeMake(197, 148); // 9.7" 4:3
        desc.vendorID = 0x1D9A;
        desc.productID = 0x1A04;
        desc.serialNum = 0x0001;

        uint64_t t0 = ipd_mac_now_us();
        CGVirtualDisplay *disp = [[DispC alloc] initWithDescriptor:desc];
        if (!disp) { snprintf(info, infoLen, "initWithDescriptor returned nil"); return 0; }
        uint64_t t1 = ipd_mac_now_us();

        CGVirtualDisplaySettings *s = [[SetC alloc] init];
        s.hiDPI = hidpi ? 1 : 0;
        NSMutableArray *modes = [NSMutableArray array];
        if (hidpi) [modes addObject:[[ModeC alloc] initWithWidth:w * 2 height:h * 2 refreshRate:refresh]];
        [modes addObject:[[ModeC alloc] initWithWidth:w height:h refreshRate:refresh]];
        s.modes = modes;
        if (![disp applySettings:s]) { snprintf(info, infoLen, "applySettings failed"); return 0; }
        gVirtualDisplay = disp;
        uint32_t did = disp.displayID;
        uint64_t t2 = ipd_mac_now_us();

        // The display appears asynchronously. macOS usually restores the HiDPI mode it remembers for this
        // display by itself; configuring the mode can block for 10 s, so only do it when needed.
        gWantW = w; gWantH = h; gWantHiDPI = hidpi != 0;
        BOOL ok = NO;
        int stable = 0; // the remembered mode must hold for 300 ms: right after creation it can flicker
        for (int i = 0; i < 56 && stable < 6; i++) { // up to 2.8 s (the mode shows up at ~1.5 s)
            CGDisplayModeRef m = CGDisplayCopyDisplayMode(did);
            BOOL right = m && CGDisplayModeGetWidth(m) == w && CGDisplayModeGetHeight(m) == h &&
                         CGDisplayModeGetPixelWidth(m) == (hidpi ? w * 2 : w);
            if (m) CGDisplayModeRelease(m);
            stable = right ? stable + 1 : 0;
            usleep(50 * 1000);
        }
        ok = stable >= 6;
        [log appendString:ok ? @"remembered mode; " : @"mode set; "];
        for (int i = 0; i < 30 && !ok; i++) {
            ok = selectMode(did, w, h, hidpi, i == 29 ? log : nil);
            if (!ok) usleep(100 * 1000);
        }
        uint64_t t3 = ipd_mac_now_us();
        // The mode switch also lands asynchronously (the display may briefly report 1x1):
        // do not hand the display to capture until the wanted mode is really in effect.
        for (int i = 0; ok && i < 20 && !modeIsWanted(did); i++) {
            if (i == 10) selectMode(did, w, h, hidpi, nil); // nudge once more halfway
            usleep(100 * 1000);
        }
        uint64_t t4 = ipd_mac_now_us();
        [log appendFormat:@"[create %llu ms, settings %llu ms, mode %llu ms, settle %llu ms] ",
            (t1 - t0) / 1000, (t2 - t1) / 1000, (t3 - t2) / 1000, (t4 - t3) / 1000];
        gWatchDid = did;
        CGDisplayRegisterReconfigurationCallback(reconfigured, NULL);
        // fallback in case a revert arrives without a notification
        dispatch_source_t t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        dispatch_source_set_timer(t, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), NSEC_PER_SEC, NSEC_PER_SEC / 4);
        dispatch_source_set_event_handler(t, ^{ checkMode(); });
        dispatch_resume(t);
        gModeTimer = t;
        CGDisplayModeRef cur = CGDisplayCopyDisplayMode(did);
        if (cur) {
            [log appendFormat:@"%zux%zu pt, %zux%zu px", CGDisplayModeGetWidth(cur), CGDisplayModeGetHeight(cur),
                CGDisplayModeGetPixelWidth(cur), CGDisplayModeGetPixelHeight(cur)];
            CGDisplayModeRelease(cur);
        }
        snprintf(info, infoLen, "%s", log.UTF8String);
        return did;
    }
}

// Removes the virtual display: windows on it move back to the other screens.
void ipd_mac_display_destroy(void) {
    dispatch_block_t work = ^{
        CGDisplayRemoveReconfigurationCallback(reconfigured, NULL);
        if (gModeTimer) { dispatch_source_cancel(gModeTimer); gModeTimer = nil; }
        gWatchDid = 0;
        gVirtualDisplay = nil;
    };
    if ([NSThread isMainThread]) work();
    else dispatch_sync(dispatch_get_main_queue(), work);
}

// ---------- capture + encoding ----------
static atomic_int gInputSinceFrame;
// Where the virtual display really is, refreshed from ScreenCaptureKit: CGDisplayBounds in a long-running
// process can keep a stale arrangement (seen after closing and opening the lid), which sent touches to
// the wrong screen.
static pthread_mutex_t gFrameLock = PTHREAD_MUTEX_INITIALIZER;
static uint32_t gFrameDisplay;
static CGRect gFrame; // defined below with the input code: pointer events since the last frame
@interface IPDStream : NSObject <SCStreamOutput, SCStreamDelegate> {
@public
    SCStream *_stream;
    VTCompressionSessionRef _enc;
    dispatch_queue_t _q;
    dispatch_source_t _timer;
    ipd_config_cb _cfgcb;
    ipd_frame_cb _framecb;
    void *_ctx;
    atomic_bool _forceKey;
    atomic_bool _forceRefresh;     // a frame was lost: next frame refers to an acknowledged LTR
    BOOL _ltr;                     // the encoder makes long-term references
    NSMutableArray *_ltrAcks;      // @synchronized: tokens of LTR frames the client showed
    atomic_bool _stopped;
    CVPixelBufferRef _lastPb;
    uint64_t _lastFrameUs;
    int _refreshes;
    uint32_t _displayID;           // for restarting capture
    SCStreamConfiguration *_cfg;
    // _q only: one restart at a time (the watchdog and didStopWithError both start one); a newer one
    // makes the steps of an older one stop
    BOOL _restarting;
    uint64_t _restartGen;
    atomic_bool _dead;             // capture could not be started again: the pipeline is not reused
    // diagnostics (capture queue only), reported when frames stop
    uint32_t _cbComplete, _cbIdle, _cbOther, _lastOtherStatus;
    atomic_int _encInFlight;
    uint32_t _encErrors;
    uint64_t _diagSince;
    uint64_t _lastCompleteUs, _lastRestartUs, _lastFrameQueryUs;
}
@end

static void encoderOutput(void *refcon, void *srcRefcon, OSStatus st, VTEncodeInfoFlags flags, CMSampleBufferRef sb) {
    IPDStream *s = (__bridge IPDStream *)refcon;
    atomic_fetch_sub(&s->_encInFlight, 1);
    if (st != noErr && s->_encErrors++ < 5) fprintf(stderr, "encoder: output error %d\n", (int)st);
    if (st != noErr || !sb || atomic_load(&s->_stopped)) return;
    uint64_t ref = (uint64_t)(uintptr_t)srcRefcon;
    uint64_t cap = ref & ~IPD_REFRESH_BIT;

    BOOL key = YES;
    int64_t ltr = -1;
    CFArrayRef att = CMSampleBufferGetSampleAttachmentsArray(sb, false);
    if (att && CFArrayGetCount(att) > 0) {
        CFDictionaryRef d = CFArrayGetValueAtIndex(att, 0);
        CFBooleanRef notSync;
        if (CFDictionaryGetValueIfPresent(d, kCMSampleAttachmentKey_NotSync, (const void **)&notSync) && CFBooleanGetValue(notSync)) key = NO;
        CFNumberRef tok = CFDictionaryGetValue(d, kVTSampleAttachmentKey_RequireLTRAcknowledgementToken);
        if (tok) CFNumberGetValue(tok, kCFNumberSInt64Type, &ltr);
    }
    int recovery = (ref & IPD_REFRESH_BIT) && !key; // without an acknowledged LTR the encoder makes an IDR
    if (key) {
        CMFormatDescriptionRef fd = CMSampleBufferGetFormatDescription(sb);
        const uint8_t *sps, *pps;
        size_t spsLen, ppsLen, count;
        int nalHdr;
        if (CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fd, 0, &sps, &spsLen, &count, &nalHdr) == noErr &&
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fd, 1, &pps, &ppsLen, NULL, NULL) == noErr) {
            // with every keyframe: a client that joined a running pipeline needs them too
            s->_cfgcb(s->_ctx, sps, spsLen, pps, ppsLen);
        }
    }

    CMBlockBufferRef bb = CMSampleBufferGetDataBuffer(sb);
    size_t total = CMBlockBufferGetDataLength(bb);
    char *ptr = NULL;
    size_t atOffset = 0;
    if (CMBlockBufferGetDataPointer(bb, 0, &atOffset, NULL, &ptr) == noErr && atOffset == total) {
        s->_framecb(s->_ctx, (const uint8_t *)ptr, total, cap, key, ltr, recovery);
    } else {
        uint8_t *tmp = malloc(total);
        if (tmp && CMBlockBufferCopyDataBytes(bb, 0, total, tmp) == noErr) s->_framecb(s->_ctx, tmp, total, cap, key, ltr, recovery);
        free(tmp);
    }
}

@implementation IPDStream

- (void)encode:(CVPixelBufferRef)pb captureUs:(uint64_t)cap {
    NSMutableDictionary *props = [NSMutableDictionary dictionary];
    uint64_t ref = cap;
    if (atomic_exchange(&_forceKey, false)) {
        props[(__bridge NSString *)kVTEncodeFrameOptionKey_ForceKeyFrame] = @YES;
        atomic_store(&_forceRefresh, false); // a keyframe repairs everything
    } else if (atomic_exchange(&_forceRefresh, false) && _ltr) {
        props[(__bridge NSString *)kVTEncodeFrameOptionKey_ForceLTRRefresh] = @YES;
        ref |= IPD_REFRESH_BIT;
    }
    if (_ltr) {
        @synchronized (_ltrAcks) {
            if (_ltrAcks.count) {
                props[(__bridge NSString *)kVTEncodeFrameOptionKey_AcknowledgedLTRTokens] = [_ltrAcks copy];
                [_ltrAcks removeAllObjects];
            }
        }
    }
    CMTime pts = CMClockGetTime(CMClockGetHostTimeClock());
    atomic_fetch_add(&_encInFlight, 1);
    OSStatus st = VTCompressionSessionEncodeFrame(_enc, pb, pts, kCMTimeInvalid, props.count ? (__bridge CFDictionaryRef)props : NULL, (void *)(uintptr_t)ref, NULL);
    if (st != noErr) {
        atomic_fetch_sub(&_encInFlight, 1);
        if (_encErrors++ < 5) fprintf(stderr, "encoder: EncodeFrame failed (%d)\n", (int)st);
    }
}

- (void)stream:(SCStream *)stream didOutputSampleBuffer:(CMSampleBufferRef)sb ofType:(SCStreamOutputType)type {
    if (type != SCStreamOutputTypeScreen || atomic_load(&_stopped)) return;
    CFArrayRef att = CMSampleBufferGetSampleAttachmentsArray(sb, false);
    if (!att || CFArrayGetCount(att) == 0) return;
    NSDictionary *info = (__bridge NSDictionary *)CFArrayGetValueAtIndex(att, 0);
    NSNumber *status = info[SCStreamFrameInfoStatus];
    // Idle = the screen did not change: send nothing, the client keeps the last frame.
    if (!status || status.integerValue != SCFrameStatusComplete) {
        if (status && status.integerValue == SCFrameStatusIdle) _cbIdle++;
        else { _cbOther++; _lastOtherStatus = (uint32_t)status.integerValue; }
        return;
    }
    _cbComplete++;
    atomic_store(&gInputSinceFrame, 0);
    _lastCompleteUs = ipd_mac_now_us();
    CVPixelBufferRef pb = CMSampleBufferGetImageBuffer(sb);
    if (!pb) return;
    NSNumber *dt = info[SCStreamFrameInfoDisplayTime];
    uint64_t cap = dt ? machToUs(dt.unsignedLongLongValue) : ipd_mac_now_us();

    CVPixelBufferRetain(pb);
    if (_lastPb) CVPixelBufferRelease(_lastPb);
    _lastPb = pb;
    _lastFrameUs = ipd_mac_now_us();
    _refreshes = 0;
    [self encode:pb captureUs:cap];
}

// Runs every 50 ms on _q: after motion stops it re-sends a couple of frames of the same image
// (the encoder refines quality) and serves a deferred keyframe request.
- (void)tick {
    if (atomic_load(&_stopped)) return;
    uint64_t t = ipd_mac_now_us();
    if (!_diagSince) _diagSince = t;
    if (t - _diagSince >= 3000000) { // every 3 s: if no complete frame came, say what did
        if (_cbComplete == 0 && atomic_load(&gInputSinceFrame) > 0) // only when the user is moving the cursor
            fprintf(stderr, "capture: no new frames for 3 s (idle %u, other %u [status %u], encoder in flight %d, errors %u)\n",
                    _cbIdle, _cbOther, _lastOtherStatus, atomic_load(&_encInFlight), _encErrors);
        _cbComplete = _cbIdle = _cbOther = 0;
        _diagSince = t;
    }
    if (t - _lastFrameQueryUs > 1000000) { // where is the display now?
        _lastFrameQueryUs = t;
        uint32_t did = _displayID;
        [SCShareableContent getShareableContentWithCompletionHandler:^(SCShareableContent *c, NSError *e) {
            for (SCDisplay *d in c.displays) {
                if (d.displayID != did || d.frame.size.width < 64) continue; // mid-reconfiguration
                pthread_mutex_lock(&gFrameLock);
                BOOL moved = gFrameDisplay == did && !CGRectEqualToRect(gFrame, d.frame);
                gFrameDisplay = did;
                gFrame = d.frame;
                pthread_mutex_unlock(&gFrameLock);
                if (moved) fprintf(stderr, "display moved to %.0f,%.0f %.0fx%.0f\n", d.frame.origin.x, d.frame.origin.y, d.frame.size.width, d.frame.size.height);
            }
        }];
    }
    // watchdog: the user is moving the cursor on this display, yet capture reports "no change" for 2 s
    // — ScreenCaptureKit has silently stalled; restart it (at most every 5 s)
    if (_lastCompleteUs && t - _lastCompleteUs > 2000000 && atomic_load(&gInputSinceFrame) > 10 && t - _lastRestartUs > 5000000) {
        _lastRestartUs = t;
        fprintf(stderr, "capture: input but no frames for 2 s (idle %u, other %u) — restarting capture\n", _cbIdle, _cbOther);
        atomic_store(&gInputSinceFrame, 0);
        [self beginRestart];
    }
    if (!_lastPb) return;
    uint64_t now = ipd_mac_now_us(), idle = now - _lastFrameUs;
    BOOL force = (atomic_load(&_forceKey) || atomic_load(&_forceRefresh)) && idle > 50000; // a static screen sends no frame that would carry it
    if (force || (idle > 120000 && _refreshes < 2)) {
        _refreshes++;
        _lastFrameUs = now;
        [self encode:_lastPb captureUs:now];
    }
}

- (void)stream:(SCStream *)stream didStopWithError:(NSError *)error {
    fprintf(stderr, "ScreenCaptureKit stopped the stream: %s\n", error.localizedDescription.UTF8String);
    if (atomic_load(&_stopped)) return;
    // e.g. the display was briefly reconfigured: capture it again, the encoder keeps running
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC), _q, ^{
        if (stream == self->_stream) [self beginRestart]; // not for one a restart already replaced
    });
}

// On _q. Stops the current capture and starts a new one, unless a restart is already under way.
- (void)beginRestart {
    if (_restarting || atomic_load(&_stopped)) return;
    _restarting = YES;
    uint64_t gen = ++_restartGen;
    SCStream *old = _stream;
    _stream = nil;
    [old stopCaptureWithCompletionHandler:^(NSError *e) {}];
    [self restartCapture:10 failures:0 gen:gen];
}

// While the Mac's screens sleep (idle dimming, lock) ScreenCaptureKit does not list the virtual display:
// keep waiting for it — quickly at first, then once a second — instead of giving up and leaving a frozen
// picture after the screens wake. A capture that will not start is tried again once a second; after
// kRestartFailures of those the stream counts as dead and the next session builds a new pipeline.
static const int kRestartFailures = 30;

- (void)restartCapture:(int)attempts failures:(int)failures gen:(uint64_t)gen {
    [SCShareableContent getShareableContentWithCompletionHandler:^(SCShareableContent *c, NSError *e) {
        SCDisplay *target = nil;
        for (SCDisplay *d in c.displays) if (d.displayID == self->_displayID) target = d;
        dispatch_async(self->_q, ^{
            if (atomic_load(&self->_stopped) || gen != self->_restartGen) return;
            if (!target) {
                if (attempts == 1) fprintf(stderr, "capture: the virtual display is gone (screens asleep?) — waiting for it\n");
                int64_t delay = attempts > 1 ? 300 : 1000;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delay * NSEC_PER_MSEC), self->_q, ^{
                    [self restartCapture:attempts > 1 ? attempts - 1 : 1 failures:failures gen:gen];
                });
                return;
            }
            SCContentFilter *filter = [[SCContentFilter alloc] initWithDisplay:target excludingWindows:@[]];
            SCStream *st = [[SCStream alloc] initWithFilter:filter configuration:self->_cfg delegate:self];
            NSError *addErr = nil;
            if (![st addStreamOutput:self type:SCStreamOutputTypeScreen sampleHandlerQueue:self->_q error:&addErr]) {
                [self restartFailed:addErr.localizedDescription attempts:attempts failures:failures gen:gen];
                return;
            }
            self->_stream = st;
            [st startCaptureWithCompletionHandler:^(NSError *e3) {
                dispatch_async(self->_q, ^{
                    if (gen != self->_restartGen) return;
                    if (atomic_load(&self->_stopped)) { // stopped meanwhile: ipd_mac_stream_stop saw no stream
                        [st stopCaptureWithCompletionHandler:^(NSError *x) {}];
                        return;
                    }
                    if (e3) {
                        if (self->_stream == st) self->_stream = nil;
                        [self restartFailed:e3.localizedDescription attempts:attempts failures:failures gen:gen];
                        return;
                    }
                    fprintf(stderr, "capture restarted\n");
                    self->_restarting = NO;
                    atomic_store(&self->_forceKey, true); // the client needs a fresh keyframe
                });
            }];
        });
    }];
}

- (void)restartFailed:(NSString *)why attempts:(int)attempts failures:(int)failures gen:(uint64_t)gen {
    fprintf(stderr, "capture restart: %s\n", why.UTF8String);
    if (failures + 1 >= kRestartFailures) {
        fprintf(stderr, "capture: could not be restarted, giving up\n");
        atomic_store(&_dead, true);
        _restarting = NO;
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), _q, ^{
        [self restartCapture:attempts failures:failures + 1 gen:gen];
    });
}
@end

static BOOL setProp(VTCompressionSessionRef s, CFStringRef key, CFTypeRef value) {
    OSStatus st = VTSessionSetProperty(s, key, value);
    if (st != noErr) fprintf(stderr, "VideoToolbox: property %s rejected (%d)\n", [(__bridge NSString *)key UTF8String], (int)st);
    return st == noErr;
}

void *ipd_mac_stream_start(uint32_t displayID, uint32_t w, uint32_t h, uint32_t fps, uint32_t kbps,
                           ipd_config_cb cfgcb, ipd_frame_cb framecb, void *ctx, char *err, size_t errLen) {
    @autoreleasepool {
        IPDStream *s = [IPDStream new];
        s->_cfgcb = cfgcb;
        s->_framecb = framecb;
        s->_ctx = ctx;
        s->_q = dispatch_queue_create("ipd.capture", DISPATCH_QUEUE_SERIAL);
        dispatch_set_target_queue(s->_q, dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0));

        // --- encoder ---
        NSDictionary *spec = @{(__bridge NSString *)kVTVideoEncoderSpecification_EnableLowLatencyRateControl: @YES};
        OSStatus st = VTCompressionSessionCreate(NULL, w, h, kCMVideoCodecType_H264, (__bridge CFDictionaryRef)spec,
                                                 NULL, NULL, encoderOutput, (__bridge void *)s, &s->_enc);
        BOOL lowLatency = st == noErr;
        if (!lowLatency) {
            st = VTCompressionSessionCreate(NULL, w, h, kCMVideoCodecType_H264, NULL, NULL, NULL, encoderOutput, (__bridge void *)s, &s->_enc);
        }
        if (st != noErr) { snprintf(err, errLen, "VTCompressionSessionCreate: %d", (int)st); return NULL; }
        VTCompressionSessionRef e = s->_enc;
        setProp(e, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue);
        setProp(e, kVTCompressionPropertyKey_ProfileLevel,
                lowLatency ? kVTProfileLevel_H264_ConstrainedHigh_AutoLevel : kVTProfileLevel_H264_High_AutoLevel);
        setProp(e, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse);
        setProp(e, kVTCompressionPropertyKey_MaxKeyFrameInterval, (__bridge CFTypeRef)@(fps * 60));
        setProp(e, kVTCompressionPropertyKey_ExpectedFrameRate, (__bridge CFTypeRef)@(fps));
        setProp(e, kVTCompressionPropertyKey_AverageBitRate, (__bridge CFTypeRef)@(kbps * 1000));
        setProp(e, kVTCompressionPropertyKey_DataRateLimits, (__bridge CFTypeRef)@[@(kbps * 1000 / 8 * 3 / 2), @1]);
        if (!lowLatency) setProp(e, kVTCompressionPropertyKey_MaxFrameDelayCount, (__bridge CFTypeRef)@0);
        // long-term references: after a loss the next frame refers to one the client has shown instead of
        // being a keyframe (host/macos/ltr-check.sh shows it on this encoder)
        s->_ltrAcks = [NSMutableArray array];
        if (@available(macOS 12.0, *)) s->_ltr = lowLatency && VTSessionSetProperty(e, kVTCompressionPropertyKey_EnableLTR, kCFBooleanTrue) == noErr;
        VTCompressionSessionPrepareToEncodeFrames(e);
        fprintf(stderr, "encoder: H.264 %ux%u, %s%s\n", w, h, lowLatency ? "low-latency rate control" : "normal rate control (low-latency unavailable)",
                s->_ltr ? ", long-term references" : "");

        // --- capture ---
        __block SCDisplay *target = nil;
        __block NSError *scErr = nil;
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        for (int i = 0; i < 25 && !target; i++) {
            [SCShareableContent getShareableContentWithCompletionHandler:^(SCShareableContent *c, NSError *e2) {
                for (SCDisplay *d in c.displays) if (d.displayID == displayID) target = d;
                scErr = e2;
                dispatch_semaphore_signal(sem);
            }];
            dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
            if (scErr) break;
            if (!target) usleep(100 * 1000);
        }
        if (!target) {
            snprintf(err, errLen, "%s", scErr ? [NSString stringWithFormat:@"ScreenCaptureKit: %@ (Screen Recording permission required)", scErr.localizedDescription].UTF8String
                                              : "the virtual display is not visible to ScreenCaptureKit");
            VTCompressionSessionInvalidate(e); CFRelease(e);
            return NULL;
        }

        SCContentFilter *filter = [[SCContentFilter alloc] initWithDisplay:target excludingWindows:@[]];
        SCStreamConfiguration *cfg = [SCStreamConfiguration new];
        cfg.width = w;
        cfg.height = h;
        cfg.minimumFrameInterval = CMTimeMake(1, (int32_t)fps);
        cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange; // NV12 — the encoder's native format
        cfg.queueDepth = 5;
        cfg.showsCursor = YES;
        s->_cfg = cfg;
        s->_displayID = displayID;
        s->_stream = [[SCStream alloc] initWithFilter:filter configuration:cfg delegate:s];
        NSError *addErr = nil;
        if (![s->_stream addStreamOutput:s type:SCStreamOutputTypeScreen sampleHandlerQueue:s->_q error:&addErr]) {
            snprintf(err, errLen, "addStreamOutput: %s", addErr.localizedDescription.UTF8String);
            VTCompressionSessionInvalidate(e); CFRelease(e);
            return NULL;
        }
        __block NSError *startErr = nil;
        [s->_stream startCaptureWithCompletionHandler:^(NSError *e3) { startErr = e3; dispatch_semaphore_signal(sem); }];
        dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
        if (startErr) {
            snprintf(err, errLen, "startCapture: %s", startErr.localizedDescription.UTF8String);
            VTCompressionSessionInvalidate(e); CFRelease(e);
            return NULL;
        }

        s->_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, s->_q);
        dispatch_source_set_timer(s->_timer, dispatch_time(DISPATCH_TIME_NOW, 0), 50 * NSEC_PER_MSEC, 5 * NSEC_PER_MSEC);
        __weak IPDStream *weak = s;
        dispatch_source_set_event_handler(s->_timer, ^{ [weak tick]; });
        dispatch_resume(s->_timer);
        return (void *)CFBridgingRetain(s);
    }
}

// Changes the encoder's target bitrate on the fly (adaptive bitrate for Wi-Fi).
void ipd_mac_stream_set_bitrate(void *h, uint32_t kbps) {
    IPDStream *s = (__bridge IPDStream *)h;
    dispatch_async(s->_q, ^{
        if (atomic_load(&s->_stopped) || !s->_enc) return;
        setProp(s->_enc, kVTCompressionPropertyKey_AverageBitRate, (__bridge CFTypeRef)@(kbps * 1000));
        setProp(s->_enc, kVTCompressionPropertyKey_DataRateLimits, (__bridge CFTypeRef)@[@(kbps * 1000 / 8 * 3 / 2), @1]);
    });
}

void ipd_mac_stream_request_keyframe(void *h) {
    IPDStream *s = (__bridge IPDStream *)h;
    atomic_store(&s->_forceKey, true);
}

// A frame was lost: the next one refers to an acknowledged long-term reference (a keyframe if there is
// none yet). Returns 0 when the encoder has no long-term references (a keyframe is requested instead).
int ipd_mac_stream_request_recovery(void *h) {
    IPDStream *s = (__bridge IPDStream *)h;
    if (!s->_ltr) { atomic_store(&s->_forceKey, true); return 0; }
    atomic_store(&s->_forceRefresh, true);
    return 1;
}

// The client showed the frame that carried this long-term reference token.
void ipd_mac_stream_ack_ltr(void *h, int64_t token) {
    IPDStream *s = (__bridge IPDStream *)h;
    if (!s->_ltr) return;
    @synchronized (s->_ltrAcks) {
        if (s->_ltrAcks.count < 16) [s->_ltrAcks addObject:@(token)];
    }
}

int ipd_mac_stream_alive(void *h) {
    IPDStream *s = (__bridge IPDStream *)h;
    return !atomic_load(&s->_dead);
}

void ipd_mac_stream_stop(void *h) {
    @autoreleasepool {
        IPDStream *s = CFBridgingRelease(h);
        atomic_store(&s->_stopped, true);
        dispatch_source_cancel(s->_timer);
        __block SCStream *stream = nil;
        dispatch_sync(s->_q, ^{ stream = s->_stream; s->_stream = nil; }); // _stream belongs to _q (restarts)
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        if (stream) [stream stopCaptureWithCompletionHandler:^(NSError *e) { dispatch_semaphore_signal(sem); }];
        else dispatch_semaphore_signal(sem);
        dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC));
        dispatch_sync(s->_q, ^{}); // wait for capture handlers to finish
        VTCompressionSessionCompleteFrames(s->_enc, kCMTimeInvalid);
        VTCompressionSessionInvalidate(s->_enc);
        CFRelease(s->_enc);
        if (s->_lastPb) CVPixelBufferRelease(s->_lastPb);
        s->_lastPb = NULL;
    }
}

// ---------- input: mouse events from the client ----------
// The session calls these one at a time (under its input lock: moves and presses come over both UDP and
// TCP, on two threads), so state lives in plain statics.
static int s_buttons;                 // bitmask of held buttons (1 << button)
// gInputSinceFrame (declared above): pointer events since the last captured frame
static int s_lastButton = -1;
static CFAbsoluteTime s_lastDownTime;
static CGPoint s_lastDownPoint;
static int64_t s_clickCount;
static double s_scrollRemX, s_scrollRemY;

static CGRect ipd_display_frame(uint32_t displayID) {
    pthread_mutex_lock(&gFrameLock);
    BOOL fresh = gFrameDisplay == displayID && gFrame.size.width > 0;
    CGRect f = gFrame;
    pthread_mutex_unlock(&gFrameLock);
    return fresh ? f : CGDisplayBounds(displayID);
}

static CGPoint ipd_point(uint32_t displayID, double x, double y) {
    CGRect b = ipd_display_frame(displayID);
    x = fmin(fmax(x, 0), 1); y = fmin(fmax(y, 0), 1);
    return CGPointMake(b.origin.x + fmin(x * b.size.width, b.size.width - 1),
                       b.origin.y + fmin(y * b.size.height, b.size.height - 1));
}

static CGMouseButton ipd_cg_button(int button) {
    return button == 1 ? kCGMouseButtonRight : button == 2 ? kCGMouseButtonCenter : kCGMouseButtonLeft;
}

// Event source without suppression: otherwise macOS mutes input for ~0.25 s after a cursor warp.
static CGEventSourceRef ipd_source(void) {
    static CGEventSourceRef src;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        src = CGEventSourceCreate(kCGEventSourceStateHIDSystemState);
        if (src) CGEventSourceSetLocalEventsSuppressionInterval(src, 0);
    });
    return src;
}

static void ipd_post_mouse(CGEventType t, CGPoint p, int button, int64_t clicks) {
    // Warp the cursor to the finger explicitly: an event with a location is not enough,
    // otherwise the click may land where the cursor used to be.
    CGWarpMouseCursorPosition(p);
    CGEventRef e = CGEventCreateMouseEvent(ipd_source(), t, p, ipd_cg_button(button));
    if (!e) return;
    CGEventSetFlags(e, 0); // a click is a plain click, whatever modifier state the source holds
    if (clicks > 0) CGEventSetIntegerValueField(e, kCGMouseEventClickState, clicks);
    CGEventPost(kCGHIDEventTap, e);
    CFRelease(e);
}

static CGEventType ipd_type(int action, int button) {
    if (action == 1) return button == 1 ? kCGEventRightMouseDown : button == 2 ? kCGEventOtherMouseDown : kCGEventLeftMouseDown;
    return button == 1 ? kCGEventRightMouseUp : button == 2 ? kCGEventOtherMouseUp : kCGEventLeftMouseUp;
}

void ipd_mac_pointer(uint32_t displayID, int action, int button, double x, double y) {
    if (button < 0 || button > 2) button = 0;
    atomic_fetch_add(&gInputSinceFrame, 1);
    CGPoint p = ipd_point(displayID, x, y);
    if (action == 0) { // move: with a button held this is a drag
        if (s_buttons & 1) ipd_post_mouse(kCGEventLeftMouseDragged, p, 0, 0);
        else if (s_buttons & 2) ipd_post_mouse(kCGEventRightMouseDragged, p, 1, 0);
        else if (s_buttons & 4) ipd_post_mouse(kCGEventOtherMouseDragged, p, 2, 0);
        else ipd_post_mouse(kCGEventMouseMoved, p, 0, 0);
        return;
    }
    if (action == 1) {
        // macOS does not count double clicks itself: track the count here (as a mouse driver does)
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        BOOL near = hypot(p.x - s_lastDownPoint.x, p.y - s_lastDownPoint.y) < 12;
        s_clickCount = (button == s_lastButton && now - s_lastDownTime < 0.5 && near) ? s_clickCount + 1 : 1;
        s_lastButton = button; s_lastDownTime = now; s_lastDownPoint = p;
        s_buttons |= 1 << button;
        CGRect b = ipd_display_frame(displayID);
        fprintf(stderr, "%s click: touch %.3f,%.3f → %.0f,%.0f (display %.0f,%.0f %.0fx%.0f)\n",
                button == 1 ? "right" : "left", x, y, p.x, p.y, b.origin.x, b.origin.y, b.size.width, b.size.height);
    } else {
        if (!(s_buttons & (1 << button))) return; // release without a press
        s_buttons &= ~(1 << button);
    }
    ipd_post_mouse(ipd_type(action, button), p, button, s_clickCount > 0 ? s_clickCount : 1);
}

void ipd_mac_scroll(uint32_t displayID, double dx, double dy) {
    CGRect b = ipd_display_frame(displayID);
    // accumulate fractional pixels, otherwise slow scrolling is lost
    s_scrollRemX += dx * b.size.width;
    s_scrollRemY += dy * b.size.height;
    int32_t px = (int32_t)s_scrollRemX, py = (int32_t)s_scrollRemY;
    if (!px && !py) return;
    s_scrollRemX -= px; s_scrollRemY -= py;
    // synthetic wheel: positive values move content down/right
    CGEventRef e = CGEventCreateScrollWheelEvent(ipd_source(), kCGScrollEventUnitPixel, 2, py, px);
    if (!e) return;
    CGEventPost(kCGHIDEventTap, e);
    CFRelease(e);
}

// The session ended: release held buttons, and the next session starts with no click or scroll state.
void ipd_mac_release_buttons(void) {
    s_lastButton = -1;
    s_clickCount = 0;
    s_scrollRemX = s_scrollRemY = 0;
    if (!s_buttons) return;
    CGEventRef cur = CGEventCreate(NULL);
    CGPoint p = cur ? CGEventGetLocation(cur) : CGPointZero;
    if (cur) CFRelease(cur);
    for (int b = 0; b < 3; b++)
        if (s_buttons & (1 << b)) {
            CGEventRef e = CGEventCreateMouseEvent(ipd_source(), ipd_type(2, b), p, ipd_cg_button(b));
            if (e) { CGEventPost(kCGHIDEventTap, e); CFRelease(e); }
        }
    s_buttons = 0;
}

// ---------- system audio: Core Audio process tap (macOS 14.2+) ----------
// A private global tap mixes everything the system plays down to stereo. It is read through a
// private aggregate device. muteBehavior decides whether the computer keeps playing it too.

typedef void (*ipd_audio_cb)(void *ctx, const int16_t *pcm, size_t frames, uint32_t rate, uint32_t channels);

@interface IPDAudio : NSObject {
@public
    AudioObjectID _tap, _agg;
    AudioDeviceIOProcID _proc;
    id _desc; // CATapDescription
    ipd_audio_cb _cb;
    void *_ctx;
    AudioStreamBasicDescription _fmt;
    int16_t *_buf;
    size_t _bufSamples;
    atomic_bool _stopped;
}
@end
@implementation IPDAudio
@end

static AudioObjectPropertyAddress ipd_addr(AudioObjectPropertySelector s) {
    return (AudioObjectPropertyAddress){s, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
}

static NSString *ipd_default_output_uid(void) {
    AudioObjectPropertyAddress a = ipd_addr(kAudioHardwarePropertyDefaultSystemOutputDevice);
    AudioObjectID dev = 0;
    UInt32 size = sizeof dev;
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, 0, NULL, &size, &dev) != noErr || !dev) return nil;
    a = ipd_addr(kAudioDevicePropertyDeviceUID);
    CFStringRef uid = NULL;
    size = sizeof uid;
    if (AudioObjectGetPropertyData(dev, &a, 0, NULL, &size, &uid) != noErr || !uid) return nil;
    return CFBridgingRelease(uid);
}

static void ipd_audio_teardown(IPDAudio *a) {
    if (a->_agg && a->_proc) { AudioDeviceStop(a->_agg, a->_proc); AudioDeviceDestroyIOProcID(a->_agg, a->_proc); }
    if (a->_agg) AudioHardwareDestroyAggregateDevice(a->_agg);
    if (@available(macOS 14.2, *)) { if (a->_tap) AudioHardwareDestroyProcessTap(a->_tap); }
    a->_proc = NULL; a->_agg = 0; a->_tap = 0;
    free(a->_buf); a->_buf = NULL;
}

void *ipd_mac_audio_start(int muted, ipd_audio_cb cb, void *ctx, char *err, size_t errLen) {
    if (@available(macOS 14.2, *)) {
        @autoreleasepool {
            IPDAudio *a = [IPDAudio new];
            a->_cb = cb; a->_ctx = ctx;
            atomic_store(&a->_stopped, false);

            CATapDescription *d = [[CATapDescription alloc] initStereoGlobalTapButExcludeProcesses:@[]];
            d.name = @"iPad Display";
            d.privateTap = YES;
            d.muteBehavior = muted ? CATapMuted : CATapUnmuted;
            a->_desc = d;
            OSStatus st = AudioHardwareCreateProcessTap(d, &a->_tap);
            if (st != noErr) {
                snprintf(err, errLen, "AudioHardwareCreateProcessTap failed (%d) — is System Audio Recording allowed for the terminal?", (int)st);
                return NULL;
            }
            AudioObjectPropertyAddress fa = ipd_addr(kAudioTapPropertyFormat);
            UInt32 size = sizeof a->_fmt;
            st = AudioObjectGetPropertyData(a->_tap, &fa, 0, NULL, &size, &a->_fmt);
            if (st != noErr || a->_fmt.mFormatID != kAudioFormatLinearPCM || !(a->_fmt.mFormatFlags & kAudioFormatFlagIsFloat) ||
                a->_fmt.mBitsPerChannel != 32 || a->_fmt.mChannelsPerFrame == 0) {
                snprintf(err, errLen, "unexpected tap format (%d)", (int)st);
                ipd_audio_teardown(a);
                return NULL;
            }

            NSMutableDictionary *agg = [@{
                @kAudioAggregateDeviceUIDKey: NSUUID.UUID.UUIDString,
                @kAudioAggregateDeviceNameKey: @"iPad Display Tap",
                @kAudioAggregateDeviceIsPrivateKey: @YES,
                @kAudioAggregateDeviceTapAutoStartKey: @YES,
                @kAudioAggregateDeviceTapListKey: @[ @{ @kAudioSubTapUIDKey: d.UUID.UUIDString, @kAudioSubTapDriftCompensationKey: @YES } ],
            } mutableCopy];
            NSString *out = ipd_default_output_uid(); // the output device clocks the aggregate
            if (out) {
                agg[@kAudioAggregateDeviceMainSubDeviceKey] = out;
                agg[@kAudioAggregateDeviceSubDeviceListKey] = @[ @{ @kAudioSubDeviceUIDKey: out } ];
            }
            st = AudioHardwareCreateAggregateDevice((__bridge CFDictionaryRef)agg, &a->_agg);
            if (st != noErr) {
                snprintf(err, errLen, "AudioHardwareCreateAggregateDevice failed (%d)", (int)st);
                ipd_audio_teardown(a);
                return NULL;
            }
            // small IO buffer: ~5 ms at 48 kHz
            UInt32 frames = 256;
            AudioObjectPropertyAddress ba = ipd_addr(kAudioDevicePropertyBufferFrameSize);
            AudioObjectSetPropertyData(a->_agg, &ba, 0, NULL, sizeof frames, &frames);

            a->_bufSamples = 8192;
            a->_buf = malloc(a->_bufSamples * sizeof(int16_t));
            __unsafe_unretained IPDAudio *ua = a;
            st = AudioDeviceCreateIOProcIDWithBlock(&a->_proc, a->_agg, NULL,
                ^(const AudioTimeStamp *now, const AudioBufferList *in, const AudioTimeStamp *inTime,
                  AudioBufferList *outData, const AudioTimeStamp *outTime) {
                    if (atomic_load(&ua->_stopped) || !in || in->mNumberBuffers == 0) return;
                    UInt32 ch = ua->_fmt.mChannelsPerFrame;
                    BOOL interleaved = !(ua->_fmt.mFormatFlags & kAudioFormatFlagIsNonInterleaved);
                    size_t frames = interleaved ? in->mBuffers[0].mDataByteSize / (sizeof(float) * ch)
                                                : in->mBuffers[0].mDataByteSize / sizeof(float);
                    if (frames * ch > ua->_bufSamples) frames = ua->_bufSamples / ch;
                    for (size_t f = 0; f < frames; f++) {
                        for (UInt32 c = 0; c < ch; c++) {
                            float v = interleaved ? ((const float *)in->mBuffers[0].mData)[f * ch + c]
                                                  : (c < in->mNumberBuffers ? ((const float *)in->mBuffers[c].mData)[f] : 0);
                            v = v > 1 ? 1 : v < -1 ? -1 : v;
                            ua->_buf[f * ch + c] = (int16_t)lrintf(v * 32767.0f);
                        }
                    }
                    ua->_cb(ua->_ctx, ua->_buf, frames, (uint32_t)ua->_fmt.mSampleRate, ch);
                });
            if (st == noErr) st = AudioDeviceStart(a->_agg, a->_proc);
            if (st != noErr) {
                snprintf(err, errLen, "starting the tap device failed (%d)", (int)st);
                ipd_audio_teardown(a);
                return NULL;
            }
            fprintf(stderr, "audio: %.0f Hz, %u ch, computer %s\n", a->_fmt.mSampleRate, (unsigned)a->_fmt.mChannelsPerFrame,
                    muted ? "muted" : "playing");
            return (__bridge_retained void *)a;
        }
    }
    snprintf(err, errLen, "system audio capture needs macOS 14.2 or later");
    return NULL;
}

void ipd_mac_audio_set_muted(void *h, int muted) {
    if (@available(macOS 14.2, *)) {
        IPDAudio *a = (__bridge IPDAudio *)h;
        CATapDescription *d = a->_desc;
        d.muteBehavior = muted ? CATapMuted : CATapUnmuted;
        AudioObjectPropertyAddress da = ipd_addr(kAudioTapPropertyDescription);
        CFTypeRef ref = (__bridge CFTypeRef)d;
        OSStatus st = AudioObjectSetPropertyData(a->_tap, &da, 0, NULL, sizeof ref, &ref);
        if (st != noErr) fprintf(stderr, "audio: could not change mute (%d)\n", (int)st);
        else fprintf(stderr, "audio: computer %s\n", muted ? "muted" : "playing");
    }
}

void ipd_mac_audio_stop(void *h) {
    IPDAudio *a = (__bridge_transfer IPDAudio *)h;
    atomic_store(&a->_stopped, true);
    ipd_audio_teardown(a); // destroying the tap also unmutes the computer
}

// ---------- Bonjour: announce the service through the system responder ----------
// Only the service record is published; the host name stays the one macOS already announces
// (a second responder announcing the same name makes macOS rename the computer).
static DNSServiceRef gBonjour;

int ipd_mac_bonjour_register(const char *name, const char *type, uint16_t port, const uint8_t *txt, uint16_t txtLen) {
    if (gBonjour) { DNSServiceRefDeallocate(gBonjour); gBonjour = NULL; }
    DNSServiceErrorType e = DNSServiceRegister(&gBonjour, 0, kDNSServiceInterfaceIndexAny, name, type, NULL, NULL,
                                               htons(port), txtLen, txt, NULL, NULL);
    if (e != kDNSServiceErr_NoError) { gBonjour = NULL; return (int)e; }
    return 0;
}

// ---------- keyboard ----------


static void ipd_post_key(uint16_t keycode, bool down, CGEventFlags flags) {
    CGEventRef e = CGEventCreateKeyboardEvent(ipd_source(), keycode, down);
    if (!e) return;
    CGEventSetFlags(e, flags);
    CGEventPost(kCGHIDEventTap, e);
    CFRelease(e);
}

// A key press with modifiers (Cmd+C, Ctrl+→…), typed like a person would: modifier keys down, the key,
// modifiers up. Only flagging the key event made the event source remember Control as held, and every
// later click became a Control-click (a right click).
void ipd_mac_key(uint16_t keycode, int mods) {
    static const struct { int bit; uint16_t code; CGEventFlags flag; } M[] = {
        {1, 59, kCGEventFlagMaskControl}, {2, 56, kCGEventFlagMaskShift},
        {4, 58, kCGEventFlagMaskAlternate}, {8, 55, kCGEventFlagMaskCommand},
    };
    CGEventFlags flags = 0;
    for (int i = 0; i < 4; i++) if (mods & M[i].bit) { flags |= M[i].flag; ipd_post_key(M[i].code, true, flags); }
    // Real arrow / F / navigation keys carry Fn (and arrows the keypad flag); without them macOS does not
    // recognize its own shortcuts such as Ctrl+arrow for Mission Control and Spaces.
    CGEventFlags keyFlags = flags;
    if (keycode >= 123 && keycode <= 126) keyFlags |= kCGEventFlagMaskSecondaryFn | kCGEventFlagMaskNumericPad;
    else if ((keycode >= 115 && keycode <= 122) || keycode == 96 || keycode == 97 || keycode == 98 || keycode == 99 ||
             keycode == 100 || keycode == 101 || keycode == 103 || keycode == 109 || keycode == 111)
        keyFlags |= kCGEventFlagMaskSecondaryFn;
    ipd_post_key(keycode, true, keyFlags);
    ipd_post_key(keycode, false, keyFlags);
    for (int i = 3; i >= 0; i--) if (mods & M[i].bit) { flags &= ~M[i].flag; ipd_post_key(M[i].code, false, flags); }
}

// Releases any modifier the event source might still consider held (from an older host version).
void ipd_mac_reset_modifiers(void) {
    const uint16_t codes[] = {59, 56, 58, 55, 62, 60, 61, 54};
    for (int i = 0; i < 8; i++) ipd_post_key(codes[i], false, 0);
}

// Types text as characters, whatever the Mac's keyboard layout is (Cyrillic, emoji…).
void ipd_mac_key_text(const uint16_t *s, size_t n) {
    for (size_t i = 0; i < n;) {
        size_t len = n - i < 16 ? n - i : 16;
        if (len > 1 && s[i + len - 1] >= 0xD800 && s[i + len - 1] < 0xDC00) len--; // keep surrogate pairs together
        for (int down = 1; down >= 0; down--) {
            CGEventRef e = CGEventCreateKeyboardEvent(ipd_source(), 0, down);
            if (!e) return;
            CGEventSetFlags(e, 0);
            CGEventKeyboardSetUnicodeString(e, len, s + i);
            CGEventPost(kCGHIDEventTap, e);
            CFRelease(e);
        }
        i += len;
    }
}

// ---------- Bonjour browsing (iPads for the safety net; works without a run loop) ----------
#include <sys/select.h>
#include <arpa/inet.h>

typedef struct {
    char name[128];
    char addr[64];
    uint16_t port;
    char txt[512]; // "key=value" lines
} ipd_found_t;

typedef struct {
    ipd_found_t *items;
    uint32_t ifaces[64];
    int count, max;
    BOOL got;
} ipd_browse_ctx;

static double ipdNowSec(void) { return ipd_mac_now_us() / 1e6; }

// Hands the service's answers to its callbacks for up to `seconds`, or until *stop is set.
static void ipdPump(DNSServiceRef ref, double seconds, BOOL *stop) {
    int fd = DNSServiceRefSockFD(ref);
    double end = ipdNowSec() + seconds;
    for (;;) {
        double left = end - ipdNowSec();
        if (left <= 0 || (stop && *stop)) return;
        fd_set s;
        FD_ZERO(&s);
        FD_SET(fd, &s);
        struct timeval tv = {(time_t)left, (suseconds_t)((left - (time_t)left) * 1e6)};
        int r = select(fd + 1, &s, NULL, NULL, &tv);
        if (r < 0 && errno == EINTR) continue;
        if (r <= 0) return;
        if (DNSServiceProcessResult(ref) != kDNSServiceErr_NoError) return;
    }
}

static void ipdBrowseCb(DNSServiceRef ref, DNSServiceFlags flags, uint32_t iface, DNSServiceErrorType err,
                        const char *name, const char *type, const char *domain, void *c) {
    ipd_browse_ctx *ctx = c;
    if (err || !(flags & kDNSServiceFlagsAdd) || ctx->count >= ctx->max) return;
    for (int i = 0; i < ctx->count; i++) if (!strcmp(ctx->items[i].name, name)) return;
    ipd_found_t *f = &ctx->items[ctx->count];
    memset(f, 0, sizeof *f);
    strlcpy(f->name, name, sizeof f->name);
    ctx->ifaces[ctx->count] = iface;
    ctx->count++;
}

typedef struct {
    ipd_found_t *f;
    char host[256];
    BOOL done;
} ipd_resolve_ctx;

static void ipdResolveCb(DNSServiceRef ref, DNSServiceFlags flags, uint32_t iface, DNSServiceErrorType err,
                         const char *fullname, const char *host, uint16_t port, uint16_t txtLen,
                         const unsigned char *txt, void *c) {
    ipd_resolve_ctx *ctx = c;
    ctx->done = YES;
    if (err) return;
    strlcpy(ctx->host, host, sizeof ctx->host);
    ctx->f->port = ntohs(port);
    size_t used = 0;
    for (uint16_t i = 0; i < TXTRecordGetCount(txtLen, txt); i++) {
        char key[256];
        uint8_t vlen = 0;
        const void *val = NULL;
        if (TXTRecordGetItemAtIndex(txtLen, txt, i, sizeof key, key, &vlen, &val) != kDNSServiceErr_NoError) continue;
        int n = snprintf(ctx->f->txt + used, sizeof ctx->f->txt - used, "%s=%.*s\n", key, val ? (int)vlen : 0, val ? (const char *)val : "");
        if (n < 0 || (size_t)n >= sizeof ctx->f->txt - used) break;
        used += n;
    }
}

static void ipdAddrCb(DNSServiceRef ref, DNSServiceFlags flags, uint32_t iface, DNSServiceErrorType err,
                      const char *host, const struct sockaddr *sa, uint32_t ttl, void *c) {
    ipd_resolve_ctx *ctx = c;
    if (err || !sa || sa->sa_family != AF_INET) return;
    inet_ntop(AF_INET, &((const struct sockaddr_in *)sa)->sin_addr, ctx->f->addr, sizeof ctx->f->addr);
    ctx->done = YES;
}

// Services of `type` (e.g. "_ipad-display._tcp") found within `wait_ms`, resolved to an IPv4 address,
// port and TXT record. Returns how many were written to out (unresolved ones are dropped).
int ipd_mac_find_services(const char *type, ipd_found_t *out, int max, int wait_ms) {
    ipd_browse_ctx b = {.items = out, .max = max < 64 ? max : 64};
    DNSServiceRef ref = NULL;
    if (DNSServiceBrowse(&ref, 0, 0, type, "local.", ipdBrowseCb, &b) != kDNSServiceErr_NoError) return 0;
    ipdPump(ref, wait_ms / 1000.0, NULL);
    DNSServiceRefDeallocate(ref);

    int kept = 0;
    for (int i = 0; i < b.count; i++) {
        ipd_found_t f = out[i];
        ipd_resolve_ctx r = {.f = &f};
        if (DNSServiceResolve(&ref, 0, b.ifaces[i], f.name, type, "local.", ipdResolveCb, &r) != kDNSServiceErr_NoError) continue;
        ipdPump(ref, 1.5, &r.done);
        DNSServiceRefDeallocate(ref);
        if (!r.host[0]) continue;
        r.done = NO;
        if (DNSServiceGetAddrInfo(&ref, 0, b.ifaces[i], kDNSServiceProtocol_IPv4, r.host, ipdAddrCb, &r) != kDNSServiceErr_NoError) continue;
        ipdPump(ref, 1.5, &r.done);
        DNSServiceRefDeallocate(ref);
        if (f.addr[0]) out[kept++] = f;
    }
    return kept;
}

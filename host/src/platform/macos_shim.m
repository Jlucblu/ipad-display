// macOS-адаптер: CGVirtualDisplay (приватный API) + ScreenCaptureKit + VideoToolbox + CGEvent.
// Экспортирует C ABI для Rust (src/platform/macos.rs).
#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <VideoToolbox/VideoToolbox.h>
#include <mach/mach_time.h>
#include <stdatomic.h>

typedef void (*ipd_config_cb)(void *ctx, const uint8_t *sps, size_t sps_len, const uint8_t *pps, size_t pps_len);
typedef void (*ipd_frame_cb)(void *ctx, const uint8_t *data, size_t len, uint64_t capture_us, int keyframe);

// ---------- время ----------
static uint64_t machToUs(uint64_t t) {
    static mach_timebase_info_data_t tb;
    if (tb.denom == 0) mach_timebase_info(&tb);
    return t * tb.numer / tb.denom / 1000;
}
uint64_t ipd_mac_now_us(void) { return machToUs(mach_absolute_time()); }

void ipd_mac_run_main_loop(void) { CFRunLoopRun(); }

// ---------- CGVirtualDisplay (приватные классы CoreGraphics) ----------
// Классы берутся через NSClassFromString, интерфейсы объявлены только ради сигнатур.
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

static id gVirtualDisplay; // держим ссылку, иначе дисплей исчезнет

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
            // Permanently: macOS запоминает режим для этого дисплея (по vendor/product/serial) и не
            // откатывает его к старому «2048×1536 без HiDPI» через пару секунд после подключения.
            return CGCompleteDisplayConfiguration(cfg, kCGConfigurePermanently) == kCGErrorSuccess;
        }
    }
    [log appendFormat:@"режим %ux%u%s не найден среди %lu; ", w, h, hidpi ? " HiDPI" : "", (unsigned long)modes.count];
    return NO;
}

// ---- сторож режима: если система сбросила HiDPI, возвращаем ----
static uint32_t gWatchDid, gWantW, gWantH;
static BOOL gWantHiDPI;
static CFAbsoluteTime gLastFix;
static dispatch_source_t gModeTimer; // держим таймер-страховку живым

static BOOL modeIsWanted(uint32_t did) {
    CGDisplayModeRef m = CGDisplayCopyDisplayMode(did);
    if (!m) return YES;
    BOOL ok = CGDisplayModeGetWidth(m) == gWantW && CGDisplayModeGetHeight(m) == gWantH &&
              CGDisplayModeGetPixelWidth(m) == (gWantHiDPI ? gWantW * 2 : gWantW);
    CGDisplayModeRelease(m);
    return ok;
}

static void checkMode(void) {
    if (!gWatchDid || modeIsWanted(gWatchDid)) return;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - gLastFix < 2) return; // не воюем с системой в цикле
    gLastFix = now;
    CGRect b = CGDisplayBounds(gWatchDid);
    fprintf(stderr, "режим дисплея сброшен системой (%.0fx%.0f) — возвращаю %ux%u%s\n",
            b.size.width, b.size.height, gWantW, gWantH, gWantHiDPI ? " HiDPI" : "");
    NSMutableString *log = [NSMutableString string];
    if (!selectMode(gWatchDid, gWantW, gWantH, gWantHiDPI, log)) fprintf(stderr, "не удалось: %s\n", log.UTF8String);
}

static void reconfigured(CGDirectDisplayID d, CGDisplayChangeSummaryFlags f, void *u) {
    if (d != gWatchDid || (f & kCGDisplayBeginConfigurationFlag)) return;
    // даём системе закончить свою перенастройку, потом проверяем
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
            snprintf(info, infoLen, "CGVirtualDisplay недоступен в этой версии macOS");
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

        CGVirtualDisplay *disp = [[DispC alloc] initWithDescriptor:desc];
        if (!disp) { snprintf(info, infoLen, "initWithDescriptor вернул nil"); return 0; }

        CGVirtualDisplaySettings *s = [[SetC alloc] init];
        s.hiDPI = hidpi ? 1 : 0;
        NSMutableArray *modes = [NSMutableArray array];
        if (hidpi) [modes addObject:[[ModeC alloc] initWithWidth:w * 2 height:h * 2 refreshRate:refresh]];
        [modes addObject:[[ModeC alloc] initWithWidth:w height:h refreshRate:refresh]];
        s.modes = modes;
        if (![disp applySettings:s]) { snprintf(info, infoLen, "applySettings не удался"); return 0; }
        gVirtualDisplay = disp;
        uint32_t did = disp.displayID;

        // Дисплей появляется в системе асинхронно — ждём и выбираем нужный режим.
        BOOL ok = NO;
        for (int i = 0; i < 30 && !ok; i++) {
            ok = selectMode(did, w, h, hidpi, i == 29 ? log : nil);
            if (!ok) usleep(100 * 1000);
        }
        gWatchDid = did; gWantW = w; gWantH = h; gWantHiDPI = hidpi != 0;
        CGDisplayRegisterReconfigurationCallback(reconfigured, NULL);
        // страховка на случай, если откат придёт без уведомления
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

// ---------- захват + кодирование ----------
@interface IPDStream : NSObject <SCStreamOutput, SCStreamDelegate> {
@public
    SCStream *_stream;
    VTCompressionSessionRef _enc;
    dispatch_queue_t _q;
    dispatch_source_t _timer;
    ipd_config_cb _cfgcb;
    ipd_frame_cb _framecb;
    void *_ctx;
    NSData *_lastSps, *_lastPps;
    atomic_bool _forceKey;
    atomic_bool _stopped;
    CVPixelBufferRef _lastPb;
    uint64_t _lastFrameUs;
    int _refreshes;
}
@end

static void encoderOutput(void *refcon, void *srcRefcon, OSStatus st, VTEncodeInfoFlags flags, CMSampleBufferRef sb) {
    IPDStream *s = (__bridge IPDStream *)refcon;
    if (st != noErr || !sb || atomic_load(&s->_stopped)) return;
    uint64_t cap = (uint64_t)(uintptr_t)srcRefcon;

    BOOL key = YES;
    CFArrayRef att = CMSampleBufferGetSampleAttachmentsArray(sb, false);
    if (att && CFArrayGetCount(att) > 0) {
        CFDictionaryRef d = CFArrayGetValueAtIndex(att, 0);
        CFBooleanRef notSync;
        if (CFDictionaryGetValueIfPresent(d, kCMSampleAttachmentKey_NotSync, (const void **)&notSync) && CFBooleanGetValue(notSync)) key = NO;
    }
    if (key) {
        CMFormatDescriptionRef fd = CMSampleBufferGetFormatDescription(sb);
        const uint8_t *sps, *pps;
        size_t spsLen, ppsLen, count;
        int nalHdr;
        if (CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fd, 0, &sps, &spsLen, &count, &nalHdr) == noErr &&
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fd, 1, &pps, &ppsLen, NULL, NULL) == noErr) {
            NSData *ns = [NSData dataWithBytes:sps length:spsLen], *np = [NSData dataWithBytes:pps length:ppsLen];
            if (![ns isEqualToData:s->_lastSps] || ![np isEqualToData:s->_lastPps]) {
                s->_lastSps = ns;
                s->_lastPps = np;
                s->_cfgcb(s->_ctx, sps, spsLen, pps, ppsLen);
            }
        }
    }

    CMBlockBufferRef bb = CMSampleBufferGetDataBuffer(sb);
    size_t total = CMBlockBufferGetDataLength(bb);
    char *ptr = NULL;
    size_t atOffset = 0;
    if (CMBlockBufferGetDataPointer(bb, 0, &atOffset, NULL, &ptr) == noErr && atOffset == total) {
        s->_framecb(s->_ctx, (const uint8_t *)ptr, total, cap, key);
    } else {
        uint8_t *tmp = malloc(total);
        if (tmp && CMBlockBufferCopyDataBytes(bb, 0, total, tmp) == noErr) s->_framecb(s->_ctx, tmp, total, cap, key);
        free(tmp);
    }
}

@implementation IPDStream

- (void)encode:(CVPixelBufferRef)pb captureUs:(uint64_t)cap {
    NSDictionary *props = nil;
    if (atomic_exchange(&_forceKey, false)) props = @{(__bridge NSString *)kVTEncodeFrameOptionKey_ForceKeyFrame: @YES};
    CMTime pts = CMClockGetTime(CMClockGetHostTimeClock());
    VTCompressionSessionEncodeFrame(_enc, pb, pts, kCMTimeInvalid, (__bridge CFDictionaryRef)props, (void *)(uintptr_t)cap, NULL);
}

- (void)stream:(SCStream *)stream didOutputSampleBuffer:(CMSampleBufferRef)sb ofType:(SCStreamOutputType)type {
    if (type != SCStreamOutputTypeScreen || atomic_load(&_stopped)) return;
    CFArrayRef att = CMSampleBufferGetSampleAttachmentsArray(sb, false);
    if (!att || CFArrayGetCount(att) == 0) return;
    NSDictionary *info = (__bridge NSDictionary *)CFArrayGetValueAtIndex(att, 0);
    NSNumber *status = info[SCStreamFrameInfoStatus];
    // Idle = экран не менялся: ничего не шлём, клиент держит последний кадр.
    if (!status || status.integerValue != SCFrameStatusComplete) return;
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

// Вызывается каждые 50 мс на _q: после остановки движения дошлёт пару кадров
// того же изображения (кодер доуточнит качество) и выполнит отложенный запрос ключевого кадра.
- (void)tick {
    if (atomic_load(&_stopped) || !_lastPb) return;
    uint64_t now = ipd_mac_now_us(), idle = now - _lastFrameUs;
    BOOL force = atomic_load(&_forceKey) && idle > 50000;
    if (force || (idle > 120000 && _refreshes < 2)) {
        _refreshes++;
        _lastFrameUs = now;
        [self encode:_lastPb captureUs:now];
    }
}

- (void)stream:(SCStream *)stream didStopWithError:(NSError *)error {
    fprintf(stderr, "ScreenCaptureKit остановил поток: %s\n", error.localizedDescription.UTF8String);
}
@end

static BOOL setProp(VTCompressionSessionRef s, CFStringRef key, CFTypeRef value) {
    OSStatus st = VTSessionSetProperty(s, key, value);
    if (st != noErr) fprintf(stderr, "VideoToolbox: свойство %s не принято (%d)\n", [(__bridge NSString *)key UTF8String], (int)st);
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

        // --- кодер ---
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
        VTCompressionSessionPrepareToEncodeFrames(e);
        fprintf(stderr, "кодер: H.264 %ux%u, %s\n", w, h, lowLatency ? "low-latency rate control" : "обычный режим (low-latency недоступен)");

        // --- захват ---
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
            if (!target) usleep(200 * 1000);
        }
        if (!target) {
            snprintf(err, errLen, "%s", scErr ? [NSString stringWithFormat:@"ScreenCaptureKit: %@ (нужно разрешение «Запись экрана»)", scErr.localizedDescription].UTF8String
                                              : "виртуальный дисплей не виден ScreenCaptureKit");
            VTCompressionSessionInvalidate(e); CFRelease(e);
            return NULL;
        }

        SCContentFilter *filter = [[SCContentFilter alloc] initWithDisplay:target excludingWindows:@[]];
        SCStreamConfiguration *cfg = [SCStreamConfiguration new];
        cfg.width = w;
        cfg.height = h;
        cfg.minimumFrameInterval = CMTimeMake(1, (int32_t)fps);
        cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange; // NV12 — родной формат кодера
        cfg.queueDepth = 5;
        cfg.showsCursor = YES;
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

void ipd_mac_stream_request_keyframe(void *h) {
    IPDStream *s = (__bridge IPDStream *)h;
    atomic_store(&s->_forceKey, true);
}

void ipd_mac_stream_stop(void *h) {
    @autoreleasepool {
        IPDStream *s = CFBridgingRelease(h);
        atomic_store(&s->_stopped, true);
        dispatch_source_cancel(s->_timer);
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        [s->_stream stopCaptureWithCompletionHandler:^(NSError *e) { dispatch_semaphore_signal(sem); }];
        dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC));
        dispatch_sync(s->_q, ^{}); // дождаться обработчиков захвата
        VTCompressionSessionCompleteFrames(s->_enc, kCMTimeInvalid);
        VTCompressionSessionInvalidate(s->_enc);
        CFRelease(s->_enc);
        if (s->_lastPb) CVPixelBufferRelease(s->_lastPb);
        s->_lastPb = NULL;
    }
}

// ---------- ввод: одно касание = левая кнопка мыши ----------
// ---- ввод: события мыши от клиента ----
// Вызывается только из потока чтения сессии, поэтому состояние — простые статики.
static int s_buttons;                 // битовая маска зажатых кнопок (1 << button)
static int s_lastButton = -1;
static CFAbsoluteTime s_lastDownTime;
static CGPoint s_lastDownPoint;
static int64_t s_clickCount;
static double s_scrollRemX, s_scrollRemY;

static CGPoint ipd_point(uint32_t displayID, double x, double y) {
    CGRect b = CGDisplayBounds(displayID);
    x = fmin(fmax(x, 0), 1); y = fmin(fmax(y, 0), 1);
    return CGPointMake(b.origin.x + fmin(x * b.size.width, b.size.width - 1),
                       b.origin.y + fmin(y * b.size.height, b.size.height - 1));
}

static CGMouseButton ipd_cg_button(int button) {
    return button == 1 ? kCGMouseButtonRight : button == 2 ? kCGMouseButtonCenter : kCGMouseButtonLeft;
}

// Источник событий без «подавления»: иначе после переноса курсора macOS ~0,25 с глушит ввод.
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
    // Явно переносим курсор к пальцу: одного события с координатой мало,
    // нажатие иначе может примениться там, где курсор был раньше.
    CGWarpMouseCursorPosition(p);
    CGEventRef e = CGEventCreateMouseEvent(ipd_source(), t, p, ipd_cg_button(button));
    if (!e) return;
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
    CGPoint p = ipd_point(displayID, x, y);
    if (action == 0) { // перемещение: с зажатой кнопкой это перетаскивание
        if (s_buttons & 1) ipd_post_mouse(kCGEventLeftMouseDragged, p, 0, 0);
        else if (s_buttons & 2) ipd_post_mouse(kCGEventRightMouseDragged, p, 1, 0);
        else if (s_buttons & 4) ipd_post_mouse(kCGEventOtherMouseDragged, p, 2, 0);
        else ipd_post_mouse(kCGEventMouseMoved, p, 0, 0);
        return;
    }
    if (action == 1) {
        // macOS сам двойные клики не считает: счётчик ведём здесь (как это делает драйвер мыши)
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        BOOL near = hypot(p.x - s_lastDownPoint.x, p.y - s_lastDownPoint.y) < 12;
        s_clickCount = (button == s_lastButton && now - s_lastDownTime < 0.5 && near) ? s_clickCount + 1 : 1;
        s_lastButton = button; s_lastDownTime = now; s_lastDownPoint = p;
        s_buttons |= 1 << button;
        CGRect b = CGDisplayBounds(displayID);
        fprintf(stderr, "нажатие %s: касание %.3f,%.3f → %.0f,%.0f (дисплей %.0f,%.0f %.0fx%.0f)\n",
                button == 1 ? "правой" : "левой", x, y, p.x, p.y, b.origin.x, b.origin.y, b.size.width, b.size.height);
    } else {
        if (!(s_buttons & (1 << button))) return; // отпускание без нажатия
        s_buttons &= ~(1 << button);
    }
    ipd_post_mouse(ipd_type(action, button), p, button, s_clickCount > 0 ? s_clickCount : 1);
}

void ipd_mac_scroll(uint32_t displayID, double dx, double dy) {
    CGRect b = CGDisplayBounds(displayID);
    // дробные пиксели копим, иначе медленная прокрутка теряется
    s_scrollRemX += dx * b.size.width;
    s_scrollRemY += dy * b.size.height;
    int32_t px = (int32_t)s_scrollRemX, py = (int32_t)s_scrollRemY;
    if (!px && !py) return;
    s_scrollRemX -= px; s_scrollRemY -= py;
    // синтетическое колесо: положительное значение двигает содержимое вниз/вправо
    CGEventRef e = CGEventCreateScrollWheelEvent(ipd_source(), kCGScrollEventUnitPixel, 2, py, px);
    if (!e) return;
    CGEventPost(kCGHIDEventTap, e);
    CFRelease(e);
}

void ipd_mac_release_buttons(void) {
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

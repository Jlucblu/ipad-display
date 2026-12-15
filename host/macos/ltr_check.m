// Checks that VideoToolbox's long-term references (LTR) recover from lost frames on this Mac:
// frames 0-69 are shown and acknowledged, 70-74 are lost, frame 75 is encoded with ForceLTRRefresh, and a
// decoder that never saw 70-74 must reproduce 75-89. Run: host/macos/ltr-check.sh
#import <Foundation/Foundation.h>
#import <VideoToolbox/VideoToolbox.h>
#import <CoreMedia/CoreMedia.h>
#include <math.h>

enum { W = 640, H = 480, N = 90, LOST = 70, REFRESH = 75 }; // the encoder marks an LTR about once a second

typedef struct { CMSampleBufferRef sb; BOOL key; long token; size_t size; } Out;
static Out outs[N];

static void encoded(void *ref, void *frameRef, OSStatus st, VTEncodeInfoFlags f, CMSampleBufferRef sb) {
    int i = (int)(intptr_t)frameRef;
    if (st != noErr || !sb) { printf("encode %d failed: %d\n", i, (int)st); return; }
    CFArrayRef atts = CMSampleBufferGetSampleAttachmentsArray(sb, false);
    CFDictionaryRef a = atts && CFArrayGetCount(atts) ? CFArrayGetValueAtIndex(atts, 0) : NULL;
    outs[i].key = !(a && CFDictionaryContainsKey(a, kCMSampleAttachmentKey_NotSync));
    outs[i].token = -1;
    CFNumberRef tok = a ? CFDictionaryGetValue(a, kVTSampleAttachmentKey_RequireLTRAcknowledgementToken) : NULL;
    if (!tok) tok = CMGetAttachment(sb, kVTSampleAttachmentKey_RequireLTRAcknowledgementToken, NULL);
    if (getenv("LTR_DEBUG") && i < 3) {
        if (a) NSLog(@"frame %d sample attachments: %@", i, (__bridge NSDictionary *)a);
        CFDictionaryRef all = CMCopyDictionaryOfAttachments(NULL, sb, kCMAttachmentMode_ShouldPropagate);
        NSLog(@"frame %d buffer attachments: %@", i, (__bridge NSDictionary *)all);
        if (all) CFRelease(all);
    }
    if (tok) CFNumberGetValue(tok, kCFNumberLongType, &outs[i].token);
    outs[i].size = CMSampleBufferGetTotalSampleSize(sb);
    outs[i].sb = (CMSampleBufferRef)CFRetain(sb);
}

// A picture that changes every frame: a moving box over a gradient.
static uint8_t lumaAt(int i, int x, int y) {
    int bx = 40 + (i * 7) % 480, by = 60 + (i * 3) % 300;
    if (x >= bx && x < bx + 120 && y >= by && y < by + 90) return 235;
    return (uint8_t)(16 + (x + y + i * 3) % 200);
}

static CVPixelBufferRef frame(int i) {
    CVPixelBufferRef pb;
    NSDictionary *attrs = @{(id)kCVPixelBufferIOSurfacePropertiesKey: @{}};
    CVPixelBufferCreate(NULL, W, H, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, (__bridge CFDictionaryRef)attrs, &pb);
    CVPixelBufferLockBaseAddress(pb, 0);
    uint8_t *yp = CVPixelBufferGetBaseAddressOfPlane(pb, 0);
    size_t ys = CVPixelBufferGetBytesPerRowOfPlane(pb, 0);
    for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) yp[y * ys + x] = lumaAt(i, x, y);
    uint8_t *uv = CVPixelBufferGetBaseAddressOfPlane(pb, 1);
    size_t us = CVPixelBufferGetBytesPerRowOfPlane(pb, 1);
    for (int y = 0; y < H / 2; y++) memset(uv + y * us, 128, W);
    CVPixelBufferUnlockBaseAddress(pb, 0);
    return pb;
}

static CVPixelBufferRef decodedFrame;
static void decoded(void *ref, void *frameRef, OSStatus st, VTDecodeInfoFlags f, CVImageBufferRef img, CMTime pts, CMTime dur) {
    if (decodedFrame) CVPixelBufferRelease(decodedFrame);
    decodedFrame = st == noErr && img ? CVPixelBufferRetain(img) : NULL;
}

static double psnr(CVPixelBufferRef pb, int i) {
    CVPixelBufferLockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
    uint8_t *yp = CVPixelBufferGetBaseAddressOfPlane(pb, 0);
    size_t ys = CVPixelBufferGetBytesPerRowOfPlane(pb, 0);
    double se = 0;
    for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) { double d = yp[y * ys + x] - lumaAt(i, x, y); se += d * d; }
    CVPixelBufferUnlockBaseAddress(pb, kCVPixelBufferLock_ReadOnly);
    double mse = se / (W * H);
    return mse > 0 ? 10 * log10(255.0 * 255.0 / mse) : 99;
}

int main(void) {
    @autoreleasepool {
        NSDictionary *spec = @{(__bridge NSString *)kVTVideoEncoderSpecification_EnableLowLatencyRateControl: @YES};
        VTCompressionSessionRef e;
        OSStatus st = VTCompressionSessionCreate(NULL, W, H, kCMVideoCodecType_H264, (__bridge CFDictionaryRef)spec, NULL, NULL, encoded, NULL, &e);
        if (st) { printf("FAIL  no low-latency encoder (%d)\n", (int)st); return 1; }
        VTSessionSetProperty(e, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue);
        VTSessionSetProperty(e, kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_ConstrainedHigh_AutoLevel);
        VTSessionSetProperty(e, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse);
        VTSessionSetProperty(e, kVTCompressionPropertyKey_AverageBitRate, (__bridge CFTypeRef)@(4000000));
        st = VTSessionSetProperty(e, kVTCompressionPropertyKey_EnableLTR, kCFBooleanTrue);
        printf("EnableLTR: %d\n", (int)st);
        if (st) { printf("FAIL  LTR not supported by this encoder\n"); return 1; }

        NSMutableArray *acked = [NSMutableArray array];
        for (int i = 0; i < N; i++) {
            NSMutableDictionary *props = [NSMutableDictionary dictionary];
            if (acked.count) { props[(__bridge NSString *)kVTEncodeFrameOptionKey_AcknowledgedLTRTokens] = [acked copy]; [acked removeAllObjects]; }
            if (i == REFRESH) props[(__bridge NSString *)kVTEncodeFrameOptionKey_ForceLTRRefresh] = @YES;
            CVPixelBufferRef pb = frame(i);
            st = VTCompressionSessionEncodeFrame(e, pb, CMTimeMake(i, 60), CMTimeMake(1, 60), (__bridge CFDictionaryRef)props, (void *)(intptr_t)i, NULL);
            CVPixelBufferRelease(pb);
            VTCompressionSessionCompleteFrames(e, kCMTimeInvalid);
            // the client shows frames 0-9 right away and acknowledges them; 10-14 never arrive
            if (i < LOST && outs[i].token >= 0) [acked addObject:@(outs[i].token)];
        }
        for (int i = 0; i < N; i++) if (outs[i].key || outs[i].token >= 0 || i >= LOST - 1) printf("frame %2d: %6zu bytes%s%s\n", i, outs[i].size, outs[i].key ? " KEY" : "", outs[i].token >= 0 ? [NSString stringWithFormat:@" ltr %ld", outs[i].token].UTF8String : "");

        CMFormatDescriptionRef fmt = CMSampleBufferGetFormatDescription(outs[0].sb);
        VTDecompressionSessionRef d;
        VTDecompressionOutputCallbackRecord cb = {decoded, NULL};
        st = VTDecompressionSessionCreate(NULL, fmt, NULL, NULL, &cb, &d);
        if (st) { printf("FAIL  decoder %d\n", (int)st); return 1; }
        int fail = 0;
        for (int i = 0; i < N; i++) {
            if (i >= LOST && i < REFRESH) continue; // never arrived
            VTDecodeInfoFlags info;
            st = VTDecompressionSessionDecodeFrame(d, outs[i].sb, 0, NULL, &info);
            VTDecompressionSessionWaitForAsynchronousFrames(d);
            double p = st == noErr && decodedFrame ? psnr(decodedFrame, i) : 0;
            if (i >= LOST - 1 || p < 30) printf("decoded %2d: status %d, PSNR %.1f dB\n", i, (int)st, p);
            if (p < 30) fail++;
        }
        // control: without the refresh, the frame after the gap refers to a frame the decoder never saw
        {
            VTDecompressionSessionRef d2;
            VTDecompressionSessionCreate(NULL, fmt, NULL, NULL, &cb, &d2);
            VTDecodeInfoFlags info;
            for (int i = 0; i < LOST; i++) { VTDecompressionSessionDecodeFrame(d2, outs[i].sb, 0, NULL, &info); VTDecompressionSessionWaitForAsynchronousFrames(d2); }
            if (decodedFrame) { CVPixelBufferRelease(decodedFrame); decodedFrame = NULL; }
            OSStatus s3 = VTDecompressionSessionDecodeFrame(d2, outs[LOST + 2].sb, 0, NULL, &info);
            VTDecompressionSessionWaitForAsynchronousFrames(d2);
            double p = s3 == noErr && decodedFrame ? psnr(decodedFrame, LOST + 2) : 0;
            printf("control: frame %d after the gap without a refresh: status %d, PSNR %.1f dB (must be broken)\n", LOST + 2, (int)s3, p);
            if (p >= 30) fail++;
        }
        BOOL recoveryIsSmall = !outs[REFRESH].key && outs[REFRESH].size * 2 < outs[0].size;
        printf("recovery frame %d: %s, %zu bytes vs keyframe %zu\n", REFRESH, outs[REFRESH].key ? "a KEYFRAME (LTR refresh fell back)" : "a P-frame", outs[REFRESH].size, outs[0].size);
        if (!recoveryIsSmall) fail++;
        printf(fail ? "FAIL  %d problem(s)\n" : "ok    LTR refresh recovers without a keyframe\n", fail);
        return fail ? 1 : 0;
    }
}

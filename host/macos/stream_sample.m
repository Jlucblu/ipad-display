// Writes a sample of the host's video for decode-bench (client/tools/decode_bench.m): 10 s of a synthetic
// desktop (scrolling text, a moving window, a full-screen change every 2.5 s) encoded the way the host
// encodes (VideoToolbox, low-latency rate control, Constrained High, no reordering, LTR).
// Run: host/macos/stream-sample.sh [kbit/s] [out] [WxH]
// File: "IPDS" · u16 width · u16 height · u16 len · SPS · u16 len · PPS · then per frame u32 len · u8 key · AVCC
#import <Foundation/Foundation.h>
#include "ipd_encoder.h"
#import <CoreMedia/CoreMedia.h>
#import <CoreText/CoreText.h>

enum { FPS = 60, N = 600 };
static int W = 1664, H = 1248; // the host's stream size on the iPad 4; a third argument WxH overrides
static FILE *out;
static int written;
static BOOL failed;

static BOOL put16(uint16_t v) {
    uint8_t b[2] = {v >> 8, v & 255};
    return fwrite(b, 1, sizeof(b), out) == sizeof(b);
}

static BOOL writeFrame(CMSampleBufferRef sb) {
    CFArrayRef atts = CMSampleBufferGetSampleAttachmentsArray(sb, false);
    CFDictionaryRef a = atts && CFArrayGetCount(atts) ? CFArrayGetValueAtIndex(atts, 0) : NULL;
    BOOL key = !(a && CFDictionaryContainsKey(a, kCMSampleAttachmentKey_NotSync));
    if (!written) {
        CMFormatDescriptionRef fd = CMSampleBufferGetFormatDescription(sb);
        const uint8_t *sps, *pps; size_t sl, pl;
        if (!fd || CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fd, 0, &sps, &sl, NULL, NULL) ||
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fd, 1, &pps, &pl, NULL, NULL)) return NO;
        if (fwrite("IPDS", 1, 4, out) != 4 || !put16(W) || !put16(H) ||
            !put16(sl) || fwrite(sps, 1, sl, out) != sl ||
            !put16(pl) || fwrite(pps, 1, pl, out) != pl) return NO;
    }
    CMBlockBufferRef bb = CMSampleBufferGetDataBuffer(sb);
    size_t len = bb ? CMBlockBufferGetDataLength(bb) : 0;
    if (!len || len > UINT32_MAX) return NO;
    uint8_t *data = malloc(len);
    uint8_t header[5] = {len >> 24, len >> 16, len >> 8, len, key};
    BOOL ok = data && CMBlockBufferCopyDataBytes(bb, 0, len, data) == noErr &&
              fwrite(header, 1, sizeof(header), out) == sizeof(header) &&
              fwrite(data, 1, len, out) == len && fflush(out) == 0;
    free(data);
    return ok;
}

static void encoded(void *ref, void *frameRef, OSStatus st, VTEncodeInfoFlags f, CMSampleBufferRef sb) {
    if (failed) return;
    if (st != noErr || !sb) {
        fprintf(stderr, "encode %d failed: %d\n", written, (int)st);
        failed = YES;
    } else if (!writeFrame(sb)) {
        fprintf(stderr, "failed to write frame %d\n", written);
        failed = YES;
    } else {
        written++;
    }
}

static void draw(CGContextRef c, int i) {
    BOOL dark = (i / 150) % 2; // a full-screen change every 2.5 s (a theme switch, a new app in front)
    CGFloat bg = dark ? 0.12 : 0.93, fg = dark ? 0.9 : 0.1;
    CGContextSetRGBFillColor(c, bg, bg, bg + 0.03, 1);
    CGContextFillRect(c, CGRectMake(0, 0, W, H));
    // a window with scrolling text (text is what a desktop mostly is)
    CGRect win = CGRectMake(120 + (i % 300), 80, 1100, 1000);
    CGContextSetRGBFillColor(c, dark ? 0.18 : 1, dark ? 0.18 : 1, dark ? 0.2 : 1, 1);
    CGContextFillRect(c, win);
    CGContextSetRGBFillColor(c, 0.3, 0.5, 0.9, 1);
    CGContextFillRect(c, CGRectMake(win.origin.x, win.origin.y + win.size.height - 40, win.size.width, 40));
    CTFontRef font = CTFontCreateWithName(CFSTR("Menlo"), 20, NULL);
    CGColorRef col = CGColorCreateGenericRGB(fg, fg, fg, 1);
    NSDictionary *attr = @{(id)kCTFontAttributeName: (__bridge id)font, (id)kCTForegroundColorAttributeName: (__bridge id)col};
    CGContextSaveGState(c);
    CGContextClipToRect(c, CGRectInset(win, 10, 45));
    int scroll = i * 3;
    for (int l = 0; l < 45; l++) {
        int line = l + scroll / 24;
        NSString *s = [NSString stringWithFormat:@"%5d  let frame_%d = encode(capture(display), bitrate: %d); // latency %d.%d ms", line, line % 97, (line * 37) % 9000, line % 30, line % 10];
        CFAttributedStringRef as = CFAttributedStringCreate(NULL, (__bridge CFStringRef)s, (__bridge CFDictionaryRef)attr);
        CTLineRef tl = CTLineCreateWithAttributedString(as);
        CGContextSetTextPosition(c, win.origin.x + 20, win.origin.y + win.size.height - 70 - l * 24 + scroll % 24);
        CTLineDraw(tl, c);
        CFRelease(tl); CFRelease(as);
    }
    CGContextRestoreGState(c);
    CGColorRelease(col);
    CFRelease(font);
    // the pointer
    CGContextSetRGBFillColor(c, 1, 0.2, 0.2, 1);
    CGContextFillEllipseInRect(c, CGRectMake(200 + (i * 11) % 1300, 300 + (i * 5) % 700, 24, 24));
}

int main(int argc, char **argv) {
    @autoreleasepool {
        int kbps = argc > 1 ? atoi(argv[1]) : 8000;
        if (argc > 3) sscanf(argv[3], "%dx%d", &W, &H);
        NSDictionary *spec = @{(__bridge NSString *)kVTVideoEncoderSpecification_EnableLowLatencyRateControl: @YES};
        VTCompressionSessionRef e;
        OSStatus st = VTCompressionSessionCreate(NULL, W, H, kCMVideoCodecType_H264, (__bridge CFDictionaryRef)spec, NULL, NULL, encoded, NULL, &e);
        if (st) { fprintf(stderr, "VTCompressionSessionCreate %d\n", (int)st); return 1; }
        out = fopen(argc > 2 ? argv[2] : "sample.ipds", "wb");
        if (!out) { perror("open"); return 1; }
        ipdConfigureEncoder(e, FPS, kbps, YES);
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        for (int i = 0; i < N; i++) {
            CVPixelBufferRef pb;
            NSDictionary *attrs = @{(id)kCVPixelBufferIOSurfacePropertiesKey: @{}};
            // We draw in BGRA. The host uses the pixel format supplied by ScreenCaptureKit.
            CVPixelBufferCreate(NULL, W, H, kCVPixelFormatType_32BGRA, (__bridge CFDictionaryRef)attrs, &pb);
            CVPixelBufferLockBaseAddress(pb, 0);
            CGContextRef c = CGBitmapContextCreate(CVPixelBufferGetBaseAddress(pb), W, H, 8, CVPixelBufferGetBytesPerRow(pb), cs,
                                                   kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little);
            CGContextScaleCTM(c, W / 1664.0, H / 1248.0); // the same picture at every size
            draw(c, i);
            CGContextRelease(c);
            CVPixelBufferUnlockBaseAddress(pb, 0);
            NSDictionary *props = i % 150 == 0 ? @{(id)kVTEncodeFrameOptionKey_ForceKeyFrame: @YES} : nil; // as after a loss / a request
            st = VTCompressionSessionEncodeFrame(e, pb, CMTimeMake(i, FPS), CMTimeMake(1, FPS), (__bridge CFDictionaryRef)props, NULL, NULL);
            CVPixelBufferRelease(pb);
            if (st) { fprintf(stderr, "EncodeFrame %d failed: %d\n", i, (int)st); break; }
            st = VTCompressionSessionCompleteFrames(e, CMTimeMake(i, FPS)); // one at a time, like the host
            if (st) { fprintf(stderr, "CompleteFrames %d failed: %d\n", i, (int)st); break; }
            if (failed) break;
        }
        VTCompressionSessionInvalidate(e);
        CFRelease(e);
        CGColorSpaceRelease(cs);
        long size = ftell(out);
        if (fclose(out)) { perror("close"); failed = YES; }
        double mbps = written ? size * 8.0 * FPS / written / 1e6 : 0;
        printf("%d frames, %.1f Mbit/s average\n", written, mbps);
        return st || failed || written != N ? 1 : 0;
    }
}

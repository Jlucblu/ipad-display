// How long the iPad's hardware decoder takes per frame (backlog 10.1): decodes a sample written by
// host/macos/stream-sample.sh with VideoToolbox, as fast as it can and then paced at 60 fps (the decoder
// may clock down between frames), and prints the times for keyframes and P-frames.
// Build: make -C client decode-bench; run on the iPad over SSH: decode-bench sample.ipds
// Run it while the app is not streaming: they share the decoder.
#import <Foundation/Foundation.h>
#import <VideoToolbox/VideoToolbox.h>
#import <CoreMedia/CoreMedia.h>
#include <mach/mach_time.h>

typedef struct { uint8_t *data; uint32_t len; bool key; } Frame;

static double now(void) {
    static mach_timebase_info_data_t tb;
    if (!tb.denom) mach_timebase_info(&tb);
    return mach_absolute_time() * (double)tb.numer / tb.denom / 1e6; // ms
}

static int cmp(const void *a, const void *b) { double x = *(const double *)a, y = *(const double *)b; return x < y ? -1 : x > y; }
static void report(const char *what, double *v, int n) {
    if (!n) return;
    qsort(v, n, sizeof *v, cmp);
    double sum = 0; for (int i = 0; i < n; i++) sum += v[i];
    printf("  %-9s %4d frames: median %5.1f ms, p95 %5.1f, max %5.1f, mean %5.1f\n", what, n, v[n / 2], v[n * 95 / 100], v[n - 1], sum / n);
}

static volatile int failures;
static void decoded(void *ref, void *fr, OSStatus st, VTDecodeInfoFlags f, CVImageBufferRef img, CMTime pts, CMTime dur) {
    if (st != noErr || !img) failures++;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc < 2) { fprintf(stderr, "usage: decode-bench sample.ipds\n"); return 2; }
        NSData *file = [NSData dataWithContentsOfFile:@(argv[1])];
        const uint8_t *p = file.bytes, *end = p + file.length;
        if (file.length < 10 || memcmp(p, "IPDS", 4)) { fprintf(stderr, "not a sample\n"); return 1; }
        int w = p[4] << 8 | p[5], h = p[6] << 8 | p[7];
        p += 8;
        size_t sl = p[0] << 8 | p[1]; const uint8_t *sps = p + 2; p += 2 + sl;
        size_t pl = p[0] << 8 | p[1]; const uint8_t *pps = p + 2; p += 2 + pl;
        Frame *frames = calloc(4096, sizeof *frames);
        int n = 0;
        while (p + 5 <= end && n < 4096) {
            uint32_t len = (uint32_t)p[0] << 24 | p[1] << 16 | p[2] << 8 | p[3];
            if (p + 5 + len > end) break;
            frames[n++] = (Frame){(uint8_t *)p + 5, len, p[4] != 0};
            p += 5 + len;
        }
        const uint8_t *sets[2] = {sps, pps};
        size_t sizes[2] = {sl, pl};
        CMVideoFormatDescriptionRef fmt;
        if (CMVideoFormatDescriptionCreateFromH264ParameterSets(NULL, 2, sets, sizes, 4, &fmt)) { fprintf(stderr, "bad SPS/PPS\n"); return 1; }
        printf("%s: %dx%d, %d frames\n", argv[1], w, h, n);

        for (int pass = 0; pass < 2; pass++) {
            VTDecompressionOutputCallbackRecord cb = {decoded, NULL};
            VTDecompressionSessionRef d;
            OSStatus st = VTDecompressionSessionCreate(NULL, fmt, NULL, NULL, &cb, &d);
            if (st) { fprintf(stderr, "VTDecompressionSessionCreate %d\n", (int)st); return 1; }
            double *key = calloc(n, sizeof(double)), *pf = calloc(n, sizeof(double));
            int nk = 0, np = 0;
            size_t keyBytes = 0, pBytes = 0;
            double t0 = now();
            for (int i = 0; i < n; i++) {
                if (pass == 1) { double due = t0 + i * 1000.0 / 60; while (now() < due) usleep(200); }
                CMBlockBufferRef bb;
                CMBlockBufferCreateWithMemoryBlock(NULL, frames[i].data, frames[i].len, kCFAllocatorNull, NULL, 0, frames[i].len, 0, &bb);
                CMSampleBufferRef sb;
                size_t sz = frames[i].len;
                CMSampleBufferCreateReady(NULL, bb, fmt, 1, 0, NULL, 1, &sz, &sb);
                double t = now();
                VTDecodeInfoFlags info;
                st = VTDecompressionSessionDecodeFrame(d, sb, 0, NULL, &info); // synchronous: the callback has run on return
                double dt = now() - t;
                if (st) failures++;
                if (frames[i].key) { key[nk++] = dt; keyBytes += frames[i].len; } else { pf[np++] = dt; pBytes += frames[i].len; }
                CFRelease(sb); CFRelease(bb);
            }
            printf("%s (%.1f s):\n", pass ? "paced at 60 fps" : "as fast as it can", (now() - t0) / 1000);
            report("keyframes", key, nk);
            report("P-frames", pf, np);
            if (pass == 0) printf("  sizes: keyframes %zu KB average, P-frames %zu KB average\n", nk ? keyBytes / nk / 1024 : 0, np ? pBytes / np / 1024 : 0);
            free(key); free(pf);
            VTDecompressionSessionInvalidate(d);
            CFRelease(d);
        }
        if (failures) printf("decode failures: %d\n", failures);
    }
    return 0;
}

// The audio jitter buffer (common/IPDJitter.c): bursts are absorbed by playing slightly faster, not by
// throwing audio away.
#include "IPDJitter.h"
#include <math.h>
#include <stdio.h>
#include <stdlib.h>

static int failures;
#define CHECK(c, ...) do { if (!(c)) { failures++; printf("FAIL %s:%d: ", __FILE__, __LINE__); printf(__VA_ARGS__); printf("\n"); } } while (0)

enum { RATE = 48000, CH = 2, MS = RATE / 1000 * CH /* samples per ms */, BLOCK = 256 /* frames per render */ };

// a triangle wave stepping by exactly 1 per frame (0..16384..0): continuous, so a skip, a repeat or a click
// shows as a step other than ±1 (or, while speeding up, more than 1.02)
static uint64_t produced;
static int16_t tri(uint64_t k) { int v = (int)((k + 16384) % 32768) - 16384; return (int16_t)(v < 0 ? -v : v); }
static void feed(IPDJitter *j, int ms) {
    int16_t buf[MS * 10];
    while (ms > 0) {
        int n = ms >= 10 ? 10 : ms;
        for (int i = 0; i < n * MS / CH; i++) {
            int16_t v = tri(produced++);
            buf[i * CH] = v; buf[i * CH + 1] = v;
        }
        CHECK(ipd_jitter_write(j, buf, (uint64_t)n * MS), "write refused");
        ms -= n;
    }
}
static int16_t out[BLOCK * CH];
static void render(IPDJitter *j) { ipd_jitter_read(j, out, BLOCK); }
static double fillMs(IPDJitter *j) { return ipd_jitter_fill(j) / (double)MS; }

// steady stream at the target: plays every sample, in order, nothing skipped or sped up
static void steady(void) {
    IPDJitter *j = ipd_jitter_new(RATE, CH);
    produced = 0;
    feed(j, 1);
    feed(j, 40);
    int prev = -1;
    for (int b = 0; b < 1200; b++) {
        feed(j, b % 3 != 2 ? 5 : 6); // 16 ms per 3 renders of 256 frames: exactly the playback rate
        render(j);
        for (int i = 0; i < BLOCK; i++) {
            int v = out[i * CH];
            if (prev < 0 && v == 0) continue; // priming
            if (prev >= 0 && abs(v - prev) != 1) { CHECK(0, "steady: render %d frame %d is %d after %d", b, i, v, prev); b = 1200; break; }
            prev = v;
        }
    }
    IPDJitterStats s = ipd_jitter_take_stats(j, RATE);
    CHECK(s.skips == 0 && s.speedups == 0 && s.underruns == 0, "steady: %u skips %u speedups %u underruns", s.skips, s.speedups, s.underruns);
    ipd_jitter_free(j);
}

// a 100 ms burst on top of the target: caught up by playing faster, nothing thrown away, the output stays
// continuous (each sample at most a little above the one before), and the fill comes back to the target
static void burst(void) {
    IPDJitter *j = ipd_jitter_new(RATE, CH);
    produced = 0;
    feed(j, 30);
    render(j);
    feed(j, 100);
    int prev = -1, maxStep = 0, back = -1;
    for (int b = 0; b < 2000; b++) {
        render(j);
        for (int i = 0; i < BLOCK; i++) {
            int v = out[i * CH];
            CHECK(out[i * CH + 1] == v, "burst: channels differ");
            if (prev >= 0 && abs(v - prev) > maxStep) maxStep = abs(v - prev);
            prev = v;
        }
        // keep the producer at the nominal rate: 5.33 ms per render
        if (b % 3 != 2) feed(j, 5); else feed(j, 6);
        if (back < 0 && fillMs(j) <= 40) back = b;
    }
    IPDJitterStats s = ipd_jitter_take_stats(j, RATE);
    CHECK(s.skips == 0, "burst: %u skips (%.0f ms)", s.skips, s.skippedMs);
    CHECK(s.speedups >= 1, "burst: no speed-up");
    CHECK(s.caughtMs > 60, "burst: caught up only %.0f ms", s.caughtMs);
    CHECK(maxStep <= 2, "burst: a jump of %d samples in the output", maxStep);
    CHECK(back > 0, "burst: the fill never came back (%.0f ms)", fillMs(j));
    // about 2 %: 100 ms takes ~5 s = ~940 renders; not instant, not glacial
    CHECK(back > 400 && back < 1500, "burst: back to the target after %d renders", back);
    ipd_jitter_free(j);
}

// a surplus past the slack (hundreds of ms) is still cut at once: latency must not stay huge
static void huge(void) {
    IPDJitter *j = ipd_jitter_new(RATE, CH);
    produced = 0;
    feed(j, 30);
    render(j);
    feed(j, 300);
    render(j);
    IPDJitterStats s = ipd_jitter_take_stats(j, RATE);
    CHECK(s.skips == 1, "huge: %u skips", s.skips);
    CHECK(fillMs(j) < 60, "huge: still %.0f ms queued", fillMs(j));
    ipd_jitter_free(j);
}

// underrun: silence, then waits for the (now larger) target before playing again
static void underrun(void) {
    IPDJitter *j = ipd_jitter_new(RATE, CH);
    produced = 0;
    feed(j, 30);
    for (int b = 0; b < 6; b++) render(j); // 32 ms played, 30 ms queued: runs dry in the 6th
    IPDJitterStats s = ipd_jitter_take_stats(j, RATE);
    CHECK(s.underruns == 1, "underrun: %u", s.underruns);
    CHECK(fabs(s.targetMs - 40) < 0.5, "underrun: target %.1f ms", s.targetMs);
    feed(j, 30);
    render(j);
    CHECK(out[0] == 0 && out[BLOCK * CH - 1] == 0, "underrun: played before the target was queued");
    feed(j, 15);
    render(j);
    CHECK(out[BLOCK * CH - 1] != 0, "underrun: still silent with 45 ms queued");
    ipd_jitter_free(j);
}

// a pure tone sped up stays a clean tone: no clicks (sample-to-sample change bounded by the tone's own)
static void tone(void) {
    IPDJitter *j = ipd_jitter_new(RATE, CH);
    int16_t buf[MS * 10];
    double ph = 0, w = 2 * M_PI * 1000.0 / RATE;
    int maxD = 0, prev = 0, first = 1;
    for (int b = 0; b < 600; b++) {
        int n = b == 0 ? 130 : (b % 3 != 2 ? 5 : 6);
        while (n > 0) {
            int k = n >= 10 ? 10 : n;
            for (int i = 0; i < k * MS / CH; i++) { int16_t v = (int16_t)(sin(ph) * 10000); ph += w; buf[i * CH] = buf[i * CH + 1] = v; }
            ipd_jitter_write(j, buf, (uint64_t)k * MS);
            n -= k;
        }
        render(j);
        for (int i = 0; i < BLOCK; i++) {
            int v = out[i * CH];
            if (!first && abs(v - prev) > maxD) maxD = abs(v - prev);
            prev = v; first = 0;
        }
    }
    IPDJitterStats s = ipd_jitter_take_stats(j, RATE);
    // 1 kHz at 10000 changes by at most 10000·w ≈ 1309 per sample; 2 % faster ≈ 1335
    CHECK(maxD < 1400, "tone: a click of %d", maxD);
    CHECK(s.speedups >= 1 && s.skips == 0, "tone: %u speed-ups, %u skips", s.speedups, s.skips);
    ipd_jitter_free(j);
}

// Opposite full-scale transitions in both channels exercise both signs of the product.
static void extremes(void) {
    IPDJitter *j = ipd_jitter_new(RATE, CH);
    int16_t buf[60 * MS];
    for (int i = 0; i < 60 * MS / CH; i++) {
        buf[i * CH] = i & 1 ? INT16_MAX : INT16_MIN;
        buf[i * CH + 1] = i & 1 ? INT16_MIN : INT16_MAX;
    }
    CHECK(ipd_jitter_write(j, buf, 60 * MS), "extremes: write refused");
    render(j);
    CHECK(ipd_jitter_take_stats(j, RATE).speedups == 1, "extremes: no speed-up");
    for (int i = 0; i < BLOCK; i++) {
        uint32_t pos = i * 66847u;
        int64_t f = pos & 0xffff;
        for (int c = 0; c < CH; c++) {
            int k = (pos >> 16) * CH + c;
            int expected = (int)((buf[k] * (65536 - f) + buf[k + CH] * f) >> 16);
            CHECK(out[i * CH + c] == expected, "extremes: frame %d channel %d", i, c);
        }
    }
    ipd_jitter_free(j);
}

int main(void) {
    extremes();
    steady(); burst(); huge(); underrun(); tone();
    printf(failures ? "jitter: %d FAILED\n" : "jitter: all passed\n", failures);
    return failures != 0;
}

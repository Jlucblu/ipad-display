// Jitter buffer for streamed audio: a lock-free single-producer / single-consumer ring of s16 samples,
// read by the audio render callback. Wi-Fi delivers in bursts (nothing for 100 ms, then everything at
// once), so the reader keeps a target fill and corrects both ways:
//  - underrun: play silence until the target is queued again, and raise the target (up to 200 ms);
//  - surplus: play about 2 % faster (linear interpolation) until the fill is back at the target, which
//    is inaudible, instead of throwing a chunk away; only a surplus over 150 ms is still cut at once.
// The target drops back by 10 ms after each 10 s without an underrun (down to 30 ms).
#pragma once
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>

typedef struct {
    int16_t *buf;
    uint64_t cap;
    _Atomic uint64_t w, r;
    uint32_t channels;
    // touched only by the reader; sample counts include all channels
    uint64_t target, targetMin, targetMax, step, catchUp, slack, calmLimit, calm;
    bool priming, fast;
    uint32_t pos; // fractional read position between buf[r] and the next frame, 16.16
    // diagnostics, taken by ipd_jitter_take_stats
    _Atomic uint32_t underruns, skips, speedups;
    _Atomic uint64_t statsTarget;
    _Atomic uint64_t skipped, caught; // samples thrown away / saved by playing faster
} IPDJitter;

typedef struct {
    uint32_t underruns, skips, speedups;
    double skippedMs, caughtMs, targetMs;
} IPDJitterStats;

IPDJitter *ipd_jitter_new(uint32_t rate, uint32_t channels);
void ipd_jitter_free(IPDJitter *j);
// Writer: queues n samples (interleaved); false when there is no room (the chunk is dropped).
bool ipd_jitter_write(IPDJitter *j, const int16_t *src, uint64_t n);
// Reader: fills `frames` frames of output.
void ipd_jitter_read(IPDJitter *j, int16_t *out, uint32_t frames);
// Samples queued now.
uint64_t ipd_jitter_fill(IPDJitter *j);
// Counters since the last call (reset), and the current target.
IPDJitterStats ipd_jitter_take_stats(IPDJitter *j, uint32_t rate);

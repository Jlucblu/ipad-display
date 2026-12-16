#include "IPDJitter.h"
#include <stdlib.h>
#include <string.h>

static const double kTargetMinSec = 0.030, kTargetMaxSec = 0.200, kTargetStepSec = 0.010;
static const double kCatchUpSec = 0.020; // surplus that starts playing faster
static const double kSlackSec = 0.150;   // surplus that is cut at once
static const double kCalmSec = 10.0;
static const uint32_t kFastStep = 66847; // 1.02 in 16.16: 2 % faster, ~1/3 semitone, 20 ms caught up per second

IPDJitter *ipd_jitter_new(uint32_t rate, uint32_t channels) {
    if (!rate || !channels) return NULL;
    IPDJitter *j = calloc(1, sizeof *j);
    if (!j) return NULL;
    j->channels = channels;
    j->cap = (uint64_t)rate * channels; // one second
    j->buf = calloc(j->cap, sizeof(int16_t));
    if (!j->buf) { free(j); return NULL; }
    j->targetMin = j->target = (uint64_t)(rate * kTargetMinSec) * channels;
    j->targetMax = (uint64_t)(rate * kTargetMaxSec) * channels;
    j->step = (uint64_t)(rate * kTargetStepSec) * channels;
    j->catchUp = (uint64_t)(rate * kCatchUpSec) * channels;
    j->slack = (uint64_t)(rate * kSlackSec) * channels;
    j->calmLimit = (uint64_t)(rate * kCalmSec) * channels;
    j->priming = true;
    return j;
}

void ipd_jitter_free(IPDJitter *j) {
    if (!j) return;
    free(j->buf);
    free(j);
}

bool ipd_jitter_write(IPDJitter *j, const int16_t *src, uint64_t n) {
    uint64_t w = atomic_load_explicit(&j->w, memory_order_relaxed);
    uint64_t r = atomic_load_explicit(&j->r, memory_order_acquire);
    if (n > j->cap - (w - r)) return false;
    for (uint64_t i = 0; i < n; i++) j->buf[(w + i) % j->cap] = src[i];
    atomic_store_explicit(&j->w, w + n, memory_order_release);
    return true;
}

uint64_t ipd_jitter_fill(IPDJitter *j) {
    return atomic_load_explicit(&j->w, memory_order_acquire) - atomic_load_explicit(&j->r, memory_order_acquire);
}

void ipd_jitter_read(IPDJitter *j, int16_t *out, uint32_t frames) {
    uint32_t ch = j->channels;
    uint64_t need = (uint64_t)frames * ch;
    uint64_t w = atomic_load_explicit(&j->w, memory_order_acquire);
    uint64_t r = atomic_load_explicit(&j->r, memory_order_relaxed);
    uint64_t fill = w - r;
    if (j->priming) {
        if (fill < j->target) { memset(out, 0, need * sizeof(int16_t)); return; }
        j->priming = false;
    }
    if (fill > j->target + j->slack) { // far behind: cut
        atomic_fetch_add_explicit(&j->skips, 1, memory_order_relaxed);
        atomic_fetch_add_explicit(&j->skipped, fill - j->target, memory_order_relaxed);
        r = w - j->target; fill = j->target; j->pos = 0; j->fast = false;
    }
    if (!j->fast && fill > j->target + j->catchUp) {
        j->fast = true;
        atomic_fetch_add_explicit(&j->speedups, 1, memory_order_relaxed);
    } else if (j->fast && fill <= j->target) {
        j->fast = false;
    }
    uint32_t inc = j->fast ? kFastStep : 65536;
    uint64_t avail = fill / ch; // frames
    uint64_t pos = j->pos;      // 16.16, frames from r
    uint32_t i = 0;
    for (; i < frames; i++) {
        uint64_t k = pos >> 16;
        uint32_t f = (uint32_t)(pos & 0xffff);
        if (k + (f ? 1 : 0) >= avail) break;
        if (!f) {
            for (uint32_t c = 0; c < ch; c++) out[i * ch + c] = j->buf[(r + k * ch + c) % j->cap];
        } else {
            for (uint32_t c = 0; c < ch; c++) {
                int32_t x = j->buf[(r + k * ch + c) % j->cap], y = j->buf[(r + (k + 1) * ch + c) % j->cap];
                out[i * ch + c] = (int16_t)(x + (((y - x) * (int32_t)f) >> 16));
            }
        }
        pos += inc;
    }
    uint64_t used = (pos >> 16) * ch;
    if (used > fill) used = fill;
    if (j->fast && used > (uint64_t)i * ch) atomic_fetch_add_explicit(&j->caught, used - (uint64_t)i * ch, memory_order_relaxed);
    j->pos = (uint32_t)(pos & 0xffff);
    if (i < frames) {
        memset(out + (uint64_t)i * ch, 0, (need - (uint64_t)i * ch) * sizeof(int16_t));
        used = fill; // whatever was left is spent
        j->pos = 0;
        j->fast = false;
        j->priming = true; // underrun: wait for the buffer to refill, and keep a bigger cushion
        atomic_fetch_add_explicit(&j->underruns, 1, memory_order_relaxed);
        if (j->target + j->step <= j->targetMax) j->target += j->step;
        j->calm = 0;
    } else if ((j->calm += need) >= j->calmLimit) {
        j->calm = 0;
        if (j->target >= j->targetMin + j->step) j->target -= j->step;
    }
    atomic_store_explicit(&j->r, r + used, memory_order_release);
}

IPDJitterStats ipd_jitter_take_stats(IPDJitter *j, uint32_t rate) {
    double perMs = rate * j->channels / 1000.0;
    IPDJitterStats s = {
        .underruns = atomic_exchange(&j->underruns, 0),
        .skips = atomic_exchange(&j->skips, 0),
        .speedups = atomic_exchange(&j->speedups, 0),
    };
    s.skippedMs = atomic_exchange(&j->skipped, 0) / perMs;
    s.caughtMs = atomic_exchange(&j->caught, 0) / perMs;
    s.targetMs = j->target / perMs;
    return s;
}

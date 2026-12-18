#include "IPDReassembly.h"

#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static const double kNackAfter = 0.020;   // ask for missing chunks after this long
static const double kNackEvery = 0.040;
static const double kGiveUpAfter = 0.150; // then drop the frame and wait for a keyframe
static const int kNacks = 3;
// a gap of at most this many frames that showed late (datagrams held back by the radio) is waited for
// from when it showed; a longer one is a blackout
static const uint32_t kShortGapFrames = 8;
// A keyframe is tens of times larger, so it is the frame a Wi-Fi blackout hits most often, and losing
// it starts the wait over: it gets more time and more NACKs (within 32 slots at 60 fps).
static const double kKeyGiveUpAfter = 0.400;
static const int kKeyNacks = 6;
// Keyframe requests: at most this often (each one makes the host send a keyframe and counts as a lost
// frame for its rate control).
static const double kKeyRequestEvery = 0.300;

// a frame no datagram of arrived, though a newer one did: asked for whole (a NACK listing no chunks)
typedef struct {
    bool used;
    uint32_t frameId;
    int nacks;
    double firstAt, nackAt;
} Whole;

typedef struct {
    bool used;
    uint32_t frameId;
    uint16_t count, have;
    uint8_t flags;
    uint32_t length;
    uint8_t *got, *data, *parity, *parityGot;
    uint16_t *parityLen;
    double firstAt, nackAt;
    int nacks;
} Slot;

struct IPDReasm {
    IPDReasmSink sink;
    Slot slots[IPD_UDP_SLOTS];
    bool haveNext;
    uint32_t next;
    double nextSince, lastDelivered, lastResync;
    double videoSince; // the first video datagram since a frame last went to the screen
    uint32_t videoSeen; // video datagrams since the last frame went to the screen
    bool waitKey;       // a frame was lost: only a keyframe (and the frames after it) may follow
    double lastRequest;
    bool videoSinceRequest;
    bool haveNewest;
    uint32_t newest; // the newest frame a datagram arrived of
    bool gapShown;   // a datagram of a frame after the one due next has arrived since it became due…
    double gapSince; // …first at this time: the wait for the frame due counts from here
    Whole whole[IPD_UDP_SLOTS];
};

static uint16_t rd16(const uint8_t *p) { return (uint16_t)(p[0] << 8 | p[1]); }
static uint32_t rd32(const uint8_t *p) { return (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 | p[3]; }

static void say(IPDReasm *r, const char *fmt, ...) {
    if (!r->sink.log) return;
    char b[256];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(b, sizeof b, fmt, ap);
    va_end(ap);
    r->sink.log(r->sink.ctx, b);
}

static void slotFree(Slot *s) {
    free(s->got); free(s->data); free(s->parity); free(s->parityGot); free(s->parityLen);
    memset(s, 0, sizeof *s);
}

static void slotReset(Slot *s, uint32_t id, uint16_t count, uint8_t flags, uint32_t length, double t) {
    slotFree(s);
    uint16_t groups = (uint16_t)((count + IPD_UDP_GROUP - 1) / IPD_UDP_GROUP);
    *s = (Slot){.used = true, .frameId = id, .count = count, .flags = flags, .length = length, .firstAt = t};
    s->got = calloc(count, 1);
    s->data = calloc(count, IPD_UDP_CHUNK);
    s->parity = calloc(groups, IPD_UDP_CHUNK);
    s->parityGot = calloc(groups, 1);
    s->parityLen = calloc(groups, sizeof(uint16_t));
}

static size_t chunkLen(const Slot *s, uint16_t i) {
    return i + 1 < s->count ? IPD_UDP_CHUNK : s->length - (size_t)(s->count - 1) * IPD_UDP_CHUNK;
}

// One missing chunk in a group plus its parity: rebuild it by XOR.
static void slotRepair(Slot *s, uint16_t group) {
    uint16_t first = (uint16_t)(group * IPD_UDP_GROUP), missing = UINT16_MAX, lost = 0;
    uint16_t n = (uint16_t)(s->count - first < IPD_UDP_GROUP ? s->count - first : IPD_UDP_GROUP);
    if (!s->parityGot[group]) return;
    for (uint16_t i = first; i < first + n; i++) if (!s->got[i]) { missing = i; lost++; }
    if (lost != 1) return;
    uint8_t *dst = s->data + (size_t)missing * IPD_UDP_CHUNK;
    size_t plen = s->parityLen[group];
    memcpy(dst, s->parity + (size_t)group * IPD_UDP_CHUNK, plen);
    for (uint16_t i = first; i < first + n; i++) {
        if (i == missing) continue;
        const uint8_t *src = s->data + (size_t)i * IPD_UDP_CHUNK;
        size_t len = chunkLen(s, i) < plen ? chunkLen(s, i) : plen;
        for (size_t k = 0; k < len; k++) dst[k] ^= src[k];
    }
    s->got[missing] = 1;
    s->have++;
}

IPDReasm *ipd_reasm_new(IPDReasmSink sink, double now) {
    IPDReasm *r = calloc(1, sizeof *r);
    r->sink = sink;
    r->nextSince = r->lastDelivered = now;
    r->lastRequest = now; // the host starts with a keyframe anyway
    return r;
}

void ipd_reasm_free(IPDReasm *r) {
    if (!r) return;
    for (int i = 0; i < IPD_UDP_SLOTS; i++) slotFree(&r->slots[i]);
    free(r);
}

static bool waiting(const IPDReasm *r) { return !r->haveNext || r->waitKey; }

// A frame that needs nothing lost to decode: a keyframe, or a recovery frame (flags bit 2: the host's
// encoder refers it to a long-term reference the client has shown). Either ends a wait and may jump a gap.
static bool restartPoint(uint8_t flags) { return flags & (IPD_FLAG_KEY | IPD_FLAG_RECOVERY); }

// an incomplete keyframe older than id (the frames after it are worth keeping while it completes)
static bool keyPendingBefore(const IPDReasm *r, uint32_t id) {
    for (int i = 0; i < IPD_UDP_SLOTS; i++) {
        const Slot *s = &r->slots[i];
        if (s->used && restartPoint(s->flags) && (int32_t)(s->frameId - id) < 0) return true;
    }
    return false;
}

void ipd_reasm_datagram(IPDReasm *r, const uint8_t *b, size_t bl, double t) {
    if (!b || bl == 0) return;
    if (!((b[0] == 1 && bl > 14) || (b[0] == 2 && bl > 16))) return;
    r->videoSinceRequest = true;
    uint32_t id = rd32(b + 1), length = rd32(b + 10);
    uint16_t idx = rd16(b + 5), count = rd16(b + 7);
    uint8_t flags = b[9];
    if (r->haveNext && (int32_t)(id - r->next) < 0) return; // older than what was shown
    // the watchdog counts video still to show (a late parity of a shown frame is not), from its first datagram:
    // not from the session start (the virtual display takes ~2 s) or across a static screen
    if (r->videoSeen++ == 0) r->videoSince = t;
    if (!count || count > IPD_UDP_MAX_CHUNKS || idx >= count) return;
    // the length must need exactly `count` chunks
    if (length > (uint32_t)count * IPD_UDP_CHUNK || (count > 1 && length <= (uint32_t)(count - 1) * IPD_UDP_CHUNK)) return;
    if (!r->haveNewest || (int32_t)(id - r->newest) > 0) { r->newest = id; r->haveNewest = true; }
    Slot *s = &r->slots[id % IPD_UDP_SLOTS];
    if (s->used && s->frameId != id) {
        if ((int32_t)(id - s->frameId) < 0) return; // a stale datagram must not evict a newer frame
        slotFree(s);
    }
    if (!s->used) slotReset(s, id, count, flags, length, t);
    else if (s->count != count || s->length != length || s->flags != flags) return; // contradicts the frame
    if (b[0] == 1) {
        size_t n = bl - 14;
        if (n != chunkLen(s, idx)) return;
        if (!s->got[idx]) {
            memcpy(s->data + (size_t)idx * IPD_UDP_CHUNK, b + 14, n);
            s->got[idx] = 1;
            s->have++;
        }
        slotRepair(s, (uint16_t)(idx / IPD_UDP_GROUP));
    } else {
        if (idx % IPD_UDP_GROUP) return; // a parity names the first chunk of its group
        uint16_t g = (uint16_t)(idx / IPD_UDP_GROUP);
        if (!s->parityGot[g]) {
            size_t plen = bl - 16 < IPD_UDP_CHUNK ? bl - 16 : IPD_UDP_CHUNK;
            memcpy(s->parity + (size_t)g * IPD_UDP_CHUNK, b + 16, plen);
            s->parityLen[g] = (uint16_t)plen;
            s->parityGot[g] = 1;
        }
        slotRepair(s, g);
    }
}

static void sendNack(IPDReasm *r, Slot *s) {
    uint16_t missing[48], n = 0;
    for (uint16_t i = 0; i < s->count && n < 48; i++)
        if (!s->got[i]) missing[n++] = i;
    if (n && r->sink.nack) r->sink.nack(r->sink.ctx, s->frameId, missing, n);
}

static void requestKeyframe(IPDReasm *r, double t) {
    if (t - r->lastRequest < kKeyRequestEvery) return;
    r->lastRequest = t;
    r->videoSinceRequest = false;
    if (r->sink.keyframeRequest) r->sink.keyframeRequest(r->sink.ctx);
}

// Frames that cannot be decoded any more: every non-keyframe with no incomplete keyframe before it.
static void dropUndecodable(IPDReasm *r) {
    for (int i = 0; i < IPD_UDP_SLOTS; i++) {
        Slot *s = &r->slots[i];
        if (s->used && !restartPoint(s->flags) && !keyPendingBefore(r, s->frameId)) slotFree(s);
    }
}

void ipd_reasm_tick(IPDReasm *r, double t) {
    Slot *slots = r->slots;
    // deliver complete frames in order; a complete keyframe jumps over older gaps
    for (;;) {
        Slot *best = NULL;
        for (int i = 0; i < IPD_UDP_SLOTS; i++) {
            Slot *s = &slots[i];
            if (!s->used || s->have < s->count) continue;
            if (r->haveNext && !r->waitKey && s->frameId == r->next) { best = s; break; }
            if (restartPoint(s->flags) && (!r->haveNext || (int32_t)(s->frameId - r->next) >= 0) &&
                (!best || (int32_t)(s->frameId - best->frameId) > 0)) best = s;
        }
        if (!best) break;
        if (r->haveNext && best->frameId != r->next) {
            for (int i = 0; i < IPD_UDP_SLOTS; i++) // drop everything older than the keyframe
                if (slots[i].used && (int32_t)(slots[i].frameId - best->frameId) < 0) slotFree(&slots[i]);
        }
        if (restartPoint(best->flags)) {
            r->waitKey = false;
            r->lastRequest = t - kKeyRequestEvery; // the next loss may ask at once
        }
        if (r->sink.deliver) r->sink.deliver(r->sink.ctx, best->frameId, best->flags, best->data, best->length);
        r->next = best->frameId + 1;
        r->haveNext = true;
        r->nextSince = t;
        r->gapShown = false;
        r->lastDelivered = t;
        r->videoSeen = 0;
        slotFree(best);
    }

    // ask for missing chunks; give up on a keyframe that is too late
    bool newer = false, keyPending = false;
    for (int i = 0; i < IPD_UDP_SLOTS; i++) {
        Slot *s = &slots[i];
        if (!s->used) continue;
        bool key = restartPoint(s->flags);
        if (r->haveNext && (int32_t)(s->frameId - r->next) > 0) newer = true;
        if (s->have >= s->count) continue;
        if (key && waiting(r) && t - s->firstAt > kKeyGiveUpAfter) {
            say(r, "UDP keyframe %u lost — asking for another", s->frameId);
            slotFree(s);
            dropUndecodable(r);
            continue;
        }
        if (key) keyPending = true;
        // not worth a NACK while waiting, unless a keyframe before it is on its way (it may have overtaken it)
        if (!key && waiting(r) && !keyPendingBefore(r, s->frameId)) continue;
        int most = key ? kKeyNacks : kNacks;
        if (t - s->firstAt > kNackAfter && s->nacks < most && (s->nacks == 0 || t - s->nackAt > kNackEvery)) {
            sendNack(r, s);
            s->nacks++;
            s->nackAt = t;
        }
    }

    if (newer && !r->gapShown) { r->gapShown = true; r->gapSince = t; }

    // frames no datagram of arrived, though a newer one did: ask for each whole (the host sends all its chunks)
    if (r->haveNext && !r->waitKey && r->haveNewest) {
        for (uint32_t id = r->next; (int32_t)(id - r->newest) < 0 && id - r->next < IPD_UDP_SLOTS; id++) {
            const Slot *s = &slots[id % IPD_UDP_SLOTS];
            if (s->used && s->frameId == id) continue;
            Whole *w = &r->whole[id % IPD_UDP_SLOTS];
            if (!w->used || w->frameId != id) *w = (Whole){.used = true, .frameId = id, .firstAt = t};
            if (t - w->firstAt > kNackAfter && w->nacks < kNacks && (w->nacks == 0 || t - w->nackAt > kNackEvery)) {
                if (r->sink.nack) r->sink.nack(r->sink.ctx, id, NULL, 0);
                w->nacks++;
                w->nackAt = t;
            }
        }
    }

    // the frame due next is late: give up on it and on everything that depends on it, ask for a keyframe
    if (r->haveNext && !r->waitKey && newer) {
        Slot *s = &slots[r->next % IPD_UDP_SLOTS];
        bool have = s->used && s->frameId == r->next;
        double patience = have && restartPoint(s->flags) ? kKeyGiveUpAfter : kGiveUpAfter;
        // from the later of: the frame before it shown, the gap first seen (datagrams the radio held back
        // come in a bunch; the missing frame still gets its NACKs)
        // — unless many frames are missing: after a blackout a recovery frame is quicker than repairs
        bool shortGap = r->haveNewest && r->newest - r->next <= kShortGapFrames;
        double since = shortGap && r->gapSince > r->nextSince ? r->gapSince : r->nextSince;
        if (t - since > patience) {
            char what[64];
            const Whole *w = &r->whole[r->next % IPD_UDP_SLOTS];
            if (have) snprintf(what, sizeof what, "%u of %u chunks, %d NACKs", s->have, s->count, s->nacks);
            else snprintf(what, sizeof what, "no datagram of it arrived, %d NACKs", w->used && w->frameId == r->next ? w->nacks : 0);
            say(r, "UDP frame %u lost (%s) — waiting for a recovery frame or keyframe", r->next, what);
            if (have) slotFree(s);
            r->next++;
            r->nextSince = t;
            r->gapShown = false;
            r->waitKey = true;
            dropUndecodable(r);
            if (r->sink.lost) r->sink.lost(r->sink.ctx);
            r->lastRequest = t - kKeyRequestEvery;
            requestKeyframe(r, t);
            return;
        }
    }

    // waiting, video arrives, but no keyframe is on its way: ask (again)
    if (waiting(r) && !keyPending && r->videoSinceRequest) requestKeyframe(r, t);

    // watchdog: video keeps arriving but nothing reached the screen for a second
    if (r->videoSeen > 30 && t - r->videoSince > 1.0 && t - r->lastResync > 1.0) {
        int used = 0;
        for (int i = 0; i < IPD_UDP_SLOTS; i++) if (slots[i].used) used++;
        say(r, "UDP: %u datagrams but no frame shown for %.1f s (next %u, %d slots%s)",
            r->videoSeen, t - r->videoSince, r->next, used, waiting(r) ? ", waiting for a keyframe" : " — resync");
        if (!waiting(r)) { // should not happen: start over from the next keyframe
            for (int i = 0; i < IPD_UDP_SLOTS; i++) slotFree(&slots[i]);
            r->haveNext = false;
            if (r->sink.lost) r->sink.lost(r->sink.ctx);
            requestKeyframe(r, t);
        }
        r->lastResync = t;
        r->videoSeen = 0;
    }
}

bool ipd_split_config(const uint8_t *d, size_t len, const uint8_t **sps, size_t *spsLen,
                      const uint8_t **pps, size_t *ppsLen, size_t *prefixLen) {
    if (len < 4) return false;
    size_t a = rd16(d);
    if (len < 2 + a + 2) return false;
    size_t b = rd16(d + 2 + a);
    if (len < 4 + a + b) return false;
    *sps = d + 2; *spsLen = a;
    *pps = d + 4 + a; *ppsLen = b;
    *prefixLen = 4 + a + b;
    return true;
}

bool ipd_keywait_frame(IPDKeyWait *w, bool haveFormat, uint8_t flags, double now, bool *request) {
    *request = false;
    bool key = flags & IPD_FLAG_KEY;
    // a recovery frame refers to frames a reset decoder no longer has
    bool restart = key || ((flags & IPD_FLAG_RECOVERY) && !w->needKeyframe);
    if (!haveFormat || (w->waiting && !restart)) {
        if (!key && now - w->lastRequest >= kKeyRequestEvery) {
            *request = true;
            w->lastRequest = now;
        }
        return false;
    }
    if (key) w->needKeyframe = false;
    if (w->waiting) w->lastRequest = -1e9; // the next wait may ask at once
    w->waiting = false;
    return true;
}

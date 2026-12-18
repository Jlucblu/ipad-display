// Tests for client/common/IPDReassembly.c: make -C client test
// Each test runs in its own process under AddressSanitizer + UBSan, so a crash fails one test only.
#include "IPDReassembly.h"

#include <errno.h>
#include <math.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

// ---------- checks ----------
static int g_fail;
#define CHECK(c, ...) do { if (!(c)) { g_fail++; fprintf(stderr, "    %s:%d: CHECK(%s) ", __FILE__, __LINE__, #c); \
    fprintf(stderr, __VA_ARGS__); fputc('\n', stderr); } } while (0)

// ---------- frames as the host sends them (host/src/udp.rs prepare_frame) ----------
static uint8_t byteOf(uint32_t id, size_t j) {
    uint32_t x = id * 2654435761u ^ (uint32_t)j * 40503u;
    x ^= x >> 13; x *= 0x5bd1e995u; x ^= x >> 15;
    return (uint8_t)x;
}
static const uint8_t kConfig[] = {0, 4, 'S', 'P', 'S', '!', 0, 3, 'P', 'P', 'S'};

// the payload of frame id: a keyframe starts with SPS/PPS
static uint8_t *payloadOf(uint32_t id, bool key, size_t len) {
    uint8_t *p = malloc(len ? len : 1);
    for (size_t j = 0; j < len; j++) p[j] = byteOf(id, j);
    if (key && len >= sizeof kConfig) memcpy(p, kConfig, sizeof kConfig);
    return p;
}

typedef struct { uint8_t *b; size_t n; bool parity; uint16_t idx; } Body;
typedef struct { Body *v; int n; } Bodies;

static void put16(uint8_t *p, uint16_t v) { p[0] = v >> 8; p[1] = (uint8_t)v; }
static void put32(uint8_t *p, uint32_t v) { p[0] = v >> 24; p[1] = (uint8_t)(v >> 16); p[2] = (uint8_t)(v >> 8); p[3] = (uint8_t)v; }

// chunks of a group, then its parity (a group of one chunk gets one too: a copy)
static Bodies packetizeF(uint32_t id, uint8_t flags, size_t len) {
    bool key = flags & 1;
    uint8_t *pay = payloadOf(id, key, len);
    int count = len ? (int)((len + IPD_UDP_CHUNK - 1) / IPD_UDP_CHUNK) : 1;
    Bodies out = {calloc((size_t)count * 2 + 2, sizeof(Body)), 0};
    for (int g = 0; g * IPD_UDP_GROUP < count; g++) {
        int first = g * IPD_UDP_GROUP, n = count - first < IPD_UDP_GROUP ? count - first : IPD_UDP_GROUP;
        size_t gbytes = 0;
        for (int i = first; i < first + n; i++) {
            size_t off = (size_t)i * IPD_UDP_CHUNK, cl = len - off < IPD_UDP_CHUNK ? len - off : IPD_UDP_CHUNK;
            if (!len) cl = 0;
            gbytes += cl;
            Body *b = &out.v[out.n++];
            b->n = 14 + cl; b->b = malloc(b->n); b->idx = (uint16_t)i;
            b->b[0] = 1; put32(b->b + 1, id); put16(b->b + 5, (uint16_t)i); put16(b->b + 7, (uint16_t)count);
            b->b[9] = flags; put32(b->b + 10, (uint32_t)len); memcpy(b->b + 14, pay + off, cl);
        }
        {
            size_t pl = gbytes < IPD_UDP_CHUNK ? gbytes : IPD_UDP_CHUNK;
            Body *b = &out.v[out.n++];
            b->n = 16 + pl; b->b = calloc(1, b->n); b->parity = true; b->idx = (uint16_t)first;
            b->b[0] = 2; put32(b->b + 1, id); put16(b->b + 5, (uint16_t)first); put16(b->b + 7, (uint16_t)count);
            b->b[9] = flags; put32(b->b + 10, (uint32_t)len); put16(b->b + 14, (uint16_t)n);
            for (int i = first; i < first + n; i++) {
                size_t off = (size_t)i * IPD_UDP_CHUNK, cl = len - off < IPD_UDP_CHUNK ? len - off : IPD_UDP_CHUNK;
                for (size_t k = 0; k < cl; k++) b->b[16 + k] ^= pay[off + k];
            }
        }
    }
    free(pay);
    return out;
}
static Bodies packetize(uint32_t id, bool key, size_t len) { return packetizeF(id, key ? 3 : 0, len); }
static void freeBodies(Bodies *bs) { for (int i = 0; i < bs->n; i++) free(bs->v[i].b); free(bs->v); bs->v = NULL; bs->n = 0; }
static const Body *chunk(const Bodies *bs, uint16_t idx) {
    for (int i = 0; i < bs->n; i++) if (!bs->v[i].parity && bs->v[i].idx == idx) return &bs->v[i];
    return NULL;
}

// ---------- the client: reassembly → decoder, wired as in IPDClient.m ----------
#define MAXREC 20000
typedef struct {
    IPDReasm *r;
    IPDKeyWait kw;
    bool haveFormat;
    // what the reassembly handed over
    int delivered; uint32_t deliveredId[MAXREC]; bool deliveredKey[MAXREC]; double deliveredAt[MAXREC];
    int corrupt;
    // what reached the decoder
    int decoded; uint32_t lastDecoded; bool decoderOk; int decoderBroken; double decodedAt[MAXREC];
    int nacks, keyreqs, lost, logs; double keyreqAt[MAXREC];
    uint32_t nackFrame[MAXREC]; uint16_t nackCount[MAXREC]; uint16_t nackFirst[MAXREC];
    char lastLog[256];
    double now;
    // lengths of sent frames, to check delivered bytes
    struct { uint32_t id; size_t len; bool key; bool set; } sent[4096];
    void (*onNack)(void *ctx, uint32_t frame, const uint16_t *idx, uint16_t n);
    void (*onKeyreq)(void *ctx);
    void *simCtx;
} Client;

static void noteSent(Client *c, uint32_t id, bool key, size_t len) {
    c->sent[id % 4096].id = id; c->sent[id % 4096].len = len; c->sent[id % 4096].key = key; c->sent[id % 4096].set = true;
}

static void requestKey(Client *c) {
    if (c->keyreqs < MAXREC) c->keyreqAt[c->keyreqs] = c->now;
    c->keyreqs++;
    if (c->onKeyreq) c->onKeyreq(c->simCtx);
}

static void cDeliver(void *ctx, uint32_t id, uint8_t flags, const uint8_t *data, size_t len) {
    Client *c = ctx;
    if (c->delivered < MAXREC) { c->deliveredId[c->delivered] = id; c->deliveredKey[c->delivered] = flags & 1; c->deliveredAt[c->delivered] = c->now; }
    c->delivered++;
    if (c->sent[id % 4096].set && c->sent[id % 4096].id == id) {
        size_t want = c->sent[id % 4096].len;
        uint8_t *p = payloadOf(id, c->sent[id % 4096].key, want);
        if (len != want || memcmp(p, data, len) != 0) c->corrupt++;
        free(p);
    }
    bool key = flags & 1, recovery = flags & 4;
    if (flags & 2) {
        const uint8_t *sps, *pps; size_t sl, pl, pre;
        if (ipd_split_config(data, len, &sps, &sl, &pps, &pl, &pre)) c->haveFormat = true;
    }
    bool req = false;
    if (!ipd_keywait_frame(&c->kw, c->haveFormat, flags, c->now, &req)) {
        if (req) requestKey(c);
        return;
    }
    // a P-frame decodes only right after the frame before it; a recovery frame only refers to frames the
    // decoder has (long-term references), which a reset decoder has lost
    if (recovery && !key) { if (!c->decoderOk) c->decoderBroken++; }
    else if (!key && (!c->decoderOk || id != c->lastDecoded + 1)) c->decoderBroken++;
    c->decoderOk = true;
    c->lastDecoded = id;
    if (c->decoded < MAXREC) c->decodedAt[c->decoded] = c->now;
    c->decoded++;
}
static void cNack(void *ctx, uint32_t id, const uint16_t *m, uint16_t n) {
    Client *c = ctx;
    if (c->nacks < MAXREC) { c->nackFrame[c->nacks] = id; c->nackCount[c->nacks] = n; c->nackFirst[c->nacks] = n ? m[0] : 0; }
    c->nacks++;
    if (c->onNack) c->onNack(c->simCtx, id, m, n);
}
static void cKeyreq(void *ctx) { requestKey(ctx); }
static void cLost(void *ctx) { ((Client *)ctx)->kw.waiting = true; ((Client *)ctx)->lost++; }
static void cLog(void *ctx, const char *m) {
    Client *c = ctx; c->logs++; snprintf(c->lastLog, sizeof c->lastLog, "%s", m);
    if (getenv("VERBOSE")) fprintf(stderr, "      [%.3f] %s\n", c->now, m);
}

static Client *newClient(double t) {
    Client *c = calloc(1, sizeof *c);
    c->now = t;
    c->kw.waiting = true;
    c->r = ipd_reasm_new((IPDReasmSink){c, cDeliver, cNack, cKeyreq, cLost, cLog}, t);
    return c;
}
static void freeClient(Client *c) { ipd_reasm_free(c->r); free(c); }

static void feed(Client *c, const Body *b, double t) {
    c->now = t;
    ipd_reasm_datagram(c->r, b->b, b->n, t);
    ipd_reasm_tick(c->r, t);
}
static void tickTo(Client *c, double t) { // the receive loop wakes at least every 20 ms
    while (c->now + 0.020 < t) { c->now += 0.020; ipd_reasm_tick(c->r, c->now); }
    c->now = t; ipd_reasm_tick(c->r, t);
}
// sends a whole frame at time t (datagrams 0.2 ms apart), all but those dropped by keep()
static double sendFrame(Client *c, uint32_t id, bool key, size_t len, double t, bool (*keep)(const Body *, void *), void *arg) {
    noteSent(c, id, key, len);
    Bodies bs = packetize(id, key, len);
    for (int i = 0; i < bs.n; i++) {
        if (keep && !keep(&bs.v[i], arg)) continue;
        tickTo(c, t);
        feed(c, &bs.v[i], t);
        t += 0.0002;
    }
    freeBodies(&bs);
    return t;
}
// a recovery frame (flags bit 2): a P-frame that refers only to frames the client has shown
static double sendRecovery(Client *c, uint32_t id, size_t len, double t) {
    noteSent(c, id, false, len);
    Bodies bs = packetizeF(id, 4, len);
    for (int i = 0; i < bs.n; i++) { tickTo(c, t); feed(c, &bs.v[i], t); t += 0.0002; }
    freeBodies(&bs);
    return t;
}
static bool dropNone(const Body *b, void *a) { return true; }
static bool dropAll(const Body *b, void *a) { return false; }
static bool dropChunks(const Body *b, void *a) { // a: -1-terminated list of chunk indices to drop
    for (const int *d = a; *d >= 0; d++) if (!b->parity && b->idx == *d) return false;
    return true;
}

static void resend(Client *c, uint32_t id, bool key, size_t len, const int *idx, double t) {
    Bodies bs = packetize(id, key, len);
    for (const int *i = idx; *i >= 0; i++) { tickTo(c, t); const Body *b = chunk(&bs, (uint16_t)*i); if (b) feed(c, b, t); }
    freeBodies(&bs);
}

static int indexOfDelivered(Client *c, uint32_t id) {
    for (int i = 0; i < c->delivered && i < MAXREC; i++) if (c->deliveredId[i] == id) return i;
    return -1;
}

#define P_LEN 5000   // 5 chunks
#define K_LEN 60000  // 50 chunks
#define FPS_DT (1.0 / 60)

// ======================= characterization: today's behaviour that must stay =======================

static void c1_clean_stream(void) {
    Client *c = newClient(100);
    double t = 100;
    for (uint32_t id = 1; id <= 120; id++) { sendFrame(c, id, id == 1, id == 1 ? K_LEN : P_LEN + id * 37, t, dropNone, NULL); t += FPS_DT; }
    tickTo(c, t + 0.5);
    CHECK(c->delivered == 120, "delivered %d", c->delivered);
    for (int i = 0; i < c->delivered; i++) CHECK(c->deliveredId[i] == (uint32_t)i + 1, "order at %d: %u", i, c->deliveredId[i]);
    CHECK(c->corrupt == 0, "corrupt %d", c->corrupt);
    CHECK(c->decoded == 120 && c->decoderBroken == 0, "decoded %d broken %d", c->decoded, c->decoderBroken);
    CHECK(c->nacks == 0 && c->keyreqs == 0 && c->lost == 0, "nacks %d keyreqs %d lost %d", c->nacks, c->keyreqs, c->lost);
    freeClient(c);
}

static void c2_reordered_chunks_and_frames(void) {
    Client *c = newClient(100);
    noteSent(c, 1, true, K_LEN); noteSent(c, 2, false, P_LEN); noteSent(c, 3, false, P_LEN);
    Bodies a = packetize(1, true, K_LEN), b = packetize(2, false, P_LEN), d = packetize(3, false, P_LEN);
    double t = 100;
    // frame 3, then 2 backwards, then the keyframe interleaved
    for (int i = 0; i < d.n; i++) feed(c, &d.v[i], t += 0.0002);
    for (int i = b.n - 1; i >= 0; i--) feed(c, &b.v[i], t += 0.0002);
    for (int i = 0; i < a.n; i += 2) feed(c, &a.v[i], t += 0.0002);
    for (int i = 1; i < a.n; i += 2) feed(c, &a.v[i], t += 0.0002);
    tickTo(c, t + 0.01);
    CHECK(c->delivered == 3 && c->deliveredId[0] == 1 && c->deliveredId[1] == 2 && c->deliveredId[2] == 3, "delivered %d", c->delivered);
    CHECK(c->corrupt == 0, "corrupt");
    freeBodies(&a); freeBodies(&b); freeBodies(&d); freeClient(c);
}

static void c3_duplicates(void) {
    Client *c = newClient(100);
    double t = 100;
    for (uint32_t id = 1; id <= 10; id++) {
        size_t len = id == 1 ? K_LEN : P_LEN;
        noteSent(c, id, id == 1, len);
        Bodies bs = packetize(id, id == 1, len);
        for (int i = 0; i < bs.n; i++) { feed(c, &bs.v[i], t); feed(c, &bs.v[i], t); }
        for (int i = 0; i < bs.n; i++) feed(c, &bs.v[i], t); // again after the frame is complete
        freeBodies(&bs);
        t += FPS_DT;
    }
    tickTo(c, t);
    CHECK(c->delivered == 10, "delivered %d (a duplicate must not deliver twice)", c->delivered);
    CHECK(c->corrupt == 0, "corrupt");
    freeClient(c);
}

static void c4_parity_repairs_one_loss_per_group(void) {
    Client *c = newClient(100);
    double t = 100;
    int drop1[] = {3, 12, 49, -1}; // one per group, 49 = the last, short chunk
    t = sendFrame(c, 1, true, K_LEN - 700, t, dropChunks, drop1);
    int drop2[] = {4, -1};          // 5 chunks, the last one short
    t = sendFrame(c, 2, false, P_LEN - 300, t + FPS_DT, dropChunks, drop2);
    t = sendFrame(c, 3, false, 900, t + FPS_DT, dropNone, NULL); // a single chunk
    tickTo(c, t + 0.015);
    CHECK(c->delivered == 3, "delivered %d", c->delivered);
    CHECK(c->corrupt == 0, "corrupt %d", c->corrupt);
    CHECK(c->nacks == 0, "nacks %d", c->nacks);
    freeClient(c);
}

static void c4_invalid_parity(void) {
    for (int shortXor = 0; shortXor <= 1; shortXor++) {
        Client *c = newClient(100);
        size_t len = IPD_UDP_CHUNK + 100;
        noteSent(c, 1, true, len);
        Bodies bs = packetize(1, true, len);
        Body *parity = &bs.v[2];
        feed(c, &bs.v[1], 100); // missing the full first chunk
        if (shortXor) parity->n--;
        else put16(parity->b + 14, 1);
        feed(c, parity, 100.001);
        tickTo(c, 100.030);
        CHECK(c->delivered == 0, "invalid parity delivered frame (short XOR %d)", shortXor);
        CHECK(c->nacks == 1 && c->nackFrame[0] == 1 && c->nackCount[0] == 1 && c->nackFirst[0] == 0,
              "missing NACK for chunk 0 (short XOR %d)", shortXor);
        if (shortXor) parity->n++;
        else put16(parity->b + 14, 2);
        feed(c, parity, 100.031);
        CHECK(c->delivered == 1 && !c->corrupt, "valid parity failed (short XOR %d)", shortXor);
        freeBodies(&bs);
        freeClient(c);
    }
}

static void c5_nack_and_resend(void) {
    Client *c = newClient(100);
    double t = sendFrame(c, 1, true, K_LEN, 100, dropNone, NULL);
    int drop[] = {1, 2, -1}; // two in one group: parity cannot help
    double t0 = t + FPS_DT;
    t = sendFrame(c, 2, false, P_LEN, t0, dropChunks, drop);
    tickTo(c, t0 + 0.030);
    CHECK(c->nacks >= 1 && c->nackFrame[0] == 2 && c->nackCount[0] == 2 && c->nackFirst[0] == 1, "nacks %d", c->nacks);
    resend(c, 2, false, P_LEN, drop, t0 + 0.035);
    tickTo(c, t0 + 0.040);
    CHECK(c->delivered == 2 && c->corrupt == 0, "delivered %d corrupt %d", c->delivered, c->corrupt);
    freeClient(c);
}

static void c6_nack_lists_at_most_48(void) {
    Client *c = newClient(100);
    double t = sendFrame(c, 1, true, K_LEN, 100, dropNone, NULL);
    int drop[101]; for (int i = 0; i < 100; i++) drop[i] = i + 1; drop[100] = -1;
    sendFrame(c, 2, false, 130 * IPD_UDP_CHUNK, t, dropChunks, drop);
    tickTo(c, t + 0.05);
    CHECK(c->nacks >= 1 && c->nackCount[0] == 48, "first NACK lists %d", c->nacks ? c->nackCount[0] : -1);
    freeClient(c);
}

static void c7_frame_id_wraps(void) {
    Client *c = newClient(100);
    double t = 100;
    uint32_t id = 0xFFFFFFF0u;
    for (int i = 0; i < 40; i++, id++) { t = sendFrame(c, id, i == 0, i == 0 ? K_LEN : P_LEN, t, dropNone, NULL); t += FPS_DT; }
    tickTo(c, t);
    CHECK(c->delivered == 40, "delivered %d", c->delivered);
    for (int i = 1; i < c->delivered; i++) CHECK(c->deliveredId[i] == c->deliveredId[i - 1] + 1, "order at %d", i);
    freeClient(c);
}

static void c8_config_prefix(void) {
    const uint8_t *s, *p; size_t sl, pl, pre;
    CHECK(ipd_split_config(kConfig, sizeof kConfig, &s, &sl, &p, &pl, &pre) && sl == 4 && pl == 3 && pre == 11, "valid");
    for (size_t n = 0; n < sizeof kConfig; n++) {
        uint8_t *cut = malloc(n ? n : 1); memcpy(cut, kConfig, n); // exact-size buffer: ASan catches reads past it
        CHECK(!ipd_split_config(cut, n, &s, &sl, &p, &pl, &pre), "truncated to %zu accepted", n);
        free(cut);
    }
    uint8_t big[4] = {0xff, 0xff, 0, 0};
    CHECK(!ipd_split_config(big, 4, &s, &sl, &p, &pl, &pre), "huge SPS length accepted");
}

static void c9_join_mid_stream(void) {
    Client *c = newClient(100);
    double t = 100;
    for (uint32_t id = 5; id < 10; id++) { t = sendFrame(c, id, false, P_LEN, t, dropNone, NULL); t += FPS_DT; }
    CHECK(c->delivered == 0, "P-frames before any keyframe delivered: %d", c->delivered);
    t = sendFrame(c, 10, true, K_LEN, t, dropNone, NULL);
    t = sendFrame(c, 11, false, P_LEN, t + FPS_DT, dropNone, NULL);
    tickTo(c, t);
    CHECK(c->delivered == 2 && c->deliveredId[0] == 10 && c->deliveredId[1] == 11, "delivered %d", c->delivered);
    CHECK(c->decoderBroken == 0, "decoder broken");
    freeClient(c);
}

static void c10_keyframe_jumps_over_gap(void) {
    Client *c = newClient(100);
    double t = sendFrame(c, 1, true, K_LEN, 100, dropNone, NULL);
    int drop[] = {0, 1, -1};
    t = sendFrame(c, 2, false, P_LEN, t + FPS_DT, dropChunks, drop); // stuck
    t = sendFrame(c, 3, false, P_LEN, t + FPS_DT, dropNone, NULL);
    t = sendFrame(c, 4, true, K_LEN, t + 0.005, dropNone, NULL);    // within 150 ms
    tickTo(c, t + 0.001);
    CHECK(indexOfDelivered(c, 4) >= 0, "keyframe 4 not delivered over the gap");
    CHECK(indexOfDelivered(c, 3) < 0, "frame 3 delivered before its predecessor");
    CHECK(c->decoderBroken == 0, "decoder broken");
    freeClient(c);
}

// ======================= robustness: inputs that could crash it =======================

static void r1_malformed_headers(void) {
    Client *c = newClient(100);
    uint8_t b[64] = {0};
    // too short for each kind, unknown kinds, empty
    for (size_t n = 0; n <= 17; n++) for (int k = 0; k < 6; k++) {
        uint8_t *x = malloc(n ? n : 1); memset(x, 0, n ? n : 1); if (n) x[0] = (uint8_t)k;
        ipd_reasm_datagram(c->r, x, n, 100); ipd_reasm_tick(c->r, 100); free(x);
    }
    ipd_reasm_datagram(c->r, NULL, 0, 100);
    struct { uint16_t idx, count; uint32_t len; } bad[] = {
        {0, 0, 10}, {5, 5, 6000}, {0, 4097, 4097 * 1200}, {0, 2, 2401}, {0, 0xffff, 0xffffffffu}, {0xffff, 0xffff, 1},
    };
    for (size_t i = 0; i < sizeof bad / sizeof bad[0]; i++) for (int kind = 1; kind <= 2; kind++) {
        memset(b, 0xAB, sizeof b);
        b[0] = (uint8_t)kind; put32(b + 1, 1); put16(b + 5, bad[i].idx); put16(b + 7, bad[i].count); b[9] = 1; put32(b + 10, bad[i].len);
        ipd_reasm_datagram(c->r, b, sizeof b, 100); ipd_reasm_tick(c->r, 100.2);
    }
    CHECK(c->delivered == 0, "a malformed datagram became a frame");
    freeClient(c);
}

static void r2_conflicting_headers_same_frame(void) {
    Client *c = newClient(100);
    uint8_t b[14 + 100];
    memset(b, 7, sizeof b);
    // the first datagram says 2 chunks; the next ones say 4000 chunks with indexes far past 2
    b[0] = 1; put32(b + 1, 9); put16(b + 5, 0); put16(b + 7, 2); b[9] = 1; put32(b + 10, 1300);
    ipd_reasm_datagram(c->r, b, sizeof b, 100);
    put16(b + 7, 4000); put32(b + 10, 4000 * 1200);
    for (uint16_t i = 2; i < 4000; i += 97) { put16(b + 5, i); ipd_reasm_datagram(c->r, b, sizeof b, 100); }
    b[0] = 2; for (uint16_t i = 10; i < 4000; i += 10) { put16(b + 5, i); ipd_reasm_datagram(c->r, b, sizeof b, 100); }
    ipd_reasm_tick(c->r, 100.1);
    CHECK(c->corrupt == 0, "corrupt");
    freeClient(c);
}

static void r3_length_does_not_match_count(void) {
    Client *c = newClient(100);
    uint8_t b[14 + 1200];
    memset(b, 1, sizeof b);
    // 10 chunks but only 5 bytes long: chunk lengths would underflow
    for (uint16_t i = 0; i < 10; i++) {
        b[0] = 1; put32(b + 1, 1); put16(b + 5, i); put16(b + 7, 10); b[9] = 3; put32(b + 10, 5);
        if (i != 3) ipd_reasm_datagram(c->r, b, sizeof b, 100);
    }
    b[0] = 2; put16(b + 5, 0);
    uint8_t pb[16 + 1200]; memset(pb, 1, sizeof pb); memcpy(pb, b, 14); put16(pb + 14, 10);
    ipd_reasm_datagram(c->r, pb, sizeof pb, 100);
    ipd_reasm_tick(c->r, 100.01);
    CHECK(c->delivered == 0, "a frame whose length contradicts its chunk count was delivered");
    freeClient(c);
}

static void r4_slot_collision_with_stale_frame(void) {
    // frame 40 is in flight when a late resend of frame 8 (same slot: 40 % 32 == 8) arrives
    Client *c = newClient(100);
    double t = 100;
    for (uint32_t id = 1; id <= 7; id++) { t = sendFrame(c, id, id == 1, id == 1 ? K_LEN : P_LEN, t, dropNone, NULL); t += 0.002; }
    int drop[] = {0, 1, 2, 3, 4, -1};
    t = sendFrame(c, 8, false, P_LEN, t, dropChunks, drop); // 8 never completes, 9..39 wait behind it
    for (uint32_t id = 9; id < 40; id++) t = sendFrame(c, id, false, P_LEN, t, dropNone, NULL);
    noteSent(c, 40, true, K_LEN);
    Bodies k = packetize(40, true, K_LEN), old = packetize(8, false, P_LEN);
    for (int i = 0; i < k.n / 2; i++) feed(c, &k.v[i], t += 0.0001);
    feed(c, chunk(&old, 0), t += 0.0001); // stale resend into the keyframe's slot
    for (int i = k.n / 2; i < k.n; i++) feed(c, &k.v[i], t += 0.0001);
    tickTo(c, t + 0.01);
    CHECK(c->corrupt == 0, "corrupt %d", c->corrupt);
    CHECK(indexOfDelivered(c, 40) >= 0, "keyframe 40 lost to a stale datagram of frame 8");
    freeBodies(&k); freeBodies(&old); freeClient(c);
}

static uint64_t rng_state = 88172645463325252ull;
static uint32_t rnd(void) { rng_state ^= rng_state << 13; rng_state ^= rng_state >> 7; rng_state ^= rng_state << 17; return (uint32_t)rng_state; }
static double rndf(void) { return rnd() / 4294967296.0; }

static void r5_random_headers(void) {
    Client *c = newClient(100);
    uint8_t b[16 + 1300];
    double t = 100;
    for (int i = 0; i < 300000; i++) {
        size_t n = rnd() % sizeof b;
        for (size_t k = 0; k < n; k++) b[k] = (uint8_t)rnd();
        if (n) b[0] = 1 + rnd() % 2;
        if (n >= 14 && rnd() % 2) { // plausible fields
            put32(b + 1, rnd() % 64); uint16_t count = (uint16_t)(1 + rnd() % 80);
            put16(b + 7, count); put16(b + 5, (uint16_t)(rnd() % (count + 2))); put32(b + 10, rnd() % ((uint32_t)count * 1200 + 10));
            b[9] = rnd() % 4;
        }
        t += 0.0005;
        c->now = t;
        ipd_reasm_datagram(c->r, b, n, t);
        ipd_reasm_tick(c->r, t);
    }
    for (int i = 1; i < c->delivered && i < MAXREC; i++)
        CHECK((int32_t)(c->deliveredId[i] - c->deliveredId[i - 1]) > 0 || c->logs, "delivered backwards at %d", i);
    freeClient(c);
}

static void r6_far_ids(void) {
    Client *c = newClient(100);
    double t = sendFrame(c, 100, true, K_LEN, 100, dropNone, NULL);
    t = sendFrame(c, 100 + 0x90000000u, true, K_LEN, t, dropNone, NULL); // more than 2^31 ahead: older
    t = sendFrame(c, 99, true, K_LEN, t, dropNone, NULL);                // really older
    t = sendFrame(c, 101, false, P_LEN, t, dropNone, NULL);
    tickTo(c, t + 0.01);
    CHECK(c->delivered == 2 && c->deliveredId[1] == 101, "delivered %d, second %u", c->delivered, c->deliveredId[1]);
    freeClient(c);
}

// ======================= new behaviour (backlog 11, client items 1–2) =======================

// N1: after a lost frame nothing but a keyframe reaches the decoder — the reassembly itself must not
// hand over P-frames that follow a gap.
static void n1_no_p_frames_after_a_gap(void) {
    Client *c = newClient(100);
    double t = sendFrame(c, 1, true, K_LEN, 100, dropNone, NULL);
    t = sendFrame(c, 2, false, P_LEN, t + FPS_DT, dropAll, NULL); // lost entirely
    for (uint32_t id = 3; id <= 8; id++) t = sendFrame(c, id, false, P_LEN, t + FPS_DT, dropNone, NULL);
    tickTo(c, t + 0.3);
    for (uint32_t id = 3; id <= 8; id++) CHECK(indexOfDelivered(c, id) < 0, "P-frame %u delivered after the gap", id);
    t = sendFrame(c, 9, true, K_LEN, t + 0.3, dropNone, NULL);
    t = sendFrame(c, 10, false, P_LEN, t + FPS_DT, dropNone, NULL);
    tickTo(c, t + 0.01);
    CHECK(indexOfDelivered(c, 9) >= 0 && indexOfDelivered(c, 10) >= 0, "keyframe 9 and frame 10 must follow");
    CHECK(c->decoderBroken == 0, "decoder broken");
    freeClient(c);
}

// N2: one loss = one give-up: frames after it are not waited for one by one (150 ms each).
static void n2_no_chain_of_waits(void) {
    Client *c = newClient(100);
    double t = sendFrame(c, 1, true, K_LEN, 100, dropNone, NULL);
    int drop[] = {0, 1, -1};
    double lossAt = t + FPS_DT;
    for (uint32_t id = 2; id <= 9; id++) t = sendFrame(c, id, false, P_LEN, t + FPS_DT, id <= 7 ? dropChunks : dropNone, drop);
    // the resends never arrive; frames keep coming
    for (uint32_t id = 10; id <= 70; id++) t = sendFrame(c, id, false, P_LEN, t + FPS_DT, dropNone, NULL);
    tickTo(c, t);
    CHECK(c->logs <= 2, "%d log lines for one loss (last: %s)", c->logs, c->lastLog);
    CHECK(c->keyreqs >= 1, "no keyframe request at all");
    CHECK(c->keyreqs >= 1 && c->keyreqAt[0] - lossAt < 0.25, "first keyframe request %.0f ms after the loss", c->keyreqs ? (c->keyreqAt[0] - lossAt) * 1000 : -1);
    freeClient(c);
}

// N3: a keyframe gets more time than a P-frame: its resend arriving at 250 ms still counts.
static void n3_keyframe_patience(void) {
    Client *c = newClient(100);
    double t = sendFrame(c, 1, true, K_LEN, 100, dropNone, NULL);
    t = sendFrame(c, 2, false, P_LEN, t + FPS_DT, dropNone, NULL);
    int drop[] = {20, 21, -1};
    double k0 = t + FPS_DT;
    t = sendFrame(c, 3, true, K_LEN, k0, dropChunks, drop);
    for (uint32_t id = 4; id <= 17; id++) t = sendFrame(c, id, false, P_LEN, k0 + (id - 3) * FPS_DT, dropNone, NULL);
    resend(c, 3, true, K_LEN, drop, k0 + 0.250);
    for (uint32_t id = 18; id <= 20; id++) t = sendFrame(c, id, false, P_LEN, k0 + (id - 3) * FPS_DT, dropNone, NULL);
    tickTo(c, t + 0.01);
    CHECK(indexOfDelivered(c, 3) >= 0, "keyframe 3 given up before its resend at 250 ms");
    CHECK(indexOfDelivered(c, 3) >= 0 && indexOfDelivered(c, 17) >= 0, "frames after the keyframe not shown");
    CHECK(c->decoderBroken == 0, "decoder broken");
    freeClient(c);
}

// N4: a keyframe is NACKed more than three times.
static void n4_keyframe_more_nacks(void) {
    Client *c = newClient(100);
    double t = sendFrame(c, 1, true, K_LEN, 100, dropNone, NULL);
    int drop[] = {30, 31, -1};
    double k0 = t + FPS_DT;
    sendFrame(c, 2, true, K_LEN, k0, dropChunks, drop);
    tickTo(c, k0 + 0.35);
    int forKey = 0;
    for (int i = 0; i < c->nacks; i++) if (c->nackFrame[i] == 2) forKey++;
    CHECK(forKey >= 5, "keyframe NACKed %d times in 350 ms", forKey);
    freeClient(c);
}

// N5: while waiting for a keyframe, P-frames do not each send a keyframe request (that made the host
// send keyframe after keyframe and count every request as a lost frame).
static void n5_one_request_per_wait(void) {
    Client *c = newClient(100);
    double t = sendFrame(c, 1, true, K_LEN, 100, dropNone, NULL);
    t = sendFrame(c, 2, false, P_LEN, t + FPS_DT, dropAll, NULL);
    for (uint32_t id = 3; id <= 62; id++) t = sendFrame(c, id, false, P_LEN, t + FPS_DT, dropNone, NULL); // 1 s
    tickTo(c, t);
    CHECK(c->keyreqs >= 1 && c->keyreqs <= 4, "%d keyframe requests in 1 s of waiting", c->keyreqs);
    for (int i = 1; i < c->keyreqs && i < MAXREC; i++)
        CHECK(c->keyreqAt[i] - c->keyreqAt[i - 1] >= 0.25, "requests %.0f ms apart", (c->keyreqAt[i] - c->keyreqAt[i - 1]) * 1000);
    freeClient(c);
}

// N6: the requested keyframe is lost too: ask again, but not in a burst.
static void n6_lost_keyframe_is_requested_again(void) {
    Client *c = newClient(100);
    double t = sendFrame(c, 1, true, K_LEN, 100, dropNone, NULL);
    t = sendFrame(c, 2, false, P_LEN, t + FPS_DT, dropAll, NULL);
    for (uint32_t id = 3; id <= 12; id++) t = sendFrame(c, id, false, P_LEN, t + FPS_DT, dropNone, NULL);
    int first = c->keyreqs;
    t = sendFrame(c, 13, true, K_LEN, t + FPS_DT, dropAll, NULL); // the answer is lost
    for (uint32_t id = 14; id <= 60; id++) t = sendFrame(c, id, false, P_LEN, t + FPS_DT, dropNone, NULL);
    tickTo(c, t);
    CHECK(first >= 1, "no request for the first loss");
    CHECK(c->keyreqs > first, "the lost keyframe was never requested again");
    CHECK(c->keyreqs <= first + 3, "%d more requests in 0.8 s", c->keyreqs - first);
    freeClient(c);
}

// N7: a static screen sends nothing: no requests, no log lines.
static void n7_silence_is_not_loss(void) {
    Client *c = newClient(100);
    double t = sendFrame(c, 1, true, K_LEN, 100, dropNone, NULL);
    t = sendFrame(c, 2, false, P_LEN, t + FPS_DT, dropNone, NULL);
    tickTo(c, t + 3.0);
    CHECK(c->keyreqs == 0 && c->logs == 0 && c->lost == 0, "keyreqs %d logs %d lost %d", c->keyreqs, c->logs, c->lost);
    t = sendFrame(c, 3, false, P_LEN, t + 3.0, dropNone, NULL);
    tickTo(c, t + 0.01);
    CHECK(indexOfDelivered(c, 3) >= 0, "frame after the pause not shown");
    freeClient(c);
}

// N9: the session starts (UDP open) well before video does (the host makes the virtual display: ~2 s);
// the first keyframe, 60 datagrams, is not "datagrams but no frame shown" (it was, at every start). Same
// after a long static screen.
static void n9_late_start_is_not_a_stall(void) {
    Client *c = newClient(100);
    size_t big = 60 * IPD_UDP_CHUNK;
    double t = sendFrame(c, 1, true, big, 102.0, dropNone, NULL);
    tickTo(c, t + 0.01);
    CHECK(indexOfDelivered(c, 1) >= 0, "first keyframe not shown");
    t = sendFrame(c, 2, false, P_LEN, t + FPS_DT, dropNone, NULL);
    t = sendFrame(c, 3, true, big, t + 5.0, dropNone, NULL); // after 5 s of a static screen
    tickTo(c, t + 0.01);
    CHECK(indexOfDelivered(c, 3) >= 0, "keyframe after the pause not shown");
    CHECK(c->logs == 0, "%d log lines (last: %s)", c->logs, c->lastLog);
    freeClient(c);
}

// N8: the decoder gate alone (TCP path, failed display layer) limits its requests too.
static void n8_keywait_rate_limit(void) {
    IPDKeyWait w = {.waiting = true};
    int req = 0;
    for (int i = 0; i < 60; i++) {
        bool r = false;
        CHECK(!ipd_keywait_frame(&w, true, false, 100 + i * FPS_DT, &r), "P-frame decoded while waiting");
        req += r;
    }
    CHECK(req >= 1 && req <= 4, "%d requests in 1 s", req);
    bool r = false;
    CHECK(ipd_keywait_frame(&w, true, true, 101.1, &r) && !w.waiting, "keyframe not accepted");
    CHECK(ipd_keywait_frame(&w, true, false, 101.12, &r) && !r, "P-frame after the keyframe not accepted");
    w.waiting = true; r = false;
    CHECK(!ipd_keywait_frame(&w, true, false, 101.13, &r) && r, "a new wait does not request at once");
}

// ======================= recovery frames (long-term references, flags bit 2) =======================

// L1: after a loss the host answers with a small recovery frame instead of a keyframe: it ends the wait.
static void l1_recovery_frame_ends_the_wait(void) {
    Client *c = newClient(100);
    double t = sendFrame(c, 1, true, K_LEN, 100, dropNone, NULL);
    t = sendFrame(c, 2, false, P_LEN, t + FPS_DT, dropNone, NULL);
    t = sendFrame(c, 3, false, P_LEN, t + FPS_DT, dropAll, NULL); // lost
    t = sendFrame(c, 4, false, P_LEN, t + FPS_DT, dropNone, NULL);
    tickTo(c, t + 0.2); // given up: waiting
    CHECK(c->kw.waiting, "not waiting after the loss");
    t = sendRecovery(c, 5, P_LEN, t + 0.2);
    t = sendFrame(c, 6, false, P_LEN, t + FPS_DT, dropNone, NULL);
    tickTo(c, t + 0.01);
    CHECK(indexOfDelivered(c, 5) >= 0 && indexOfDelivered(c, 6) >= 0, "recovery frame 5 and frame 6 must follow");
    CHECK(!c->kw.waiting, "still waiting after the recovery frame");
    CHECK(c->decoderBroken == 0, "decoder broken");
    CHECK(c->decoded == 4, "decoded %d frames, want 1, 2, 5, 6", c->decoded);
    freeClient(c);
}

// L2: like a keyframe, a complete recovery frame jumps over an older frame that is stuck.
static void l2_recovery_frame_jumps_over_gap(void) {
    Client *c = newClient(100);
    double t = sendFrame(c, 1, true, K_LEN, 100, dropNone, NULL);
    int drop[] = {0, 1, -1};
    t = sendFrame(c, 2, false, P_LEN, t + FPS_DT, dropChunks, drop); // stuck
    t = sendRecovery(c, 3, P_LEN, t + 0.005);
    tickTo(c, t + 0.001);
    CHECK(indexOfDelivered(c, 3) >= 0, "recovery frame 3 not delivered over the gap");
    CHECK(indexOfDelivered(c, 2) < 0, "frame 2 delivered late");
    CHECK(c->decoderBroken == 0, "decoder broken");
    freeClient(c);
}

// L3: a decoder that was reset (the display layer failed, or no format yet) has no references: only a
// real keyframe helps, and its requests say so.
static void l3_reset_decoder_needs_a_keyframe(void) {
    IPDKeyWait w = {.waiting = true};
    bool r = false;
    CHECK(ipd_keywait_frame(&w, true, 4, 100.0, &r), "recovery frame refused by an intact decoder");
    CHECK(!w.waiting, "still waiting");
    w.waiting = true; w.needKeyframe = true; r = false;
    CHECK(!ipd_keywait_frame(&w, true, 4, 101.0, &r), "recovery frame accepted by a reset decoder");
    CHECK(r, "no request");
    CHECK(!ipd_keywait_frame(&w, true, 0, 101.5, &r), "P-frame accepted");
    CHECK(ipd_keywait_frame(&w, true, 3, 102.0, &r), "keyframe refused");
    CHECK(!w.waiting && !w.needKeyframe, "keyframe did not end the reset");
    CHECK(ipd_keywait_frame(&w, true, 0, 102.02, &r), "P-frame after the keyframe refused");
    IPDKeyWait f = {.waiting = true};
    CHECK(!ipd_keywait_frame(&f, false, 4, 103.0, &r), "recovery frame accepted without a format");
}

// ======================= scenarios: a simulated host and Wi-Fi =======================

typedef struct { double t; uint64_t seq; int kind; Body body; uint32_t frame; uint16_t idx[48]; uint16_t n; } Ev;
enum { EV_DG, EV_NACK_AT_HOST, EV_KEYREQ_AT_HOST, EV_FRAME, EV_TICK };

typedef struct {
    Ev *heap; int n, cap; uint64_t seq;
    Client *c;
    // network
    double loss, dup, jitter, lat;
    double outs[64][2]; int nouts;
    // host
    uint32_t nextId; bool forceKey; double fps;
    struct { uint32_t id; bool key; size_t len; bool set; } cache[32];
    int hostKeyframes, hostKeyreqs;
    bool smallFrames; // a still screen: P-frames of 300–2000 bytes
} Sim;

static void push(Sim *s, Ev e) {
    if (s->n == s->cap) { s->cap = s->cap ? s->cap * 2 : 1024; s->heap = realloc(s->heap, sizeof(Ev) * s->cap); }
    e.seq = s->seq++;
    int i = s->n++;
    s->heap[i] = e;
    while (i) { int p = (i - 1) / 2; Ev *a = &s->heap[p], *b = &s->heap[i];
        if (a->t < b->t || (a->t == b->t && a->seq < b->seq)) break; Ev x = *a; *a = *b; *b = x; i = p; }
}
static Ev pop(Sim *s) {
    Ev top = s->heap[0];
    s->heap[0] = s->heap[--s->n];
    int i = 0;
    for (;;) { int l = 2 * i + 1, r = l + 1, m = i;
        if (l < s->n && (s->heap[l].t < s->heap[m].t || (s->heap[l].t == s->heap[m].t && s->heap[l].seq < s->heap[m].seq))) m = l;
        if (r < s->n && (s->heap[r].t < s->heap[m].t || (s->heap[r].t == s->heap[m].t && s->heap[r].seq < s->heap[m].seq))) m = r;
        if (m == i) break; Ev x = s->heap[m]; s->heap[m] = s->heap[i]; s->heap[i] = x; i = m; }
    return top;
}
static bool inOutage(Sim *s, double t, double *end) {
    for (int i = 0; i < s->nouts; i++) if (t >= s->outs[i][0] && t < s->outs[i][1]) { if (end) *end = s->outs[i][1]; return true; }
    return false;
}
// host → iPad datagram over Wi-Fi
static void airSend(Sim *s, const Body *b, double t) {
    if (inOutage(s, t, NULL) || rndf() < s->loss) return;
    int copies = rndf() < s->dup ? 2 : 1;
    for (int k = 0; k < copies; k++) {
        Ev e = {.t = t + s->lat + rndf() * s->jitter, .kind = EV_DG};
        e.body.n = b->n; e.body.b = malloc(b->n); memcpy(e.body.b, b->b, b->n);
        push(s, e);
    }
}
// iPad → host over TCP: arrives, late if the air is out
static double tcpArrive(Sim *s, double t) {
    double end; double a = t + s->lat;
    while (inOutage(s, a, &end)) a = end + s->lat;
    return a;
}
static void simNack(void *ctx, uint32_t frame, const uint16_t *idx, uint16_t n) {
    Sim *s = ctx;
    Ev e = {.t = tcpArrive(s, s->c->now), .kind = EV_NACK_AT_HOST, .frame = frame, .n = n};
    if (n) memcpy(e.idx, idx, n * sizeof *idx);
    push(s, e);
}
static void simKeyreq(void *ctx) { Sim *s = ctx; push(s, (Ev){.t = tcpArrive(s, s->c->now), .kind = EV_KEYREQ_AT_HOST}); }

static size_t frameLen(void) { return 600 + rnd() % 9000; }
static size_t keyLen(void) { return 45000 + rnd() % 30000; }

static void hostFrame(Sim *s, double t) {
    uint32_t id = s->nextId++;
    bool key = id == 1 || s->forceKey;
    s->forceKey = false;
    if (key) s->hostKeyframes++;
    size_t len = key ? keyLen() : s->smallFrames ? 300 + rnd() % 1700 : frameLen();
    noteSent(s->c, id, key, len);
    s->cache[id % 32].id = id; s->cache[id % 32].key = key; s->cache[id % 32].len = len; s->cache[id % 32].set = true;
    Bodies bs = packetize(id, key, len);
    for (int i = 0; i < bs.n; i++) airSend(s, &bs.v[i], t + i * 0.00025); // paced ~40 Mbit/s
    freeBodies(&bs);
}

// everything but a host frame: datagrams, ticks, the host's answers
static void simStep(Sim *s, Ev *e) {
    Client *c = s->c;
    switch (e->kind) {
    case EV_DG: ipd_reasm_datagram(c->r, e->body.b, e->body.n, e->t); ipd_reasm_tick(c->r, e->t); free(e->body.b); break;
    case EV_TICK: ipd_reasm_tick(c->r, e->t); break;
    case EV_KEYREQ_AT_HOST: s->forceKey = true; s->hostKeyreqs++; break;
    case EV_NACK_AT_HOST:
        if (s->cache[e->frame % 32].set && s->cache[e->frame % 32].id == e->frame) {
            Bodies bs = packetize(e->frame, s->cache[e->frame % 32].key, s->cache[e->frame % 32].len);
            if (!e->n) { // the whole frame (no datagram of it arrived)
                int k = 0;
                for (int i = 0; i < bs.n; i++) if (!bs.v[i].parity) airSend(s, &bs.v[i], e->t + k++ * 0.00025);
            }
            for (int i = 0; i < e->n; i++) { const Body *b = chunk(&bs, e->idx[i]); if (b) airSend(s, b, e->t + i * 0.00025); }
            freeBodies(&bs);
        }
        break;
    }
}

typedef struct { int freezes; double worstAfterOutage; double totalFrozen; } Result;

static Result runSim(Sim *s, double seconds) {
    Client *c = s->c;
    c->onNack = simNack; c->onKeyreq = simKeyreq; c->simCtx = s;
    double t0 = c->now;
    for (double t = t0; t < t0 + seconds; t += 1.0 / s->fps) push(s, (Ev){.t = t, .kind = EV_FRAME});
    for (double t = t0; t < t0 + seconds + 2; t += 0.020) push(s, (Ev){.t = t, .kind = EV_TICK});
    while (s->n) {
        Ev e = pop(s);
        c->now = e.t;
        if (e.kind == EV_FRAME) { if (e.t < t0 + seconds) hostFrame(s, e.t); }
        else simStep(s, &e);
    }
    Result r = {0};
    for (int i = 1; i < c->decoded && i < MAXREC; i++) {
        double gap = c->decodedAt[i] - c->decodedAt[i - 1];
        if (gap > 0.1) { r.freezes++; r.totalFrozen += gap; }
    }
    for (int o = 0; o < s->nouts; o++) {
        double end = s->outs[o][1], first = -1;
        for (int i = 0; i < c->decoded && i < MAXREC; i++) if (c->decodedAt[i] >= end) { first = c->decodedAt[i]; break; }
        double after = first < 0 ? 99 : first - end;
        if (after > r.worstAfterOutage) r.worstAfterOutage = after;
    }
    free(s->heap);
    s->heap = NULL; s->n = s->cap = 0;
    return r;
}

static Sim *newSim(double loss, double jitter) {
    Sim *s = calloc(1, sizeof *s);
    s->c = newClient(100);
    s->loss = loss; s->jitter = jitter; s->lat = 0.002; s->fps = 60; s->nextId = 1;
    return s;
}

// S1: the log of 2026-12-15 07:02–07:03 — radio blackouts of 0.5–1 s every few seconds, 1% loss.
static void s1_blackouts_like_the_log(void) {
    rng_state = 12345;
    Sim *s = newSim(0.01, 0.004);
    double outs[][2] = {{101, 101.7}, {104, 104.5}, {106.2, 107.2}, {109, 109.6}, {112, 112.8}};
    s->nouts = 5; memcpy(s->outs, outs, sizeof outs);
    Result r = runSim(s, 15);
    Client *c = s->c;
    fprintf(stderr, "      shown %d frames, %d freezes, %.2f s frozen, worst return after a blackout %.0f ms, "
            "%d keyframe requests, %d keyframes, %d log lines\n",
            c->decoded, r.freezes, r.totalFrozen, r.worstAfterOutage * 1000, c->keyreqs, s->hostKeyframes, c->logs);
    CHECK(c->corrupt == 0 && c->decoderBroken == 0, "corrupt %d, decoder broken %d", c->corrupt, c->decoderBroken);
    CHECK(r.worstAfterOutage < 0.30, "picture back %.0f ms after the radio (want < 300)", r.worstAfterOutage * 1000);
    CHECK(s->hostKeyframes <= 3 * s->nouts + 3, "%d keyframes for %d blackouts", s->hostKeyframes, s->nouts);
    freeClient(c); free(s);
}

// S2: many random networks — the decoder never sees a broken stream, the picture always comes back.
static void s2_random_networks(void) {
    int bad = 0;
    for (int seed = 1; seed <= 150; seed++) {
        rng_state = 0x9E3779B97F4A7C15ull * (uint64_t)seed;
        Sim *s = newSim(rndf() * 0.25, rndf() * 0.03);
        s->dup = rndf() * 0.05;
        s->nouts = (int)(rnd() % 4);
        for (int o = 0; o < s->nouts; o++) { double a = 100.5 + o * 1.5 + rndf() * 0.5; s->outs[o][0] = a; s->outs[o][1] = a + rndf() * 1.0; }
        Result r = runSim(s, 6);
        Client *c = s->c;
        // after the last trouble, 1.5 s of clean air must bring the picture back
        s->loss = 0; s->dup = 0; s->nouts = 0;
        int before = c->decoded;
        runSim(s, 1.5);
        bool back = c->decoded > before;
        if (c->corrupt || c->decoderBroken || !back) {
            bad++;
            fprintf(stderr, "      seed %d: corrupt %d, decoder broken %d, came back %d (loss %.2f)\n", seed, c->corrupt, c->decoderBroken, back, s->loss);
        }
        (void)r;
        freeClient(c); free(s);
    }
    CHECK(bad == 0, "%d of 150 networks failed", bad);
}

// ======================= F: what the parity and NACKs leave to chance =======================

// F1: a frame of one chunk (a still screen: most frames) gets a copy as its parity, so losing its only
// datagram costs nothing.
static void f1_single_chunk_frame_survives_a_loss(void) {
    Client *c = newClient(100);
    double t = sendFrame(c, 1, true, K_LEN, 100, dropNone, NULL);
    int drop[] = {0, -1};
    t = sendFrame(c, 2, false, 700, t + FPS_DT, dropChunks, drop);
    t = sendFrame(c, 3, false, 11 * IPD_UDP_CHUNK - 300, t + FPS_DT, dropChunks, (int[]){10, -1}); // a last group of one
    tickTo(c, t + 0.005);
    CHECK(c->delivered == 3, "delivered %d", c->delivered);
    CHECK(c->corrupt == 0 && c->nacks == 0 && c->lost == 0, "corrupt %d nacks %d lost %d", c->corrupt, c->nacks, c->lost);
    freeClient(c);
}

// F2: no datagram of a frame arrived, the next one did: ask for the whole frame (a NACK listing no
// chunks) instead of waiting 150 ms and giving it up.
static void f2_whole_frame_is_asked_for(void) {
    Client *c = newClient(100);
    double t = sendFrame(c, 1, true, K_LEN, 100, dropNone, NULL);
    double t2 = t + FPS_DT;
    noteSent(c, 2, false, P_LEN); // sent, all lost
    t = sendFrame(c, 3, false, P_LEN, t2 + FPS_DT, dropNone, NULL);
    tickTo(c, t + 0.030);
    CHECK(c->nacks == 1 && c->nackFrame[0] == 2 && c->nackCount[0] == 0, "nacks %d (frame %u, %u chunks)",
          c->nacks, c->nacks ? c->nackFrame[0] : 0, c->nacks ? c->nackCount[0] : 0);
    int all[] = {0, 1, 2, 3, 4, -1};
    resend(c, 2, false, P_LEN, all, t + 0.035);
    tickTo(c, t + 0.040);
    CHECK(c->delivered == 3 && c->deliveredId[1] == 2 && c->deliveredId[2] == 3, "delivered %d", c->delivered);
    CHECK(c->lost == 0 && c->keyreqs == 0 && c->corrupt == 0, "lost %d keyreqs %d corrupt %d", c->lost, c->keyreqs, c->corrupt);
    freeClient(c);
}

// F3: the whole-frame NACK is repeated like any other (up to 3 times), then the frame is given up as before;
// frames missing in a row are each asked for; nothing is asked while waiting for a keyframe.
static void f3_whole_frame_nack_limits(void) {
    Client *c = newClient(100);
    double t = sendFrame(c, 1, true, K_LEN, 100, dropNone, NULL);
    noteSent(c, 2, false, P_LEN); noteSent(c, 3, false, P_LEN);
    t = sendFrame(c, 4, false, P_LEN, t + 3 * FPS_DT, dropNone, NULL);
    tickTo(c, t + 0.140);
    int n2 = 0, n3 = 0;
    for (int i = 0; i < c->nacks; i++) { if (c->nackFrame[i] == 2) n2++; if (c->nackFrame[i] == 3) n3++; }
    // asked again every 40 ms, at most 3 times, until the frame is given up 150 ms after the last one shown
    CHECK(n2 >= 2 && n2 <= 3 && n3 >= 2 && n3 <= 3, "frame 2 asked %d times, frame 3 %d", n2, n3);
    tickTo(c, t + 0.300);
    CHECK(c->lost == 1, "lost %d", c->lost);
    int before = c->nacks;
    t = sendFrame(c, 6, false, P_LEN, t + 0.3, dropNone, NULL); // 5 missing too, but only a keyframe helps now
    tickTo(c, t + 0.2);
    CHECK(c->nacks == before, "%d NACKs while waiting for a keyframe", c->nacks - before);
    freeClient(c);
}

// F4: the log line of a lost frame says what was missing, so the host log tells bursts from single losses.
static void f4_lost_frame_says_what_was_missing(void) {
    Client *c = newClient(100);
    double t = sendFrame(c, 1, true, K_LEN, 100, dropNone, NULL);
    noteSent(c, 2, false, P_LEN);
    t = sendFrame(c, 3, false, P_LEN, t + 2 * FPS_DT, dropNone, NULL);
    tickTo(c, t + 0.3);
    CHECK(strstr(c->lastLog, "frame 2 lost") && strstr(c->lastLog, "no datagram of it arrived"), "log: %s", c->lastLog);
    Client *d = newClient(100);
    t = sendFrame(d, 1, true, K_LEN, 100, dropNone, NULL);
    int drop[] = {1, 2, 3, -1};
    t = sendFrame(d, 2, false, P_LEN, t + FPS_DT, dropChunks, drop);
    t = sendFrame(d, 3, false, P_LEN, t + FPS_DT, dropNone, NULL);
    tickTo(d, t + 0.3);
    CHECK(strstr(d->lastLog, "frame 2 lost") && strstr(d->lastLog, "2 of 5 chunks"), "log: %s", d->lastLog);
    freeClient(c); freeClient(d);
}

// F5: the radio held the datagrams back and they came in a bunch, 200 ms after the last frame shown: the
// missing frame is noticed only now, and still gets its NACKs (the wait counts from when the gap showed,
// not from the last frame shown). Seen 2026-12-18: 7 of 13 lost frames were given up with no NACK.
static void f5_gap_noticed_late_still_gets_nacks(void) {
    Client *c = newClient(100);
    double t = sendFrame(c, 1, true, K_LEN, 100, dropNone, NULL);
    noteSent(c, 2, false, P_LEN);                       // all lost
    double late = t + 0.200;
    t = sendFrame(c, 3, false, P_LEN, late, dropNone, NULL);
    tickTo(c, late + 0.030);
    CHECK(c->nacks >= 1 && c->nackFrame[0] == 2 && c->nackCount[0] == 0, "nacks %d", c->nacks);
    CHECK(c->lost == 0, "given up at once (lost %d)", c->lost);
    int all[] = {0, 1, 2, 3, 4, -1};
    resend(c, 2, false, P_LEN, all, late + 0.035);
    tickTo(c, late + 0.040);
    CHECK(c->delivered == 3 && c->lost == 0 && c->corrupt == 0, "delivered %d lost %d", c->delivered, c->lost);

    // the same with part of the frame in the bunch
    Client *d = newClient(100);
    t = sendFrame(d, 1, true, K_LEN, 100, dropNone, NULL);
    late = t + 0.200;
    int drop[] = {1, 2, -1};
    t = sendFrame(d, 2, false, P_LEN, late, dropChunks, drop);
    t = sendFrame(d, 3, false, P_LEN, t, dropNone, NULL);
    tickTo(d, late + 0.030);
    CHECK(d->nacks >= 1 && d->nackFrame[0] == 2 && d->nackCount[0] == 2, "nacks %d", d->nacks);
    CHECK(d->lost == 0, "given up at once (lost %d)", d->lost);
    resend(d, 2, false, P_LEN, drop, late + 0.035);
    tickTo(d, late + 0.040);
    CHECK(d->delivered == 3 && d->lost == 0, "delivered %d lost %d", d->delivered, d->lost);

    // and when nothing comes, it is still given up 150 ms after the gap showed
    Client *e = newClient(100);
    t = sendFrame(e, 1, true, K_LEN, 100, dropNone, NULL);
    noteSent(e, 2, false, P_LEN);
    late = t + 0.200;
    sendFrame(e, 3, false, P_LEN, late, dropNone, NULL);
    tickTo(e, late + 0.140);
    CHECK(e->lost == 0, "given up before 150 ms");
    tickTo(e, late + 0.180);
    CHECK(e->lost == 1, "not given up (lost %d)", e->lost);
    freeClient(c); freeClient(d); freeClient(e);
}

// S3: a still screen (frames of one or two chunks) with 5% of datagrams lost at random: nothing is lost
// for good.
static void s3_still_screen_random_loss(void) {
    rng_state = 777;
    Sim *s = newSim(0.05, 0.002);
    s->fps = 25;
    runSim(s, 0.2); // the first keyframe
    Client *c = s->c;
    int lost0 = c->lost;
    // frames of 300–2000 bytes from now on
    for (int k = 0; k < 20; k++) {
        double t0 = c->now;
        for (double t = t0; t < t0 + 1; t += 1.0 / s->fps) push(s, (Ev){.t = t, .kind = EV_FRAME});
        for (double t = t0; t < t0 + 1.2; t += 0.020) push(s, (Ev){.t = t, .kind = EV_TICK});
        s->c->onNack = simNack; s->c->onKeyreq = simKeyreq; s->c->simCtx = s;
        s->smallFrames = true;
        while (s->n) {
            Ev e = pop(s); c->now = e.t;
            if (e.kind == EV_FRAME) { hostFrame(s, e.t); continue; }
            simStep(s, &e);
        }
    }
    fprintf(stderr, "      shown %d frames, %d lost\n", c->decoded, c->lost - lost0);
    CHECK(c->lost - lost0 == 0, "%d frames lost at 5%% random loss", c->lost - lost0);
    CHECK(c->corrupt == 0 && c->decoderBroken == 0, "corrupt %d broken %d", c->corrupt, c->decoderBroken);
    free(s->heap); freeClient(c); free(s);
}

// ======================= runner =======================
typedef struct { const char *name; void (*fn)(void); } Test;
static const Test tests[] = {
    {"c1_clean_stream", c1_clean_stream},
    {"c2_reordered_chunks_and_frames", c2_reordered_chunks_and_frames},
    {"c3_duplicates", c3_duplicates},
    {"c4_parity_repairs_one_loss_per_group", c4_parity_repairs_one_loss_per_group},
    {"c4_invalid_parity", c4_invalid_parity},
    {"c5_nack_and_resend", c5_nack_and_resend},
    {"c6_nack_lists_at_most_48", c6_nack_lists_at_most_48},
    {"c7_frame_id_wraps", c7_frame_id_wraps},
    {"c8_config_prefix", c8_config_prefix},
    {"c9_join_mid_stream", c9_join_mid_stream},
    {"c10_keyframe_jumps_over_gap", c10_keyframe_jumps_over_gap},
    {"r1_malformed_headers", r1_malformed_headers},
    {"r2_conflicting_headers_same_frame", r2_conflicting_headers_same_frame},
    {"r3_length_does_not_match_count", r3_length_does_not_match_count},
    {"r4_slot_collision_with_stale_frame", r4_slot_collision_with_stale_frame},
    {"r5_random_headers", r5_random_headers},
    {"r6_far_ids", r6_far_ids},
    {"n1_no_p_frames_after_a_gap", n1_no_p_frames_after_a_gap},
    {"n2_no_chain_of_waits", n2_no_chain_of_waits},
    {"n3_keyframe_patience", n3_keyframe_patience},
    {"n4_keyframe_more_nacks", n4_keyframe_more_nacks},
    {"n5_one_request_per_wait", n5_one_request_per_wait},
    {"n6_lost_keyframe_is_requested_again", n6_lost_keyframe_is_requested_again},
    {"n7_silence_is_not_loss", n7_silence_is_not_loss},
    {"n8_keywait_rate_limit", n8_keywait_rate_limit},
    {"n9_late_start_is_not_a_stall", n9_late_start_is_not_a_stall},
    {"l1_recovery_frame_ends_the_wait", l1_recovery_frame_ends_the_wait},
    {"l2_recovery_frame_jumps_over_gap", l2_recovery_frame_jumps_over_gap},
    {"l3_reset_decoder_needs_a_keyframe", l3_reset_decoder_needs_a_keyframe},
    {"s1_blackouts_like_the_log", s1_blackouts_like_the_log},
    {"s2_random_networks", s2_random_networks},
    {"f1_single_chunk_frame_survives_a_loss", f1_single_chunk_frame_survives_a_loss},
    {"f2_whole_frame_is_asked_for", f2_whole_frame_is_asked_for},
    {"f3_whole_frame_nack_limits", f3_whole_frame_nack_limits},
    {"f4_lost_frame_says_what_was_missing", f4_lost_frame_says_what_was_missing},
    {"s3_still_screen_random_loss", s3_still_screen_random_loss},
    {"f5_gap_noticed_late_still_gets_nacks", f5_gap_noticed_late_still_gets_nacks},
};

int main(int argc, char **argv) {
    int failed = 0, run = 0;
    for (size_t i = 0; i < sizeof tests / sizeof tests[0]; i++) {
        if (argc > 1 && !strstr(tests[i].name, argv[1])) continue;
        run++;
        fflush(stdout); fflush(stderr);
        pid_t pid = fork();
        if (pid < 0) { perror("fork"); return 1; }
        if (pid == 0) { tests[i].fn(); fflush(stderr); _exit(g_fail ? 1 : 0); }
        int st;
        pid_t waited;
        do { waited = waitpid(pid, &st, 0); } while (waited < 0 && errno == EINTR);
        if (waited < 0) { perror("waitpid"); return 1; }
        if (waited != pid) { fprintf(stderr, "waitpid returned unexpected PID\n"); return 1; }
        const char *verdict = WIFEXITED(st) && WEXITSTATUS(st) == 0 ? "ok" : WIFEXITED(st) && WEXITSTATUS(st) == 1 ? "FAIL" : "CRASH";
        if (strcmp(verdict, "ok")) failed++;
        printf("%-5s %s\n", verdict, tests[i].name);
        fflush(stdout);
    }
    printf("%d of %d passed\n", run - failed, run);
    return failed ? 1 : 0;
}

// Tests for the audio decoding: make -C client test
#include "IPDAudioDecode.h"
#include "opus.h"
#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int failures;
#define CHECK(c) do { if (!(c)) { printf("FAIL  %s:%d  %s\n", __FILE__, __LINE__, #c); failures++; } } while (0)

enum { RATE = 48000, CH = 2, FRAME = 480 };

static void sine(int16_t *out, int frames, int start, double hz) {
    for (int i = 0; i < frames; i++) {
        int16_t v = (int16_t)(sin((start + i) * hz * 2 * M_PI / RATE) * 12000);
        for (int c = 0; c < CH; c++) out[i * CH + c] = v;
    }
}

// What the host sends: one Opus packet per 10 ms (host/src/audio_codec.rs).
static int encodeAll(uint8_t pkts[][1500], int *lens, int count) {
    int err;
    OpusEncoder *e = opus_encoder_create(RATE, CH, OPUS_APPLICATION_RESTRICTED_LOWDELAY, &err);
    opus_encoder_ctl(e, OPUS_SET_BITRATE(96000));
    int16_t pcm[FRAME * CH];
    for (int i = 0; i < count; i++) {
        sine(pcm, FRAME, i * FRAME, 1000);
        lens[i] = opus_encode(e, pcm, FRAME, pkts[i], 1500);
    }
    opus_encoder_destroy(e);
    return 1;
}

static double correlation(const int16_t *a, const int16_t *b, int n) {
    double dot = 0, na = 0, nb = 0;
    for (int i = 0; i < n; i++) { dot += a[i * CH] * (double)b[i * CH]; na += a[i * CH] * (double)a[i * CH]; nb += b[i * CH] * (double)b[i * CH]; }
    return na && nb ? dot / sqrt(na * nb) : 0;
}

static void t_opus_round_trip(void) {
    static uint8_t pkts[50][1500];
    int lens[50];
    encodeAll(pkts, lens, 50);
    IPDAudioDec *d = ipd_adec_new(RATE, CH, IPD_CODEC_OPUS);
    CHECK(d != NULL);
    static int16_t out[50 * FRAME * CH];
    int total = 0;
    for (int i = 0; i < 50; i++) {
        int r = ipd_adec_packet(d, pkts[i], (size_t)lens[i], out + total * CH, sizeof out / 2 - (size_t)total * CH);
        CHECK(r == FRAME);
        total += r;
    }
    static int16_t ref[50 * FRAME * CH];
    sine(ref, 50 * FRAME, 0, 1000);
    double best = 0;
    for (int lag = 0; lag < FRAME; lag++) {
        double c = correlation(ref + 4800 * CH, out + (4800 + lag) * CH, 15000);
        if (c > best) best = c;
    }
    CHECK(best > 0.98);
    ipd_adec_free(d);
    printf("ok    opus_round_trip (correlation %.3f)\n", best);
}

static void t_lost_packets_are_concealed(void) {
    static uint8_t pkts[20][1500];
    int lens[20];
    encodeAll(pkts, lens, 20);
    IPDAudioDec *d = ipd_adec_new(RATE, CH, IPD_CODEC_OPUS);
    int16_t out[FRAME * CH * 4];
    for (int i = 0; i < 10; i++) ipd_adec_packet(d, pkts[i], (size_t)lens[i], out, sizeof out / 2);
    int r = ipd_adec_lost(d, 2, out, sizeof out / 2);
    CHECK(r == 2 * FRAME);
    double energy = 0;
    for (int i = 0; i < r * CH; i++) energy += out[i] * (double)out[i];
    CHECK(energy > 0); // the tone goes on instead of a click into silence
    CHECK(ipd_adec_packet(d, pkts[12], (size_t)lens[12], out, sizeof out / 2) == FRAME); // and back on track
    CHECK(ipd_adec_lost(d, 10, out, FRAME * CH * 3) == 3 * FRAME); // never past the buffer
    ipd_adec_free(d);
    printf("ok    lost_packets_are_concealed\n");
}

static void t_pcm_passes_through(void) {
    IPDAudioDec *d = ipd_adec_new(44100, 2, IPD_CODEC_PCM);
    CHECK(d != NULL);
    const uint8_t p[] = {0x01, 0x02, 0xFF, 0xFF, 0x00, 0x80, 0x34, 0x12};
    int16_t out[4];
    CHECK(ipd_adec_packet(d, p, sizeof p, out, 4) == 2);
    CHECK(out[0] == 0x0201 && out[1] == -1 && out[2] == -32768 && out[3] == 0x1234);
    CHECK(ipd_adec_packet(d, p, sizeof p, out, 3) == 0); // too small a buffer
    CHECK(ipd_adec_lost(d, 3, out, 4) == 0);
    ipd_adec_free(d);
    printf("ok    pcm_passes_through\n");
}

static void t_bad_input(void) {
    CHECK(ipd_adec_new(44100, 2, IPD_CODEC_OPUS) == NULL); // Opus does not take 44.1 kHz
    CHECK(ipd_adec_new(48000, 3, IPD_CODEC_OPUS) == NULL);
    CHECK(ipd_adec_new(48000, 2, 7) == NULL);
    CHECK(ipd_adec_new(0, 2, IPD_CODEC_PCM) == NULL);
    IPDAudioDec *d = ipd_adec_new(RATE, CH, IPD_CODEC_OPUS);
    int16_t out[FRAME * CH];
    uint8_t junk[200];
    srand(1);
    int bad = 0;
    for (int k = 0; k < 2000; k++) {
        size_t n = (size_t)(rand() % 200) + 1;
        for (size_t i = 0; i < n; i++) junk[i] = (uint8_t)rand();
        int r = ipd_adec_packet(d, junk, n, out, FRAME * CH);
        CHECK(r >= 0 && r <= FRAME * 6);
        if (!r) bad++;
    }
    CHECK(ipd_adec_packet(d, junk, 0, out, FRAME * CH) == 0);
    CHECK(ipd_adec_packet(d, junk, 1, out, 10) == 0); // buffer smaller than a frame
    ipd_adec_free(d);
    ipd_adec_free(NULL);
    printf("ok    bad_input (%d of 2000 random packets refused)\n", bad);
}

int main(void) {
    t_opus_round_trip();
    t_lost_packets_are_concealed();
    t_pcm_passes_through();
    t_bad_input();
    if (failures) { printf("%d check(s) failed\n", failures); return 1; }
    printf("audio: all passed\n");
    return 0;
}

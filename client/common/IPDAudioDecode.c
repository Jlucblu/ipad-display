#include "IPDAudioDecode.h"
#include "opus.h"
#include <stdlib.h>
#include <string.h>

struct IPDAudioDec {
    uint8_t codec;
    int channels;
    int frame; // samples per channel of one packet (10 ms), the unit concealment fills
    OpusDecoder *opus;
};

IPDAudioDec *ipd_adec_new(uint32_t rate, uint8_t channels, uint8_t codec) {
    if (!rate || channels < 1 || channels > 8) return NULL;
    if (codec != IPD_CODEC_PCM && codec != IPD_CODEC_OPUS) return NULL;
    IPDAudioDec *d = calloc(1, sizeof *d);
    if (!d) return NULL;
    d->codec = codec;
    d->channels = channels;
    d->frame = (int)(rate / 100);
    if (codec == IPD_CODEC_OPUS) {
        int err = 0;
        if (channels > 2 || !(d->opus = opus_decoder_create((opus_int32)rate, channels, &err)) || err != OPUS_OK) {
            free(d);
            return NULL;
        }
    }
    return d;
}

void ipd_adec_free(IPDAudioDec *d) {
    if (!d) return;
    if (d->opus) opus_decoder_destroy(d->opus);
    free(d);
}

int ipd_adec_packet(IPDAudioDec *d, const uint8_t *p, size_t n, int16_t *out, size_t cap) {
    if (!d || !p || !n) return 0;
    if (d->codec == IPD_CODEC_PCM) {
        size_t frames = n / (2 * (size_t)d->channels);
        if (frames * (size_t)d->channels > cap) return 0;
        for (size_t i = 0; i < frames * (size_t)d->channels; i++) out[i] = (int16_t)(p[2 * i] | p[2 * i + 1] << 8); // little-endian
        return (int)frames;
    }
    if (n > 1500) return 0;
    int r = opus_decode(d->opus, p, (opus_int32)n, out, (int)(cap / (size_t)d->channels), 0);
    return r > 0 ? r : 0;
}

int ipd_adec_lost(IPDAudioDec *d, int lost, int16_t *out, size_t cap) {
    if (!d || d->codec != IPD_CODEC_OPUS || lost <= 0) return 0;
    int total = 0;
    for (int i = 0; i < lost; i++) {
        size_t left = cap - (size_t)total * (size_t)d->channels;
        if ((size_t)d->frame * (size_t)d->channels > left) break;
        int r = opus_decode(d->opus, NULL, 0, out + (size_t)total * (size_t)d->channels, d->frame, 0);
        if (r <= 0) break;
        total += r;
    }
    return total;
}

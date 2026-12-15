// Audio packets from the host into PCM — see AUDIO_CONFIG in PROTOCOL.md. Pure C, tested on the Mac
// (client/tests/test_audio.c).
#pragma once
#include <stddef.h>
#include <stdint.h>

#define IPD_CODEC_PCM 0
#define IPD_CODEC_OPUS 1

typedef struct IPDAudioDec IPDAudioDec;

// NULL for a format this client does not take.
IPDAudioDec *ipd_adec_new(uint32_t rate, uint8_t channels, uint8_t codec);
void ipd_adec_free(IPDAudioDec *d);
// One packet into interleaved s16 PCM (out holds cap samples); returns frames written per channel, 0 for
// a broken packet or too small a buffer.
int ipd_adec_packet(IPDAudioDec *d, const uint8_t *p, size_t n, int16_t *out, size_t cap);
// `lost` packets did not arrive (UDP): Opus fills the gap with concealment; PCM writes nothing.
int ipd_adec_lost(IPDAudioDec *d, int lost, int16_t *out, size_t cap);

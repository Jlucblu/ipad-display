// Reassembly of video frames received as UDP datagrams (see "UDP media" in PROTOCOL.md).
// Plain C with no I/O and no clock of its own, so it can be tested on any machine (client/tests).
#ifndef IPD_REASSEMBLY_H
#define IPD_REASSEMBLY_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#define IPD_UDP_VIDEO 1
#define IPD_UDP_PARITY 2
#define IPD_UDP_AUDIO 3

#define IPD_UDP_CHUNK 1200
#define IPD_UDP_GROUP 10
#define IPD_UDP_SLOTS 32
#define IPD_UDP_MAX_CHUNKS 4096

typedef struct {
    void *ctx;
    /// a complete frame, in order (frame bytes as sent: a keyframe with flags bit 1 starts with SPS/PPS)
    void (*deliver)(void *ctx, uint32_t frameId, uint8_t flags, const uint8_t *data, size_t length);
    /// chunks to ask the host for again; count 0 (missing NULL): the whole frame
    void (*nack)(void *ctx, uint32_t frameId, const uint16_t *missing, uint16_t count);
    void (*keyframeRequest)(void *ctx);
    /// the stream has a gap: the decoder must wait for a keyframe
    void (*lost)(void *ctx);
    void (*log)(void *ctx, const char *message);
} IPDReasmSink;

typedef struct IPDReasm IPDReasm;

IPDReasm *ipd_reasm_new(IPDReasmSink sink, double now);
void ipd_reasm_free(IPDReasm *r);
/// A decrypted video body (kind 1 chunk or kind 2 parity); anything else is ignored.
void ipd_reasm_datagram(IPDReasm *r, const uint8_t *body, size_t length, double now);
/// Delivers complete frames, sends NACKs, gives up on late frames. Call after every datagram and at
/// least every 20 ms.
void ipd_reasm_tick(IPDReasm *r, double now);

/// A keyframe's "u16 len · SPS · u16 len · PPS" prefix; false if it does not fit in `length`.
bool ipd_split_config(const uint8_t *data, size_t length, const uint8_t **sps, size_t *spsLength,
                      const uint8_t **pps, size_t *ppsLength, size_t *prefixLength);

/// Frame flags (FRAME message and UDP chunk header).
#define IPD_FLAG_KEY 1      // keyframe
#define IPD_FLAG_CONFIG 2   // starts with SPS/PPS (UDP)
#define IPD_FLAG_RECOVERY 4 // refers only to a long-term reference the client has shown: ends a wait too

/// The decoder's "skip to a keyframe" state (any transport).
typedef struct {
    bool waiting;
    double lastRequest;
    /// the decoder was reset (display layer failed or flushed): a recovery frame cannot help, only a
    /// keyframe, and requests must say so (KEYFRAME_REQ payload 1)
    bool needKeyframe;
} IPDKeyWait;

/// Whether a frame (with these flags) may go to the decoder; sets *request when a keyframe request
/// should be sent.
bool ipd_keywait_frame(IPDKeyWait *w, bool haveFormat, uint8_t flags, double now, bool *request);

#endif

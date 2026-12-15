#import "IPDAudioPlayer.h"
#import <AudioToolbox/AudioToolbox.h>
#if TARGET_OS_IPHONE
#import <AVFoundation/AVFoundation.h>
#endif
#include <stdatomic.h>
#include <stdbool.h>
#include <stdlib.h>
#include "IPDAudioDecode.h"

// Jitter buffer: start (and restart after an underrun) once `target` is queued; if clock drift
// lets more than target + 60 ms pile up, skip back to target so latency does not creep.
// The target adapts: each underrun adds 10 ms (up to 200 ms, for Wi-Fi), and 10 s without one
// takes 10 ms back (down to 30 ms, which is plenty over USB).
static const double kTargetMinSec = 0.030;
static const double kTargetMaxSec = 0.200;
static const double kTargetStepSec = 0.010;
static const double kSlackSec = 0.060;
static const double kCalmSec = 10.0;

// Lock-free single-producer / single-consumer ring, counted in samples.
typedef struct {
    int16_t *buf;
    uint64_t cap;
    _Atomic uint64_t w, r;
    uint32_t channels;
    // touched only by the render thread
    uint64_t target, targetMin, targetMax, step, slack, calmLimit, calm;
    bool priming;
    // diagnostics, read and reset by -takeStats
    _Atomic uint32_t underruns, skips;
    _Atomic uint64_t skipped; // samples thrown away to catch up
} IPDRing;

static OSStatus renderCallback(void *ref, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *ts,
                               UInt32 bus, UInt32 frames, AudioBufferList *io) {
    IPDRing *rb = ref;
    int16_t *out = io->mBuffers[0].mData;
    uint64_t need = (uint64_t)frames * rb->channels;
    uint64_t w = atomic_load_explicit(&rb->w, memory_order_acquire);
    uint64_t r = atomic_load_explicit(&rb->r, memory_order_relaxed);
    uint64_t fill = w - r;
    if (rb->priming) {
        if (fill < rb->target) { memset(out, 0, need * sizeof(int16_t)); return noErr; }
        rb->priming = false;
    }
    if (fill > rb->target + rb->slack) {
        atomic_fetch_add_explicit(&rb->skips, 1, memory_order_relaxed);
        atomic_fetch_add_explicit(&rb->skipped, fill - rb->target, memory_order_relaxed);
        r = w - rb->target; fill = rb->target;
    }
    uint64_t n = fill < need ? fill : need;
    for (uint64_t i = 0; i < n; i++) out[i] = rb->buf[(r + i) % rb->cap];
    if (n < need) {
        memset(out + n, 0, (need - n) * sizeof(int16_t));
        rb->priming = true; // underrun: wait for the buffer to refill, and keep a bigger cushion
        atomic_fetch_add_explicit(&rb->underruns, 1, memory_order_relaxed);
        if (rb->target + rb->step <= rb->targetMax) rb->target += rb->step;
        rb->calm = 0;
    } else if ((rb->calm += n) >= rb->calmLimit) {
        rb->calm = 0;
        if (rb->target >= rb->targetMin + rb->step) rb->target -= rb->step;
    }
    atomic_store_explicit(&rb->r, r + n, memory_order_release);
    return noErr;
}

@implementation IPDAudioPlayer {
    AudioComponentInstance _unit;
    IPDRing *_ring;
    uint32_t _rate, _channels;
    uint8_t _codec;
    uint32_t _pausedRate, _pausedChannels; // the format to restart with; 0 when not paused
    uint8_t _pausedCodec;
    IPDAudioDec *_dec;
    uint32_t _packets, _bad, _concealed, _full; // under _lock, for -takeStats
    int16_t *_pcm; // decoded packet (up to 120 ms)
    size_t _pcmCap;
    NSLock *_lock;
}

- (instancetype)init {
    if ((self = [super init])) _lock = [NSLock new];
    return self;
}

- (void)dealloc { [self stopLocked]; }

- (void)configureRate:(uint32_t)rate channels:(uint32_t)channels codec:(uint8_t)codec {
    if (!rate || !channels || channels > 8) return;
    [_lock lock];
    if (_pausedRate) {
        _pausedRate = rate;
        _pausedChannels = channels;
        _pausedCodec = codec;
    } else if (!(_unit && rate == _rate && channels == _channels && codec == _codec)) {
        [self stopLocked];
        [self startRate:rate channels:channels codec:codec];
    }
    [_lock unlock];
}

- (void)startRate:(uint32_t)rate channels:(uint32_t)channels codec:(uint8_t)codec {
    IPDAudioDec *dec = ipd_adec_new(rate, (uint8_t)channels, codec);
    if (!dec) { NSLog(@"ipd: audio format not supported (%u Hz, %u ch, codec %u)", rate, channels, codec); return; }
#if TARGET_OS_IPHONE
    AVAudioSession *session = AVAudioSession.sharedInstance;
    [session setCategory:AVAudioSessionCategoryPlayback withOptions:AVAudioSessionCategoryOptionMixWithOthers error:nil];
    [session setPreferredSampleRate:rate error:nil];
    [session setPreferredIOBufferDuration:0.005 error:nil];
    [session setActive:YES error:nil];
#endif
    IPDRing *rb = calloc(1, sizeof *rb);
    rb->channels = channels;
    rb->cap = (uint64_t)rate * channels; // one second
    rb->buf = calloc(rb->cap, sizeof(int16_t));
    rb->targetMin = rb->target = (uint64_t)(rate * kTargetMinSec) * channels;
    rb->targetMax = (uint64_t)(rate * kTargetMaxSec) * channels;
    rb->step = (uint64_t)(rate * kTargetStepSec) * channels;
    rb->slack = (uint64_t)(rate * kSlackSec) * channels;
    rb->calmLimit = (uint64_t)(rate * kCalmSec) * channels;
    rb->priming = true;

    AudioComponentDescription desc = {
        .componentType = kAudioUnitType_Output,
#if TARGET_OS_IPHONE
        .componentSubType = kAudioUnitSubType_RemoteIO,
#else
        .componentSubType = kAudioUnitSubType_DefaultOutput,
#endif
        .componentManufacturer = kAudioUnitManufacturer_Apple,
    };
    AudioComponent comp = AudioComponentFindNext(NULL, &desc);
    AudioComponentInstance unit = NULL;
    if (!comp || AudioComponentInstanceNew(comp, &unit) != noErr) { free(rb->buf); free(rb); ipd_adec_free(dec); return; }

    AudioStreamBasicDescription fmt = {
        .mSampleRate = rate,
        .mFormatID = kAudioFormatLinearPCM,
        .mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
        .mChannelsPerFrame = channels,
        .mBitsPerChannel = 16,
        .mBytesPerFrame = 2 * channels,
        .mFramesPerPacket = 1,
        .mBytesPerPacket = 2 * channels,
    };
    AURenderCallbackStruct cb = {renderCallback, rb};
    OSStatus st = AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &fmt, sizeof fmt);
    if (st == noErr) st = AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &cb, sizeof cb);
    if (st == noErr) st = AudioUnitInitialize(unit);
    if (st == noErr) st = AudioOutputUnitStart(unit);
    if (st != noErr) {
        NSLog(@"ipd: audio output failed (%d)", (int)st);
        AudioComponentInstanceDispose(unit);
        free(rb->buf); free(rb);
        ipd_adec_free(dec);
        return;
    }
    _dec = dec;
    _codec = codec;
    _pcmCap = (size_t)(rate * 0.12) * channels;
    _pcm = malloc(_pcmCap * sizeof(int16_t));
    _unit = unit;
    _ring = rb;
    _rate = rate;
    _channels = channels;
}

static bool ringWrite(IPDRing *rb, const int16_t *src, uint64_t n) {
    uint64_t w = atomic_load_explicit(&rb->w, memory_order_relaxed);
    uint64_t r = atomic_load_explicit(&rb->r, memory_order_acquire);
    if (n > rb->cap - (w - r)) return false; // the buffer is full: drop this chunk
    for (uint64_t i = 0; i < n; i++) rb->buf[(w + i) % rb->cap] = src[i];
    atomic_store_explicit(&rb->w, w + n, memory_order_release);
    return true;
}

- (NSString *)takeStats {
    [_lock lock];
    NSString *s = nil;
    IPDRing *rb = _ring;
    if (rb && _packets) {
        uint32_t under = atomic_exchange(&rb->underruns, 0), skips = atomic_exchange(&rb->skips, 0);
        uint64_t skipped = atomic_exchange(&rb->skipped, 0);
        double perMs = _rate * rb->channels / 1000.0;
        s = [NSString stringWithFormat:@"%u packets, %u bad, %u concealed, %u dropped (buffer full), %u underruns, %u skips (%.0f ms thrown away), buffer target %.0f ms",
             _packets, _bad, _concealed, _full, under, skips, skipped / perMs, rb->target / perMs];
    }
    _packets = _bad = _concealed = _full = 0;
    [_lock unlock];
    return s;
}

- (void)push:(const void *)packet length:(size_t)bytes {
    [_lock lock];
    if (_ring && _dec) {
        int frames = ipd_adec_packet(_dec, packet, bytes, _pcm, _pcmCap);
        _packets++;
        if (frames <= 0) _bad++;
        else if (!ringWrite(_ring, _pcm, (uint64_t)frames * _ring->channels)) _full++;
    }
    [_lock unlock];
}

- (void)pushLost:(int)count {
    [_lock lock];
    if (_ring && _dec) {
        int frames = ipd_adec_lost(_dec, count, _pcm, _pcmCap);
        if (frames > 0) { _concealed += (uint32_t)count; ringWrite(_ring, _pcm, (uint64_t)frames * _ring->channels); }
    }
    [_lock unlock];
}

- (void)stop {
    [_lock lock];
    [self stopLocked];
    _pausedRate = _pausedChannels = 0;
    [_lock unlock];
}

- (void)pause {
    [_lock lock];
    if (_unit && !_pausedRate) {
        uint32_t rate = _rate, channels = _channels;
        uint8_t codec = _codec;
        [self stopLocked];
        _pausedRate = rate;
        _pausedChannels = channels;
        _pausedCodec = codec;
    }
    [_lock unlock];
}

- (void)resume {
    [_lock lock];
    uint32_t rate = _pausedRate, channels = _pausedChannels;
    uint8_t codec = _pausedCodec;
    _pausedRate = _pausedChannels = 0;
    if (rate && !_unit) [self startRate:rate channels:channels codec:codec];
    [_lock unlock];
}

- (void)stopLocked {
    if (_unit) {
        AudioOutputUnitStop(_unit); // synchronous: no render callbacks after this
        AudioUnitUninitialize(_unit);
        AudioComponentInstanceDispose(_unit);
        _unit = NULL;
    }
    if (_ring) { free(_ring->buf); free(_ring); _ring = NULL; }
    ipd_adec_free(_dec);
    _dec = NULL;
    free(_pcm);
    _pcm = NULL;
    _pcmCap = 0;
    _rate = _channels = 0;
    _codec = 0;
}

@end

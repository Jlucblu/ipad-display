#import "IPDAudioPlayer.h"
#import <AudioToolbox/AudioToolbox.h>
#if TARGET_OS_IPHONE
#import <AVFoundation/AVFoundation.h>
#endif
#include <stdlib.h>
#include "IPDAudioDecode.h"
#include "IPDJitter.h"

// The jitter buffer (target fill, catching up by playing slightly faster) is in IPDJitter.c.
static OSStatus renderCallback(void *ref, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *ts,
                               UInt32 bus, UInt32 frames, AudioBufferList *io) {
    ipd_jitter_read(ref, io->mBuffers[0].mData, frames);
    return noErr;
}

@implementation IPDAudioPlayer {
    AudioComponentInstance _unit;
    IPDJitter *_ring;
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
    IPDJitter *rb = ipd_jitter_new(rate, channels);
    if (!rb) { ipd_adec_free(dec); return; }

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
    if (!comp || AudioComponentInstanceNew(comp, &unit) != noErr) { ipd_jitter_free(rb); ipd_adec_free(dec); return; }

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
        ipd_jitter_free(rb);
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

- (NSString *)takeStats {
    [_lock lock];
    NSString *s = nil;
    if (_ring && _packets) {
        IPDJitterStats j = ipd_jitter_take_stats(_ring, _rate);
        s = [NSString stringWithFormat:@"%u packets, %u bad, %u concealed, %u dropped (buffer full), %u underruns, %u speed-ups (%.0f ms caught up), %u skips (%.0f ms thrown away), buffer target %.0f ms",
             _packets, _bad, _concealed, _full, j.underruns, j.speedups, j.caughtMs, j.skips, j.skippedMs, j.targetMs];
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
        else if (!ipd_jitter_write(_ring, _pcm, (uint64_t)frames * _ring->channels)) _full++;
    }
    [_lock unlock];
}

- (void)pushLost:(int)count {
    [_lock lock];
    if (_ring && _dec) {
        int frames = ipd_adec_lost(_dec, count, _pcm, _pcmCap);
        if (frames > 0) { _concealed += (uint32_t)count; ipd_jitter_write(_ring, _pcm, (uint64_t)frames * _ring->channels); }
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
    ipd_jitter_free(_ring);
    _ring = NULL;
    ipd_adec_free(_dec);
    _dec = NULL;
    free(_pcm);
    _pcm = NULL;
    _pcmCap = 0;
    _rate = _channels = 0;
    _codec = 0;
}

@end

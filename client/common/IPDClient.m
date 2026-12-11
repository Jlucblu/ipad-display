#import "IPDClient.h"
#import "IPDAudioPlayer.h"
#import <CoreMedia/CoreMedia.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <arpa/inet.h>
#include <unistd.h>
#include <errno.h>
#include <pthread.h>

#define IPD_PROTOCOL_VERSION 2
enum {
    C2H_HELLO = 0x01, C2H_FRAME_SHOWN = 0x02, C2H_PONG = 0x03, C2H_KEYFRAME_REQ = 0x04, C2H_POINTER = 0x05, C2H_SCROLL = 0x06, C2H_AUDIO_MODE = 0x07,
    H2C_CONFIG = 0x81, H2C_FRAME = 0x82, H2C_PING = 0x83, H2C_STATS = 0x84, H2C_AUDIO_CONFIG = 0x85, H2C_AUDIO = 0x86, H2C_AUDIO_STATE = 0x87,
};

static BOOL readFully(int fd, void *buf, size_t n) {
    uint8_t *p = buf;
    while (n) {
        ssize_t r = recv(fd, p, n, 0);
        if (r < 0 && errno == EINTR) continue;
        if (r <= 0) return NO;
        p += r; n -= (size_t)r;
    }
    return YES;
}
static BOOL writeFully(int fd, const void *buf, size_t n) {
    const uint8_t *p = buf;
    while (n) {
        ssize_t r = send(fd, p, n, 0);
        if (r < 0 && errno == EINTR) continue;
        if (r <= 0) return NO;
        p += r; n -= (size_t)r;
    }
    return YES;
}
static uint16_t rd16(const uint8_t *p) { return (uint16_t)(p[0] << 8 | p[1]); }
static uint32_t rd32(const uint8_t *p) { return (uint32_t)p[0] << 24 | (uint32_t)p[1] << 16 | (uint32_t)p[2] << 8 | p[3]; }
static void wr16(uint8_t *p, uint16_t v) { p[0] = v >> 8; p[1] = v & 0xff; }
static void wr32(uint8_t *p, uint32_t v) { p[0] = v >> 24; p[1] = (v >> 16) & 0xff; p[2] = (v >> 8) & 0xff; p[3] = v & 0xff; }

@implementation IPDClient {
    AVSampleBufferDisplayLayer *_layer;
    uint16_t _port;
    BOOL _loopback;
    int _fd;
    pthread_mutex_t _sendLock;
    CMVideoFormatDescriptionRef _fmt; // touched only by the reader thread
    BOOL _waitKey;
    int _listenFd;            // guarded by _sendLock
    BOOL _suspended;          // guarded by _sendLock: app is in the background
    pthread_cond_t _resumeCond;
    IPDAudioPlayer *_audio;
}

- (instancetype)initWithLayer:(AVSampleBufferDisplayLayer *)layer port:(uint16_t)port loopbackOnly:(BOOL)loopbackOnly {
    if ((self = [super init])) {
        _layer = layer;
        _port = port;
        _loopback = loopbackOnly;
        _fd = -1;
        _listenFd = -1;
        _maxFps = 60;
        pthread_mutex_init(&_sendLock, NULL);
        pthread_cond_init(&_resumeCond, NULL);
        _audio = [IPDAudioPlayer new];
    }
    return self;
}

- (void)start {
    NSThread *t = [[NSThread alloc] initWithTarget:self selector:@selector(acceptLoop) object:nil];
    t.qualityOfService = NSQualityOfServiceUserInteractive;
    t.name = @"ipd.net";
    [t start];
}

- (void)status:(NSString *)s {
    dispatch_async(dispatch_get_main_queue(), ^{ [self.delegate ipdClientStatusChanged:s]; });
}

- (void)send:(uint8_t)type payload:(const uint8_t *)p length:(size_t)n {
    uint8_t buf[64];
    if (n + 5 > sizeof buf) return;
    wr32(buf, (uint32_t)(n + 1));
    buf[4] = type;
    if (n) memcpy(buf + 5, p, n);
    pthread_mutex_lock(&_sendLock);
    if (_fd >= 0) writeFully(_fd, buf, n + 5);
    pthread_mutex_unlock(&_sendLock);
}

- (void)sendPointer:(IPDPointerAction)action button:(IPDMouseButton)button x:(float)x y:(float)y {
    uint8_t p[6];
    p[0] = (uint8_t)action;
    p[1] = (uint8_t)button;
    wr16(p + 2, (uint16_t)(fminf(fmaxf(x, 0), 1) * 65535.0f));
    wr16(p + 4, (uint16_t)(fminf(fmaxf(y, 0), 1) * 65535.0f));
    [self send:C2H_POINTER payload:p length:6];
}

- (void)sendScrollX:(float)dx y:(float)dy {
    int16_t ix = (int16_t)lrintf(fminf(fmaxf(dx, -1), 1) * 32767.0f);
    int16_t iy = (int16_t)lrintf(fminf(fmaxf(dy, -1), 1) * 32767.0f);
    if (!ix && !iy) return;
    uint8_t p[4];
    wr16(p, (uint16_t)ix);
    wr16(p + 2, (uint16_t)iy);
    [self send:C2H_SCROLL payload:p length:4];
}

- (void)sendAudioMode:(uint8_t)mode {
    [self send:C2H_AUDIO_MODE payload:&mode length:1];
}

- (int)openListener {
    int ls = socket(AF_INET, SOCK_STREAM, 0);
    if (ls < 0) return -1;
    int one = 1;
    setsockopt(ls, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
    struct sockaddr_in a;
    memset(&a, 0, sizeof a);
    a.sin_len = sizeof a;
    a.sin_family = AF_INET;
    a.sin_port = htons(_port);
    a.sin_addr.s_addr = htonl(_loopback ? INADDR_LOOPBACK : INADDR_ANY);
    if (bind(ls, (struct sockaddr *)&a, sizeof a) < 0 || listen(ls, 1) < 0) {
        [self status:[NSString stringWithFormat:NSLocalizedString(@"Port %u is busy: %s", nil), _port, strerror(errno)]];
        close(ls);
        return -1;
    }
    return ls;
}

- (void)suspend {
    pthread_mutex_lock(&_sendLock);
    _suspended = YES;
    // shutdown wakes accept/recv blocked in the network thread
    if (_fd >= 0) shutdown(_fd, SHUT_RDWR);
    if (_listenFd >= 0) shutdown(_listenFd, SHUT_RDWR);
    pthread_mutex_unlock(&_sendLock);
}

- (void)resume {
    pthread_mutex_lock(&_sendLock);
    _suspended = NO;
    pthread_cond_signal(&_resumeCond);
    pthread_mutex_unlock(&_sendLock);
}

- (BOOL)isSuspended {
    pthread_mutex_lock(&_sendLock);
    BOOL s = _suspended;
    pthread_mutex_unlock(&_sendLock);
    return s;
}

// The outer loop recreates the listening socket: after the app is suspended (screen lock)
// iOS marks its sockets defunct, and accept on the old socket never returns a connection again.
- (void)acceptLoop {
    int one = 1;
    for (;;) {
        pthread_mutex_lock(&_sendLock);
        while (_suspended) pthread_cond_wait(&_resumeCond, &_sendLock);
        pthread_mutex_unlock(&_sendLock);

        int ls = [self openListener];
        if (ls < 0) { sleep(1); continue; }
        pthread_mutex_lock(&_sendLock);
        _listenFd = ls;
        BOOL suspended = _suspended;
        pthread_mutex_unlock(&_sendLock);
        if (!suspended) [self status:NSLocalizedString(@"Waiting for host…", nil)];

        while (!suspended) {
            int fd = accept(ls, NULL, NULL);
            if (fd < 0) {
                if (errno == EINTR) continue;
                break; // closed on backgrounding or broken by the system — recreate it
            }
            setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
            struct timeval tv = {5, 0}; // the host pings every 500 ms; 5 s of silence = dead link
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
            pthread_mutex_lock(&_sendLock);
            suspended = _suspended;
            if (!suspended) _fd = fd;
            pthread_mutex_unlock(&_sendLock);
            if (suspended) { close(fd); break; }

            [self status:@""];
            @autoreleasepool { [self serve:fd]; }
            pthread_mutex_lock(&_sendLock);
            _fd = -1;
            suspended = _suspended;
            pthread_mutex_unlock(&_sendLock);
            close(fd);
            AVSampleBufferDisplayLayer *layer = _layer;
            dispatch_async(dispatch_get_main_queue(), ^{
                [layer flushAndRemoveImage];
                [self.delegate ipdClientStats:@""];
            });
            if (!suspended) [self status:NSLocalizedString(@"Waiting for host…", nil)];
        }

        pthread_mutex_lock(&_sendLock);
        _listenFd = -1;
        pthread_mutex_unlock(&_sendLock);
        close(ls);
        if (![self isSuspended]) usleep(200 * 1000); // avoid spinning if the socket broke on its own
    }
}

- (void)serve:(int)fd {
    _waitKey = YES;
    if (_fmt) { CFRelease(_fmt); _fmt = NULL; }

    uint8_t hello[9];
    wr16(hello, IPD_PROTOCOL_VERSION);
    wr16(hello + 2, _screenWidth);
    wr16(hello + 4, _screenHeight);
    hello[6] = _maxFps;
    // UI language iOS picked for the app: the host sends stats in the same language
    hello[7] = [NSBundle.mainBundle.preferredLocalizations.firstObject hasPrefix:@"ru"] ? 1 : 0;
    hello[8] = _audioEnabled ? 1 : 0; // flags: bit 0 — play system audio
    [self send:C2H_HELLO payload:hello length:sizeof hello];

    size_t cap = 1 << 20;
    uint8_t *buf = malloc(cap);
    for (;;) {
        uint8_t hdr[5];
        if (!readFully(fd, hdr, 5)) break;
        uint32_t len = rd32(hdr);
        if (len < 1 || len > (32u << 20)) break;
        size_t plen = len - 1;
        if (plen > cap) { cap = plen; buf = realloc(buf, cap); }
        if (plen && !readFully(fd, buf, plen)) break;
        @autoreleasepool {
            switch (hdr[4]) {
                case H2C_CONFIG: [self handleConfig:buf length:plen]; break;
                case H2C_FRAME: [self handleFrame:buf length:plen]; break;
                case H2C_PING: if (plen >= 8) [self send:C2H_PONG payload:buf length:8]; break;
                case H2C_STATS: {
                    NSString *s = [[NSString alloc] initWithBytes:buf length:plen encoding:NSUTF8StringEncoding];
                    dispatch_async(dispatch_get_main_queue(), ^{ [self.delegate ipdClientStats:s ?: @""]; });
                    break;
                }
                case H2C_AUDIO_CONFIG:
                    if (_audioEnabled && plen >= 5) [_audio configureRate:rd32(buf) channels:buf[4]];
                    break;
                case H2C_AUDIO:
                    if (_audioEnabled) [_audio push:buf length:plen];
                    break;
                case H2C_AUDIO_STATE:
                    if (plen >= 1) {
                        uint8_t mode = buf[0];
                        dispatch_async(dispatch_get_main_queue(), ^{
                            if ([self.delegate respondsToSelector:@selector(ipdClientAudioMode:)]) [self.delegate ipdClientAudioMode:mode];
                        });
                    }
                    break;
                default: break;
            }
        }
    }
    free(buf);
    [_audio stop];
}

- (void)handleConfig:(const uint8_t *)p length:(size_t)n {
    if (n < 6) return;
    size_t spsLen = rd16(p + 4);
    if (n < 6 + spsLen + 2) return;
    const uint8_t *sps = p + 6;
    size_t ppsLen = rd16(p + 6 + spsLen);
    if (n < 8 + spsLen + ppsLen) return;
    const uint8_t *pps = p + 8 + spsLen;
    const uint8_t *sets[2] = {sps, pps};
    size_t sizes[2] = {spsLen, ppsLen};
    CMVideoFormatDescriptionRef fmt = NULL;
    OSStatus st = CMVideoFormatDescriptionCreateFromH264ParameterSets(NULL, 2, sets, sizes, 4, &fmt);
    if (st != noErr) { NSLog(@"ipd: format description error %d", (int)st); return; }
    if (_fmt) CFRelease(_fmt);
    _fmt = fmt;
    NSLog(@"ipd: video %ux%u", rd16(p), rd16(p + 2));
}

- (void)handleFrame:(const uint8_t *)p length:(size_t)n {
    if (n < 5) return;
    uint32_t frameId = rd32(p);
    BOOL key = p[4] & 1;
    const uint8_t *data = p + 5;
    size_t len = n - 5;

    if (_layer.status == AVQueuedSampleBufferRenderingStatusFailed) {
        NSLog(@"ipd: layer failed: %@", _layer.error);
        [_layer flush];
        _waitKey = YES;
    }
    if (!_fmt || (_waitKey && !key)) {
        if (!key) [self send:C2H_KEYFRAME_REQ payload:NULL length:0];
        return;
    }
    _waitKey = NO;

    CMBlockBufferRef bb = NULL;
    if (CMBlockBufferCreateWithMemoryBlock(NULL, NULL, len, NULL, NULL, 0, len, kCMBlockBufferAssureMemoryNowFlag, &bb) != noErr) return;
    CMBlockBufferReplaceDataBytes(data, bb, 0, len);
    CMSampleBufferRef sb = NULL;
    size_t sampleSize = len;
    OSStatus st = CMSampleBufferCreate(NULL, bb, true, NULL, NULL, _fmt, 1, 0, NULL, 1, &sampleSize, &sb);
    CFRelease(bb);
    if (st != noErr) return;
    CFArrayRef atts = CMSampleBufferGetSampleAttachmentsArray(sb, true);
    CFMutableDictionaryRef d = (CFMutableDictionaryRef)CFArrayGetValueAtIndex(atts, 0);
    CFDictionarySetValue(d, kCMSampleAttachmentKey_DisplayImmediately, kCFBooleanTrue);
    [_layer enqueueSampleBuffer:sb];
    CFRelease(sb);

    uint8_t ack[4];
    wr32(ack, frameId);
    [self send:C2H_FRAME_SHOWN payload:ack length:4];
}
@end

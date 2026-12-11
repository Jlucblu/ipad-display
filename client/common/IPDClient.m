#import "IPDClient.h"
#import "IPDAudioPlayer.h"
#import "IPDSecure.h"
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
    C2H_SEC_HELLO = 0x10, C2H_SEC_NONCE = 0x11, C2H_SEC_CONFIRM = 0x12,
    H2C_CONFIG = 0x81, H2C_FRAME = 0x82, H2C_PING = 0x83, H2C_STATS = 0x84, H2C_AUDIO_CONFIG = 0x85, H2C_AUDIO = 0x86, H2C_AUDIO_STATE = 0x87,
    H2C_SEC_HELLO = 0x90, H2C_SEC_NONCE = 0x91, H2C_SEC_CONFIRM = 0x92,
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
    // guarded by _sendLock: the session is past the handshake, and whether it is encrypted
    BOOL _ready, _secure;
    IPDCipher _tx; // guarded by _sendLock
    IPDCipher _rx; // reader thread only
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
    uint8_t buf[128];
    if (n + 5 + 16 > sizeof buf) return;
    buf[4] = type;
    if (n) memcpy(buf + 5, p, n);
    pthread_mutex_lock(&_sendLock);
    if (_fd >= 0 && _ready) { // nothing goes out before the handshake is done
        size_t body = n + 1;
        if (_secure) { ipd_cipher_seal(&_tx, buf + 4, body); body += 16; }
        wr32(buf, (uint32_t)body);
        writeFully(_fd, buf, body + 4);
    }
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

// ---- secure handshake (network connections only; see PROTOCOL.md) ----

static BOOL writeMsg(int fd, uint8_t type, const void *p, size_t n) {
    uint8_t *buf = malloc(n + 5);
    wr32(buf, (uint32_t)(n + 1));
    buf[4] = type;
    if (n) memcpy(buf + 5, p, n);
    BOOL ok = writeFully(fd, buf, n + 5);
    free(buf);
    return ok;
}

// Reads one clear-text message; returns its payload or nil.
static NSData *readMsg(int fd, uint8_t *type) {
    uint8_t hdr[5];
    if (!readFully(fd, hdr, 5)) return nil;
    uint32_t len = rd32(hdr);
    if (len < 1 || len > 4096) return nil;
    NSMutableData *d = [NSMutableData dataWithLength:len - 1];
    if (len > 1 && !readFully(fd, d.mutableBytes, len - 1)) return nil;
    *type = hdr[4];
    return d;
}

static BOOL isLoopbackPeer(int fd) {
    struct sockaddr_storage ss;
    socklen_t sl = sizeof ss;
    if (getpeername(fd, (struct sockaddr *)&ss, &sl) != 0) return NO;
    if (ss.ss_family == AF_INET) return ntohl(((struct sockaddr_in *)&ss)->sin_addr.s_addr) >> 24 == 127;
    if (ss.ss_family == AF_INET6) return IN6_IS_ADDR_LOOPBACK(&((struct sockaddr_in6 *)&ss)->sin6_addr);
    return NO;
}

- (BOOL)askToPair:(NSString *)host code:(uint32_t)code {
    if (![self.delegate respondsToSelector:@selector(ipdClientPairingRequestFrom:code:reply:)]) return NO;
    NSString *text = [NSString stringWithFormat:@"%03u %03u", code / 1000, code % 1000];
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block BOOL accepted = NO;
    __block BOOL answered = NO;
    dispatch_async(dispatch_get_main_queue(), ^{
        [self.delegate ipdClientPairingRequestFrom:host code:text reply:^(BOOL ok) {
            if (answered) return;
            answered = YES;
            accepted = ok;
            dispatch_semaphore_signal(sem);
        }];
    });
    BOOL inTime = dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 110 * NSEC_PER_SEC)) == 0;
    dispatch_sync(dispatch_get_main_queue(), ^{
        answered = YES; // a late tap must not count
        if ([self.delegate respondsToSelector:@selector(ipdClientPairingFinished)]) [self.delegate ipdClientPairingFinished];
    });
    return inTime && accepted;
}

- (BOOL)handshake:(int)fd {
    struct timeval longWait = {120, 0}, normal = {5, 0}; // pairing waits for people on both sides
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &longWait, sizeof longWait);

    uint8_t ssk[32], spk[32], esk[32], epk[32], nc[32];
    [IPDSecure.shared copySecretKey:ssk publicKey:spk];
    arc4random_buf(esk, 32);
    arc4random_buf(nc, 32);
    ipd_x25519_public(epk, esk);
    NSData *name = [(self.deviceName ?: @"iPad") dataUsingEncoding:NSUTF8StringEncoding];

    NSMutableData *hello = [NSMutableData dataWithBytes:(uint8_t[]){1} length:1];
    [hello appendBytes:spk length:32];
    [hello appendBytes:epk length:32];
    [hello appendData:name];
    BOOL ok = writeMsg(fd, C2H_SEC_HELLO, hello.bytes, hello.length);

    uint8_t type = 0;
    NSData *h = ok ? readMsg(fd, &type) : nil;
    ok = h && type == H2C_SEC_HELLO && h.length >= 97 && ((const uint8_t *)h.bytes)[0] == 1;
    uint8_t hs[32], he[32], commit[32], nh[32];
    NSString *hostName = @"?";
    if (ok) {
        const uint8_t *b = h.bytes;
        memcpy(hs, b + 1, 32); memcpy(he, b + 33, 32); memcpy(commit, b + 65, 32);
        hostName = [[NSString alloc] initWithBytes:b + 97 length:h.length - 97 encoding:NSUTF8StringEncoding] ?: @"?";
        ok = writeMsg(fd, C2H_SEC_NONCE, nc, 32);
    }
    NSData *n = ok ? readMsg(fd, &type) : nil;
    ok = n && type == H2C_SEC_NONCE && n.length == 32;
    if (ok) {
        memcpy(nh, n.bytes, 32);
        uint8_t check[32];
        ipd_blake2b(check, 32, nh, 32);
        ok = memcmp(check, commit, 32) == 0; // the host committed to n_h before seeing n_c
    }
    BOOL paired = NO;
    if (ok) {
        uint8_t t[14 + 32 * 6 + 32 * 4];
        size_t tl = 0;
        memcpy(t, "ipad-display/1", 14); tl = 14;
        const uint8_t *parts[6] = {spk, epk, hs, he, nc, nh};
        for (int i = 0; i < 6; i++) { memcpy(t + tl, parts[i], 32); tl += 32; }
        size_t transcript = tl;
        ipd_x25519(t + tl, esk, he); tl += 32; // eph·eph
        ipd_x25519(t + tl, ssk, hs); tl += 32; // static·static
        ipd_x25519(t + tl, esk, hs); tl += 32; // C eph · H static
        ipd_x25519(t + tl, ssk, he); tl += 32; // C static · H eph
        uint8_t k[64];
        ipd_blake2b(k, 64, t, tl);
        ipd_cipher_init(&_tx, k);
        ipd_cipher_init(&_rx, k + 32);
        ipd_wipe(k, 64);

        uint8_t sasIn[3 + sizeof t];
        memcpy(sasIn, "sas", 3);
        memcpy(sasIn + 3, t, transcript);
        uint8_t sas[8];
        ipd_blake2b(sas, 8, sasIn, 3 + transcript);
        ipd_wipe(t, sizeof t);
        uint64_t v = 0;
        for (int i = 0; i < 8; i++) v = v << 8 | sas[i];
        uint32_t code = (uint32_t)(v % 1000000);

        BOOL known = [IPDSecure.shared trustedNameForKey:hs] != nil;
        BOOL accepted = known || [self askToPair:hostName code:code];
        uint8_t msg[4 + 2 + 16];
        msg[4] = C2H_SEC_CONFIRM;
        msg[5] = accepted ? 1 : 0;
        ipd_cipher_seal(&_tx, msg + 4, 2);
        wr32(msg, 2 + 16);
        ok = writeFully(fd, msg, sizeof msg);

        uint8_t reply[4 + 2 + 16];
        ok = ok && readFully(fd, reply, sizeof reply) && rd32(reply) == 18 && ipd_cipher_open(&_rx, reply + 4, 18) &&
             reply[4] == H2C_SEC_CONFIRM && reply[5] == 1;
        paired = ok && accepted;
        if (paired && !known) [IPDSecure.shared trustKey:hs name:hostName];
    }
    ipd_wipe(ssk, 32); ipd_wipe(esk, 32);
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &normal, sizeof normal);
    if (!paired) {
        ipd_cipher_wipe(&_tx); ipd_cipher_wipe(&_rx);
        NSLog(@"ipd: secure handshake failed or declined");
    }
    return paired;
}

- (void)serve:(int)fd {
    _waitKey = YES;
    if (_fmt) { CFRelease(_fmt); _fmt = NULL; }

    // USB (usbmuxd) connections reach us from loopback and stay in the clear; anything else is encrypted.
    BOOL secure = !isLoopbackPeer(fd);
    if (secure && ![self handshake:fd]) return;

    pthread_mutex_lock(&_sendLock);
    _secure = secure;
    _ready = YES;
    pthread_mutex_unlock(&_sendLock);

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
        uint8_t lenb[4];
        if (!readFully(fd, lenb, 4)) break;
        uint32_t len = rd32(lenb);
        if (len < 1 || len > (32u << 20)) break;
        if (len > cap) { cap = len; buf = realloc(buf, cap); }
        if (!readFully(fd, buf, len)) break;
        if (secure) {
            if (len < 17 || !ipd_cipher_open(&_rx, buf, len)) break;
            len -= 16;
        }
        uint8_t type = buf[0];
        const uint8_t *pl = buf + 1;
        size_t plen = len - 1;
        @autoreleasepool {
            switch (type) {
                case H2C_CONFIG: [self handleConfig:pl length:plen]; break;
                case H2C_FRAME: [self handleFrame:pl length:plen]; break;
                case H2C_PING: if (plen >= 8) [self send:C2H_PONG payload:pl length:8]; break;
                case H2C_STATS: {
                    NSString *s = [[NSString alloc] initWithBytes:pl length:plen encoding:NSUTF8StringEncoding];
                    dispatch_async(dispatch_get_main_queue(), ^{ [self.delegate ipdClientStats:s ?: @""]; });
                    break;
                }
                case H2C_AUDIO_CONFIG:
                    if (_audioEnabled && plen >= 5) [_audio configureRate:rd32(pl) channels:pl[4]];
                    break;
                case H2C_AUDIO:
                    if (_audioEnabled) [_audio push:pl length:plen];
                    break;
                case H2C_AUDIO_STATE:
                    if (plen >= 1) {
                        uint8_t mode = pl[0];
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
    pthread_mutex_lock(&_sendLock);
    _ready = NO;
    _secure = NO;
    ipd_cipher_wipe(&_tx);
    pthread_mutex_unlock(&_sendLock);
    ipd_cipher_wipe(&_rx);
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

#import "IPDClient.h"
#import "IPDAudioPlayer.h"
#import "IPDSecure.h"
#import <CoreMedia/CoreMedia.h>
#import <QuartzCore/QuartzCore.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <arpa/inet.h>
#include <unistd.h>
#include <errno.h>
#include <pthread.h>
#include <netdb.h>

#define IPD_PROTOCOL_VERSION 2
enum {
    C2H_HELLO = 0x01, C2H_FRAME_SHOWN = 0x02, C2H_PONG = 0x03, C2H_KEYFRAME_REQ = 0x04, C2H_POINTER = 0x05, C2H_SCROLL = 0x06, C2H_AUDIO_MODE = 0x07, C2H_KEY_TEXT = 0x08, C2H_KEY = 0x09,
    C2H_SEC_HELLO = 0x10, C2H_SEC_NONCE = 0x11, C2H_SEC_CONFIRM = 0x12, C2H_IDENTITY = 0x13, C2H_BUSY = 0x14, C2H_UDP = 0x15, C2H_UDP_OFF = 0x16, C2H_NACK = 0x17, C2H_LOG = 0x18, C2H_WAKE = 0x19, C2H_LEAVING = 0x1A,
    H2C_CONFIG = 0x81, H2C_FRAME = 0x82, H2C_PING = 0x83, H2C_STATS = 0x84, H2C_AUDIO_CONFIG = 0x85, H2C_AUDIO = 0x86, H2C_AUDIO_STATE = 0x87,
    H2C_SEC_HELLO = 0x90, H2C_SEC_NONCE = 0x91, H2C_SEC_CONFIRM = 0x92, H2C_IDENTITY = 0x93, H2C_BUSY = 0x88, H2C_UDP_READY = 0x89, H2C_SLEEP = 0x8A,
};

static double nowSec(void) { return CACurrentMediaTime(); }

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
    // _lock guards every field marked "lock"; _cond is signalled on resume and when a session ends.
    pthread_mutex_t _lock;
    pthread_cond_t _cond;
    int _fd;                  // lock: socket of the active session, -1 if none
    int _listenFd;            // lock
    BOOL _suspended;          // lock: app is in the background
    BOOL _ready, _secure;     // lock: the session is past the handshake / encrypted
    BOOL _sessionUSB;         // lock
    BOOL _hasSessionHost;     // lock
    uint8_t _sessionHost[32]; // lock: the active computer's key
    IPDCipher _tx;            // lock
    IPDCipher _rx;            // session thread only
    CMVideoFormatDescriptionRef _fmt; // session thread only
    BOOL _waitKey;
    BOOL _firstShown; // session thread: log the first frame handed to the display
    IPDAudioPlayer *_audio;
    // UDP media (network sessions): while _udpMedia is set, video arrives on the UDP thread only
    volatile BOOL _udpMedia;
    volatile BOOL _udpStop;
    volatile double _udpReadyAt; // when the host confirmed UDP (0 = not yet): starts the fallback clock
    volatile double _udpRetryAt; // fell back to TCP: offer UDP again at this time (0 = no retry pending)
    uint8_t _udpKey[32];
    dispatch_semaphore_t _udpDone;
    NSMutableArray<NSString *> *_pendingLog; // @synchronized(self)
}

- (instancetype)initWithLayer:(AVSampleBufferDisplayLayer *)layer port:(uint16_t)port loopbackOnly:(BOOL)loopbackOnly {
    if ((self = [super init])) {
        _layer = layer;
        _port = port;
        _loopback = loopbackOnly;
        _fd = -1;
        _listenFd = -1;
        _maxFps = 60;
        pthread_mutex_init(&_lock, NULL);
        pthread_cond_init(&_cond, NULL);
        _audio = [IPDAudioPlayer new];
    }
    return self;
}

- (void)start {
    NSThread *t = [[NSThread alloc] initWithTarget:self selector:@selector(acceptLoop) object:nil];
    t.qualityOfService = NSQualityOfServiceUserInteractive;
    t.name = @"ipd.listen";
    [t start];
}

- (void)status:(NSString *)s {
    dispatch_async(dispatch_get_main_queue(), ^{ [self.delegate ipdClientStatusChanged:s]; });
}

- (BOOL)connected {
    pthread_mutex_lock(&_lock);
    BOOL c = _fd >= 0 && _ready;
    pthread_mutex_unlock(&_lock);
    return c;
}

- (NSString *)sessionHostId {
    pthread_mutex_lock(&_lock);
    NSString *s = nil;
    if (_fd >= 0 && _ready && _hasSessionHost) {
        NSMutableString *h = [NSMutableString string];
        for (int i = 0; i < 8; i++) [h appendFormat:@"%02x", _sessionHost[i]];
        s = h;
    }
    pthread_mutex_unlock(&_lock);
    return s;
}

- (void)send:(uint8_t)type payload:(const uint8_t *)p length:(size_t)n {
    uint8_t buf[128];
    if (n + 5 + 16 > sizeof buf) return;
    buf[4] = type;
    if (n) memcpy(buf + 5, p, n);
    pthread_mutex_lock(&_lock);
    if (_fd >= 0 && _ready) { // nothing goes out before the handshake is done
        size_t body = n + 1;
        if (_secure) { ipd_cipher_seal(&_tx, buf + 4, body); body += 16; }
        wr32(buf, (uint32_t)body);
        writeFully(_fd, buf, body + 4);
    }
    pthread_mutex_unlock(&_lock);
}

// NSLog, and the same line to the host's log (visible even over Wi-Fi without a cable). Lines from
// while no session runs (reconnect attempts and their failures) are kept and sent once one starts.
- (void)remoteLog:(NSString *)format, ... {
    va_list ap;
    va_start(ap, format);
    NSString *line = [[NSString alloc] initWithFormat:format arguments:ap];
    va_end(ap);
    [self log:line];
}

- (void)log:(NSString *)line {
    NSLog(@"ipd: %@", line);
    if (self.connected) {
        [self sendLogLine:line];
        return;
    }
    static NSDateFormatter *fmt;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ fmt = [NSDateFormatter new]; fmt.dateFormat = @"HH:mm:ss"; });
    @synchronized (self) {
        if (!_pendingLog) _pendingLog = [NSMutableArray array];
        [_pendingLog addObject:[NSString stringWithFormat:@"[%@] %@", [fmt stringFromDate:[NSDate date]], line]];
        if (_pendingLog.count > 40) [_pendingLog removeObjectAtIndex:0];
    }
}

- (void)sendLogLine:(NSString *)line {
    NSData *d = [line dataUsingEncoding:NSUTF8StringEncoding];
    [self send:C2H_LOG payload:d.bytes length:MIN(d.length, (NSUInteger)100)];
}

- (void)flushPendingLog {
    NSArray *lines;
    @synchronized (self) { lines = _pendingLog; _pendingLog = nil; }
    for (NSString *l in lines) [self sendLogLine:[@"(earlier) " stringByAppendingString:l]];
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

- (void)sendKeyText:(NSString *)text {
    // in pieces that fit a message, never splitting a character
    __block NSMutableData *piece = [NSMutableData data];
    [text enumerateSubstringsInRange:NSMakeRange(0, text.length) options:NSStringEnumerationByComposedCharacterSequences
                          usingBlock:^(NSString *ch, NSRange r, NSRange er, BOOL *stop) {
        NSData *d = [ch dataUsingEncoding:NSUTF8StringEncoding];
        if (piece.length + d.length > 96) {
            [self send:C2H_KEY_TEXT payload:piece.bytes length:piece.length];
            piece = [NSMutableData data];
        }
        [piece appendData:d];
    }];
    if (piece.length) [self send:C2H_KEY_TEXT payload:piece.bytes length:piece.length];
}

- (void)sendKey:(uint16_t)hid modifiers:(uint8_t)mods {
    uint8_t p[3];
    wr16(p, hid);
    p[2] = mods;
    [self send:C2H_KEY payload:p length:3];
}

- (void)sendWake {
    [self send:C2H_WAKE payload:NULL length:0];
}

- (void)sendAudioMode:(uint8_t)mode {
    [self send:C2H_AUDIO_MODE payload:&mode length:1];
}

#pragma mark - lifecycle

- (void)suspend {
    pthread_mutex_lock(&_lock);
    _suspended = YES;
    // shutdown wakes accept/recv blocked in the network threads
    if (_fd >= 0) shutdown(_fd, SHUT_RDWR);
    if (_listenFd >= 0) shutdown(_listenFd, SHUT_RDWR);
    pthread_mutex_unlock(&_lock);
}

- (void)resume {
    pthread_mutex_lock(&_lock);
    _suspended = NO;
    pthread_cond_broadcast(&_cond);
    pthread_mutex_unlock(&_lock);
}

- (void)disconnect {
    pthread_mutex_lock(&_lock);
    if (_fd >= 0) shutdown(_fd, SHUT_RDWR);
    pthread_mutex_unlock(&_lock);
}

- (BOOL)isSuspended {
    pthread_mutex_lock(&_lock);
    BOOL s = _suspended;
    pthread_mutex_unlock(&_lock);
    return s;
}

static void tuneSocket(int fd) {
    int one = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one);
    struct timeval tv = {5, 0}; // the host pings every 100 ms; 5 s of silence = dead link
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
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
    if (bind(ls, (struct sockaddr *)&a, sizeof a) < 0 || listen(ls, 4) < 0) {
        [self status:[NSString stringWithFormat:NSLocalizedString(@"Port %u is busy: %s", nil), _port, strerror(errno)]];
        close(ls);
        return -1;
    }
    return ls;
}

// Accepts connections from computers: over USB (usbmuxd, seen as loopback) or a computer knocking over
// Wi-Fi. Each connection gets its own thread, so a cable can arrive while a Wi-Fi session runs.
// The listening socket is recreated after the app was suspended: iOS marks it defunct.
- (void)acceptLoop {
    for (;;) {
        pthread_mutex_lock(&_lock);
        while (_suspended) pthread_cond_wait(&_cond, &_lock);
        pthread_mutex_unlock(&_lock);

        int ls = [self openListener];
        if (ls < 0) { sleep(1); continue; }
        pthread_mutex_lock(&_lock);
        _listenFd = ls;
        pthread_mutex_unlock(&_lock);
        NSLog(@"ipd: listening on %u", _port);
        if (!self.connected) [self status:NSLocalizedString(@"Waiting for host…", nil)];

        for (;;) {
            int fd = accept(ls, NULL, NULL);
            if (fd < 0) {
                if (errno == EINTR) continue;
                break; // closed on backgrounding or broken by the system — recreate it
            }
            if ([self isSuspended]) { close(fd); break; }
            tuneSocket(fd);
            NSLog(@"ipd: connection accepted");
            [NSThread detachNewThreadWithBlock:^{ [self handleConnection:fd outgoing:NO byUser:NO]; }];
        }

        pthread_mutex_lock(&_lock);
        _listenFd = -1;
        pthread_mutex_unlock(&_lock);
        close(ls);
        if (![self isSuspended]) usleep(200 * 1000); // avoid spinning if the socket broke on its own
    }
}

- (void)connectToHost:(NSString *)host port:(uint16_t)port byUser:(BOOL)byUser {
    [NSThread detachNewThreadWithBlock:^{
        struct addrinfo hints = {0}, *res = NULL;
        hints.ai_socktype = SOCK_STREAM;
        hints.ai_family = AF_UNSPEC;
        char portStr[8];
        snprintf(portStr, sizeof portStr, "%u", port);
        int fd = -1;
        if (getaddrinfo(host.UTF8String, portStr, &hints, &res) == 0) {
            for (struct addrinfo *ai = res; ai && fd < 0; ai = ai->ai_next) {
                fd = socket(ai->ai_family, ai->ai_socktype, ai->ai_protocol);
                if (fd >= 0 && connect(fd, ai->ai_addr, ai->ai_addrlen) != 0) { close(fd); fd = -1; }
            }
            freeaddrinfo(res);
        }
        if (fd < 0) {
            [self log:[NSString stringWithFormat:@"could not reach %@:%u (%s, %@)", host, port, strerror(errno), byUser ? @"picked" : @"automatic"]];
            if (byUser) [self failed:[NSString stringWithFormat:NSLocalizedString(@"Could not reach %@.", nil), host]];
            return;
        }
        tuneSocket(fd);
        [self handleConnection:fd outgoing:YES byUser:byUser];
    }];
}

- (void)failed:(NSString *)reason {
    dispatch_async(dispatch_get_main_queue(), ^{
        if ([self.delegate respondsToSelector:@selector(ipdClientConnectFailed:)]) [self.delegate ipdClientConnectFailed:reason];
    });
}

#pragma mark - connections

static BOOL writeMsg(int fd, uint8_t type, const void *p, size_t n) {
    uint8_t *buf = malloc(n + 5);
    wr32(buf, (uint32_t)(n + 1));
    buf[4] = type;
    if (n) memcpy(buf + 5, p, n);
    BOOL ok = writeFully(fd, buf, n + 5);
    free(buf);
    return ok;
}

// One encrypted message with no payload (before the session's own send path exists).
static BOOL writeSealed(int fd, IPDCipher *tx, uint8_t type) {
    uint8_t buf[4 + 1 + 16];
    buf[4] = type;
    ipd_cipher_seal(tx, buf + 4, 1);
    wr32(buf, 17);
    return writeFully(fd, buf, sizeof buf);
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

- (NSData *)deviceNameData {
    return [(self.deviceName ?: @"iPad") dataUsingEncoding:NSUTF8StringEncoding];
}

// Runs a delegate prompt on the main thread and waits for the answer (NO after the timeout).
- (BOOL)ask:(void (^)(void (^reply)(BOOL)))prompt timeout:(int)seconds {
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block BOOL accepted = NO, answered = NO;
    dispatch_async(dispatch_get_main_queue(), ^{
        prompt(^(BOOL ok) {
            if (answered) return;
            answered = YES;
            accepted = ok;
            dispatch_semaphore_signal(sem);
        });
    });
    BOOL inTime = dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)seconds * NSEC_PER_SEC)) == 0;
    dispatch_sync(dispatch_get_main_queue(), ^{
        answered = YES; // a late tap must not count
        if ([self.delegate respondsToSelector:@selector(ipdClientPromptFinished)]) [self.delegate ipdClientPromptFinished];
    });
    return inTime && accepted;
}

- (void)handleConnection:(int)fd outgoing:(BOOL)outgoing byUser:(BOOL)byUser {
    BOOL usb = !outgoing && isLoopbackPeer(fd);
    IPDCipher tx, rx;
    memset(&tx, 0, sizeof tx); memset(&rx, 0, sizeof rx);
    uint8_t hostKey[32] = {0};
    NSString *hostName = @"?";

    if (usb) {
        // introduce ourselves and learn which computer this is
        uint8_t ssk[32], spk[32];
        [IPDSecure.shared copySecretKey:ssk publicKey:spk];
        ipd_wipe(ssk, 32);
        NSMutableData *me = [NSMutableData dataWithBytes:spk length:32];
        [me appendData:self.deviceNameData];
        uint8_t type = 0;
        NSData *them = writeMsg(fd, C2H_IDENTITY, me.bytes, me.length) ? readMsg(fd, &type) : nil;
        if (!them || type != H2C_IDENTITY || them.length < 32) { close(fd); return; }
        memcpy(hostKey, them.bytes, 32);
        hostName = [[NSString alloc] initWithBytes:(const uint8_t *)them.bytes + 32 length:them.length - 32 encoding:NSUTF8StringEncoding] ?: @"?";

        pthread_mutex_lock(&_lock);
        BOOL busy = _fd >= 0;
        BOOL same = _hasSessionHost && memcmp(_sessionHost, hostKey, 32) == 0;
        pthread_mutex_unlock(&_lock);
        // the same computer over a cable just upgrades the link; another one asks first
        if (busy && !same) {
            BOOL take = [self respondsToSwitch] && [self ask:^(void (^reply)(BOOL)) {
                [self.delegate ipdClientSwitchRequestFrom:hostName reply:reply];
            } timeout:30];
            if (!take) {
                writeMsg(fd, C2H_BUSY, NULL, 0);
                close(fd);
                return;
            }
        }
    } else {
        if (![self handshake:fd tx:&tx rx:&rx hostKey:hostKey hostName:&hostName]) { close(fd); return; }
        pthread_mutex_lock(&_lock);
        BOOL busy = _fd >= 0;
        BOOL same = _hasSessionHost && memcmp(_sessionHost, hostKey, 32) == 0;
        pthread_mutex_unlock(&_lock);
        // A computer picked in the menu replaces a running session. An automatic return to the last
        // computer never does (the cable may have just taken over). Another computer knocking asks
        // first; no answer within 30 s keeps the current one, and the knocker is told so (BUSY).
        if (!byUser && busy) {
            BOOL take = !outgoing && !same && [self respondsToKnock] && [self ask:^(void (^reply)(BOOL)) {
                [self.delegate ipdClientKnockFrom:hostName reply:reply];
            } timeout:30];
            if (!take) {
                [self log:[NSString stringWithFormat:@"not replacing the running session (%@)", outgoing ? @"automatic return" : same ? @"same computer" : @"declined"]];
                if (!outgoing) writeSealed(fd, &tx, C2H_BUSY);
                ipd_cipher_wipe(&tx);
                ipd_cipher_wipe(&rx);
                close(fd);
                return;
            }
            [self log:[NSString stringWithFormat:@"switching to %@ (knock accepted)", hostName]];
        }
    }

    // leaving another computer for this one: tell it, so a cable host does not come straight back
    // (it waits until the cable is plugged in again, as after "Charge only")
    pthread_mutex_lock(&_lock);
    BOOL leaving = _fd >= 0 && _ready && !(_hasSessionHost && memcmp(_sessionHost, hostKey, 32) == 0);
    pthread_mutex_unlock(&_lock);
    if (leaving) [self send:C2H_LEAVING payload:NULL length:0];

    // take over: end the current session (if any) and wait until it has cleaned up
    pthread_mutex_lock(&_lock);
    if (_suspended) { pthread_mutex_unlock(&_lock); close(fd); return; }
    while (_fd >= 0) {
        shutdown(_fd, SHUT_RDWR);
        pthread_cond_wait(&_cond, &_lock);
    }
    _fd = fd;
    _secure = !usb;
    _tx = tx;
    _sessionUSB = usb;
    _hasSessionHost = YES;
    memcpy(_sessionHost, hostKey, 32);
    _rx = rx;
    _ready = YES;
    pthread_mutex_unlock(&_lock);
    NSLog(@"ipd: session started (%@, %@)", usb ? @"USB" : @"Wi-Fi", hostName);
    dispatch_async(dispatch_get_main_queue(), ^{
        if ([self.delegate respondsToSelector:@selector(ipdClientConnectedTo:usb:)]) [self.delegate ipdClientConnectedTo:hostName usb:usb];
    });
    ipd_cipher_wipe(&tx);
    ipd_cipher_wipe(&rx);

    [self status:@""];
    @autoreleasepool { [self serve:fd]; }

    pthread_mutex_lock(&_lock);
    _ready = NO;
    _secure = NO;
    _hasSessionHost = NO;
    ipd_cipher_wipe(&_tx);
    ipd_cipher_wipe(&_rx); // before handing over: the next session sets its own keys
    _fd = -1;
    BOOL suspended = _suspended;
    pthread_cond_broadcast(&_cond);
    pthread_mutex_unlock(&_lock);
    close(fd);

    AVSampleBufferDisplayLayer *layer = _layer;
    dispatch_async(dispatch_get_main_queue(), ^{
        [layer flushAndRemoveImage];
        [self.delegate ipdClientStats:@""];
    });
    if (!suspended && !self.connected) [self status:NSLocalizedString(@"Waiting for host…", nil)];
}

- (BOOL)respondsToKnock {
    return [self.delegate respondsToSelector:@selector(ipdClientKnockFrom:reply:)];
}

- (BOOL)respondsToSwitch {
    return [self.delegate respondsToSelector:@selector(ipdClientSwitchRequestFrom:reply:)];
}

// ---- secure handshake (network connections; see PROTOCOL.md) ----

- (BOOL)handshake:(int)fd tx:(IPDCipher *)tx rx:(IPDCipher *)rx hostKey:(uint8_t[32])hs hostName:(NSString **)hostName {
    struct timeval longWait = {120, 0}, normal = {5, 0}; // pairing waits for people on both sides
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &longWait, sizeof longWait);

    uint8_t ssk[32], spk[32], esk[32], epk[32], nc[32];
    [IPDSecure.shared copySecretKey:ssk publicKey:spk];
    arc4random_buf(esk, 32);
    arc4random_buf(nc, 32);
    ipd_x25519_public(epk, esk);

    NSMutableData *hello = [NSMutableData dataWithBytes:(uint8_t[]){1} length:1];
    [hello appendBytes:spk length:32];
    [hello appendBytes:epk length:32];
    [hello appendData:self.deviceNameData];
    BOOL ok = writeMsg(fd, C2H_SEC_HELLO, hello.bytes, hello.length);

    uint8_t type = 0;
    NSData *h = ok ? readMsg(fd, &type) : nil;
    ok = h && type == H2C_SEC_HELLO && h.length >= 97 && ((const uint8_t *)h.bytes)[0] == 1;
    uint8_t he[32], commit[32], nh[32];
    if (ok) {
        const uint8_t *b = h.bytes;
        memcpy(hs, b + 1, 32); memcpy(he, b + 33, 32); memcpy(commit, b + 65, 32);
        *hostName = [[NSString alloc] initWithBytes:b + 97 length:h.length - 97 encoding:NSUTF8StringEncoding] ?: @"?";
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
        size_t tl = 14;
        memcpy(t, "ipad-display/1", 14);
        const uint8_t *parts[6] = {spk, epk, hs, he, nc, nh};
        for (int i = 0; i < 6; i++) { memcpy(t + tl, parts[i], 32); tl += 32; }
        size_t transcript = tl;
        ipd_x25519(t + tl, esk, he); tl += 32; // eph·eph
        ipd_x25519(t + tl, ssk, hs); tl += 32; // static·static
        ipd_x25519(t + tl, esk, hs); tl += 32; // C eph · H static
        ipd_x25519(t + tl, ssk, he); tl += 32; // C static · H eph
        uint8_t k[64];
        ipd_blake2b(k, 64, t, tl);
        ipd_cipher_init(tx, k);
        ipd_cipher_init(rx, k + 32);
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
        NSString *name = *hostName;
        NSString *codeText = [NSString stringWithFormat:@"%03u %03u", code / 1000, code % 1000];
        BOOL accepted = known || ([self.delegate respondsToSelector:@selector(ipdClientPairingRequestFrom:code:reply:)] &&
                                  [self ask:^(void (^reply)(BOOL)) {
                                      [self.delegate ipdClientPairingRequestFrom:name code:codeText reply:reply];
                                  } timeout:110]);
        uint8_t msg[4 + 2 + 16];
        msg[4] = C2H_SEC_CONFIRM;
        msg[5] = accepted ? 1 : 0;
        ipd_cipher_seal(tx, msg + 4, 2);
        wr32(msg, 2 + 16);
        ok = writeFully(fd, msg, sizeof msg);

        uint8_t reply[4 + 2 + 16];
        ok = ok && readFully(fd, reply, sizeof reply) && rd32(reply) == 18 && ipd_cipher_open(rx, reply + 4, 18) &&
             reply[4] == H2C_SEC_CONFIRM && reply[5] == 1;
        paired = ok && accepted;
        if (paired && !known) [IPDSecure.shared trustKey:hs name:name];
    }
    ipd_wipe(ssk, 32); ipd_wipe(esk, 32);
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &normal, sizeof normal);
    if (!paired) {
        ipd_cipher_wipe(tx); ipd_cipher_wipe(rx);
        [self log:@"secure handshake failed or declined"];
    }
    return paired;
}

// The session loop: HELLO, then video, audio and control until the connection ends.
- (void)serve:(int)fd {
    _waitKey = YES;
    _firstShown = NO;
    if (_fmt) { CFRelease(_fmt); _fmt = NULL; }
    pthread_mutex_lock(&_lock);
    BOOL secure = _secure;
    pthread_mutex_unlock(&_lock);

    uint8_t hello[9];
    wr16(hello, IPD_PROTOCOL_VERSION);
    wr16(hello + 2, _screenWidth);
    wr16(hello + 4, _screenHeight);
    hello[6] = _maxFps;
    // UI language iOS picked for the app: the host sends stats in the same language
    hello[7] = [NSBundle.mainBundle.preferredLocalizations.firstObject hasPrefix:@"ru"] ? 1 : 0;
    hello[8] = _audioEnabled ? 1 : 0; // flags: bit 0 — play system audio
    [self send:C2H_HELLO payload:hello length:sizeof hello];
    _udpRetryAt = 0;
    if (secure) [self startUdpBeside:fd];
    [self flushPendingLog];
    // the host creates the virtual display and starts capture before it sends anything: allow
    // a longer wait until the first video config, then go back to 5 s
    struct timeval setup = {15, 0}, normal = {5, 0}, wifi = {15, 0}; // Wi-Fi drops out for seconds: ride it out
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &setup, sizeof setup);
    BOOL started = NO;

    size_t cap = 1 << 20;
    uint8_t *buf = malloc(cap);
    for (;;) {
        uint8_t lenb[4];
        if (!readFully(fd, lenb, 4)) { [self log:[NSString stringWithFormat:@"session ended: read failed (%s)", strerror(errno)]]; break; }
        uint32_t len = rd32(lenb);
        if (len < 1 || len > (32u << 20)) { NSLog(@"ipd: session ended: bad length %u", len); break; }
        if (len > cap) { cap = len; buf = realloc(buf, cap); }
        if (!readFully(fd, buf, len)) { NSLog(@"ipd: session ended: read failed (errno %d)", errno); break; }
        if (secure) {
            if (len < 17 || !ipd_cipher_open(&_rx, buf, len)) { NSLog(@"ipd: session ended: decryption failed"); break; }
            len -= 16;
        }
        uint8_t type = buf[0];
        const uint8_t *pl = buf + 1;
        size_t plen = len - 1;
        if (type == H2C_UDP_READY) _udpReadyAt = nowSec();
        if (_udpRetryAt > 0 && nowSec() > _udpRetryAt) { // on TCP after a fallback: try UDP again
            _udpRetryAt = 0;
            [self stopUdp];
            [self startUdpBeside:fd];
        }
        if (type == H2C_BUSY) {
            NSLog(@"ipd: session ended: the computer is busy");
            [self failed:NSLocalizedString(@"The computer is busy with another device.", nil)];
            break;
        }
        @autoreleasepool {
            switch (type) {
                case H2C_CONFIG:
                    if (_udpMedia) break; // video comes over UDP now
                    if (!started) { started = YES; setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, secure ? &wifi : &normal, sizeof normal); }
                    [self handleConfig:pl length:plen];
                    break;
                case H2C_FRAME: if (!_udpMedia) [self handleFrame:pl length:plen]; break;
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
                case H2C_SLEEP:
                    if (plen >= 1) {
                        BOOL asleep = pl[0] != 0;
                        dispatch_async(dispatch_get_main_queue(), ^{
                            if ([self.delegate respondsToSelector:@selector(ipdClientHostAsleep:)]) [self.delegate ipdClientHostAsleep:asleep];
                        });
                    }
                    break;
                default: break;
            }
        }
    }
    free(buf);
    [self stopUdp];
    [_audio stop];
}

#pragma mark - UDP media (network sessions; see PROTOCOL.md)

#define UDP_CHUNK 1200
#define UDP_GROUP 10
#define UDP_SLOTS 32
#define UDP_MAX_CHUNKS 4096
static const double kNackAfter = 0.020;   // ask for missing chunks after this long
static const double kNackEvery = 0.040;
static const double kGiveUpAfter = 0.150; // then drop the frame and wait for a keyframe

typedef struct {
    BOOL used;
    uint32_t frameId;
    uint16_t count, have;
    uint8_t flags;
    uint32_t length;
    uint8_t *got, *data, *parity, *parityGot;
    uint16_t *parityLen;
    double firstAt, nackAt;
    int nacks;
} IPDUdpFrame;


static void slotReset(IPDUdpFrame *s, uint32_t id, uint16_t count, uint8_t flags, uint32_t length, double t) {
    free(s->got); free(s->data); free(s->parity); free(s->parityGot); free(s->parityLen);
    uint16_t groups = (count + UDP_GROUP - 1) / UDP_GROUP;
    *s = (IPDUdpFrame){.used = YES, .frameId = id, .count = count, .flags = flags, .length = length, .firstAt = t};
    s->got = calloc(count, 1);
    s->data = calloc(count, UDP_CHUNK);
    s->parity = calloc(groups, UDP_CHUNK);
    s->parityGot = calloc(groups, 1);
    s->parityLen = calloc(groups, sizeof(uint16_t));
}

static void slotFree(IPDUdpFrame *s) {
    free(s->got); free(s->data); free(s->parity); free(s->parityGot); free(s->parityLen);
    memset(s, 0, sizeof *s);
}

static size_t chunkLen(const IPDUdpFrame *s, uint16_t i) {
    return i + 1 < s->count ? UDP_CHUNK : s->length - (size_t)(s->count - 1) * UDP_CHUNK;
}

// One missing chunk in a group plus its parity: rebuild it by XOR.
static void slotRepair(IPDUdpFrame *s, uint16_t group) {
    uint16_t first = group * UDP_GROUP, n = MIN(UDP_GROUP, s->count - first), missing = UINT16_MAX, lost = 0;
    if (!s->parityGot[group]) return;
    for (uint16_t i = first; i < first + n; i++) if (!s->got[i]) { missing = i; lost++; }
    if (lost != 1) return;
    uint8_t *dst = s->data + (size_t)missing * UDP_CHUNK;
    size_t plen = s->parityLen[group];
    memcpy(dst, s->parity + (size_t)group * UDP_CHUNK, plen);
    for (uint16_t i = first; i < first + n; i++) {
        if (i == missing) continue;
        const uint8_t *src = s->data + (size_t)i * UDP_CHUNK;
        size_t len = MIN(chunkLen(s, i), plen);
        for (size_t k = 0; k < len; k++) dst[k] ^= src[k];
    }
    s->got[missing] = 1;
    s->have++;
}

- (void)startUdpBeside:(int)tcp {
    struct sockaddr_storage local;
    socklen_t sl = sizeof local;
    if (getsockname(tcp, (struct sockaddr *)&local, &sl) != 0) return;
    int fd = socket(local.ss_family, SOCK_DGRAM, 0);
    if (fd < 0) return;
    struct sockaddr_storage any = {0};
    any.ss_family = local.ss_family;
    any.ss_len = local.ss_len;
    if (bind(fd, (struct sockaddr *)&any, local.ss_len) != 0) { close(fd); return; }
    int rcv = 1 << 20; // absorb keyframe bursts
    setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &rcv, sizeof rcv);
    struct timeval tv = {0, 20000}; // wake up to send NACKs and drop stale frames
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv);
    sl = sizeof local;
    getsockname(fd, (struct sockaddr *)&local, &sl);
    uint16_t port = ntohs(local.ss_family == AF_INET6 ? ((struct sockaddr_in6 *)&local)->sin6_port : ((struct sockaddr_in *)&local)->sin_port);

    ipd_udp_key(_udpKey, _rx.key);
    _udpStop = NO;
    _udpReadyAt = 0;
    _udpMedia = YES; // from now on the TCP reader ignores video
    _udpDone = dispatch_semaphore_create(0);
    NSThread *t = [[NSThread alloc] initWithBlock:^{ [self udpLoop:fd]; }];
    t.qualityOfService = NSQualityOfServiceUserInteractive;
    t.name = @"ipd.udp";
    [t start];
    uint8_t p[2];
    wr16(p, port);
    [self send:C2H_UDP payload:p length:2];
}

- (void)stopUdp {
    if (!_udpDone) return;
    _udpStop = YES;
    dispatch_semaphore_wait(_udpDone, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC));
    _udpDone = nil;
    _udpMedia = NO;
    ipd_wipe(_udpKey, 32);
}

- (void)sendNackFor:(IPDUdpFrame *)s {
    uint8_t p[6 + 2 * 48];
    uint16_t n = 0;
    for (uint16_t i = 0; i < s->count && n < 48; i++) {
        if (s->got[i]) continue;
        wr16(p + 6 + 2 * n, i);
        n++;
    }
    if (!n) return;
    wr32(p, s->frameId);
    wr16(p + 4, n);
    [self send:C2H_NACK payload:p length:6 + 2 * n];
}

- (void)deliverSlot:(IPDUdpFrame *)s {
    const uint8_t *d = s->data;
    size_t len = s->length;
    if (s->flags & 2) { // keyframe with SPS/PPS in front
        if (len < 4) return;
        size_t spsLen = rd16(d);
        if (len < 2 + spsLen + 2) return;
        size_t ppsLen = rd16(d + 2 + spsLen);
        size_t cfgLen = 4 + spsLen + ppsLen;
        if (len < cfgLen) return;
        uint8_t *cfg = malloc(4 + cfgLen); // handleConfig wants u16 w · u16 h · sets
        memset(cfg, 0, 4);
        memcpy(cfg + 4, d, cfgLen);
        [self handleConfig:cfg length:4 + cfgLen];
        free(cfg);
        d += cfgLen; len -= cfgLen;
    }
    uint8_t *frame = malloc(5 + len); // handleFrame wants u32 frame_id · u8 flags · AVCC
    wr32(frame, s->frameId);
    frame[4] = s->flags & 1;
    memcpy(frame + 5, d, len);
    [self handleFrame:frame length:5 + len];
    free(frame);
}

- (void)udpLoop:(int)fd {
    IPDUdpFrame *slots = calloc(UDP_SLOTS, sizeof *slots);
    uint8_t key[32];
    memcpy(key, _udpKey, 32);
    uint8_t dg[2048];
    BOOL haveNext = NO, haveAudio = NO, anything = NO;
    uint32_t next = 0, lastAudio = 0;
    double nextSince = nowSec(), lastDelivered = nowSec(), lastResync = 0;
    uint32_t videoSeen = 0; // video datagrams since the last frame went to the screen

    while (!_udpStop) {
        ssize_t n = recv(fd, dg, sizeof dg, 0);
        double t = nowSec();
        uint8_t *b; size_t bl;
        if (n > 0 && ipd_open_datagram(key, dg, (size_t)n, &b, &bl)) {
            anything = YES;
            if (b[0] == 3 && bl > 5) { // audio: play in order, skip duplicates and late ones
                uint32_t seq = rd32(b + 1);
                if (!haveAudio || (int32_t)(seq - lastAudio) > 0) {
                    haveAudio = YES; lastAudio = seq;
                    if (_audioEnabled) [_audio push:b + 5 length:bl - 5];
                }
            } else if ((b[0] == 1 && bl > 14) || (b[0] == 2 && bl > 16)) {
                videoSeen++;
                uint32_t id = rd32(b + 1), length = rd32(b + 10);
                uint16_t idx = rd16(b + 5), count = rd16(b + 7);
                uint8_t flags = b[9];
                BOOL old = haveNext && (int32_t)(id - next) < 0;
                if (!old && count && count <= UDP_MAX_CHUNKS && idx < count && length <= (uint32_t)count * UDP_CHUNK) {
                    IPDUdpFrame *s = &slots[id % UDP_SLOTS];
                    if (!s->used || s->frameId != id) slotReset(s, id, count, flags, length, t);
                    if (b[0] == 1) {
                        if (!s->got[idx]) {
                            memcpy(s->data + (size_t)idx * UDP_CHUNK, b + 14, MIN(bl - 14, UDP_CHUNK));
                            s->got[idx] = 1;
                            s->have++;
                        }
                        slotRepair(s, idx / UDP_GROUP);
                    } else {
                        uint16_t g = idx / UDP_GROUP;
                        if (!s->parityGot[g]) {
                            size_t plen = MIN(bl - 16, UDP_CHUNK);
                            memcpy(s->parity + (size_t)g * UDP_CHUNK, b + 16, plen);
                            s->parityLen[g] = (uint16_t)plen;
                            s->parityGot[g] = 1;
                        }
                        slotRepair(s, g);
                    }
                }
            }
        } else if (n < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
            break;
        }

        if (!anything) {
            // the host may need seconds to set up capture: count from its UDP_READY, not from HELLO
            double ready = _udpReadyAt;
            if (ready > 0 && t - ready > 2.0) { // nothing ever arrived (firewall?): back to TCP
                [self remoteLog:@"no UDP from the host — back to TCP, retrying in 15 s"];
                _udpMedia = NO;
                _udpRetryAt = t + 15;
                [self send:C2H_UDP_OFF payload:NULL length:0];
                break;
            }
            continue;
        }

        // deliver complete frames in order; a complete keyframe jumps over older gaps
        for (;;) {
            IPDUdpFrame *best = NULL;
            for (int i = 0; i < UDP_SLOTS; i++) {
                IPDUdpFrame *s = &slots[i];
                if (!s->used || s->have < s->count) continue;
                if (haveNext && s->frameId == next) { best = s; break; }
                if ((s->flags & 1) && (!haveNext || (int32_t)(s->frameId - next) > 0) &&
                    (!best || (int32_t)(s->frameId - best->frameId) > 0)) best = s;
            }
            if (!best) break;
            if (haveNext && best->frameId != next) {
                for (int i = 0; i < UDP_SLOTS; i++) // drop everything older than the keyframe
                    if (slots[i].used && (int32_t)(slots[i].frameId - best->frameId) < 0) slotFree(&slots[i]);
            }
            [self deliverSlot:best];
            next = best->frameId + 1;
            haveNext = YES;
            nextSince = t;
            lastDelivered = t;
            videoSeen = 0;
            slotFree(best);
        }

        // watchdog: video keeps arriving but nothing reached the screen for a second — whatever
        // tangled the reassembly, start over from the next keyframe
        if (videoSeen > 30 && t - lastDelivered > 1.0 && t - lastResync > 1.0) {
            int used = 0;
            for (int i = 0; i < UDP_SLOTS; i++) if (slots[i].used) used++;
            [self remoteLog:@"UDP: %u datagrams but no frame shown for %.1f s (next %u, %d slots) — resync", videoSeen, t - lastDelivered, next, used];
            for (int i = 0; i < UDP_SLOTS; i++) slotFree(&slots[i]);
            haveNext = NO;
            _waitKey = YES;
            [self send:C2H_KEYFRAME_REQ payload:NULL length:0];
            lastResync = t;
            videoSeen = 0;
        }

        // ask for missing chunks; give up on a frame that is too late
        BOOL newer = NO;
        for (int i = 0; i < UDP_SLOTS; i++) {
            IPDUdpFrame *s = &slots[i];
            if (!s->used) continue;
            if (haveNext && (int32_t)(s->frameId - next) > 0) newer = YES;
            if (s->have < s->count && t - s->firstAt > kNackAfter && s->nacks < 3 && (s->nacks == 0 || t - s->nackAt > kNackEvery)) {
                [self sendNackFor:s];
                s->nacks++;
                s->nackAt = t;
            }
        }
        if (haveNext && newer && t - nextSince > kGiveUpAfter) {
            IPDUdpFrame *s = &slots[next % UDP_SLOTS];
            if (s->used && s->frameId == next) slotFree(s);
            [self remoteLog:@"UDP frame %u lost — waiting for a keyframe", next];
            _waitKey = YES; // handleFrame asks for a keyframe and skips until one arrives
            next++;
            nextSince = t;
        }
    }
    for (int i = 0; i < UDP_SLOTS; i++) slotFree(&slots[i]);
    free(slots);
    ipd_wipe(key, 32);
    close(fd);
    dispatch_semaphore_signal(_udpDone);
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
        [self remoteLog:@"display layer failed: %@", _layer.error.localizedDescription];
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
    if (!_firstShown) { _firstShown = YES; NSLog(@"ipd: first frame shown"); }
    [self send:C2H_FRAME_SHOWN payload:ack length:4];
}
@end

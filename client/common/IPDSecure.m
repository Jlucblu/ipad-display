#import "IPDSecure.h"
#import "monocypher.h"

void ipd_cipher_init(IPDCipher *c, const uint8_t key[32]) {
    memcpy(c->key, key, 32);
    c->counter = 0;
}

static void nextNonce(IPDCipher *c, uint8_t nonce[24]) {
    memset(nonce, 0, 24);
    uint64_t n = c->counter++;
    for (int i = 0; i < 8; i++) nonce[i] = (uint8_t)(n >> (8 * i)); // little-endian
}

void ipd_cipher_seal(IPDCipher *c, uint8_t *buf, size_t n) {
    uint8_t nonce[24];
    nextNonce(c, nonce);
    crypto_aead_lock(buf, buf + n, c->key, nonce, NULL, 0, buf, n);
}

BOOL ipd_cipher_open(IPDCipher *c, uint8_t *buf, size_t n) {
    if (n < 16) return NO;
    uint8_t nonce[24];
    nextNonce(c, nonce);
    return crypto_aead_unlock(buf, buf + n - 16, c->key, nonce, NULL, 0, buf, n - 16) == 0;
}

void ipd_cipher_wipe(IPDCipher *c) { crypto_wipe(c, sizeof *c); }
void ipd_x25519_public(uint8_t pk[32], const uint8_t sk[32]) { crypto_x25519_public_key(pk, sk); }
void ipd_x25519(uint8_t shared[32], const uint8_t sk[32], const uint8_t pk[32]) { crypto_x25519(shared, sk, pk); }
void ipd_blake2b(uint8_t *out, size_t outLen, const uint8_t *msg, size_t len) { crypto_blake2b(out, outLen, msg, len); }
void ipd_wipe(void *p, size_t n) { crypto_wipe(p, n); }

uint32_t ipd_derive_session(IPDCipher *tx, IPDCipher *rx,
                            const uint8_t ssk[32], const uint8_t spk[32],
                            const uint8_t esk[32], const uint8_t epk[32],
                            const uint8_t hs[32], const uint8_t he[32],
                            const uint8_t nc[32], const uint8_t nh[32]) {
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
    return (uint32_t)(v % 1000000);
}

void ipd_udp_key(uint8_t out[32], const uint8_t k[32]) {
    uint8_t msg[9 + 32];
    memcpy(msg, "ipd-udp/1", 9);
    memcpy(msg + 9, k, 32);
    crypto_blake2b(out, 32, msg, sizeof msg);
    crypto_wipe(msg, sizeof msg);
}

BOOL ipd_open_datagram(const uint8_t key[32], uint8_t *dg, size_t n, uint8_t **body, size_t *bodyLen) {
    if (n < 8 + 16 + 1) return NO;
    uint8_t nonce[24] = {0};
    for (int i = 0; i < 8; i++) nonce[i] = dg[7 - i]; // BE seq → LE nonce
    nonce[8] = 0x75;
    size_t len = n - 8 - 16;
    if (crypto_aead_unlock(dg + 8, dg + n - 16, key, nonce, NULL, 0, dg + 8, len) != 0) return NO;
    *body = dg + 8;
    *bodyLen = len;
    return YES;
}

size_t ipd_seal_datagram(const uint8_t key[32], uint64_t seq, const uint8_t *body, size_t n, uint8_t *out) {
    uint8_t nonce[24] = {0};
    for (int i = 0; i < 8; i++) {
        out[7 - i] = (uint8_t)(seq >> (8 * i)); // BE seq in front
        nonce[i] = (uint8_t)(seq >> (8 * i));   // LE in the nonce
    }
    nonce[8] = 0x75;
    memmove(out + 8, body, n);
    crypto_aead_lock(out + 8, out + 8 + n, key, nonce, NULL, 0, out + 8, n);
    return 8 + n + 16;
}

static NSString *const kTrustedKey = @"ipd.trustedHosts"; // hex public key → computer name

static NSString *hexString(const uint8_t *b, size_t n) {
    NSMutableString *s = [NSMutableString stringWithCapacity:n * 2];
    for (size_t i = 0; i < n; i++) [s appendFormat:@"%02x", b[i]];
    return s;
}

@implementation IPDSecure {
    uint8_t _sk[32], _pk[32];
    NSLock *_lock;
}

+ (instancetype)shared {
    static IPDSecure *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [IPDSecure new]; });
    return s;
}

- (instancetype)init {
    if ((self = [super init])) {
        _lock = [NSLock new];
        // The secret key lives in a file: a fake-signed app may lack the entitlements the Keychain wants.
        NSURL *dir = [[NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject
                      URLByAppendingPathComponent:@"ipad-display"];
        [NSFileManager.defaultManager createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil error:nil];
        NSURL *file = [dir URLByAppendingPathComponent:@"identity.key"];
        NSData *d = [NSData dataWithContentsOfURL:file];
        if (d.length == 32) {
            memcpy(_sk, d.bytes, 32);
        } else {
            arc4random_buf(_sk, 32);
            [[NSData dataWithBytes:_sk length:32] writeToURL:file atomically:YES];
        }
        ipd_x25519_public(_pk, _sk);
    }
    return self;
}

- (void)copySecretKey:(uint8_t[32])sk publicKey:(uint8_t[32])pk {
    memcpy(sk, _sk, 32);
    [self copyPublicKey:pk];
}

- (void)copyPublicKey:(uint8_t[32])pk {
    memcpy(pk, _pk, 32);
}

- (NSString *)trustedNameForKey:(const uint8_t[32])pk {
    [_lock lock];
    NSString *name = [NSUserDefaults.standardUserDefaults dictionaryForKey:kTrustedKey][hexString(pk, 32)];
    [_lock unlock];
    return name;
}

- (BOOL)isTrustedKeyPrefix:(NSString *)hexPrefix {
    if (hexPrefix.length < 8) return NO;
    [_lock lock];
    NSDictionary *d = [NSUserDefaults.standardUserDefaults dictionaryForKey:kTrustedKey];
    [_lock unlock];
    for (NSString *k in d) if ([k hasPrefix:hexPrefix.lowercaseString]) return YES;
    return NO;
}

- (void)trustKey:(const uint8_t[32])pk name:(NSString *)name {
    [_lock lock];
    NSMutableDictionary *d = [[NSUserDefaults.standardUserDefaults dictionaryForKey:kTrustedKey] mutableCopy] ?: [NSMutableDictionary dictionary];
    d[hexString(pk, 32)] = name ?: @"";
    [NSUserDefaults.standardUserDefaults setObject:d forKey:kTrustedKey];
    [_lock unlock];
}

@end

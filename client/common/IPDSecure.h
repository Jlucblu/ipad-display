// Pairing keys and encryption for network connections — see "Secure channel" in PROTOCOL.md.
#import <Foundation/Foundation.h>

// One direction of the encrypted channel: XChaCha20-Poly1305 with a message counter as the nonce.
typedef struct {
    uint8_t key[32];
    uint64_t counter;
} IPDCipher;

void ipd_cipher_init(IPDCipher *c, const uint8_t key[32]);
// Encrypts buf[0..n) in place and appends the 16-byte tag at buf[n]; buf needs n + 16 bytes.
void ipd_cipher_seal(IPDCipher *c, uint8_t *buf, size_t n);
// Checks and decrypts buf[0..n) (tag included) in place; the plaintext is buf[0..n-16).
BOOL ipd_cipher_open(IPDCipher *c, uint8_t *buf, size_t n);
void ipd_cipher_wipe(IPDCipher *c);

void ipd_x25519_public(uint8_t pk[32], const uint8_t sk[32]);
void ipd_x25519(uint8_t shared[32], const uint8_t sk[32], const uint8_t pk[32]);
void ipd_blake2b(uint8_t *out, size_t outLen, const uint8_t *msg, size_t len);
void ipd_wipe(void *p, size_t n);

// Initializes both client ciphers and returns the pairing code. hs and he are host public keys.
uint32_t ipd_derive_session(IPDCipher *tx, IPDCipher *rx,
                            const uint8_t ssk[32], const uint8_t spk[32],
                            const uint8_t esk[32], const uint8_t epk[32],
                            const uint8_t hs[32], const uint8_t he[32],
                            const uint8_t nc[32], const uint8_t nh[32]);

// UDP media: key from the host→client key, and in-place opening of one datagram
// (u64 BE seq · ciphertext · tag). On success *body points into dg.
void ipd_udp_key(uint8_t out[32], const uint8_t hostToClientKey[32]);
BOOL ipd_open_datagram(const uint8_t key[32], uint8_t *dg, size_t n, uint8_t **body, size_t *bodyLen);
// Seals one datagram the same way (client → host, with the key from the client→host key); out needs
// n + 24 bytes. Returns its length.
size_t ipd_seal_datagram(const uint8_t key[32], uint64_t seq, const uint8_t *body, size_t n, uint8_t *out);

// This device's long-term key and the computers it trusts.
@interface IPDSecure : NSObject
+ (instancetype)shared;
- (void)copyPublicKey:(uint8_t[32])pk;
- (void)copySecretKey:(uint8_t[32])sk publicKey:(uint8_t[32])pk;
- (NSString *)trustedNameForKey:(const uint8_t[32])pk;
- (void)trustKey:(const uint8_t[32])pk name:(NSString *)name;
// Whether any trusted key starts with these hex digits (the id computers announce over Bonjour).
- (BOOL)isTrustedKeyPrefix:(NSString *)hexPrefix;
@end

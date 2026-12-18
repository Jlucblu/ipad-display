// Shared vectors with host/src/secure.rs.
#import "IPDSecure.h"
#include <assert.h>
#include <stdio.h>

static void checkHex(const uint8_t *bytes, size_t n, const char *want) {
    char hex[129];
    assert(n <= 64);
    for (size_t i = 0; i < n; i++) snprintf(hex + 2 * i, 3, "%02x", bytes[i]);
    assert(strcmp(hex, want) == 0);
}

static void testTCP(void) {
    const uint8_t ssk[32] = {[0 ... 31] = 1}, esk[32] = {[0 ... 31] = 2};
    const uint8_t hostStatic[32] = {[0 ... 31] = 3}, hostEph[32] = {[0 ... 31] = 4};
    const uint8_t nc[32] = {[0 ... 31] = 5}, nh[32] = {[0 ... 31] = 6};
    uint8_t spk[32], epk[32], hs[32], he[32];
    ipd_x25519_public(spk, ssk);
    ipd_x25519_public(epk, esk);
    ipd_x25519_public(hs, hostStatic);
    ipd_x25519_public(he, hostEph);
    IPDCipher tx, rx, receiver;
    uint32_t code = ipd_derive_session(&tx, &rx, ssk, spk, esk, epk, hs, he, nc, nh);
    checkHex(tx.key, 32, "ab1ab093317e2d80e7062971b4128183fcfd17b1042b44ad59762f2d91522f9d");
    checkHex(rx.key, 32, "038cbafe163d4f39c7e587e4acb5be519693068ed904e553aac725ec28a242c9");
    assert(code == 315379);

    ipd_cipher_init(&receiver, tx.key);
    const uint8_t body[] = "\x21hello";
    for (int i = 0; i < 3; i++) {
        uint8_t buf[sizeof body - 1 + 16];
        memcpy(buf, body, sizeof body - 1);
        ipd_cipher_seal(&tx, buf, sizeof body - 1);
        if (i == 0) checkHex(buf, sizeof buf, "e5989843a3a110e8c50df6d8e6fcd6e997ceb13a0929");

        IPDCipher fresh;
        ipd_cipher_init(&fresh, tx.key);
        uint8_t copy[sizeof buf];
        memcpy(copy, buf, sizeof buf);
        if (i == 0) copy[sizeof copy - 1] ^= 1; // bad tag, then out of order
        assert(!ipd_cipher_open(&fresh, copy, sizeof copy));
        assert(ipd_cipher_open(&receiver, buf, sizeof buf));
        assert(memcmp(buf, body, sizeof body - 1) == 0);
    }
}

static void testDatagram(void) {
    uint8_t key[32];
    memset(key, 7, 32);
    const uint8_t body[] = "\x21hello";
    uint8_t out[64];
    size_t n = ipd_seal_datagram(key, 0x0102030405060708ULL, body, 6, out);
    checkHex(out, n, "0102030405060708702d9ab17edbc1bc11e548406c00eda02a8bdd33720c");
    uint8_t *b, copy[64];
    size_t bl;
    memcpy(copy, out, n);
    copy[n - 1] ^= 1;
    assert(!ipd_open_datagram(key, copy, n, &b, &bl));
    memcpy(copy, out, n);
    copy[7] ^= 1;
    assert(!ipd_open_datagram(key, copy, n, &b, &bl));
    assert(ipd_open_datagram(key, out, n, &b, &bl));
    assert(bl == 6 && memcmp(b, body, 6) == 0);
}

int main(void) {
    testTCP();
    testDatagram();
    printf("ok    TCP and datagram sealing match the host\n");
    return 0;
}

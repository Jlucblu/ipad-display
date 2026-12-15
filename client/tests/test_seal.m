// The iPad's datagram sealing must match the host's (host/src/secure.rs, datagram_bytes_match_the_client).
#import "IPDSecure.h"
#include <stdio.h>

int main(void) {
    uint8_t key[32];
    memset(key, 7, 32);
    const uint8_t body[] = "\x21hello";
    uint8_t out[64];
    size_t n = ipd_seal_datagram(key, 0x0102030405060708ULL, body, 6, out);
    char hex[129] = {0};
    for (size_t i = 0; i < n; i++) snprintf(hex + 2 * i, 3, "%02x", out[i]);
    const char *want = "0102030405060708702d9ab17edbc1bc11e548406c00eda02a8bdd33720c";
    if (strcmp(hex, want) != 0) { printf("FAIL  sealed %s\n      want   %s\n", hex, want); return 1; }
    uint8_t *b; size_t bl;
    if (!ipd_open_datagram(key, out, n, &b, &bl) || bl != 6 || memcmp(b, body, 6) != 0) { printf("FAIL  open\n"); return 1; }
    printf("ok    seal matches the host\n");
    return 0;
}

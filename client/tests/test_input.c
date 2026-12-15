// Tests for the UDP input packer: make -C client test
#include "IPDInput.h"
#include <stdio.h>
#include <string.h>

static int failures;
#define CHECK(c) do { if (!(c)) { printf("FAIL  %s:%d  %s\n", __FILE__, __LINE__, #c); failures++; } } while (0)

// The same bytes are checked by the host (host/src/input.rs, test client_layout): the two must agree.
static void t_layout(void) {
    IPDPresses p = {0};
    p.next = 7;
    CHECK(ipd_presses_add(&p, 1, 1, 0x0102, 0x0304) == 7);
    uint8_t b[IPD_INPUT_BODY_MAX];
    size_t n = ipd_input_body(&p, 0xFFFF, 0x8000, 0x01020304, b);
    const uint8_t want[] = {0x21, 0xFF, 0xFF, 0x80, 0x00, 0x01, 0x02, 0x03, 0x04, 1, 0x00, 0x07, 1, 1, 0x01, 0x02, 0x03, 0x04};
    CHECK(n == sizeof want);
    CHECK(memcmp(b, want, sizeof want) == 0);
    printf("ok    layout\n");
}

static void t_keeps_the_last_four_oldest_first(void) {
    IPDPresses p = {0};
    for (int i = 0; i < 6; i++) ipd_presses_add(&p, (uint8_t)(1 + i % 2), 0, (uint16_t)i, 0);
    CHECK(p.count == 4);
    for (int i = 0; i < 4; i++) CHECK(p.kept[i].number == i + 2 && p.kept[i].x == i + 2);
    uint8_t b[IPD_INPUT_BODY_MAX];
    CHECK(ipd_input_body(&p, 0, 0, 0, b) == IPD_INPUT_BODY_MAX);
    printf("ok    keeps_the_last_four_oldest_first\n");
}

static void t_numbers_wrap(void) {
    IPDPresses p = {0};
    p.next = 65535;
    CHECK(ipd_presses_add(&p, 1, 0, 0, 0) == 65535);
    CHECK(ipd_presses_add(&p, 2, 0, 0, 0) == 0);
    printf("ok    numbers_wrap\n");
}

static void t_no_presses(void) {
    IPDPresses p = {0};
    uint8_t b[IPD_INPUT_BODY_MAX];
    CHECK(ipd_input_body(&p, 1, 2, 3, b) == 10);
    CHECK(b[9] == 0);
    printf("ok    no_presses\n");
}

int main(void) {
    t_layout();
    t_keeps_the_last_four_oldest_first();
    t_numbers_wrap();
    t_no_presses();
    if (failures) { printf("%d check(s) failed\n", failures); return 1; }
    printf("input: all passed\n");
    return 0;
}

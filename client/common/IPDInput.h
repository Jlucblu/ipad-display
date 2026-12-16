// Pointer input over UDP (network sessions) — see "UDP input" in PROTOCOL.md. Pure C, tested on the
// Mac (client/tests/test_input.c).
//
// Moves go as datagrams: a lost one is replaced by the next. Presses and releases are numbered; every
// datagram repeats the last few, and they also go over TCP, so the host applies each exactly once.
#pragma once
#include <stddef.h>
#include <stdint.h>

#define IPD_UP_INPUT 0x21 // datagram kinds, client → host
#define IPD_UP_SHOWN 0x22
#define IPD_UP_NACK 0x23
#define IPD_UP_SHOWN_AT 0x24 // u32 frame id · u32 client ms (hosts that set INPUT_UDP flags bit 0)
#define IPD_PRESSES_KEPT 4
// largest INPUT body: kind · u16 x · u16 y · u32 ms · u8 n · n × 8
#define IPD_INPUT_BODY_MAX (1 + 9 + 8 * IPD_PRESSES_KEPT)

typedef struct {
    uint16_t number;
    uint8_t action; // 1 down, 2 up
    uint8_t button; // 0 left, 1 right, 2 middle
    uint16_t x, y;
} IPDPress;

typedef struct {
    IPDPress kept[IPD_PRESSES_KEPT]; // oldest first
    int count;
    uint16_t next; // number of the next press
} IPDPresses;

// Records a press (action 1) or release (2) and returns its number.
uint16_t ipd_presses_add(IPDPresses *p, uint8_t action, uint8_t button, uint16_t x, uint16_t y);
// Writes an INPUT body (kind byte first) with the position, the send time and the kept presses.
size_t ipd_input_body(const IPDPresses *p, uint16_t x, uint16_t y, uint32_t ms, uint8_t out[IPD_INPUT_BODY_MAX]);

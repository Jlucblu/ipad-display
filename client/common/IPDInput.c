#include "IPDInput.h"
#include <string.h>

static void put16(uint8_t *b, uint16_t v) { b[0] = (uint8_t)(v >> 8); b[1] = (uint8_t)v; }
static void put32(uint8_t *b, uint32_t v) { put16(b, (uint16_t)(v >> 16)); put16(b + 2, (uint16_t)v); }

uint16_t ipd_presses_add(IPDPresses *p, uint8_t action, uint8_t button, uint16_t x, uint16_t y) {
    if (p->count == IPD_PRESSES_KEPT) {
        memmove(p->kept, p->kept + 1, sizeof p->kept[0] * (IPD_PRESSES_KEPT - 1));
        p->count--;
    }
    uint16_t n = p->next++;
    p->kept[p->count++] = (IPDPress){n, action, button, x, y};
    return n;
}

size_t ipd_input_body(const IPDPresses *p, uint16_t x, uint16_t y, uint32_t ms, uint8_t out[IPD_INPUT_BODY_MAX]) {
    out[0] = IPD_UP_INPUT;
    put16(out + 1, x);
    put16(out + 3, y);
    put32(out + 5, ms);
    out[9] = (uint8_t)p->count;
    uint8_t *t = out + 10;
    for (int i = 0; i < p->count; i++, t += 8) {
        const IPDPress *k = &p->kept[i];
        put16(t, k->number);
        t[2] = k->action;
        t[3] = k->button;
        put16(t + 4, k->x);
        put16(t + 6, k->y);
    }
    return (size_t)(t - out);
}

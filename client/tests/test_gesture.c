#include "IPDGesture.h"
#include <math.h>
#include <stdio.h>
#include <stdlib.h>

static int failures;
#define CHECK(c) do { if (!(c)) { printf("FAIL %s:%d: %s\n", __FILE__, __LINE__, #c); failures++; } } while (0)

static IPDGestureAction actions[16];
static int count;
static const IPDGestureTouch fingers[] = {
    {1, 10, 20}, {2, 110, 20}, {3, 210, 20}, {4, 310, 20}
};

static void record(void *context, IPDGestureAction a) {
    if (count == 16) abort();
    actions[count++] = a;
}

static IPDGesture begin(int n) {
    IPDGesture g;
    count = 0;
    ipd_gesture_init(&g, record, NULL);
    ipd_gesture_began(&g, fingers, n, 0);
    return g;
}

static void expect(int i, IPDGestureKind kind, double x, double y) {
    CHECK(i < count && actions[i].kind == kind);
    CHECK(fabs(actions[i].x - x) < 1e-6 && fabs(actions[i].y - y) < 1e-6);
}

static void click(int i, bool right, double x) {
    expect(i, IPDGMove, x, 20);
    expect(i+1, IPDGDown, x, 20);
    expect(i+2, IPDGUp, x, 20);
    for (int j = i; j < i+3; j++) CHECK(actions[j].right == right);
}

static void tap(void) {
    IPDGesture g = begin(1);
    ipd_gesture_ended(&g, fingers, 1, .1, false);
    CHECK(count == 4 && ipd_gesture_deadline(&g) < 0);
    expect(0, IPDGMove, 10, 20); // initial cursor placement
    click(1, false, 10);
    CHECK(actions[3].singleTap);
}

static void drag(bool longPress) {
    IPDGesture g = begin(1);
    IPDGestureTouch p = {1, 20, 20};
    ipd_gesture_moved(&g, &p, 1, .1);
    CHECK(ipd_gesture_deadline(&g) == .45);
    ipd_gesture_tick(&g, .44);
    CHECK(count == 1);
    if (longPress) {
        ipd_gesture_tick(&g, .45);
        CHECK(count == 2);
    }
    p.x = 21;
    ipd_gesture_moved(&g, &p, 1, longPress ? .5 : .2);
    CHECK(ipd_gesture_deadline(&g) < 0);
    p.y = 40;
    ipd_gesture_ended(&g, &p, 1, .6, false);
    CHECK(count == 4);
    expect(1, IPDGDown, 10, 20);
    expect(2, IPDGMove, 21, 20);
    expect(3, IPDGUp, 21, 40);
    CHECK(!actions[3].singleTap);
}

static void two_taps(void) {
    IPDGesture g = begin(2);
    ipd_gesture_ended(&g, fingers, 2, .2, false);
    CHECK(count == 4);
    expect(0, IPDGMove, 60, 20);
    click(1, true, 60);

    g = begin(1);
    IPDGestureTouch nearby = {2, 30, 20};
    ipd_gesture_began(&g, &nearby, 1, .05);
    ipd_gesture_ended(&g, fingers, 1, .06, false);
    ipd_gesture_ended(&g, &nearby, 1, .1, false);
    CHECK(count == 9);
    click(2, false, 20);
    click(5, false, 20);
    expect(8, IPDGDoubleTapLog, 20, 0);
}

static void scroll(void) {
    IPDGesture g = begin(2);
    IPDGestureTouch moved[] = {{1, 30, 10}, {2, 130, 10}};
    ipd_gesture_moved(&g, moved, 2, .05);
    ipd_gesture_ended(&g, moved, 2, .1, false);
    CHECK(count == 3);
    expect(1, IPDGScroll, 20, -10);
    expect(2, IPDGInertia, 240, -120);

    g = begin(2);
    ipd_gesture_moved(&g, moved, 2, .05);
    ipd_gesture_ended(&g, moved, 1, .1, false);
    moved[1].x += 4;
    ipd_gesture_moved(&g, moved+1, 1, .15);
    expect(2, IPDGScroll, 4, 0); // no jump when the first finger lifts
    ipd_gesture_ended(&g, moved+1, 1, .3, false);
    CHECK(count == 3);
}

static void three(void) {
    IPDGesture g = begin(3);
    ipd_gesture_ended(&g, fingers, 1, .1, false);
    ipd_gesture_ended(&g, fingers+1, 2, .4, false);
    CHECK(count == 1 && actions[0].kind == IPDGTap);

    g = begin(3);
    CHECK(ipd_gesture_deadline(&g) == .8);
    ipd_gesture_tick(&g, .8);
    ipd_gesture_ended(&g, fingers, 3, .9, false);
    CHECK(count == 1 && actions[0].kind == IPDGHold);

    g = begin(3);
    IPDGestureTouch moved[] = {{1, 10, -50}, {2, 110, -50}, {3, 210, -50}};
    ipd_gesture_moved(&g, moved, 3, .1);
    ipd_gesture_ended(&g, moved, 3, .2, false);
    CHECK(count == 1);
    expect(0, IPDGSwipe, 0, -1);
}

static void partial_lift(void) {
    IPDGesture g = begin(3);
    ipd_gesture_ended(&g, fingers, 1, .1, false);
    CHECK(ipd_gesture_deadline(&g) < 0);
    IPDGestureTouch moved[] = {{2, 180, 20}, {3, 280, 20}};
    ipd_gesture_moved(&g, moved, 2, .2);
    ipd_gesture_tick(&g, .9);
    ipd_gesture_ended(&g, moved, 2, 1, false);
    CHECK(count == 0);

    g = begin(3);
    ipd_gesture_ended(&g, fingers, 1, .1, false);
    ipd_gesture_tick(&g, .8);
    CHECK(count == 0);

    g = begin(3);
    ipd_gesture_ended(&g, fingers, 1, .1, true);
    ipd_gesture_ended(&g, fingers+1, 2, .2, false);
    CHECK(count == 0);

    g = begin(3);
    ipd_gesture_ended(&g, fingers, 1, .1, false);
    ipd_gesture_ended(&g, fingers+1, 2, .2, true);
    CHECK(count == 0);

    g = begin(3);
    ipd_gesture_ended(&g, fingers, 1, .1, false);
    ipd_gesture_began(&g, fingers+3, 1, .2);
    ipd_gesture_moved(&g, moved, 2, .3);
    ipd_gesture_tick(&g, .9);
    CHECK(count == 0);

    g = begin(4);
    ipd_gesture_ended(&g, fingers, 4, .2, false);
    CHECK(count == 0);
}

int main(void) {
    tap();
    drag(false);
    drag(true);
    two_taps();
    scroll();
    three();
    partial_lift();
    if (failures) { printf("test_gesture: %d failed\n", failures); return 1; }
    printf("test_gesture: all passed\n");
    return 0;
}

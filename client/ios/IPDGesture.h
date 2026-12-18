// Touch gestures → mouse actions (pure C, tested on the Mac: client/tests/test_gesture.c). One finger
// clicks, drags and long-presses; two scroll (with inertia) or right-click; three tap, hold or swipe.
// IPDTouchMouse feeds it UIKit touches and turns its actions into pointer messages.
#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct {
    uintptr_t id;
    double x, y;
} IPDGestureTouch;

typedef enum {
    IPDGMove, IPDGDown, IPDGUp, IPDGScroll, IPDGInertia,
    IPDGTap, IPDGHold, IPDGSwipe, IPDGDoubleTapLog
} IPDGestureKind;

typedef struct {
    IPDGestureKind kind;
    double x, y; // position or delta (pt), velocity (pt/s), swipe direction, or spread (x)
    bool right;
    bool singleTap; // update the keyboard anchor on pointer up
} IPDGestureAction;

typedef void (*IPDGestureEmit)(void *context, IPDGestureAction action);
typedef struct { double x, y; } IPDGesturePoint;

typedef struct {
    IPDGestureEmit emit;
    void *context;
    enum { TMIdle, TMPending, TMDrag, TMTwo, TMThree, TMThreeTapOnly, TMDone } state;
    IPDGestureTouch active[3];
    size_t count;
    IPDGesturePoint start, lastC, vel;
    double deadline, startT, lastMoveT, twoSpread;
    bool twoMoved;
} IPDGesture;

void ipd_gesture_init(IPDGesture *g, IPDGestureEmit emit, void *context);
// One batch per event, containing the changed touches. Times are monotonic seconds.
void ipd_gesture_began(IPDGesture *g, const IPDGestureTouch *touches, size_t n, double t);
void ipd_gesture_moved(IPDGesture *g, const IPDGestureTouch *touches, size_t n, double t);
void ipd_gesture_ended(IPDGesture *g, const IPDGestureTouch *touches, size_t n, double t, bool cancelled);
double ipd_gesture_deadline(const IPDGesture *g); // negative when no timer is needed
void ipd_gesture_tick(IPDGesture *g, double t);

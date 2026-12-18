#include "IPDGesture.h"
#include <math.h>

static const double kSlop = 10;
static const double kLongPress = 0.45;
static const double kTwoTapMax = 0.3;
static const double kDoubleTapSpread = 45;
static const double kThreeTapMax = 0.5;
static const double kThreeHold = 0.8;
static const double kSwipeDistance = 60;
static const double kInertiaMin = 120;

typedef IPDGesturePoint Point;

static Point point(IPDGestureTouch p) { return (Point){p.x, p.y}; }
static double dist(Point a, Point b) { return hypot(a.x - b.x, a.y - b.y); }

static Point centroid(const IPDGesture *g) {
    Point c = {0};
    for (size_t i = 0; i < g->count; i++) {
        c.x += g->active[i].x;
        c.y += g->active[i].y;
    }
    return (Point){c.x / g->count, c.y / g->count};
}

static void sendAction(IPDGesture *g, IPDGestureKind kind, Point p) {
    g->emit(g->context, (IPDGestureAction){kind, p.x, p.y, false, false});
}

static void click(IPDGesture *g, bool right) {
    Point p = g->start;
    g->emit(g->context, (IPDGestureAction){IPDGMove, p.x, p.y, right, false});
    g->emit(g->context, (IPDGestureAction){IPDGDown, p.x, p.y, right, false});
    g->emit(g->context, (IPDGestureAction){IPDGUp, p.x, p.y, right, g->state == TMPending});
}

void ipd_gesture_init(IPDGesture *g, IPDGestureEmit emit, void *context) {
    *g = (IPDGesture){.emit = emit, .context = context, .deadline = -1};
}

double ipd_gesture_deadline(const IPDGesture *g) { return g->deadline; }

static void startDrag(IPDGesture *g) {
    g->deadline = -1;
    g->state = TMDrag;
    sendAction(g, IPDGDown, g->start);
}

void ipd_gesture_tick(IPDGesture *g, double t) {
    if (g->deadline < 0 || t < g->deadline) return;
    if (g->state == TMPending) startDrag(g);
    else if (g->state == TMThree) {
        g->deadline = -1;
        g->state = TMDone;
        sendAction(g, IPDGHold, (Point){0});
    }
}

void ipd_gesture_began(IPDGesture *g, const IPDGestureTouch *touches, size_t n, double t) {
    if (!n) return;
    // Beyond three fingers only the count and a drag's primary touch matter.
    for (size_t i = 0; i < n; i++) {
        if (g->count < 3) g->active[g->count] = touches[i];
        g->count++;
    }
    if (g->state == TMDrag || g->state == TMDone) return;
    if (g->state == TMTwo && g->count <= 2) return;
    if (g->state == TMThreeTapOnly && g->count <= 3) return;
    g->deadline = -1;
    if (g->count > 3 || (g->state == TMTwo && g->twoMoved && t - g->startT >= 0.3)) {
        g->state = TMDone;
        return;
    }
    g->startT = t;
    g->start = centroid(g);
    if (g->count == 3) {
        g->state = TMThree;
        g->deadline = t + kThreeHold;
        return;
    }
    if (g->count == 1) {
        g->state = TMPending;
        g->deadline = t + kLongPress;
    } else {
        g->state = TMTwo;
        g->lastC = g->start;
        g->twoSpread = dist(point(g->active[0]), point(g->active[1]));
        g->twoMoved = false;
        g->vel = (Point){0};
        g->lastMoveT = t;
    }
    sendAction(g, IPDGMove, g->start);
}

void ipd_gesture_moved(IPDGesture *g, const IPDGestureTouch *touches, size_t n, double t) {
    if (g->state == TMIdle || g->state == TMDone || g->state == TMThreeTapOnly) return;
    bool primary = false;
    for (size_t i = 0; i < n; i++) {
        for (size_t j = 0; j < g->count && j < 3; j++) {
            if (touches[i].id != g->active[j].id) continue;
            g->active[j] = touches[i];
            if (j == 0) primary = true;
        }
    }
    if (g->state == TMPending || g->state == TMDrag) {
        if (!primary) return;
        Point p = point(g->active[0]);
        if (g->state == TMPending) {
            if (dist(p, g->start) <= kSlop) return;
            startDrag(g);
        }
        sendAction(g, IPDGMove, p);
        return;
    }
    Point c = centroid(g);
    if (g->state == TMTwo) {
        if (!g->twoMoved && dist(c, g->start) <= kSlop) return;
        g->twoMoved = true;
        Point d = {c.x - g->lastC.x, c.y - g->lastC.y};
        g->lastC = c;
        sendAction(g, IPDGScroll, d);
        double dt = t - g->lastMoveT;
        g->lastMoveT = t;
        if (dt > 0.001) {
            g->vel.x = 0.6 * d.x / dt + 0.4 * g->vel.x;
            g->vel.y = 0.6 * d.y / dt + 0.4 * g->vel.y;
        }
    } else if (g->state == TMThree) {
        double dx = c.x - g->start.x, dy = c.y - g->start.y;
        double distance = hypot(dx, dy);
        if (distance > kSlop * 2) g->deadline = -1;
        if (distance > kSwipeDistance) {
            g->state = TMDone;
            Point direction = {0};
            if (fabs(dx) > fabs(dy)) direction.x = dx > 0 ? 1 : -1;
            else direction.y = dy > 0 ? 1 : -1;
            sendAction(g, IPDGSwipe, direction);
        }
    }
}

static void finishTwo(IPDGesture *g, double t) {
    if (!g->twoMoved && t - g->startT < kTwoTapMax) {
        if (g->twoSpread < kDoubleTapSpread) {
            // The second tap landed before the first lift was reported.
            click(g, false);
            click(g, false);
            sendAction(g, IPDGDoubleTapLog, (Point){g->twoSpread, 0});
        } else click(g, true);
    } else if (g->twoMoved && t - g->lastMoveT < 0.08 && hypot(g->vel.x, g->vel.y) > kInertiaMin) {
        sendAction(g, IPDGInertia, g->vel);
    }
}

void ipd_gesture_ended(IPDGesture *g, const IPDGestureTouch *touches, size_t n, double t, bool cancelled) {
    for (size_t i = 0; i < n && g->count; i++) {
        if (g->state == TMDrag && touches[i].id == g->active[0].id) {
            sendAction(g, IPDGUp, point(touches[i]));
            g->state = TMDone;
        }
        if (g->state == TMDrag || g->state == TMDone) {
            g->count--;
            continue;
        }
        for (size_t j = 0; j < g->count; j++) {
            if (g->active[j].id != touches[i].id) continue;
            g->active[j] = g->active[--g->count];
            break;
        }
    }
    // A partial lift shifts the centroid. Only a tap can still finish.
    if (g->state == TMThree || g->state == TMThreeTapOnly) {
        g->deadline = -1;
        g->state = cancelled ? TMDone : TMThreeTapOnly;
    }
    if (g->count) {
        if (g->state == TMTwo) g->lastC = centroid(g);
        return;
    }
    g->deadline = -1;
    if (!cancelled) {
        if (g->state == TMPending) click(g, false);
        else if (g->state == TMTwo) finishTwo(g, t);
        else if (g->state == TMThreeTapOnly && t - g->startT < kThreeTapMax)
            sendAction(g, IPDGTap, (Point){0});
    }
    g->state = TMIdle;
}

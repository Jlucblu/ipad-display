#include "IPDIcons.h"
#include <math.h>

// iOS aborts on a corner larger than half the rectangle (a nearly empty battery is a thin sliver)
static void roundRect(CGContextRef c, CGRect r, CGFloat radius) {
    CGFloat most = (r.size.width < r.size.height ? r.size.width : r.size.height) / 2;
    if (radius > most) radius = most;
    if (radius < 0) radius = 0;
    CGPathRef p = CGPathCreateWithRoundedRect(r, radius, radius, NULL);
    CGContextAddPath(c, p);
    CGPathRelease(p);
}

void ipd_icon_stats(CGContextRef c, CGFloat s, CGColorRef color) {
    CGContextSetFillColorWithColor(c, color);
    const CGFloat bw = 0.2 * s, bottom = 0.88 * s, heights[3] = {0.36, 0.58, 0.8};
    for (int i = 0; i < 3; i++) {
        CGFloat x = (0.1 + 0.3 * i) * s, hh = heights[i] * s;
        roundRect(c, CGRectMake(x, bottom - hh, bw, hh), 0.04 * s);
    }
    CGContextFillPath(c);
}

void ipd_icon_keyboard(CGContextRef c, CGFloat s, CGColorRef color) {
    CGFloat lw = 0.06 * s;
    CGRect body = CGRectMake(0.05 * s + lw / 2, 0.2 * s, 0.9 * s - lw, 0.6 * s);
    CGContextSetStrokeColorWithColor(c, color);
    CGContextSetLineWidth(c, lw);
    roundRect(c, body, 0.08 * s);
    CGContextStrokePath(c);
    CGContextSetFillColorWithColor(c, color);
    CGFloat k = 0.09 * s, gap = (0.7 * s - 5 * k) / 4;
    for (int row = 0; row < 2; row++)
        for (int i = 0; i < 5; i++)
            CGContextAddRect(c, CGRectMake(0.15 * s + i * (k + gap), (0.31 + row * 0.15) * s, k, k));
    CGContextAddRect(c, CGRectMake(0.3 * s, 0.61 * s, 0.4 * s, k));
    CGContextFillPath(c);
}

void ipd_icon_speed(CGContextRef c, CGFloat s, CGColorRef color) {
    CGFloat cx = 0.5 * s, cy = 0.64 * s, r = 0.4 * s, lw = 0.07 * s;
    CGContextSetStrokeColorWithColor(c, color);
    CGContextSetFillColorWithColor(c, color);
    CGContextSetLineWidth(c, lw);
    CGContextSetLineCap(c, kCGLineCapRound);
    // the dial: the upper half (y-down: angles grow clockwise, π is left, 1.5π up, 2π right)
    CGContextAddArc(c, cx, cy, r, M_PI + 0.12, 2 * M_PI - 0.12, 0);
    CGContextStrokePath(c);
    // ticks at the left, the top and the right
    for (int i = 0; i < 3; i++) {
        double a = M_PI + 0.35 + i * (M_PI - 0.7) / 2;
        CGContextMoveToPoint(c, cx + cos(a) * r * 0.78, cy + sin(a) * r * 0.78);
        CGContextAddLineToPoint(c, cx + cos(a) * r * 0.62, cy + sin(a) * r * 0.62);
    }
    CGContextSetLineWidth(c, lw * 0.7);
    CGContextStrokePath(c);
    // the needle, far to the right
    double a = 1.8 * M_PI;
    CGContextSetLineWidth(c, lw);
    CGContextMoveToPoint(c, cx, cy);
    CGContextAddLineToPoint(c, cx + cos(a) * r * 0.85, cy + sin(a) * r * 0.85);
    CGContextStrokePath(c);
    CGContextAddEllipseInRect(c, CGRectMake(cx - 0.08 * s, cy - 0.08 * s, 0.16 * s, 0.16 * s));
    CGContextFillPath(c);
}

void ipd_icon_battery(CGContextRef c, CGFloat w, CGFloat h, CGColorRef color, double level, bool charging) {
    CGFloat lw = h * 0.1, nub = w * 0.08;
    CGRect body = CGRectMake(lw / 2, lw / 2, w - nub - lw, h - lw);
    CGContextSetStrokeColorWithColor(c, color);
    CGContextSetFillColorWithColor(c, color);
    CGContextSetLineWidth(c, lw);
    roundRect(c, body, h * 0.18);
    CGContextStrokePath(c);
    roundRect(c, CGRectMake(w - nub, h * 0.32, nub, h * 0.36), nub * 0.4);
    CGContextFillPath(c);
    CGRect in = CGRectInset(body, lw * 1.5, lw * 1.5);
    if (charging) {
        // a bolt across the middle of the body
        CGFloat x = in.origin.x, y = in.origin.y, iw = in.size.width, ih = in.size.height;
        CGPoint bolt[] = {
            {x + iw * 0.56, y - ih * 0.05}, {x + iw * 0.30, y + ih * 0.58}, {x + iw * 0.49, y + ih * 0.58},
            {x + iw * 0.42, y + ih * 1.05}, {x + iw * 0.70, y + ih * 0.40}, {x + iw * 0.51, y + ih * 0.40},
        };
        CGContextAddLines(c, bolt, 6);
        CGContextClosePath(c);
        CGContextFillPath(c);
    } else if (level >= 0) {
        if (level > 1) level = 1;
        in.size.width *= level < 0.06 ? 0.06 : level;
        roundRect(c, in, h * 0.08);
        CGContextFillPath(c);
    }
}

void ipd_icon_timer(CGContextRef c, CGFloat s, CGColorRef color) {
    CGFloat cx = 0.5 * s, cy = 0.56 * s, r = 0.36 * s, lw = 0.09 * s;
    CGContextSetStrokeColorWithColor(c, color);
    CGContextSetFillColorWithColor(c, color);
    CGContextSetLineWidth(c, lw);
    CGContextSetLineCap(c, kCGLineCapRound);
    CGContextAddEllipseInRect(c, CGRectMake(cx - r, cy - r, 2 * r, 2 * r));
    CGContextStrokePath(c);
    // the hand at the top, the crown above
    CGContextMoveToPoint(c, cx, cy);
    CGContextAddLineToPoint(c, cx, cy - 0.6 * r);
    CGContextMoveToPoint(c, cx - 0.12 * s, 0.07 * s);
    CGContextAddLineToPoint(c, cx + 0.12 * s, 0.07 * s);
    CGContextStrokePath(c);
}

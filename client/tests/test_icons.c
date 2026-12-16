// The icons draw at every value they can get (CGPathCreateWithRoundedRect aborts on a corner radius larger
// than half the rectangle: a nearly empty battery crashed the app).
#include "IPDIcons.h"
#include <stdio.h>
#include <stdlib.h>

// macOS is lenient where iOS 10 aborts: this stand-in (linked in place of the CoreGraphics one) checks
// what iOS asserts, a corner at most half the width and half the height.
static int bad;
CGPathRef CGPathCreateWithRoundedRect(CGRect r, CGFloat cw, CGFloat ch, const CGAffineTransform *t) {
    if (cw < 0 || ch < 0 || 2 * cw > r.size.width || 2 * ch > r.size.height) {
        if (!bad++) printf("FAIL corner %.2f × %.2f on a %.2f × %.2f rectangle\n", cw, ch, r.size.width, r.size.height);
    }
    return CGPathCreateWithRect(r, t);
}

int main(void) {
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef c = CGBitmapContextCreate(NULL, 64, 32, 8, 0, cs, kCGImageAlphaPremultipliedLast);
    CGColorRef white = CGColorCreateGenericRGB(1, 1, 1, 1);
    const CGFloat sizes[][2] = {{22, 11}, {24, 12}, {30, 15}, {40, 20}, {12, 6}};
    for (int s = 0; s < 5; s++)
        for (int i = -1; i <= 110; i++) {
            ipd_icon_battery(c, sizes[s][0], sizes[s][1], white, i / 100.0, false);
            ipd_icon_battery(c, sizes[s][0], sizes[s][1], white, i / 100.0, true);
        }
    for (CGFloat s = 4; s <= 60; s += 1) { ipd_icon_stats(c, s, white); ipd_icon_keyboard(c, s, white); ipd_icon_speed(c, s, white); ipd_icon_timer(c, s, white); }
    printf(bad ? "icons: %d FAILED\n" : "icons: all drawn\n", bad);
    CGColorRelease(white);
    CGContextRelease(c);
    CGColorSpaceRelease(cs);
    return bad != 0;
}

#import "IPDTouchMouse.h"
#import "IPDGesture.h"
#import <QuartzCore/QuartzCore.h>

static const CGFloat kInertiaStop = 15;

@implementation IPDTouchMouse {
    __weak UIView *_view;
    __weak IPDClient *_client;
    NSMutableSet<UITouch *> *_touches;
    IPDGesture _gesture;
    NSTimer *_timer;
    double _deadline;
    CGPoint _vel;
    CADisplayLink *_inertia;
    CFTimeInterval _inertiaT;
}

static void emit(void *context, IPDGestureAction action) {
    [(__bridge IPDTouchMouse *)context performAction:action];
}

- (instancetype)initWithView:(UIView *)view client:(IPDClient *)client {
    if ((self = [super init])) {
        _view = view;
        _client = client;
        _touches = [NSMutableSet set];
        ipd_gesture_init(&_gesture, emit, (__bridge void *)self);
    }
    return self;
}

#pragma mark - sending

- (void)pointer:(IPDPointerAction)a button:(IPDMouseButton)b at:(CGPoint)p {
    CGSize s = _view.bounds.size;
    if (s.width <= 0 || s.height <= 0) return;
    [_client sendPointer:a button:b x:p.x / s.width y:p.y / s.height];
}

- (void)scrollBy:(CGPoint)d {
    CGSize s = _view.bounds.size;
    if (s.width <= 0 || s.height <= 0) return;
    [_client sendScrollX:d.x / s.width y:d.y / s.height];
}

- (void)performAction:(IPDGestureAction)a {
    CGPoint p = CGPointMake(a.x, a.y);
    IPDMouseButton button = a.right ? IPDMouseRight : IPDMouseLeft;
    switch (a.kind) {
    case IPDGMove:
        [self pointer:IPDPointerMove button:button at:p];
        break;
    case IPDGDown:
        [self pointer:IPDPointerDown button:button at:p];
        break;
    case IPDGUp:
        [self pointer:IPDPointerUp button:button at:p];
        if (a.singleTap) _lastTouch = p;
        break;
    case IPDGScroll:
        [self scrollBy:p];
        break;
    case IPDGInertia:
        _vel = p;
        [self startInertia];
        break;
    case IPDGTap:
        if (self.onThreeFingerTap) self.onThreeFingerTap();
        break;
    case IPDGHold:
        if (self.onThreeFingerHold) self.onThreeFingerHold();
        break;
    case IPDGSwipe:
        if (self.onThreeFingerSwipe) self.onThreeFingerSwipe((int)a.x, (int)a.y);
        break;
    case IPDGDoubleTapLog:
        [_client log:[NSString stringWithFormat:@"two touches %.0f pt apart: taken as a double tap", a.x]];
        break;
    }
}

#pragma mark - timer

- (void)updateTimer {
    double deadline = ipd_gesture_deadline(&_gesture);
    if (_timer && deadline == _deadline) return;
    [_timer invalidate];
    _timer = nil;
    if (deadline < 0) return;
    _deadline = deadline;
    _timer = [NSTimer scheduledTimerWithTimeInterval:MAX(0, deadline - CACurrentMediaTime())
                                              target:self selector:@selector(tick:) userInfo:nil repeats:NO];
}

- (void)tick:(NSTimer *)timer {
    _timer = nil;
    ipd_gesture_tick(&_gesture, CACurrentMediaTime());
    [self updateTimer];
}

#pragma mark - touches

- (void)touchesBegan:(NSSet<UITouch *> *)touches {
    [self finishLiftedTouches];
    [self stopInertia];
    [_touches unionSet:touches];
    [self process:touches phase:UITouchPhaseBegan];
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches {
    [self finishLiftedTouches];
    [self process:touches phase:UITouchPhaseMoved];
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches {
    [self process:touches phase:UITouchPhaseEnded];
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches {
    [self process:touches phase:UITouchPhaseCancelled];
}

// UIKit can mark a touch as ended before delivering its end callback.
- (void)finishLiftedTouches {
    NSMutableSet<UITouch *> *lifted = nil;
    BOOL cancelled = NO;
    for (UITouch *touch in _touches) {
        if (touch.phase != UITouchPhaseEnded && touch.phase != UITouchPhaseCancelled) continue;
        if (!lifted) lifted = [NSMutableSet set];
        [lifted addObject:touch];
        if (touch.phase == UITouchPhaseCancelled) cancelled = YES;
    }
    if (lifted) [self process:lifted phase:cancelled ? UITouchPhaseCancelled : UITouchPhaseEnded];
}

- (void)process:(NSSet<UITouch *> *)touches phase:(UITouchPhase)phase {
    if (!touches.count) return;
    IPDGestureTouch batch[touches.count];
    size_t n = 0;
    for (UITouch *touch in touches) {
        if (![_touches containsObject:touch]) continue; // the picker may have consumed the begin
        CGPoint p = [touch locationInView:_view];
        batch[n++] = (IPDGestureTouch){(uintptr_t)(__bridge void *)touch, p.x, p.y};
    }
    if (!n) return;
    double t = CACurrentMediaTime();
    if (phase == UITouchPhaseBegan) ipd_gesture_began(&_gesture, batch, n, t);
    else if (phase == UITouchPhaseMoved) ipd_gesture_moved(&_gesture, batch, n, t);
    else {
        [_touches minusSet:touches];
        ipd_gesture_ended(&_gesture, batch, n, t, phase == UITouchPhaseCancelled);
    }
    [self updateTimer];
}

#pragma mark - scroll inertia

- (void)startInertia {
    _inertia = [CADisplayLink displayLinkWithTarget:self selector:@selector(inertiaTick:)];
    _inertiaT = CACurrentMediaTime();
    [_inertia addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}

- (void)inertiaTick:(CADisplayLink *)link {
    CFTimeInterval now = CACurrentMediaTime(), dt = now - _inertiaT;
    _inertiaT = now;
    CGFloat k = exp(-4.0 * dt); // decay roughly like a trackpad
    _vel.x *= k; _vel.y *= k;
    if (hypot(_vel.x, _vel.y) < kInertiaStop) { [self stopInertia]; return; }
    [self scrollBy:CGPointMake(_vel.x * dt, _vel.y * dt)];
}

- (void)stopInertia {
    [_inertia invalidate];
    _inertia = nil;
}

@end

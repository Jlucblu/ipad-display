#import "IPDTouchMouse.h"
#import <QuartzCore/QuartzCore.h>

typedef NS_ENUM(int, TMState) {
    TMIdle,     // no fingers
    TMPending,  // one finger down: waiting to see if it is a tap, drag or long press
    TMDrag,     // left button held, finger is dragging
    TMTwo,      // two fingers: scroll or right click
    TMThree,    // three fingers: maybe a tap (switches the audio output)
    TMDone,     // gesture already handled (long press, 3+ fingers) — wait for all fingers to lift
};

static const CGFloat kSlop = 10;              // pt: moving further means it is not a tap
static const NSTimeInterval kLongPress = 0.45;
static const NSTimeInterval kTwoTapMax = 0.3;
static const CGFloat kDoubleTapSpread = 45; // pt: two "fingers" this close are one finger tapping twice
static const NSTimeInterval kThreeTapMax = 0.5;
static const NSTimeInterval kThreeHold = 0.8;
static const CGFloat kSwipeDistance = 60; // pt the three fingers travel for a swipe
static const CGFloat kInertiaMin = 120;       // pt/s: slower means no inertia
static const CGFloat kInertiaStop = 15;

@implementation IPDTouchMouse {
    __weak UIView *_view;
    __weak IPDClient *_client;
    TMState _state;
    NSMutableSet<UITouch *> *_touches;
    UITouch *_primary;
    CGPoint _start, _last;
    NSTimer *_longTimer;
    // two fingers
    NSTimeInterval _twoStart;
    CGPoint _twoStartC, _lastC;
    CGFloat _twoSpread; // distance between the two fingers when the second landed
    BOOL _twoMoved;
    NSTimeInterval _threeStart;
    CGPoint _threeStartC;
    CGPoint _vel;          // pt/s, smoothed
    NSTimeInterval _lastMoveT;
    CADisplayLink *_inertia;
    CFTimeInterval _inertiaT;
}

- (instancetype)initWithView:(UIView *)view client:(IPDClient *)client {
    if ((self = [super init])) {
        _view = view;
        _client = client;
        _touches = [NSMutableSet set];
    }
    return self;
}

#pragma mark - sending

- (void)pointer:(IPDPointerAction)a button:(IPDMouseButton)b at:(CGPoint)p {
    CGSize s = _view.bounds.size;
    if (s.width <= 0 || s.height <= 0) return;
    [_client sendPointer:a button:b x:p.x / s.width y:p.y / s.height];
}

- (void)click:(IPDMouseButton)b at:(CGPoint)p {
    [self pointer:IPDPointerMove button:b at:p];
    [self pointer:IPDPointerDown button:b at:p];
    [self pointer:IPDPointerUp button:b at:p];
}

- (void)scrollBy:(CGPoint)d {
    CGSize s = _view.bounds.size;
    if (s.width <= 0 || s.height <= 0) return;
    [_client sendScrollX:d.x / s.width y:d.y / s.height];
}

- (CGPoint)loc:(UITouch *)t { return [t locationInView:_view]; }

- (CGPoint)centroid {
    CGPoint c = CGPointZero;
    NSUInteger n = 0;
    for (UITouch *t in _touches) {
        if (t.phase == UITouchPhaseEnded || t.phase == UITouchPhaseCancelled) continue;
        CGPoint p = [self loc:t];
        c.x += p.x; c.y += p.y; n++;
    }
    if (!n) return _lastC;
    return CGPointMake(c.x / n, c.y / n);
}

static CGFloat dist(CGPoint a, CGPoint b) { return hypot(a.x - b.x, a.y - b.y); }

#pragma mark - touches

- (void)touchesBegan:(NSSet<UITouch *> *)touches {
    [self stopInertia];
    [_touches unionSet:touches];
    if (_state == TMIdle) {
        if (_touches.count == 1) {
            _state = TMPending;
            _primary = touches.anyObject;
            _start = _last = [self loc:_primary];
            // the cursor jumps under the finger right away — the press is sent once the gesture is clear
            [self pointer:IPDPointerMove button:IPDMouseLeft at:_start];
            _longTimer = [NSTimer scheduledTimerWithTimeInterval:kLongPress target:self
                                                        selector:@selector(longPress) userInfo:nil repeats:NO];
        } else {
            [self enterTwo];
        }
    } else if (_state == TMPending) {
        [self enterTwo];
    } else if (_state == TMTwo && _touches.count > 2) {
        // fingers never land together: a third one soon after the second makes it a three-finger
        // gesture even if the two have started to scroll a little
        BOOL soon = CACurrentMediaTime() - _twoStart < 0.3;
        if (_touches.count == 3 && (!_twoMoved || soon)) [self enterThree];
        else _state = TMDone; // more fingers, or the two were already scrolling
    } else if (_state == TMThree && _touches.count > 3) {
        _state = TMDone; // four or more fingers — not our gesture
    }
}

- (void)enterTwo {
    [_longTimer invalidate]; _longTimer = nil;
    if (_touches.count == 3) { [self enterThree]; return; }
    if (_touches.count != 2) { _state = TMDone; return; }
    _state = TMTwo;
    _twoStart = CACurrentMediaTime();
    _twoStartC = _lastC = [self centroid];
    NSArray<UITouch *> *two = _touches.allObjects;
    _twoSpread = dist([self loc:two[0]], [self loc:two[1]]);
    _twoMoved = NO;
    _vel = CGPointZero;
    _lastMoveT = _twoStart;
    // the wheel scrolls whatever is under the cursor — put the cursor between the fingers
    [self pointer:IPDPointerMove button:IPDMouseLeft at:_twoStartC];
}

- (void)enterThree {
    [_longTimer invalidate];
    _state = TMThree;
    _threeStart = CACurrentMediaTime();
    _threeStartC = [self centroid];
    _longTimer = [NSTimer scheduledTimerWithTimeInterval:kThreeHold target:self selector:@selector(threeHold) userInfo:nil repeats:NO];
}

- (void)threeHold {
    _longTimer = nil;
    if (_state != TMThree) return;
    _state = TMDone;
    if (self.onThreeFingerHold) self.onThreeFingerHold();
}

// Holding a finger still holds the left button down (apps that act while the button is held);
// moving afterwards drags, lifting releases. Right click is the two-finger tap.
- (void)longPress {
    _longTimer = nil;
    if (_state != TMPending) return;
    [self pointer:IPDPointerDown button:IPDMouseLeft at:_start];
    _last = _start;
    _state = TMDrag;
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches {
    switch (_state) {
    case TMPending: {
        if (![touches containsObject:_primary]) break;
        CGPoint p = [self loc:_primary];
        if (dist(p, _start) <= kSlop) break;
        [_longTimer invalidate]; _longTimer = nil;
        _state = TMDrag;
        [self pointer:IPDPointerDown button:IPDMouseLeft at:_start];
        [self pointer:IPDPointerMove button:IPDMouseLeft at:p];
        _last = p;
        break;
    }
    case TMDrag:
        if ([touches containsObject:_primary]) {
            _last = [self loc:_primary];
            [self pointer:IPDPointerMove button:IPDMouseLeft at:_last];
        }
        break;
    case TMTwo: {
        CGPoint c = [self centroid];
        if (!_twoMoved && dist(c, _twoStartC) > kSlop) _twoMoved = YES;
        if (!_twoMoved) break;
        CGPoint d = CGPointMake(c.x - _lastC.x, c.y - _lastC.y);
        _lastC = c;
        [self scrollBy:d];
        NSTimeInterval now = CACurrentMediaTime(), dt = now - _lastMoveT;
        _lastMoveT = now;
        if (dt > 0.001) {
            _vel.x = 0.6 * d.x / dt + 0.4 * _vel.x;
            _vel.y = 0.6 * d.y / dt + 0.4 * _vel.y;
        }
        break;
    }
    case TMThree:
        {
            CGPoint c = [self centroid];
            CGFloat dx = c.x - _threeStartC.x, dy = c.y - _threeStartC.y;
            if (hypot(dx, dy) > kSwipeDistance) { // a swipe: fire once, ignore the rest of the gesture
                [_longTimer invalidate]; _longTimer = nil;
                _state = TMDone;
                int sx = 0, sy = 0;
                if (fabs(dx) > fabs(dy)) sx = dx > 0 ? 1 : -1; else sy = dy > 0 ? 1 : -1;
                if (self.onThreeFingerSwipe) self.onThreeFingerSwipe(sx, sy);
            } else if (hypot(dx, dy) > kSlop * 2) {
                [_longTimer invalidate]; _longTimer = nil; // moving: not a hold
            }
        }
        break;
    default:
        break;
    }
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches { [self finish:touches cancelled:NO]; }
- (void)touchesCancelled:(NSSet<UITouch *> *)touches { [self finish:touches cancelled:YES]; }

- (void)finish:(NSSet<UITouch *> *)touches cancelled:(BOOL)cancelled {
    [_touches minusSet:touches];
    switch (_state) {
    case TMPending:
        if (![touches containsObject:_primary]) break;
        [_longTimer invalidate]; _longTimer = nil;
        if (!cancelled) {
            [self click:IPDMouseLeft at:_start];
            _lastTouch = _start; // a click is where text input usually goes
        }
        _state = TMIdle;
        break;
    case TMDrag:
        if (![touches containsObject:_primary]) break;
        _last = [self loc:_primary];
        [self pointer:IPDPointerUp button:IPDMouseLeft at:_last];
        _state = _touches.count ? TMDone : TMIdle;
        break;
    case TMTwo:
        if (_touches.count) { _lastC = [self centroid]; break; } // one finger lifted — avoid a jump
        if (!cancelled) {
            NSTimeInterval now = CACurrentMediaTime();
            if (!_twoMoved && now - _twoStart < kTwoTapMax && _twoSpread < kDoubleTapSpread) {
                // not two fingers but a fast double tap: the screen had not yet reported the first
                // finger lifting when the second tap began — two left clicks make a double click
                [self click:IPDMouseLeft at:_twoStartC];
                [self click:IPDMouseLeft at:_twoStartC];
                [_client log:[NSString stringWithFormat:@"two touches %.0f pt apart: taken as a double tap", _twoSpread]];
            } else if (!_twoMoved && now - _twoStart < kTwoTapMax) {
                [self click:IPDMouseRight at:_twoStartC];
            } else if (_twoMoved && now - _lastMoveT < 0.08 && hypot(_vel.x, _vel.y) > kInertiaMin) {
                [self startInertia];
            }
        }
        _state = TMIdle;
        break;
    case TMThree:
        if (_touches.count) break; // wait until all three lift
        [_longTimer invalidate]; _longTimer = nil;
        if (!cancelled && CACurrentMediaTime() - _threeStart < kThreeTapMax && self.onThreeFingerTap) self.onThreeFingerTap();
        _state = TMIdle;
        break;
    case TMDone:
    case TMIdle:
        break;
    }
    if (!_touches.count && _state == TMDone) _state = TMIdle;
    if (!_touches.count) _primary = nil;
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

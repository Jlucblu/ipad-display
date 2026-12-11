#import "IPDTouchMouse.h"
#import <QuartzCore/QuartzCore.h>

typedef NS_ENUM(int, TMState) {
    TMIdle,     // пальцев нет
    TMPending,  // один палец лёг: ждём, тап это, перетаскивание или удержание
    TMDrag,     // левая кнопка зажата, палец ведёт
    TMTwo,      // два пальца: прокрутка или правый клик
    TMDone,     // жест уже отработан (удержание, 3+ пальцев) — ждём, пока все пальцы уйдут
};

static const CGFloat kSlop = 10;              // pt: сдвиг больше — уже не тап
static const NSTimeInterval kLongPress = 0.45;
static const NSTimeInterval kTwoTapMax = 0.3;
static const CGFloat kInertiaMin = 120;       // pt/с: медленнее — без инерции
static const CGFloat kInertiaStop = 15;

@implementation IPDTouchMouse {
    __weak UIView *_view;
    __weak IPDClient *_client;
    TMState _state;
    NSMutableSet<UITouch *> *_touches;
    UITouch *_primary;
    CGPoint _start, _last;
    NSTimer *_longTimer;
    // два пальца
    NSTimeInterval _twoStart;
    CGPoint _twoStartC, _lastC;
    BOOL _twoMoved;
    CGPoint _vel;          // pt/с, сглаженная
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

#pragma mark - отправка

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

#pragma mark - касания

- (void)touchesBegan:(NSSet<UITouch *> *)touches {
    [self stopInertia];
    [_touches unionSet:touches];
    if (_state == TMIdle) {
        if (_touches.count == 1) {
            _state = TMPending;
            _primary = touches.anyObject;
            _start = _last = [self loc:_primary];
            // курсор сразу прыгает под палец — нажатие пойдёт, когда станет ясно, что это за жест
            [self pointer:IPDPointerMove button:IPDMouseLeft at:_start];
            _longTimer = [NSTimer scheduledTimerWithTimeInterval:kLongPress target:self
                                                        selector:@selector(longPress) userInfo:nil repeats:NO];
        } else {
            [self enterTwo];
        }
    } else if (_state == TMPending) {
        [self enterTwo];
    } else if (_state == TMTwo && _touches.count > 2) {
        _state = TMDone; // три и больше пальцев — не наш жест
    }
}

- (void)enterTwo {
    [_longTimer invalidate]; _longTimer = nil;
    if (_touches.count != 2) { _state = TMDone; return; }
    _state = TMTwo;
    _twoStart = CACurrentMediaTime();
    _twoStartC = _lastC = [self centroid];
    _twoMoved = NO;
    _vel = CGPointZero;
    _lastMoveT = _twoStart;
    // колесо крутит то, что под курсором, — ставим курсор между пальцами
    [self pointer:IPDPointerMove button:IPDMouseLeft at:_twoStartC];
}

- (void)longPress {
    _longTimer = nil;
    if (_state != TMPending) return;
    [self click:IPDMouseRight at:_start];
    _state = TMDone;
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
        if (!cancelled) [self click:IPDMouseLeft at:_start];
        _state = TMIdle;
        break;
    case TMDrag:
        if (![touches containsObject:_primary]) break;
        _last = [self loc:_primary];
        [self pointer:IPDPointerUp button:IPDMouseLeft at:_last];
        _state = _touches.count ? TMDone : TMIdle;
        break;
    case TMTwo:
        if (_touches.count) { _lastC = [self centroid]; break; } // один палец ушёл — без скачка
        if (!cancelled) {
            NSTimeInterval now = CACurrentMediaTime();
            if (!_twoMoved && now - _twoStart < kTwoTapMax) {
                [self click:IPDMouseRight at:_twoStartC];
            } else if (_twoMoved && now - _lastMoveT < 0.08 && hypot(_vel.x, _vel.y) > kInertiaMin) {
                [self startInertia];
            }
        }
        _state = TMIdle;
        break;
    case TMDone:
    case TMIdle:
        break;
    }
    if (!_touches.count && _state == TMDone) _state = TMIdle;
    if (!_touches.count) _primary = nil;
}

#pragma mark - инерция прокрутки

- (void)startInertia {
    _inertia = [CADisplayLink displayLinkWithTarget:self selector:@selector(inertiaTick:)];
    _inertiaT = CACurrentMediaTime();
    [_inertia addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}

- (void)inertiaTick:(CADisplayLink *)link {
    CFTimeInterval now = CACurrentMediaTime(), dt = now - _inertiaT;
    _inertiaT = now;
    CGFloat k = exp(-4.0 * dt); // затухание примерно как у трекпада
    _vel.x *= k; _vel.y *= k;
    if (hypot(_vel.x, _vel.y) < kInertiaStop) { [self stopInertia]; return; }
    [self scrollBy:CGPointMake(_vel.x * dt, _vel.y * dt)];
}

- (void)stopInertia {
    [_inertia invalidate];
    _inertia = nil;
}

@end

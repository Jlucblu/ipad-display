// Turns touches into mouse events:
//   tap — left click (double tap — double click), finger drag — drag,
//   long press — hold the left button (until lifted; moving drags), two-finger tap — right click,
//   two-finger pan — scrolling with inertia, three-finger tap — onThreeFingerTap, three-finger hold — onThreeFingerHold, three-finger swipe — onThreeFingerSwipe.
#import <UIKit/UIKit.h>
#import "IPDClient.h"

@interface IPDTouchMouse : NSObject
- (instancetype)initWithView:(UIView *)view client:(IPDClient *)client;
@property (nonatomic, copy) void (^onThreeFingerTap)(void);
@property (nonatomic, copy) void (^onThreeFingerHold)(void);
// A three-finger swipe: dx, dy is the dominant direction (-1, 0 or 1 each; one of them is 0).
@property (nonatomic, copy) void (^onThreeFingerSwipe)(int dx, int dy);
- (void)touchesBegan:(NSSet<UITouch *> *)touches;
// Where the last touch began (view coordinates): the keyboard keeps that spot visible.
@property (nonatomic, readonly) CGPoint lastTouch;
- (void)touchesMoved:(NSSet<UITouch *> *)touches;
- (void)touchesEnded:(NSSet<UITouch *> *)touches;
- (void)touchesCancelled:(NSSet<UITouch *> *)touches;
@end

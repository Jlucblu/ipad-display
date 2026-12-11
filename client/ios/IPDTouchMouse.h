// Превращает касания в события мыши:
//   тап — левый клик (два тапа — двойной клик), ведение пальцем — перетаскивание,
//   удержание — правый клик, тап двумя пальцами — правый клик,
//   два пальца ведут — прокрутка с инерцией.
#import <UIKit/UIKit.h>
#import "IPDClient.h"

@interface IPDTouchMouse : NSObject
- (instancetype)initWithView:(UIView *)view client:(IPDClient *)client;
- (void)touchesBegan:(NSSet<UITouch *> *)touches;
- (void)touchesMoved:(NSSet<UITouch *> *)touches;
- (void)touchesEnded:(NSSet<UITouch *> *)touches;
- (void)touchesCancelled:(NSSet<UITouch *> *)touches;
@end

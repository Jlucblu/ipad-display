// Общий клиент: слушает TCP-порт, принимает H.264 от хоста и выводит в AVSampleBufferDisplayLayer.
// Используется приложением для iPad (iOS 10+) и тестовым просмотрщиком на macOS.
#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>

#define IPD_DEFAULT_PORT 47800

typedef NS_ENUM(uint8_t, IPDPointerAction) { IPDPointerMove = 0, IPDPointerDown = 1, IPDPointerUp = 2 };
typedef NS_ENUM(uint8_t, IPDMouseButton) { IPDMouseLeft = 0, IPDMouseRight = 1, IPDMouseMiddle = 2 };

@protocol IPDClientDelegate <NSObject>
// Вызываются на главном потоке. Пустой status — подключено, надпись можно скрыть.
- (void)ipdClientStatusChanged:(NSString *)status;
- (void)ipdClientStats:(NSString *)stats;
@end

@interface IPDClient : NSObject
@property (nonatomic, weak) id<IPDClientDelegate> delegate;
@property (nonatomic) uint16_t screenWidth;
@property (nonatomic) uint16_t screenHeight;
@property (nonatomic) uint8_t maxFps;

- (instancetype)initWithLayer:(AVSampleBufferDisplayLayer *)layer port:(uint16_t)port loopbackOnly:(BOOL)loopbackOnly;
- (void)start;
// Приложение уходит в фон / возвращается: закрыть соединение и порт, затем открыть заново.
// В фоне iOS всё равно портит сокеты, а хост переподключается сам.
- (void)suspend;
- (void)resume;
// События мыши; x, y — доля экрана 0..1. Можно звать с любого потока.
- (void)sendPointer:(IPDPointerAction)action button:(IPDMouseButton)button x:(float)x y:(float)y;
// Сдвиг содержимого в долях экрана; dy > 0 — содержимое едет вниз.
- (void)sendScrollX:(float)dx y:(float)dy;
@end

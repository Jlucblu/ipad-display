// Shared client: listens on a TCP port, receives H.264 from the host and shows it in an AVSampleBufferDisplayLayer.
// Used by the iPad app (iOS 10+) and by the macOS test viewer.
#import <Foundation/Foundation.h>
#import <AVFoundation/AVFoundation.h>

#define IPD_DEFAULT_PORT 47800

typedef NS_ENUM(uint8_t, IPDPointerAction) { IPDPointerMove = 0, IPDPointerDown = 1, IPDPointerUp = 2 };
typedef NS_ENUM(uint8_t, IPDMouseButton) { IPDMouseLeft = 0, IPDMouseRight = 1, IPDMouseMiddle = 2 };

@protocol IPDClientDelegate <NSObject>
// Called on the main thread. An empty status means connected — the label can be hidden.
- (void)ipdClientStatusChanged:(NSString *)status;
- (void)ipdClientStats:(NSString *)stats;
@optional
// Where the host is playing system audio now: 0 computer, 1 iPad.
- (void)ipdClientAudioMode:(uint8_t)mode;
// A computer the device has not paired with wants to connect over the network. Show the code and
// call reply once; without this method such connections are refused.
- (void)ipdClientPairingRequestFrom:(NSString *)host code:(NSString *)code reply:(void (^)(BOOL accept))reply;
// The pairing request is over (answered, timed out or the connection dropped): dismiss any prompt.
- (void)ipdClientPairingFinished;
@end

@interface IPDClient : NSObject
@property (nonatomic, weak) id<IPDClientDelegate> delegate;
@property (nonatomic) uint16_t screenWidth;
@property (nonatomic) uint16_t screenHeight;
@property (nonatomic) uint8_t maxFps;
// Ask the host for system audio and play it (set before -start).
@property (nonatomic) BOOL audioEnabled;
// Name other computers see while pairing.
@property (nonatomic, copy) NSString *deviceName;

- (instancetype)initWithLayer:(AVSampleBufferDisplayLayer *)layer port:(uint16_t)port loopbackOnly:(BOOL)loopbackOnly;
- (void)start;
// App goes to the background / comes back: close the connection and port, then reopen.
// iOS breaks sockets in the background anyway, and the host reconnects on its own.
- (void)suspend;
- (void)resume;
// Mouse events; x, y are screen fractions 0..1. Safe to call from any thread.
- (void)sendPointer:(IPDPointerAction)action button:(IPDMouseButton)button x:(float)x y:(float)y;
// Content offset in screen fractions; dy > 0 moves content down.
- (void)sendScrollX:(float)dx y:(float)dy;
// 0 computer, 1 iPad; the host answers with -ipdClientAudioMode:.
- (void)sendAudioMode:(uint8_t)mode;
@end

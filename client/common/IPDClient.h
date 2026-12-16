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
// Another computer was connected by cable while a session runs: switch to it or keep charging only.
// No answer within 30 s keeps the current session; without this method the cable is ignored.
- (void)ipdClientSwitchRequestFrom:(NSString *)host reply:(void (^)(BOOL switchNow))reply;
// Another computer knocked over Wi-Fi while a session runs: switch to it or stay.
// No answer within 30 s stays; without this method such knocks are refused.
- (void)ipdClientKnockFrom:(NSString *)host reply:(void (^)(BOOL switchNow))reply;
// A pairing or switch prompt is over (answered, timed out or the connection dropped): dismiss it.
- (void)ipdClientPromptFinished;
// The computer's screens went to sleep (YES) or woke (NO); sent at the start of every session.
- (void)ipdClientHostAsleep:(BOOL)asleep;
// A session started (over USB or the network) with this computer.
- (void)ipdClientConnectedTo:(NSString *)host usb:(BOOL)usb;
// An outgoing connection failed or the computer refused it.
- (void)ipdClientConnectFailed:(NSString *)reason;
@end

@interface IPDClient : NSObject
@property (nonatomic, weak) id<IPDClientDelegate> delegate;
@property (nonatomic) uint16_t screenWidth;
@property (nonatomic) uint16_t screenHeight;
@property (nonatomic) uint8_t maxFps;
// Ask the host for system audio and play it (set before -start).
@property (nonatomic) BOOL audioEnabled;
// Ask the host for a smaller stream (HELLO flags bit 3): the iPad 4 decodes it faster. Read at each HELLO.
@property (nonatomic) BOOL lowLatency;
// Name other computers see while pairing.
@property (nonatomic, copy) NSString *deviceName;

- (instancetype)initWithLayer:(AVSampleBufferDisplayLayer *)layer port:(uint16_t)port loopbackOnly:(BOOL)loopbackOnly;
- (void)start;
// App goes to the background / comes back: close the connection and port, then reopen.
// iOS breaks sockets in the background anyway, and the host reconnects on its own.
- (void)suspend;
- (void)resume;
// A short trip to the background keeps the session: -pauseMedia drops video and audio (iOS cannot show
// them there) while the connection stays up and answers pings; -resumeMedia asks for a keyframe and
// carries on. If the app stays away, -suspend ends the session as before.
- (void)pauseMedia;
- (void)resumeMedia;
// Connect to a computer over Wi-Fi. byUser: picked in the menu — ends the current session once
// paired; otherwise (automatic return to the last computer) it never replaces a running session.
- (void)connectToHost:(NSString *)host port:(uint16_t)port byUser:(BOOL)byUser;
// End the current session.
- (void)disconnect;
// Set by the disconnect timer: a computer dialing over the cable while there is no session is told
// "busy" (the host then leaves the cable alone until it is plugged in again or the iPad picks it over
// Wi-Fi), so the iPad can lock. The app clears it when the user picks a computer or comes back.
@property (atomic) BOOL holdCable;
// Starts the session with the same computer over again (a new HELLO, e.g. after lowLatency changed):
// over Wi-Fi it dials the computer again, over USB the computer dials back by itself.
- (void)restartSession;
// Removes the image kept by a restart (the restarted session did not come back).
- (void)clearPicture;
@property (nonatomic, readonly) BOOL connected;
// Bonjour id (first 8 bytes of the key, hex) of the computer the session runs with; nil without one.
@property (nonatomic, readonly) NSString *sessionHostId;
// A diagnostic line for the host's log (kept until a session runs if there is none).
- (void)log:(NSString *)line;
// Mouse events; x, y are screen fractions 0..1. Safe to call from any thread.
- (void)sendPointer:(IPDPointerAction)action button:(IPDMouseButton)button x:(float)x y:(float)y;
// Content offset in screen fractions; dy > 0 moves content down.
- (void)sendScrollX:(float)dx y:(float)dy;
// Text typed on the iPad (inserted as characters on the computer).
- (void)sendKeyText:(NSString *)text;
// A key press: USB HID usage (page 7) and modifiers (bit 0 Ctrl, 1 Shift, 2 Alt, 3 Cmd).
- (void)sendKey:(uint16_t)hid modifiers:(uint8_t)mods;
// Wake the computer's sleeping screens (a touch on the dark iPad).
- (void)sendWake;
// 0 computer, 1 iPad; the host answers with -ipdClientAudioMode:.
- (void)sendAudioMode:(uint8_t)mode;
@end

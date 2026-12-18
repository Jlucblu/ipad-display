// Panel listing computers found over Bonjour (_ipd-host._tcp): pick one to connect over Wi-Fi.
#import <UIKit/UIKit.h>

@interface IPDHostPicker : UIView
@property (nonatomic, copy) void (^onConnect)(NSString *host, uint16_t port, NSString *name, BOOL byUser);
@property (nonatomic, copy) void (^onDisconnect)(void);
@property (nonatomic, copy) void (^onKeyboard)(void);   // the keyboard icon (top right, while connected)
@property (nonatomic, copy) void (^onStats)(BOOL shown); // the statistics icon (top right) was toggled
@property (nonatomic) BOOL statsShown;                  // the statistics icon is lit
@property (nonatomic, copy) void (^onLowLatency)(BOOL on); // the speedometer icon (top right) was toggled
@property (nonatomic) BOOL lowLatency;                  // the speedometer icon is lit
@property (nonatomic) BOOL connected;           // adds a "Disconnect" row and the keyboard icon
@property (nonatomic) int sleepMinutes;         // the disconnect timer row: 0 off, else minutes
@property (nonatomic, copy) void (^onSleepTimer)(int minutes); // the row was tapped (next choice)
@property (nonatomic, copy) NSString *connectedName; // the computer of the running session: marked "Connected"
@property (nonatomic, copy) NSString *message;  // status line under the title
@property (nonatomic, copy) NSString *autoConnectName; // connect to this computer as soon as it appears
// The app is in front: the panel browses whenever it is shown (set by the app on background / foreground).
@property (nonatomic) BOOL foreground;
- (void)startBrowsing;
@property (nonatomic, readonly) BOOL hasPendingSelection;
// Connect to the listed computer or retry resolving its address.
- (void)autoConnectIfVisible;
- (void)stopBrowsing;
@end

#import <UIKit/UIKit.h>
#import "IPDClient.h"
#import "IPDTouchMouse.h"
#import "IPDHostPicker.h"
#import "IPDKeyboard.h"
#import "IPDIcons.h"
#import "IPDSleepTimer.h"

static NSString *const kStatsHiddenKey = @"statsHidden";
static NSString *const kLowLatencyKey = @"lowLatency";
static NSString *const kSleepMinutesKey = @"sleepMinutes"; // the disconnect timer, 0 = off
#import "IPDSecure.h"

static NSString *const kLastHostKey = @"ipd.lastHost"; // Bonjour name of the last Wi-Fi computer

@interface IPDVideoView : UIView
@end
@implementation IPDVideoView
+ (Class)layerClass { return [AVSampleBufferDisplayLayer class]; }
@end

@interface IPDViewController : UIViewController <IPDClientDelegate>
@end

@implementation IPDViewController {
    IPDClient *_client;
    IPDHostPicker *_picker;
    IPDKeyboard *_keyboard;
    NSNetService *_advert; // announces this iPad as _ipad-display._tcp
    NSString *_lastStatus; // what the client last reported, to tell it apart from our own messages
    BOOL _userDisconnected; // "Disconnect" was tapped: no automatic return until a new session
    BOOL _autoPending;      // an automatic connection is scheduled
    NSTimer *_retry;
    NSDate *_lastAutoAttempt;
    UILabel *_stats;
    NSDictionary *_overlayAttributes;
    NSAttributedString *_timerIcon, *_batteryIcon;
    int _batteryIconKey;
    NSString *_statsText;   // the host's last statistics line
    BOOL _statsHidden;      // the user turned the overlay off (remembered)
    IPDTouchMouse *_mouse;
    UILabel *_toast;
    NSString *_modeToast;   // shown once the session restarted by the low-latency switch is back
    NSDate *_restartUntil;  // the switch restarts the session: no picker flash until then (the cable
                            // session ends first and the computer dials back ~0.5 s later)
    uint8_t _audioMode;
    BOOL _audioModeKnown;
    UIControl *_sleepView;  // covers everything while the computer's screens sleep
    BOOL _dark;
    NSDate *_lastAutoConnect; // when an automatic return last went out (timer and Bonjour both start one)
    BOOL _userConnecting;   // connecting to a computer the user picked: no safety-net knocks meanwhile
    NSUInteger _darkEpoch;  // counts dark spells, so a timer from an earlier one does nothing
    CGFloat _savedBrightness;
    BOOL _hostAsleep;       // what the computer last said; applied once the app is in front again
    BOOL _inBackground;
    UIBackgroundTaskIdentifier _bgTask; // keeps the session through a short trip to the background
    NSUInteger _bgEpoch;    // counts trips to the background, so a timer from an earlier one does nothing
    int _sleepMinutes;      // the disconnect timer (menu), 0 = off
    NSDate *_sleepFrom;     // its period runs from here: the session start, a touch, "Continue"
    NSTimer *_sleepTimer;   // one shot at the warning, then once a second through the countdown
    UIAlertController *_sleepAlert;
    UIAlertController *_promptAlert;
    NSUInteger _answeredPrompts; // replies still awaiting ipdClientPromptFinished
    NSTimer *_cornerTick;   // once a second while the timer runs: the time left in the corner
    UILabel *_corner;       // top right: the timer and the battery
}

- (void)loadView {
    IPDVideoView *v = [[IPDVideoView alloc] initWithFrame:UIScreen.mainScreen.bounds];
    v.backgroundColor = UIColor.blackColor;
    v.multipleTouchEnabled = YES;
    ((AVSampleBufferDisplayLayer *)v.layer).videoGravity = AVLayerVideoGravityResizeAspect;
    self.view = v;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    _stats = [UILabel new];
    _stats.textColor = [UIColor colorWithRed:0.4 green:1 blue:0.4 alpha:1];
    _stats.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightRegular];
    _stats.userInteractionEnabled = NO;
    _statsHidden = [NSUserDefaults.standardUserDefaults boolForKey:kStatsHiddenKey];
    _stats.hidden = _statsHidden;
    [self.view addSubview:_stats];
    _corner = [UILabel new];
    _corner.userInteractionEnabled = NO;
    _corner.hidden = _statsHidden;
    [self.view addSubview:_corner];
    // the charging icon in the overlay follows the iPad's own battery state, not the cable: a computer's
    // port does not always charge it
    UIDevice.currentDevice.batteryMonitoringEnabled = YES;
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(showStats) name:UIDeviceBatteryStateDidChangeNotification object:nil];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(showStats) name:UIDeviceBatteryLevelDidChangeNotification object:nil];

    CGSize px = UIScreen.mainScreen.nativeBounds.size;
    _client = [[IPDClient alloc] initWithLayer:(AVSampleBufferDisplayLayer *)self.view.layer port:IPD_DEFAULT_PORT loopbackOnly:NO];
    _client.delegate = self;
    _client.screenWidth = (uint16_t)MAX(px.width, px.height);
    _client.screenHeight = (uint16_t)MIN(px.width, px.height);
    _client.maxFps = 60;
    _client.audioEnabled = YES;
    _client.lowLatency = [NSUserDefaults.standardUserDefaults boolForKey:kLowLatencyKey];
    _client.deviceName = UIDevice.currentDevice.name;
    _mouse = [[IPDTouchMouse alloc] initWithView:self.view client:_client];
    __weak IPDViewController *weakSelf = self;
    _mouse.onThreeFingerTap = ^{ [weakSelf cycleAudioMode]; };
    _mouse.onThreeFingerHold = ^{ [weakSelf showPicker]; };
    _mouse.onThreeFingerSwipe = ^(int dx, int dy) { [weakSelf threeFingerSwipe:dx dy:dy]; };

    _picker = [[IPDHostPicker alloc] initWithFrame:CGRectMake(0, 0, 560, 440)];
    _picker.autoConnectName = [NSUserDefaults.standardUserDefaults stringForKey:kLastHostKey];
    _picker.onConnect = ^(NSString *host, uint16_t port, NSString *name, BOOL byUser) { [weakSelf connectTo:host port:port name:name byUser:byUser]; };
    _picker.onDisconnect = ^{ [weakSelf disconnect]; };
    _picker.onKeyboard = ^{ [weakSelf showKeyboard]; };
    _picker.statsShown = !_statsHidden;
    _picker.onStats = ^(BOOL shown) { [weakSelf setStatsShown:shown]; };
    _picker.lowLatency = _client.lowLatency;
    _picker.onLowLatency = ^(BOOL on) { [weakSelf setLowLatency:on]; };
    _sleepMinutes = (int)[NSUserDefaults.standardUserDefaults integerForKey:kSleepMinutesKey];
    _picker.sleepMinutes = _sleepMinutes;
    _picker.onSleepTimer = ^(int minutes) { [weakSelf setSleepMinutes:minutes]; };
    _keyboard = [[IPDKeyboard alloc] initWithClient:_client];
    [self.view addSubview:_keyboard];
    [self.view addSubview:_picker];
    _picker.foreground = YES;
    [_picker startBrowsing];
    [self advertise];
    [self setRetrying:YES];

    _toast = [UILabel new];
    _toast.textColor = UIColor.whiteColor;
    _toast.backgroundColor = [UIColor colorWithWhite:0 alpha:0.7];
    _toast.font = [UIFont systemFontOfSize:20 weight:UIFontWeightMedium];
    _toast.textAlignment = NSTextAlignmentCenter;
    _toast.layer.cornerRadius = 12;
    _toast.layer.masksToBounds = YES;
    _toast.alpha = 0;
    _toast.userInteractionEnabled = NO;
    [self.view addSubview:_toast];
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserver:self selector:@selector(keyboardFrameWillChange:) name:UIKeyboardWillChangeFrameNotification object:nil];
    [nc addObserver:self selector:@selector(willEnterForeground) name:UIApplicationWillEnterForegroundNotification object:nil];
    [nc addObserver:self selector:@selector(didEnterBackground) name:UIApplicationDidEnterBackgroundNotification object:nil];
    [_client start];
}

#pragma mark - picker

- (void)advertise {
    [_advert stop];
    _advert = [[NSNetService alloc] initWithDomain:@"local." type:@"_ipad-display._tcp." name:UIDevice.currentDevice.name port:IPD_DEFAULT_PORT];
    [_advert publish];
    [self updateAdvert];
}

// TXT record for computers that list iPads: id = this iPad's key prefix (paired or not), at / atn = the
// computer shown now (its id and name), absent when free; auto=1 when free and not disconnected by the
// user: the last computer may then knock by itself if the automatic return did not bring it back.
- (void)updateAdvert {
    if (!_advert) return;
    uint8_t sk[32], pk[32];
    [IPDSecure.shared copySecretKey:sk publicKey:pk];
    ipd_wipe(sk, 32);
    NSMutableString *myId = [NSMutableString string];
    for (int i = 0; i < 8; i++) [myId appendFormat:@"%02x", pk[i]];
    NSMutableDictionary *t = [NSMutableDictionary dictionaryWithObject:[myId dataUsingEncoding:NSUTF8StringEncoding] forKey:@"id"];
    NSString *at = _client.sessionHostId;
    if (at) {
        t[@"at"] = [at dataUsingEncoding:NSUTF8StringEncoding];
        t[@"atn"] = [(_picker.connectedName ?: @"") dataUsingEncoding:NSUTF8StringEncoding];
    } else if (!_userDisconnected && !_userConnecting) {
        t[@"auto"] = [@"1" dataUsingEncoding:NSUTF8StringEncoding];
    }
    [_advert setTXTRecordData:[NSNetService dataFromTXTRecordDictionary:t]];
}

// How long a session survives in the background (a glance at another app, the lock button).
static const NSTimeInterval kBackgroundGrace = 30;

- (void)didEnterBackground {
    _inBackground = YES;
    [self leaveDark]; // gives the brightness back; dark again on return if the computer still sleeps
    _picker.foreground = NO;
    [_picker stopBrowsing];
    [_advert stop];
    if (!_client.connected) { [_client suspend]; return; }
    // keep the session for a while: iOS lets the network threads run under a background task
    [_client pauseMedia];
    NSUInteger epoch = ++_bgEpoch;
    _bgTask = [UIApplication.sharedApplication beginBackgroundTaskWithName:@"ipd.session" expirationHandler:^{
        [self endBackgroundGrace];
    }];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kBackgroundGrace * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (self->_bgEpoch == epoch && self->_inBackground) [self endBackgroundGrace];
    });
}

// Away too long (or iOS wants the time back): end the session as before; the return reconnects.
- (void)endBackgroundGrace {
    _bgEpoch++;
    [_client suspend];
    [self endBackgroundTask];
}

- (void)endBackgroundTask {
    if (_bgTask == UIBackgroundTaskInvalid) return;
    [UIApplication.sharedApplication endBackgroundTask:_bgTask];
    _bgTask = UIBackgroundTaskInvalid;
}

- (void)willEnterForeground {
    _inBackground = NO;
    _bgEpoch++;
    _sleepFrom = _client.connected ? [NSDate date] : nil; // someone unlocked it: the period starts over
    [self endBackgroundTask];
    [_client resume];
    [_client resumeMedia];
    if (_client.connected && _hostAsleep) [self goDark];
    // back from the lock screen: look for computers again and return to the last one
    if (!_client.connected) {
        _picker.autoConnectName = [NSUserDefaults.standardUserDefaults stringForKey:kLastHostKey];
        // the session ended while in the background, where the client reports no status: the picker
        // still thought it was connected, which blocks the automatic return (and left a black screen)
        [self ipdClientStatusChanged:NSLocalizedString(@"Waiting for host…", nil)];
    }
    _picker.foreground = YES;
    if (!_picker.hidden) [_picker startBrowsing]; // during a session only once the panel is opened
    [self advertise];
}

// Like native apps: while the keyboard covers the bottom, slide the picture up so the spot last
// touched (usually the text field) stays visible. Touches still map correctly: UIKit accounts for
// the view's transform.
- (void)keyboardFrameWillChange:(NSNotification *)n {
    CGRect kb = [self.view.window convertRect:[n.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue] fromWindow:nil];
    CGFloat screenH = self.view.window.bounds.size.height;
    CGFloat covered = MAX(0, screenH - kb.origin.y); // 0 when hidden; an undocked/split keyboard covers less
    if (kb.origin.y >= screenH || kb.size.height < 1) covered = 0;
    CGFloat shift = 0;
    if (covered > 0) {
        CGFloat visible = screenH - covered;
        CGFloat target = visible * 0.4; // put the touched spot in the upper part of what is left
        shift = MIN(covered, MAX(0, _mouse.lastTouch.y - target));
    }
    NSTimeInterval d = [n.userInfo[UIKeyboardAnimationDurationUserInfoKey] doubleValue];
    [UIView animateWithDuration:d animations:^{ self.view.transform = CGAffineTransformMakeTranslation(0, -shift); }];
}

- (void)showKeyboard {
    _picker.hidden = YES;
    [_keyboard show];
}

- (void)showPicker {
    _picker.connected = _client.connected;
    _picker.hidden = NO;
    [self.view bringSubviewToFront:_picker];
}

// While disconnected, try every 3 s to return to the last computer (if it is on the network); during a
// session the timer is off (one wake-up less every 3 s).
- (void)setRetrying:(BOOL)on {
    if (on == (_retry != nil)) return;
    [_retry invalidate];
    _retry = nil;
    if (!on) return;
    __weak IPDViewController *weakSelf = self;
    _retry = [NSTimer scheduledTimerWithTimeInterval:3 repeats:YES block:^(NSTimer *t) { [weakSelf tryAutoReturn]; }];
    _retry.tolerance = 0.5; // lets iOS group the wake-up with others
}

- (void)tryAutoReturn {
    NSString *last = [NSUserDefaults.standardUserDefaults stringForKey:kLastHostKey];
    if (_client.connected || _userDisconnected || _userConnecting || _picker.hasPendingSelection || _autoPending || !last) return;
    if (_lastAutoAttempt && -_lastAutoAttempt.timeIntervalSinceNow < 6) return; // one attempt at a time (setup takes seconds)
    _lastAutoAttempt = [NSDate date];
    _picker.autoConnectName = last;
    [_picker autoConnectIfVisible];
}

- (void)ipdClientConnectedTo:(NSString *)host usb:(BOOL)usb {
    // remember the computer whichever way we reached it: the cable's computer is the one to return to
    [NSUserDefaults.standardUserDefaults setObject:host forKey:kLastHostKey];
    _picker.connectedName = host;
    _userDisconnected = NO;
    _userConnecting = NO;
    [self updateAdvert];
}

#pragma mark - sleeping with the computer

// The computer's screens went to sleep: go dark too and let the iPad lock itself after its auto-lock
// time. The first touch only wakes the computer (it is not a click).
- (void)ipdClientHostAsleep:(BOOL)asleep {
    _hostAsleep = asleep;
    if (_inBackground) return; // never dim the screen under another app
    if (asleep) [self goDark];
    else [self leaveDark];
}

- (void)goDark {
    if (_dark) return;
    _dark = YES;
    _darkEpoch++;
    if (!_sleepView) {
        _sleepView = [UIControl new];
        _sleepView.backgroundColor = UIColor.blackColor;
        _sleepView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [_sleepView addTarget:self action:@selector(sleepTouched) forControlEvents:UIControlEventTouchDown];
    }
    UIView *top = self.view.window ?: self.view; // the window: the picture may be shifted for the keyboard
    _sleepView.frame = top.bounds;
    [top addSubview:_sleepView];
    _savedBrightness = UIScreen.mainScreen.brightness;
    UIScreen.mainScreen.brightness = 0;
    UIApplication.sharedApplication.idleTimerDisabled = NO;
    [_client log:@"computer asleep: screen dark"];
}

- (void)leaveDark {
    if (!_dark) return;
    _dark = NO;
    [_sleepView removeFromSuperview];
    UIScreen.mainScreen.brightness = _savedBrightness;
    UIApplication.sharedApplication.idleTimerDisabled = _client.connected;
}

- (void)sleepTouched {
    if (!_client.connected) { [self leaveDark]; return; } // nothing to wake: show the picker
    [_client sendWake];
    // the computer answers by waking its screens; if it cannot (it went to sleep completely), light up anyway
    NSUInteger epoch = _darkEpoch;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        if (self->_darkEpoch == epoch) [self leaveDark]; // not if the computer woke and has gone to sleep again since
    });
}

- (void)connectTo:(NSString *)host port:(uint16_t)port name:(NSString *)name byUser:(BOOL)byUser {
    if (!byUser) {
        // automatic return to the last computer: give the cable a moment to reconnect first
        if (_autoPending) return;
        _autoPending = YES;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1500 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            self->_autoPending = NO;
            if (self->_userConnecting || self->_picker.hasPendingSelection) return;
            if (self->_lastAutoConnect && -self->_lastAutoConnect.timeIntervalSinceNow < 5) return; // one at a time
            if (!self->_client.connected && !self->_userDisconnected) {
                self->_lastAutoConnect = [NSDate date];
                [self->_client log:[NSString stringWithFormat:@"automatic return to %@", name]];
                [self->_client connectToHost:host port:port byUser:NO];
            }
        });
        return;
    }
    _userDisconnected = NO;
    _userConnecting = YES;
    _sleepFrom = nil; // starts with the session
    [self updateAdvert];
    [NSUserDefaults.standardUserDefaults setObject:name forKey:kLastHostKey];
    _picker.message = [NSString stringWithFormat:NSLocalizedString(@"Connecting to %@…", nil), name];
    [_client connectToHost:host port:port byUser:YES];
}

- (void)disconnect {
    // stay disconnected: no automatic return until the user picks a computer or plugs in a cable
    _userDisconnected = YES;
    _sleepFrom = nil;
    [self updateAdvert];
    _picker.autoConnectName = nil;
    [_client disconnect];
}

- (void)ipdClientConnectFailed:(NSString *)reason {
    _userConnecting = NO;
    [self updateAdvert];
    _picker.message = reason;
    [self showPicker];
}

- (void)showPrompt:(UIAlertController *)alert cancel:(NSString *)cancel accept:(NSString *)accept reply:(void (^)(BOOL))reply {
    if (_promptAlert) {
        _answeredPrompts++;
        reply(NO);
        return;
    }
    _promptAlert = alert;
    __weak IPDViewController *weakSelf = self;
    __weak UIAlertController *weakAlert = alert;
    void (^answer)(BOOL) = ^(BOOL ok) {
        IPDViewController *s = weakSelf;
        if (!s || !s->_promptAlert || s->_promptAlert != weakAlert) return;
        s->_promptAlert = nil;
        s->_answeredPrompts++;
        reply(ok);
    };
    [alert addAction:[UIAlertAction actionWithTitle:cancel style:UIAlertActionStyleCancel handler:^(UIAlertAction *x) { answer(NO); }]];
    [alert addAction:[UIAlertAction actionWithTitle:accept style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) { answer(YES); }]];
    [self leaveDark];
    UIViewController *top = self;
    while (top.presentedViewController) top = top.presentedViewController;
    [top presentViewController:alert animated:YES completion:nil];
}

- (void)ipdClientSwitchRequestFrom:(NSString *)host reply:(void (^)(BOOL))reply {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:[NSString stringWithFormat:NSLocalizedString(@"Cable connected to “%@”", nil), host]
                                                               message:NSLocalizedString(@"Show this computer's screen here?", nil)
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [self showPrompt:a cancel:NSLocalizedString(@"Charge only", nil) accept:NSLocalizedString(@"Switch", nil) reply:reply];
}

- (void)ipdClientKnockFrom:(NSString *)host reply:(void (^)(BOOL))reply {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:[NSString stringWithFormat:NSLocalizedString(@"“%@” wants to show its screen here", nil), host]
                                                               message:NSLocalizedString(@"Switch from the current computer?", nil)
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [self showPrompt:a cancel:NSLocalizedString(@"Stay", nil) accept:NSLocalizedString(@"Switch", nil) reply:reply];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGSize b = self.view.bounds.size, p = _picker.bounds.size;
    _picker.center = CGPointMake(b.width / 2, b.height / 2);
    (void)p;
    [_stats sizeToFit];
    _stats.frame = CGRectMake(6, 4, _stats.frame.size.width, _stats.frame.size.height);
    [_corner sizeToFit];
    _corner.frame = CGRectMake(b.width - _corner.frame.size.width - 8, 4, _corner.frame.size.width, _corner.frame.size.height);
}

// Like the Mac trackpad: swipe left/right switches desktops and full-screen apps, up opens Mission
// Control, down shows the current app's windows (the standard Ctrl+arrow shortcuts).
- (void)threeFingerSwipe:(int)dx dy:(int)dy {
    enum { HID_RIGHT = 0x4F, HID_LEFT = 0x50, HID_DOWN = 0x51, HID_UP = 0x52, MOD_CTRL = 1 };
    uint16_t key = dx < 0 ? HID_RIGHT : dx > 0 ? HID_LEFT : dy < 0 ? HID_UP : HID_DOWN;
    [_client sendKey:key modifiers:MOD_CTRL];
}

// toggles between the iPad and the computer
- (void)cycleAudioMode {
    [_client sendAudioMode:_audioMode == 1 ? 0 : 1];
}

- (void)ipdClientAudioMode:(uint8_t)mode {
    BOOL show = _audioModeKnown && mode != _audioMode; // not on connect, only when it changes
    _audioMode = mode;
    _audioModeKnown = YES;
    if (show) [self showToast:[self audioModeName:mode]];
}

- (NSString *)audioModeName:(uint8_t)mode {
    switch (mode) {
        case 1: return NSLocalizedString(@"Sound: iPad", nil);
        default: return NSLocalizedString(@"Sound: computer", nil);
    }
}

- (void)showToast:(NSString *)text {
    _toast.text = text;
    CGSize s = [_toast sizeThatFits:CGSizeMake(600, 60)];
    CGSize b = self.view.bounds.size;
    _toast.frame = CGRectMake((b.width - s.width - 40) / 2, b.height - s.height - 80, s.width + 40, s.height + 20);
    [self.view bringSubviewToFront:_toast];
    [_toast.layer removeAllAnimations];
    _toast.alpha = 1;
    [UIView animateWithDuration:0.4 delay:1.4 options:0 animations:^{ self->_toast.alpha = 0; } completion:nil];
}

- (void)ipdClientPairingRequestFrom:(NSString *)host code:(NSString *)code reply:(void (^)(BOOL))reply {
    NSString *msg = [NSString stringWithFormat:NSLocalizedString(@"“%@” wants to connect.\n\nCode: %@\nMake sure the computer shows the same code.", nil), host, code];
    UIAlertController *a = [UIAlertController alertControllerWithTitle:NSLocalizedString(@"New computer", nil)
                                                               message:msg
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [self showPrompt:a cancel:NSLocalizedString(@"Cancel", nil) accept:NSLocalizedString(@"Allow", nil) reply:reply];
}

- (void)ipdClientPromptFinished {
    if (_answeredPrompts) {
        _answeredPrompts--;
        return;
    }
    if (_promptAlert.presentingViewController) [_promptAlert dismissViewControllerAnimated:YES completion:nil];
    _promptAlert = nil;
}

- (BOOL)prefersStatusBarHidden { return YES; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskLandscape; }

// Empty status = connected: hide the picker. Otherwise show it with the status line.
- (void)ipdClientStatusChanged:(NSString *)status {
    BOOL ours = _picker.message.length && ![_picker.message isEqualToString:_lastStatus]; // "Connecting…", errors
    _lastStatus = status;
    if (status.length == 0) {
        _picker.hidden = YES;
        _picker.connected = YES;
        _picker.message = nil;
        [self setRetrying:NO];
        UIApplication.sharedApplication.idleTimerDisabled = !_dark; // a monitor does not lock by itself
        if (_modeToast) { [self showToast:_modeToast]; _modeToast = nil; }
        // a reconnect (the computer's screens slept and woke, a low-latency restart) keeps the period: only a
        // touch, "Continue", the menu, a picked computer or the lock screen start it over
        if (!_sleepFrom) _sleepFrom = [NSDate date];
        _restartUntil = nil;
        [self armSleepTimer];
        return;
    }
    _picker.connected = NO;
    _picker.connectedName = nil;
    [self armSleepTimer]; // no session: off, and the countdown alert goes away
    [self setRetrying:YES];
    // no session: the screen may sleep (auto-lock); the automatic return still runs while it is on
    UIApplication.sharedApplication.idleTimerDisabled = NO;
    [self updateAdvert];
    if (!ours) _picker.message = status;
    NSTimeInterval left = _restartUntil.timeIntervalSinceNow;
    if (left > 0) {
        // keep the last picture while the switch brings the session back; the picker only if it does not
        __weak IPDViewController *weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(left * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            IPDViewController *s = weakSelf;
            if (!s || s->_picker.connected) return;
            s->_restartUntil = nil;
            [s->_client clearPicture];
            [s showPicker];
        });
    } else {
        [self showPicker];
    }
    [self tryAutoReturn]; // the session ended: head back to the last computer (after a grace period)
}

- (void)ipdClientStats:(NSString *)stats {
    _statsText = stats.length ? stats : nil;
    [self showStats];
}

// The stream size is fixed for a session: a change starts it over with the same computer (the virtual
// display stays; only capture restarts).
- (void)setLowLatency:(BOOL)on {
    [NSUserDefaults.standardUserDefaults setBool:on forKey:kLowLatencyKey];
    _client.lowLatency = on;
    if (_client.connected) {
        // the panel closes when the session is back and takes its message along: say it over the picture
        _modeToast = on ? NSLocalizedString(@"Mode: low latency", nil) : NSLocalizedString(@"Mode: full sharpness", nil);
        _restartUntil = [NSDate dateWithTimeIntervalSinceNow:3];
        [_client restartSession];
    }
}

#pragma mark - disconnect timer

- (void)setSleepMinutes:(int)minutes {
    _sleepMinutes = minutes;
    [NSUserDefaults.standardUserDefaults setInteger:minutes forKey:kSleepMinutesKey];
    _sleepFrom = _client.connected ? [NSDate date] : nil;
    [self armSleepTimer];
}

// Looks where the timer stands and schedules the next look: the warning, a countdown tick, or the end.
- (void)armSleepTimer {
    [_sleepTimer invalidate];
    _sleepTimer = nil;
    int left = 0;
    IPDSleepPhase phase = _client.connected && _sleepFrom
        ? ipd_sleep_phase(_sleepMinutes, _sleepFrom.timeIntervalSinceReferenceDate, NSDate.timeIntervalSinceReferenceDate, &left)
        : IPD_SLEEP_OFF;
    if (phase == IPD_SLEEP_WARNING && _dark) {
        // the computer sleeps and the iPad is dark: it locks by itself after its auto-lock time
        _sleepFrom = [NSDate date];
        phase = ipd_sleep_phase(_sleepMinutes, _sleepFrom.timeIntervalSinceReferenceDate, NSDate.timeIntervalSinceReferenceDate, &left);
    }
    if (phase != IPD_SLEEP_WARNING) [self dismissSleepAlert];
    BOOL tick = (phase == IPD_SLEEP_WAITING || phase == IPD_SLEEP_WARNING) && !_statsHidden;
    if (tick != (_cornerTick != nil)) {
        [_cornerTick invalidate];
        _cornerTick = nil;
        __weak IPDViewController *weakSelf = self;
        if (tick) _cornerTick = [NSTimer scheduledTimerWithTimeInterval:1 repeats:YES block:^(NSTimer *t) { [weakSelf showCorner]; }];
    }
    [self showCorner];
    if (phase == IPD_SLEEP_OFF) return;
    if (phase == IPD_SLEEP_EXPIRED) { [self sleepTimerDisconnect]; return; }
    if (phase == IPD_SLEEP_WARNING) [self showSleepAlert:left];
    __weak IPDViewController *weakSelf = self;
    _sleepTimer = [NSTimer scheduledTimerWithTimeInterval:phase == IPD_SLEEP_WARNING ? 1 : left repeats:NO
                                                    block:^(NSTimer *t) { [weakSelf armSleepTimer]; }];
    if (phase == IPD_SLEEP_WAITING) _sleepTimer.tolerance = 5; // lets iOS group the wake-up with others
}

- (NSString *)sleepAlertText:(int)left {
    return [NSString stringWithFormat:NSLocalizedString(@"The broadcast will be disconnected in %d s.", nil), left];
}

- (void)showSleepAlert:(int)left {
    if (_sleepAlert && self.presentedViewController == _sleepAlert) { _sleepAlert.message = [self sleepAlertText:left]; return; }
    _sleepAlert = nil; // dismissed from elsewhere
    if (self.presentedViewController) return; // another question is open: the countdown runs on without the alert
    [self leaveDark];
    UIAlertController *a = [UIAlertController alertControllerWithTitle:NSLocalizedString(@"Disconnect timer", nil)
                                                               message:[self sleepAlertText:left]
                                                        preferredStyle:UIAlertControllerStyleAlert];
    __weak IPDViewController *weakSelf = self;
    [a addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"Continue", nil) style:UIAlertActionStyleCancel handler:^(UIAlertAction *x) {
        IPDViewController *s = weakSelf;
        if (!s) return;
        s->_sleepAlert = nil;
        s->_sleepFrom = [NSDate date];
        [s->_client log:@"disconnect timer: continued"];
        [s armSleepTimer];
    }]];
    [a addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"Disconnect now", nil) style:UIAlertActionStyleDestructive handler:^(UIAlertAction *x) {
        IPDViewController *s = weakSelf;
        if (!s) return;
        s->_sleepAlert = nil;
        [s sleepTimerDisconnect];
    }]];
    _sleepAlert = a;
    [self presentViewController:a animated:YES completion:nil];
}

- (void)dismissSleepAlert {
    if (!_sleepAlert) return;
    if (self.presentedViewController == _sleepAlert) [self dismissViewControllerAnimated:YES completion:nil];
    _sleepAlert = nil;
}

// Ends the session like "Disconnect" (the cable does not bring it back), so the iPad can lock.
- (void)sleepTimerDisconnect {
    [_sleepTimer invalidate];
    _sleepTimer = nil;
    [self dismissSleepAlert];
    _sleepFrom = nil;
    [_client log:@"disconnect timer: session ended so the iPad can lock"];
    [self disconnect];
}

- (void)setStatsShown:(BOOL)shown {
    _statsHidden = !shown;
    [NSUserDefaults.standardUserDefaults setBool:_statsHidden forKey:kStatsHiddenKey];
    _stats.hidden = _statsHidden;
    _corner.hidden = _statsHidden;
    [self armSleepTimer];
}

// Top left the host's line; top right the disconnect timer (when set) and the battery: a bolt while the
// iPad charges, otherwise its level. Text only, with a shadow to read over the picture.
- (NSDictionary *)overlayAttributes {
    if (_overlayAttributes) return _overlayAttributes;
    NSShadow *sh = [NSShadow new];
    sh.shadowColor = [UIColor colorWithWhite:0 alpha:0.9];
    sh.shadowOffset = CGSizeMake(0, 1);
    sh.shadowBlurRadius = 2;
    _overlayAttributes = @{NSFontAttributeName: _stats.font, NSForegroundColorAttributeName: _stats.textColor, NSShadowAttributeName: sh};
    return _overlayAttributes;
}

- (NSAttributedString *)overlayIcon:(void (^)(CGContextRef c, CGFloat w, CGFloat h))draw w:(CGFloat)w h:(CGFloat)h {
    UIGraphicsBeginImageContextWithOptions(CGSizeMake(w, h), NO, 0);
    draw(UIGraphicsGetCurrentContext(), w, h);
    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    NSTextAttachment *att = [NSTextAttachment new];
    att.image = img;
    att.bounds = CGRectMake(0, (_stats.font.capHeight - h) / 2, w, h); // centred on the digits
    return [NSAttributedString attributedStringWithAttachment:att];
}

- (void)showStats {
    NSDictionary *a = [self overlayAttributes];
    _stats.attributedText = _statsText ? [[NSAttributedString alloc] initWithString:_statsText attributes:a] : nil;
    [self showCorner];
}

// The battery icon is drawn again only when what it shows changes: charging, or the level in percent.
static int batteryIconKey(double level, bool charging) {
    if (charging) return -2; // a bolt only
    if (level < 0) return -1;
    return (int)lround(level * 100);
}

- (void)showCorner {
    if (!_statsText) {
        _corner.attributedText = nil;
        [self.view setNeedsLayout];
        return;
    }
    NSDictionary *a = [self overlayAttributes];
    CGColorRef color = _stats.textColor.CGColor;
    NSMutableAttributedString *s = [NSMutableAttributedString new];
    // until the alert, then the alert's own countdown
    int left = 0;
    IPDSleepPhase phase = _sleepFrom ? ipd_sleep_phase(_sleepMinutes, _sleepFrom.timeIntervalSinceReferenceDate, NSDate.timeIntervalSinceReferenceDate, &left) : IPD_SLEEP_OFF;
    if (phase == IPD_SLEEP_WAITING || phase == IPD_SLEEP_WARNING) {
        char t[16];
        ipd_sleep_format(left, t, sizeof t);
        if (!_timerIcon) {
            _timerIcon = [self overlayIcon:^(CGContextRef c, CGFloat w, CGFloat h) {
                ipd_icon_timer(c, w, color);
            } w:12 h:12];
        }
        [s appendAttributedString:_timerIcon];
        [s appendAttributedString:[[NSAttributedString alloc] initWithString:[NSString stringWithFormat:@" %s   ", t] attributes:a]];
    }
    UIDevice *d = UIDevice.currentDevice;
    BOOL charging = d.batteryState == UIDeviceBatteryStateCharging;
    double level = d.batteryState == UIDeviceBatteryStateUnknown ? -1 : d.batteryLevel;
    int key = batteryIconKey(level, charging);
    if (!_batteryIcon || key != _batteryIconKey) {
        _batteryIcon = [self overlayIcon:^(CGContextRef c, CGFloat w, CGFloat h) {
            ipd_icon_battery(c, w, h, color, level, charging);
        } w:22 h:11];
        _batteryIconKey = key;
    }
    [s appendAttributedString:_batteryIcon];
    _corner.attributedText = s;
    [self.view setNeedsLayout];
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (_sleepFrom && !_sleepAlert) _sleepFrom = [NSDate date]; // someone is using the iPad: the period starts over
    // a tap outside the open picker closes it while a session runs
    if (!_picker.hidden && _client.connected && ![_picker pointInside:[touches.anyObject locationInView:_picker] withEvent:event]) {
        _picker.hidden = YES;
        return;
    }
    if (!_picker.hidden) return;
    [_mouse touchesBegan:touches];
}
- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event { [_mouse touchesMoved:touches]; }
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event { [_mouse touchesEnded:touches]; }
- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event { [_mouse touchesCancelled:touches]; }
@end

@interface IPDAppDelegate : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow *window;
@end

@implementation IPDAppDelegate
- (BOOL)application:(UIApplication *)app didFinishLaunchingWithOptions:(NSDictionary *)options {
    app.idleTimerDisabled = NO; // on only during a session (the computer list may let the iPad lock)
    NSLog(@"ipd: app launched");
    self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    self.window.rootViewController = [IPDViewController new];
    [self.window makeKeyAndVisible];
    return YES;
}
@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([IPDAppDelegate class]));
    }
}

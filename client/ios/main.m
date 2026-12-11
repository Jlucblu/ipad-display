#import <UIKit/UIKit.h>
#import "IPDClient.h"
#import "IPDTouchMouse.h"

@interface IPDVideoView : UIView
@end
@implementation IPDVideoView
+ (Class)layerClass { return [AVSampleBufferDisplayLayer class]; }
@end

@interface IPDViewController : UIViewController <IPDClientDelegate>
@end

@implementation IPDViewController {
    IPDClient *_client;
    UILabel *_status;
    UILabel *_stats;
    IPDTouchMouse *_mouse;
    UILabel *_toast;
    uint8_t _audioMode;
    BOOL _audioModeKnown;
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
    _status = [UILabel new];
    _status.textColor = UIColor.lightGrayColor;
    _status.textAlignment = NSTextAlignmentCenter;
    _status.font = [UIFont systemFontOfSize:22];
    [self.view addSubview:_status];

    _stats = [UILabel new];
    _stats.textColor = [UIColor colorWithRed:0.4 green:1 blue:0.4 alpha:1];
    _stats.backgroundColor = [UIColor colorWithWhite:0 alpha:0.55];
    _stats.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightRegular];
    _stats.userInteractionEnabled = NO;
    [self.view addSubview:_stats];

    CGSize px = UIScreen.mainScreen.nativeBounds.size;
    _client = [[IPDClient alloc] initWithLayer:(AVSampleBufferDisplayLayer *)self.view.layer port:IPD_DEFAULT_PORT loopbackOnly:NO];
    _client.delegate = self;
    _client.screenWidth = (uint16_t)MAX(px.width, px.height);
    _client.screenHeight = (uint16_t)MIN(px.width, px.height);
    _client.maxFps = 60;
    _client.audioEnabled = YES;
    _client.deviceName = UIDevice.currentDevice.name;
    _mouse = [[IPDTouchMouse alloc] initWithView:self.view client:_client];
    __weak IPDViewController *weakSelf = self;
    _mouse.onThreeFingerTap = ^{ [weakSelf cycleAudioMode]; };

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
    [nc addObserver:_client selector:@selector(suspend) name:UIApplicationDidEnterBackgroundNotification object:nil];
    [nc addObserver:_client selector:@selector(resume) name:UIApplicationWillEnterForegroundNotification object:nil];
    [_client start];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    _status.frame = self.view.bounds;
    [_stats sizeToFit];
    _stats.frame = CGRectMake(0, 0, _stats.frame.size.width + 8, _stats.text.length ? _stats.frame.size.height + 4 : 0);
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
    [a addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"Cancel", nil) style:UIAlertActionStyleCancel handler:^(UIAlertAction *x) { reply(NO); }]];
    [a addAction:[UIAlertAction actionWithTitle:NSLocalizedString(@"Allow", nil) style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) { reply(YES); }]];
    [self presentViewController:a animated:YES completion:nil];
}

- (void)ipdClientPairingFinished {
    if ([self.presentedViewController isKindOfClass:UIAlertController.class]) [self dismissViewControllerAnimated:YES completion:nil];
}

- (BOOL)prefersStatusBarHidden { return YES; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskLandscape; }

- (void)ipdClientStatusChanged:(NSString *)status {
    _status.text = status;
    _status.hidden = status.length == 0;
}

- (void)ipdClientStats:(NSString *)stats {
    _stats.text = stats.length ? [@" " stringByAppendingString:stats] : nil;
    [self.view setNeedsLayout];
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event { [_mouse touchesBegan:touches]; }
- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event { [_mouse touchesMoved:touches]; }
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event { [_mouse touchesEnded:touches]; }
- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event { [_mouse touchesCancelled:touches]; }
@end

@interface IPDAppDelegate : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow *window;
@end

@implementation IPDAppDelegate
- (BOOL)application:(UIApplication *)app didFinishLaunchingWithOptions:(NSDictionary *)options {
    app.idleTimerDisabled = YES; // keep the screen on while used as a monitor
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

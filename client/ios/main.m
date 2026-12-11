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
    _mouse = [[IPDTouchMouse alloc] initWithView:self.view client:_client];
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

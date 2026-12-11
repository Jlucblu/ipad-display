// Test receiver for the Mac: the same client code as on the iPad. Listens on 127.0.0.1:47800.
#import <Cocoa/Cocoa.h>
#import "IPDClient.h"

@interface IPDViewerView : NSView
@property (nonatomic, weak) IPDClient *client;
@end
@implementation IPDViewerView
- (BOOL)acceptsFirstMouse:(NSEvent *)e { return YES; }
- (void)send:(NSEvent *)e action:(IPDPointerAction)a button:(IPDMouseButton)b {
    NSPoint p = [self convertPoint:e.locationInWindow fromView:nil];
    [self.client sendPointer:a button:b x:p.x / self.bounds.size.width y:1 - p.y / self.bounds.size.height];
}
- (void)mouseDown:(NSEvent *)e { [self send:e action:IPDPointerDown button:IPDMouseLeft]; }
- (void)mouseDragged:(NSEvent *)e { [self send:e action:IPDPointerMove button:IPDMouseLeft]; }
- (void)mouseUp:(NSEvent *)e { [self send:e action:IPDPointerUp button:IPDMouseLeft]; }
- (void)rightMouseDown:(NSEvent *)e { [self send:e action:IPDPointerDown button:IPDMouseRight]; }
- (void)rightMouseUp:(NSEvent *)e { [self send:e action:IPDPointerUp button:IPDMouseRight]; }
- (void)scrollWheel:(NSEvent *)e {
    [self.client sendScrollX:e.scrollingDeltaX / self.bounds.size.width y:e.scrollingDeltaY / self.bounds.size.height];
}
@end

@interface IPDViewerDelegate : NSObject <NSApplicationDelegate, IPDClientDelegate>
@end
@implementation IPDViewerDelegate {
    NSWindow *_window;
    NSTextField *_stats;
    IPDClient *_client;
}
- (void)applicationDidFinishLaunching:(NSNotification *)n {
    _window = [[NSWindow alloc] initWithContentRect:NSMakeRect(80, 80, 1024, 768)
                                          styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskResizable | NSWindowStyleMaskMiniaturizable
                                            backing:NSBackingStoreBuffered defer:NO];
    _window.title = @"ipd-viewer";
    _window.contentAspectRatio = NSMakeSize(4, 3);
    NSView *content = _window.contentView;
    content.wantsLayer = YES;

    IPDViewerView *video = [[IPDViewerView alloc] initWithFrame:content.bounds];
    AVSampleBufferDisplayLayer *layer = [AVSampleBufferDisplayLayer layer];
    layer.videoGravity = AVLayerVideoGravityResizeAspect;
    layer.backgroundColor = NSColor.blackColor.CGColor;
    video.layer = layer;
    video.wantsLayer = YES;
    video.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [content addSubview:video];

    _stats = [NSTextField labelWithString:@""];
    _stats.font = [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightRegular];
    _stats.textColor = [NSColor colorWithRed:0.4 green:1 blue:0.4 alpha:1];
    _stats.drawsBackground = YES;
    _stats.backgroundColor = [NSColor colorWithWhite:0 alpha:0.6];
    _stats.frame = NSMakeRect(0, content.bounds.size.height - 18, content.bounds.size.width, 18);
    _stats.autoresizingMask = NSViewWidthSizable | NSViewMinYMargin;
    [content addSubview:_stats];

    _client = [[IPDClient alloc] initWithLayer:layer port:IPD_DEFAULT_PORT loopbackOnly:YES];
    _client.delegate = self;
    _client.screenWidth = 2048;
    _client.screenHeight = 1536;
    _client.maxFps = 60;
    video.client = _client;
    [_client start];

    [_window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
}
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)a { return YES; }
- (void)ipdClientStatusChanged:(NSString *)status {
    _window.title = status.length ? [@"ipd-viewer — " stringByAppendingString:status] : @"ipd-viewer — connected";
}
- (void)ipdClientStats:(NSString *)stats { _stats.stringValue = stats; }
@end

int main(void) {
    @autoreleasepool {
        NSApplication *app = [NSApplication sharedApplication];
        app.activationPolicy = NSApplicationActivationPolicyRegular;
        IPDViewerDelegate *d = [IPDViewerDelegate new];
        app.delegate = d;
        [app run];
    }
    return 0;
}

// Menu-bar app mode of the macOS host: status item, pairing dialog, log file, launch at login.
// The CLI host uses none of this; it is used when the binary runs from "iPad Display Host.app".
#import <AppKit/AppKit.h>
#import <IOKit/IOKitLib.h>
#import <IOKit/pwr_mgt/IOPMLib.h>
#include <stdatomic.h>
#import <ApplicationServices/ApplicationServices.h>
#import <ServiceManagement/ServiceManagement.h>

static BOOL ipd_ru(void) {
    NSString *lang = NSLocale.preferredLanguages.firstObject ?: @"en";
    return [lang hasPrefix:@"ru"];
}

static NSString *T(NSString *en, NSString *ru) { return ipd_ru() ? ru : en; }

static NSString *gLogPath;

/// Sends stdout and stderr to the log file (the host's messages go to stderr); keeps one old file.
int ipd_mac_redirect_log(const char *path) {
    gLogPath = [NSString stringWithUTF8String:path];
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm createDirectoryAtPath:gLogPath.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:nil];
    NSDictionary *attr = [fm attributesOfItemAtPath:gLogPath error:nil];
    if (attr && attr.fileSize > 5 * 1024 * 1024) {
        NSString *old = [gLogPath stringByAppendingString:@".1"];
        [fm removeItemAtPath:old error:nil];
        [fm moveItemAtPath:gLogPath toPath:old error:nil];
    }
    if (!freopen(path, "a", stderr)) return -1;
    if (!freopen(path, "a", stdout)) return -1;
    setvbuf(stderr, NULL, _IOLBF, 0);
    setvbuf(stdout, NULL, _IOLBF, 0);
    return 0;
}

/// Asks macOS for Screen Recording and Accessibility up front, so the prompts appear when the app
/// is first opened rather than when an iPad connects. System Audio Recording is asked on first use.
void ipd_mac_request_permissions(void) {
    if (!CGPreflightScreenCaptureAccess()) {
        fprintf(stderr, "Screen Recording not granted yet — asking\n");
        CGRequestScreenCaptureAccess();
    }
    NSDictionary *opts = @{(__bridge NSString *)kAXTrustedCheckOptionPrompt: @YES};
    if (!AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)opts)) {
        fprintf(stderr, "Accessibility not granted yet — touches cannot move the cursor until it is\n");
    }
}

@interface IPDMenu : NSObject <NSMenuDelegate>
@property(strong) NSStatusItem *item;
@property(strong) NSMenuItem *status;
@property(strong) NSMenuItem *login;
@property(strong) NSMenuItem *permissions;
@property BOOL connected;
@end

static IPDMenu *gMenu;

@implementation IPDMenu

- (void)setup {
    self.item = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
    NSImage *img = [NSImage imageWithSystemSymbolName:@"ipad.landscape" accessibilityDescription:@"iPad Display"];
    img.template = YES;
    self.item.button.image = img;
    self.item.button.toolTip = @"iPad Display";

    NSMenu *m = [NSMenu new];
    m.delegate = self;
    m.autoenablesItems = NO;
    self.status = [m addItemWithTitle:@"" action:nil keyEquivalent:@""];
    self.status.enabled = NO;
    self.permissions = [m addItemWithTitle:T(@"Grant Permissions…", @"Выдать разрешения…") action:@selector(openPermissions) keyEquivalent:@""];
    self.permissions.target = self;
    [m addItem:NSMenuItem.separatorItem];
    NSMenuItem *log = [m addItemWithTitle:T(@"Open Log", @"Открыть журнал") action:@selector(openLog) keyEquivalent:@""];
    log.target = self;
    self.login = [m addItemWithTitle:T(@"Open at Login", @"Открывать при входе") action:@selector(toggleLogin) keyEquivalent:@""];
    self.login.target = self;
    [m addItem:NSMenuItem.separatorItem];
    NSMenuItem *quit = [m addItemWithTitle:T(@"Quit iPad Display", @"Завершить iPad Display") action:@selector(terminate:) keyEquivalent:@"q"];
    quit.target = NSApp;
    self.item.menu = m;
    [self setConnected:NO device:nil link:nil];
}

- (void)setConnected:(BOOL)on device:(NSString *)device link:(NSString *)link {
    self.connected = on;
    self.status.title = on ? [NSString stringWithFormat:T(@"Connected: %@ · %@", @"Подключён: %@ · %@"), device, link]
                           : T(@"Waiting for iPad", @"Ожидание iPad");
    self.item.button.appearsDisabled = !on;
}

- (void)setError:(NSString *)msg {
    self.connected = NO;
    self.status.title = [NSString stringWithFormat:T(@"Error: %@", @"Ошибка: %@"), msg];
    self.item.button.appearsDisabled = YES;
}

- (BOOL)allGranted {
    return CGPreflightScreenCaptureAccess() && AXIsProcessTrusted();
}

- (void)menuNeedsUpdate:(NSMenu *)menu {
    self.permissions.hidden = [self allGranted];
    if (@available(macOS 13.0, *)) {
        self.login.state = SMAppService.mainAppService.status == SMAppServiceStatusEnabled ? NSControlStateValueOn : NSControlStateValueOff;
    } else {
        self.login.hidden = YES;
    }
}

- (void)openPermissions {
    NSString *pane = !CGPreflightScreenCaptureAccess() ? @"Privacy_ScreenCapture" : @"Privacy_Accessibility";
    NSString *url = [@"x-apple.systempreferences:com.apple.preference.security?" stringByAppendingString:pane];
    [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:url]];
}

- (void)openLog {
    if (gLogPath) [NSWorkspace.sharedWorkspace openURL:[NSURL fileURLWithPath:gLogPath]];
}

- (void)toggleLogin {
    if (@available(macOS 13.0, *)) {
        SMAppService *s = SMAppService.mainAppService;
        NSError *e = nil;
        BOOL ok = s.status == SMAppServiceStatusEnabled ? [s unregisterAndReturnError:&e] : [s registerAndReturnError:&e];
        if (!ok) fprintf(stderr, "open at login: %s\n", e.localizedDescription.UTF8String);
        else fprintf(stderr, "open at login: %s\n", s.status == SMAppServiceStatusEnabled ? "on" : "off");
    }
}

@end

/// Runs the app on the main thread with a menu-bar item; never returns.
void ipd_mac_run_app(void) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        NSApp.activationPolicy = NSApplicationActivationPolicyAccessory;
        gMenu = [IPDMenu new];
        [gMenu setup];
        [NSApp run];
    }
    exit(0);
}

/// state 0: waiting, 1: connected (device, link), 2: error (message in device). Any thread.
void ipd_mac_set_status(int state, const char *device, const char *link) {
    NSString *d = device && *device ? [NSString stringWithUTF8String:device] : @"iPad";
    NSString *l = link ? [NSString stringWithUTF8String:link] : @"";
    dispatch_async(dispatch_get_main_queue(), ^{
        if (state == 2) [gMenu setError:d];
        else [gMenu setConnected:state == 1 device:d link:l];
    });
}

/// Pairing confirmation for a new device; blocks the calling (session) thread. 1 = pair.
int ipd_mac_ask_pairing(const char *peer, const char *code) {
    NSString *p = [NSString stringWithUTF8String:peer];
    NSString *c = [NSString stringWithUTF8String:code];
    __block NSModalResponse r = NSAlertSecondButtonReturn;
    dispatch_sync(dispatch_get_main_queue(), ^{
        NSAlert *a = [NSAlert new];
        a.messageText = [NSString stringWithFormat:T(@"Pair with “%@”?", @"Сопрячь с «%@»?"), p];
        a.informativeText = [NSString stringWithFormat:T(@"Code: %@\n\nPair only if the iPad shows the same code.",
                                                         @"Код: %@\n\nСопрягайте, только если на iPad тот же код."), c];
        [a addButtonWithTitle:T(@"Pair", @"Сопрячь")];
        [a addButtonWithTitle:T(@"Cancel", @"Отмена")];
        [NSApp activateIgnoringOtherApps:YES];
        r = [a runModal];
    });
    return r == NSAlertFirstButtonReturn;
}

// ---------- power: screens sleeping, waking them, the lid (CLI and app mode) ----------
// Workspace notifications arrive on the main thread, which both modes run (NSApp / CFRunLoopRun).
static atomic_int gScreensAsleep, gSystemAsleep;

void ipd_mac_watch_power(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        atomic_store(&gScreensAsleep, CGDisplayIsAsleep(CGMainDisplayID()) ? 1 : 0);
        NSNotificationCenter *nc = NSWorkspace.sharedWorkspace.notificationCenter;
        [nc addObserverForName:NSWorkspaceScreensDidSleepNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
            atomic_store(&gScreensAsleep, 1);
        }];
        [nc addObserverForName:NSWorkspaceScreensDidWakeNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
            atomic_store(&gScreensAsleep, 0);
        }];
        [nc addObserverForName:NSWorkspaceWillSleepNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
            atomic_store(&gSystemAsleep, 1);
        }];
        [nc addObserverForName:NSWorkspaceDidWakeNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
            atomic_store(&gSystemAsleep, 0);
        }];
    });
}

int ipd_mac_screens_asleep(void) {
    return atomic_load(&gScreensAsleep) || atomic_load(&gSystemAsleep);
}

// Declaring user activity wakes sleeping screens, as a key press would (the lock screen may follow).
void ipd_mac_wake_screens(void) {
    IOPMAssertionID a;
    if (IOPMAssertionDeclareUserActivity(CFSTR("iPad Display: touch on the iPad"), kIOPMUserActiveLocal, &a) == kIOReturnSuccess)
        IOPMAssertionRelease(a);
}

int ipd_mac_lid_closed(void) {
    io_service_t root = IOServiceGetMatchingService(MACH_PORT_NULL, IOServiceMatching("IOPMrootDomain"));
    if (!root) return 0;
    CFTypeRef v = IORegistryEntryCreateCFProperty(root, CFSTR("AppleClamshellState"), kCFAllocatorDefault, 0);
    IOObjectRelease(root);
    int closed = v && CFGetTypeID(v) == CFBooleanGetTypeID() && CFBooleanGetValue(v);
    if (v) CFRelease(v);
    return closed;
}

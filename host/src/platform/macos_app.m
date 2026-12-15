// Menu-bar app mode of the macOS host: status item, pairing dialog, log file, launch at login.
// The CLI host uses none of this; it is used when the binary runs from "iPad Display Host.app".
#import <AppKit/AppKit.h>
#import <IOKit/IOKitLib.h>
#import <IOKit/pwr_mgt/IOPMLib.h>
#include <stdatomic.h>
#include <arpa/inet.h>
#import <ApplicationServices/ApplicationServices.h>
#import <ServiceManagement/ServiceManagement.h>

static BOOL ipd_ru(void) {
    NSString *lang = NSLocale.preferredLanguages.firstObject ?: @"en";
    return [lang hasPrefix:@"ru"];
}

static NSString *T(NSString *en, NSString *ru) { return ipd_ru() ? ru : en; }

static NSString *gLogPath;

// Rust side (macos.rs): knock on an iPad, pairing state, this computer's Bonjour id.
extern void ipd_rust_knock(const char *addr, uint16_t port, const char *name);
extern int ipd_rust_is_paired(const char *id);
extern void ipd_rust_my_id(char *buf, size_t len);
extern uint8_t ipd_rust_audio_mode(void);
extern void ipd_rust_set_audio_mode(uint8_t mode);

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

@interface IPDMenu : NSObject <NSMenuDelegate, NSNetServiceBrowserDelegate, NSNetServiceDelegate>
@property(strong) NSStatusItem *item;
@property(strong) NSMenuItem *status;
@property(strong) NSMenuItem *login;
@property(strong) NSMenuItem *permissions;
@property(strong) NSMenuItem *showOn;
@property(strong) NSMenuItem *soundIpad, *soundComputer;
@property(strong) NSNetServiceBrowser *browser;
@property(strong) NSMutableArray<NSNetService *> *ipads; // iPads announcing _ipad-display._tcp
@property(strong) NSMutableDictionary<NSString *, NSData *> *txt; // latest TXT record per iPad name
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
    self.showOn = [m addItemWithTitle:T(@"Show on iPad", @"Показать на iPad") action:nil keyEquivalent:@""];
    self.showOn.submenu = [NSMenu new];
    self.showOn.submenu.autoenablesItems = NO;
    [m addItem:NSMenuItem.separatorItem];
    // where the sound plays (the iPad has the same switch); kept for the next session too
    self.soundIpad = [m addItemWithTitle:T(@"Sound on iPad", @"Звук на iPad") action:@selector(soundToIpad) keyEquivalent:@""];
    self.soundIpad.target = self;
    self.soundComputer = [m addItemWithTitle:T(@"Sound on This Computer", @"Звук на компьютере") action:@selector(soundToComputer) keyEquivalent:@""];
    self.soundComputer.target = self;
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

    self.ipads = [NSMutableArray array];
    self.txt = [NSMutableDictionary dictionary];
    self.browser = [NSNetServiceBrowser new];
    self.browser.delegate = self;
    [self.browser searchForServicesOfType:@"_ipad-display._tcp." inDomain:@"local."];
}

// ---------- iPads on the network ----------

- (void)netServiceBrowser:(NSNetServiceBrowser *)b didFindService:(NSNetService *)s moreComing:(BOOL)more {
    for (NSNetService *o in self.ipads) if ([o.name isEqualToString:s.name]) return;
    [self.ipads addObject:s];
    s.delegate = self;
    [s resolveWithTimeout:5];   // the address, port and TXT record
    [s startMonitoring];        // the TXT record changes as the iPad connects and disconnects
}

- (void)netServiceBrowser:(NSNetServiceBrowser *)b didRemoveService:(NSNetService *)s moreComing:(BOOL)more {
    for (NSNetService *o in [self.ipads copy]) {
        if ([o.name isEqualToString:s.name]) { [o stopMonitoring]; [o stop]; [self.ipads removeObject:o]; [self.txt removeObjectForKey:o.name]; }
    }
}

// The TXT record changes with every connect and disconnect; NSNetService.TXTRecordData keeps the one from
// the resolve, so the latest is kept here.
- (void)netService:(NSNetService *)s didUpdateTXTRecordData:(NSData *)data {
    if (data) self.txt[s.name] = data;
}
- (void)netServiceDidResolveAddress:(NSNetService *)s {
    if (s.TXTRecordData && !self.txt[s.name]) self.txt[s.name] = s.TXTRecordData;
}

static NSString *txtValue(NSNetService *s, NSString *key) {
    NSData *txt = gMenu.txt[s.name] ?: s.TXTRecordData;
    NSData *v = txt ? [NSNetService dictionaryFromTXTRecordData:txt][key] : nil;
    return v ? [[NSString alloc] initWithData:v encoding:NSUTF8StringEncoding] : nil;
}

// First IPv4 address of a resolved service, as text.
static NSString *ipv4(NSNetService *s) {
    for (NSData *d in s.addresses) {
        const struct sockaddr *sa = d.bytes;
        if (d.length >= sizeof(struct sockaddr_in) && sa->sa_family == AF_INET) {
            char buf[INET_ADDRSTRLEN];
            if (inet_ntop(AF_INET, &((const struct sockaddr_in *)sa)->sin_addr, buf, sizeof buf)) return @(buf);
        }
    }
    return nil;
}

- (void)fillShowOn {
    NSMenu *sub = self.showOn.submenu;
    [sub removeAllItems];
    char me[64] = {0};
    ipd_rust_my_id(me, sizeof me);
    NSString *myId = @(me);
    NSArray *sorted = [self.ipads sortedArrayUsingComparator:^NSComparisonResult(NSNetService *x, NSNetService *y) { return [x.name compare:y.name]; }];
    for (NSNetService *s in sorted) {
        NSString *idHex = txtValue(s, @"id"), *at = txtValue(s, @"at"), *atName = txtValue(s, @"atn");
        BOOL here = at.length && myId.length && [at isEqualToString:myId];
        NSString *state;
        if (here) state = T(@"connected to this Mac", @"подключён к этому Mac");
        else if (at.length) state = [NSString stringWithFormat:T(@"connected to “%@”", @"подключён к «%@»"), atName.length ? atName : @"?"];
        else if (idHex) state = T(@"free", @"свободен");
        else state = nil; // an older app that does not tell
        NSMutableArray *parts = [NSMutableArray array];
        if (state) [parts addObject:state];
        if (idHex && !ipd_rust_is_paired(idHex.UTF8String)) [parts addObject:T(@"new", @"новый")];
        NSString *title = parts.count ? [NSString stringWithFormat:@"%@ — %@", s.name, [parts componentsJoinedByString:@" · "]] : s.name;
        NSMenuItem *it = [sub addItemWithTitle:title action:@selector(knock:) keyEquivalent:@""];
        it.target = self;
        it.representedObject = s;
        it.enabled = !here && ipv4(s) != nil && s.port > 0;
        it.state = here ? NSControlStateValueOn : NSControlStateValueOff;
    }
    if (sorted.count == 0) {
        NSMenuItem *none = [sub addItemWithTitle:T(@"No iPads on the network", @"Нет iPad в сети") action:nil keyEquivalent:@""];
        none.enabled = NO;
    }
}

- (void)knock:(NSMenuItem *)it {
    NSNetService *s = it.representedObject;
    NSString *addr = ipv4(s);
    if (!addr) return;
    ipd_rust_knock(addr.UTF8String, (uint16_t)s.port, s.name.UTF8String);
}

- (void)setConnected:(BOOL)on device:(NSString *)device link:(NSString *)link {
    self.connected = on;
    self.status.title = on ? [NSString stringWithFormat:T(@"Connected: %@ · %@", @"Подключён: %@ · %@"), device, link]
                           : T(@"Waiting for iPad", @"Ожидание iPad");
    self.item.button.appearsDisabled = !on;
}

- (void)setNote:(NSString *)msg {
    self.connected = NO;
    self.status.title = msg;
    self.item.button.appearsDisabled = YES;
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
    if (menu != self.item.menu) return;
    [self fillShowOn];
    for (NSNetService *s in self.ipads) if (!s.addresses.count) [s resolveWithTimeout:5]; // a late or failed resolve
    self.permissions.hidden = [self allGranted];
    BOOL ipad = ipd_rust_audio_mode() == 1;
    self.soundIpad.state = ipad ? NSControlStateValueOn : NSControlStateValueOff;
    self.soundComputer.state = ipad ? NSControlStateValueOff : NSControlStateValueOn;
    if (@available(macOS 13.0, *)) {
        self.login.state = SMAppService.mainAppService.status == SMAppServiceStatusEnabled ? NSControlStateValueOn : NSControlStateValueOff;
    } else {
        self.login.hidden = YES;
    }
}

- (void)soundToIpad { ipd_rust_set_audio_mode(1); }
- (void)soundToComputer { ipd_rust_set_audio_mode(0); }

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

/// state 0: waiting, 1: connected (device, link), 2: error (message in device), 3: knocking on device,
/// 4: device stayed with another computer, 5: device unreachable. Any thread.
void ipd_mac_set_status(int state, const char *device, const char *link) {
    NSString *d = device && *device ? [NSString stringWithUTF8String:device] : @"iPad";
    NSString *l = link ? [NSString stringWithUTF8String:link] : @"";
    dispatch_async(dispatch_get_main_queue(), ^{
        if (state == 2) [gMenu setError:d];
        else if (state == 3) [gMenu setNote:[NSString stringWithFormat:T(@"Knocking on %@…", @"Стучусь в %@…"), d]];
        else if (state == 4) [gMenu setNote:[NSString stringWithFormat:T(@"%@ stayed with another computer", @"%@ остался на другом компьютере"), d]];
        else if (state == 5) [gMenu setNote:[NSString stringWithFormat:T(@"%@ did not answer", @"%@ не отвечает"), d]];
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

#import "IPDHostPicker.h"
#import "IPDSecure.h"
#import "IPDIcons.h"
#import "IPDSleepTimer.h"

// An icon drawn by one of the IPDIcons functions, as a UIImage of s × s points.
static UIImage *iconImage(CGFloat s, void (^draw)(CGContextRef c)) {
    UIGraphicsBeginImageContextWithOptions(CGSizeMake(s, s), NO, 0);
    draw(UIGraphicsGetCurrentContext());
    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return img;
}

@interface IPDHostPicker () <UITableViewDataSource, UITableViewDelegate, NSNetServiceBrowserDelegate, NSNetServiceDelegate>
@end

@implementation IPDHostPicker {
    UILabel *_title, *_message, *_hint;
    UIButton *_keyboardButton, *_statsButton, *_speedButton;
    UITableView *_table;
    NSNetServiceBrowser *_browser;
    NSMutableArray<NSNetService *> *_services;
    NSNetService *_pending; // the one the user tapped, being resolved
}

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.backgroundColor = [UIColor colorWithWhite:0.12 alpha:0.94];
        self.layer.cornerRadius = 16;
        self.clipsToBounds = YES;
        _services = [NSMutableArray array];

        _title = [UILabel new];
        _title.text = @"iPad Display";
        _title.textColor = UIColor.whiteColor;
        _title.font = [UIFont systemFontOfSize:24 weight:UIFontWeightSemibold];
        [self addSubview:_title];

        // top right: keyboard (while connected) and the statistics overlay on / off
        const CGFloat s = 28;
        UIImage *kb = iconImage(s, ^(CGContextRef c) { ipd_icon_keyboard(c, s, UIColor.whiteColor.CGColor); });
        _keyboardButton = [UIButton buttonWithType:UIButtonTypeCustom];
        [_keyboardButton setImage:kb forState:UIControlStateNormal];
        _keyboardButton.accessibilityLabel = NSLocalizedString(@"Keyboard", nil);
        [_keyboardButton addTarget:self action:@selector(keyboardTapped) forControlEvents:UIControlEventTouchUpInside];
        _keyboardButton.hidden = YES;
        [self addSubview:_keyboardButton];
        UIImage *on = iconImage(s, ^(CGContextRef c) { ipd_icon_stats(c, s, UIColor.whiteColor.CGColor); });
        UIImage *off = iconImage(s, ^(CGContextRef c) { ipd_icon_stats(c, s, [UIColor colorWithWhite:1 alpha:0.35].CGColor); });
        _statsButton = [UIButton buttonWithType:UIButtonTypeCustom];
        [_statsButton setImage:off forState:UIControlStateNormal];
        [_statsButton setImage:on forState:UIControlStateSelected];
        _statsButton.accessibilityLabel = NSLocalizedString(@"Statistics", nil);
        [_statsButton addTarget:self action:@selector(statsTapped) forControlEvents:UIControlEventTouchUpInside];
        [self addSubview:_statsButton];
        // lit: low latency (a smaller stream the iPad decodes faster, a softer picture); dim: full sharpness
        UIImage *fast = iconImage(s, ^(CGContextRef c) { ipd_icon_speed(c, s, UIColor.whiteColor.CGColor); });
        UIImage *sharp = iconImage(s, ^(CGContextRef c) { ipd_icon_speed(c, s, [UIColor colorWithWhite:1 alpha:0.35].CGColor); });
        _speedButton = [UIButton buttonWithType:UIButtonTypeCustom];
        [_speedButton setImage:sharp forState:UIControlStateNormal];
        [_speedButton setImage:fast forState:UIControlStateSelected];
        _speedButton.accessibilityLabel = NSLocalizedString(@"Low latency", nil);
        [_speedButton addTarget:self action:@selector(speedTapped) forControlEvents:UIControlEventTouchUpInside];
        [self addSubview:_speedButton];

        _message = [UILabel new];
        _message.textColor = UIColor.lightGrayColor;
        _message.font = [UIFont systemFontOfSize:15];
        _message.numberOfLines = 2;
        [self addSubview:_message];

        _table = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
        _table.backgroundColor = UIColor.clearColor;
        _table.separatorColor = [UIColor colorWithWhite:1 alpha:0.12];
        _table.rowHeight = 56;
        _table.dataSource = self;
        _table.delegate = self;
        [self addSubview:_table];

        _hint = [UILabel new];
        _hint.text = NSLocalizedString(@"Connect a cable for the lowest latency.", nil);
        _hint.textColor = UIColor.grayColor;
        _hint.font = [UIFont systemFontOfSize:13];
        [self addSubview:_hint];
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.bounds.size.width, h = self.bounds.size.height, m = 24;
    const CGFloat b = 44; // touch area of the icons, right-aligned with the title row
    _statsButton.frame = CGRectMake(w - m - b + 8, 13, b, b);
    _speedButton.frame = CGRectMake(w - m - 2 * b + 8, 13, b, b);
    _keyboardButton.frame = CGRectMake(w - m - 3 * b + 8, 13, b, b);
    _title.frame = CGRectMake(m, 20, w - 2 * m - 3 * b, 30);
    _message.frame = CGRectMake(m, 54, w - 2 * m, 40);
    _hint.frame = CGRectMake(m, h - 36, w - 2 * m, 20);
    _table.frame = CGRectMake(0, 100, w, h - 100 - 44);
}

- (void)setMessage:(NSString *)message {
    _message.text = message;
}
- (NSString *)message { return _message.text; }

- (void)setStatsShown:(BOOL)shown {
    _statsShown = shown;
    _statsButton.selected = shown;
}

- (void)statsTapped {
    self.statsShown = !self.statsShown;
    if (self.onStats) self.onStats(self.statsShown);
}

- (void)setLowLatency:(BOOL)on {
    _lowLatency = on;
    _speedButton.selected = on;
}

- (void)speedTapped {
    self.lowLatency = !self.lowLatency;
    self.message = self.lowLatency ? NSLocalizedString(@"Low latency: a smaller picture the iPad decodes faster, a little softer.", nil)
                                   : NSLocalizedString(@"Full sharpness: the largest picture the iPad can decode.", nil);
    if (self.onLowLatency) self.onLowLatency(self.lowLatency);
}

- (void)setSleepMinutes:(int)minutes {
    _sleepMinutes = minutes;
    [_table reloadData];
}

static NSString *sleepLabel(int minutes) {
    if (minutes <= 0) return NSLocalizedString(@"Off", nil);
    if (minutes % 60 == 0) return [NSString stringWithFormat:NSLocalizedString(@"%d h", nil), minutes / 60];
    return [NSString stringWithFormat:NSLocalizedString(@"%d min", nil), minutes];
}

- (void)sleepTapped {
    self.sleepMinutes = ipd_sleep_next_choice(self.sleepMinutes);
    self.message = self.sleepMinutes
        ? [NSString stringWithFormat:NSLocalizedString(@"After %@ the iPad asks whether to go on; with no answer in %d s it disconnects and may lock.", nil), sleepLabel(self.sleepMinutes), IPD_SLEEP_WARN_S]
        : NSLocalizedString(@"Disconnect timer off.", nil);
    if (self.onSleepTimer) self.onSleepTimer(self.sleepMinutes);
}

- (void)keyboardTapped {
    if (self.onKeyboard) self.onKeyboard();
}

- (void)setConnected:(BOOL)connected {
    _connected = connected;
    _keyboardButton.hidden = !connected;
    [_table reloadData];
}

- (void)setConnectedName:(NSString *)name {
    _connectedName = [name copy];
    [_table reloadData];
}

#pragma mark - Bonjour

// Bonjour browsing only while the panel is on screen: during a session nothing reads the list, and the
// search keeps the iPad's radio busy (backlog 9). Opening the panel lists the computers again in ~1 s.
- (void)setHidden:(BOOL)hidden {
    if (hidden == self.hidden) return;
    [super setHidden:hidden];
    if (!self.foreground) return;
    if (hidden) [self stopBrowsing];
    else [self startBrowsing];
}

- (void)startBrowsing {
    [self stopBrowsing];
    _browser = [NSNetServiceBrowser new];
    _browser.delegate = self;
    [_browser searchForServicesOfType:@"_ipd-host._tcp." inDomain:@"local."];
}

- (void)stopBrowsing {
    [_browser stop];
    _browser = nil;
    for (NSNetService *s in _services) [s stop];
    [_services removeAllObjects];
    _pending = nil;
    [_table reloadData];
}

- (void)netServiceBrowser:(NSNetServiceBrowser *)b didFindService:(NSNetService *)s moreComing:(BOOL)more {
    // the same computer is reported once per network interface: list it once
    for (NSNetService *x in _services) if ([x.name isEqualToString:s.name]) { if (!more) [_table reloadData]; return; }
    [_services addObject:s];
    s.delegate = self;
    [s resolveWithTimeout:5]; // brings the TXT record (paired or not) and the address
    if (!more) [_table reloadData];
}

- (void)netServiceBrowser:(NSNetServiceBrowser *)b didRemoveService:(NSNetService *)s moreComing:(BOOL)more {
    [_services removeObject:s];
    if (!more) [_table reloadData];
}

- (void)netServiceDidResolveAddress:(NSNetService *)s {
    [_table reloadData];
    BOOL autoPick = !_pending && !self.connected && self.autoConnectName && [s.name isEqualToString:self.autoConnectName];
    if (s == _pending || autoPick) {
        BOOL byUser = s == _pending;
        _pending = nil;
        if (autoPick) self.autoConnectName = nil; // once
        if (self.onConnect) self.onConnect(s.hostName, (uint16_t)s.port, s.name, byUser);
    }
}

- (void)netService:(NSNetService *)s didNotResolve:(NSDictionary *)err {
    if (s == _pending) {
        _pending = nil;
        self.message = [NSString stringWithFormat:NSLocalizedString(@"Could not reach %@.", nil), s.name];
    }
}

- (BOOL)isPaired:(NSNetService *)s {
    NSData *txt = s.TXTRecordData;
    if (!txt) return NO;
    NSData *idData = [NSNetService dictionaryFromTXTRecordData:txt][@"id"];
    NSString *idHex = idData ? [[NSString alloc] initWithData:idData encoding:NSUTF8StringEncoding] : nil;
    return idHex && [IPDSecure.shared isTrustedKeyPrefix:idHex];
}

- (BOOL)hasPendingSelection { return _pending != nil; }

- (void)autoConnectIfVisible {
    if (_pending || !self.autoConnectName || self.connected) return;
    for (NSNetService *s in _services) {
        if (![s.name isEqualToString:self.autoConnectName]) continue;
        if (!s.hostName || s.port <= 0) {
            [s resolveWithTimeout:5];
        } else {
            self.autoConnectName = nil;
            if (self.onConnect) self.onConnect(s.hostName, (uint16_t)s.port, s.name, NO);
        }
        return;
    }
}

#pragma mark - table

- (NSInteger)numberOfSectionsInTableView:(UITableView *)t { return 2; }

- (NSInteger)tableView:(UITableView *)t numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return self.connected ? 2 : 1; // the disconnect timer, Disconnect
    return MAX((NSInteger)_services.count, 1);
}

- (UITableViewCell *)tableView:(UITableView *)t cellForRowAtIndexPath:(NSIndexPath *)ip {
    UITableViewCell *c = [t dequeueReusableCellWithIdentifier:@"c"] ?: [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:@"c"];
    c.backgroundColor = UIColor.clearColor;
    c.textLabel.font = [UIFont systemFontOfSize:19];
    c.detailTextLabel.textColor = UIColor.grayColor;
    c.selectionStyle = UITableViewCellSelectionStyleDefault;
    if (ip.section == 0 && ip.row == 0) {
        c.textLabel.text = NSLocalizedString(@"Disconnect timer", nil);
        c.textLabel.textColor = UIColor.whiteColor;
        c.detailTextLabel.text = sleepLabel(self.sleepMinutes);
        c.detailTextLabel.textColor = self.sleepMinutes ? [UIColor colorWithRed:0.3 green:0.85 blue:0.45 alpha:1] : UIColor.grayColor;
    } else if (ip.section == 0) {
        c.textLabel.text = NSLocalizedString(@"Disconnect", nil);
        c.textLabel.textColor = [UIColor colorWithRed:1 green:0.4 blue:0.4 alpha:1];
        c.detailTextLabel.text = nil;
    } else if (_services.count == 0) {
        c.textLabel.text = NSLocalizedString(@"Searching for computers…", nil);
        c.textLabel.textColor = UIColor.grayColor;
        c.detailTextLabel.text = nil;
        c.selectionStyle = UITableViewCellSelectionStyleNone;
    } else {
        NSNetService *s = _services[ip.row];
        c.textLabel.text = s.name;
        c.textLabel.textColor = UIColor.whiteColor;
        if (self.connected && [s.name isEqualToString:self.connectedName]) {
            c.detailTextLabel.text = NSLocalizedString(@"Connected", nil);
            c.detailTextLabel.textColor = [UIColor colorWithRed:0.3 green:0.85 blue:0.45 alpha:1];
        } else {
            c.detailTextLabel.text = s.TXTRecordData ? ([self isPaired:s] ? NSLocalizedString(@"Paired", nil) : NSLocalizedString(@"New", nil)) : nil;
        }
    }
    return c;
}

- (void)tableView:(UITableView *)t didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [t deselectRowAtIndexPath:ip animated:YES];
    if (ip.section == 0 && ip.row == 0) {
        [self sleepTapped];
        return;
    }
    if (ip.section == 0) {
        if (self.onDisconnect) self.onDisconnect();
        return;
    }
    if (ip.row >= (NSInteger)_services.count) return;
    NSNetService *s = _services[ip.row];
    self.autoConnectName = nil;
    NSNetService *old = _pending;
    _pending = nil;
    [old stop];
    self.message = [NSString stringWithFormat:NSLocalizedString(@"Connecting to %@…", nil), s.name];
    if (s.hostName && s.port > 0) {
        if (self.onConnect) self.onConnect(s.hostName, (uint16_t)s.port, s.name, YES);
    } else {
        _pending = s;
        s.delegate = self;
        [s resolveWithTimeout:5];
    }
}

@end

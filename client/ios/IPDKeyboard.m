#import "IPDKeyboard.h"

enum { MOD_CTRL = 1, MOD_SHIFT = 2, MOD_ALT = 4, MOD_CMD = 8,
       // by position, so one bar fits every computer: the host turns them into its own keys
       MOD_KEY2 = 16,  // next to Ctrl: Win/Super on Windows and Linux, ⌥ Option on a Mac
       MOD_KEY3 = 32 }; // the one after: Alt on Windows and Linux, ⌘ Command on a Mac
enum {
    HID_ENTER = 0x28, HID_ESC = 0x29, HID_BACKSPACE = 0x2A, HID_TAB = 0x2B, HID_SPACE = 0x2C,
    HID_RIGHT = 0x4F, HID_LEFT = 0x50, HID_DOWN = 0x51, HID_UP = 0x52,
};

// A character → the HID usage of the key it sits on (US positions; Russian ЙЦУКЕН letters map to the
// same keys, so Cmd + «с» is Cmd+C). Returns 0 if there is no such key.
static uint16_t hidForChar(unichar c, uint8_t *shift) {
    *shift = 0;
    switch (c) {
        case '!': *shift = 1; c = '1'; break;
        case '@': *shift = 1; c = '2'; break;
        case '#': *shift = 1; c = '3'; break;
        case '$': *shift = 1; c = '4'; break;
        case '%': *shift = 1; c = '5'; break;
        case '^': *shift = 1; c = '6'; break;
        case '&': *shift = 1; c = '7'; break;
        case '*': *shift = 1; c = '8'; break;
        case '(': *shift = 1; c = '9'; break;
        case ')': *shift = 1; c = '0'; break;
        case '_': *shift = 1; c = '-'; break;
        case '+': *shift = 1; c = '='; break;
        case '{': *shift = 1; c = '['; break;
        case '}': *shift = 1; c = ']'; break;
        case '|': *shift = 1; c = '\\'; break;
        case ':': *shift = 1; c = ';'; break;
        case '"': *shift = 1; c = '\''; break;
        case '<': *shift = 1; c = ','; break;
        case '>': *shift = 1; c = '.'; break;
        case '?': *shift = 1; c = '/'; break;
        case '~': *shift = 1; c = '`'; break;
    }
    if (c >= 'a' && c <= 'z') return 0x04 + (c - 'a');
    if (c >= 'A' && c <= 'Z') { *shift = 1; return 0x04 + (c - 'A'); }
    if (c >= '1' && c <= '9') return 0x1E + (c - '1');
    if (c == '0') return 0x27;
    switch (c) {
        case ' ': return HID_SPACE;
        case '-': return 0x2D; case '=': return 0x2E; case '[': return 0x2F; case ']': return 0x30;
        case '\\': return 0x31; case ';': return 0x33; case '\'': return 0x34; case '`': return 0x35;
        case ',': return 0x36; case '.': return 0x37; case '/': return 0x38;
    }
    static NSString *ru = @"йцукенгшщзхъфывапролджэячсмитьбюё";
    static NSString *us = @"qwertyuiop[]asdfghjkl;'zxcvbnm,.`";
    NSString *one = [NSString stringWithCharacters:&c length:1];
    NSString *lower = one.lowercaseString;
    NSRange r = [ru rangeOfString:lower];
    if (r.location != NSNotFound) {
        if (![lower isEqualToString:one]) *shift = 1;
        uint8_t ignored;
        return hidForChar([us characterAtIndex:r.location], &ignored);
    }
    return 0;
}

@implementation IPDKeyboard {
    __weak IPDClient *_client;
    uint8_t _mods; // one-shot modifiers from the bar
    UIToolbar *_bar;
    NSMutableDictionary<NSNumber *, UIButton *> *_modButtons;
}

- (instancetype)initWithClient:(IPDClient *)client {
    if ((self = [super initWithFrame:CGRectMake(0, 0, 1, 1)])) {
        _client = client;
        _autocorrectionType = UITextAutocorrectionTypeNo;
        _autocapitalizationType = UITextAutocapitalizationTypeNone;
        _spellCheckingType = UITextSpellCheckingTypeNo;
        _keyboardType = UIKeyboardTypeDefault;
        _modButtons = [NSMutableDictionary dictionary];
        [self buildBar];
    }
    return self;
}

// A bar key: a framed button, so keys are easy to tell apart and to hit.
- (UIBarButtonItem *)key:(NSString *)title tag:(NSInteger)tag width:(CGFloat)w {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setTitle:title forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont systemFontOfSize:19];
    b.frame = CGRectMake(0, 0, w, 38);
    b.layer.borderWidth = 1;
    b.layer.cornerRadius = 7;
    b.layer.borderColor = [UIColor colorWithWhite:0.55 alpha:1].CGColor;
    b.tag = tag;
    [b addTarget:self action:@selector(tapped:) forControlEvents:UIControlEventTouchUpInside];
    return [[UIBarButtonItem alloc] initWithCustomView:b];
}

- (UIBarButtonItem *)gap:(CGFloat)w {
    UIBarButtonItem *g = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemFixedSpace target:nil action:nil];
    g.width = w;
    return g;
}

- (void)buildBar {
    _bar = [[UIToolbar alloc] initWithFrame:CGRectMake(0, 0, 100, 52)];
    UIBarButtonItem *flex = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace target:nil action:nil];
    UIBarButtonItem *ctrl = [self key:@"ctrl" tag:1000 + MOD_CTRL width:62];
    UIBarButtonItem *key2 = [self key:@"⊞ (⌥)" tag:1000 + MOD_KEY2 width:80];
    UIBarButtonItem *key3 = [self key:@"alt (⌘)" tag:1000 + MOD_KEY3 width:88];
    _modButtons[@(MOD_CTRL)] = (UIButton *)ctrl.customView;
    _modButtons[@(MOD_KEY2)] = (UIButton *)key2.customView;
    _modButtons[@(MOD_KEY3)] = (UIButton *)key3.customView;
    CGFloat g = 10; // between keys of a group: a finger that slips lands on nothing
    _bar.items = @[[self key:@"esc" tag:HID_ESC width:58], [self gap:g], [self key:@"tab" tag:HID_TAB width:58], [self gap:24],
                   ctrl, [self gap:g], key2, [self gap:g], key3, flex,
                   [self key:@"←" tag:HID_LEFT width:56], [self gap:g], [self key:@"↑" tag:HID_UP width:56], [self gap:g],
                   [self key:@"↓" tag:HID_DOWN width:56], [self gap:g], [self key:@"→" tag:HID_RIGHT width:56],
                   flex, [self key:@"⌨︎ ✕" tag:-1 width:70]];
}

- (UIView *)inputAccessoryView { return _bar; }
- (BOOL)canBecomeFirstResponder { return YES; }
- (BOOL)shown { return self.isFirstResponder; }
- (void)show { [self becomeFirstResponder]; }
- (void)hide { [self resignFirstResponder]; }

- (void)tapped:(UIButton *)b {
    if (b.tag == -1) { [self hide]; return; }
    if (b.tag >= 1000) { // modifier: toggles, applies to the next key
        _mods ^= (uint8_t)(b.tag - 1000);
        [self refreshMods];
        return;
    }
    [self press:(uint16_t)b.tag shift:0];
}

- (void)refreshMods {
    [_modButtons enumerateKeysAndObjectsUsingBlock:^(NSNumber *m, UIButton *b, BOOL *stop) {
        BOOL on = (self->_mods & m.intValue) != 0;
        b.backgroundColor = on ? UIColor.orangeColor : nil;
        b.tintColor = on ? UIColor.whiteColor : nil;
    }];
}

- (void)press:(uint16_t)hid shift:(uint8_t)shift {
    [_client sendKey:hid modifiers:_mods | (shift ? MOD_SHIFT : 0)];
    [self resetMods];
}

- (void)resetMods {
    if (_mods) { _mods = 0; [self refreshMods]; } // one-shot
}

#pragma mark - UIKeyInput

- (BOOL)hasText { return YES; } // so Backspace always reaches us

- (void)insertText:(NSString *)text {
    if ([text isEqualToString:@"\n"]) { [self press:HID_ENTER shift:0]; return; }
    if ([text isEqualToString:@"\t"]) { [self press:HID_TAB shift:0]; return; }
    if (_mods && text.length == 1) { // a shortcut: send the key, not the character
        uint8_t shift;
        uint16_t hid = hidForChar([text characterAtIndex:0], &shift);
        if (hid) { [self press:hid shift:shift]; return; }
    }
    [_client sendKeyText:text];
    [self resetMods];
}

- (void)deleteBackward { [self press:HID_BACKSPACE shift:0]; }

@end

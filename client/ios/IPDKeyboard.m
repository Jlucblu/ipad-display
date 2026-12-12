#import "IPDKeyboard.h"

enum { MOD_CTRL = 1, MOD_SHIFT = 2, MOD_ALT = 4, MOD_CMD = 8 };
enum {
    HID_ENTER = 0x28, HID_ESC = 0x29, HID_BACKSPACE = 0x2A, HID_TAB = 0x2B, HID_SPACE = 0x2C,
    HID_RIGHT = 0x4F, HID_LEFT = 0x50, HID_DOWN = 0x51, HID_UP = 0x52,
};

// A character → the HID usage of the key it sits on (US positions; Russian ЙЦУКЕН letters map to the
// same keys, so Cmd + «с» is Cmd+C). Returns 0 if there is no such key.
static uint16_t hidForChar(unichar c, uint8_t *shift) {
    *shift = 0;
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
    NSMutableDictionary<NSNumber *, UIBarButtonItem *> *_modButtons;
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

- (UIBarButtonItem *)item:(NSString *)title tag:(NSInteger)tag {
    UIBarButtonItem *b = [[UIBarButtonItem alloc] initWithTitle:title style:UIBarButtonItemStylePlain target:self action:@selector(tapped:)];
    b.tag = tag;
    [b setTitleTextAttributes:@{NSFontAttributeName: [UIFont systemFontOfSize:20]} forState:UIControlStateNormal];
    return b;
}

- (void)buildBar {
    _bar = [[UIToolbar alloc] initWithFrame:CGRectMake(0, 0, 100, 48)];
    UIBarButtonItem *flex = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace target:nil action:nil];
    UIBarButtonItem *ctrl = [self item:@"ctrl" tag:1000 + MOD_CTRL], *alt = [self item:@"⌥" tag:1000 + MOD_ALT], *cmd = [self item:@"⌘" tag:1000 + MOD_CMD];
    _modButtons[@(MOD_CTRL)] = ctrl; _modButtons[@(MOD_ALT)] = alt; _modButtons[@(MOD_CMD)] = cmd;
    _bar.items = @[[self item:@"esc" tag:HID_ESC], [self item:@"tab" tag:HID_TAB], ctrl, alt, cmd, flex,
                   [self item:@"←" tag:HID_LEFT], [self item:@"↑" tag:HID_UP], [self item:@"↓" tag:HID_DOWN], [self item:@"→" tag:HID_RIGHT],
                   flex, [self item:@"⌨︎ ✕" tag:-1]];
}

- (UIView *)inputAccessoryView { return _bar; }
- (BOOL)canBecomeFirstResponder { return YES; }
- (BOOL)shown { return self.isFirstResponder; }
- (void)show { [self becomeFirstResponder]; }
- (void)hide { [self resignFirstResponder]; }

- (void)tapped:(UIBarButtonItem *)b {
    if (b.tag == -1) { [self hide]; return; }
    if (b.tag >= 1000) { // modifier: toggles, applies to the next key
        _mods ^= (uint8_t)(b.tag - 1000);
        [self refreshMods];
        return;
    }
    [self press:(uint16_t)b.tag shift:0];
}

- (void)refreshMods {
    [_modButtons enumerateKeysAndObjectsUsingBlock:^(NSNumber *m, UIBarButtonItem *b, BOOL *stop) {
        b.tintColor = (self->_mods & m.intValue) ? UIColor.orangeColor : nil;
    }];
}

- (void)press:(uint16_t)hid shift:(uint8_t)shift {
    [_client sendKey:hid modifiers:_mods | (shift ? MOD_SHIFT : 0)];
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
}

- (void)deleteBackward { [self press:HID_BACKSPACE shift:0]; }

@end

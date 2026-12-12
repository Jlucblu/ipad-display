// The iPad keyboard typing into the computer: text goes as characters, special keys and shortcuts as
// USB HID usages. A bar above the keyboard has Esc, Tab, one-shot Ctrl / Option / Cmd and arrows.
#import <UIKit/UIKit.h>
#import "IPDClient.h"

@interface IPDKeyboard : UIView <UIKeyInput>
- (instancetype)initWithClient:(IPDClient *)client;
@property (nonatomic, readonly) BOOL shown;
- (void)show;
- (void)hide;
// UITextInputTraits: no autocorrection or capitalization — keys go straight to the computer
@property (nonatomic) UITextAutocorrectionType autocorrectionType;
@property (nonatomic) UITextAutocapitalizationType autocapitalizationType;
@property (nonatomic) UITextSpellCheckingType spellCheckingType;
@property (nonatomic) UIKeyboardType keyboardType;
@end

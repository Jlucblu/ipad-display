// USB HID key codes (page 7) and KEY modifier bits (see PROTOCOL.md), shared by the keyboard bar and the
// view controller.
#pragma once

enum { MOD_CTRL = 1, MOD_SHIFT = 2, MOD_ALT = 4, MOD_CMD = 8,
       // by position, so one bar fits every computer: the host turns them into its own keys
       MOD_KEY2 = 16,  // next to Ctrl: Win/Super on Windows and Linux, ⌥ Option on a Mac
       MOD_KEY3 = 32 }; // the one after: Alt on Windows and Linux, ⌘ Command on a Mac
enum {
    HID_ENTER = 0x28, HID_ESC = 0x29, HID_BACKSPACE = 0x2A, HID_TAB = 0x2B, HID_SPACE = 0x2C,
    HID_RIGHT = 0x4F, HID_LEFT = 0x50, HID_DOWN = 0x51, HID_UP = 0x52,
};

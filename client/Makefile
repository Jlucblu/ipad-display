CC      := xcrun clang
SDK_IOS ?= $(abspath ../toolchain/iPhoneOS14.5.sdk)
BUILD   := build
CFLAGS  := -fobjc-arc -O2 -g -Wall -Wno-unused-parameter -Icommon -I../third_party/monocypher -Werror=unguarded-availability
MONO    := ../third_party/monocypher
DEPS    := common/IPDClient.m common/IPDClient.h common/IPDAudioPlayer.m common/IPDAudioPlayer.h \
           common/IPDSecure.m common/IPDSecure.h $(MONO)/monocypher.c
APP     := $(BUILD)/ios/Payload/IPadDisplay.app

all: ios viewer

# --- iPad (armv7s, iOS 10) ---
ios: $(BUILD)/IPadDisplay.ipa

ICON_STAMP := $(BUILD)/ios/.icons

# icons are drawn by a script (vector → PNG for every size)
$(ICON_STAMP): ios/icon/make_icon.swift
	@mkdir -p $(APP)
	xcrun swift ios/icon/make_icon.swift $(APP)
	@touch $@

$(APP)/IPadDisplay: ios/main.m ios/IPDTouchMouse.m ios/IPDTouchMouse.h ios/IPDHostPicker.m ios/IPDHostPicker.h ios/IPDKeyboard.m ios/IPDKeyboard.h $(DEPS)
	@mkdir -p $(APP)
	$(CC) -target armv7s-apple-ios10.0 -isysroot $(SDK_IOS) $(CFLAGS) -Iios ios/main.m ios/IPDTouchMouse.m ios/IPDHostPicker.m ios/IPDKeyboard.m common/IPDClient.m common/IPDAudioPlayer.m common/IPDSecure.m $(MONO)/monocypher.c -o $@ \
		-framework UIKit -framework Foundation -framework AVFoundation -framework CoreMedia -framework QuartzCore -framework CoreGraphics -framework AudioToolbox

$(APP)/Info.plist: ios/Info.plist
	@mkdir -p $(APP)
	plutil -convert binary1 -o $@ $<

STRINGS := $(APP)/en.lproj/Localizable.strings $(APP)/ru.lproj/Localizable.strings

$(APP)/%.lproj/Localizable.strings: ios/%.lproj/Localizable.strings
	@mkdir -p $(dir $@)
	plutil -convert binary1 -o $@ $<

$(BUILD)/IPadDisplay.ipa: $(APP)/IPadDisplay $(APP)/Info.plist $(ICON_STAMP) $(STRINGS)
	@if command -v ldid >/dev/null; then ldid -S $(APP)/IPadDisplay; else echo "warning: ldid not found, binary is not fake-signed"; fi
	rm -rf $(APP)/IPadDisplay.dSYM
	cd $(BUILD)/ios && rm -f ../IPadDisplay.ipa && zip -qr ../IPadDisplay.ipa Payload

# --- install over SSH (jailbroken iPad with OpenSSH + appinst) ---
# Point IPAD_SSH at your device: make install-ssh IPAD_SSH=root@<ipad-ip>
# or put "IPAD_SSH = root@<ipad-ip>" in client/install-ssh.local (git-ignored).
-include install-ssh.local
IPAD_SSH  ?= root@your-ipad
IPAD_PORT ?= 22
SSH_OPTS  := -q -o BatchMode=yes -o ConnectTimeout=10

install-ssh: $(BUILD)/IPadDisplay.ipa
	scp -O $(SSH_OPTS) -P $(IPAD_PORT) $< $(IPAD_SSH):/var/mobile/Downloads/IPadDisplay.ipa
	ssh $(SSH_OPTS) -p $(IPAD_PORT) $(IPAD_SSH) appinst /var/mobile/Downloads/IPadDisplay.ipa

# --- test receiver for the Mac ---
viewer: $(BUILD)/ipd-viewer

$(BUILD)/ipd-viewer: macos-viewer/main.m $(DEPS)
	@mkdir -p $(BUILD)
	$(CC) -target $(shell uname -m)-apple-macos12.0 $(CFLAGS) macos-viewer/main.m common/IPDClient.m common/IPDAudioPlayer.m common/IPDSecure.m $(MONO)/monocypher.c -o $@ \
		-framework Cocoa -framework AVFoundation -framework CoreMedia -framework QuartzCore -framework AudioToolbox

clean:
	rm -rf $(BUILD)

.PHONY: all ios viewer clean install-ssh

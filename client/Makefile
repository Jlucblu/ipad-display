CC      := xcrun clang
SDK_IOS ?= $(abspath ../toolchain/iPhoneOS14.5.sdk)
BUILD   := build
OPUS    := ../third_party/opus
CFLAGS  := -fobjc-arc -O2 -g -Wall -Wno-unused-parameter -Icommon -I../third_party/monocypher -I$(OPUS)/include -Werror=unguarded-availability
MONO    := ../third_party/monocypher
DEPS    := common/IPDBytes.h common/IPDClient.m common/IPDClient.h common/IPDAudioPlayer.m common/IPDAudioPlayer.h \
           common/IPDSecure.m common/IPDSecure.h common/IPDReassembly.c common/IPDReassembly.h \
           common/IPDInput.c common/IPDInput.h common/IPDAudioDecode.c common/IPDAudioDecode.h common/IPDJitter.c common/IPDDial.c common/IPDJitter.h ios/IPDSleepTimer.c ios/IPDSleepTimer.h ios/IPDGesture.c ios/IPDGesture.h $(MONO)/monocypher.c
APP     := $(BUILD)/ios/Payload/IPadDisplay.app

all: ios viewer

# --- libopus (vendored, third_party/opus): system audio from the host; built once per target ---
OPUS_SRC := $(wildcard $(OPUS)/src/*.c $(OPUS)/celt/*.c $(OPUS)/silk/*.c $(OPUS)/silk/float/*.c)
OPUS_DEF := -O2 -w -DOPUS_BUILD -DUSE_ALLOCA -DHAVE_LRINTF -DHAVE_LRINT -I$(OPUS)/include -I$(OPUS)/celt -I$(OPUS)/silk -I$(OPUS)/silk/float -I$(OPUS)/src
IOS_T    := -target armv7s-apple-ios10.0 -isysroot $(SDK_IOS)
MAC_T    := -target $(shell uname -m)-apple-macos12.0

$(BUILD)/ios/opus/%.o: $(OPUS)/%.c
	@mkdir -p $(dir $@)
	@$(CC) $(IOS_T) $(OPUS_DEF) -c $< -o $@
$(BUILD)/mac/opus/%.o: $(OPUS)/%.c
	@mkdir -p $(dir $@)
	@$(CC) $(MAC_T) $(OPUS_DEF) -c $< -o $@
$(BUILD)/ios/libopus.a: $(OPUS_SRC:$(OPUS)/%.c=$(BUILD)/ios/opus/%.o)
	xcrun libtool -static -o $@ $^
$(BUILD)/mac/libopus.a: $(OPUS_SRC:$(OPUS)/%.c=$(BUILD)/mac/opus/%.o)
	xcrun libtool -static -o $@ $^

# --- iPad (armv7s, iOS 10) ---
ios: $(BUILD)/IPadDisplay.ipa

ICON_STAMP := $(BUILD)/ios/.icons

# icons are drawn by a script (vector → PNG for every size)
$(ICON_STAMP): ios/icon/make_icon.swift
	@mkdir -p $(APP)
	xcrun swift ios/icon/make_icon.swift $(APP)
	@touch $@

$(APP)/IPadDisplay: ios/main.m ios/IPDTouchMouse.m ios/IPDTouchMouse.h ios/IPDHostPicker.m ios/IPDHostPicker.h ios/IPDKeyboard.m ios/IPDKeyboard.h ios/IPDIcons.c ios/IPDIcons.h $(DEPS) $(BUILD)/ios/libopus.a
	@mkdir -p $(APP)
	$(CC) $(IOS_T) $(CFLAGS) -Iios ios/main.m ios/IPDTouchMouse.m ios/IPDHostPicker.m ios/IPDKeyboard.m ios/IPDIcons.c ios/IPDSleepTimer.c ios/IPDGesture.c common/IPDClient.m common/IPDAudioPlayer.m common/IPDSecure.m common/IPDReassembly.c common/IPDInput.c common/IPDAudioDecode.c common/IPDJitter.c common/IPDDial.c $(MONO)/monocypher.c $(BUILD)/ios/libopus.a -o $@ \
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

# --- decode time of the iPad (backlog 10.1): a command-line tool to run over SSH, see tools/decode_bench.m ---
decode-bench: $(BUILD)/decode-bench
$(BUILD)/decode-bench: tools/decode_bench.m
	@mkdir -p $(BUILD)
	$(CC) $(IOS_T) -fobjc-arc -O2 -Wall tools/decode_bench.m -o $@ -framework Foundation -framework VideoToolbox -framework CoreMedia -framework CoreVideo
	@if command -v ldid >/dev/null; then ldid -S $@; fi

# --- the client's icons rendered on the Mac, to look at them: build/icons.png ---
icons-preview: ios/IPDIcons.c ios/IPDIcons.h tests/icons_preview.c
	@mkdir -p $(BUILD)
	xcrun clang -std=c11 -Wall -Wextra -Iios tests/icons_preview.c ios/IPDIcons.c -framework CoreGraphics -framework ImageIO -framework CoreFoundation -o $(BUILD)/icons_preview
	$(BUILD)/icons_preview $(BUILD)/icons.png

# --- test receiver for the Mac ---
viewer: $(BUILD)/ipd-viewer

$(BUILD)/ipd-viewer: macos-viewer/main.m $(DEPS) $(BUILD)/mac/libopus.a
	@mkdir -p $(BUILD)
	$(CC) $(MAC_T) $(CFLAGS) macos-viewer/main.m common/IPDClient.m common/IPDAudioPlayer.m common/IPDSecure.m common/IPDReassembly.c common/IPDInput.c common/IPDAudioDecode.c common/IPDJitter.c common/IPDDial.c $(MONO)/monocypher.c $(BUILD)/mac/libopus.a -o $@ \
		-framework Cocoa -framework AVFoundation -framework CoreMedia -framework QuartzCore -framework AudioToolbox

# --- tests (on the Mac, under AddressSanitizer + UBSan; ASan reports exit with 86) ---
TEST_FLAGS := -std=c11 -O1 -g -Wall -Wextra -Wno-unused-parameter -Icommon -fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer

test: $(BUILD)/test_reassembly $(BUILD)/test_input $(BUILD)/test_seal $(BUILD)/test_audio $(BUILD)/test_jitter $(BUILD)/test_icons $(BUILD)/test_dial $(BUILD)/test_sleep $(BUILD)/test_gesture
	ASAN_OPTIONS=exitcode=86:detect_leaks=0 $(BUILD)/test_reassembly $(T)
	ASAN_OPTIONS=exitcode=86:detect_leaks=0 $(BUILD)/test_input
	ASAN_OPTIONS=exitcode=86:detect_leaks=0 $(BUILD)/test_audio
	ASAN_OPTIONS=exitcode=86:detect_leaks=0 $(BUILD)/test_jitter
	$(BUILD)/test_seal
	$(BUILD)/test_icons
	$(BUILD)/test_dial
	ASAN_OPTIONS=exitcode=86:detect_leaks=0 $(BUILD)/test_sleep
	ASAN_OPTIONS=exitcode=86:detect_leaks=0 $(BUILD)/test_gesture

$(BUILD)/test_gesture: tests/test_gesture.c ios/IPDGesture.c ios/IPDGesture.h
	@mkdir -p $(BUILD)
	$(CC) $(TEST_FLAGS) -Iios tests/test_gesture.c ios/IPDGesture.c -o $@

$(BUILD)/test_seal: tests/test_seal.m common/IPDSecure.m common/IPDSecure.h
	@mkdir -p $(BUILD)
	$(CC) -fobjc-arc -O1 -g -Wall -Icommon -I$(MONO) tests/test_seal.m common/IPDSecure.m $(MONO)/monocypher.c -framework Foundation -o $@

$(BUILD)/test_audio: tests/test_audio.c common/IPDAudioDecode.c common/IPDAudioDecode.h $(BUILD)/mac/libopus.a
	@mkdir -p $(BUILD)
	$(CC) $(TEST_FLAGS) -I$(OPUS)/include tests/test_audio.c common/IPDAudioDecode.c $(BUILD)/mac/libopus.a -o $@

$(BUILD)/test_dial: tests/test_dial.c common/IPDDial.c common/IPDDial.h
	@mkdir -p $(BUILD)
	$(CC) -std=c11 -O1 -g -Wall -Icommon tests/test_dial.c common/IPDDial.c -o $@

$(BUILD)/test_sleep: tests/test_sleep.c ios/IPDSleepTimer.c ios/IPDSleepTimer.h
	@mkdir -p $(BUILD)
	$(CC) $(TEST_FLAGS) -Iios tests/test_sleep.c ios/IPDSleepTimer.c -o $@

$(BUILD)/test_icons: tests/test_icons.c ios/IPDIcons.c ios/IPDIcons.h
	@mkdir -p $(BUILD)
	$(CC) -std=c11 -O1 -g -Wall -Iios tests/test_icons.c ios/IPDIcons.c -framework CoreGraphics -o $@

$(BUILD)/test_jitter: tests/test_jitter.c common/IPDJitter.c common/IPDJitter.h
	@mkdir -p $(BUILD)
	$(CC) $(TEST_FLAGS) tests/test_jitter.c common/IPDJitter.c -o $@

$(BUILD)/test_input: tests/test_input.c common/IPDInput.c common/IPDInput.h
	@mkdir -p $(BUILD)
	$(CC) $(TEST_FLAGS) tests/test_input.c common/IPDInput.c -o $@

$(BUILD)/test_reassembly: tests/test_reassembly.c common/IPDReassembly.c common/IPDReassembly.h
	@mkdir -p $(BUILD)
	$(CC) $(TEST_FLAGS) tests/test_reassembly.c common/IPDReassembly.c -o $@

clean:
	rm -rf $(BUILD)

.PHONY: all ios viewer clean install-ssh test icons-preview decode-bench

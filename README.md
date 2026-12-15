# ipad-display

Use an old iPad as a low-latency USB second monitor.

**Stack:** Rust host with per-OS adapters (macOS: `CGVirtualDisplay` + ScreenCaptureKit + VideoToolbox H.264 + CGEvent + Core Audio tap),
transport over usbmuxd, Objective-C client for iOS 10 (`AVSampleBufferDisplayLayer`, RemoteIO).
Host status: macOS ✅ · Linux (GNOME on Wayland) ✅ · Windows — planned.

## Tested on

- **iPad 4** (`iPad3,6`, A6X), iOS 10.3.4
- **MacBook Pro 13" 2020** (Intel), macOS 26.7, Xcode 26.6

Measured latency (capture → display): ~3–9 ms at 1664×1248 @ 60 fps.

## iPad setup (iOS 10.3.x)

1. Install the [socket](https://github.com/staturnzz/socket) jailbreak IPA with [Sideloadly](https://sideloadly.io), trust the profile, run **Jailbreak**
   (re-run after every reboot).
2. In Zebra add `https://cydia.akemi.ai/` and install [AppSync Unified](https://github.com/akemin-dayo/AppSync).

## Build

Requires Xcode, Rust, `ldid`, `libimobiledevice`, `ideviceinstaller`, and `iPhoneOS14.5.sdk`
from [theos/sdks](https://github.com/theos/sdks) in `toolchain/`.

```sh
brew install rust ldid libimobiledevice ideviceinstaller
(cd host && cargo build --release)
(cd client && make)
```

## Install & run

```sh
idevicepair pair
ideviceinstaller install client/build/IPadDisplay.ipa
```

Or over the network on a jailbroken iPad with OpenSSH (key login) and `appinst`:
`make -C client install-ssh IPAD_SSH=root@<ipad-ip>`.

**Mac host as a menu-bar app** (recommended):

```sh
SIGN_ID="<code signing identity>" host/macos/make-app.sh --install
```

This builds **iPad Display Host.app**, copies it to `/Applications` and opens it. It lives in the menu bar
(status, log, open at login, quit) and asks for Screen Recording and Accessibility on first launch;
System Audio Recording is asked on the first connection. Pairing codes are confirmed in a dialog.
Log: `~/Library/Logs/ipad-display/host.log`. Sign with a certificate from your keychain (a self-signed
"Code Signing" certificate is enough): without `SIGN_ID` the app is signed ad hoc and macOS asks for the
permissions again after every rebuild.

Or run the host in a terminal (the terminal then needs those permissions):

```sh
host/target/release/ipd-host
```

Open **iPad Display** on the iPad. The host reconnects automatically.

**Sound** plays on the iPad (the Mac is muted while it is connected); `--audio computer` keeps it on the Mac.

**Wi-Fi:** use a 5 GHz network if you can (on 2.4 GHz the iPad's Bluetooth and Wi-Fi share the radio). Video and audio travel over encrypted UDP with FEC (capped at 12 Mbit/s, `--wifi-bitrate`). The host listens on port 47801 and announces itself over Bonjour; pick the computer in the menu on
the iPad (it opens on its own when not connected, or with a three-finger hold). The cable always wins when
plugged in. The first time, both sides show a six-digit code: if it
matches, tap **Allow** on the iPad and **Pair** on the Mac (in a terminal: answer `y`, or start the host with `--pair`).
After that the pair reconnects without asking. Network traffic is encrypted (X25519 + XChaCha20-Poly1305,
[Monocypher](https://monocypher.org)); USB stays in the clear.

**Gestures:** tap — click (double tap — double click) · drag — drag · long press — hold the left button · two-finger tap — right click ·
two-finger pan — scroll · three-finger tap — switch sound between iPad and computer · three-finger hold — menu (computers, keyboard, disconnect) · three-finger swipe — like the trackpad: ←/→ desktops, ↑ Mission Control, ↓ App Exposé.

**Keyboard:** menu → Keyboard. Text is typed as characters; the bar adds Esc, Tab, arrows and one-shot
modifiers by position, the same on every computer: **ctrl**, **⊞ (⌥)** — Win/Super on Windows and Linux,
Option on a Mac — and **alt (⌘)** — Alt on Windows and Linux, Command on a Mac.

**Limitations:** the A6X decoder handles H.264 up to level 4.2, so the default stream is 1664×1248
(native 2048×1536 goes black). `CGVirtualDisplay` is a private macOS API. System audio capture needs macOS 14.2+.

## Linux host (GNOME on Wayland)

Uses Mutter's own D-Bus APIs (virtual monitor, input), PipeWire for capture and GStreamer for H.264
(NVENC on NVIDIA, VA-API on AMD/Intel, x264 otherwise; `IPD_ENCODER=nv|va|x264` picks one). No root and no portal dialogs; the iPad connects over Wi-Fi.

```sh
sudo apt install libpipewire-0.3-dev libspa-0.2-dev gstreamer1.0-plugins-bad gstreamer1.0-plugins-ugly gstreamer1.0-pipewire
(cd host && cargo build --release)
host/target/release/ipd-host --pair     # --pair: accept new iPads without asking in the terminal
```

The iPad's monitor appears to the right of the others at 200%; arrange it in Settings → Displays.
If GNOME's text scaling is above 100%, the default size grows by it so apps get the same room as from a Mac.
Three-finger swipes: ←/→ workspaces, ↑ overview, ↓ app grid.

## Backlog

What has been done and what is next: [BACKLOG.md](BACKLOG.md). Possible future directions (other iPads,
iPhone, App Store, Android): [ROADMAP.md](ROADMAP.md).

## Links

- [socket](https://github.com/staturnzz/socket) — iOS 10 jailbreak for 32-bit devices
- [AppSync Unified](https://github.com/akemin-dayo/AppSync)
- [Sideloadly](https://sideloadly.io)

## License

[MIT](LICENSE)

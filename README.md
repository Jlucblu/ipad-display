# ipad-display

Use an old iPad as a low-latency USB second monitor.

**Stack:** Rust host with per-OS adapters (macOS: `CGVirtualDisplay` + ScreenCaptureKit + VideoToolbox H.264 + CGEvent),
transport over usbmuxd, Objective-C client for iOS 10 (`AVSampleBufferDisplayLayer`).
Host status: macOS ✅ · Windows, Linux — planned.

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

Open **iPad Display** on the iPad, then on the Mac:

```sh
host/target/release/ipd-host
```

Grant Screen Recording and Accessibility to the terminal when asked. The host reconnects automatically.

**Gestures:** tap — click (double tap — double click) · drag — drag · long press or two-finger tap — right click ·
two-finger pan — scroll.

**Limitations:** the A6X decoder handles H.264 up to level 4.2, so the default stream is 1664×1248
(native 2048×1536 goes black). `CGVirtualDisplay` is a private macOS API.

## Links

- [socket](https://github.com/staturnzz/socket) — iOS 10 jailbreak for 32-bit devices
- [AppSync Unified](https://github.com/akemin-dayo/AppSync)
- [Sideloadly](https://sideloadly.io)

## License

[MIT](LICENSE)

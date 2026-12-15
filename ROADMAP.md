# Roadmap: beyond the iPad 4

Possible future directions, not commitments. Current work and bugs live in [BACKLOG.md](BACKLOG.md).

Today the app is built for one device: the iPad 4 (A6X, iOS 10). The client is a 32-bit (`armv7s`),
iPad-only build for iOS 10+, installed with AppSync on a jailbroken device; the host ignores the
client's screen and always creates a 1024×768 pt (4:3) display streamed within H.264 level 4.2
(1664×1248, the A6X decoder's limit). The protocol itself is platform-neutral (H.264, PCM, X25519 +
XChaCha20-Poly1305), so other clients are possible without changing the hosts.

Who can use it now: the iPad 4, and the rare 64-bit iPads still on iOS 10 (iPad Air, Air 2, mini 2–4,
first iPad Pros, iPad 5th gen) — 32-bit apps stop running on iOS 11.

The real limit is testing: the only device at hand is an iPad 4. Other sizes and iOS versions can be
checked in the Xcode iOS simulator; HEVC, iPhones and Android need real devices.

## Tasks

Estimates are in working sessions (one session ≈ one long day of this project).

| # | Task | Size | Risk | How to test |
|---|---|---|---|---|
| 1 | **Universal build (arm64 + armv7s)**, drop the `armv7` device requirement. Runs on every iPad with iOS 10–18. | 1–2 h | low | iPad 4 (nothing broke), simulator |
| 2 | **Simulator build** (Makefile target with the Xcode SDK) for testing tasks 3–5 without devices. | 1–2 h | low | — |
| 3 | **Client capabilities in HELLO**: screen scale, decoder limit (max size / fps / level), codecs. Optional fields: old clients and hosts keep working. | 1–2 h | low | iPad 4 + simulator |
| 4 | **Host fits the display to the client**: aspect ratio and size in points from the client's screen, stream size within its decoder limit. Shared logic plus the macOS side (`CGVirtualDisplay` modes; the HiDPI handling is tuned for 1024×768 and WindowServer is touchy). | ~1 session | medium | iPad 4 unchanged; other sizes in the simulator |
| 4L | The same on Linux (Mutter virtual monitor size). | small | low | Linux machine |
| 5 | **iPhone and an adaptive UI**: host picker, keyboard bar, safe areas (`safeAreaInsets` with availability checks). | ½ session | medium | simulator only |
| 6 | **HEVC** for newer devices: VideoToolbox HEVC on the Mac, decoding on A9+ with iOS 11+. | ½ session | medium | not testable on the iPad 4 |
| 7 | **Install without a jailbreak**: guide for Sideloadly / AltStore with one's own Apple ID (free: re-sign every 7 days; paid: 1 year). | 1 h | — | — |
| 8 | **TestFlight / App Store**: Xcode project, signing, store listing, privacy policy, review. Needs a paid developer account. | 1–2 sessions + review time | medium | — |
| 9 | **Android client**: MediaCodec, AudioTrack, NSD (Bonjour), Monocypher, gestures, UDP with FEC/NACK; Wi-Fi first, USB later. | 3–5 sessions | high | needs an Android tablet |

## Suggested order

1. Tasks 1–4 (about one long session): the app installs on any iPad with iOS 10–18, the picture fits
   its screen and decoder, and the iPad 4 behaves exactly as today.
2. Then as needed: 5 (iPhone), 7 (other people installing it).
3. Only with real users and devices: 6, 8, 9.

## Linux hosts beyond GNOME

Today the Linux host needs **GNOME on Wayland**: the virtual monitor (`ScreenCast.RecordVirtual`), input
(`RemoteDesktop`), monitor layout (`DisplayConfig`) and sleep/lock (`ScreenSaver`, `PowerSaveMode`)
all go through Mutter's own D-Bus APIs. Tested on GNOME 50 (Ubuntu 26.04) only. The GPU is not a
requirement: the encoder is picked at run time — NVENC (NVIDIA), VA-API (AMD/Intel), x264 (CPU).

Other ties: layout switching for typed text uses GNOME's Super+Space and `gsettings`; emoji go through
Ctrl+Shift+U (GTK/IBus; Qt apps without IBus may not take it); three-finger swipes map to GNOME
shortcuts; audio muting uses `wpctl` (WirePlumber); the cable needs `usbmuxd`; H.264 encoders in
GStreamer differ by distribution (Fedora: RPM Fusion); the host is built with `cargo`, no package.

| # | Task | Size | Risk | How to test |
|---|---|---|---|---|
| L1 | **Dependency check at start-up**: desktop (GNOME/Wayland), Mutter APIs, PipeWire, GStreamer elements, `usbmuxd` — say what is missing and how to install it instead of failing midway. | 1–2 h | low | this laptop, a VM |
| L2 | **NVENC only where it can work**: choose it only when OpenGL runs on the NVIDIA card (hybrid laptops rendering on the iGPU would fail first, then fall back to VA-API). | 1 h | low | hybrid laptop in iGPU mode |
| L3 | **Other GNOME versions and distributions**: Ubuntu 24.04 (GNOME 46), Fedora, Debian 12 (GNOME 43). | ½ session | medium | VMs / live USB (VMs: x264 only) |
| L4 | **Portal back end** (`xdg-desktop-portal` ScreenCast with the VIRTUAL source type + RemoteDesktop): one path for KDE Plasma and GNOME. The portal asks the user once on first connection. | 1–2 sessions | medium | KDE machine or VM |
| L5 | **wlroots compositors** (Sway: `create_output`; Hyprland: `hyprctl output create headless`): capture through PipeWire, input through the virtual-pointer / virtual-keyboard protocols. | 1–2 sessions | medium | Sway/Hyprland VM |
| L6 | **X11 desktops** (XFCE, Cinnamon, MATE, GNOME on X11): only with the `evdi` kernel module (DisplayLink; root, DKMS). | 2+ sessions | high | X11 machine |
| L7 | **Packages** (.deb, Flatpak or AppImage) with the dependencies declared. | ½–1 session | medium | clean installs |

Suggested order: L1 and L2 (cheap, fewer dead ends for other people), then L3, then L4 (biggest reach:
KDE). L5–L7 only with users who need them.

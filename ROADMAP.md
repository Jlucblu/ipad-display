# Roadmap

Possible future directions, not commitments. Current work and bugs live in [BACKLOG.md](BACKLOG.md).
Estimates are in working sessions (one session ≈ one long day of this project).

## Where things stand

| Part | Today | Main limit |
|---|---|---|
| **Client** (iOS) | iPad 4 (A6X, iOS 10): 32-bit (`armv7s`), iPad-only, installed with AppSync on a jailbroken device | runs only on the iPad 4 and the rare 64-bit iPads still on iOS 10 (32-bit apps stop on iOS 11) |
| **Protocol** | platform-neutral: H.264, PCM, X25519 + XChaCha20-Poly1305 | the host ignores the client's screen: always a 1024×768 pt (4:3) display, streamed within H.264 level 4.2 (1664×1248, the A6X decoder's limit) |
| **macOS host** | menu-bar app; `CGVirtualDisplay`, ScreenCaptureKit, VideoToolbox | `CGVirtualDisplay` is a private API |
| **Linux host** | GNOME on Wayland only (Mutter's D-Bus APIs: virtual monitor, input, monitor layout, sleep/lock); tested on GNOME 50. Encoder picked at run time: NVENC (NVIDIA), VA-API (AMD/Intel), x264 (CPU) — no GPU vendor required | KDE, wlroots compositors and X11 desktops are not supported |
| **Windows host** | not started (see BACKLOG) | — |

Linux also depends on: GNOME's Super+Space and `gsettings` (layout switching for typed text);
Ctrl+Shift+U (emoji; GTK/IBus — Qt apps without IBus may not take it); GNOME shortcuts for the
three-finger swipes; `wpctl` (WirePlumber) for muting; `usbmuxd` for the cable; GStreamer's H.264
encoders, which differ by distribution (Fedora: RPM Fusion). It is built with `cargo`; no package.

The real limit is testing: the only device at hand is an iPad 4. Other sizes and iOS versions can be
checked in the Xcode iOS simulator; HEVC, iPhones and Android need real devices; other Linux desktops
need VMs or spare machines (VMs: x264 only).

## Tasks

### Client (iOS)

| # | Task | Size | Risk | How to test |
|---|---|---|---|---|
| C1 | **Universal build (arm64 + armv7s)**, drop the `armv7` device requirement. Runs on every iPad with iOS 10–18. | 1–2 h | low | iPad 4 (nothing broke), simulator |
| C2 | **Simulator build** (Makefile target with the Xcode SDK) for testing without devices. | 1–2 h | low | — |
| C3 | **iPhone and an adaptive UI**: host picker, keyboard bar, safe areas (`safeAreaInsets` with availability checks). | ½ session | medium | simulator only |
| C4 | **HEVC decoding** on A9+ with iOS 11+ (pairs with M2). | ¼ session | medium | not testable on the iPad 4 |

### Protocol and shared host logic

| # | Task | Size | Risk | How to test |
|---|---|---|---|---|
| P1 | **Client capabilities in HELLO**: screen scale, decoder limit (max size / fps / level), codecs. Optional fields: old clients and hosts keep working. | 1–2 h | low | iPad 4 + simulator |
| P2 | **Host fits the display to the client**: aspect ratio and size in points from the client's screen, stream size within its decoder limit (shared logic; each host then applies it: M1, L1). | ½ session | low | iPad 4 unchanged; other sizes in the simulator |

### macOS host

| # | Task | Size | Risk | How to test |
|---|---|---|---|---|
| M1 | **Display size from P2** (`CGVirtualDisplay` modes; the HiDPI handling is tuned for 1024×768 and WindowServer is touchy). | ½ session | medium | simulator sizes |
| M2 | **HEVC encoding** with VideoToolbox (pairs with C4). | ¼ session | medium | needs an A9+ iPad |

### Linux host

| # | Task | Size | Risk | How to test |
|---|---|---|---|---|
| L1 | **Display size from P2** (Mutter virtual monitor size). | small | low | this laptop |
| L2 | **Dependency check at start-up**: desktop (GNOME/Wayland), Mutter APIs, PipeWire, GStreamer elements, `usbmuxd` — say what is missing and how to install it instead of failing midway. | 1–2 h | low | this laptop, a VM |
| L3 | **NVENC only where it can work**: choose it only when OpenGL runs on the NVIDIA card (a hybrid laptop rendering on the iGPU would fail first, then fall back to VA-API). | 1 h | low | hybrid laptop in iGPU mode |
| L4 | **Other GNOME versions and distributions**: Ubuntu 24.04 (GNOME 46), Fedora, Debian 12 (GNOME 43). | ½ session | medium | VMs / live USB |
| L5 | **Portal back end** (`xdg-desktop-portal` ScreenCast with the VIRTUAL source type + RemoteDesktop): one path for KDE Plasma and GNOME. The portal asks the user once on first connection. | 1–2 sessions | medium | KDE machine or VM |
| L6 | **wlroots compositors** (Sway: `create_output`; Hyprland: `hyprctl output create headless`): capture through PipeWire, input through the virtual-pointer / virtual-keyboard protocols. | 1–2 sessions | medium | Sway/Hyprland VM |
| L7 | **X11 desktops** (XFCE, Cinnamon, MATE, GNOME on X11): only with the `evdi` kernel module (DisplayLink; root, DKMS). | 2+ sessions | high | X11 machine |

### Distribution

| # | Task | Size | Risk | How to test |
|---|---|---|---|---|
| D1 | **Install the client without a jailbreak**: guide for Sideloadly / AltStore with one's own Apple ID (free: re-sign every 7 days; paid: 1 year). | 1 h | — | — |
| D2 | **TestFlight / App Store**: Xcode project, signing, store listing, privacy policy, review. Needs a paid developer account. | 1–2 sessions + review time | medium | — |
| D3 | **Linux packages** (.deb, Flatpak or AppImage) with the dependencies declared. | ½–1 session | medium | clean installs |

### Other clients

| # | Task | Size | Risk | How to test |
|---|---|---|---|---|
| A1 | **Android client**: MediaCodec, AudioTrack, NSD (Bonjour), Monocypher, gestures, UDP with FEC/NACK; Wi-Fi first, USB later. | 3–5 sessions | high | needs an Android tablet |

## Suggested order

1. **Any iPad** (about one long session): C1, C2, P1, P2, M1, L1 — the app installs on any iPad with
   iOS 10–18, the picture fits its screen and decoder, and the iPad 4 behaves exactly as today.
2. **Linux for other people** (cheap): L2, L3, then L4.
3. **Reach**: L5 (KDE), C3 (iPhone), D1 (others installing it).
4. **Only with real users and devices**: C4 + M2 (HEVC), D2, D3, L6, L7, A1.

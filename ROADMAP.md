# Roadmap

Planned directions. Current work and bugs live in [BACKLOG.md](BACKLOG.md).

## Client (iOS)

- **C1. Universal build (arm64 + armv7s)** without the `armv7` device requirement: runs on every iPad
  with iOS 10–18.
- **C2. Simulator build** (Makefile target with the Xcode SDK) for testing without devices.
- **C3. iPhone and an adaptive UI**: host picker, keyboard bar, safe areas (`safeAreaInsets` with
  availability checks).
- **C4. HEVC decoding** on A9+ with iOS 11+ (pairs with M2).

## Protocol and shared host logic

- **P1. Client capabilities in HELLO**: screen scale, decoder limit (max size / fps / level), codecs.
  Optional fields: old clients and hosts keep working.
- **P2. The host fits the display to the client**: aspect ratio and size in points from the client's
  screen, stream size within its decoder limit. Each host applies it (M1, L1).

## macOS host

- **M1. Display size from P2** (`CGVirtualDisplay` modes; the HiDPI handling is tuned for 1024×768).
- **M2. HEVC encoding** with VideoToolbox (pairs with C4).

## Linux host

- **L1. Display size from P2** (Mutter virtual monitor size).
- **L2. Dependency check at start-up**: desktop (GNOME/Wayland), Mutter APIs, PipeWire, GStreamer
  elements, `usbmuxd` — say what is missing and how to install it instead of failing midway.
- **L3. NVENC only where it can work**: choose it only when OpenGL runs on the NVIDIA card (a hybrid
  laptop rendering on the iGPU would otherwise fail first and fall back to VA-API).
- **L4. Other GNOME versions and distributions**: Ubuntu 24.04 (GNOME 46), Fedora, Debian 12 (GNOME 43).
- **L5. Portal back end** (`xdg-desktop-portal` ScreenCast with the VIRTUAL source type + RemoteDesktop):
  one path for KDE Plasma and GNOME.
- **L6. wlroots compositors** (Sway: `create_output`; Hyprland: `hyprctl output create headless`):
  capture through PipeWire, input through the virtual-pointer / virtual-keyboard protocols.
- **L7. X11 desktops** (XFCE, Cinnamon, MATE, GNOME on X11) through the `evdi` kernel module (DisplayLink).

## Distribution

- **D1. TestFlight / App Store**: Xcode project, signing, store listing, privacy policy, review.
- **D2. Linux packages** (.deb, Flatpak or AppImage) with the dependencies declared.

## Other clients

- **A1. Android client**: MediaCodec, AudioTrack, NSD (Bonjour), Monocypher, gestures, UDP with
  FEC/NACK; Wi-Fi first, USB later.

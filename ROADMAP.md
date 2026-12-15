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

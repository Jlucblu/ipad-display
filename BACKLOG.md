# Backlog

## Done

### 2026-12-12
- **Automatic USB / Wi-Fi** (host `--target auto`, the default): USB whenever the cable is in; the iPad can
  connect over Wi-Fi from its menu. Plugging the cable into the same computer switches over silently;
  a device reconnecting replaces its own previous session.
- **Host picker on the iPad:** computers found over Bonjour (`_ipd-host._tcp`), marked paired / new;
  automatic return to the last computer; three-finger hold opens it during a session, with "Disconnect".
- **Virtual display only while needed:** created once a client is accepted; the whole capture pipeline
  (display, capture, encoder) is kept 10 s after a session, so reconnects take 1–2 s and re-send the last
  image as a keyframe (a fresh capture of a static screen delivers nothing). The host waits until macOS
  has really applied the HiDPI mode.
- Fixed a USB/Wi-Fi ping-pong: Wi-Fi never replaces a USB session; the iPad returns to its last computer
  only after 3 s without a session and never replaces a running one unless the user picks a computer.
- **Connection type** (USB / Wi-Fi) at the start of the stats line.
- Fixed: announcing the host's own name over mDNS made macOS rename the computer (`…-2`); the host now
  registers only the service through the system responder.

### 2026-12-11
- **Wi-Fi tuning.** Adaptive bitrate (back off 30% on dropped frames or p95 > 80 ms, creep back +15% after
  2 calm seconds, floor 2 Mbit/s); pings every 100 ms so the iPad radio does not doze; the audio jitter
  buffer grows 10 ms per underrun (up to 200 ms) and shrinks back after 10 s without one.
- **Pairing and encryption** for network connections: X25519 + XChaCha20-Poly1305 + BLAKE2b (Monocypher),
  six-digit code with commit/reveal, both sides remember each other. USB stays in the clear.
- **System audio** to the iPad via a Core Audio process tap (macOS 14.2+), 48 kHz PCM, 30 ms jitter buffer;
  three-finger tap toggles iPad / computer. A "both at once" mode was tried and dropped: the iPad lags by
  tens of milliseconds, which sounds like a strong echo.
- **Localization:** the app follows the system language (English, Russian); host output and docs in English.
- **Public repository** with a short README and MIT licence.
- **Screen lock:** the app closes its socket in the background and reopens it on return, so the host reconnects.
- **Resolution:** default stream 1664×1248 — the largest 4:3 size within H.264 level 4.2, the A6X decoder's
  limit (native 2048×1536 silently goes black).
- **Touch → mouse:** tap, double tap, drag, long press / two-finger tap = right click, two-finger scroll
  with inertia. The cursor is warped to the finger before every event.
- **HiDPI watchdog:** macOS sometimes reverts the virtual display to 2048×1536 without HiDPI; the host
  stores the mode permanently and restores it.

### 2026-12-10
- **Prototype:** macOS host (CGVirtualDisplay, ScreenCaptureKit, VideoToolbox) streaming over usbmuxd to an
  iOS 10 client (AVSampleBufferDisplayLayer); 3–9 ms latency over USB.
- **Jailbreak:** iPad 4 on iOS 10.3.4 with socket + AppSync Unified (h3lix RC6 failed at `uicache`).

## Next (agreed order)

1. **"Switch / Charge only"** prompt when another computer is plugged in during a session — written,
   not yet tested (needs a second computer with the host).
2. **Host-initiated connection and switching.** A computer can "knock" over Wi-Fi; the iPad asks before
   switching from another computer.
3. **Low-latency Wi-Fi transport.** UDP with FEC and NACK, late frames dropped instead of retransmitted,
   intra-refresh instead of large keyframes. TCP turns a 1–2 s Wi-Fi blip into a multi-second stall.
4. **On-screen keyboard** on the iPad that types into the computer.
5. **Windows host** (IddCx virtual display, DXGI Desktop Duplication, Media Foundation, SendInput,
   WASAPI loopback). Required.
6. **Linux host** (PipeWire, virtual output, VAAPI/x264, uinput).

## Known issues
- Over Wi-Fi the iPad's first connection after a pause can take a few seconds (display creation + capture start).
- The Linux/Windows Bonjour path (mdns-sd) is written but not compiled yet.
- Wi-Fi: occasional 1–2 s stalls when the iPad radio drops out (seen with RTT jumping to 100+ ms).
- Sharp full-screen changes can spike latency to 50–60 ms even over USB (large frames).
- `CGVirtualDisplay` is a private macOS API and may break in future macOS versions.

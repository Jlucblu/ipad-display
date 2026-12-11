# Backlog

## Done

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

1. **Discovery and host picker.** Bonjour on both sides; a menu on the iPad listing paired and new
   computers. Automatic mode on the host: USB whenever the cable is in (switch over within about a
   second, the iPad prefers the USB connection), Wi-Fi otherwise. The iPad sends its pairing key over USB
   too, so the host knows it is the same device.
2. **Host-initiated connection and switching.** A computer can "knock"; the iPad asks before switching
   from another computer. The virtual display exists only while a session is active.
3. **Low-latency Wi-Fi transport.** UDP with FEC and NACK, late frames dropped instead of retransmitted,
   intra-refresh instead of large keyframes. TCP turns a 1–2 s Wi-Fi blip into a multi-second stall.
4. **On-screen keyboard** on the iPad that types into the computer.
5. **Windows host** (IddCx virtual display, DXGI Desktop Duplication, Media Foundation, SendInput,
   WASAPI loopback). Required.
6. **Linux host** (PipeWire, virtual output, VAAPI/x264, uinput).

## Known issues
- Wi-Fi: occasional 1–2 s stalls when the iPad radio drops out (seen with RTT jumping to 100+ ms).
- Sharp full-screen changes can spike latency to 50–60 ms even over USB (large frames).
- `CGVirtualDisplay` is a private macOS API and may break in future macOS versions.

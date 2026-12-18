# Backlog

## Done

### 2026-12-18
- **Code review of the whole code (Claude + Codex), fixes 007–024** (to check on the device). Host: presses
  reach the OS in order (a release overtaking its press over UDP/TCP left a button held), held buttons are
  let go at every session's end (the pipeline outlives it), presses a client repeats from its previous
  session no longer click; the UDP seq (the nonce) goes on across UDP setups of a session (a retry 15 s
  after UDP_OFF reused it); a "no route" on a UDP send loses a datagram instead of the session; the display
  cooldown holds after early errors and failed capture starts; a claim answers busy after 10 s instead of
  hanging; one ScreenCaptureKit restart at a time, retried until it starts; the identity is never replaced
  behind the user's back and is created 0600; one pairing question at a time; bitrate cap and Level 4.2
  fallback fixed; usbmuxd requests time out. Client: HELLO first; video stays on TCP until UDP really
  arrives (a host without UDP left the screen black); per-run UDP thread state; writes with their own lock
  and a send timeout; one frame decoded at a time; timer, prompts, keyboard modifiers and automatic return
  fixed; gestures in plain C with tests (three-finger lift no longer swipes); audio ring without overflow or
  64-bit division per sample; parity checked. Fewer copies on both hot paths; shared encoder settings,
  key codes and byte helpers; handshake vectors shared by host and client tests; clippy clean. Not done
  (see Next): the items below and the Linux adapter's own findings.

### 2026-12-18 (earlier)
- **UDP: a gap that shows late still gets its NACKs** (to check on the device). First session with the
  parity / whole-frame NACK (03:17–04:20, 63 min, 3.75 Mbit/s on average): 13 lost frames (morning: 153 in
  76 min at 2 Mbit/s), p95 latency 20 ms (45), p99 40 ms (156). Of the 13, 10 had no datagram arrive and
  7 were given up with no NACK at all: the 150 ms wait counted from the last frame shown, and when the
  radio held datagrams back and they came in a bunch the gap showed only ~130 ms in. The wait now counts
  from when the gap showed, for gaps of up to 8 frames; a longer one (a blackout) is given up as before,
  a recovery frame being quicker there (simulated blackouts: picture back 52 ms after the radio, as before).
  Test f5 in client/tests.

### 2026-12-17
- **UDP: no frame lost to a single lost datagram** (to check on the device). The XOR parity (one per 10
  chunks, since the start of UDP media) skipped groups of one chunk — on a still screen (0.5–1 Mbit/s,
  25 fps) nearly every frame — so one lost datagram lost the frame. And a frame none of whose datagrams
  arrived could not be NACKed (the client did not know its size), only given up 150 ms later. Now every
  group has a parity (a copy for one chunk; older clients already repaired that), and a frame missing
  while a newer one arrived is asked for whole (NACK with no chunks, up to 3 times; an older host ignores
  it). The lost-frame line in the host log says what was missing ("no datagram of it arrived" or "k of n
  chunks", NACKs sent) to tell bursts from single losses. Morning 2026-12-17 04:07–05:23 before the change:
  153 frames lost in 76 min. Simulated (client/tests, s3): still screen, 5% random loss — 0 lost.
- **Rejected: Bluetooth as a second link.** AirDrop finds peers over Bluetooth LE and moves data over Wi-Fi
  (AWDL), not both at once. BLE on iOS 10 gives ~100–200 kbit/s (GATT only; L2CAP channels from iOS 11;
  classic Bluetooth is closed to apps) against 0.5–9 Mbit/s of video; Bluetooth shares the radio with
  2.4 GHz Wi-Fi; this iPad's BTServer crashes every 10–20 s while the AirPods Pro are near (seen
  2026-12-17 22:58: six crashes in 100 s; iOS 10 does not know them, `isAppleAudioDevice 0`); and a new
  transport with pairing on every host. A side channel for discovery or "Wi-Fi is gone" would gain little:
  a session is ready in 40–100 ms.
- **Rejected: a direct Wi-Fi link to the Mac.** macOS dropped ad hoc networks (Big Sur); Internet Sharing
  over Wi-Fi needs another uplink (Ethernet) and takes the Mac off the home Wi-Fi, set up by hand, no API;
  AWDL is left alone by decision; the iPad's own hotspot needs a carrier SIM. The gain (each packet crosses
  the air once) comes as well from the Mac on Ethernet to the router, plus the iPad on 5 GHz.

### 2026-12-16
- **"Disconnect" over the cable works** (checked 21:03: redial refused, host left the cable alone; replug / pick brings it back). It never held: the host redialed the cable
  0.3 s later (20:52:08, ended and accepted in the same second). Now the client refuses that one redial
  with BUSY for 3 s after the user ends a cable session; the host leaves the cable alone until it is
  plugged in again or the iPad picks the computer over Wi-Fi. The disconnect timer uses the same path.
- **Disconnect timer** (checked 20:27: alert, session ended, cable answered BUSY, the iPad locked). Menu row "Disconnect timer": off / 15 / 30 min / 1 / 2 h,
  remembered. The period runs from the session start; a touch on the iPad or "Continue" starts it over (a
  low-latency restart does not). When it is up an alert counts down 60 s with "Continue" and "Disconnect";
  at 0 the session ends like "Disconnect" (no automatic return, no knock) and the client answers a cable
  dial with BUSY, so the host leaves the cable alone and the iPad locks after its auto-lock time. Picking
  a computer or coming back from the lock screen lets the cable in again. While the computer sleeps the
  iPad is dark and locks anyway: no alert then. Logic in ios/IPDSleepTimer.c (tests/test_sleep.c).
  First try (20:11–20:24) never fired: each sleep/wake of the computer's screens restarted the session and
  with it the period. Now a reconnect keeps the period; only a touch, "Continue", the menu, a picked
  computer or unlocking the iPad start it over. The overlay shows the time left until the alert (then the alert's
  countdown) top right next to the battery (moved there), and lost its dark background (text with a shadow).
- **Wi-Fi pings back to 10/s during video** (measured: one session 07:11–10:48, silences 7, 2, 0, 0 an hour). After the battery change (03:30, 4/s
  while frames flow) one-second silences rose from ~0–11 to 27, 51, 92, 119 an hour; at 06:55 a PONG came
  back 9.8 s late (packets queued for a dozing radio, not lost). The battery measurement showed no gain
  inside a session, so the radio gets its 10/s again; USB stays at 2/s. Count the silences an hour again.
- **Client: dials with a 4 s limit, one automatic dial at a time** (to check on the device). Found with the new
  log lines (07:00): a 15 s radio blackout ended the Wi-Fi session; the iPad's automatic returns at
  07:00:23, :30 and :36 each hung in connect() (the system's SYN retries) and fired together with a picked
  one when the radio came back at 07:00:40 — the host refused two as "not replacing", the picked one
  replaced the running session; ~40 s without a picture. Same pattern as the slow return after the cable
  pull at 05:44. `ipd_dial` (non-blocking connect + poll, `client/tests/test_dial.c`); while a dial is
  under way automatic returns are skipped, a picked computer always dials.
- **Client: the picture stays while the low-latency switch restarts a session** (checked on the device
  05:53, 8 switches over the cable on the Mac: no empty screen, back in < 1 s). The
  picker was not the flash on the Mac over the cable: the ending session cleared the image
  (`flushAndRemoveImage`) and the stats line, so the screen stayed empty for the 0.2–0.5 s until the computer
  dialed back. A restart now keeps both; cleared only if the session does not return within 3 s.
- **Slow Wi-Fi return after pulling the cable (05:44, to diagnose):** the iPad dialed 2 s after the pull, the
  host started a session but printed no stats for 7 s (its loop blocked on a socket the iPad did not read);
  two extra TCP connections never finished the handshake; the next automatic return 6 s later worked. The
  host did not knock. The iPad's own lines (dial, session start / end and why) went only to NSLog — they now
  reach the host log with the next session, the host logs the peer port to match them. A pull at 05:55:21
  went normally: dial 2 s later (the 1.5 s grace), one connection, picture at 05:55:24. The slow case is
  rare (~1 %); the new lines will show it when it happens again.
- **Linux: the low-latency switch restarts capture instead of ending the session.** A new stream size
  restarts capture on the same display; the host waited for a new virtual monitor, but on Linux the
  monitor lives as long as the display and keeps its name (Meta-0), so it gave up after 3 s and the session
  ended. The kept monitor is reused now: capture in the new size in ~200 ms, the laptop's screens are not
  reconfigured. Tested on Wi-Fi and USB (`still_listed`, test in linux.rs).
- **Client: no picker flash when the switch restarts a cable session** (to build and check on the device).
  On USB the iPad closes its session and the computer dials back ~0.5 s later; meanwhile the picker showed
  for a moment (not on Wi-Fi, where the iPad dials itself). For 3 s after the switch the last picture
  stays; the picker comes only if the session does not return. Open question: the Mac host shows no
  flash — probably it dials back faster (on Linux: the 300 ms usbmuxd poll + ~200 ms capture restart before
  the session counts as connected); not measured.

### 2026-12-15
- **A dead cable session no longer locks the iPad out** (seen 04:42: the USB link stalled, the host kept
  the session for 36 s and refused the iPad's Wi-Fi attempts as "busy" four times): when the reader stops,
  the host closes the link so a writer blocked on it gives up at once (~5 s instead of ~36 s); and the
  iPad on the cable dialing over Wi-Fi replaces its cable session (to the iPad it is dead) — the cable
  takes the session back once it reconnects. Not reproduced on purpose; watch the log.
- **Linux: typing from the iPad works in any layout.** Mutter types a keysym only if the active layout
  has it: with RU active no Latin letter came through, and Cyrillic never did (it was sent as Unicode
  keysyms, the ru layout lists Cyrillic_a…). Cyrillic now goes as the layout's keysyms; before a letter of
  the other script the host switches GNOME's layout the way the user would (Super+Space, steps from the
  MRU list); characters no layout has (emoji, €, é) go through Unicode entry (Ctrl+Shift+U, hex, Space —
  GTK and IBus). Tested on the iPad: English, Russian and emoji in the text editor and the browser.
  The host logs the first keyboard input of a session (never what was typed).
- **Safety net: no stale Bonjour records.** The host's shared mdns-sd daemon answered from its cache:
  right after the user tapped Disconnect it still saw the iPad "at" another computer and dropped the
  safety net. Each look now uses a fresh daemon. Tested: Disconnect → no knock.
- **Linux: clean exit on SIGTERM during a session** (was SIGSEGV: the NVIDIA driver's exit handlers ran
  under threads still encoding). The host exits with `_exit` after the Bonjour goodbye, and unmutes the
  computer first if it had muted it.
- **Keyboard bar for every computer:** framed keys with gaps between them (arrows were easy to miss);
  modifiers by position — ctrl, ⊞ (⌥), alt (⌘) — sent as "second / third key" and turned into the host's
  own keys (Win/Super and Alt on Windows and Linux, ⌥ and ⌘ on a Mac). Shortcuts follow the key position:
  copy is alt (⌘)+C on a Mac, ctrl+C on a PC. Tested on the Mac.
- **Linux: NVENC on NVIDIA** — capture + encode 12–14 ms → 6.7 ms (p95 7.4–9 ms), measured with
  `ipd-probe` over loopback at 60 fps. The Radeon 680M's VA-API encoder alone took ~9 ms a frame at
  1664×1248; NVENC takes ~2.5 ms. The frame goes `glupload → glcolorconvert → glcolorscale` (OpenGL on
  the NVIDIA card, where GNOME renders too) into `nvh264enc` (p1, ultra-low-latency, no B-frames).
  Bitrate changes apply in place (no keyframe). Order: NVENC, VA-API, x264; `IPD_ENCODER=nv|va|x264`
  overrides; if NVENC fails the host switches to VA-API for the rest of its run. Tested on the iPad over USB:
  latency 8.5–10 ms (was ~15 ms), sharp picture, no artifacts.
- **Safety net for reconnects** (host on macOS and Linux; Windows: stub): when a Wi-Fi session ends without
  the iPad leaving for another computer and the iPad does not come back by itself, the host knocks on it.
  It knocks only on an iPad that has announced `auto=1` (free, not disconnected by its user, not
  connecting to a computer the user picked) for 8 s in a row — an iPad that just came back (unlocked,
  app reopened) returns by itself first — at most every 15 s, for up to 10 minutes; it stops when the
  iPad declines or shows another computer. iPads are found through `platform::find_ipads`: macOS uses
  the system's Bonjour (dns_sd), Linux mdns-sd. Tested on the Mac: Wi-Fi off and on, lock and unlock —
  the iPad came back by itself every time and the host did not knock (the knock itself not seen yet).
- **WindowServer crash on reconnect** (macOS 26, 2026-12-15 03:15): the iPad returned right as its kept
  display expired, the host created a new display while macOS was still restoring the configuration,
  and WindowServer hit an assert creating a menu-bar surface (the same assert as 2026-12-12 16:48). A new
  virtual display now waits until 3 s have passed since the last one was removed. The iPad also started
  two automatic returns at once (its retry timer and Bonjour each started one); now one at a time.
- **The iPad sleeps with the computer** (macOS): when the Mac's screens sleep (idle, Sleep) or the Mac goes
  to sleep, the host sends SLEEP; the iPad goes black at minimum brightness and may auto-lock. The first
  touch wakes the Mac's screens (WAKE → `IOPMAssertionDeclareUserActivity`) instead of clicking; waking the
  Mac from its own keyboard lights the iPad up. The lock-screen password can be typed from the iPad.
  Tested over USB and Wi-Fi. Fixed after the first test: a fallback timer from an earlier dark spell lit
  the iPad up during the next one (frozen picture over Wi-Fi). Other platforms: no-op stubs for now.
- **"Show on iPad" in the Mac menu:** iPads found over Bonjour (`_ipad-display._tcp`) with their state from
  the iPad's TXT record — connected to this Mac / connected to “…” / free, and “new” when not paired. A click
  knocks on that iPad (the iPad asks if it shows another computer); the menu shows “Knocking on…”, “… stayed
  with another computer” or “… did not answer”. The iPad now announces its key id and the computer it is
  connected to (`id`, `at`, `atn`) and updates them on every connect and disconnect.
- **The cable no longer pulls the iPad back:** when the user moves the iPad to another computer (picked in its
  menu or a knock accepted), it sends LEAVING to the old host; a host on the cable then leaves it alone until
  the cable is plugged in again (as after “Charge only”). The cable question comes only on a new connection.
  Picking this computer again on the iPad (or a knock from it) makes the host try the cable again, so the
  session moves from Wi-Fi back to the cable (before, it stayed on Wi-Fi with the cable plugged in).
- **Switching on a knock:** a computer that connects to the iPad over Wi-Fi while it shows another one
  gets a question on the iPad (“… wants to show its screen here” — Switch / Stay, 30 s, then stays).
  Staying answers BUSY and the knocking host stops (it used to retry every second). An
  automatic return or the same computer never replaces a session. Host side: `--target tcp:<ipad>:47800`.
- **Lid closed (iPad as the only screen):** while the lid is closed the host keeps the virtual display
  even when the iPad disconnects or locks; removing it would put the Mac to sleep. Tested: lock the iPad,
  unlock, the picture returns and the Mac stays awake.
- **Linux: sleep with the computer, wake from the iPad.** The host reports blanked screens (Mutter
  `PowerSaveMode`, the screen shield) and a suspend (logind) as SLEEP; WAKE lifts the blank like a key press;
  the lid state comes from logind. Tested: the iPad went dark with the laptop and a touch woke its screens.
- **Linux: a locked screen no longer ends sessions in a loop.** GNOME refuses new screencast sessions while
  locked ("Session creation inhibited"); the session now keeps the link, tells the iPad to go dark and
  retries every second until the screen is unlocked. When GNOME closes the session on lock, the host
  first tells the iPad to go dark, then ends it (the iPad used to flash its picker). Tested over USB and
  Wi-Fi: the iPad goes dark at once and the picture returns after unlocking.
- **One host per user session** (lock file in `$XDG_RUNTIME_DIR`). Two hosts at once meant two virtual
  displays: on a laptop whose panel runs on NVIDIA, a second 2560×1920 display appearing while the first
  went away ran out of video memory and crashed GNOME Shell (seen once, with a test host knocking beside
  the main one).
- **Linux host (GNOME on Wayland)** — `host/src/platform/linux.rs`, no root, no portal dialogs:
  - virtual monitor through Mutter's own D-Bus API (`ScreenCast.RecordVirtual`, a real monitor of the
    desktop), input through `RemoteDesktop` (absolute pointer, buttons, scroll, keycodes and keysyms);
  - capture straight from PipeWire (`linux_pw.c`): frames plus the cursor as metadata, blended in by the
    host — the real cursor (shape changes, the laptop's own mouse) and 60 fps when only the cursor moves
    (Mutter's embedded cursor sends nothing then, and `pipewiresrc` drops cursor-only buffers);
  - GStreamer for encoding only: `appsrc → vapostproc → vah264enc` (VA-API, AMD/Intel), x264 fallback
    (`IPD_ENCODER=x264`); GStreamer is called through a small FFI (`gst.rs`) linked against the
    runtime `.so.0` files; PipeWire needs `libpipewire-0.3-dev` to build;
  - HiDPI: the monitor runs at scale 2 (1024×768 pt = 2048×1536 px, like the Mac); with GNOME's text
    scaling above 1 the default size grows by it (1.25 → 1280×960 pt) so apps get the same room;
  - monitor layout kept: Mutter treats each virtual monitor as a new setup and resets every screen to its
    defaults, so the host applies a temporary config that restores the other monitors as they were;
  - after any monitor reconfiguration the PipeWire consumer reconnects (Mutter otherwise drops to a few fps);
  - screen lock: GNOME closes the remote-desktop session; the host notices, ends the session and creates a
    new display when the iPad comes back (dead pipelines are no longer reused);
  - system audio: the default sink's monitor through PipeWire, the computer muted with `wpctl`;
  - three-finger swipes map to GNOME: ←/→ workspaces (Super+PageUp/PageDown), ↑ overview, ↓ app grid.
  Measured on a Ryzen laptop (Radeon 680M) over a local loopback client: 58–60 fps, 12–14 ms
  capture → sent, 0.1–0.2 Mbit/s for a moving cursor on a still screen; the iPad over 5 GHz Wi-Fi 13–26 ms.
- **VA-API bitrate changes** restart the encoder's sequence (a full keyframe): small changes now wait for a
  keyframe that is sent anyway; only a sharp drop (40%+) goes through at once, at most every 3 s. Before,
  each Wi-Fi back-off produced a keyframe that caused the next back-off (37 changes in one session).
- **Bonjour withdrawal on exit** (mdns-sd hosts): SIGINT/SIGTERM unregister the service first, so the iPad
  does not list a computer that is gone.
- **`ipd-probe`** (`host/src/bin`): a test client written from PROTOCOL.md that plays the iPad's part —
  pairing, HELLO, TCP/UDP media, input — and prints the stats; `--out` saves the video as Annex B.
- **iPad client** (to build and test on a Mac):
  - the computer of the running session is marked **Connected** in the picker (was "Paired");
  - fixed: after the app went to the background and came back, the iPad stayed on a black screen and did
    not return to the computer. The session ended while in the background, where the client reports no
    status, so the picker still believed it was connected and the automatic return never fired.

### 2026-12-14
- **macOS host as a menu-bar app:** `host/macos/make-app.sh --install` builds *iPad Display Host.app* (icon,
  `LSUIElement`, signed). Screen Recording, System Audio Recording and Accessibility belong to the app, not the
  terminal; it asks for the first two on launch. Menu: status (`Connected: iPad Legion · Wi-Fi`), grant
  permissions, open log, open at login (`SMAppService`), quit. Pairing is confirmed in a dialog; the log goes to
  `~/Library/Logs/ipad-display/host.log`. The same binary still runs as the CLI host from a terminal.
  Signed with a self-signed certificate (`SIGN_ID`) the permissions survive rebuilds; ad hoc they do not.
- Wi-Fi on 5 GHz, measured: average latency 6–20 ms, p95 20–35 ms, one lost frame per minute (2.4 GHz: ~36 ms).
- **Install over SSH:** `make install-ssh` in `client/` copies the IPA to a jailbroken iPad and installs it
  with `appinst` (key login; set `IPAD_SSH` to the device, `IPAD_PORT` defaults to 22). Works over Wi-Fi.

### 2026-12-12
- **Long press holds the left button** (until the finger lifts; moving drags) for apps that act while the
  button is held; right click stays on the two-finger tap. Fast double taps read as two touches are
  now a double click instead of a right click.
- **Three-finger swipes** like the Mac trackpad: left/right switch desktops and full-screen apps
  (Ctrl+→/←), up opens Mission Control (Ctrl+↑), down App Exposé (Ctrl+↓). Two fixes were needed: shortcuts
  press the modifier keys for real (flag-only Control stuck and turned taps into right clicks), and
  arrow/F keys carry the Fn and keypad flags hardware keys have (without them macOS ignores Ctrl+arrow).
- Fixed: after closing and opening the lid touches landed on the Mac's own screen — CGDisplayBounds in the
  host kept the arrangement from when the iPad display was main. The display's position now comes from
  ScreenCaptureKit once a second.
- **Packet pacing over Wi-Fi:** frames larger than 16 datagrams go out in bursts of 8 at ~4× the target
  bitrate (≥ 40 Mbit/s) instead of one burst; sending happens outside the lock so audio is not delayed.
- **Faster first connection:** cable polled every 0.3 s; the iPad returns to its last computer after 1.5 s
  and retries every 3 s. Cold start over the cable, measured: app launch → picture 2.6 s (port 0.44 s,
  host connects 0.14 s later, display 0.57 s, capture start 1.8 s). Timings logged on both sides.
- **No more 10 s display setups:** setting the HiDPI mode (CGCompleteDisplayConfiguration, permanent)
  sometimes blocks for exactly 10 s. macOS restores the remembered mode by itself after ~1.5 s, so the
  host now waits up to 2.5 s for that and configures only if it does not happen.
- Wi-Fi with pacing: RTT 117 → 12 ms, average latency 69 → 36 ms, lost frames 10 → 1 per ~2 min.
- **On-screen keyboard:** the iOS keyboard types into the computer (menu → Keyboard). Text goes as
  characters (any layout, emoji); a bar adds Esc, Tab, one-shot Ctrl/⌥/⌘ and arrows; shortcuts map by key
  position (⌘ + «с» = ⌘C). The picture slides up so the spot last clicked stays above the keyboard.
- **Capture watchdog:** if the cursor moves on the display but ScreenCaptureKit reports no change for 2 s,
  capture restarts. Diagnostics in the log when frames stop (idle/other statuses, encoder in flight).
- Connection setup timing in the log (host side ≈ 2 s on a cold start: display 0.5 s, capture 1.5 s).
- **UDP media over Wi-Fi:** video and audio as encrypted datagrams, one XOR parity per 10 chunks, NACKs
  for the rest, frames dropped after 150 ms instead of stalling the stream; falls back to TCP if no UDP
  arrives. Measured: ~20 ms average, p95 30–50 ms, no multi-second stalls (TCP: stalls up to 2 s).
- **Rate control per link:** Wi-Fi is capped at 12 Mbit/s (`--wifi-bitrate`; more fills the iPad's radio
  and latency climbs), backs off −20% at p95 > 100 ms and climbs +20% per calm second (p95 < 50 ms).
  Silence counts as congestion: fewer than half the frames confirmed or no PONG for 1 s backs off
  (before, missing acks looked "calm" and the rate grew until the session timed out). Resent UDP chunks
  are not a congestion signal (Wi-Fi loses packets at random; FEC/NACK repair that).
- UDP fallback clock starts at the host's UDP_READY (capture setup used to trip it); a session that fell
  back to TCP offers UDP again every 15 s.
- **Capture restart:** if ScreenCaptureKit stops (display briefly reconfigured), capture restarts on the
  same display and sends a fresh keyframe.
- **Automatic return** to the last computer (remembered from any session, USB included) every 5 s while
  disconnected, unless the user tapped "Disconnect".
- Stats line shows link and transport: `USB · TCP`, `Wi-Fi · UDP`, `Wi-Fi · TCP`.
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

- **From the 2026-12-18 review, left for later.** macOS: checkMode/selectMode run on the main queue and
  can block it (and the menu) for seconds while a display mode is configured — move off the main queue
  after checking which calls need it; the pairing dialog has no timeout (now only one waits at a time).
  Client: UDP that stops mid-session (after the first datagrams) is noticed only by the reassembly
  watchdog — fall back to TCP after N seconds of silence. Linux adapter (developer's code): lock order of
  `cur`/`applied` in Capture (deadlock on a bitrate change during a rebuild), appsrc `leaky-type=upstream`
  drops the new frame, fps not capped by the client's max_fps, `failed` not atomic in linux_pw.c, bounds
  of cursor/frame metadata, `then_some` unref of NULL in gst.rs, no recovery after a VA-API/x264 error,
  RemoteDesktop session left running on a create_display error, gsettings run per keystroke and a
  blocking D-Bus call per pointer move, PrepareForSleep polled, mute restored on another device, a new
  monitor dropped when the scale is restored, fixed GstBuffer offsets (64-bit only); `Stream::release_input`
  needs its Linux implementation (Input::release_all).

1. ~~**"Switch / Charge only"**~~ tested 2026-12-15 (Mac + Linux).
2. ~~**Host-initiated connection and switching**~~ done 2026-12-15 (knock, question on the iPad, "Show on
   iPad" in the Mac menu). Safety net for reconnects done (macOS, Linux; Windows to do).
3. ~~**Low-latency Wi-Fi transport.**~~ done 2026-12-12 (UDP). Still possible: UDP with FEC and NACK, late frames dropped instead of retransmitted,
   intra-refresh instead of large keyframes. TCP turns a 1–2 s Wi-Fi blip into a multi-second stall.
4. ~~**On-screen keyboard**~~ done 2026-12-12.
5. ~~**macOS host as an app.**~~ done 2026-12-14.
6. **Windows host** (IddCx virtual display, DXGI Desktop Duplication, Media Foundation, SendInput,
   WASAPI loopback). Required.
7. ~~**Linux host**~~ done 2026-12-15 for GNOME on Wayland. Other compositors (KDE, wlroots) would need
   their own virtual-output and input paths.

8. **Linux capture latency.** ~~12–13 ms~~ 6.7 ms with NVENC (2026-12-15). Left: the frame is still copied
   through the CPU (PipeWire SHM → our buffer → OpenGL); DMA-BUF frames from PipeWire imported into OpenGL,
   with the cursor drawn there, would save the copies (~3 ms). Laptops without NVIDIA still use VA-API.

9. **Battery life: frequent polling.** Every periodic wake-up costs battery on both sides; check each one,
   measure (Energy Impact on the Mac, battery drain on the iPad over an hour), then slow down or make
   event-driven what does not need to be frequent. Inventory (2026-12-15):
   - *iPad:* the screen never sleeps while the app is open (`idleTimerDisabled` stays on even with no
     session, e.g. sitting in the computer list); PONG for every ping (10/s); the Wi-Fi radio is kept awake
     on purpose by those pings; automatic-return timer every 3 s even while connected; continuous Bonjour
     browsing in the computer list; FRAME_SHOWN for every frame.
   - *Mac host, always:* usbmuxd device list every 300 ms even with no iPad (a notification from usbmuxd —
     `Listen` — would replace it); expire loop every 1 s.
   - *Mac host, per session:* writer loop wakes every 20 ms; pings and the sleep check 10/s each; audio
     loop 100 ms; capture tick timer every 50 ms (`IPDStream tick`, also while the display lingers);
     HiDPI mode check every 1 s while a virtual display exists.
   - *Safety net:* a Bonjour look (2–3 s) every 4 s for up to 10 minutes after a lost Wi-Fi session.
   **Done 2026-12-16 (to measure on the device):** the iPad's screen may sleep when no session runs
   (auto-lock; during a session it stays on, as before); the 3 s return timer runs only while
   disconnected; Bonjour browsing only while the panel is on screen; pings (10.3): over USB twice a
   second, over Wi-Fi 10/s only on a still screen (the radio must not doze) and 4/s while frames or
   audio flow. Measured before: the host idles at ~0.1 % CPU and ~1–1.5 wake-ups/s (the 300 ms usbmuxd
   poll is not worth changing); in a USB session ~6 % CPU, 12–18 wake-ups/s. The iPad on battery with
   the panel showing and no session: 580–680 mA (the screen); FRAME_SHOWN per frame stays (latency and
   long-term references need it).
   **Measured 2026-12-16** (Wi-Fi session on battery, brightness 19 %, 3 min each, similar content):
   before ~725–735 mA, after ~765 mA (with 35 fps instead of 27) — no gain inside a session within the
   noise: the screen, the radio (kept awake on purpose) and the decoder dominate. The real saving is
   outside sessions: the screen now sleeps instead of drawing 580–680 mA. Closed.
   Ideas: let the iPad screen sleep when no session runs; pings every 250–500 ms on USB (only Wi-Fi needs
   them to keep the radio up) and an adaptive rate on Wi-Fi; event-driven USB detection; stop the 3 s timer
   while connected; FRAME_SHOWN batched or every Nth frame.

10. **Bottlenecks between host and client** (measured 2026-12-15, seconds with ≥ 20 fps: USB 48 min,
    Wi-Fi 51 min). USB: latency median 8.7 ms (90%: 10.3), p95 17 ms, capture + encode 6.1 ms, RTT 1.9 ms,
    28 lost frames. Wi-Fi: 16.4 ms (90%: 30.4), p95 55 ms, capture + encode 5.8 ms, RTT 5.4 ms (90%: 30),
    544 lost frames (one per ~6 s); video median 2.5 Mbit/s. In order:
    1. *Measure what is not measured* — probably the largest share of real latency: the wait for the Mac's
       compositor before capture and for the iPad's refresh after decode (up to 16.7 ms each at 60 Hz), the
       iPad 4's decode time (decode with VTDecompressionSession to time it), touch → photon.
       **Decode measured 2026-12-16** (`host/macos/stream-sample.sh` → `client/tools/decode_bench.m` on the
       iPad over SSH, 10 s of a synthetic desktop encoded like the host): the A6X takes **14.2 ms per P-frame
       at 1664×1248** (p95 15, even for 4 KB frames), **30–35 ms per keyframe** (260 KB). By size: 1280×960
       10.5 ms, 1024×768 8.5 ms (P-frames of 15 KB); 2048×1536 is refused (-12910, level 4.2). Roughly
       5 ms + 4.4 ms per megapixel + a little per KB. The same stream on the Mac: 2–3 ms. So the iPad's
       decode (plus the wait for its next refresh, ~8 ms on average) is a larger share than capture + encode
       (6 ms). Touch → frame handed to the iPad's display is logged as "to shown" (client clock).
       **Measured 2026-12-16 02:33–02:35** (seconds with ≥ 20 moves, medians): USB — uplink +1 ms, move →
       capture **15 ms**, capture → shown 6.9 ms (encode 4.8), to shown 21 ms; Wi-Fi — move → capture 6.9 ms,
       capture → shown 14.6 ms, to shown 19 ms, but uplink p95 +87 ms (moves bunched by the radio). With
       decode (14 ms) and the wait for the refresh (~8 ms): **touch → photon ≈ 43 ms on USB**, plus the touch
       scan and the panel. Odd: move → capture is 15 ms on USB in every second (56–58 fps) but 3–7 ms on
       Wi-Fi after the first seconds (16–18 ms at its start) — the largest part the host controls; find out
       why (SCK queue / frame pacing at a steady 60 fps? the TCP POINTER path?) before 10.2.
       Decided 2026-12-16: USB is smooth enough, not worth it; latency on other hosts is judged by
       measurements there.
       **Low-latency switch** (2026-12-16, to check on the device): a speedometer icon in the iPad's panel
       asks for a stream of at most 1280×960 (HELLO flags bit 3; ~4 ms less decode per frame, keyframes
       33 → 16 ms, a softer picture). Remembered on the iPad; a change restarts the session with the same
       computer (Wi-Fi: the iPad dials again; USB: the computer dials back).
    2. *USB: capture + encode is ~70% of the measured latency* (6 of 8.7 ms; transfer 1–2 ms). Capture at
       the stream size (1664×1248) instead of scaling from 2048×1536; slice encoding so the transfer starts
       before the frame is done; large frames (keyframes, full-screen changes) make the 17 ms tail.
    3. *Wi-Fi: the iPad 4 radio (802.11n, one antenna)* makes the tail. Free air time: **audio is
       uncompressed PCM, a constant 1.5 Mbit/s — about 40% of the Wi-Fi traffic** at the median video rate;
       ~~AAC-ELD or Opus would need 64–128 kbit/s~~ Opus since 2026-12-15 (libopus vendored for every host
       and the iPad, 10 ms packets, ~96 kbit/s; PCM stays for older clients). Intra-refresh instead of keyframes (no bursts). Fewer pings
       if the radio stays awake anyway (see 9).
    4. ~~*Input over Wi-Fi rides TCP*~~ measured and moved to UDP 2026-12-15 (to check on the device): with a
       finger moving, half the seconds had a pause of 100–480 ms between moves (uplink p95 +70 ms median,
       +227 ms at the 90th percentile) while the Mac needed 9 ms from a move to a frame showing it. Moves,
       frame acknowledgements and NACKs now go over UDP; presses over both, numbered (PROTOCOL.md, UDP input).
       The touch measurement stays in the host log ("touch … moves, gap max …").
       After the move (22:19–22:21) moves still arrived in bunches ~100 ms apart (uplink p95 +76 ms). Not
       ours: plain ping from the Mac to the **router** showed the same 40–90 ms spikes every ~0.5 s (to the
       iPad 40–145 ms) with awdl0 active — the Mac's own radio leaves the channel. See 11 (AWDL, by decision
       left alone); a Mac on Ethernet, or USB, avoids it.
    5. *A6X decoder limit (H.264 level 4.2)*: not latency, but sharpness — 1664×1248 stretched to 2048×1536.

11. **Wi-Fi drop-outs and stalls: shorten them, do not fight them** (logs 2026-12-15 04:45–07:07).
    Findings:
    - Session ends: a cable pulled (normal); 05:31:50 the iPad went silent both ways for 15 s at
      12 Mbit/s and 59 fps (radio blackout, session timed out); 05:33:22 and ~07:01:30 the iPad closed the
      socket after a second or two in the background (`display layer failed: Operation Interrupted` on
      return).
    - 07:02:34–07:03:25: 137 lost frames and 12 one-second resyncs **at 2 Mbit/s with RTT 4–10 ms** — not
      a lack of bandwidth but bursts of total loss (0.5–1 s) that FEC and the 3 NACKs (all within ~100 ms)
      cannot repair. Earlier session: 149 lost frames, 14 resyncs in 46 min, 90% of the time at the
      10–12 Mbit/s cap.
    - Environment: the Mac is on Wi-Fi too (each packet crosses the air twice: Mac → router → iPad); AWDL
      is active (channel hopping for AirDrop / Universal Control — left as it is, by decision); another
      network shares channel 36. Not ours to fix, but our code makes each burst look much longer:
    In order:
    0. *Found while writing the tests:* waiting for a keyframe, the client sent a request for **every** P-frame
       that arrived (60/s): the host made frame after frame a keyframe and counted every request as a lost
       frame — part of why the rate fell to 2 Mbit/s. Also two heap overflows in the reassembly (one frame
       with contradicting headers). Fixed with 1–2 (2026-12-15, `client/tests`, `make -C client test`).
    1. ~~*Client: no chain of waits after a loss.*~~ done 2026-12-15 (to check on the device). While it waits for a keyframe it still waits 150 ms for
       each following incomplete frame in turn (6 frames ≈ 0.9 s, then the 1 s watchdog) — the one-second
       freezes in the log. On a loss drop all incomplete non-key frames at once and wait only for a
       keyframe. Small, the largest gain.
    2. ~~*Client: more patience for keyframes.*~~ done 2026-12-15 (to check on the device). They get the same 150 ms and 3 NACKs as a small frame while
       being tens of times larger, so they fall into a burst most often and the cycle starts over. Wait
       ~400–500 ms and NACK more while a keyframe is the newest frame.
    3. ~~*Host: rate control mistakes a radio burst for congestion.*~~ done 2026-12-15 (to check on the device):
       on Wi-Fi congestion is a rising RTT (window median vs. the lowest of the last 30 s), a host queue
       overflow or silence; lost frames with a low RTT hold the rate (a mild cut if they go on, not below half
       the cap). Also seen 17:42–17:44: at 2 Mbit/s repairs kept p95 at 50–100 ms, which never counted as calm. Every keyframe request counts as a
       drop; the rate fell to 2 Mbit/s for 40+ s and the losses went on (only a blurry picture). Tell them
       apart: bursty loss with a low RTT → keep the rate (or a mild cut, quick recovery).
    4. ~~*Host: no video into silence.*~~ done 2026-12-15 (to check on the device): after 1 s without a PONG
       the host holds video (pings go on), the first PONG resumes it with a keyframe; no frames, so rate
       control does not cut the bitrate for the blackout. During the 15 s blackout it sent 58 fps. After ~1 s without a PONG
       send only pings; on the first PONG send a keyframe.
    5. ~~*Client: a short trip to the background ends the session.*~~ done 2026-12-15 (to check on the device):
       a background task keeps the session for 30 s (video and audio dropped, pings answered, no keyframe
       requests); on return a keyframe is asked for and the dark screen comes back if the computer sleeps.
       Meanwhile the host sees no FRAME_SHOWN and backs off to 2 Mbit/s (climbs back in ~10 s; see 4). Keep the socket for a few seconds with
       `beginBackgroundTask` (no video while in the background); a glance at another app no longer
       reconnects.
    6. ~~*The 12 Mbit/s Wi-Fi cap may be too high for the iPad 4*~~ cap lowered to 8 Mbit/s 2026-12-15
       (`--wifi-bitrate` sets it; to compare on the device: lost frames, p95, picture). — try 8 Mbit/s and compare, but only after
       1–3: they may change the picture a lot.
    7. ~~*Each loss costs a whole keyframe*~~ done 2026-12-15 for macOS with long-term references (VideoToolbox
       has no intra-refresh): after a loss the host sends a small recovery P-frame from a reference the
       iPad has shown (PROTOCOL.md, Recovery frames). To check on the device: that the A6X decoder takes
       them (otherwise the display layer fails and the client falls back to a keyframe). Was: (a burst that causes more loss) — intra-refresh / slices, see 10.3.
       Seen working on the iPad 2026-12-15 (21 losses in 37 min, no display-layer failure).
       **Other hosts (decided 2026-12-16):** each platform's hardware encoder (VideoToolbox, NVENC / VA-API,
       Media Foundation) with the recovery frames of the common protocol (LTR where the encoder has it,
       otherwise a keyframe); not a single software encoder for all. OpenH264 only as a fallback where no
       hardware encoder works.

12. ~~**Sound switch in the desktop app.**~~ done 2026-12-15 for the macOS menu ("Sound on iPad" / "Sound on
    This Computer", also between sessions); Linux and Windows when they get a menu. Where the sound plays (iPad / computer) can only be changed on
    the iPad today (C2H AUDIO_MODE). Add it to the host's menu (macOS menu bar; Linux and Windows when they
    get one) for the running session: the host applies the mode and sends H2C AUDIO_STATE (exists: today
    the reply to AUDIO_MODE), so the iPad's switch shows the same state.

## Known issues
- **Linux: fullscreen apps (XWayland games, Steam/Proton) can break when the iPad connects.** Measured
  2026-12-16: on the virtual monitor's hotplug Mutter applies its defaults — the laptop panel goes to its
  preferred 60 Hz and scale 1.333 — and ~1.3 s later the host restores 165 Hz / 1.0: two mode and scale
  changes in a row. A stored layout cannot match: the virtual monitor's serial is a counter (0x23, 0x24…)
  and cannot be set; monitors.xml is read only at login. Keeping the monitor for the host's lifetime was
  rejected (an empty screen nobody can reach). Workaround: windowed mode or minimize before connecting.
  Switching the stream size or reconnecting within the linger time does not reconfigure.
- Frozen picture after the Mac's screens slept (idle dimming): ScreenCaptureKit stops with "no displays
  to capture" and does not list the virtual display while asleep; the restart gave up after 3 s. It now
  keeps waiting (once a second) and resumes when the screens wake. To confirm on the device.
- 2026-12-12 16:48: WindowServer crashed (assert creating a menu-bar IOSurface) right after the host
  re-set the HiDPI mode on a virtual display that briefly reported 1×1 during a reconnect. The mode
  watchdog now ignores tiny transient sizes, acts only on a wrong mode that lasts 2 s, at most every 5 s,
  and the remembered mode must hold 300 ms before it is trusted. Watch for a recurrence. The same assert
  hit again on 2026-12-15 when a display was created right after one was removed (see Done).
- The iPad 4's Wi-Fi drops out for several seconds at a time (seen: 7 s with almost nothing received).
  Wi-Fi sessions now survive 15 s of silence and the iPad resyncs video by itself afterwards.
  Cause found for one case: Bluetooth headphones on the iPad share the 2.4 GHz radio with Wi-Fi; under
  the video stream both dropped out. On a 5 GHz network both work (measured 2026-12-14: ~10 ms average).
- The iOS 10 keyboard covers about half the screen; the split / undocked keyboard (hold the hide key) is smaller.
- Wi-Fi → cable switch shows a short hitch (new session waits for a keyframe); could keep both links until the first USB frame.
- Over Wi-Fi the iPad's first connection after a pause can take a few seconds (display creation + capture start).
- The mdns-sd Bonjour path works on Linux; not yet built on Windows.
- Linux: the virtual monitor's connector serial changes every session, so GNOME never remembers its
  settings; the host restores the layout itself (temporary config). Window positions on the iPad's monitor
  are not restored after a reconnect (decided: not worth a GNOME Shell extension).
- Linux: GNOME's UI font (11 pt at 96 dpi ≈ 14.7 px) is larger than macOS's 13 px, so app chrome looks
  bigger on the iPad than from a Mac; web content is the same size. GNOME has no per-monitor font size —
  use `--display` for the iPad's size, or a 10 pt interface font (`gsettings set
  org.gnome.desktop.interface font-name 'Ubuntu Sans 10'`).
- Linux: a slight cursor lag on fast moves (frames are paced to the frame time); acceptable for now.
- Linux: the first large keyframe over Wi-Fi sometimes needs a UDP resync (2–5 s) right after connecting.
- Wi-Fi: occasional 1–2 s stalls when the iPad radio drops out (seen with RTT jumping to 100+ ms).
- Sharp full-screen changes can spike latency to 50–60 ms even over USB (large frames).
- `CGVirtualDisplay` is a private macOS API and may break in future macOS versions.

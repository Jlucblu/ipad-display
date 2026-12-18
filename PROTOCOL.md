# ipad-display protocol (v2)

Transport is TCP. The client (iPad / test viewer) **listens** on port 47800 and the host **connects**:
over USB via usbmuxd (`Connect` to the device port) or directly over TCP.

Every message is `u32 BE length (type + payload)` · `u8 type` · payload. All integers are big-endian.

## Client → host
| Type | Name | Payload |
|---|---|---|
| 0x01 | HELLO | u16 version · u16 screen width px · u16 screen height px · u8 max fps · *optional: u8 language (1 = Russian, otherwise English) · u8 flags (bit 0 = plays audio, bit 1 = decodes Opus, bit 2 = takes recovery frames, bit 3 = prefers low latency: the host sends a smaller stream, at most 1280×960 pixels, which the iPad 4 decodes ~4 ms faster)* |
| 0x02 | FRAME_SHOWN | u32 frame_id — the frame was handed to the display layer · *optional: u32 client clock, ms, when it was (the same clock as POINTER's)* |
| 0x03 | PONG | u64 — echo of the PING value |
| 0x04 | KEYFRAME_REQ | *optional: u8 1 = the decoder was reset and needs a real keyframe* — a frame was lost (see Recovery frames) |
| 0x05 | POINTER | u8 action (0 move, 1 down, 2 up) · u8 button (0 left, 1 right, 2 middle) · u16 x · u16 y (0..65535, screen fraction) · *optional: u32 client clock, ms (send time; the host measures how evenly moves arrive) · u16 press number (see UDP input)* |
| 0x06 | SCROLL | i16 dx · i16 dy — content offset as a screen fraction × 32767; dy > 0 moves content down |
| 0x07 | AUDIO_MODE | u8 where audio plays: 0 computer, 1 iPad |
| 0x08 | KEY_TEXT | UTF-8 text typed on the iPad (inserted as characters, independent of the keyboard layout) |
| 0x18 | LOG | UTF-8 line from the client (diagnostics; the host prints it as "iPad: …") |
| 0x1A | LEAVING | — the user picked another computer; this session is about to end. A host on the cable then leaves the iPad alone until it is plugged in again |
| 0x19 | WAKE | — wake the computer's sleeping screens (a touch on the dark iPad) |
| 0x09 | KEY | u16 USB HID usage (page 7: letters, Enter, Esc, arrows, F-keys…) · u8 modifiers (bit 0 Ctrl, 1 Shift, 2 Alt/Option, 3 Cmd/Win; by position, mapped by the host to its own keys: bit 4 the key next to Ctrl — Win/Super on a PC, ⌥ on a Mac; bit 5 the one after — Alt on a PC, ⌘ on a Mac) — a press (down + up) |

## Host → client
| Type | Name | Payload |
|---|---|---|
| 0x81 | CONFIG | u16 width · u16 height · u16 len · SPS · u16 len · PPS |
| 0x82 | FRAME | u32 frame_id · u8 flags (bit 0 = keyframe, bit 2 = recovery frame) · H.264 AVCC (NAL units with 4-byte lengths) |
| 0x83 | PING | u64 host time, µs |
| 0x84 | STATS | UTF-8 line for the overlay, in the client's language |
| 0x85 | AUDIO_CONFIG | u32 sample rate · u8 channels · *optional: u8 codec (0 PCM, 1 Opus)* — sent before the first AUDIO and on change |
| 0x86 | AUDIO | codec 0: PCM, signed 16-bit **little-endian**, interleaved (~5 ms per message); codec 1: one Opus packet (10 ms, CELT low-delay, ~96 kbit/s stereo) |
| 0x87 | AUDIO_STATE | u8 audio mode now in effect (reply to AUDIO_MODE, once after HELLO, and when the computer's menu switches it) |
| 0x8B | INPUT_UDP | — input datagrams from the client arrive (see UDP input); sent once per UDP setup · *optional: u8 flags, bit 0 = the host takes 0x24 "shown at" datagrams* |
| 0x8A | SLEEP | u8 1 = the computer's screens are asleep (or the computer is going to sleep), 0 = awake. Sent after HELLO and on every change; the client goes dark and lets the iPad lock itself, and its next touch sends WAKE instead of a click |

## Secure channel (network connections)

Over Wi-Fi/LAN the client starts with a handshake instead of HELLO; over USB (usbmuxd — the client sees a
loopback peer) it may send HELLO in the clear. A host connecting over the network rejects clear-text clients.

| Step | Dir | Type | Payload |
|---|---|---|---|
| 1 | C→H | 0x10 SEC_HELLO | u8 version (1) · 32 B static key · 32 B ephemeral key · UTF-8 device name |
| 2 | H→C | 0x90 SEC_HELLO | u8 version (1) · 32 B static key · 32 B ephemeral key · 32 B commit = BLAKE2b-256(n_h) · UTF-8 name |
| 3 | C→H | 0x11 SEC_NONCE | 32 B random n_c |
| 4 | H→C | 0x91 SEC_NONCE | 32 B n_h (the client checks it against the commit) |
| 5 | both | 0x12 / 0x92 SEC_CONFIRM | *encrypted* · u8 accepted (1/0) |

Keys are X25519. With `T = "ipad-display/1" ‖ C_static ‖ C_eph ‖ H_static ‖ H_eph ‖ n_c ‖ n_h`:

- `K = BLAKE2b-512(T ‖ X25519(C_eph,H_eph) ‖ X25519(C_static,H_static) ‖ X25519(C_eph,H_static) ‖ X25519(C_static,H_eph))`,
  client→host key = `K[0..32]`, host→client key = `K[32..64]`;
- pairing code = `BLAKE2b-64("sas" ‖ T)` as a big-endian u64, mod 1 000 000, shown as six digits.

**Knock:** a host may also connect to the client over the network on its own. If the client is showing
another computer, it asks its user after step 5 (up to 30 s) and answers **0x14 BUSY** (encrypted, no
payload) instead of HELLO when the user stays or does not answer; the host stops knocking.

The client announces itself as `_ipad-display._tcp` with a TXT record: `id` (first 8 bytes of its static
key, hex), `at` / `atn` (id and name of the computer it shows, absent when free) and `auto=1` when it is
free and its user did not tap Disconnect. A host whose Wi-Fi session with this client ended without
**0x1A LEAVING** knocks on it by itself once the client has announced `auto=1` for 8 s (every 15 s at
most, for up to 10 minutes). The client drops `auto=1` while it connects to a computer its user picked.

A side whose stored list already contains the peer's static key accepts on its own; otherwise it shows the
code and asks the user. The host commits to n_h before it sees n_c, so a man in the middle cannot grind
its keys to make the codes on both screens match. Both sides then remember the peer's static key.

After step 4 every message is encrypted: `u32 BE length` · XChaCha20-Poly1305(type ‖ payload) · 16 B tag,
with a per-direction 24-byte nonce = u64 little-endian message counter (from 0) followed by zeros.

## UDP media (network sessions)

Over Wi-Fi a TCP stream turns every lost packet into a stall (everything behind it waits for the
retransmission), so encrypted sessions move video and audio to UDP; TCP keeps control, input, pings
and acknowledgements. USB stays on TCP.

1. After HELLO the client opens a UDP socket and sends **0x15 UDP** (u16 its UDP port) over TCP.
2. The host answers **0x89 UDP_READY** over TCP, sends a probe datagram (kind 4, empty), then video and
   audio to the client's address and that port, starting with a keyframe.
3. If no datagram arrives within 2 s of UDP_READY the client sends **0x16 UDP_OFF** and the host goes back to TCP.

Datagram: `u64 BE seq` · XChaCha20-Poly1305(body) · 16 B tag. Key = `BLAKE2b-256("ipd-udp/1" ‖ host→client key)`,
nonce = seq as u64 little-endian, then 0x75, then zeros. The seq goes on across the UDP setups of a
session (after UDP_OFF and a new UDP, it continues where it stopped): the key stays the same, so a seq is
never used twice. Bodies:

| kind | Body |
|---|---|
| 1 video chunk | u32 frame_id · u16 index · u16 count · u8 flags (bit 0 keyframe, bit 1 config prefix, bit 2 recovery frame) · u32 frame length · ≤1200 B |
| 2 parity | the chunk header (index = first chunk of the group) · u16 chunks in group · XOR of those chunks (zero-padded), ≤1200 B |
| 3 audio | u32 seq · payload as in AUDIO (a gap in seq: Opus conceals up to 5 lost packets) |
| 4 probe | — (sent once after UDP_READY) |

A frame is its bytes split into chunks of 1200; each group of 10 chunks gets one parity datagram, so one
loss per group is repaired locally. A group of one chunk gets one too (a copy of it): on a still screen
most frames are a single chunk, and before 2026-12-17 losing it lost the frame. A keyframe with flag bit 1 starts with `u16 len · SPS · u16 len · PPS`.
Missing chunks are requested with **0x17 NACK** (u32 frame_id · u16 count · count × u16 index) over TCP;
count 0 asks for the whole frame: no datagram of it arrived, but one of a newer frame did (an older host
resends nothing). The host keeps recent frames to resend (up to 3 NACKs per frame, 6 for a keyframe). Frames are shown in
order; a complete keyframe skips older gaps. When the next frame is still missing 150 ms after the last
one was shown (400 ms if it is a keyframe), the client drops it together with every frame that depends
on it, asks for a keyframe (**0x04 KEYFRAME_REQ**) and shows nothing but a keyframe and the frames after
it. It asks at most every 300 ms, and again only while video arrives with no keyframe on its way.

## Recovery frames (long-term references)

A lost frame used to cost a keyframe — the largest frame, the most likely to be hit by the next burst of
loss. An encoder with long-term references (VideoToolbox on macOS) marks one now and then; the host
tells it which of them the client has shown (FRAME_SHOWN). For a client that set HELLO flags bit 2,
KEYFRAME_REQ then makes the next frame a **recovery frame** (flags bit 2): a P-frame that refers only to
such a shown reference. It ends the client's wait like a keyframe and, complete, may jump older gaps. A
client whose decoder was reset (display layer failed or flushed, back from the background, new session)
sends KEYFRAME_REQ with payload 1 and waits for a real keyframe. host/macos/ltr-check.sh checks the
encoder: a decoder that missed five frames reproduces the recovery frame and the frames after it.

## UDP input (network sessions)

On TCP one lost segment holds every later message until it is retransmitted (100–500 ms on the iPad's
Wi-Fi): the cursor stalls, then jumps. So the client also sends datagrams to the port the host's media
comes from, sealed like media datagrams with `BLAKE2b-256("ipd-udp/1" ‖ client→host key)` and their own
seq. Bodies:

| kind | Body |
|---|---|
| 0x21 input | u16 x · u16 y · u32 client ms · u8 n · n × (u16 press number · u8 action (1 down, 2 up) · u8 button · u16 x · u16 y), the last presses, oldest first |
| 0x22 shown | u32 frame_id — as FRAME_SHOWN |
| 0x24 shown at | u32 frame_id · u32 client ms — as FRAME_SHOWN with its time; only to a host whose INPUT_UDP set flags bit 0 |
| 0x23 NACK | as the TCP NACK payload |

The host answers the first input datagram with **0x8B INPUT_UDP** over TCP; from then on the client sends
moves, frame acknowledgements and NACKs only over UDP (before that, and whenever UDP is off, over TCP).
A position applies only if its datagram is newer than the last applied one. Presses are numbered and go
over UDP (repeated in later datagrams and twice more within 45 ms) **and** over TCP (POINTER with the
number): the host applies each number once, from whichever copy arrives first. Over UDP only the next
number applies (a session's first press is number 0): after a gap the host waits for the TCP copies,
which come in order, and presses a client repeats from its previous session are ignored.

Gestures (tap, long press, two fingers) are recognized by the client; the host only receives mouse events,
so an OS adapter just needs to move the cursor, press buttons and scroll.

Audio is sent only to clients that set the audio flag in HELLO; the mode is kept by the host across
reconnects. In mode 1 the computer's own output is muted while the client is connected. Playing on both at
once was dropped: the iPad lags the computer by tens of milliseconds, which sounds like a strong echo.

Latency is measured on the host: `FRAME_SHOWN arrival − frame capture time − RTT/2`. The touch path is
measured on the client's own clock, so no clock sync is needed: a move's send time (POINTER / input
datagram) against the time the client handed the first frame captured after that move to its display
(FRAME_SHOWN / "shown at"); the host logs the median as "to shown".

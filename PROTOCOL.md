# ipad-display protocol (v2)

Transport is TCP. The client (iPad / test viewer) **listens** on port 47800 and the host **connects**:
over USB via usbmuxd (`Connect` to the device port) or directly over TCP.

Every message is `u32 BE length (type + payload)` · `u8 type` · payload. All integers are big-endian.

## Client → host
| Type | Name | Payload |
|---|---|---|
| 0x01 | HELLO | u16 version · u16 screen width px · u16 screen height px · u8 max fps · *u8 language (optional: 1 = Russian, otherwise English)* |
| 0x02 | FRAME_SHOWN | u32 frame_id — the frame was handed to the display layer |
| 0x03 | PONG | u64 — echo of the PING value |
| 0x04 | KEYFRAME_REQ | — (decoder error, a keyframe is needed) |
| 0x05 | POINTER | u8 action (0 move, 1 down, 2 up) · u8 button (0 left, 1 right, 2 middle) · u16 x · u16 y (0..65535, screen fraction) |
| 0x06 | SCROLL | i16 dx · i16 dy — content offset as a screen fraction × 32767; dy > 0 moves content down |

## Host → client
| Type | Name | Payload |
|---|---|---|
| 0x81 | CONFIG | u16 width · u16 height · u16 len · SPS · u16 len · PPS |
| 0x82 | FRAME | u32 frame_id · u8 flags (bit 0 = keyframe) · H.264 AVCC (NAL units with 4-byte lengths) |
| 0x83 | PING | u64 host time, µs |
| 0x84 | STATS | UTF-8 line for the overlay, in the client's language |

Gestures (tap, long press, two fingers) are recognized by the client; the host only receives mouse events,
so an OS adapter just needs to move the cursor, press buttons and scroll.

Latency is measured on the host: `FRAME_SHOWN arrival − frame capture time − RTT/2`.

use crate::conn::Conn;
use crate::platform::{
    now_us, start_audio, AudioCapture, AudioPacket, Display, Event, MouseButton, PointerAction, Sink, Stream, StreamParams,
};
use crate::protocol::{c2h, h2c, read_msg, AudioMode, Hello, VERSION};
use crate::hub::{Hub, Link};
use crate::secure::{Rx, Security, Tx};
use crate::input::{Cmd, InputMerge};
use crate::udp::{self, UdpTx};
use anyhow::{bail, Result};
use std::collections::{HashMap, VecDeque};
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicU8, Ordering};
use std::sync::mpsc::{sync_channel, Receiver, RecvTimeoutError, SyncSender};
use std::sync::Mutex;
use std::time::Duration;

/// The iPad answered "charge only" to this computer's USB connection, or declined a knock over Wi-Fi.
#[derive(Debug)]
pub struct Declined;

impl std::fmt::Display for Declined {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("the iPad stays with its current session")
    }
}

impl std::error::Error for Declined {}

/// The iPad left this session for another computer (picked by its user): over the cable, leave it alone
/// until it is plugged in again.
#[derive(Debug)]
pub struct Left;

impl std::fmt::Display for Left {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("the iPad switched to another computer")
    }
}

impl std::error::Error for Left {}

/// Frame queue between the encoder and the socket. Deliberately small: if the link falls behind,
/// it is better to drop frames and request a keyframe than to accumulate latency.
const QUEUE_DEPTH: usize = 3;
/// ~5 ms per packet: about 0.3 s of slack before audio is dropped.
const AUDIO_QUEUE_DEPTH: usize = 64;
/// When to ping the client. Over Wi-Fi tiny pings keep the iPad's radio from dozing (a dozing radio
/// delays the next frame by up to its wake interval), but only when nothing else went out: frames and
/// audio keep it awake as well, so while they flow a ping only refreshes the RTT and proves the link (the
/// silence gate wants a PONG within 1 s). Over USB there is no radio: a ping now and then is enough.
/// Every ping costs the iPad a wake-up and a PONG (backlog 9, 10.3).
#[derive(Clone, Copy, Debug)]
struct PingPlan {
    /// ping when nothing went out for this long (Wi-Fi), 0 = never just for that (USB)
    keep_awake_us: u64,
    /// ping at least this often anyway
    every_us: u64,
    last_ping_us: u64,
}

impl PingPlan {
    fn wifi() -> Self {
        PingPlan { keep_awake_us: 100_000, every_us: 100_000, last_ping_us: 0 }
    }
    fn usb() -> Self {
        PingPlan { keep_awake_us: 0, every_us: 500_000, last_ping_us: 0 }
    }
    /// `last_media_us`: when a frame or an audio packet last went to the client.
    fn due(&self, now_us: u64, last_media_us: u64) -> bool {
        let since_ping = now_us.saturating_sub(self.last_ping_us);
        if since_ping >= self.every_us {
            return true;
        }
        self.keep_awake_us > 0 && since_ping >= self.keep_awake_us && now_us.saturating_sub(last_media_us) >= self.keep_awake_us
    }
    fn sent(&mut self, now_us: u64) {
        self.last_ping_us = now_us;
    }
}

/// Adaptive bitrate: back off fast when frames pile up, creep back up when the link is calm.
/// Over USB the link never congests, so it simply stays at the maximum.
///
/// Wi-Fi tells congestion from radio bursts by the RTT: a queue (ours, the router's, the iPad's) slows the
/// pings down with the video, while a burst of interference loses packets and leaves the pings fast. Lost
/// frames with a low RTT only hold the rate (a mild cut if they go on, never below half the cap): cutting
/// it does not stop interference, it only blurs the picture. Latency alone is not a signal on Wi-Fi either:
/// NACK repairs push p95 to 50–100 ms on a link with spare room.
struct RateControl {
    max: u32,
    cur: u32,
    calm: u32,
    /// p95 above this backs off, below `calm_ms` counts as calm (Wi-Fi is noisier than USB)
    congested_ms: f64,
    calm_ms: f64,
    /// back off to cur * backoff / 100; after `calm_needed` calm seconds grow by `grow` percent
    backoff: u32,
    grow: u32,
    calm_needed: u32,
    /// Wi-Fi: RTT medians of the last windows (the baseline is their minimum) and which of the last
    /// windows lost a frame
    wifi: bool,
    rtts: VecDeque<f64>,
    losses: VecDeque<bool>,
}

impl RateControl {
    const MIN_KBPS: u32 = 2000;
    /// Wi-Fi: the RTT baseline is the lowest window median over this many seconds
    const RTT_BASE_SECS: usize = 30;
    /// median RTT this far above the baseline is a queue; with a p95 above `congested_ms` a smaller rise is
    const QUEUE_MS: f64 = 40.0;
    const SLOW_QUEUE_MS: f64 = 15.0;
    /// lost frames in at least LOSS_SECS of the last LOSS_WINDOW seconds cost a mild cut
    const LOSS_WINDOW: usize = 8;
    const LOSS_SECS: usize = 4;

    fn new(max: u32) -> Self {
        RateControl {
            max,
            cur: max,
            calm: 0,
            congested_ms: 80.0,
            calm_ms: 35.0,
            backoff: 70,
            grow: 15,
            calm_needed: 2,
            wifi: false,
            rtts: VecDeque::new(),
            losses: VecDeque::new(),
        }
    }

    fn for_wifi(max: u32) -> Self {
        // Wi-Fi blips are frequent and short: back off gently and climb back quickly
        RateControl { congested_ms: 100.0, calm_ms: 50.0, backoff: 80, grow: 20, calm_needed: 1, wifi: true, ..Self::new(max) }
    }

    /// Called once per second with the window just measured; returns a new target if it changed.
    fn update(&mut self, w: Window) -> Option<u32> {
        if w.frames < 10 {
            return None; // static screen: nothing to judge
        }
        // silence is congestion too: few frames confirmed, or pings no longer answered
        let starving = w.acked * 2 < w.frames || w.pong_age_ms > 1000.0;
        let next = if self.wifi && w.rtt_ms > 0.0 {
            self.wifi_next(w, starving)
        } else if w.dropped > 0 || w.overflow > 0 || w.p95_ms > self.congested_ms || starving {
            self.calm = 0;
            (self.cur * self.backoff / 100).max(Self::MIN_KBPS.min(self.max))
        } else if w.p95_ms < self.calm_ms {
            self.calm += 1;
            if self.calm >= self.calm_needed { (self.cur * (100 + self.grow) / 100).min(self.max) } else { self.cur }
        } else {
            self.calm = 0;
            self.cur
        };
        if next == self.cur {
            return None;
        }
        self.cur = next;
        Some(next)
    }

    fn wifi_next(&mut self, w: Window, starving: bool) -> u32 {
        self.rtts.push_back(w.rtt_ms);
        if self.rtts.len() > Self::RTT_BASE_SECS {
            self.rtts.pop_front();
        }
        self.losses.push_back(w.dropped > 0);
        if self.losses.len() > Self::LOSS_WINDOW {
            self.losses.pop_front();
        }
        let base = self.rtts.iter().copied().fold(f64::INFINITY, f64::min);
        let queue = w.rtt_ms - base;
        let congested = starving
            || w.overflow > 0
            || queue > Self::QUEUE_MS
            || (w.p95_ms > self.congested_ms && queue > Self::SLOW_QUEUE_MS);
        if congested {
            self.calm = 0;
            (self.cur * self.backoff / 100).max(Self::MIN_KBPS.min(self.max))
        } else if w.dropped > 0 {
            self.calm = 0;
            if self.losses.iter().filter(|&&l| l).count() >= Self::LOSS_SECS {
                (self.cur * 90 / 100).max(self.max / 2).min(self.cur)
            } else {
                self.cur
            }
        } else {
            self.calm += 1;
            if self.calm >= self.calm_needed { (self.cur * (100 + self.grow) / 100).min(self.max) } else { self.cur }
        }
    }
}

/// The client stopped answering pings (a radio blackout, a locked iPad): video into the void only fills
/// the air and the queues that the first answer has to get through. Hold it after a second without a
/// PONG; the first PONG resumes it with a keyframe.
#[derive(Default)]
struct SilenceGate {
    silent: bool,
}

#[derive(Debug, PartialEq)]
enum Silence {
    Began,
    Ended,
}

impl SilenceGate {
    const AFTER_US: u64 = 1_000_000;

    /// `last_pong_us` is 0 before the first PONG. Returns a change, once.
    fn update(&mut self, now_us: u64, last_pong_us: u64) -> Option<Silence> {
        let silent = last_pong_us != 0 && now_us.saturating_sub(last_pong_us) > Self::AFTER_US;
        if silent == self.silent {
            return None;
        }
        self.silent = silent;
        Some(if silent { Silence::Began } else { Silence::Ended })
    }

    fn silent(&self) -> bool {
        self.silent
    }
}

/// Median of RTT samples in µs, as ms (the upper one of an even count); 0 without samples.
fn median_ms(v: &mut [u64]) -> f64 {
    if v.is_empty() {
        return 0.0;
    }
    v.sort_unstable();
    v[v.len() / 2] as f64 / 1000.0
}

#[derive(Default)]
struct Stats {
    inflight: HashMap<u32, u64>,
    rtt_us: u64,
    /// every RTT measured in this window, µs
    rtts: Vec<u64>,
    latency: Vec<u64>,
    encode: Vec<u64>,
    frames: u32,
    bytes: u64,
    dropped: u32,
    /// frames the host itself dropped because the socket fell behind
    overflow: u32,
    /// current encoder target, kbit/s
    target_kbps: u32,
    /// "USB" or "Wi-Fi", shown first in the overlay
    link: &'static str,
    /// "TCP" or "UDP": how video travels right now
    transport: &'static str,
    /// the stream's size in pixels, shown after the transport (it depends on the client's low-latency choice)
    size: (u32, u32),
    acked: u32,
    last_pong_us: u64,
    /// the window that the last report() summarized, for the bitrate controller
    last: Window,
    /// the touch path: how pointer moves arrive and how soon a frame shows them
    input: crate::input_meter::InputMeter,
    /// frame_id → long-term reference token of frames not yet confirmed by the client
    ltr: HashMap<u32, i64>,
    /// tokens of long-term references the client showed, for the encoder (the writer hands them over)
    ltr_acks: Vec<i64>,
    /// audio bytes sent in this window (the host log shows the real audio bitrate)
    audio_bytes: u64,
    /// when a frame or an audio packet last went to the client (pings fill only the gaps)
    last_media_us: u64,
}

#[derive(Default, Clone, Copy)]
struct Window {
    frames: u32,
    p95_ms: f64,
    dropped: u32,
    /// the host's queue to the socket overflowed
    overflow: u32,
    /// frames the client confirmed in this window
    acked: u32,
    /// time since the last PONG, ms
    pong_age_ms: f64,
    /// median RTT of the window, ms (0: no pong came back)
    rtt_ms: f64,
}

impl Stats {
    /// Returns the line for the host log (English) and for the client overlay (in its language).
    fn report(&mut self, client_ru: bool) -> (String, String) {
        fn avg(v: &[u64]) -> f64 {
            if v.is_empty() { 0.0 } else { v.iter().sum::<u64>() as f64 / v.len() as f64 / 1000.0 }
        }
        self.latency.sort_unstable();
        let p95 = self.latency.get(self.latency.len() * 95 / 100).copied().unwrap_or(0) as f64 / 1000.0;
        let (fps, mbps, lat, enc, rtt, dropped) = (
            self.frames,
            self.bytes as f64 * 8.0 / 1e6,
            avg(&self.latency),
            avg(&self.encode),
            self.rtt_us as f64 / 1000.0,
            self.dropped,
        );
        let tgt = self.target_kbps as f64 / 1000.0;
        let link = self.link;
        let transport = self.transport;
        let (w, h) = self.size;
        let ru = format!(
            "{link} · {transport} · {w}×{h} · {fps} fps  {mbps:.1}/{tgt:.0} Мбит/с  задержка {lat:.1} мс (p95 {p95:.1})  захват+кодер {enc:.1} мс  rtt {rtt:.1} мс  пропущено {dropped}"
        );
        let en = format!(
            "{link} · {transport} · {w}×{h} · {fps} fps  {mbps:.1}/{tgt:.0} Mbit/s  latency {lat:.1} ms (p95 {p95:.1})  capture+encode {enc:.1} ms  rtt {rtt:.1} ms  dropped {dropped}"
        );
        // the touch-path and audio measurements go to the host log only: the overlay stays short
        let en_audio = if self.audio_bytes > 0 { format!("{en}  audio {} kbit/s", self.audio_bytes * 8 / 1000) } else { en.clone() };
        self.audio_bytes = 0;
        let log = match self.input.take() {
            Some(i) => format!(
                "{en_audio}  touch {} moves, gap max {:.0} ms, uplink p95 +{:.0} ms, to capture {:.1} ms, to shown {:.0} ms",
                i.moves, i.max_gap_ms, i.uplink_p95_ms, i.to_capture_ms, i.to_shown_ms
            ),
            None => en_audio,
        };
        let pong_age_ms = if self.last_pong_us == 0 { 0.0 } else { now_us().saturating_sub(self.last_pong_us) as f64 / 1000.0 };
        let rtt_ms = median_ms(&mut self.rtts);
        self.rtts.clear();
        self.last =
            Window { frames: self.frames, p95_ms: p95, dropped: self.dropped, overflow: self.overflow, acked: self.acked, pong_age_ms, rtt_ms };
        self.overflow = 0;
        self.acked = 0;
        let s = (log, if client_ru { ru } else { en });
        self.latency.clear();
        self.encode.clear();
        self.frames = 0;
        self.bytes = 0;
        self.dropped = 0;
        s
    }
}

/// Where system audio plays, kept across sessions. The client (AUDIO_MODE) and the computer's menu both
/// switch it; the running session applies a switch and tells the client (AUDIO_STATE).
pub struct AudioSwitch {
    mode: AtomicU8,
    generation: std::sync::atomic::AtomicU64,
}

impl AudioSwitch {
    pub const fn new(mode: AudioMode) -> Self {
        AudioSwitch { mode: AtomicU8::new(mode as u8), generation: std::sync::atomic::AtomicU64::new(0) }
    }
    pub fn set(&self, mode: AudioMode) {
        self.mode.store(mode as u8, Ordering::SeqCst);
        self.generation.fetch_add(1, Ordering::SeqCst);
    }
    pub fn get(&self) -> AudioMode {
        AudioMode::from_u8(self.mode.load(Ordering::SeqCst))
    }
    fn generation(&self) -> u64 {
        self.generation.load(Ordering::SeqCst)
    }
    /// True once per switch since `seen` (a switch to the same mode counts: the client waits for an answer).
    fn changed(&self, seen: &mut u64) -> bool {
        let g = self.generation();
        let c = g != *seen;
        *seen = g;
        c
    }
}

pub static AUDIO_SWITCH: AudioSwitch = AudioSwitch::new(AudioMode::Computer);

/// System audio for one session: starts/stops capture as the mode changes.
struct Audio<'a> {
    wanted: bool,
    mode: &'a AudioSwitch,
    tx: SyncSender<AudioPacket>,
    capture: Mutex<Option<Box<dyn AudioCapture>>>,
}

impl Audio<'_> {
    /// Applies the current mode and returns what is actually in effect.
    fn apply(&self) -> AudioMode {
        let mode = self.mode.get();
        let mut cap = self.capture.lock().unwrap();
        if !self.wanted || mode == AudioMode::Computer {
            *cap = None; // dropping the capture unmutes the computer
            return if self.wanted { AudioMode::Computer } else { mode };
        }
        match cap.as_ref() {
            Some(c) => c.set_local_muted(true),
            None => match start_audio(true, self.tx.clone()) {
                Ok(c) => *cap = Some(c),
                Err(e) => {
                    eprintln!("audio: {e:#}");
                    return AudioMode::Computer;
                }
            },
        }
        mode
    }
}

/// The stream size for a client that prefers low latency: at most 1280×960 worth of pixels, the same
/// aspect ratio, multiples of 16 (whole macroblocks). The iPad 4 decodes a 1664×1248 frame in ~14 ms and
/// a 1280×960 one in ~10.5 ms (keyframes 33 → 16 ms; BACKLOG 10.1), at the cost of a softer picture.
fn low_latency_size(w: u32, h: u32) -> (u32, u32) {
    const MAX_PIXELS: f64 = 1280.0 * 960.0;
    let px = w as f64 * h as f64;
    if px <= MAX_PIXELS {
        return (w, h);
    }
    let k = (MAX_PIXELS / px).sqrt();
    let round16 = |v: f64| ((v / 16.0).floor() as u32 * 16).max(16);
    (round16(w as f64 * k), round16(h as f64 * k))
}

fn send(w: &Mutex<Tx>, ty: u8, parts: &[&[u8]]) -> std::io::Result<()> {
    w.lock().unwrap().send(ty, parts)
}

pub fn run(
    conn: Box<dyn Conn>,
    make_display: &dyn Fn() -> Result<Box<dyn Display>>,
    base: &StreamParams,
    sec: &Security,
    link: Link,
    hub: &Hub,
    wifi_kbps: u32,
) -> Result<()> {
    let t0 = std::time::Instant::now();
    conn.tune();
    conn.set_read_timeout_conn(Some(Duration::from_secs(5)))?;
    let mut reader = conn.try_clone_conn()?;
    let cancel = conn.try_clone_conn()?;
    // closes the link when the reader stops, so a writer blocked on a dead link (seen over USB: 36 s
    // until the send timed out) gives up at once instead of holding the session
    let closer = Mutex::new(conn.try_clone_conn()?);
    let peer_addr = conn.peer_addr_conn();
    let mut udp_key: Option<[u8; 32]> = None;
    let mut up_key: Option<[u8; 32]> = None; // datagrams from the client (input)
    let mut writer = conn;

    // Over the network the client opens with the secure handshake; over USB it introduces itself
    // (IDENTITY) and then decides whether to take this computer or stay with the current one.
    let (mut ty, mut payload) = read_msg(&mut *reader)?;
    let mut peer: Option<[u8; 32]> = None;
    let mut device = String::from("iPad");
    if ty == c2h::IDENTITY && link == Link::Usb {
        peer = payload.get(..32).and_then(|k| k.try_into().ok());
        let name = String::from_utf8_lossy(payload.get(32..).unwrap_or_default()).into_owned();
        device = name.clone();
        crate::protocol::write_msg(&mut *writer, h2c::IDENTITY, &[&sec.public_key(), sec.name.as_bytes()])?;
        // the iPad may ask its user first
        reader.set_read_timeout_conn(Some(Duration::from_secs(60)))?;
        (ty, payload) = read_msg(&mut *reader)?;
        reader.set_read_timeout_conn(Some(Duration::from_secs(5)))?;
        if ty == c2h::BUSY {
            return Err(Declined.into());
        }
        eprintln!("USB device '{name}'");
    }
    let (mut link_rx, link_tx, ty, payload) = if ty == c2h::SEC_HELLO {
        let (txc, rxc, name, key) = sec.handshake(&mut reader, &mut writer, &payload)?;
        peer = Some(key);
        device = name.clone();
        udp_key = Some(txc.udp_key());
        up_key = Some(rxc.udp_key());
        eprintln!("link: encrypted, device '{name}'");
        let mut rx = Rx { conn: reader, cipher: Some(rxc) };
        // the iPad may be showing another computer and ask its user first (up to 30 s)
        rx.conn.set_read_timeout_conn(Some(Duration::from_secs(60)))?;
        let (ty, payload) = rx.recv()?;
        // the iPad's Wi-Fi drops out for seconds at a time; ride that out instead of ending the session
        rx.conn.set_read_timeout_conn(Some(Duration::from_secs(15)))?;
        if ty == c2h::BUSY {
            return Err(Declined.into());
        }
        (rx, Tx { conn: writer, cipher: Some(txc) }, ty, payload)
    } else {
        if link == Link::Net {
            bail!("the client did not start an encrypted session (update the iPad app)");
        }
        eprintln!("link: plain (USB)");
        (Rx { conn: reader, cipher: None }, Tx { conn: writer, cipher: None }, ty, payload)
    };
    let writer = Mutex::new(link_tx);
    if ty != c2h::HELLO {
        bail!("expected HELLO, got {ty:#x}");
    }
    let hello = Hello::parse(&payload)?;
    eprintln!(
        "client: protocol v{}, screen {}x{}, up to {} fps, language {}, audio {}",
        hello.version,
        hello.width,
        hello.height,
        hello.max_fps,
        if hello.russian { "ru" } else { "en" },
        if hello.wants_audio { "yes" } else { "no" }
    );
    if hello.version != VERSION {
        bail!("incompatible protocol version {} (need {VERSION})", hello.version);
    }
    let mut params = StreamParams { fps: base.fps.min(hello.max_fps.max(1) as u32), ..*base };
    if hello.low_latency {
        (params.width, params.height) = low_latency_size(params.width, params.height);
    }

    // one session at a time: USB takes over from Wi-Fi, otherwise the newcomer is told we are busy
    let _holding = match hub.claim(link, peer, cancel) {
        Ok(h) => h,
        Err(e) => {
            let _ = writer.lock().unwrap().send(h2c::BUSY, &[b"busy"]);
            return Err(e);
        }
    };
    eprintln!("session ready to stream after {} ms (handshake + HELLO)", t0.elapsed().as_millis());
    crate::knock::session_started();
    let left = AtomicBool::new(false); // the iPad said it is leaving for another computer
    let _ended = Ended { peer, device: &device, link, left: &left };
    crate::platform::set_status(crate::platform::Status::Connected(&device, link.label()));
    // GNOME refuses new screencast sessions while the screen is locked: keep the link, let the iPad go
    // dark (SLEEP) and try again every second until the screen is unlocked or the iPad goes away
    let mut waiting = false;
    let pipe = hub.lend(loop {
        match hub.take_pipeline(&params, make_display) {
            Ok(p) => break p,
            Err(e) if crate::platform::display_retry_later(&e) => {
                if !waiting {
                    waiting = true;
                    eprintln!("{} screen locked: waiting for it to be unlocked (the iPad stays dark)", wall_clock());
                    send(&writer, h2c::SLEEP, &[&[1]])?;
                }
                send(&writer, h2c::PING, &[&now_us().to_be_bytes()])?; // a gone iPad ends the wait
                std::thread::sleep(Duration::from_secs(1));
            }
            Err(e) => return Err(e),
        }
    });
    if waiting {
        eprintln!("{} screen unlocked: starting the stream", wall_clock());
    }
    let (tx, rx) = sync_channel(QUEUE_DEPTH);
    pipe.sink.attach(tx);
    pipe.stream.request_keyframe(); // a reused pipeline re-sends its last image as a keyframe
    let (sink, stream): (&Sink, &dyn Stream) = (&pipe.sink, &*pipe.stream);
    eprintln!(
        "stream: {}x{} @ {} fps, {} kbit/s{}",
        params.width,
        params.height,
        params.fps,
        params.bitrate_kbps,
        if hello.low_latency { " (low latency: the client asked for a smaller stream)" } else { "" }
    );

    let (atx, arx) = sync_channel::<AudioPacket>(AUDIO_QUEUE_DEPTH);
    let audio = Audio { wanted: hello.wants_audio, mode: &AUDIO_SWITCH, tx: atx, capture: Mutex::new(None) };
    let mut audio_seen = AUDIO_SWITCH.generation(); // applied just below: later switches come from the writer
    if hello.wants_audio {
        let m = audio.apply();
        send(&writer, h2c::AUDIO_STATE, &[&[m as u8]])?;
    }

    // video and audio over UDP once the client asks for it (network sessions only)
    let udp: Mutex<Option<UdpTx>> = Mutex::new(None);
    let media = Media { udp: &udp, udp_seq: AtomicU64::new(0), key: udp_key, up_key, peer: peer_addr, input: Mutex::new(InputMerge::default()) };
    let alive = AtomicBool::new(true);
    let stats = Mutex::new(Stats {
        link: link.label(),
        size: (params.width, params.height),
        ..Default::default()
    });
    let session = Session {
        writer: &writer,
        stats: &stats,
        alive: &alive,
        media: &media,
        audio: &audio,
        stream,
        link,
    };
    let res = std::thread::scope(|sc| {
        let rd = sc.spawn(|| {
            let r = reader_loop(&session, &mut link_rx, &left, hello.recovery);
            alive.store(false, Ordering::SeqCst);
            closer.lock().unwrap_or_else(|e| e.into_inner()).shutdown_conn();
            r
        });
        let au = sc.spawn(|| {
            let r = audio_loop(&session, arx, hello.opus);
            alive.store(false, Ordering::SeqCst);
            r
        });
        let inp = sc.spawn(|| input_loop(&session));
        let res = writer_loop(&session, rx, sink, &params, hello.russian, wifi_kbps, &mut audio_seen);
        alive.store(false, Ordering::SeqCst);
        writer.lock().unwrap().conn.shutdown_conn();
        let rres = rd.join().unwrap_or_else(|_| bail!("reader thread panicked"));
        let ares = au.join().unwrap_or_else(|_| bail!("audio thread panicked"));
        let _ = inp.join();
        res.and(rres).and(ares)
    });
    *audio.capture.lock().unwrap() = None; // stop audio first: it unmutes the computer
    drop(pipe); // kept briefly so a reconnect is quick (any early return above hands it back too)
    if left.load(Ordering::SeqCst) {
        return Err(Left.into());
    }
    res
}

/// Local time as HH:MM:SS for the log, so moments the user remembers can be found.
pub(crate) fn wall_clock() -> String {
    #[repr(C)]
    struct Tm {
        sec: i32, min: i32, hour: i32, mday: i32, mon: i32, year: i32, wday: i32, yday: i32, isdst: i32,
        gmtoff: i64, zone: *const std::ffi::c_char,
    }
    extern "C" {
        fn time(t: *mut i64) -> i64;
        fn localtime_r(t: *const i64, out: *mut Tm) -> *mut Tm;
    }
    unsafe {
        let now = time(std::ptr::null_mut());
        let mut tm: Tm = std::mem::zeroed();
        if localtime_r(&now, &mut tm).is_null() {
            return String::new();
        }
        format!("{:02}:{:02}:{:02}", tm.hour, tm.min, tm.sec)
    }
}

/// Tells the safety net that the session ended, however it ends (an early error too): a session that
/// cleared it at its start must arm it again (see knock).
struct Ended<'a> {
    peer: Option<[u8; 32]>,
    device: &'a str,
    link: Link,
    left: &'a AtomicBool,
}

impl Drop for Ended<'_> {
    fn drop(&mut self) {
        crate::knock::session_ended(self.peer, self.device, self.link, self.left.load(Ordering::SeqCst));
    }
}

struct Session<'a> {
    writer: &'a Mutex<Tx>,
    stats: &'a Mutex<Stats>,
    alive: &'a AtomicBool,
    media: &'a Media<'a>,
    audio: &'a Audio<'a>,
    stream: &'a dyn Stream,
    link: Link,
}

/// What a session needs to move media to UDP.
struct Media<'a> {
    udp: &'a Mutex<Option<UdpTx>>,
    /// where a UDP socket the client turned off left the seq: the next one goes on from there (one key)
    udp_seq: AtomicU64,
    key: Option<[u8; 32]>,
    /// key of the client's datagrams (None on USB)
    up_key: Option<[u8; 32]>,
    peer: Option<std::net::SocketAddr>,
    /// pointer input arriving over UDP and TCP, merged
    input: Mutex<InputMerge>,
}

/// Datagrams from the client on the media socket: pointer moves, frame acknowledgements and NACKs. They
/// ride UDP so that one lost packet does not hold up everything behind it, as it would on TCP.
fn input_loop(session: &Session) {
    let Session { writer: w, media, stream, stats, alive, .. } = *session;
    let Some(key) = media.up_key else { return };
    let mut sock: Option<(u64, std::net::UdpSocket)> = None;
    let mut confirmed = false;
    let mut buf = [0u8; 2048];
    let mut cmds = Vec::new();
    while alive.load(Ordering::SeqCst) {
        {
            let udp = media.udp.lock().unwrap();
            if sock.as_ref().map(|s| s.0) != udp.as_ref().map(|u| u.id) {
                sock = udp.as_ref().and_then(|u| u.socket().ok().map(|s| (u.id, s)));
                if let Some((_, s)) = &sock {
                    let _ = s.set_read_timeout(Some(Duration::from_millis(100)));
                }
                confirmed = false;
            }
        }
        let Some((_, s)) = &sock else {
            std::thread::sleep(Duration::from_millis(100));
            continue;
        };
        let Ok(n) = s.recv(&mut buf) else { continue }; // timeout, or the port refused for a moment
        let Some((seq, body)) = crate::secure::open_datagram(&key, &buf[..n]) else { continue };
        let Some((&kind, p)) = body.split_first() else { continue };
        match kind {
            crate::input::KIND_INPUT => {
                cmds.clear();
                let sent = {
                    // held while the commands reach the OS: the TCP reader may hold a copy of the same
                    // presses, and a release must never overtake its press
                    let mut input = media.input.lock().unwrap();
                    let sent = input.datagram(seq, p, &mut cmds);
                    for c in &cmds {
                        let Cmd::Pointer(a, b, x, y) = *c;
                        stream.pointer(a, b, x, y);
                    }
                    sent
                };
                {
                    let mut s = stats.lock().unwrap();
                    if sent.is_some() {
                        s.input.on_move(now_us(), sent);
                    }
                    if cmds.iter().any(|c| matches!(c, Cmd::Pointer(PointerAction::Up, ..))) {
                        s.input.on_release();
                    }
                }
                if !confirmed {
                    confirmed = true;
                    // the client keeps moves on TCP until it hears this
                    // flags: bit 0 = "shown at" datagrams understood
                    if send(w, h2c::INPUT_UDP, &[&[1u8]]).is_ok() {
                        eprintln!("input over UDP");
                    }
                }
            }
            crate::input::KIND_SHOWN => {
                for &id in p.as_chunks::<4>().0 {
                    frame_shown(stats, u32::from_be_bytes(id), None);
                }
            }
            crate::input::KIND_SHOWN_AT => {
                for c in p.as_chunks::<8>().0 {
                    let id = u32::from_be_bytes([c[0], c[1], c[2], c[3]]);
                    frame_shown(stats, id, Some(u32::from_be_bytes([c[4], c[5], c[6], c[7]])));
                }
            }
            crate::input::KIND_NACK => {
                let _ = nack(media, p);
            }
            _ => {}
        }
    }
}

/// The client handed a frame to its display (FRAME_SHOWN over TCP or UDP), at `client_ms` on its clock
/// if it said.
fn frame_shown(stats: &Mutex<Stats>, id: u32, client_ms: Option<u32>) {
    let now = now_us();
    let mut s = stats.lock().unwrap();
    if let Some(ms) = client_ms {
        s.input.on_shown(id, ms);
    }
    if let Some(cap) = s.inflight.remove(&id) {
        s.acked += 1;
        let one_way = s.rtt_us / 2;
        s.latency.push(now.saturating_sub(cap).saturating_sub(one_way));
    }
    if let Some(token) = s.ltr.remove(&id) {
        s.ltr_acks.push(token);
    }
}

/// Missing chunks of a frame: u32 frame_id · u16 count · count × u16 index (NACK over TCP or UDP).
fn nack(media: &Media, p: &[u8]) -> std::io::Result<()> {
    if p.len() < 6 {
        return Ok(());
    }
    let frame = u32::from_be_bytes([p[0], p[1], p[2], p[3]]);
    let n = u16::from_be_bytes([p[4], p[5]]) as usize;
    let Some(list) = p.get(6..6 + 2 * n) else {
        return Ok(()); // cut short: an empty list would ask for the whole frame
    };
    let idx: Vec<u16> = list.as_chunks::<2>().0.iter().copied().map(u16::from_be_bytes).collect();
    if let Some(u) = media.udp.lock().unwrap().as_mut() {
        u.resend(frame, &idx)?;
    }
    Ok(())
}

/// Sends captured audio as it arrives; the format goes out first and whenever it changes.
fn audio_loop(session: &Session, rx: Receiver<AudioPacket>, opus: bool) -> Result<()> {
    let Session { writer: w, alive, stats, media, .. } = *session;
    let udp = media.udp;
    let mut format = (0u32, 0u8);
    let mut enc: Option<crate::audio_codec::OpusEnc> = None; // None: PCM (an older client, or a rate Opus does not take)
    while alive.load(Ordering::SeqCst) {
        let pkt = match rx.recv_timeout(Duration::from_millis(100)) {
            Ok(p) => p,
            Err(_) => continue, // timeout, or no capture running (all senders gone)
        };
        if (pkt.rate, pkt.channels) != format {
            format = (pkt.rate, pkt.channels);
            enc = if opus { crate::audio_codec::OpusEnc::new(pkt.rate, pkt.channels) } else { None };
            let codec = if enc.is_some() { crate::audio_codec::CODEC_OPUS } else { crate::audio_codec::CODEC_PCM };
            eprintln!("audio out: {} Hz, {} ch, {}", pkt.rate, pkt.channels, if enc.is_some() { "Opus" } else { "PCM" });
            send(w, h2c::AUDIO_CONFIG, &[&pkt.rate.to_be_bytes(), &[pkt.channels, codec]])?;
        }
        let packets = match enc.as_mut() {
            Some(e) => e.push(&pkt.pcm),
            None => vec![pkt.pcm],
        };
        {
            let mut s = stats.lock().unwrap();
            s.audio_bytes += packets.iter().map(|p| p.len() as u64).sum::<u64>();
            if !packets.is_empty() {
                s.last_media_us = now_us();
            }
        }
        for p in packets {
            let mut u = udp.lock().unwrap();
            match u.as_mut() {
                Some(u) => u.send_audio(&p)?,
                None => {
                    drop(u);
                    send(w, h2c::AUDIO, &[&p])?;
                }
            }
        }
    }
    Ok(())
}

fn writer_loop(
    session: &Session,
    rx: Receiver<Event>,
    sink: &Sink,
    p: &StreamParams,
    client_ru: bool,
    wifi_kbps: u32,
    audio_seen: &mut u64,
) -> Result<()> {
    let Session { writer: w, stream, stats, alive, media, link, audio } = *session;
    let udp = media.udp;
    let mut config: Option<(Vec<u8>, Vec<u8>)> = None; // latest SPS/PPS, prefixed to keyframes over UDP
    let mut udp_sock: Option<(u64, std::net::UdpSocket)> = None; // paced sending happens outside the lock
    let mut frame_id: u32 = 0;
    let mut waiting_key = true;
    let mut next_report = now_us() + 1_000_000;
    let wifi = link == Link::Net;
    let mut ping = if wifi { PingPlan::wifi() } else { PingPlan::usb() };
    let t_start = std::time::Instant::now();
    let mut first_frame = true;
    let mut rate = if wifi { RateControl::for_wifi(p.bitrate_kbps.min(wifi_kbps)) } else { RateControl::new(p.bitrate_kbps) };
    stream.set_bitrate(rate.cur); // Wi-Fi starts at its own cap (the pipeline may come from a USB session)

    let mut silence = SilenceGate::default(); // Wi-Fi: no video while the client does not answer
    let mut resuming = false; // waiting for the keyframe after a silence: skipped frames are not losses
    let mut asleep: Option<bool> = None; // what the client was last told
    let mut next_power = 0u64;
    while alive.load(Ordering::SeqCst) {
        let now = now_us();
        if now >= next_power {
            // the computer's screens went to sleep (or woke): the iPad goes dark with them
            let a = crate::platform::screens_asleep();
            if asleep != Some(a) {
                if asleep.is_some() || a {
                    eprintln!("{} screens {}", wall_clock(), if a { "asleep: telling the iPad" } else { "awake" });
                }
                send(w, h2c::SLEEP, &[&[a as u8]])?;
                asleep = Some(a);
            }
            next_power = now + 100_000;
        }
        let acks = std::mem::take(&mut stats.lock().unwrap().ltr_acks);
        for token in acks {
            stream.ack_ltr(token); // the client showed it: the encoder may refer recovery frames to it
        }
        if AUDIO_SWITCH.changed(audio_seen) {
            // switched on the iPad or in the computer's menu: apply here, tell the iPad what is in effect
            let m = audio.apply();
            eprintln!("audio mode: {m:?}");
            send(w, h2c::AUDIO_STATE, &[&[m as u8]])?;
        }
        let last_media = stats.lock().unwrap().last_media_us;
        if ping.due(now, last_media) {
            send(w, h2c::PING, &[&now.to_be_bytes()])?;
            ping.sent(now);
        }
        if wifi {
            let last_pong = stats.lock().unwrap().last_pong_us;
            match silence.update(now, last_pong) {
                Some(Silence::Began) => eprintln!("{} iPad silent for 1 s: holding video, pinging", wall_clock()),
                Some(Silence::Ended) => {
                    eprintln!("{} iPad answers again: resuming with a keyframe", wall_clock());
                    waiting_key = true;
                    resuming = true;
                    stream.request_keyframe();
                }
                None => {}
            }
        }
        if now >= next_report {
            let clock = wall_clock();
            let (log, text, window) = {
                let mut s = stats.lock().unwrap();
                s.target_kbps = rate.cur;
                s.transport = if udp.lock().unwrap().is_some() { "UDP" } else { "TCP" };
                let (log, text) = s.report(client_ru);
                (log, text, s.last)
            };
            let mut window = window;
            if let Some(u) = udp.lock().unwrap().as_mut() {
                let (sent, resent) = u.take_counts();
                // Wi-Fi loses packets at random (interference); FEC and NACKs repair that, so resends are
                // not congestion. Only an extreme share counts; lost frames (keyframe requests) and
                // latency are the real signals.
                if resent >= 50 && resent * 3 > sent {
                    window.dropped += 1;
                }
            }
            if let Some(kbps) = rate.update(window) {
                stream.set_bitrate(kbps);
            }
            eprintln!("{clock} {log}");
            send(w, h2c::STATS, &[text.as_bytes()])?;
            next_report = now + 1_000_000;
        }
        let ev = match rx.recv_timeout(Duration::from_millis(20)) {
            Ok(ev) => ev,
            Err(RecvTimeoutError::Timeout) => continue,
            Err(RecvTimeoutError::Disconnected) => bail!("encoder stopped"),
        };
        match ev {
            Event::Config { sps, pps } => {
                let over_udp = udp.lock().unwrap().is_some();
                config = Some((sps.clone(), pps.clone()));
                if over_udp {
                    continue; // goes out with the keyframe that follows
                }
                send(
                    w,
                    h2c::CONFIG,
                    &[
                        &(p.width as u16).to_be_bytes(),
                        &(p.height as u16).to_be_bytes(),
                        &(sps.len() as u16).to_be_bytes(),
                        &sps,
                        &(pps.len() as u16).to_be_bytes(),
                        &pps,
                    ],
                )?;
            }
            Event::Frame { data, capture_us, keyframe, ltr, recovery } => {
                if silence.silent() {
                    continue; // nobody listens; the overflow flag waits for the resume (a keyframe anyway)
                }
                if sink.overflow.swap(false, Ordering::SeqCst) {
                    // a frame was dropped on overflow — the stream is broken for the decoder until a keyframe
                    waiting_key = true;
                    stream.request_keyframe();
                    let mut s = stats.lock().unwrap();
                    s.dropped += 1;
                    s.overflow += 1;
                }
                if waiting_key && !keyframe {
                    if !resuming {
                        stats.lock().unwrap().dropped += 1; // shown in the overlay; rate control counted the overflow
                    }
                    continue;
                }
                waiting_key = false;
                resuming = false;
                if first_frame {
                    first_frame = false;
                    eprintln!("first frame sent {} ms after capture setup", t_start.elapsed().as_millis());
                }
                frame_id = frame_id.wrapping_add(1);
                {
                    let mut s = stats.lock().unwrap();
                    if s.inflight.len() > 256 {
                        s.inflight.clear();
                    }
                    s.inflight.insert(frame_id, capture_us);
                    if let Some(token) = ltr {
                        if s.ltr.len() > 64 {
                            s.ltr.clear(); // never confirmed (lost): the encoder makes new ones
                        }
                        s.ltr.insert(frame_id, token);
                    }
                    s.input.on_frame(capture_us, frame_id);
                    s.encode.push(now_us().saturating_sub(capture_us));
                    s.frames += 1;
                    s.bytes += data.len() as u64;
                    s.last_media_us = now_us();
                }
                let prepared = {
                    let mut u = udp.lock().unwrap();
                    match u.as_mut() {
                        Some(u) => {
                            let cfg = if keyframe { config.as_ref().map(|(s, p)| (s.as_slice(), p.as_slice())) } else { None };
                            if udp_sock.as_ref().map(|s| s.0) != Some(u.id) {
                                udp_sock = u.socket().ok().map(|s| (u.id, s)); // the client set up UDP anew
                            }
                            Some(u.prepare_frame(frame_id, keyframe, recovery, cfg, &data))
                        }
                        None => {
                            udp_sock = None;
                            None
                        }
                    }
                };
                match (prepared, udp_sock.as_ref().map(|s| &s.1)) {
                    // pace at ~4× the current target (at least 40 Mbit/s): fast enough not to add much delay
                    (Some(dgs), Some(sock)) => udp::send_paced(sock, &dgs, (rate.cur * 4).max(40_000))?,
                    _ => send(w, h2c::FRAME, &[&frame_id.to_be_bytes(), &[keyframe as u8 | (recovery as u8) << 2], &data])?,
                }
            }
        }
    }
    Ok(())
}

/// The iPad's bar sends two modifiers by their place on the keyboard (bit 4: the key next to Ctrl, bit 5:
/// the one after), so one bar fits every computer; this turns them into this system's keys
/// (bit 2 Alt/Option, bit 3 Cmd/Win/Super): a Mac's ⌥ and ⌘, a PC's Win/Super and Alt.
fn positional_mods(m: u8) -> u8 {
    let (second, third) = if cfg!(target_os = "macos") { (4, 8) } else { (8, 4) };
    let mut out = m & 0x0f;
    if m & 0x10 != 0 {
        out |= second;
    }
    if m & 0x20 != 0 {
        out |= third;
    }
    out
}

fn reader_loop(session: &Session, r: &mut Rx, left: &AtomicBool, recovery_ok: bool) -> Result<()> {
    let Session { writer: w, stream, stats, audio, media, .. } = *session;
    let mut typed = false;
    loop {
        let (ty, p) = r.recv()?;
        match ty {
            c2h::FRAME_SHOWN if p.len() >= 4 => {
                let ms = (p.len() >= 8).then(|| u32::from_be_bytes([p[4], p[5], p[6], p[7]]));
                frame_shown(stats, u32::from_be_bytes([p[0], p[1], p[2], p[3]]), ms)
            }
            c2h::PONG if p.len() >= 8 => {
                let sent = u64::from_be_bytes(p[..8].try_into().unwrap());
                let mut s = stats.lock().unwrap();
                let now = now_us();
                s.rtt_us = now.saturating_sub(sent);
                let rtt = s.rtt_us;
                s.rtts.push(rtt);
                s.last_pong_us = now;
            }
            c2h::KEYFRAME_REQ => {
                // payload 1: the client's decoder was reset and has no references left
                if recovery_ok && p.first() != Some(&1) {
                    stream.request_recovery(); // a small P-frame from a shown long-term reference
                } else {
                    stream.request_keyframe();
                }
                stats.lock().unwrap().dropped += 1; // the client lost a frame: counts for rate control
            }
            c2h::POINTER if p.len() >= 6 => {
                let action = match p[0] {
                    0 => PointerAction::Move,
                    1 => PointerAction::Down,
                    _ => PointerAction::Up,
                };
                let button = match p[1] {
                    1 => MouseButton::Right,
                    2 => MouseButton::Middle,
                    _ => MouseButton::Left,
                };
                let x = u16::from_be_bytes([p[2], p[3]]) as f64 / 65535.0;
                let y = u16::from_be_bytes([p[4], p[5]]) as f64 / 65535.0;
                // newer clients number presses and send them over UDP too: apply whichever copy came first
                let number = p.get(10..12).map(|b| u16::from_be_bytes([b[0], b[1]]));
                let mut input = media.input.lock().unwrap(); // held until the OS has it: see input_loop
                if !input.tcp(action, number) {
                    continue;
                }
                {
                    // optional client clock (ms) after the coordinates, for the touch-path measurement
                    let sent = p.get(6..10).map(|b| u32::from_be_bytes([b[0], b[1], b[2], b[3]]));
                    let mut s = stats.lock().unwrap();
                    match action {
                        PointerAction::Move => s.input.on_move(now_us(), sent),
                        PointerAction::Up => s.input.on_release(),
                        _ => {}
                    }
                }
                stream.pointer(action, button, x, y);
                drop(input);
            }
            c2h::SCROLL if p.len() >= 4 => {
                let dx = i16::from_be_bytes([p[0], p[1]]) as f64 / 32767.0;
                let dy = i16::from_be_bytes([p[2], p[3]]) as f64 / 32767.0;
                let _input = media.input.lock().unwrap(); // the platform's pointer state is one, as in input_loop
                stream.scroll(dx, dy);
            }
            c2h::UDP if p.len() >= 2 => {
                let port = u16::from_be_bytes([p[0], p[1]]);
                if let (Some(key), Some(mut addr)) = (media.key, media.peer) {
                    addr.set_port(port);
                    // only this thread sets up UDP: the seq read here is still the last one when it is replaced
                    let first_seq = media.udp.lock().unwrap().as_ref().map_or(media.udp_seq.load(Ordering::SeqCst), |u| u.next_seq());
                    match UdpTx::new(addr, key, first_seq) {
                        Ok(mut u) => {
                            // tell the client over TCP (it starts its "is UDP getting through?" clock
                            // only now) and send a first datagram right away
                            send(w, h2c::UDP_READY, &[])?;
                            let _ = u.send_probe();
                            *media.udp.lock().unwrap() = Some(u);
                            stream.request_keyframe(); // the client starts decoding from UDP
                            eprintln!("media over UDP to {addr}");
                        }
                        Err(e) => eprintln!("UDP unavailable: {e}"),
                    }
                }
            }
            c2h::UDP_OFF => {
                if let Some(u) = media.udp.lock().unwrap().take() {
                    media.udp_seq.store(u.next_seq(), Ordering::SeqCst);
                    stream.request_keyframe();
                    eprintln!("no UDP reached the client: media back over TCP");
                }
            }
            c2h::NACK if p.len() >= 6 => nack(media, &p)?,
            c2h::LEAVING => {
                eprintln!("iPad: switching to another computer");
                left.store(true, Ordering::SeqCst);
            }
            c2h::WAKE => {
                eprintln!("{} iPad touched: waking the screens", wall_clock());
                crate::platform::wake_screens();
            }
            c2h::LOG => eprintln!("iPad: {}", String::from_utf8_lossy(&p)),
            c2h::KEY_TEXT => {
                if !typed {
                    typed = true;
                    eprintln!("keyboard: first input of the session (text)"); // contents never logged: passwords
                }
                if let Ok(text) = std::str::from_utf8(&p) {
                    stream.key_text(text);
                }
            }
            c2h::KEY if p.len() >= 3 => {
                if !typed {
                    typed = true;
                    eprintln!("keyboard: first input of the session (key)");
                }
                let (hid, mods) = (u16::from_be_bytes([p[0], p[1]]), positional_mods(p[2]));
                if mods != 0 {
                    eprintln!("key: hid 0x{hid:02x} with {}{}{}{}", if mods & 1 != 0 { "ctrl " } else { "" },
                        if mods & 2 != 0 { "shift " } else { "" }, if mods & 4 != 0 { "alt " } else { "" },
                        if mods & 8 != 0 { "cmd" } else { "" });
                }
                stream.key(hid, mods);
            }
            c2h::AUDIO_MODE if !p.is_empty() => {
                audio.mode.set(AudioMode::from_u8(p[0])); // the writer applies it and answers
            }
            _ => {}
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Wi-Fi: 10 pings a second on a still screen (the radio must not doze), 4 while frames or audio flow.
    #[test]
    fn wifi_pings_fill_the_gaps() {
        let count = |media_every_us: Option<u64>| {
            let mut p = PingPlan::wifi();
            let (mut n, mut last_media) = (0, 0);
            for t in (1_000_000..2_000_000u64).step_by(1_000) {
                if let Some(e) = media_every_us {
                    if t % e == 0 {
                        last_media = t;
                    }
                }
                if p.due(t, last_media) {
                    p.sent(t);
                    n += 1;
                }
            }
            n
        };
        // 10/s whatever flows: at 4/s during video the iPad's radio dozed (silences of 1 s went from
        // ~0–11 to 50–120 an hour on 2026-12-16, one PONG came back 9.8 s late); no battery gain to lose
        assert_eq!(count(None), 10); // still screen, audio on the computer
        assert_eq!(count(Some(10_000)), 10); // audio every 10 ms
        assert_eq!(count(Some(40_000)), 10); // 25 fps
        assert_eq!(count(Some(200_000)), 10); // 5 fps
    }

    #[test]
    fn usb_pings_twice_a_second() {
        let mut p = PingPlan::usb();
        let n = (1_000_000..3_000_000u64).step_by(1_000).filter(|&t| p.due(t, 0) && { p.sent(t); true }).count();
        assert_eq!(n, 4);
    }

    #[test]
    fn the_overlay_shows_the_stream_size_after_the_transport() {
        let mut s = Stats { link: "Wi-Fi", transport: "UDP", size: (1280, 960), ..Default::default() };
        let (log, overlay) = s.report(false);
        assert!(overlay.starts_with("Wi-Fi · UDP · 1280×960 · 0 fps"), "{overlay}");
        assert!(log.starts_with("Wi-Fi · UDP · 1280×960 · "), "{log}");
        assert!(s.report(true).1.starts_with("Wi-Fi · UDP · 1280×960 · "));
    }

    #[test]
    fn low_latency_stream_size() {
        assert_eq!(low_latency_size(1664, 1248), (1280, 960)); // the iPad 4
        assert_eq!(low_latency_size(1280, 960), (1280, 960));
        assert_eq!(low_latency_size(1024, 768), (1024, 768)); // already small: kept
        let (w, h) = low_latency_size(1920, 1080);
        assert!(w % 16 == 0 && h % 16 == 0 && w * h <= 1280 * 960, "{w}x{h}");
        assert!((w as f64 / h as f64 - 16.0 / 9.0).abs() < 0.03, "{w}x{h}");
    }

    fn w(frames: u32, p95_ms: f64, dropped: u32) -> Window {
        Window { frames, p95_ms, dropped, acked: frames, pong_age_ms: 100.0, ..Default::default() }
    }

    #[test]
    fn positional_modifiers() {
        let mac = cfg!(target_os = "macos");
        assert_eq!(positional_mods(1 | 0x10), if mac { 1 | 4 } else { 1 | 8 }); // ctrl + ⊞/⌥
        assert_eq!(positional_mods(0x20), if mac { 8 } else { 4 }); // ⌘ / Alt
        assert_eq!(positional_mods(8), 8); // older clients: unchanged
    }

    #[test]
    fn rate_control_respects_low_cap() {
        for mut rc in [RateControl::new(1000), RateControl::for_wifi(1000)] {
            let calm = Window { rtt_ms: 10.0, ..w(60, 10.0, 0) };
            rc.update(Window { overflow: 1, ..calm });
            assert!(rc.cur <= rc.max);
            rc.cur = 990;
            for _ in 0..rc.calm_needed {
                rc.update(calm);
                assert!(rc.cur <= rc.max);
            }
            assert_eq!(rc.cur, rc.max);
        }
    }

    #[test]
    fn rate_control_backs_off_and_recovers() {
        let mut rc = RateControl::new(20000);
        assert_eq!(rc.update(w(58, 20.0, 0)), None); // already at max
        assert_eq!(rc.update(w(58, 150.0, 0)), Some(14000));
        assert_eq!(rc.update(w(58, 30.0, 2)), Some(9800)); // dropped frames
        assert_eq!(rc.update(w(3, 500.0, 0)), None); // too few frames to judge
        assert_eq!(rc.update(w(58, 20.0, 0)), None); // first calm second
        assert_eq!(rc.update(w(58, 20.0, 0)), Some(11270));
        for _ in 0..40 {
            rc.update(w(58, 20.0, 0));
        }
        assert_eq!(rc.cur, 20000);
        for _ in 0..40 {
            rc.update(w(58, 300.0, 0));
        }
        assert_eq!(rc.cur, RateControl::MIN_KBPS);
    }

    #[test]
    fn wifi_rate_control_recovers_at_typical_wifi_latency() {
        let mut rc = RateControl::for_wifi(20000);
        assert_eq!(rc.update(w(50, 200.0, 0)), Some(16000)); // a blip: gentle back-off
        for _ in 0..3 {
            rc.update(w(50, 45.0, 0)); // ordinary Wi-Fi p95
        }
        assert_eq!(rc.cur, 20000); // back at the top within a few seconds
        for _ in 0..20 {
            rc.update(w(50, 300.0, 0));
        }
        assert_eq!(rc.cur, RateControl::MIN_KBPS);
        let mut secs = 0;
        while rc.cur < 20000 {
            rc.update(w(50, 45.0, 0));
            secs += 1;
        }
        assert!(secs <= 14, "2 → 20 Mbit/s took {secs} s");
    }

    /// A Wi-Fi second: the client lost `lost` frames, pongs came back in `rtt_ms` (median)
    fn wf(p95_ms: f64, lost: u32, rtt_ms: f64) -> Window {
        Window { frames: 35, p95_ms, dropped: lost, acked: 35, pong_age_ms: 100.0, rtt_ms, ..Default::default() }
    }

    /// 17:42:47–17:44:21 on 2026-12-15: radio bursts (a lost frame every few seconds, repairs pushing p95 to
    /// 50–400 ms) while pings came back in 4–8 ms. The old controller sat at 2 Mbit/s for 2.5 minutes.
    #[test]
    fn wifi_radio_bursts_with_a_low_rtt_keep_the_rate() {
        let mut rc = RateControl::for_wifi(12000);
        for _ in 0..10 {
            rc.update(wf(30.0, 0, 6.0)); // calm baseline
        }
        let bursts = [
            (408.9, 2), (252.2, 3), (239.2, 2), (146.3, 1), (211.9, 0), (227.4, 1), (214.1, 0), (174.8, 0),
            (218.1, 1), (232.8, 1), (295.5, 1), (231.9, 1), (363.6, 2), (93.7, 0), (48.2, 0), (81.0, 0),
            (133.7, 0), (154.6, 1), (232.3, 0), (265.5, 2), (88.0, 0), (79.5, 0), (70.7, 0), (59.8, 0),
        ];
        let mut lowest = rc.cur;
        for (i, &(p95, lost)) in bursts.iter().enumerate() {
            rc.update(wf(p95, lost, if i % 7 == 0 { 9.0 } else { 5.0 }));
            lowest = lowest.min(rc.cur);
        }
        assert!(lowest >= 6000, "fell to {lowest} kbit/s on bursts with a low RTT");
        // repairs keep p95 at 50–100 ms once the bursts stop: still no congestion, back to the cap quickly
        let mut secs = 0;
        while rc.cur < 12000 {
            rc.update(wf(80.0, 0, 6.0));
            secs += 1;
            assert!(secs <= 5, "stuck at {} kbit/s", rc.cur);
        }
    }

    #[test]
    fn wifi_rising_rtt_is_congestion() {
        let mut rc = RateControl::for_wifi(12000);
        for _ in 0..10 {
            rc.update(wf(30.0, 0, 6.0));
        }
        // a queue builds up: pings slow down with the video, frames are not lost yet
        assert_eq!(rc.update(wf(140.0, 0, 70.0)), Some(9600));
        assert_eq!(rc.update(wf(120.0, 0, 55.0)), Some(7680));
        // high latency with a moderately raised RTT counts too
        assert_eq!(rc.update(wf(150.0, 0, 25.0)), Some(6144));
        // a single slow pong among fast ones does not move the median: not congestion
        assert_eq!(rc.update(wf(40.0, 0, 7.0)), Some(7372));
        // the baseline is a minimum over the last half-minute, so a long queue does not become "normal"
        for _ in 0..20 {
            rc.update(wf(200.0, 0, 90.0));
        }
        assert_eq!(rc.cur, RateControl::MIN_KBPS);
    }

    #[test]
    fn wifi_steady_loss_cuts_gently_and_not_below_half() {
        let mut rc = RateControl::for_wifi(12000);
        for _ in 0..10 {
            rc.update(wf(30.0, 0, 6.0));
        }
        // one lost frame: hold, do not cut
        assert_eq!(rc.update(wf(200.0, 1, 6.0)), None);
        assert_eq!(rc.cur, 12000);
        // a loss nearly every second for a minute: a mild cut, but never into the blur zone
        for _ in 0..60 {
            rc.update(wf(200.0, 2, 6.0));
        }
        assert!(rc.cur < 12000, "a loss every second should cost something");
        assert!(rc.cur >= 6000, "fell to {} kbit/s on loss alone", rc.cur);
    }

    #[test]
    fn wifi_host_queue_overflow_is_congestion() {
        let mut rc = RateControl::for_wifi(12000);
        rc.update(wf(30.0, 0, 6.0));
        let w = Window { overflow: 1, ..wf(30.0, 0, 6.0) };
        assert_eq!(rc.update(w), Some(9600));
    }

    #[test]
    fn wifi_without_rtt_samples_falls_back_to_latency() {
        // no pong in the window (rtt 0) but pongs not overdue either: judge by p95 as before
        let mut rc = RateControl::for_wifi(12000);
        assert_eq!(rc.update(wf(300.0, 0, 0.0)), Some(9600));
    }

    #[test]
    fn median_of_rtt_samples() {
        assert_eq!(median_ms(&mut []), 0.0);
        assert_eq!(median_ms(&mut [5000, 400_000, 6000]), 6.0);
        assert_eq!(median_ms(&mut [8000, 4000]), 8.0);
    }

    #[test]
    fn silence_gate_holds_video_until_the_client_answers_again() {
        let mut g = SilenceGate::default();
        // no pong yet (session start): never silent
        assert_eq!(g.update(5_000_000, 0), None);
        assert!(!g.silent());
        // pongs every 100 ms: fine
        assert_eq!(g.update(5_000_000, 4_950_000), None);
        // 1 s without one: hold video, said once
        assert_eq!(g.update(5_950_000, 4_950_000), None);
        assert_eq!(g.update(5_960_001, 4_950_000), Some(Silence::Began));
        assert!(g.silent());
        assert_eq!(g.update(9_000_000, 4_950_000), None);
        // the first pong: resume (with a keyframe), said once
        assert_eq!(g.update(9_010_000, 9_005_000), Some(Silence::Ended));
        assert!(!g.silent());
        assert_eq!(g.update(9_020_000, 9_005_000), None);
    }

    #[test]
    fn audio_switch_reports_each_change_once() {
        let s = AudioSwitch::new(AudioMode::Computer);
        let mut seen = s.generation();
        assert!(!s.changed(&mut seen));
        s.set(AudioMode::Ipad); // from the menu
        assert_eq!(s.get(), AudioMode::Ipad);
        assert!(s.changed(&mut seen));
        assert!(!s.changed(&mut seen));
        s.set(AudioMode::Ipad); // the iPad asks for what is already set: it still wants an answer
        assert!(s.changed(&mut seen));
    }

    #[test]
    fn shown_long_term_references_are_acknowledged_once() {
        let stats = Mutex::new(Stats::default());
        {
            let mut s = stats.lock().unwrap();
            s.inflight.insert(7, 1);
            s.inflight.insert(8, 2);
            s.ltr.insert(7, 53); // frame 7 carried LTR token 53
        }
        frame_shown(&stats, 8, None);
        assert!(stats.lock().unwrap().ltr_acks.is_empty());
        frame_shown(&stats, 7, None);
        frame_shown(&stats, 7, None); // a repeated acknowledgement
        assert_eq!(stats.lock().unwrap().ltr_acks, vec![53]);
    }

    #[test]
    fn silence_counts_as_congestion() {
        let mut rc = RateControl::for_wifi(12000);
        // frames go out but none are confirmed and the latency sample is empty: back off, never grow
        let silent = Window { frames: 24, p95_ms: 0.0, dropped: 0, acked: 0, pong_age_ms: 2500.0, ..Default::default() };
        assert_eq!(rc.update(silent), Some(9600));
        assert_eq!(rc.update(silent), Some(7680));
    }
}

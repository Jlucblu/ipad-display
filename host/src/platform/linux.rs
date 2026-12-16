//! Linux host on GNOME (Wayland): Mutter's own D-Bus APIs do what the macOS adapter does with
//! private frameworks, with no portal dialogs and no root:
//! - org.gnome.Mutter.ScreenCast RecordVirtual — a virtual monitor, streamed over PipeWire;
//! - org.gnome.Mutter.RemoteDesktop — pointer, scroll and keyboard input aimed at that monitor;
//! - PipeWire directly (linux_pw.c): frames + the cursor as metadata, blended in by us; then
//!   GStreamer: appsrc → VA-API scaler + H.264 encoder (x264 as a fallback) → appsink;
//! - system audio: the default sink's monitor through PipeWire, muted locally with wpctl.
use super::gst::{self, Element, Pipeline};
use super::{AudioCapture, AudioPacket, Display, DisplayOptions, Event, MouseButton, PointerAction, Sink, Stream, StreamParams};
use anyhow::{anyhow, bail, Context, Result};
use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::SyncSender;
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};
use zbus::blocking::Connection;
use zbus::zvariant::{OwnedObjectPath, OwnedValue, Value};

pub use super::mdns::advertise;

pub fn now_us() -> u64 {
    let mut ts = libc_timespec { tv_sec: 0, tv_nsec: 0 };
    unsafe { clock_gettime(1, &mut ts) }; // CLOCK_MONOTONIC: the same clock GStreamer's system clock uses
    ts.tv_sec as u64 * 1_000_000 + ts.tv_nsec as u64 / 1000
}

#[repr(C)]
struct libc_timespec {
    tv_sec: i64,
    tv_nsec: i64,
}
extern "C" {
    fn clock_gettime(clk: i32, ts: *mut libc_timespec) -> i32;
}

pub fn run_main_loop() -> ! {
    loop {
        std::thread::park();
    }
}

pub fn is_app_bundle() -> bool {
    false
}

pub fn start_app_mode() -> Result<()> {
    Ok(())
}

pub fn run_app() -> ! {
    run_main_loop()
}

pub fn set_status(_s: super::Status) {}

/// Pairing is confirmed in the terminal (secure.rs) when there is no GUI.
pub fn ask_pairing(_peer: &str, _code: &str) -> bool {
    false
}

// ---------- power: blanked screens, waking them, the lid ----------
// GNOME blanks the screens (DisplayConfig PowerSaveMode != 0, the screen shield active) before it
// locks, and logind announces a suspend; the lid state comes from logind too. Polled every 0.5 s on
// a thread of its own (a missed D-Bus call keeps the previous state).

static SCREENS_ASLEEP: AtomicBool = AtomicBool::new(false);
static SYSTEM_ASLEEP: AtomicBool = AtomicBool::new(false);
static LID_CLOSED: AtomicBool = AtomicBool::new(false);

pub fn watch_power() {
    static ONCE: std::sync::Once = std::sync::Once::new();
    ONCE.call_once(|| {
        let Ok(session) = bus() else { return };
        let system = Connection::system().ok();
        let _ = std::thread::Builder::new().name("ipd-power".into()).spawn(move || loop {
            let blanked = get_prop(&session, "org.gnome.Mutter.DisplayConfig", "/org/gnome/Mutter/DisplayConfig", "org.gnome.Mutter.DisplayConfig", "PowerSaveMode")
                .ok()
                .and_then(|v| i32::try_from(v).ok())
                .is_some_and(|m| m != 0);
            let shield = session
                .call_method(Some("org.gnome.ScreenSaver"), "/org/gnome/ScreenSaver", Some("org.gnome.ScreenSaver"), "GetActive", &())
                .ok()
                .and_then(|m| m.body().deserialize::<bool>().ok())
                .unwrap_or(false);
            SCREENS_ASLEEP.store(blanked || shield, Ordering::SeqCst);
            if let Some(sys) = &system {
                let p = |name: &str| {
                    get_prop(sys, "org.freedesktop.login1", "/org/freedesktop/login1", "org.freedesktop.login1.Manager", name)
                        .ok()
                        .and_then(|v| bool::try_from(v).ok())
                };
                if let Some(l) = p("LidClosed") {
                    LID_CLOSED.store(l, Ordering::SeqCst);
                }
                if let Some(s) = p("PreparingForSleep") {
                    SYSTEM_ASLEEP.store(s, Ordering::SeqCst);
                }
            }
            std::thread::sleep(Duration::from_millis(500));
        });
    });
}

pub fn screens_asleep() -> bool {
    SCREENS_ASLEEP.load(Ordering::SeqCst) || SYSTEM_ASLEEP.load(Ordering::SeqCst)
}

/// Like a key press: lifts the blank (the lock screen shows if the session is locked).
pub fn wake_screens() {
    if let Ok(c) = bus() {
        let _ = c.call_method(Some("org.gnome.ScreenSaver"), "/org/gnome/ScreenSaver", Some("org.gnome.ScreenSaver"), "SetActive", &(false,));
        let _ = c.call_method(
            Some("org.gnome.Mutter.DisplayConfig"),
            "/org/gnome/Mutter/DisplayConfig",
            Some("org.freedesktop.DBus.Properties"),
            "Set",
            &("org.gnome.Mutter.DisplayConfig", "PowerSaveMode", Value::I32(0)),
        );
    }
}

pub fn lid_closed() -> bool {
    LID_CLOSED.load(Ordering::SeqCst)
}

// ---------- Mutter D-Bus ----------

const RD_BUS: &str = "org.gnome.Mutter.RemoteDesktop";
const RD_SESSION: &str = "org.gnome.Mutter.RemoteDesktop.Session";
const SC_BUS: &str = "org.gnome.Mutter.ScreenCast";

fn bus() -> Result<Connection> {
    Connection::session().context("no D-Bus session bus (is this a desktop session?)")
}

fn get_prop(c: &Connection, dest: &str, path: &str, iface: &str, name: &str) -> Result<OwnedValue> {
    let m = c.call_method(Some(dest), path, Some("org.freedesktop.DBus.Properties"), "Get", &(iface, name))?;
    Ok(m.body().deserialize::<OwnedValue>()?)
}

struct LinuxDisplay {
    conn: Connection,
    /// Mutter ended the session (screen locked, shell restarted): this display is gone for good
    dead: Arc<AtomicBool>,
    rd: OwnedObjectPath,
    stream: OwnedObjectPath,
    node: u32,
    /// size of the monitor in pixels (what PipeWire delivers)
    px: (u32, u32),
    scale: u32,
    refresh: u32,
    /// the virtual monitor of the last stream and the layout before it appeared: the monitor lives as
    /// long as this display, so a new stream on it (another stream size) finds it already there
    monitor: Mutex<Option<(String, Snapshot)>>,
}

/// org.gnome.desktop.interface text-scaling-factor (1.0 when unknown)
fn text_scaling() -> f64 {
    std::process::Command::new("gsettings")
        .args(["get", "org.gnome.desktop.interface", "text-scaling-factor"])
        .output()
        .ok()
        .and_then(|o| String::from_utf8_lossy(&o.stdout).trim().parse().ok())
        .unwrap_or(1.0)
}

pub fn create_display(o: &DisplayOptions) -> Result<Box<dyn Display>> {
    gst::init();
    let conn = bus()?;
    let scale = if o.hidpi { 2 } else { 1 };
    // GNOME's "text scaling" (Accessibility → Large Text, or a tweak) enlarges every app; the default
    // 1024x768 grows by it so apps on the iPad get the room they have on a Mac host
    let (w, h) = match text_scaling() {
        f if (o.width, o.height) == (1024, 768) && f > 1.01 => {
            let (w, h) = (((o.width as f64 * f) as u32 + 7) & !7, ((o.height as f64 * f) as u32 + 7) & !7);
            eprintln!("GNOME text scaling {f}: virtual display {w}x{h} pt instead of {}x{}", o.width, o.height);
            (w, h)
        }
        _ => (o.width, o.height),
    };
    // a remote-desktop session owns the input devices; the screencast session is tied to it
    let rd: OwnedObjectPath = conn
        .call_method(Some(RD_BUS), "/org/gnome/Mutter/RemoteDesktop", Some(RD_BUS), "CreateSession", &())
        .context("Mutter RemoteDesktop is not available (GNOME on Wayland is required)")?
        .body()
        .deserialize()?;
    let id: String = get_prop(&conn, RD_BUS, rd.as_str(), RD_SESSION, "SessionId")?.try_into()?;
    let mut opts: HashMap<&str, Value> = HashMap::new();
    opts.insert("remote-desktop-session-id", Value::from(id.as_str()));
    let sc: OwnedObjectPath =
        conn.call_method(Some(SC_BUS), "/org/gnome/Mutter/ScreenCast", Some(SC_BUS), "CreateSession", &(opts,))?.body().deserialize()?;
    let mut rec: HashMap<&str, Value> = HashMap::new();
    // the cursor as metadata: its real image and position come with every buffer, also when only the
    // cursor moves (embedded mode sends nothing then, and the cursor crawls on a still screen)
    rec.insert("cursor-mode", Value::U32(2));
    rec.insert("is-platform", Value::Bool(true)); // a real monitor of the desktop, not a hidden one
    let stream: OwnedObjectPath = conn
        .call_method(Some(SC_BUS), sc.as_str(), Some("org.gnome.Mutter.ScreenCast.Session"), "RecordVirtual", &(rec,))?
        .body()
        .deserialize()?;

    let rule = zbus::MatchRule::builder()
        .msg_type(zbus::message::Type::Signal)
        .interface("org.gnome.Mutter.ScreenCast.Stream")?
        .member("PipeWireStreamAdded")?
        .path(stream.as_str())?
        .build();
    let mut signals = zbus::blocking::MessageIterator::for_match_rule(rule, &conn, Some(4))?;
    // GNOME closes remote-desktop sessions when the screen locks; the stream goes with it
    let dead = Arc::new(AtomicBool::new(false));
    {
        let closed = zbus::MatchRule::builder()
            .msg_type(zbus::message::Type::Signal)
            .interface(RD_SESSION)?
            .member("Closed")?
            .path(rd.as_str())?
            .build();
        let mut it = zbus::blocking::MessageIterator::for_match_rule(closed, &conn, Some(4))?;
        let dead = dead.clone();
        std::thread::Builder::new().name("ipd-closed".into()).spawn(move || {
            if let Some(Ok(_)) = it.next() {
                // (dead already set: we closed it ourselves)
                if !dead.swap(true, Ordering::SeqCst) {
                    eprintln!("Mutter closed the remote-desktop session (screen locked?)");
                    // the screen is locking: the iPad goes dark now, before its session ends (the
                    // power poll confirms it within 0.5 s); otherwise it flashes its picker first
                    SCREENS_ASLEEP.store(true, Ordering::SeqCst);
                }
            }
        })?;
    }
    conn.call_method(Some(RD_BUS), rd.as_str(), Some(RD_SESSION), "Start", &())?;
    let (tx, rx) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        if let Some(Ok(m)) = signals.next() {
            let _ = tx.send(m.body().deserialize::<u32>().ok());
        }
    });
    let node = rx
        .recv_timeout(Duration::from_secs(5))
        .ok()
        .flatten()
        .ok_or_else(|| anyhow!("Mutter did not start the virtual monitor's stream"))?;
    Ok(Box::new(LinuxDisplay { conn, dead, rd, stream, node, px: (w * scale, h * scale), scale, refresh: o.refresh, monitor: Mutex::new(None) }))
}

impl Drop for LinuxDisplay {
    fn drop(&mut self) {
        self.dead.store(true, Ordering::SeqCst);
        let _ = self.conn.call_method(Some(RD_BUS), self.rd.as_str(), Some(RD_SESSION), "Stop", &());
    }
}

/// NVENC failed once in this process (no CUDA/GL interop, say): VA-API from then on.
static NV_FAILED: AtomicBool = AtomicBool::new(false);

/// The H.264 encoder: NVENC when present (NVIDIA: ~3.5 ms for upload, scaling and encoding against
/// ~12.5 ms on a Radeon 680M), then VA-API (AMD/Intel), otherwise x264. IPD_ENCODER=nv|va|x264 overrides.
fn encoder_chain(p: &StreamParams) -> String {
    let want = std::env::var("IPD_ENCODER").unwrap_or_default();
    let nv = (want.is_empty() || want == "nv")
        && !NV_FAILED.load(Ordering::SeqCst)
        && ["nvh264enc", "glupload", "glcolorconvert", "glcolorscale"].iter().all(|e| gst::has_element(e));
    let va = !nv && want != "x264" && gst::has_element("vah264enc") && gst::has_element("vapostproc");
    let gop = (p.fps * 60).min(1024); // vah264enc allows at most 1024
    if nv {
        // scaled on the GPU through OpenGL (on the NVIDIA card, like the encoder); RGBA goes into NVENC
        // as is (it converts to YUV itself); no B-frames, a frame comes out as soon as it went in
        format!(
            "glupload ! glcolorconvert ! glcolorscale ! video/x-raw(memory:GLMemory),width={w},height={h},format=RGBA ! \
             nvh264enc name=enc preset=p1 tune=ultra-low-latency zerolatency=true bframes=0 gop-size={gop} \
             rc-mode=vbr bitrate={kbps} vbv-buffer-size={cpb} qp-min-i=22 qp-min-p=22 ! video/x-h264,profile=high",
            w = p.width, h = p.height, kbps = p.bitrate_kbps, cpb = p.bitrate_kbps / 2
        )
    } else if va {
        // no B-frames, one reference: the iPad shows each frame as soon as it is decoded
        format!(
            "vapostproc ! video/x-raw(memory:VAMemory),width={w},height={h},format=NV12 ! \
             vah264enc name=enc b-frames=0 ref-frames=1 key-int-max={gop} rate-control=vbr bitrate={kbps} min-qp=22 \
             cpb-size={cpb} target-usage=7 min-force-key-unit-interval=0",
            w = p.width, h = p.height, kbps = p.bitrate_kbps, cpb = p.bitrate_kbps / 2
        )
    } else {
        format!(
            "videoconvert ! videoscale ! video/x-raw,width={w},height={h},format=NV12 ! \
             x264enc name=enc tune=zerolatency speed-preset=ultrafast bframes=0 key-int-max={gop} bitrate={kbps} \
             vbv-buf-capacity=500 ! video/x-h264,profile=high",
            w = p.width, h = p.height, kbps = p.bitrate_kbps
        )
    }
}

impl Display for LinuxDisplay {
    fn start_stream(&self, p: &StreamParams, sink: Arc<Sink>) -> Result<Box<dyn Stream>> {
        let (pw, ph) = self.px;
        let (node, fps, params) = (self.node, self.refresh.max(p.fps), *p);
        // frames come from linux_pw.c at most fps a second (the framerate in the caps is what the
        // encoder spreads the bitrate over); a frame that finds the encoder busy replaces the queued one
        let describe = move |kbps: u32| {
            format!(
                "appsrc name=src is-live=true format=time do-timestamp=true max-buffers=1 leaky-type=upstream \
                 caps=video/x-raw,format=BGRx,width={pw},height={ph},framerate={fps}/1 ! {enc} ! \
                 h264parse ! video/x-h264,stream-format=avc,alignment=au ! \
                 appsink name=sink sync=false max-buffers=4",
                enc = encoder_chain(&StreamParams { bitrate_kbps: kbps, ..params })
            )
        };
        let kept = still_listed(self.monitor.lock().unwrap_or_else(|e| e.into_inner()).clone(), &connectors(&self.conn));
        let before = kept.as_ref().map(|(_, b)| b.clone()).unwrap_or_else(|| snapshot(&self.conn));
        let source = PwSource { node, w: pw, h: ph, fps };
        let capture = Arc::new(Capture::start(Box::new(describe), source, p.bitrate_kbps)?);
        let (connector, scale) = match kept {
            Some((c, _)) => {
                let s = scale_of(&self.conn, &c).unwrap_or(1.0);
                eprintln!("virtual monitor {c} kept at scale {s}");
                (c, s)
            }
            None => {
                let (c, s) = setup_monitor(&self.conn, &before, self.scale)?;
                eprintln!("virtual monitor {c} at scale {s}");
                (c, s)
            }
        };
        *self.monitor.lock().unwrap_or_else(|e| e.into_inner()) = Some((connector.clone(), before.clone()));
        // after a monitor reconfiguration Mutter hardly sends frames to a stream that was already
        // connected; a fresh connection gets the full rate again
        capture.restart();
        let stop = Arc::new(AtomicBool::new(false));
        let pull = {
            let (capture, stop, dead) = (capture.clone(), stop.clone(), self.dead.clone());
            std::thread::Builder::new().name("ipd-video".into()).spawn(move || pull_video(&capture, &sink, &stop, &dead))?
        };
        let input = Input { conn: self.conn.clone(), rd: self.rd.clone(), stream: self.stream.clone(), held: Mutex::new(Vec::new()) };
        // pointer coordinates are in the monitor's logical size
        let logical = Arc::new(Mutex::new((pw as f64 / scale, ph as f64 / scale)));
        // Mutter may rebuild the layout (another monitor plugged in, the lid closed, settings changed):
        // put the scale back, and reconnect the capture after every reconfiguration
        let watch = {
            let (conn, stop, logical, want, before, capture) =
                (self.conn.clone(), stop.clone(), logical.clone(), self.scale as f64, before.clone(), capture.clone());
            let mut serial = display_state(&conn).map(|s| s.0).unwrap_or(0);
            std::thread::Builder::new().name("ipd-scale".into()).spawn(move || {
                let mut wrong_since: Option<Instant> = None;
                while !stop.load(Ordering::SeqCst) {
                    std::thread::sleep(Duration::from_millis(250));
                    let Ok(state) = display_state(&conn) else { continue };
                    if state.0 != serial {
                        serial = state.0;
                        eprintln!("monitor configuration changed — reconnecting the capture");
                        capture.restart();
                    }
                    let Some(s) = state.2.iter().find(|l| l.5.iter().any(|m| m.0 == connector)).map(|l| l.2) else { continue };
                    *logical.lock().unwrap_or_else(|e| e.into_inner()) = (pw as f64 / s, ph as f64 / s);
                    if (s - want).abs() < 0.01 {
                        wrong_since = None;
                        continue;
                    }
                    // act only on a wrong scale that lasts (Mutter passes through intermediate states)
                    let since = *wrong_since.get_or_insert_with(Instant::now);
                    if since.elapsed() > Duration::from_secs(1) {
                        eprintln!("HiDPI: {connector} went to scale {s}, restoring {want}");
                        if let Err(e) = apply_scale(&conn, &connector, want, &before) {
                            eprintln!("HiDPI: {e:#}");
                        }
                        wrong_since = Some(Instant::now() + Duration::from_secs(4)); // at most every 5 s
                    }
                }
            })?
        };
        Ok(Box::new(LinuxStream { capture, stop, dead: self.dead.clone(), threads: Mutex::new(vec![pull, watch]), input, logical }))
    }
    fn describe(&self) -> String {
        format!("Mutter virtual monitor {}x{} px (scale {}), PipeWire node {}", self.px.0, self.px.1, self.scale, self.node)
    }
}

/// The capture + encoder pipeline, rebuilt on demand (see restart).
struct Capture {
    describe: Box<dyn Fn(u32) -> String + Send + Sync>,
    source: PwSource,
    kbps: std::sync::atomic::AtomicU32,
    /// the bitrate the encoder has now, and when it was set
    applied: Mutex<(u32, Instant)>,
    /// the encoder restarts its sequence on a bitrate change (VA-API)
    restarts_on_change: bool,
    cur: Mutex<Running>,
    /// set by restart(), acted on by the pulling thread between frames
    rebuild: AtomicBool,
}

struct Running {
    // the PipeWire stream goes first (fields drop in order): it pushes into the pipeline
    pw: PwStream,
    pipe: Arc<Pipeline>,
    enc: Arc<Element>,
    sink: Arc<Element>,
    /// the encoder is NVENC
    nv: bool,
}

#[derive(Clone, Copy)]
struct PwSource {
    node: u32,
    w: u32,
    h: u32,
    fps: u32,
}

#[repr(C)]
struct IpdPw {
    _p: [u8; 0],
}
type EmitFn = extern "C" fn(ctx: *mut std::ffi::c_void, pw: *mut IpdPw, w: i32, h: i32);
extern "C" {
    fn ipd_pw_start(node: u32, w: i32, h: i32, fps: i32, emit: EmitFn, ctx: *mut std::ffi::c_void, timeout_ms: i32, err: *mut u8, errlen: usize) -> *mut IpdPw;
    fn ipd_pw_stop(p: *mut IpdPw);
    fn ipd_pw_failed(p: *mut IpdPw) -> i32;
    fn ipd_pw_kick(p: *mut IpdPw);
    fn ipd_pw_compose(p: *mut IpdPw, dst: *mut u8, stride: i32);
}

/// What the PipeWire thread pushes into: the pipeline's appsrc and the size its caps say.
struct EmitCtx {
    appsrc: Arc<Element>,
    size: Mutex<(i32, i32)>,
    fps: u32,
}

extern "C" fn on_emit(ctx: *mut std::ffi::c_void, pw: *mut IpdPw, w: i32, h: i32) {
    let c = unsafe { &*(ctx as *const EmitCtx) };
    {
        let mut s = c.size.lock().unwrap_or_else(|e| e.into_inner());
        if *s != (w, h) {
            *s = (w, h);
            c.appsrc.set_caps(&format!("video/x-raw,format=BGRx,width={w},height={h},framerate={}/1", c.fps));
        }
    }
    c.appsrc.push_with(w as usize * h as usize * 4, |dst| unsafe { ipd_pw_compose(pw, dst, w * 4) });
}

/// A PipeWire connection to the virtual monitor (linux_pw.c), stopped on drop.
struct PwStream {
    p: *mut IpdPw,
    ctx: *mut EmitCtx,
}
unsafe impl Send for PwStream {}
unsafe impl Sync for PwStream {}

impl PwStream {
    fn start(s: PwSource, appsrc: Arc<Element>) -> Result<PwStream> {
        let ctx = Box::into_raw(Box::new(EmitCtx { appsrc, size: Mutex::new((s.w as i32, s.h as i32)), fps: s.fps }));
        let mut err = [0u8; 256];
        let p = unsafe { ipd_pw_start(s.node, s.w as i32, s.h as i32, s.fps as i32, on_emit, ctx as *mut _, 5000, err.as_mut_ptr(), err.len()) };
        if p.is_null() {
            drop(unsafe { Box::from_raw(ctx) });
            let n = err.iter().position(|&b| b == 0).unwrap_or(err.len());
            bail!("PipeWire: {}", String::from_utf8_lossy(&err[..n]));
        }
        Ok(PwStream { p, ctx })
    }
    fn failed(&self) -> bool {
        unsafe { ipd_pw_failed(self.p) != 0 }
    }
    fn kick(&self) {
        unsafe { ipd_pw_kick(self.p) }
    }
}

impl Drop for PwStream {
    fn drop(&mut self) {
        unsafe {
            ipd_pw_stop(self.p); // joins the PipeWire thread (NULL: stopped already): no callback runs after this
            drop(Box::from_raw(self.ctx));
        }
    }
}

impl Capture {
    fn launch(desc: &str, source: PwSource) -> Result<Running> {
        let pipe = Arc::new(Pipeline::launch(desc)?);
        let enc = Arc::new(pipe.by_name("enc").ok_or_else(|| anyhow!("no encoder element"))?);
        let sink = Arc::new(pipe.by_name("sink").ok_or_else(|| anyhow!("no appsink"))?);
        let src = Arc::new(pipe.by_name("src").ok_or_else(|| anyhow!("no appsrc"))?);
        // no waiting for PLAYING: the sink prerolls only on the first frame, which comes from PipeWire next
        pipe.play(Duration::ZERO)?;
        let pw = PwStream::start(source, src)?;
        Ok(Running { pw, pipe, enc, sink, nv: desc.contains("nvh264enc") })
    }
    fn start(describe: Box<dyn Fn(u32) -> String + Send + Sync>, source: PwSource, kbps: u32) -> Result<Capture> {
        let mut desc = describe(kbps);
        let r = match Self::launch(&desc, source) {
            Err(e) if desc.contains("nvh264enc") => {
                eprintln!("capture: NVENC unavailable ({e:#}) — using VA-API");
                NV_FAILED.store(true, Ordering::SeqCst);
                desc = describe(kbps);
                Self::launch(&desc, source)?
            }
            r => r?,
        };
        // VA-API (also after an NVENC fallback); x264 and NVENC change the rate in place
        let restarts_on_change = !desc.contains("x264enc");
        Ok(Capture {
            describe,
            source,
            kbps: kbps.into(),
            applied: Mutex::new((kbps, Instant::now())),
            restarts_on_change,
            cur: Mutex::new(r),
            rebuild: AtomicBool::new(false),
        })
    }
    fn restart(&self) {
        self.rebuild.store(true, Ordering::SeqCst);
    }
    /// Hands the target bitrate to the encoder. VA-API encoders restart their sequence (a full
    /// keyframe) on every change, which on Wi-Fi feeds the congestion the change reacts to; so
    /// there small changes wait for a keyframe that is sent anyway, and only a sharp drop (40%+)
    /// goes through at once, at most every 3 s. x264 changes the rate in place.
    fn apply_bitrate(&self, keyframe_coming: bool) {
        let want = self.kbps.load(Ordering::SeqCst);
        let mut a = self.applied.lock().unwrap_or_else(|e| e.into_inner());
        if a.0 == want {
            return;
        }
        let sharp_drop = (want as u64) * 100 <= (a.0 as u64) * 60 && a.1.elapsed() > Duration::from_secs(3);
        if self.restarts_on_change && !self.uses_nv() && !keyframe_coming && !sharp_drop {
            return;
        }
        self.running().1.set_uint("bitrate", want);
        *a = (want, Instant::now());
    }
    /// The PipeWire stream died (the monitor went away, PipeWire restarted).
    fn source_failed(&self) -> bool {
        let r = self.cur.lock().unwrap_or_else(|e| e.into_inner());
        !r.pw.p.is_null() && r.pw.failed()
    }
    /// Sends the current picture again now (an asked-for keyframe needs a frame to encode).
    fn kick(&self) {
        let r = self.cur.lock().unwrap_or_else(|e| e.into_inner());
        if !r.pw.p.is_null() {
            r.pw.kick();
        }
    }
    fn uses_nv(&self) -> bool {
        self.cur.lock().unwrap_or_else(|e| e.into_inner()).nv
    }
    fn running(&self) -> (Arc<Pipeline>, Arc<Element>, Arc<Element>) {
        let r = self.cur.lock().unwrap_or_else(|e| e.into_inner());
        (r.pipe.clone(), r.enc.clone(), r.sink.clone())
    }
    /// Replaces the pipeline if a restart was asked for; the old one stops first (one consumer at a time).
    fn maybe_rebuild(&self) {
        if !self.rebuild.swap(false, Ordering::SeqCst) {
            return;
        }
        let mut r = self.cur.lock().unwrap_or_else(|e| e.into_inner());
        // one consumer at a time: the old connection goes before the new one is made
        unsafe { ipd_pw_stop(std::mem::replace(&mut r.pw.p, std::ptr::null_mut())) };
        let _ = r.pipe.set_null();
        let kbps = self.kbps.load(Ordering::SeqCst);
        match Self::launch(&(self.describe)(kbps), self.source) {
            Ok(n) => {
                *r = n;
                *self.applied.lock().unwrap_or_else(|e| e.into_inner()) = (kbps, Instant::now());
            }
            Err(e) => {
                eprintln!("capture: reconnect failed: {e:#}");
                self.rebuild.store(true, Ordering::SeqCst); // try again on the next round
                std::thread::sleep(Duration::from_millis(200));
            }
        }
    }
}

fn pull_video(capture: &Capture, sink: &Sink, stop: &AtomicBool, dead: &AtomicBool) {
    let mut last_cfg: Option<(Vec<u8>, Vec<u8>)> = None;
    let mut last_err = Instant::now() - Duration::from_secs(10);
    let mut force_key = false;
    let mut failing_since: Option<Instant> = None;
    let mut detached = false;
    while !stop.load(Ordering::SeqCst) {
        if dead.load(Ordering::SeqCst) {
            // end the session (its frame queue closes) so the iPad reconnects to a new display; a
            // moment first, so the session can tell the iPad the screen sleeps (it checks every 100 ms)
            if !detached {
                detached = true;
                std::thread::sleep(Duration::from_millis(300));
            }
            sink.detach();
            std::thread::sleep(Duration::from_millis(100));
            continue;
        }
        if capture.rebuild.load(Ordering::SeqCst) {
            capture.maybe_rebuild();
            force_key = true; // a new encoder starts with a keyframe anyway; make sure the session sees it
            // the stream itself is gone when it cannot be reconnected for a while
            if capture.rebuild.load(Ordering::SeqCst) {
                if failing_since.get_or_insert_with(Instant::now).elapsed() > Duration::from_secs(2) {
                    eprintln!("capture: the virtual monitor's stream is gone");
                    dead.store(true, Ordering::SeqCst);
                }
                continue;
            }
            failing_since = None;
        }
        if capture.source_failed() {
            eprintln!("capture: the PipeWire stream failed — reconnecting");
            capture.restart();
            continue;
        }
        let (pipe, _enc, appsink) = capture.running();
        let Some(s) = appsink.pull(Duration::from_millis(100)) else {
            if let Some(e) = pipe.error() {
                eprintln!("capture: {e}");
                if capture.uses_nv() && !NV_FAILED.swap(true, Ordering::SeqCst) {
                    eprintln!("capture: NVENC failed — switching to VA-API");
                    capture.restart();
                }
            }
            if appsink.is_eos() && last_err.elapsed() > Duration::from_secs(5) {
                eprintln!("capture: the stream ended");
                last_err = Instant::now();
            }
            continue;
        };
        if let Some(cfg) = s.codec_data().as_deref().and_then(gst::parse_avcc) {
            last_cfg = Some(cfg);
        }
        let Some((data, pts, keyframe)) = s.read() else { continue };
        if force_key && !keyframe {
            continue; // frames of the old encoder's GOP are useless to the decoder now
        }
        force_key = false;
        // SPS/PPS before every keyframe: a session may attach to a running pipeline at any moment,
        // and the iPad builds its decoder from them (they are not repeated inside the frames)
        if keyframe {
            if let Some((sps, pps)) = &last_cfg {
                sink.push_config(Event::Config { sps: sps.clone(), pps: pps.clone() });
            }
        }
        // age of the frame: pipeline running time now minus its timestamp (taken when PipeWire handed it over)
        let age_us = match (pts, pipe.running_time()) {
            (pts, Some(now)) if pts != gst::CLOCK_TIME_NONE => now.saturating_sub(pts) / 1000,
            _ => 0,
        };
        sink.push_frame(Event::Frame { data, capture_us: now_us().saturating_sub(age_us), keyframe, ltr: None, recovery: false });
    }
}

struct LinuxStream {
    capture: Arc<Capture>,
    stop: Arc<AtomicBool>,
    dead: Arc<AtomicBool>,
    threads: Mutex<Vec<std::thread::JoinHandle<()>>>,
    input: Input,
    /// the monitor's size in logical pixels (pointer coordinates)
    logical: Arc<Mutex<(f64, f64)>>,
}

impl LinuxStream {
    fn logical(&self) -> (f64, f64) {
        *self.logical.lock().unwrap_or_else(|e| e.into_inner())
    }
}

impl LinuxStream {
    /// Types a character no keyboard layout has (emoji, €, é…) the way GTK and IBus take any character:
    /// Ctrl+Shift+U, its code in hex, Space. Hex letters need a Latin layout (the caller made sure).
    fn unicode_entry(&self, ch: char) {
        for (k, down) in [(KEY_LEFTCTRL, true), (KEY_LEFTSHIFT, true), (KEY_U, true), (KEY_U, false), (KEY_LEFTSHIFT, false), (KEY_LEFTCTRL, false)] {
            self.input.key(k, down);
        }
        for d in format!("{:x}", ch as u32).chars() {
            self.input.call("NotifyKeyboardKeysym", &(d as u32, true));
            self.input.call("NotifyKeyboardKeysym", &(d as u32, false));
        }
        self.input.key(KEY_SPACE, true);
        self.input.key(KEY_SPACE, false);
    }
}

impl Stream for LinuxStream {
    fn alive(&self) -> bool {
        !self.dead.load(Ordering::SeqCst)
    }
    fn request_keyframe(&self) {
        // a keyframe is coming anyway: the moment to apply a deferred bitrate for free
        self.capture.apply_bitrate(true);
        self.capture.running().1.force_keyframe();
        self.capture.kick();
    }
    fn set_bitrate(&self, kbps: u32) {
        self.capture.kbps.store(kbps, Ordering::SeqCst);
        self.capture.apply_bitrate(false);
    }
    fn pointer(&self, action: PointerAction, button: MouseButton, x: f64, y: f64) {
        let (lw, lh) = self.logical();
        // just inside the edge: Mutter ignores a position exactly on the far border
        let (x, y) = (x.clamp(0.0, 1.0) * (lw - 0.01), y.clamp(0.0, 1.0) * (lh - 0.01));
        self.input.motion(x, y);
        let code = match button {
            MouseButton::Left => BTN_LEFT,
            MouseButton::Right => BTN_RIGHT,
            MouseButton::Middle => BTN_MIDDLE,
        };
        match action {
            PointerAction::Move => {}
            PointerAction::Down => self.input.button(code, true),
            PointerAction::Up => self.input.button(code, false),
        }
    }
    fn scroll(&self, dx: f64, dy: f64) {
        // Mutter: positive dy scrolls down (content moves up) — the opposite of the protocol
        let (lw, lh) = self.logical();
        self.input.call("NotifyPointerAxis", &(-dx * lw, -dy * lh, AXIS_FINGER));
    }
    fn key_text(&self, text: &str) {
        // the layout is checked once per piece of text and again whenever the kind of letter changes
        let mut layout: Option<Script> = None;
        for ch in text.chars() {
            let need = script_of(ch).or(if layout_types(ch) { None } else { Some(Script::Latin) });
            if let Some(s) = need {
                if layout != Some(s) {
                    ensure_layout(&self.input, s);
                    layout = Some(s);
                }
            }
            if layout_types(ch) {
                if let Some(ks) = keysym(ch) {
                    self.input.call("NotifyKeyboardKeysym", &(ks, true));
                    self.input.call("NotifyKeyboardKeysym", &(ks, false));
                }
            } else {
                self.unicode_entry(ch);
            }
        }
    }
    fn key(&self, hid: u16, mods: u8) {
        // The iPad's three-finger swipes arrive as macOS shortcuts (Ctrl+arrows: desktops, Mission
        // Control, App Exposé); GNOME's own: Super+PageUp/PageDown switch workspaces, Super opens
        // the overview, Super+A the app grid. (Ctrl+arrow typed on the iPad's keyboard bar maps too.)
        let (hid, mods) = match (hid, mods) {
            (0x50, 1) => (0x4B, 8), // Ctrl+← → Super+PageUp: previous workspace
            (0x4F, 1) => (0x4E, 8), // Ctrl+→ → Super+PageDown: next workspace
            (0x52, 1) => {
                // Ctrl+↑ → Super alone: the overview
                self.input.key(KEY_LEFTMETA, true);
                self.input.key(KEY_LEFTMETA, false);
                return;
            }
            (0x51, 1) => (0x04, 8), // Ctrl+↓ → Super+A: the app grid
            other => other,
        };
        let Some(code) = evdev_key(hid) else { return };
        let mods: Vec<u32> = [(1, KEY_LEFTCTRL), (2, KEY_LEFTSHIFT), (4, KEY_LEFTALT), (8, KEY_LEFTMETA)]
            .into_iter()
            .filter(|(b, _)| mods & b != 0)
            .map(|(_, k)| k)
            .collect();
        for &m in &mods {
            self.input.key(m, true);
        }
        self.input.key(code, true);
        self.input.key(code, false);
        for &m in mods.iter().rev() {
            self.input.key(m, false);
        }
    }
}

impl Drop for LinuxStream {
    fn drop(&mut self) {
        self.input.release_all(); // client dropped mid-drag — do not leave a button held down
        self.stop.store(true, Ordering::SeqCst);
        for t in std::mem::take(&mut *self.threads.lock().unwrap_or_else(|e| e.into_inner())) {
            let _ = t.join();
        }
    }
}

// ---------- monitor scale (HiDPI) ----------

const DC_BUS: &str = "org.gnome.Mutter.DisplayConfig";
const DC_PATH: &str = "/org/gnome/Mutter/DisplayConfig";

type MonitorSpec = (String, String, String, String);
type ModeInfo = (String, i32, i32, f64, f64, Vec<f64>, HashMap<String, OwnedValue>);
type MonitorInfo = (MonitorSpec, Vec<ModeInfo>, HashMap<String, OwnedValue>);
type LogicalInfo = (i32, i32, f64, u32, bool, Vec<MonitorSpec>, HashMap<String, OwnedValue>);
type State = (u32, Vec<MonitorInfo>, Vec<LogicalInfo>, HashMap<String, OwnedValue>);

fn display_state(c: &Connection) -> Result<State> {
    Ok(c.call_method(Some(DC_BUS), DC_PATH, Some(DC_BUS), "GetCurrentState", &())?.body().deserialize()?)
}

fn is_current(m: &ModeInfo) -> bool {
    m.6.get("is-current").and_then(|v| bool::try_from(v).ok()).unwrap_or(false)
}

/// The layout before the virtual monitor appeared: Mutter gives the virtual monitor a new serial
/// every time, treats the set of monitors as unknown and resets every screen to its defaults
/// (scale, refresh rate). This is what gets put back.
#[derive(Clone, Default)]
struct Snapshot {
    /// connectors present
    connectors: Vec<String>,
    /// (x, y, scale, transform, primary, [(connector, mode id)])
    logical: Vec<(i32, i32, f64, u32, bool, Vec<(String, String)>)>,
}

fn snapshot(c: &Connection) -> Snapshot {
    let Ok((_, monitors, logical, _)) = display_state(c) else { return Snapshot::default() };
    let mode_of = |conn: &str| monitors.iter().find(|m| m.0 .0 == conn).and_then(|m| m.1.iter().find(|x| is_current(x))).map(|m| m.0.clone());
    Snapshot {
        connectors: monitors.iter().map(|m| m.0 .0.clone()).collect(),
        logical: logical
            .iter()
            .map(|l| (l.0, l.1, l.2, l.3, l.4, l.5.iter().filter_map(|s| Some((s.0.clone(), mode_of(&s.0)?))).collect()))
            .collect(),
    }
}

/// The virtual monitor of the last stream on this display, if Mutter still lists it: then a new stream
/// (another size) reuses it — the monitor lives as long as the display and keeps its name, so waiting
/// for a new connector would wait in vain.
fn still_listed<T>(kept: Option<(String, T)>, now: &[String]) -> Option<(String, T)> {
    kept.filter(|(c, _)| now.contains(c))
}

/// Connectors of all monitors right now (to tell which one the virtual monitor is).
fn connectors(c: &Connection) -> Vec<String> {
    display_state(c).map(|s| s.1.into_iter().map(|m| m.0 .0).collect()).unwrap_or_default()
}

/// Current scale of a monitor's logical monitor.
fn scale_of(c: &Connection, connector: &str) -> Option<f64> {
    let s = display_state(c).ok()?;
    s.2.iter().find(|l| l.5.iter().any(|m| m.0 == connector)).map(|l| l.2)
}

/// Sets the virtual monitor's scale and puts it to the right of the other monitors, which get the
/// settings they had before it appeared (see Snapshot). Temporary: nothing is written to
/// monitors.xml and GNOME asks no "keep these settings?" question.
fn apply_scale(c: &Connection, connector: &str, scale: f64, before: &Snapshot) -> Result<()> {
    let (serial, monitors, logical, props) = display_state(c)?;
    let layout_logical = props.get("layout-mode").and_then(|v| u32::try_from(v).ok()).unwrap_or(1) == 1;
    let modes_of = |conn: &str| -> Option<&Vec<ModeInfo>> { Some(&monitors.iter().find(|m| m.0 .0 == conn)?.1) };
    let ours = modes_of(connector).and_then(|v| v.iter().find(|m| is_current(m))).ok_or_else(|| anyhow!("{connector} has no current mode"))?;
    if !ours.5.iter().any(|s| (s - scale).abs() < 0.01) {
        bail!("scale {scale} is not supported for {}x{} (supported: {:?})", ours.1, ours.2, ours.5);
    }
    // the other monitors: as they were before, if they are all still there; otherwise as they are now
    let saved_ok = !before.logical.is_empty()
        && before.logical.iter().all(|l| l.5.iter().all(|(conn, mode)| modes_of(conn).is_some_and(|v| v.iter().any(|m| &m.0 == mode))));
    let others: Vec<(i32, i32, f64, u32, bool, Vec<(String, String)>)> = if saved_ok {
        before.logical.clone()
    } else {
        logical
            .iter()
            .filter(|l| !l.5.iter().any(|m| m.0 == connector))
            .map(|l| {
                let mons = l.5.iter().filter_map(|s| Some((s.0.clone(), modes_of(&s.0)?.iter().find(|m| is_current(m))?.0.clone()))).collect();
                (l.0, l.1, l.2, l.3, l.4, mons)
            })
            .collect()
    };
    let mut out: Vec<(i32, i32, f64, u32, bool, Vec<(String, String, HashMap<String, Value>)>)> = Vec::new();
    let mut right = 0i32;
    for l in &others {
        for (conn, mode) in &l.5 {
            let m = modes_of(conn).and_then(|v| v.iter().find(|m| &m.0 == mode)).ok_or_else(|| anyhow!("{conn}: mode {mode} gone"))?;
            let w = if l.3 % 2 == 1 { m.2 } else { m.1 };
            let w = if layout_logical { (w as f64 / l.2).round() as i32 } else { w };
            right = right.max(l.0 + w);
        }
        out.push((l.0, l.1, l.2, l.3, l.4, l.5.iter().map(|(c, m)| (c.clone(), m.clone(), HashMap::new())).collect()));
    }
    let primary = out.is_empty();
    out.push((right, 0, scale, 0, primary, vec![(connector.to_string(), ours.0.clone(), HashMap::new())]));
    let none: HashMap<String, Value> = HashMap::new();
    c.call_method(Some(DC_BUS), DC_PATH, Some(DC_BUS), "ApplyMonitorsConfig", &(serial, 1u32, out, none))
        .context("ApplyMonitorsConfig")?;
    Ok(())
}

/// Waits for the virtual monitor to show up (it exists once PipeWire is streaming) and sets its scale.
/// Returns the connector and the scale in effect.
fn setup_monitor(c: &Connection, before: &Snapshot, want: u32) -> Result<(String, f64)> {
    let t = Instant::now();
    let connector = loop {
        if let Some(n) = connectors(c).into_iter().find(|n| !before.connectors.contains(n)) {
            break n;
        }
        if t.elapsed() > Duration::from_secs(3) {
            bail!("the virtual monitor did not appear");
        }
        std::thread::sleep(Duration::from_millis(20));
    };
    if want > 1 {
        if let Err(e) = apply_scale(c, &connector, want as f64, before) {
            eprintln!("HiDPI: {e:#}");
        }
    }
    let s = scale_of(c, &connector).unwrap_or(1.0);
    Ok((connector, s))
}

// ---------- input ----------

const BTN_LEFT: i32 = 0x110;
const BTN_RIGHT: i32 = 0x111;
const BTN_MIDDLE: i32 = 0x112;
const AXIS_FINGER: u32 = 1 << 2; // smooth (pixel) scrolling like a touchpad
const KEY_LEFTCTRL: u32 = 29;
const KEY_LEFTSHIFT: u32 = 42;
const KEY_LEFTALT: u32 = 56;
const KEY_LEFTMETA: u32 = 125;
const KEY_SPACE: u32 = 57;
const KEY_U: u32 = 22;

struct Input {
    conn: Connection,
    rd: OwnedObjectPath,
    stream: OwnedObjectPath,
    /// buttons currently pressed, released when the stream ends
    held: Mutex<Vec<i32>>,
}

impl Input {
    fn call<B: serde::Serialize + zbus::zvariant::DynamicType>(&self, method: &str, body: &B) {
        if let Err(e) = self.conn.call_method(Some(RD_BUS), self.rd.as_str(), Some(RD_SESSION), method, body) {
            static LAST: OnceLock<Mutex<Instant>> = OnceLock::new();
            let mut l = LAST.get_or_init(|| Mutex::new(Instant::now() - Duration::from_secs(60))).lock().unwrap();
            if l.elapsed() > Duration::from_secs(5) {
                eprintln!("input: {method}: {e}");
                *l = Instant::now();
            }
        }
    }
    fn motion(&self, x: f64, y: f64) {
        self.call("NotifyPointerMotionAbsolute", &(self.stream.as_str(), x, y));
    }
    fn button(&self, code: i32, down: bool) {
        let mut held = self.held.lock().unwrap_or_else(|e| e.into_inner());
        held.retain(|&b| b != code);
        if down {
            held.push(code);
        }
        drop(held);
        self.call("NotifyPointerButton", &(code, down));
    }
    fn key(&self, code: u32, down: bool) {
        self.call("NotifyKeyboardKeycode", &(code, down));
    }
    fn release_all(&self) {
        let held = std::mem::take(&mut *self.held.lock().unwrap_or_else(|e| e.into_inner()));
        for b in held {
            self.call("NotifyPointerButton", &(b, false));
        }
    }
}

/// A character → X keysym: Latin-1 as is, Cyrillic as the legacy keysyms keyboard layouts use (Mutter
/// types a keysym only if the current layout has it, and the ru layout lists Cyrillic_a, not U+0430),
/// Unicode keysyms for the rest.
fn keysym(ch: char) -> Option<u32> {
    let c = ch as u32;
    Some(match ch {
        '\n' | '\r' => 0xff0d, // Return
        '\t' => 0xff09,
        '\u{8}' => 0xff08, // BackSpace
        '\u{7f}' => 0xffff, // Delete
        _ if c < 0x20 => return None,
        _ if (0x20..0x7f).contains(&c) || (0xa0..=0xff).contains(&c) => c,
        _ => cyrillic_keysym(ch).unwrap_or(0x0100_0000 | c),
    })
}

/// X keysyms 0x6c0..0x6ff follow KOI8-R order: lowercase at 0x6c0, uppercase at 0x6e0.
fn cyrillic_keysym(ch: char) -> Option<u32> {
    const KOI8: &str = "юабцдефгхийклмнопярстужвьызшэщчъ";
    match ch {
        'ё' => return Some(0x6a3),
        'Ё' => return Some(0x6b3),
        _ => {}
    }
    let lower = ch.to_lowercase().next()?;
    let i = KOI8.chars().position(|k| k == lower)? as u32;
    Some(if lower == ch { 0x6c0 + i } else { 0x6e0 + i })
}

/// Whether keyboard layouts type this character directly (ASCII, Cyrillic, control keys); anything
/// else goes through Unicode entry.
fn layout_types(ch: char) -> bool {
    (ch as u32) < 0x7f || ('\u{400}'..='\u{4ff}').contains(&ch)
}

/// Which kind of layout types a letter; digits, punctuation and spaces are in every layout.
#[derive(Clone, Copy, PartialEq, Debug)]
enum Script {
    Latin,
    Cyrillic,
}

fn script_of(ch: char) -> Option<Script> {
    if ch.is_ascii_alphabetic() {
        Some(Script::Latin)
    } else if ('\u{400}'..='\u{4ff}').contains(&ch) {
        Some(Script::Cyrillic)
    } else {
        None
    }
}

fn layout_script(layout: &str) -> Script {
    let base = layout.split('+').next().unwrap_or(layout);
    if ["ru", "ua", "by", "bg", "kz", "mk", "rs", "kg", "tj", "mn"].contains(&base) {
        Script::Cyrillic
    } else {
        Script::Latin
    }
}

/// GNOME's input sources, most recently used first: [0] is the active one.
fn input_sources_mru() -> Vec<String> {
    let out = std::process::Command::new("gsettings").args(["get", "org.gnome.desktop.input-sources", "mru-sources"]).output();
    let Ok(out) = out else { return Vec::new() };
    // [('xkb', 'ru'), ('xkb', 'us')]: every second quoted string is a layout
    String::from_utf8_lossy(&out.stdout).split('\'').skip(1).step_by(2).collect::<Vec<_>>().chunks(2)
        .filter(|p| p.len() == 2 && p[0] == "xkb")
        .map(|p| p[1].to_string())
        .collect()
}

/// Makes the computer's active layout one that types this kind of letter, switching the way the user
/// would (Super+Space, held for as many steps as the layout is down the most-recently-used list).
fn ensure_layout(input: &Input, want: Script) {
    let mru = input_sources_mru();
    if mru.first().is_none_or(|l| layout_script(l) == want) {
        return;
    }
    let Some(steps) = mru.iter().position(|l| layout_script(l) == want) else { return }; // no such layout
    input.key(KEY_LEFTMETA, true);
    for _ in 0..steps {
        input.key(KEY_SPACE, true);
        input.key(KEY_SPACE, false);
    }
    input.key(KEY_LEFTMETA, false);
    // the shell switches asynchronously; keysyms sent before it has would still miss
    for _ in 0..20 {
        std::thread::sleep(Duration::from_millis(25));
        if input_sources_mru().first().is_some_and(|l| layout_script(l) == want) {
            break;
        }
    }
}

/// USB HID usage (page 7) → Linux evdev key code.
fn evdev_key(hid: u16) -> Option<u32> {
    const LETTERS: [u32; 26] = [30, 48, 46, 32, 18, 33, 34, 35, 23, 36, 37, 38, 50, 49, 24, 25, 16, 19, 31, 20, 22, 47, 17, 45, 21, 44];
    const F_KEYS: [u32; 12] = [59, 60, 61, 62, 63, 64, 65, 66, 67, 68, 87, 88];
    Some(match hid {
        0x04..=0x1D => LETTERS[(hid - 0x04) as usize],
        0x1E..=0x27 => (hid - 0x1E) as u32 + 2, // 1…9, 0
        0x28 => 28,  // Enter
        0x29 => 1,   // Esc
        0x2A => 14,  // Backspace
        0x2B => 15,  // Tab
        0x2C => 57,  // Space
        0x2D => 12,  // -
        0x2E => 13,  // =
        0x2F => 26,  // [
        0x30 => 27,  // ]
        0x31 => 43,  // \
        0x33 => 39,  // ;
        0x34 => 40,  // '
        0x35 => 41,  // \`
        0x36 => 51,  // ,
        0x37 => 52,  // .
        0x38 => 53,  // /
        0x3A..=0x45 => F_KEYS[(hid - 0x3A) as usize],
        0x4A => 102, // Home
        0x4B => 104, // Page Up
        0x4C => 111, // Delete (forward)
        0x4D => 107, // End
        0x4E => 109, // Page Down
        0x4F => 106, // Right
        0x50 => 105, // Left
        0x51 => 108, // Down
        0x52 => 103, // Up
        _ => return None,
    })
}

// ---------- system audio ----------

struct LinuxAudio {
    stop: Arc<AtomicBool>,
    thread: Mutex<Option<std::thread::JoinHandle<()>>>,
    /// mute state of the default sink before we touched it
    was_muted: Option<bool>,
    muted: AtomicBool,
}

fn sink_muted() -> Option<bool> {
    let out = std::process::Command::new("wpctl").args(["get-volume", "@DEFAULT_AUDIO_SINK@"]).output().ok()?;
    out.status.success().then(|| String::from_utf8_lossy(&out.stdout).contains("[MUTED]"))
}

fn set_sink_muted(m: bool) {
    let r = std::process::Command::new("wpctl").args(["set-mute", "@DEFAULT_AUDIO_SINK@", if m { "1" } else { "0" }]).status();
    if !matches!(r, Ok(s) if s.success()) {
        eprintln!("audio: wpctl set-mute failed");
    }
}

/// The computer is muted by us: a host stopped by a signal (no destructors run) unmutes it on the way out.
static UNMUTE_ON_EXIT: AtomicBool = AtomicBool::new(false);

/// Last things before the process exits on a signal.
pub fn before_exit() {
    if UNMUTE_ON_EXIT.swap(false, Ordering::SeqCst) {
        set_sink_muted(false);
    }
}

const AUDIO_RATE: u32 = 48000;
const AUDIO_CHANNELS: u8 = 2;

pub fn start_audio(muted: bool, tx: SyncSender<AudioPacket>) -> Result<Box<dyn AudioCapture>> {
    // the default output's monitor: what is playing, before the sink's volume and mute
    let desc = format!(
        "pipewiresrc stream-properties=\"props,stream.capture.sink=true,node.name=ipd-audio\" ! audioconvert ! audioresample ! \
         audio/x-raw,format=S16LE,rate={AUDIO_RATE},channels={AUDIO_CHANNELS},layout=interleaved ! appsink name=sink sync=false max-buffers=50"
    );
    let pipe = Pipeline::launch(&desc)?;
    let appsink = pipe.by_name("sink").ok_or_else(|| anyhow!("no appsink"))?;
    pipe.play(Duration::from_secs(5))?;
    let stop = Arc::new(AtomicBool::new(false));
    let thread = {
        let stop = stop.clone();
        std::thread::Builder::new().name("ipd-audio".into()).spawn(move || {
            const CHUNK: usize = (AUDIO_RATE as usize / 200) * AUDIO_CHANNELS as usize * 2; // 5 ms
            let mut buf: Vec<u8> = Vec::new();
            while !stop.load(Ordering::SeqCst) {
                let Some(s) = appsink.pull(Duration::from_millis(100)) else {
                    if let Some(e) = pipe.error() {
                        eprintln!("audio: {e}");
                    }
                    continue;
                };
                let Some((data, _, _)) = s.read() else { continue };
                buf.extend_from_slice(&data);
                while buf.len() >= CHUNK {
                    let pcm: Vec<u8> = buf.drain(..CHUNK).collect();
                    let _ = tx.try_send(AudioPacket { pcm, rate: AUDIO_RATE, channels: AUDIO_CHANNELS });
                }
            }
        })?
    };
    let a = LinuxAudio { stop, thread: Mutex::new(Some(thread)), was_muted: sink_muted(), muted: AtomicBool::new(false) };
    a.set_local_muted(muted);
    Ok(Box::new(a))
}

impl AudioCapture for LinuxAudio {
    fn set_local_muted(&self, muted: bool) {
        if self.muted.swap(muted, Ordering::SeqCst) == muted {
            return;
        }
        // unmuting restores whatever the user had before
        set_sink_muted(muted || self.was_muted.unwrap_or(false));
        UNMUTE_ON_EXIT.store(muted && !self.was_muted.unwrap_or(false), Ordering::SeqCst);
    }
}

impl Drop for LinuxAudio {
    fn drop(&mut self) {
        self.set_local_muted(false);
        self.stop.store(true, Ordering::SeqCst);
        if let Some(t) = self.thread.lock().unwrap_or_else(|e| e.into_inner()).take() {
            let _ = t.join();
        }
    }
}


#[cfg(test)]
mod keysym_tests {
    use super::*;

    #[test]
    fn kept_monitor_is_reused_only_while_listed() {
        let names = |v: &[&str]| v.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        // the stream size changed: Mutter still lists our Meta-0 — reuse it (it comes back under the same name)
        assert_eq!(still_listed(Some(("Meta-0".to_string(), 7)), &names(&["eDP-1", "Meta-0"])), Some(("Meta-0".to_string(), 7)));
        // gone (screen locked, shell restarted): set up a new one
        assert_eq!(still_listed(Some(("Meta-0".to_string(), 7)), &names(&["eDP-1"])), None);
        // first stream on this display
        assert_eq!(still_listed::<i32>(None, &names(&["eDP-1", "Meta-0"])), None);
    }

    #[test]
    fn cyrillic_keysyms() {
        assert_eq!(keysym('а'), Some(0x6c1)); // Cyrillic_a
        assert_eq!(keysym('А'), Some(0x6e1));
        assert_eq!(keysym('в'), Some(0x6d7)); // Cyrillic_ve
        assert_eq!(keysym('я'), Some(0x6d1));
        assert_eq!(keysym('ъ'), Some(0x6df));
        assert_eq!(keysym('Ю'), Some(0x6e0));
        assert_eq!(keysym('ё'), Some(0x6a3));
        assert_eq!(keysym('f'), Some(0x66));
        assert_eq!(keysym('€'), Some(0x0100_20ac));
        assert_eq!(script_of('ж'), Some(Script::Cyrillic));
        assert_eq!(script_of('7'), None);
        assert_eq!(layout_script("ru"), Script::Cyrillic);
        assert_eq!(layout_script("us"), Script::Latin);
        assert!(layout_types('q') && layout_types('ы') && layout_types('\n'));
        assert!(!layout_types('😄') && !layout_types('€') && !layout_types('é'));
    }
}

//! Platform adapters: virtual display, capture + hardware H.264 encoding, input.
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::SyncSender;
use std::sync::{Arc, Mutex};

pub struct DisplayOptions {
    /// size in points
    pub width: u32,
    pub height: u32,
    pub hidpi: bool,
    pub refresh: u32,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct StreamParams {
    pub width: u32,
    pub height: u32,
    pub fps: u32,
    pub bitrate_kbps: u32,
}

pub enum Event {
    /// H.264 parameters (SPS/PPS) — sent before the first frame and whenever they change
    Config { sps: Vec<u8>, pps: Vec<u8> },
    /// frame in AVCC format (NAL units with 4-byte lengths)
    /// ltr: the encoder's long-term reference token (acknowledge it once the client showed the frame);
    /// recovery: refers only to an acknowledged long-term reference, so it ends a client's wait like a keyframe
    Frame { data: Vec<u8>, capture_us: u64, keyframe: bool, ltr: Option<i64>, recovery: bool },
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PointerAction {
    Move,
    Down,
    Up,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum MouseButton {
    Left,
    Right,
    Middle,
}

/// A chunk of captured system audio: interleaved signed 16-bit little-endian PCM.
pub struct AudioPacket {
    pub pcm: Vec<u8>,
    pub rate: u32,
    pub channels: u8,
}

/// Running system-audio capture; stopped in Drop (which also unmutes the computer).
pub trait AudioCapture: Send + Sync {
    /// true: the computer's own output is silenced while captured audio goes to the client
    fn set_local_muted(&self, muted: bool);
}

/// Where the adapter puts encoded frames. A capture pipeline outlives sessions for a few seconds,
/// so the session's queue is attached and detached; with nothing attached frames are dropped.
pub struct Sink {
    tx: Mutex<Option<SyncSender<Event>>>,
    /// set when a frame had to be dropped
    pub overflow: AtomicBool,
}

impl Sink {
    pub fn new() -> Self {
        Sink { tx: Mutex::new(None), overflow: AtomicBool::new(false) }
    }
    pub fn attach(&self, tx: SyncSender<Event>) {
        self.overflow.store(false, Ordering::SeqCst);
        *self.tx.lock().unwrap_or_else(|e| e.into_inner()) = Some(tx);
    }
    pub fn detach(&self) {
        *self.tx.lock().unwrap_or_else(|e| e.into_inner()) = None;
    }
    #[allow(dead_code)]
    pub fn push_frame(&self, ev: Event) {
        self.push_frame_with(|| ev);
    }
    pub fn push_frame_with(&self, make_event: impl FnOnce() -> Event) {
        let guard = self.tx.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(tx) = guard.as_ref() {
            if tx.try_send(make_event()).is_err() {
                self.overflow.store(true, Ordering::SeqCst);
            }
        }
    }
    #[allow(dead_code)]
    pub fn push_config(&self, ev: Event) {
        self.push_config_with(|| ev);
    }
    pub fn push_config_with(&self, make_event: impl FnOnce() -> Event) {
        let tx = self.tx.lock().unwrap_or_else(|e| e.into_inner()).clone();
        if let Some(tx) = tx {
            let _ = tx.send(make_event());
        }
    }
}

pub trait Display: Send + Sync {
    fn start_stream(&self, p: &StreamParams, sink: Arc<Sink>) -> anyhow::Result<Box<dyn Stream>>;
    fn describe(&self) -> String;
}

/// Active capture; stopped in Drop.
pub trait Stream: Send + Sync {
    /// false once the capture is gone for good (on Linux: the screen locked and GNOME closed the
    /// session); such a pipeline is not reused
    fn alive(&self) -> bool {
        true
    }
    fn request_keyframe(&self);
    /// A frame was lost: make the next frame refer to an acknowledged long-term reference (a small P-frame)
    /// instead of a keyframe. False when the encoder cannot (a keyframe was requested instead).
    fn request_recovery(&self) -> bool {
        self.request_keyframe();
        false
    }
    /// The client showed the frame that carried this long-term reference token.
    fn ack_ltr(&self, _token: i64) {}
    /// change the target bitrate without restarting the stream
    fn set_bitrate(&self, kbps: u32);
    /// x, y are screen fractions 0..1
    fn pointer(&self, action: PointerAction, button: MouseButton, x: f64, y: f64);
    /// content offset in screen fractions; dy > 0 moves content down
    fn scroll(&self, dx: f64, dy: f64);
    /// types text as characters (independent of the keyboard layout)
    fn key_text(&self, text: &str);
    /// presses a key: USB HID usage (page 7) with modifiers (bit 0 Ctrl, 1 Shift, 2 Alt, 3 Cmd/Win)
    fn key(&self, hid: u16, mods: u8);
    /// The session ended: let go of held buttons and forget click and scroll state. The pipeline may be
    /// kept for the next session, so this cannot wait for drop.
    fn release_input(&self) {}
}

/// What the menu-bar item shows (app mode only).
pub enum Status<'a> {
    Waiting,
    Connected(&'a str, &'a str),
    Error(&'a str),
    /// knocking on this iPad (from the menu)
    Knocking(&'a str),
    /// the iPad stayed with its current computer
    Declined(&'a str),
    /// the iPad could not be reached
    Unreachable(&'a str),
}

static GUI: AtomicBool = AtomicBool::new(false);

/// Marks app mode: pairing is confirmed in a dialog, status goes to the menu bar.
pub fn set_gui() {
    GUI.store(true, Ordering::SeqCst);
}

pub fn gui() -> bool {
    GUI.load(Ordering::SeqCst)
}

#[cfg(target_os = "macos")]
mod macos;
#[cfg(target_os = "macos")]
pub use macos::{advertise, ask_pairing, create_display, is_app_bundle, now_us, run_app, run_main_loop, set_status, start_app_mode, start_audio};

// Power: whether the computer's screens sleep, waking them, the lid. Platforms without support keep
// the defaults (screens always awake, lid open), so the iPad simply never goes dark with them.
#[cfg(target_os = "macos")]
pub use macos::{lid_closed, screens_asleep, wake_screens, watch_power};
#[cfg(target_os = "linux")]
pub use linux::{lid_closed, screens_asleep, wake_screens, watch_power};
#[cfg(not(any(target_os = "macos", target_os = "linux")))]
pub use power_default::*;
#[cfg(not(any(target_os = "macos", target_os = "linux")))]
mod power_default {
    /// starts tracking sleep and wake (call once at startup)
    pub fn watch_power() {}
    /// true while the screens (or the whole computer) are going to sleep or asleep
    pub fn screens_asleep() -> bool {
        false
    }
    /// wakes the screens, like a key press on the computer
    pub fn wake_screens() {}
    /// true while a laptop's lid is closed
    pub fn lid_closed() -> bool {
        false
    }
}

/// The display cannot be created right now but can be later (Linux: GNOME inhibits screencast sessions
/// while the screen is locked); the session waits instead of ending.
pub fn display_retry_later(e: &anyhow::Error) -> bool {
    cfg!(target_os = "linux") && format!("{e:#}").contains("inhibited")
}

#[cfg(not(target_os = "macos"))]
mod mdns;

#[cfg(target_os = "linux")]
pub use linux::before_exit;
/// Last things before the process exits on a signal (Linux: unmute the computer).
#[cfg(not(any(target_os = "macos", target_os = "linux")))]
pub fn before_exit() {}

/// A service found over Bonjour.
#[allow(dead_code)]
pub struct Found {
    pub name: String,
    pub addr: String,
    pub port: u16,
    pub txt: std::collections::HashMap<String, String>,
}

/// iPads announcing `_ipad-display._tcp` on the local network (with their TXT records). Each platform
/// browses its own way; without one the list is empty and the safety net (knock.rs) stays off.
pub fn find_ipads() -> Vec<Found> {
    const TYPE: &str = "_ipad-display._tcp";
    let wait = std::time::Duration::from_secs(3);
    #[cfg(target_os = "macos")]
    return macos::find_services(TYPE, wait);
    #[cfg(target_os = "linux")]
    return mdns::browse(TYPE, wait).unwrap_or_else(|e| {
        eprintln!("Bonjour browse failed: {e:#}");
        Vec::new()
    });
    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    {
        let _ = (TYPE, wait); // Windows: to do (mdns-sd should work there too)
        Vec::new()
    }
}

#[cfg(target_os = "linux")]
mod gst;
#[cfg(target_os = "linux")]
mod linux;
#[cfg(target_os = "linux")]
pub use linux::{advertise, ask_pairing, create_display, is_app_bundle, now_us, run_app, run_main_loop, set_status, start_app_mode, start_audio};

#[cfg(not(any(target_os = "macos", target_os = "linux")))]
mod unsupported;
#[cfg(not(any(target_os = "macos", target_os = "linux")))]
pub use unsupported::{advertise, ask_pairing, create_display, is_app_bundle, now_us, run_app, run_main_loop, set_status, start_app_mode, start_audio};

#[cfg(test)]
mod sink_tests {
    use super::*;

    #[test]
    fn builds_events_only_while_attached() {
        let sink = Sink::new();
        let (tx, rx) = std::sync::mpsc::sync_channel(2);
        sink.attach(tx);
        sink.push_config_with(|| Event::Config { sps: vec![1], pps: vec![2] });
        sink.push_frame_with(|| Event::Frame { data: vec![3], capture_us: 4, keyframe: true, ltr: None, recovery: false });
        assert!(matches!(rx.try_recv(), Ok(Event::Config { .. })));
        assert!(matches!(rx.try_recv(), Ok(Event::Frame { .. })));

        sink.detach();
        sink.push_frame_with(|| panic!("built detached frame"));
        sink.push_config_with(|| panic!("built detached config"));
    }
}

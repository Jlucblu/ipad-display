use super::{AudioCapture, AudioPacket, Display, DisplayOptions, Event, MouseButton, PointerAction, Sink, Stream, StreamParams};
use anyhow::{bail, Result};
use std::ffi::{c_char, c_void, CStr};
use std::sync::mpsc::SyncSender;
use std::sync::Arc;

type ConfigCb = extern "C" fn(*mut c_void, *const u8, usize, *const u8, usize);
type FrameCb = extern "C" fn(*mut c_void, *const u8, usize, u64, i32, i64, i32);
type AudioCb = extern "C" fn(*mut c_void, *const i16, usize, u32, u32);

#[repr(C)]
struct FoundC {
    name: [c_char; 128],
    addr: [c_char; 64],
    port: u16,
    txt: [c_char; 512],
}

extern "C" {
    fn ipd_mac_find_services(ty: *const c_char, out: *mut FoundC, max: i32, wait_ms: i32) -> i32;
    fn ipd_mac_watch_power();
    fn ipd_mac_screens_asleep() -> i32;
    fn ipd_mac_wake_screens();
    fn ipd_mac_lid_closed() -> i32;
    fn ipd_mac_now_us() -> u64;
    fn ipd_mac_run_main_loop();
    fn ipd_mac_display_create(w: u32, h: u32, hidpi: i32, refresh: u32, info: *mut c_char, info_len: usize) -> u32;
    fn ipd_mac_display_destroy();
    fn ipd_mac_bonjour_register(name: *const c_char, ty: *const c_char, port: u16, txt: *const u8, txt_len: u16) -> i32;
    fn ipd_mac_stream_start(
        display: u32, w: u32, h: u32, fps: u32, kbps: u32,
        cfg_cb: ConfigCb, frame_cb: FrameCb, ctx: *mut c_void,
        err: *mut c_char, err_len: usize,
    ) -> *mut c_void;
    fn ipd_mac_stream_request_keyframe(h: *mut c_void);
    fn ipd_mac_stream_request_recovery(h: *mut c_void) -> i32;
    fn ipd_mac_stream_ack_ltr(h: *mut c_void, token: i64);
    fn ipd_mac_stream_set_bitrate(h: *mut c_void, kbps: u32);
    fn ipd_mac_stream_stop(h: *mut c_void);
    fn ipd_mac_stream_alive(h: *mut c_void) -> i32;
    fn ipd_mac_pointer(display: u32, action: i32, button: i32, x: f64, y: f64);
    fn ipd_mac_scroll(display: u32, dx: f64, dy: f64);
    fn ipd_mac_release_buttons();
    fn ipd_mac_key(keycode: u16, mods: i32);
    fn ipd_mac_reset_modifiers();
    fn ipd_mac_key_text(utf16: *const u16, len: usize);
    fn ipd_mac_audio_start(muted: i32, cb: AudioCb, ctx: *mut c_void, err: *mut c_char, err_len: usize) -> *mut c_void;
    fn ipd_mac_audio_set_muted(h: *mut c_void, muted: i32);
    fn ipd_mac_audio_stop(h: *mut c_void);
    fn ipd_mac_run_app();
    fn ipd_mac_redirect_log(path: *const c_char) -> i32;
    fn ipd_mac_request_permissions();
    fn ipd_mac_set_status(state: i32, device: *const c_char, link: *const c_char);
    fn ipd_mac_ask_pairing(peer: *const c_char, code: *const c_char) -> i32;
}

fn c(s: &str) -> std::ffi::CString {
    std::ffi::CString::new(s.replace('\0', "")).unwrap_or_default()
}

/// True when the binary runs from inside an .app bundle (the menu-bar app) rather than a terminal.
pub fn is_app_bundle() -> bool {
    std::env::current_exe().map(|p| p.to_string_lossy().contains(".app/Contents/MacOS/")).unwrap_or(false)
}

/// App mode: the log goes to ~/Library/Logs/ipad-display/host.log and macOS is asked for the
/// permissions up front. Call on the main thread before run_app.
pub fn start_app_mode() -> Result<()> {
    let home = std::env::var("HOME").unwrap_or_default();
    let log = format!("{home}/Library/Logs/ipad-display/host.log");
    if unsafe { ipd_mac_redirect_log(c(&log).as_ptr()) } != 0 {
        bail!("cannot open {log}");
    }
    super::set_gui();
    unsafe { ipd_mac_request_permissions() };
    Ok(())
}

/// Runs the menu-bar app on the main thread.
pub fn run_app() -> ! {
    unsafe { ipd_mac_run_app() };
    std::process::exit(0)
}

pub fn watch_power() {
    unsafe { ipd_mac_watch_power() }
}

pub fn screens_asleep() -> bool {
    unsafe { ipd_mac_screens_asleep() != 0 }
}

pub fn wake_screens() {
    unsafe { ipd_mac_wake_screens() }
}

pub fn lid_closed() -> bool {
    unsafe { ipd_mac_lid_closed() != 0 }
}

/// Menu-bar status: Connected(device, link), Waiting or Error(message). No-op outside app mode.
pub fn set_status(s: super::Status) {
    if !super::gui() {
        return;
    }
    let (state, a, b) = match s {
        super::Status::Waiting => (0, String::new(), String::new()),
        super::Status::Connected(d, l) => (1, d.to_string(), l.to_string()),
        super::Status::Error(m) => (2, m.to_string(), String::new()),
        super::Status::Knocking(d) => (3, d.to_string(), String::new()),
        super::Status::Declined(d) => (4, d.to_string(), String::new()),
        super::Status::Unreachable(d) => (5, d.to_string(), String::new()),
    };
    let (a, b) = (c(&a), c(&b));
    unsafe { ipd_mac_set_status(state, a.as_ptr(), b.as_ptr()) };
}

/// Pairing confirmation dialog (app mode); blocks until answered.
pub fn ask_pairing(peer: &str, code: &str) -> bool {
    unsafe { ipd_mac_ask_pairing(c(peer).as_ptr(), c(code).as_ptr()) == 1 }
}

pub fn now_us() -> u64 {
    unsafe { ipd_mac_now_us() }
}

pub fn run_main_loop() -> ! {
    unsafe { ipd_mac_run_main_loop() };
    loop {
        std::thread::park();
    }
}

fn from_c(p: *const c_char) -> String {
    if p.is_null() {
        return String::new();
    }
    unsafe { CStr::from_ptr(p) }.to_string_lossy().into_owned()
}

struct MacDisplay {
    id: u32,
    info: String,
}

pub fn create_display(o: &DisplayOptions) -> Result<Box<dyn Display>> {
    unsafe { ipd_mac_reset_modifiers() }; // no modifier left held from an earlier session
    let mut info = [0 as c_char; 512];
    let id = unsafe { ipd_mac_display_create(o.width, o.height, o.hidpi as i32, o.refresh, info.as_mut_ptr(), info.len()) };
    if id == 0 {
        bail!("failed to create the virtual display: {}", from_c(info.as_ptr()));
    }
    Ok(Box::new(MacDisplay { id, info: from_c(info.as_ptr()) }))
}

impl Drop for MacDisplay {
    fn drop(&mut self) {
        unsafe { ipd_mac_display_destroy() }
    }
}

impl Display for MacDisplay {
    fn start_stream(&self, p: &StreamParams, sink: Arc<Sink>) -> Result<Box<dyn Stream>> {
        let ctx = Arc::into_raw(sink) as *mut c_void;
        let mut err = [0 as c_char; 512];
        let h = unsafe {
            ipd_mac_stream_start(self.id, p.width, p.height, p.fps, p.bitrate_kbps, on_config, on_frame, ctx, err.as_mut_ptr(), err.len())
        };
        if h.is_null() {
            unsafe { drop(Arc::from_raw(ctx as *const Sink)) };
            bail!("failed to start capture: {}", from_c(err.as_ptr()));
        }
        Ok(Box::new(MacStream { handle: h, ctx, display: self.id }))
    }
    fn describe(&self) -> String {
        format!("id {} — {}", self.id, self.info)
    }
}

struct MacStream {
    handle: *mut c_void,
    ctx: *mut c_void,
    display: u32,
}

// Shim functions are thread-safe; ctx lives until ipd_mac_stream_stop.
unsafe impl Send for MacStream {}
unsafe impl Sync for MacStream {}

impl Stream for MacStream {
    fn alive(&self) -> bool {
        unsafe { ipd_mac_stream_alive(self.handle) != 0 }
    }
    fn request_keyframe(&self) {
        unsafe { ipd_mac_stream_request_keyframe(self.handle) }
    }
    fn request_recovery(&self) -> bool {
        unsafe { ipd_mac_stream_request_recovery(self.handle) != 0 }
    }
    fn ack_ltr(&self, token: i64) {
        unsafe { ipd_mac_stream_ack_ltr(self.handle, token) }
    }
    fn set_bitrate(&self, kbps: u32) {
        unsafe { ipd_mac_stream_set_bitrate(self.handle, kbps) }
    }
    fn pointer(&self, action: PointerAction, button: MouseButton, x: f64, y: f64) {
        let a = match action {
            PointerAction::Move => 0,
            PointerAction::Down => 1,
            PointerAction::Up => 2,
        };
        let b = match button {
            MouseButton::Left => 0,
            MouseButton::Right => 1,
            MouseButton::Middle => 2,
        };
        unsafe { ipd_mac_pointer(self.display, a, b, x, y) }
    }
    fn scroll(&self, dx: f64, dy: f64) {
        unsafe { ipd_mac_scroll(self.display, dx, dy) }
    }
    fn key_text(&self, text: &str) {
        let units: Vec<u16> = text.encode_utf16().collect();
        unsafe { ipd_mac_key_text(units.as_ptr(), units.len()) }
    }
    fn key(&self, hid: u16, mods: u8) {
        if let Some(code) = mac_keycode(hid) {
            unsafe { ipd_mac_key(code, mods as i32) }
        }
    }
    fn release_input(&self) {
        unsafe { ipd_mac_release_buttons() }
    }
}

impl Drop for MacStream {
    fn drop(&mut self) {
        unsafe {
            ipd_mac_release_buttons(); // also done at the end of each session; here in case one did not end cleanly
            ipd_mac_stream_stop(self.handle); // no more callbacks after this returns
            drop(Arc::from_raw(self.ctx as *const Sink));
        }
    }
}

extern "C" fn on_config(ctx: *mut c_void, sps: *const u8, sps_len: usize, pps: *const u8, pps_len: usize) {
    let sink = unsafe { &*(ctx as *const Sink) };
    sink.push_config_with(|| Event::Config {
        sps: unsafe { std::slice::from_raw_parts(sps, sps_len) }.to_vec(),
        pps: unsafe { std::slice::from_raw_parts(pps, pps_len) }.to_vec(),
    });
}

extern "C" fn on_frame(ctx: *mut c_void, data: *const u8, len: usize, capture_us: u64, key: i32, ltr: i64, recovery: i32) {
    let sink = unsafe { &*(ctx as *const Sink) };
    sink.push_frame_with(|| Event::Frame {
        data: unsafe { std::slice::from_raw_parts(data, len) }.to_vec(),
        capture_us,
        keyframe: key != 0,
        ltr: (ltr >= 0).then_some(ltr),
        recovery: recovery != 0,
    });
}

// ---------- system audio ----------

struct MacAudio {
    handle: *mut c_void,
    ctx: *mut c_void, // Box<SyncSender<AudioPacket>>
}

// The shim serializes its own state; ctx lives until ipd_mac_audio_stop returns.
unsafe impl Send for MacAudio {}
unsafe impl Sync for MacAudio {}

pub fn start_audio(muted: bool, tx: SyncSender<AudioPacket>) -> Result<Box<dyn AudioCapture>> {
    let ctx = Box::into_raw(Box::new(tx)) as *mut c_void;
    let mut err = [0 as c_char; 512];
    let h = unsafe { ipd_mac_audio_start(muted as i32, on_audio, ctx, err.as_mut_ptr(), err.len()) };
    if h.is_null() {
        unsafe { drop(Box::from_raw(ctx as *mut SyncSender<AudioPacket>)) };
        bail!("failed to start audio capture: {}", from_c(err.as_ptr()));
    }
    Ok(Box::new(MacAudio { handle: h, ctx }))
}

impl AudioCapture for MacAudio {
    fn set_local_muted(&self, muted: bool) {
        unsafe { ipd_mac_audio_set_muted(self.handle, muted as i32) }
    }
}

impl Drop for MacAudio {
    fn drop(&mut self) {
        unsafe {
            ipd_mac_audio_stop(self.handle); // no more callbacks after this returns
            drop(Box::from_raw(self.ctx as *mut SyncSender<AudioPacket>));
        }
    }
}

/// Runs on the Core Audio IO thread: copy and hand off without blocking.
extern "C" fn on_audio(ctx: *mut c_void, pcm: *const i16, frames: usize, rate: u32, channels: u32) {
    let tx = unsafe { &*(ctx as *const SyncSender<AudioPacket>) };
    let count = frames * channels as usize;
    let mut bytes = Vec::with_capacity(count * 2);
    #[cfg(target_endian = "little")]
    bytes.extend_from_slice(unsafe { std::slice::from_raw_parts(pcm.cast::<u8>(), count * 2) });
    #[cfg(target_endian = "big")]
    for s in unsafe { std::slice::from_raw_parts(pcm, count) } {
        bytes.extend_from_slice(&s.to_le_bytes());
    }
    let _ = tx.try_send(AudioPacket { pcm: bytes, rate, channels: channels as u8 });
}

// ---------- Bonjour ----------

/// Announces a service through the system's mDNSResponder; lives until the process exits.
pub fn advertise(name: &str, service_type: &str, port: u16, txt: &[(&str, &str)]) -> Result<()> {
    // TXT record: length-prefixed "key=value" strings
    let mut rec = Vec::new();
    for (k, v) in txt {
        let item = format!("{k}={v}");
        rec.push(item.len().min(255) as u8);
        rec.extend_from_slice(&item.as_bytes()[..item.len().min(255)]);
    }
    let name = std::ffi::CString::new(name)?;
    let ty = std::ffi::CString::new(service_type)?;
    let e = unsafe { ipd_mac_bonjour_register(name.as_ptr(), ty.as_ptr(), port, rec.as_ptr(), rec.len() as u16) };
    if e != 0 {
        bail!("DNSServiceRegister failed ({e})");
    }
    Ok(())
}

// ---------- keyboard ----------

/// USB HID usage (page 7) → macOS virtual key code (ANSI layout positions).
fn mac_keycode(hid: u16) -> Option<u16> {
    const LETTERS: [u16; 26] = [0, 11, 8, 2, 14, 3, 5, 4, 34, 38, 40, 37, 46, 45, 31, 35, 12, 15, 1, 17, 32, 9, 13, 7, 16, 6];
    const DIGITS: [u16; 10] = [18, 19, 20, 21, 23, 22, 26, 28, 25, 29]; // 1…9, 0
    const F_KEYS: [u16; 12] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111];
    Some(match hid {
        0x04..=0x1D => LETTERS[(hid - 0x04) as usize],
        0x1E..=0x27 => DIGITS[(hid - 0x1E) as usize],
        0x28 => 36,  // Enter
        0x29 => 53,  // Esc
        0x2A => 51,  // Backspace
        0x2B => 48,  // Tab
        0x2C => 49,  // Space
        0x2D => 27,  // -
        0x2E => 24,  // =
        0x2F => 33,  // [
        0x30 => 30,  // ]
        0x31 => 42,  // \
        0x33 => 41,  // ;
        0x34 => 39,  // '
        0x35 => 50,  // `
        0x36 => 43,  // ,
        0x37 => 47,  // .
        0x38 => 44,  // /
        0x3A..=0x45 => F_KEYS[(hid - 0x3A) as usize],
        0x4A => 115, // Home
        0x4B => 116, // Page Up
        0x4C => 117, // Delete (forward)
        0x4D => 119, // End
        0x4E => 121, // Page Down
        0x4F => 124, // Right
        0x50 => 123, // Left
        0x51 => 125, // Down
        0x52 => 126, // Up
        _ => return None,
    })
}

// ---------- called from the menu (macos_app.m) ----------

/// "Show on iPad" was picked: connect to that iPad.
#[no_mangle]
pub extern "C" fn ipd_rust_knock(addr: *const c_char, port: u16, name: *const c_char) {
    crate::knock::request(crate::knock::Knock { addr: from_c(addr), port, name: from_c(name) });
}

/// Where system audio plays (0 computer, 1 iPad), for the menu's check marks.
#[no_mangle]
pub extern "C" fn ipd_rust_audio_mode() -> u8 {
    crate::session::AUDIO_SWITCH.get() as u8
}

/// The menu switched where audio plays: a running session applies it and tells the iPad, otherwise
/// the next session starts with it.
#[no_mangle]
pub extern "C" fn ipd_rust_set_audio_mode(mode: u8) {
    crate::session::AUDIO_SWITCH.set(crate::protocol::AudioMode::from_u8(mode));
}

/// 1 if a device announcing this id is paired with this computer.
#[no_mangle]
pub extern "C" fn ipd_rust_is_paired(id: *const c_char) -> i32 {
    crate::knock::is_paired(&from_c(id)) as i32
}

/// This computer's Bonjour id into buf (NUL-terminated).
#[no_mangle]
pub extern "C" fn ipd_rust_my_id(buf: *mut c_char, len: usize) {
    if len == 0 {
        return;
    }
    let id = crate::knock::my_id();
    let n = id.len().min(len - 1);
    unsafe {
        std::ptr::copy_nonoverlapping(id.as_ptr() as *const c_char, buf, n);
        *buf.add(n) = 0;
    }
}

/// Services of a type on the local network, through the system's Bonjour (mDNSResponder).
pub fn find_services(service_type: &str, wait: std::time::Duration) -> Vec<super::Found> {
    let mut buf: Vec<FoundC> = (0..32).map(|_| FoundC { name: [0; 128], addr: [0; 64], port: 0, txt: [0; 512] }).collect();
    let ty = c(service_type);
    let n = unsafe { ipd_mac_find_services(ty.as_ptr(), buf.as_mut_ptr(), buf.len() as i32, wait.as_millis() as i32) };
    buf.iter()
        .take(n.max(0) as usize)
        .map(|f| super::Found {
            name: from_c(f.name.as_ptr()),
            addr: from_c(f.addr.as_ptr()),
            port: f.port,
            txt: from_c(f.txt.as_ptr())
                .lines()
                .filter_map(|l| l.split_once('='))
                .map(|(k, v)| (k.to_string(), v.to_string()))
                .collect(),
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::mpsc::sync_channel;

    #[test]
    fn zero_length_id_buffer_is_untouched() {
        let mut sentinel: c_char = 42;
        ipd_rust_my_id(&mut sentinel, 0);
        assert_eq!(sentinel, 42);
    }

    #[test]
    fn audio_is_interleaved_little_endian() {
        let (mut tx, rx) = sync_channel::<AudioPacket>(1);
        let pcm = [0x1234, -2, i16::MIN, i16::MAX];
        on_audio(std::ptr::addr_of_mut!(tx).cast(), pcm.as_ptr(), 2, 48000, 2);
        let packet = rx.try_recv().unwrap();
        assert_eq!(packet.pcm, [0x34, 0x12, 0xfe, 0xff, 0, 0x80, 0xff, 0x7f]);
        assert_eq!((packet.rate, packet.channels), (48000, 2));
    }
}

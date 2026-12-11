use super::{AudioCapture, AudioPacket, Display, DisplayOptions, Event, MouseButton, PointerAction, Sink, Stream, StreamParams};
use anyhow::{bail, Result};
use std::ffi::{c_char, c_void, CStr};
use std::sync::mpsc::SyncSender;
use std::sync::Arc;

type ConfigCb = extern "C" fn(*mut c_void, *const u8, usize, *const u8, usize);
type FrameCb = extern "C" fn(*mut c_void, *const u8, usize, u64, i32);
type AudioCb = extern "C" fn(*mut c_void, *const i16, usize, u32, u32);

extern "C" {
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
    fn ipd_mac_stream_set_bitrate(h: *mut c_void, kbps: u32);
    fn ipd_mac_stream_stop(h: *mut c_void);
    fn ipd_mac_pointer(display: u32, action: i32, button: i32, x: f64, y: f64);
    fn ipd_mac_scroll(display: u32, dx: f64, dy: f64);
    fn ipd_mac_release_buttons();
    fn ipd_mac_audio_start(muted: i32, cb: AudioCb, ctx: *mut c_void, err: *mut c_char, err_len: usize) -> *mut c_void;
    fn ipd_mac_audio_set_muted(h: *mut c_void, muted: i32);
    fn ipd_mac_audio_stop(h: *mut c_void);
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

fn cstr(buf: &[c_char]) -> String {
    unsafe { CStr::from_ptr(buf.as_ptr()) }.to_string_lossy().into_owned()
}

struct MacDisplay {
    id: u32,
    info: String,
}

pub fn create_display(o: &DisplayOptions) -> Result<Box<dyn Display>> {
    let mut info = [0 as c_char; 512];
    let id = unsafe { ipd_mac_display_create(o.width, o.height, o.hidpi as i32, o.refresh, info.as_mut_ptr(), info.len()) };
    if id == 0 {
        bail!("failed to create the virtual display: {}", cstr(&info));
    }
    Ok(Box::new(MacDisplay { id, info: cstr(&info) }))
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
            bail!("failed to start capture: {}", cstr(&err));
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
    fn request_keyframe(&self) {
        unsafe { ipd_mac_stream_request_keyframe(self.handle) }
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
}

impl Drop for MacStream {
    fn drop(&mut self) {
        unsafe {
            ipd_mac_release_buttons(); // client dropped mid-drag — do not leave a button held down
            ipd_mac_stream_stop(self.handle); // no more callbacks after this returns
            drop(Arc::from_raw(self.ctx as *const Sink));
        }
    }
}

extern "C" fn on_config(ctx: *mut c_void, sps: *const u8, sps_len: usize, pps: *const u8, pps_len: usize) {
    let sink = unsafe { &*(ctx as *const Sink) };
    let (sps, pps) = unsafe { (std::slice::from_raw_parts(sps, sps_len).to_vec(), std::slice::from_raw_parts(pps, pps_len).to_vec()) };
    sink.push_config(Event::Config { sps, pps });
}

extern "C" fn on_frame(ctx: *mut c_void, data: *const u8, len: usize, capture_us: u64, key: i32) {
    let sink = unsafe { &*(ctx as *const Sink) };
    let data = unsafe { std::slice::from_raw_parts(data, len) }.to_vec();
    sink.push_frame(Event::Frame { data, capture_us, keyframe: key != 0 });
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
        bail!("failed to start audio capture: {}", cstr(&err));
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
    let samples = unsafe { std::slice::from_raw_parts(pcm, frames * channels as usize) };
    let mut bytes = Vec::with_capacity(samples.len() * 2);
    for s in samples {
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

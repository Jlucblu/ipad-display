use super::{Display, DisplayOptions, Event, MouseButton, PointerAction, Sink, Stream, StreamParams};
use anyhow::{bail, Result};
use std::ffi::{c_char, c_void, CStr};
use std::sync::Arc;

type ConfigCb = extern "C" fn(*mut c_void, *const u8, usize, *const u8, usize);
type FrameCb = extern "C" fn(*mut c_void, *const u8, usize, u64, i32);

extern "C" {
    fn ipd_mac_now_us() -> u64;
    fn ipd_mac_run_main_loop();
    fn ipd_mac_display_create(w: u32, h: u32, hidpi: i32, refresh: u32, info: *mut c_char, info_len: usize) -> u32;
    fn ipd_mac_stream_start(
        display: u32, w: u32, h: u32, fps: u32, kbps: u32,
        cfg_cb: ConfigCb, frame_cb: FrameCb, ctx: *mut c_void,
        err: *mut c_char, err_len: usize,
    ) -> *mut c_void;
    fn ipd_mac_stream_request_keyframe(h: *mut c_void);
    fn ipd_mac_stream_stop(h: *mut c_void);
    fn ipd_mac_pointer(display: u32, action: i32, button: i32, x: f64, y: f64);
    fn ipd_mac_scroll(display: u32, dx: f64, dy: f64);
    fn ipd_mac_release_buttons();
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
        bail!("не удалось создать виртуальный дисплей: {}", cstr(&info));
    }
    Ok(Box::new(MacDisplay { id, info: cstr(&info) }))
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
            bail!("не удалось запустить захват: {}", cstr(&err));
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

// Функции шима потокобезопасны; ctx живёт до ipd_mac_stream_stop.
unsafe impl Send for MacStream {}
unsafe impl Sync for MacStream {}

impl Stream for MacStream {
    fn request_keyframe(&self) {
        unsafe { ipd_mac_stream_request_keyframe(self.handle) }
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
            ipd_mac_release_buttons(); // клиент отвалился посреди перетаскивания — не оставляем кнопку зажатой
            ipd_mac_stream_stop(self.handle); // после возврата колбэков больше не будет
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

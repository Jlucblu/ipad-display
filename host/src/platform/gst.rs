//! A thin FFI layer over the GStreamer runtime libraries (no -dev packages needed: build.rs links
//! the versioned .so.0 files directly). Only what the Linux adapter uses.
#![allow(non_camel_case_types)]
use anyhow::{bail, Result};
use std::ffi::{c_char, c_int, c_uint, c_void, CStr, CString};
use std::ptr::null_mut;
use std::sync::Once;

pub type GstElement = c_void;

#[repr(C)]
struct GError {
    domain: u32,
    code: c_int,
    message: *mut c_char,
}

#[repr(C)]
pub struct GstMapInfo {
    memory: *mut c_void,
    flags: c_uint,
    pub data: *mut u8,
    pub size: usize,
    maxsize: usize,
    user_data: [*mut c_void; 4],
    reserved: [*mut c_void; 4],
}

pub const STATE_NULL: c_int = 1;
pub const STATE_PLAYING: c_int = 4;
const MESSAGE_ERROR: c_int = 1 << 1;
const MAP_READ: c_int = 1;
const MAP_WRITE: c_int = 2;
/// GST_BUFFER_FLAG_DELTA_UNIT
const FLAG_DELTA_UNIT: u32 = 1 << 13;
pub const CLOCK_TIME_NONE: u64 = u64::MAX;

extern "C" {
    fn gst_init(argc: *mut c_int, argv: *mut *mut *mut c_char);
    fn gst_parse_launch(desc: *const c_char, err: *mut *mut GError) -> *mut GstElement;
    fn gst_bin_get_by_name(bin: *mut GstElement, name: *const c_char) -> *mut GstElement;
    fn gst_element_set_state(el: *mut GstElement, state: c_int) -> c_int;
    fn gst_element_get_state(el: *mut GstElement, state: *mut c_int, pending: *mut c_int, timeout: u64) -> c_int;
    fn gst_element_send_event(el: *mut GstElement, ev: *mut c_void) -> c_int;
    fn gst_element_get_bus(el: *mut GstElement) -> *mut c_void;
    fn gst_element_get_clock(el: *mut GstElement) -> *mut c_void;
    fn gst_element_get_base_time(el: *mut GstElement) -> u64;
    fn gst_element_factory_find(name: *const c_char) -> *mut c_void;
    fn gst_clock_get_time(clock: *mut c_void) -> u64;
    fn gst_bus_timed_pop_filtered(bus: *mut c_void, timeout: u64, types: c_int) -> *mut c_void;
    fn gst_message_parse_error(msg: *mut c_void, err: *mut *mut GError, debug: *mut *mut c_char);
    fn gst_object_unref(obj: *mut c_void);
    fn gst_mini_object_unref(obj: *mut c_void);
    fn gst_sample_get_buffer(s: *mut c_void) -> *mut c_void;
    fn gst_sample_get_caps(s: *mut c_void) -> *mut c_void;
    fn gst_sample_get_segment(s: *mut c_void) -> *mut c_void;
    fn gst_segment_to_running_time(seg: *const c_void, format: c_int, position: u64) -> u64;
    fn gst_caps_get_structure(caps: *mut c_void, i: c_uint) -> *mut c_void;
    fn gst_structure_get_value(s: *mut c_void, field: *const c_char) -> *const c_void;
    fn gst_buffer_map(buf: *mut c_void, info: *mut GstMapInfo, flags: c_int) -> c_int;
    fn gst_buffer_unmap(buf: *mut c_void, info: *mut GstMapInfo);
    fn gst_app_sink_try_pull_sample(sink: *mut GstElement, timeout: u64) -> *mut c_void;
    fn gst_app_sink_is_eos(sink: *mut GstElement) -> c_int;
    fn gst_app_src_push_buffer(src: *mut GstElement, buf: *mut c_void) -> c_int;
    fn gst_buffer_new_allocate(alloc: *mut c_void, size: usize, params: *mut c_void) -> *mut c_void;
    fn gst_caps_from_string(s: *const c_char) -> *mut c_void;
    fn gst_video_event_new_upstream_force_key_unit(running_time: u64, all_headers: c_int, count: c_uint) -> *mut c_void;
    fn g_object_set(obj: *mut c_void, first: *const c_char, ...);
    fn g_value_get_boxed(v: *const c_void) -> *mut c_void;
    fn g_error_free(e: *mut GError);
    fn g_free(p: *mut c_void);
}

pub fn init() {
    static ONCE: Once = Once::new();
    ONCE.call_once(|| unsafe { gst_init(null_mut(), null_mut()) });
}

pub fn has_element(name: &str) -> bool {
    init();
    let n = CString::new(name).unwrap();
    let f = unsafe { gst_element_factory_find(n.as_ptr()) };
    if f.is_null() {
        return false;
    }
    unsafe { gst_object_unref(f) };
    true
}

/// A running pipeline; set to NULL and released in Drop.
pub struct Pipeline {
    pub el: *mut GstElement,
    bus: *mut c_void,
    clock: std::sync::Mutex<*mut c_void>,
}

// GStreamer objects are thread-safe (refcounted, internally locked).
unsafe impl Send for Pipeline {}
unsafe impl Sync for Pipeline {}

impl Pipeline {
    pub fn launch(desc: &str) -> Result<Pipeline> {
        init();
        let d = CString::new(desc)?;
        let mut err: *mut GError = null_mut();
        let el = unsafe { gst_parse_launch(d.as_ptr(), &mut err) };
        if !err.is_null() {
            let msg = unsafe { CStr::from_ptr((*err).message) }.to_string_lossy().into_owned();
            unsafe { g_error_free(err) };
            if !el.is_null() {
                unsafe { gst_object_unref(el) };
            }
            bail!("pipeline: {msg}");
        }
        let bus = unsafe { gst_element_get_bus(el) };
        Ok(Pipeline { el, bus, clock: std::sync::Mutex::new(null_mut()) })
    }

    pub fn by_name(&self, name: &str) -> Option<Element> {
        let n = CString::new(name).ok()?;
        let e = unsafe { gst_bin_get_by_name(self.el, n.as_ptr()) };
        (!e.is_null()).then_some(Element(e))
    }

    /// Goes to PLAYING and waits up to timeout for the change (live sources finish asynchronously).
    pub fn play(&self, timeout: std::time::Duration) -> Result<()> {
        if unsafe { gst_element_set_state(self.el, STATE_PLAYING) } == 0 {
            bail!("cannot start: {}", self.error().unwrap_or_else(|| "state change failed".into()));
        }
        let (mut s, mut p) = (0, 0);
        let r = unsafe { gst_element_get_state(self.el, &mut s, &mut p, timeout.as_nanos() as u64) };
        if r == 0 {
            bail!("cannot start: {}", self.error().unwrap_or_else(|| "state change failed".into()));
        }
        Ok(())
    }

    /// Stops the pipeline now (also done on drop); disconnects from PipeWire.
    pub fn set_null(&self) -> c_int {
        unsafe { gst_element_set_state(self.el, STATE_NULL) }
    }

    /// The first pending error message, if any.
    pub fn error(&self) -> Option<String> {
        let m = unsafe { gst_bus_timed_pop_filtered(self.bus, 0, MESSAGE_ERROR) };
        if m.is_null() {
            return None;
        }
        let (mut e, mut dbg): (*mut GError, *mut c_char) = (null_mut(), null_mut());
        unsafe { gst_message_parse_error(m, &mut e, &mut dbg) };
        let mut s = if e.is_null() { "error".into() } else { unsafe { CStr::from_ptr((*e).message) }.to_string_lossy().into_owned() };
        if !dbg.is_null() {
            s += &format!(" ({})", unsafe { CStr::from_ptr(dbg) }.to_string_lossy());
        }
        unsafe {
            if !e.is_null() {
                g_error_free(e)
            }
            g_free(dbg as *mut c_void);
            gst_mini_object_unref(m);
        }
        Some(s)
    }

    /// Pipeline running time now, ns (for buffer timestamps → age).
    pub fn running_time(&self) -> Option<u64> {
        let mut c = self.clock.lock().unwrap_or_else(|e| e.into_inner());
        if c.is_null() {
            *c = unsafe { gst_element_get_clock(self.el) };
            if c.is_null() {
                return None;
            }
        }
        let now = unsafe { gst_clock_get_time(*c) };
        Some(now.saturating_sub(unsafe { gst_element_get_base_time(self.el) }))
    }
}

impl Drop for Pipeline {
    fn drop(&mut self) {
        unsafe {
            gst_element_set_state(self.el, STATE_NULL);
            let c = *self.clock.lock().unwrap_or_else(|e| e.into_inner());
            if !c.is_null() {
                gst_object_unref(c);
            }
            gst_object_unref(self.bus);
            gst_object_unref(self.el);
        }
    }
}

pub struct Element(pub *mut GstElement);
unsafe impl Send for Element {}
unsafe impl Sync for Element {}

impl Element {
    pub fn set_uint(&self, prop: &str, v: u32) {
        let p = CString::new(prop).unwrap();
        unsafe { g_object_set(self.0, p.as_ptr(), v as c_uint, std::ptr::null::<c_char>()) };
    }
    pub fn set_caps(&self, caps: &str) {
        let c = CString::new(caps).unwrap();
        unsafe {
            let caps = gst_caps_from_string(c.as_ptr());
            if caps.is_null() {
                return;
            }
            g_object_set(self.0, c"caps".as_ptr(), caps, std::ptr::null::<c_char>());
            gst_mini_object_unref(caps);
        }
    }
    /// appsrc: a new buffer of size bytes, filled by fill, pushed downstream.
    pub fn push_with(&self, size: usize, fill: impl FnOnce(*mut u8)) {
        unsafe {
            let buf = gst_buffer_new_allocate(null_mut(), size, null_mut());
            if buf.is_null() {
                return;
            }
            let mut info: GstMapInfo = std::mem::zeroed();
            if gst_buffer_map(buf, &mut info, MAP_WRITE) == 0 {
                gst_mini_object_unref(buf);
                return;
            }
            fill(info.data);
            gst_buffer_unmap(buf, &mut info);
            gst_app_src_push_buffer(self.0, buf); // takes the buffer
        }
    }
    /// Asks the encoder upstream for a keyframe (with SPS/PPS).
    pub fn force_keyframe(&self) {
        unsafe {
            let ev = gst_video_event_new_upstream_force_key_unit(CLOCK_TIME_NONE, 1, 0);
            gst_element_send_event(self.0, ev);
        }
    }
    /// appsink: next sample or None after timeout.
    pub fn pull(&self, timeout: std::time::Duration) -> Option<Sample> {
        let s = unsafe { gst_app_sink_try_pull_sample(self.0, timeout.as_nanos() as u64) };
        (!s.is_null()).then_some(Sample(s))
    }
    pub fn is_eos(&self) -> bool {
        unsafe { gst_app_sink_is_eos(self.0) != 0 }
    }
}

impl Drop for Element {
    fn drop(&mut self) {
        unsafe { gst_object_unref(self.0) }
    }
}

pub struct Sample(*mut c_void);

impl Sample {
    /// Bytes, running time of the frame (ns, CLOCK_TIME_NONE if unknown), keyframe. Encoders shift
    /// timestamps (by 1000 hours), so the PTS is converted through the sample's segment.
    pub fn read(&self) -> Option<(Vec<u8>, u64, bool)> {
        unsafe {
            let buf = gst_sample_get_buffer(self.0);
            if buf.is_null() {
                return None;
            }
            let flags = *((buf as *const u8).add(16) as *const u32);
            let pts = *((buf as *const u8).add(72) as *const u64);
            let seg = gst_sample_get_segment(self.0);
            let rt = if pts == CLOCK_TIME_NONE || seg.is_null() { CLOCK_TIME_NONE } else { gst_segment_to_running_time(seg, 3, pts) };
            let data = map(buf)?;
            Some((data, rt, flags & FLAG_DELTA_UNIT == 0))
        }
    }
    /// The "codec_data" buffer of the caps (avcC for H.264).
    pub fn codec_data(&self) -> Option<Vec<u8>> {
        unsafe {
            let caps = gst_sample_get_caps(self.0);
            if caps.is_null() {
                return None;
            }
            let st = gst_caps_get_structure(caps, 0);
            if st.is_null() {
                return None;
            }
            let v = gst_structure_get_value(st, c"codec_data".as_ptr());
            if v.is_null() {
                return None;
            }
            let buf = g_value_get_boxed(v);
            if buf.is_null() {
                return None;
            }
            map(buf)
        }
    }
}

unsafe fn map(buf: *mut c_void) -> Option<Vec<u8>> {
    let mut info: GstMapInfo = std::mem::zeroed();
    if gst_buffer_map(buf, &mut info, MAP_READ) == 0 {
        return None;
    }
    let v = std::slice::from_raw_parts(info.data, info.size).to_vec();
    gst_buffer_unmap(buf, &mut info);
    Some(v)
}

impl Drop for Sample {
    fn drop(&mut self) {
        unsafe { gst_mini_object_unref(self.0) }
    }
}

/// avcC → (SPS, PPS): the first of each.
pub fn parse_avcc(c: &[u8]) -> Option<(Vec<u8>, Vec<u8>)> {
    if c.len() < 7 || c[0] != 1 {
        return None;
    }
    let mut i = 6;
    let rd = |i: &mut usize| -> Option<Vec<u8>> {
        let n = u16::from_be_bytes([*c.get(*i)?, *c.get(*i + 1)?]) as usize;
        let v = c.get(*i + 2..*i + 2 + n)?.to_vec();
        *i += 2 + n;
        Some(v)
    };
    let nsps = c[5] & 0x1F;
    let mut sps = None;
    for _ in 0..nsps {
        let v = rd(&mut i)?;
        sps.get_or_insert(v);
    }
    let npps = *c.get(i)?;
    i += 1;
    let mut pps = None;
    for _ in 0..npps {
        let v = rd(&mut i)?;
        pps.get_or_insert(v);
    }
    Some((sps?, pps?))
}

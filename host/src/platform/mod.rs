//! Платформенные адаптеры: виртуальный дисплей, захват + аппаратное кодирование H.264, ввод.
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::SyncSender;
use std::sync::Arc;

pub struct DisplayOptions {
    /// размер в точках
    pub width: u32,
    pub height: u32,
    pub hidpi: bool,
    pub refresh: u32,
}

#[derive(Clone, Copy, Debug)]
pub struct StreamParams {
    pub width: u32,
    pub height: u32,
    pub fps: u32,
    pub bitrate_kbps: u32,
}

pub enum Event {
    /// параметры H.264 (SPS/PPS) — приходят перед первым кадром и при изменении
    Config { sps: Vec<u8>, pps: Vec<u8> },
    /// кадр в формате AVCC (NAL с 4-байтной длиной)
    Frame { data: Vec<u8>, capture_us: u64, keyframe: bool },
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

/// Куда адаптер складывает закодированные кадры.
pub struct Sink {
    tx: SyncSender<Event>,
    /// выставляется, если кадр пришлось выбросить
    pub overflow: AtomicBool,
}

impl Sink {
    pub fn new(tx: SyncSender<Event>) -> Self {
        Sink { tx, overflow: AtomicBool::new(false) }
    }
    #[allow(dead_code)]
    pub fn push_frame(&self, ev: Event) {
        if self.tx.try_send(ev).is_err() {
            self.overflow.store(true, Ordering::SeqCst);
        }
    }
    #[allow(dead_code)]
    pub fn push_config(&self, ev: Event) {
        let _ = self.tx.send(ev);
    }
}

pub trait Display: Send + Sync {
    fn start_stream(&self, p: &StreamParams, sink: Arc<Sink>) -> anyhow::Result<Box<dyn Stream>>;
    fn describe(&self) -> String;
}

/// Активный захват; остановка — в Drop.
pub trait Stream: Send + Sync {
    fn request_keyframe(&self);
    /// x, y — доля экрана 0..1
    fn pointer(&self, action: PointerAction, button: MouseButton, x: f64, y: f64);
    /// сдвиг содержимого в долях экрана; dy > 0 — содержимое вниз
    fn scroll(&self, dx: f64, dy: f64);
}

#[cfg(target_os = "macos")]
mod macos;
#[cfg(target_os = "macos")]
pub use macos::{create_display, now_us, run_main_loop};

#[cfg(not(target_os = "macos"))]
mod unsupported;
#[cfg(not(target_os = "macos"))]
pub use unsupported::{create_display, now_us, run_main_loop};

//! Stub for Linux/Windows until adapters exist:
//! Linux — PipeWire + a virtual output (evdi / compositor) + VAAPI/x264 + uinput;
//! Windows — IddCx driver + DXGI Desktop Duplication + Media Foundation/NVENC + SendInput.
use super::{Display, DisplayOptions};
use anyhow::{bail, Result};
use std::sync::OnceLock;
use std::time::Instant;

pub fn now_us() -> u64 {
    static START: OnceLock<Instant> = OnceLock::new();
    START.get_or_init(Instant::now).elapsed().as_micros() as u64
}

pub fn run_main_loop() -> ! {
    loop {
        std::thread::park();
    }
}

pub fn create_display(_o: &DisplayOptions) -> Result<Box<dyn Display>> {
    bail!("no host adapter for {} yet", std::env::consts::OS)
}

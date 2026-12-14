//! Stub for Linux/Windows until adapters exist:
//! Linux — PipeWire + a virtual output (evdi / compositor) + VAAPI/x264 + uinput;
//! Windows — IddCx driver + DXGI Desktop Duplication + Media Foundation/NVENC + SendInput.
use super::{AudioCapture, AudioPacket, Display, DisplayOptions};
use std::sync::mpsc::SyncSender;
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

pub fn ask_pairing(_peer: &str, _code: &str) -> bool {
    false
}

pub fn create_display(_o: &DisplayOptions) -> Result<Box<dyn Display>> {
    bail!("no host adapter for {} yet", std::env::consts::OS)
}

pub fn start_audio(_muted: bool, _tx: SyncSender<AudioPacket>) -> Result<Box<dyn AudioCapture>> {
    bail!("no audio capture for {} yet", std::env::consts::OS)
}

/// Announces a service with a pure-Rust responder. It needs a host name of its own: announcing the
/// machine's real name next to the system responder can make the OS rename the computer.
pub fn advertise(name: &str, service_type: &str, port: u16, txt: &[(&str, &str)]) -> Result<()> {
    use std::sync::OnceLock;
    static DAEMON: OnceLock<mdns_sd::ServiceDaemon> = OnceLock::new();
    let daemon = match DAEMON.get() {
        Some(d) => d,
        None => {
            let d = mdns_sd::ServiceDaemon::new()?;
            DAEMON.get_or_init(|| d)
        }
    };
    let id = txt.iter().find(|(k, _)| *k == "id").map(|(_, v)| *v).unwrap_or("host");
    let info = mdns_sd::ServiceInfo::new(&format!("{service_type}.local."), name, &format!("ipd-{id}.local."), "", port, txt)?
        .enable_addr_auto();
    daemon.register(info)?;
    Ok(())
}

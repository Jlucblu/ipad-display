mod audio_codec;
mod conn;
mod hub;
mod input;
mod input_meter;
mod knock;
mod platform;
mod protocol;
mod secure;
mod session;
mod udp;
mod usbmux;

use anyhow::{bail, Context, Result};
use clap::Parser;
use conn::Conn;
use std::time::Duration;

#[derive(Parser, Debug, Clone)]
#[command(about = "ipad-display host: a virtual monitor streamed to an iPad")]
struct Args {
    /// auto (USB when the cable is in, plus Wi-Fi connections from the iPad) | usb | tcp:HOST:PORT
    #[arg(long, default_value = "auto")]
    target: String,
    /// Port this computer listens on for iPads connecting over Wi-Fi (auto mode)
    #[arg(long, default_value_t = 47801)]
    listen: u16,
    /// Device UDID (if several are connected)
    #[arg(long)]
    udid: Option<String>,
    /// Client port on the device
    #[arg(long, default_value_t = protocol::DEFAULT_PORT)]
    port: u16,
    /// Virtual display size in points
    #[arg(long, default_value = "1024x768", value_parser = parse_size)]
    display: (u32, u32),
    /// Disable HiDPI (by default the display renders at 2x)
    #[arg(long)]
    no_hidpi: bool,
    /// Encoded video size in pixels. Default: the largest size with the display's aspect ratio
    /// that an H.264 level 4.2 hardware decoder handles (iPad 4 / A6X): 1664x1248 at 60 fps.
    #[arg(long, value_parser = parse_size)]
    encode: Option<(u32, u32)>,
    /// Frames per second
    #[arg(long, default_value_t = 60)]
    fps: u32,
    /// Bitrate, kbit/s
    #[arg(long, default_value_t = 20000)]
    bitrate: u32,
    /// Bitrate cap over Wi-Fi, kbit/s (more fills the iPad's radio and latency climbs; 12000 was the cap
    /// until 2026-12-15, 8000 leaves the 802.11n single-antenna radio air time for repairs and input)
    #[arg(long, default_value_t = 8000)]
    wifi_bitrate: u32,
    /// Where system audio plays: the iPad (computer muted) or the computer; a three-finger tap on the iPad toggles it
    #[arg(long, value_enum, default_value = "ipad")]
    audio: protocol::AudioMode,
    /// Accept pairing requests from new devices without asking in the terminal
    #[arg(long)]
    pair: bool,
    /// Name shown on the iPad (default: the computer's host name)
    #[arg(long)]
    name: Option<String>,
    /// List usbmuxd devices and exit
    #[arg(long)]
    list: bool,
}

fn parse_size(s: &str) -> Result<(u32, u32), String> {
    let (a, b) = s.split_once('x').ok_or("expected WxH")?;
    Ok((a.parse().map_err(|_| "invalid width")?, b.parse().map_err(|_| "invalid height")?))
}

fn main() -> Result<()> {
    // Started from "iPad Display Host.app": a menu-bar app with default settings, logging to a file.
    let app = platform::is_app_bundle();
    let args = if app { Args::parse_from(["ipd-host"]) } else { Args::parse() };
    if args.list {
        for d in usbmux::list_devices()? {
            println!("{}  id={}  {}", d.serial, d.id, d.connection_type);
        }
        return Ok(());
    }
    if app {
        platform::start_app_mode()?;
        eprintln!("--- iPad Display Host {} started at {}", env!("CARGO_PKG_VERSION"), session::wall_clock());
    }
    // The main thread runs the platform run loop (macOS needs it for CGVirtualDisplay; the app's menu
    // lives there too); all work happens on a separate thread.
    std::thread::spawn(move || {
        if let Err(e) = run(args) {
            eprintln!("error: {e:#}");
            if app {
                // keep the menu so the user can read the error and open the log
                platform::set_status(platform::Status::Error(&format!("{e:#}")));
                return;
            }
            std::process::exit(1);
        }
        std::process::exit(0);
    });
    if app {
        platform::run_app()
    }
    platform::run_main_loop()
}

/// Holds an exclusive lock on a file in the runtime directory for as long as the host runs.
fn single_instance() -> Result<std::fs::File> {
    let dir = std::env::var_os("XDG_RUNTIME_DIR").map(std::path::PathBuf::from).unwrap_or_else(std::env::temp_dir);
    let path = dir.join("ipd-host.lock");
    let f = std::fs::OpenOptions::new().create(true).truncate(false).write(true).open(&path).with_context(|| format!("cannot open {}", path.display()))?;
    if f.try_lock().is_err() {
        bail!("another ipd-host is already running in this session ({} is locked)", path.display());
    }
    Ok(f)
}

fn run(args: Args) -> Result<()> {
    // One host per user session: two hosts mean two virtual displays at once, and on Linux a second
    // one appearing while the first goes away crashed GNOME Shell (out of video memory on NVIDIA).
    let _single = single_instance()?;
    platform::watch_power();
    // The virtual display exists only while a client is connected and accepted.
    let display_opts = platform::DisplayOptions {
        width: args.display.0,
        height: args.display.1,
        hidpi: !args.no_hidpi,
        refresh: args.fps,
    };
    let make_display = || platform::create_display(&display_opts);

    let scale = if args.no_hidpi { 1 } else { 2 };
    let (pw, ph) = (args.display.0 * scale, args.display.1 * scale);
    let (ew, eh) = match args.encode {
        Some((w, h)) => {
            if !fits_level42(w, h, args.fps) {
                eprintln!(
                    "warning: {w}x{h} @ {} fps exceeds H.264 level 4.2 — the iPad 4 decoder will silently show a black screen",
                    args.fps
                );
            }
            (w, h)
        }
        None => fit_level42(pw, ph, args.fps),
    };
    let params = platform::StreamParams { width: ew & !1, height: eh & !1, fps: args.fps, bitrate_kbps: args.bitrate };

    session::AUDIO_SWITCH.set(args.audio);
    // lives as long as the process; the menu asks it whether a device is paired
    let sec: &'static secure::Security = Box::leak(Box::new(secure::Security::load(args.name.clone(), args.pair)?));
    knock::set_security(sec);
    let hub = hub::Hub::new();
    let run_session = |c: Box<dyn Conn>, link: hub::Link| {
        let secure = link == hub::Link::Net;
        session::run(c, &make_display, &params, sec, secure, link, &hub, args.wifi_bitrate)
    };

    if let Some(addr) = args.target.strip_prefix("tcp:") {
        // dial a known iPad over the network
        let mut last_err = String::new();
        loop {
            match std::net::TcpStream::connect(addr) {
                Ok(c) => {
                    last_err.clear();
                    eprintln!("client connected");
                    match run_session(Box::new(c), hub::Link::Net) {
                        Err(e) if e.downcast_ref::<session::Declined>().is_some() => {
                            // the iPad stays with its current computer (answered, or nobody did): a refusal
                            // is final, knocking on would only ask the user again and again
                            eprintln!("the iPad declined: it stays with its current computer — not knocking again");
                            return Ok(());
                        }
                        Err(e) => eprintln!("session ended: {e:#}"),
                        Ok(()) => {}
                    }
                }
                Err(e) => log_once(&mut last_err, format!("waiting for client: {e:#}")),
            }
            hub.expire_display();
            std::thread::sleep(Duration::from_secs(1));
        }
    }
    if args.target != "auto" && args.target != "usb" {
        bail!("unknown --target: {}", args.target);
    }
    std::thread::scope(|sc| {
        if args.target == "auto" {
            let listener = std::net::TcpListener::bind(("0.0.0.0", args.listen))
                .with_context(|| format!("cannot listen on port {}", args.listen))?;
            advertise(sec, args.listen);
            eprintln!("listening for iPads over Wi-Fi on port {} as '{}'", args.listen, sec.name);
            let run_session = &run_session;
            let knocks = knock::channel();
            let hub_ref = &hub;
            sc.spawn(move || knock::serve(knocks, hub_ref, run_session));
            sc.spawn(move || knock::safety_net(hub_ref));
            sc.spawn(move || {
                for c in listener.incoming().flatten() {
                    let peer = c.peer_addr().map(|a| a.to_string()).unwrap_or_default(); // with the port: the iPad logs it too
                    sc.spawn(move || {
                        eprintln!("iPad connecting over Wi-Fi from {peer}");
                        if let Err(e) = run_session(Box::new(c), hub::Link::Net) {
                            eprintln!("Wi-Fi session ended: {e:#}");
                        }
                    });
                }
            });
            usb_watch(&args, &hub, &run_session)
        } else {
            usb_watch(&args, &hub, &run_session)
        }
    })
}

/// Prints a status line only when it changes (the loops retry every second).
fn log_once(last: &mut String, msg: String) {
    if *last != msg {
        eprintln!("{msg}");
        *last = msg;
    }
}

/// Connects to the iPad whenever it is on the cable. A device that answered "charge only" is left
/// alone until it is unplugged (usbmuxd gives a re-plugged device a new id).
fn usb_watch(args: &Args, hub: &hub::Hub, run_session: &dyn Fn(Box<dyn Conn>, hub::Link) -> Result<()>) -> ! {
    let mut declined: std::collections::HashSet<u64> = Default::default();
    let mut last = String::new();
    loop {
        match usbmux::list_devices() {
            Ok(devs) => {
                let usb: Vec<_> = devs
                    .into_iter()
                    .filter(|d| d.connection_type == "USB")
                    .filter(|d| args.udid.as_deref().map_or(true, |u| d.serial.eq_ignore_ascii_case(u)))
                    .collect();
                declined.retain(|id| usb.iter().any(|d| d.id == *id));
                if hub.cable_recheck.swap(false, std::sync::atomic::Ordering::SeqCst) && !declined.is_empty() {
                    eprintln!("an iPad picked this computer over Wi-Fi: trying the cable again");
                    declined.clear();
                }
                if let Some(d) = usb.iter().find(|d| !declined.contains(&d.id)) {
                    match usbmux::connect_id(d.id, args.port) {
                        Ok(c) => {
                            last.clear();
                            eprintln!("iPad connected over USB");
                            match run_session(c, hub::Link::Usb) {
                                Err(e) if e.downcast_ref::<session::Declined>().is_some() => {
                                    eprintln!("the iPad chose charge only — leaving it alone until the cable is plugged in again");
                                    declined.insert(d.id);
                                }
                                Err(e) if e.downcast_ref::<session::Left>().is_some() => {
                                    eprintln!("the iPad switched to another computer — leaving it alone until the cable is plugged in again");
                                    declined.insert(d.id);
                                }
                                Err(e) => eprintln!("USB session ended: {e:#}"),
                                Ok(()) => {}
                            }
                        }
                        Err(e) => log_once(&mut last, format!("USB: {e:#}")),
                    }
                } else if usb.is_empty() {
                    log_once(&mut last, "USB: no iPad on the cable".into());
                }
            }
            Err(e) => log_once(&mut last, format!("USB: {e:#}")),
        }
        hub.expire_display();
        std::thread::sleep(Duration::from_millis(300)); // a local query: cheap, and the cable shows up faster
    }
}

/// Announces this computer on the local network (_ipd-host._tcp) so iPads can list it.
fn advertise(sec: &secure::Security, port: u16) {
    let id = sec.id();
    if let Err(e) = platform::advertise(&sec.name, "_ipd-host._tcp", port, &[("id", &id), ("v", "2")]) {
        eprintln!("Bonjour unavailable: {e:#}");
    }
}

/// H.264 level 4.2 limits: at most 8704 macroblocks (16×16) per frame and 522,240 per second.
/// The A6X hardware decoder (iPad 4) does not go beyond that: at 2048x1536 the screen just turns black.
const L42_FRAME_MBS: u64 = 8704;
const L42_MBS_PER_SEC: u64 = 522_240;

fn macroblocks(w: u32, h: u32) -> u64 {
    (w as u64).div_ceil(16) * (h as u64).div_ceil(16)
}

fn fits_level42(w: u32, h: u32, fps: u32) -> bool {
    let mbs = macroblocks(w, h);
    mbs <= L42_FRAME_MBS && mbs * fps as u64 <= L42_MBS_PER_SEC
}

/// The largest size not above w×h with the same aspect ratio, a multiple of 16 on both sides
/// (no partial macroblocks, no aspect distortion), that fits level 4.2.
fn fit_level42(w: u32, h: u32, fps: u32) -> (u32, u32) {
    if fits_level42(w, h, fps) {
        return (w, h);
    }
    let mut ew = w / 16 * 16;
    while ew >= 16 {
        if (ew as u64 * h as u64) % w as u64 == 0 {
            let eh = (ew as u64 * h as u64 / w as u64) as u32;
            if eh % 16 == 0 && fits_level42(ew, eh, fps) {
                return (ew, eh);
            }
        }
        ew -= 16;
    }
    // No exact match. Start at half size and round the scaled height down to whole blocks.
    let mut ew = w / 32 * 16;
    while ew >= 16 {
        let eh = ((ew as u64 * h as u64 / w as u64) as u32 / 16 * 16).max(16);
        if fits_level42(ew, eh, fps) {
            return (ew, eh);
        }
        ew -= 16;
    }
    (16, 16)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn unusual_hidpi_sizes_fit_level42() {
        for (w, h) in [(1920, 1201), (1439, 2160)] {
            let (ew, eh) = fit_level42(w * 2, h * 2, 60);
            assert!(fits_level42(ew, eh, 60), "{ew}x{eh}");
            assert!(ew > 0 && eh > 0);
            assert_eq!((ew % 16, eh % 16), (0, 0));
            assert!((ew * h).abs_diff(eh * w) < 16 * w.max(h));
        }
    }

    #[test]
    fn ipad4_retina_fits_level42() {
        assert_eq!(fit_level42(2048, 1536, 60), (1664, 1248));
        assert_eq!(fit_level42(1024, 768, 60), (1024, 768));
        assert!(!fits_level42(2048, 1536, 30)); // the frame alone exceeds 8704 macroblocks
    }
}

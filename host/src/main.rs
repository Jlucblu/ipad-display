mod conn;
mod platform;
mod protocol;
mod secure;
mod session;
mod usbmux;

use anyhow::{bail, Result};
use clap::Parser;
use conn::Conn;
use std::time::Duration;

#[derive(Parser, Debug, Clone)]
#[command(about = "ipad-display host: a virtual monitor streamed to an iPad")]
struct Args {
    /// Where to connect: usb | tcp:HOST:PORT
    #[arg(long, default_value = "usb")]
    target: String,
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
    let args = Args::parse();
    if args.list {
        for d in usbmux::list_devices()? {
            println!("{}  id={}  {}", d.serial, d.id, d.connection_type);
        }
        return Ok(());
    }
    // The main thread runs the platform run loop (macOS needs it for CGVirtualDisplay);
    // all work happens on a separate thread.
    std::thread::spawn(move || {
        if let Err(e) = run(args) {
            eprintln!("error: {e:#}");
            std::process::exit(1);
        }
        std::process::exit(0);
    });
    platform::run_main_loop()
}

fn run(args: Args) -> Result<()> {
    let display = platform::create_display(&platform::DisplayOptions {
        width: args.display.0,
        height: args.display.1,
        hidpi: !args.no_hidpi,
        refresh: args.fps,
    })?;
    eprintln!("virtual display: {}", display.describe());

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

    let audio_mode = std::sync::atomic::AtomicU8::new(args.audio as u8);
    let sec = secure::Security::load(args.name.clone(), args.pair)?;
    let require_secure = args.target != "usb";
    let mut last_err = String::new();
    loop {
        match connect(&args) {
            Ok(c) => {
                last_err.clear();
                eprintln!("client connected");
                if let Err(e) = session::run(c, display.as_ref(), &params, &audio_mode, &sec, require_secure) {
                    eprintln!("session ended: {e:#}");
                }
            }
            Err(e) => {
                let msg = format!("{e:#}");
                if msg != last_err {
                    eprintln!("waiting for client: {msg}");
                    last_err = msg;
                }
            }
        }
        std::thread::sleep(Duration::from_secs(1));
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
    (w / 2, h / 2) // no multiple-of-16 size for this aspect ratio: just halve it
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ipad4_retina_fits_level42() {
        assert_eq!(fit_level42(2048, 1536, 60), (1664, 1248));
        assert_eq!(fit_level42(1024, 768, 60), (1024, 768));
        assert!(!fits_level42(2048, 1536, 30)); // the frame alone exceeds 8704 macroblocks
    }
}

fn connect(args: &Args) -> Result<Box<dyn Conn>> {
    if args.target == "usb" {
        usbmux::connect_device(args.udid.as_deref(), args.port)
    } else if let Some(addr) = args.target.strip_prefix("tcp:") {
        Ok(Box::new(std::net::TcpStream::connect(addr)?))
    } else {
        bail!("unknown --target: {}", args.target)
    }
}

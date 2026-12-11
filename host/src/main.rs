mod conn;
mod platform;
mod protocol;
mod session;
mod usbmux;

use anyhow::{bail, Result};
use clap::Parser;
use conn::Conn;
use std::time::Duration;

#[derive(Parser, Debug, Clone)]
#[command(about = "Хост ipad-display: виртуальный монитор, транслируемый на iPad")]
struct Args {
    /// Куда подключаться: usb | tcp:HOST:PORT
    #[arg(long, default_value = "usb")]
    target: String,
    /// UDID устройства (если подключено несколько)
    #[arg(long)]
    udid: Option<String>,
    /// Порт клиента на устройстве
    #[arg(long, default_value_t = protocol::DEFAULT_PORT)]
    port: u16,
    /// Размер виртуального дисплея в точках
    #[arg(long, default_value = "1024x768", value_parser = parse_size)]
    display: (u32, u32),
    /// Без HiDPI (по умолчанию дисплей рендерится в 2x)
    #[arg(long)]
    no_hidpi: bool,
    /// Размер кодируемого видео в пикселях. По умолчанию — наибольший размер в пропорциях дисплея,
    /// который тянет аппаратный декодер H.264 уровня 4.2 (iPad 4 / A6X): 1664x1248 при 60 fps.
    #[arg(long, value_parser = parse_size)]
    encode: Option<(u32, u32)>,
    #[arg(long, default_value_t = 60)]
    fps: u32,
    /// Битрейт, кбит/с
    #[arg(long, default_value_t = 20000)]
    bitrate: u32,
    /// Показать устройства usbmuxd и выйти
    #[arg(long)]
    list: bool,
}

fn parse_size(s: &str) -> Result<(u32, u32), String> {
    let (a, b) = s.split_once('x').ok_or("ожидается WxH")?;
    Ok((a.parse().map_err(|_| "неверная ширина")?, b.parse().map_err(|_| "неверная высота")?))
}

fn main() -> Result<()> {
    let args = Args::parse();
    if args.list {
        for d in usbmux::list_devices()? {
            println!("{}  id={}  {}", d.serial, d.id, d.connection_type);
        }
        return Ok(());
    }
    // Главный поток отдаётся под run loop платформы (нужен macOS для CGVirtualDisplay),
    // вся работа идёт в отдельном потоке.
    std::thread::spawn(move || {
        if let Err(e) = run(args) {
            eprintln!("ошибка: {e:#}");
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
    eprintln!("виртуальный дисплей: {}", display.describe());

    let scale = if args.no_hidpi { 1 } else { 2 };
    let (pw, ph) = (args.display.0 * scale, args.display.1 * scale);
    let (ew, eh) = match args.encode {
        Some((w, h)) => {
            if !fits_level42(w, h, args.fps) {
                eprintln!(
                    "внимание: {w}x{h} @ {} fps больше предела H.264 уровня 4.2 — декодер iPad 4 молча покажет чёрный экран",
                    args.fps
                );
            }
            (w, h)
        }
        None => fit_level42(pw, ph, args.fps),
    };
    let params = platform::StreamParams { width: ew & !1, height: eh & !1, fps: args.fps, bitrate_kbps: args.bitrate };

    let mut last_err = String::new();
    loop {
        match connect(&args) {
            Ok(c) => {
                last_err.clear();
                eprintln!("клиент подключён");
                if let Err(e) = session::run(c, display.as_ref(), &params) {
                    eprintln!("сессия завершена: {e:#}");
                }
            }
            Err(e) => {
                let msg = format!("{e:#}");
                if msg != last_err {
                    eprintln!("ожидание клиента: {msg}");
                    last_err = msg;
                }
            }
        }
        std::thread::sleep(Duration::from_secs(1));
    }
}

/// Пределы H.264 уровня 4.2: не больше 8704 макроблоков (16×16) в кадре и 522 240 в секунду.
/// Аппаратный декодер A6X (iPad 4) выше этого не декодирует: при 2048x1536 экран просто чернеет.
const L42_FRAME_MBS: u64 = 8704;
const L42_MBS_PER_SEC: u64 = 522_240;

fn macroblocks(w: u32, h: u32) -> u64 {
    (w as u64).div_ceil(16) * (h as u64).div_ceil(16)
}

fn fits_level42(w: u32, h: u32, fps: u32) -> bool {
    let mbs = macroblocks(w, h);
    mbs <= L42_FRAME_MBS && mbs * fps as u64 <= L42_MBS_PER_SEC
}

/// Наибольший размер не больше w×h в тех же пропорциях, кратный 16 по обеим сторонам
/// (без дробных макроблоков и без искажения пропорций), укладывающийся в уровень 4.2.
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
    (w / 2, h / 2) // пропорции, для которых нет кратного 16 размера: просто вдвое
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ipad4_retina_fits_level42() {
        assert_eq!(fit_level42(2048, 1536, 60), (1664, 1248));
        assert_eq!(fit_level42(1024, 768, 60), (1024, 768));
        assert!(!fits_level42(2048, 1536, 30)); // кадр сам по себе больше 8704 макроблоков
    }
}

fn connect(args: &Args) -> Result<Box<dyn Conn>> {
    if args.target == "usb" {
        usbmux::connect_device(args.udid.as_deref(), args.port)
    } else if let Some(addr) = args.target.strip_prefix("tcp:") {
        Ok(Box::new(std::net::TcpStream::connect(addr)?))
    } else {
        bail!("неизвестный --target: {}", args.target)
    }
}

//! ipd-probe: a test client that plays the iPad's part, written from PROTOCOL.md (not from the
//! host's code), to check a host from any computer: the secure handshake and pairing, HELLO, video
//! over TCP or UDP (saved as an H.264 Annex B file that any player opens), audio, pings and input.
//!
//!   ipd-probe --connect 192.168.1.20:47801 --seconds 10 --udp --out /tmp/x.h264
//!   ipd-probe --listen 47800          (then: ipd-host --target tcp:127.0.0.1:47800)
use anyhow::{bail, Context, Result};
use clap::Parser;
use std::collections::HashMap;
use std::io::{IsTerminal, Read, Write};
use std::net::{TcpListener, TcpStream, UdpSocket};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

extern "C" {
    fn crypto_x25519_public_key(pk: *mut u8, sk: *const u8);
    fn crypto_x25519(shared: *mut u8, sk: *const u8, pk: *const u8);
    fn crypto_aead_lock(ct: *mut u8, mac: *mut u8, key: *const u8, nonce: *const u8, ad: *const u8, ad_size: usize, pt: *const u8, size: usize);
    fn crypto_aead_unlock(pt: *mut u8, mac: *const u8, key: *const u8, nonce: *const u8, ad: *const u8, ad_size: usize, ct: *const u8, size: usize) -> i32;
    fn crypto_blake2b(hash: *mut u8, hash_size: usize, msg: *const u8, msg_size: usize);
}

#[derive(Parser)]
#[command(about = "Test client for ipad-display hosts (plays the iPad's part)")]
struct Args {
    /// Connect to a host over the network (HOST:PORT, the host listens on 47801)
    #[arg(long)]
    connect: Option<String>,
    /// Listen like the iPad does and let a host dial in (ipd-host --target tcp:ADDR:PORT)
    #[arg(long)]
    listen: Option<u16>,
    /// How long to stream
    #[arg(long, default_value_t = 10)]
    seconds: u64,
    /// Ask for video and audio over UDP
    #[arg(long)]
    udp: bool,
    /// Ask for audio
    #[arg(long)]
    audio: bool,
    /// Save the video as H.264 Annex B
    #[arg(long)]
    out: Option<PathBuf>,
    /// Accept a new host's pairing code without asking
    #[arg(long)]
    yes: bool,
    /// Name this client shows the host
    #[arg(long, default_value = "ipd-probe")]
    name: String,
    /// Move the pointer in a circle and scroll a little (checks input)
    #[arg(long)]
    input: bool,
    /// Type this text on the host (KEY_TEXT) once the picture arrives
    #[arg(long)]
    type_text: Option<String>,
    /// HELLO screen size
    #[arg(long, default_value = "2048x1536")]
    screen: String,
}

fn blake2b(out: &mut [u8], msg: &[u8]) {
    unsafe { crypto_blake2b(out.as_mut_ptr(), out.len(), msg.as_ptr(), msg.len()) }
}
fn pubkey(sk: &[u8; 32]) -> [u8; 32] {
    let mut pk = [0u8; 32];
    unsafe { crypto_x25519_public_key(pk.as_mut_ptr(), sk.as_ptr()) };
    pk
}
fn dh(sk: &[u8; 32], pk: &[u8; 32]) -> [u8; 32] {
    let mut s = [0u8; 32];
    unsafe { crypto_x25519(s.as_mut_ptr(), sk.as_ptr(), pk.as_ptr()) };
    s
}
fn random32() -> [u8; 32] {
    let mut b = [0u8; 32];
    getrandom::fill(&mut b).unwrap();
    b
}
fn hex(b: &[u8]) -> String {
    b.iter().map(|x| format!("{x:02x}")).collect()
}

struct Cipher {
    key: [u8; 32],
    n: u64,
}
impl Cipher {
    fn nonce(&mut self) -> [u8; 24] {
        let mut n = [0u8; 24];
        n[..8].copy_from_slice(&self.n.to_le_bytes());
        self.n += 1;
        n
    }
}

/// Sending half of the TCP link (shared), optionally encrypted.
struct Link {
    w: Mutex<(TcpStream, Option<Cipher>)>,
}

/// Receiving half.
struct Reader {
    r: TcpStream,
    rc: Option<Cipher>,
}

fn read_frame(r: &mut TcpStream) -> Result<Vec<u8>> {
    let mut h = [0u8; 4];
    r.read_exact(&mut h)?;
    let n = u32::from_be_bytes(h) as usize;
    if n == 0 || n > 64 << 20 {
        bail!("bad length {n}");
    }
    let mut b = vec![0u8; n];
    r.read_exact(&mut b)?;
    Ok(b)
}

fn write_plain(w: &mut TcpStream, ty: u8, p: &[u8]) -> Result<()> {
    let mut b = ((p.len() + 1) as u32).to_be_bytes().to_vec();
    b.push(ty);
    b.extend_from_slice(p);
    w.write_all(&b)?;
    Ok(())
}

impl Link {
    fn send(&self, ty: u8, p: &[u8]) -> Result<()> {
        let mut g = self.w.lock().unwrap();
        let (w, c) = &mut *g;
        match c {
            None => write_plain(w, ty, p),
            Some(c) => {
                let mut body = vec![ty];
                body.extend_from_slice(p);
                let mut out = ((body.len() + 16) as u32).to_be_bytes().to_vec();
                let mut mac = [0u8; 16];
                let nonce = c.nonce();
                unsafe { crypto_aead_lock(body.as_mut_ptr(), mac.as_mut_ptr(), c.key.as_ptr(), nonce.as_ptr(), std::ptr::null(), 0, body.as_ptr(), body.len()) };
                out.extend_from_slice(&body);
                out.extend_from_slice(&mac);
                w.write_all(&out)?;
                Ok(())
            }
        }
    }
}

impl Reader {
    fn recv(&mut self) -> Result<(u8, Vec<u8>)> {
        let mut b = read_frame(&mut self.r)?;
        if let Some(c) = &mut self.rc {
            if b.len() < 17 {
                bail!("short encrypted message");
            }
            let n = b.len() - 16;
            let nonce = c.nonce();
            let (t, mac) = b.split_at_mut(n);
            if unsafe { crypto_aead_unlock(t.as_mut_ptr(), mac.as_ptr(), c.key.as_ptr(), nonce.as_ptr(), std::ptr::null(), 0, t.as_ptr(), n) } != 0 {
                bail!("message failed authentication");
            }
            b.truncate(n);
        }
        let ty = b.remove(0);
        Ok((ty, b))
    }
}

fn state_dir() -> PathBuf {
    let home = std::env::var_os("HOME").map(PathBuf::from).unwrap_or_else(|| ".".into());
    std::env::var_os("XDG_CONFIG_HOME").map(PathBuf::from).unwrap_or_else(|| home.join(".config")).join("ipd-probe")
}

/// The client half of "Secure channel" in PROTOCOL.md. Returns the link and the UDP key.
fn handshake(mut s: TcpStream, args: &Args) -> Result<(Arc<Link>, Reader, [u8; 32], String)> {
    let dir = state_dir();
    std::fs::create_dir_all(&dir)?;
    let idp = dir.join("identity");
    let sk: [u8; 32] = match std::fs::read(&idp) {
        Ok(bytes) => bytes.try_into().ok().with_context(|| format!("invalid identity in {}", idp.display()))?,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
            let k = random32();
            let mut options = std::fs::OpenOptions::new();
            #[cfg(unix)]
            {
                use std::os::unix::fs::OpenOptionsExt;
                options.mode(0o600);
            }
            options.write(true).create_new(true).open(&idp)
                .and_then(|mut file| file.write_all(&k))
                .with_context(|| format!("cannot write {}", idp.display()))?;
            k
        }
        Err(err) => return Err(err).with_context(|| format!("cannot read {}", idp.display())),
    };
    let c_static = pubkey(&sk);
    let eph = random32();
    let c_eph = pubkey(&eph);
    let mut hello = vec![1u8];
    hello.extend_from_slice(&c_static);
    hello.extend_from_slice(&c_eph);
    hello.extend_from_slice(args.name.as_bytes());
    let t0 = Instant::now();
    write_plain(&mut s, 0x10, &hello)?;
    let b = read_frame(&mut s)?;
    if b[0] == 0x88 {
        bail!("host is busy: {}", String::from_utf8_lossy(&b[1..]));
    }
    if b[0] != 0x90 || b.len() < 1 + 1 + 96 || b[1] != 1 {
        bail!("expected host SEC_HELLO, got {:#x}", b[0]);
    }
    let h_static: [u8; 32] = b[2..34].try_into()?;
    let h_eph: [u8; 32] = b[34..66].try_into()?;
    let commit: [u8; 32] = b[66..98].try_into()?;
    let host_name = String::from_utf8_lossy(&b[98..]).into_owned();
    let n_c = random32();
    write_plain(&mut s, 0x11, &n_c)?;
    let b = read_frame(&mut s)?;
    if b[0] != 0x91 || b.len() != 33 {
        bail!("expected host SEC_NONCE");
    }
    let n_h: [u8; 32] = b[1..].try_into()?;
    let mut chk = [0u8; 32];
    blake2b(&mut chk, &n_h);
    if chk != commit {
        bail!("host nonce does not match its commitment — possible man in the middle");
    }
    let mut t = b"ipad-display/1".to_vec();
    for p in [&c_static[..], &c_eph, &h_static, &h_eph, &n_c, &n_h] {
        t.extend_from_slice(p);
    }
    let mut km = t.clone();
    for x in [dh(&eph, &h_eph), dh(&sk, &h_static), dh(&eph, &h_static), dh(&sk, &h_eph)] {
        km.extend_from_slice(&x);
    }
    let mut k = [0u8; 64];
    blake2b(&mut k, &km);
    let mut sas_in = b"sas".to_vec();
    sas_in.extend_from_slice(&t);
    let mut sas = [0u8; 8];
    blake2b(&mut sas, &sas_in);
    let code = u64::from_be_bytes(sas) % 1_000_000;

    let trusted_path = dir.join("trusted");
    let trusted = std::fs::read_to_string(&trusted_path).unwrap_or_default();
    let known = trusted.lines().any(|l| l.starts_with(&hex(&h_static)));
    println!("handshake with '{host_name}' (key {}…) in {} ms, code {:03} {:03}, {}",
        &hex(&h_static)[..16], t0.elapsed().as_millis(), code / 1000, code % 1000, if known { "already paired" } else { "new host" });
    let accept = known || args.yes || {
        if std::io::stdin().is_terminal() {
            print!("does the host show {:03} {:03}? [y/N] ", code / 1000, code % 1000);
            std::io::stdout().flush()?;
            let mut l = String::new();
            std::io::stdin().read_line(&mut l)?;
            l.trim().eq_ignore_ascii_case("y")
        } else {
            false
        }
    };
    let c2h = Cipher { key: k[..32].try_into()?, n: 0 };
    let h2c = Cipher { key: k[32..].try_into()?, n: 0 };
    let mut udp_in = b"ipd-udp/1".to_vec();
    udp_in.extend_from_slice(&h2c.key);
    let mut udp_key = [0u8; 32];
    blake2b(&mut udp_key, &udp_in);
    // SEC_CONFIRM, both ways
    let link = Arc::new(Link { w: Mutex::new((s.try_clone()?, Some(c2h))) });
    let mut reader = Reader { r: s, rc: Some(h2c) };
    link.send(0x12, &[accept as u8])?;
    let (ty, p) = reader.recv()?;
    if ty != 0x92 {
        bail!("expected SEC_CONFIRM, got {ty:#x}");
    }
    if p.first() != Some(&1) {
        bail!("the host declined pairing");
    }
    if !accept {
        bail!("pairing declined here");
    }
    if !known {
        let mut f = std::fs::OpenOptions::new().create(true).append(true).open(&trusted_path)?;
        writeln!(f, "{} {}", hex(&h_static), host_name)?;
    }
    println!("secure channel up after {} ms", t0.elapsed().as_millis());
    Ok((link, reader, udp_key, host_name))
}

#[derive(Default)]
struct Counters {
    frames: u64,
    keyframes: u64,
    bytes: u64,
    audio_bytes: u64,
    udp_frames: u64,
    udp_dropped: u64,
    configs: u64,
}

fn annexb(out: &mut Vec<u8>, avcc: &[u8]) {
    let mut i = 0;
    while i + 4 <= avcc.len() {
        let n = u32::from_be_bytes(avcc[i..i + 4].try_into().unwrap()) as usize;
        i += 4;
        if i + n > avcc.len() {
            break;
        }
        out.extend_from_slice(&[0, 0, 0, 1]);
        out.extend_from_slice(&avcc[i..i + n]);
        i += n;
    }
}

struct Video {
    file: Option<std::fs::File>,
    sps_pps: Vec<u8>,
    last_shown: u32,
}

impl Video {
    fn frame(&mut self, c: &mut Counters, link: &Link, id: u32, key: bool, avcc: &[u8]) -> Result<()> {
        c.frames += 1;
        c.bytes += avcc.len() as u64;
        if key {
            c.keyframes += 1;
        }
        if let Some(f) = &mut self.file {
            let mut b = Vec::new();
            if key {
                b.extend_from_slice(&self.sps_pps);
            }
            annexb(&mut b, avcc);
            f.write_all(&b)?;
        }
        self.last_shown = id;
        link.send(0x02, &id.to_be_bytes())
    }
    fn config(&mut self, sps: &[u8], pps: &[u8]) {
        self.sps_pps.clear();
        for x in [sps, pps] {
            self.sps_pps.extend_from_slice(&[0, 0, 0, 1]);
            self.sps_pps.extend_from_slice(x);
        }
    }
}

fn main() -> Result<()> {
    let args = Args::parse();
    let stream = match (&args.connect, args.listen) {
        (Some(a), _) => TcpStream::connect(a).with_context(|| format!("cannot connect to {a}"))?,
        (None, Some(p)) => {
            let l = TcpListener::bind(("0.0.0.0", p))?;
            println!("waiting for a host on port {p}…");
            l.accept()?.0
        }
        _ => bail!("give --connect HOST:PORT or --listen PORT"),
    };
    stream.set_nodelay(true)?;
    let (link, mut reader, udp_key, host) = handshake(stream, &args)?;
    let t0 = Instant::now();

    let (w, h) = args.screen.split_once('x').map(|(a, b)| (a.parse::<u16>().unwrap_or(2048), b.parse::<u16>().unwrap_or(1536))).unwrap_or((2048, 1536));
    let mut hello = 2u16.to_be_bytes().to_vec();
    hello.extend_from_slice(&w.to_be_bytes());
    hello.extend_from_slice(&h.to_be_bytes());
    hello.push(60);
    hello.push(0); // English stats
    hello.push(args.audio as u8);
    link.send(0x01, &hello)?;

    let udp = if args.udp {
        let u = UdpSocket::bind("0.0.0.0:0")?;
        u.set_read_timeout(Some(Duration::from_millis(100)))?;
        link.send(0x15, &u.local_addr()?.port().to_be_bytes())?;
        Some(u)
    } else {
        None
    };

    let counters = Arc::new(Mutex::new(Counters::default()));
    let video = Arc::new(Mutex::new(Video { file: args.out.as_ref().map(std::fs::File::create).transpose()?, sps_pps: Vec::new(), last_shown: 0 }));
    let stop = Arc::new(AtomicBool::new(false));
    let first_frame_ms = Arc::new(AtomicU64::new(0));
    let stats_lines: Arc<Mutex<Vec<String>>> = Default::default();

    // TCP reader
    let tcp_thread = {
        let (link, counters, video, stop, first, stats_lines) = (link.clone(), counters.clone(), video.clone(), stop.clone(), first_frame_ms.clone(), stats_lines.clone());
        std::thread::spawn(move || -> Result<()> {
            reader.r.set_read_timeout(Some(Duration::from_millis(500)))?;
            while !stop.load(Ordering::SeqCst) {
                let (ty, p) = match reader.recv() {
                    Ok(m) => m,
                    Err(e) => {
                        if let Some(io) = e.downcast_ref::<std::io::Error>() {
                            if matches!(io.kind(), std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut) {
                                continue;
                            }
                        }
                        return Err(e);
                    }
                };
                match ty {
                    0x81 => {
                        let n1 = u16::from_be_bytes([p[4], p[5]]) as usize;
                        let sps = &p[6..6 + n1];
                        let n2 = u16::from_be_bytes([p[6 + n1], p[7 + n1]]) as usize;
                        let pps = &p[8 + n1..8 + n1 + n2];
                        println!("CONFIG {}x{} sps {} B (profile {:#04x} level {}), pps {} B",
                            u16::from_be_bytes([p[0], p[1]]), u16::from_be_bytes([p[2], p[3]]), sps.len(), sps.get(1).copied().unwrap_or(0), sps.get(3).copied().unwrap_or(0), pps.len());
                        video.lock().unwrap().config(sps, pps);
                        counters.lock().unwrap().configs += 1;
                    }
                    0x82 => {
                        let id = u32::from_be_bytes(p[..4].try_into()?);
                        if first.load(Ordering::SeqCst) == 0 {
                            first.store(t0.elapsed().as_millis() as u64 + 1, Ordering::SeqCst);
                        }
                        let mut c = counters.lock().unwrap();
                        video.lock().unwrap().frame(&mut c, &link, id, p[4] & 1 != 0, &p[5..])?;
                    }
                    0x83 => link.send(0x03, &p)?,
                    0x84 => {
                        let s = String::from_utf8_lossy(&p).into_owned();
                        println!("STATS {s}");
                        stats_lines.lock().unwrap().push(s);
                    }
                    0x85 => println!("AUDIO_CONFIG {} Hz, {} ch", u32::from_be_bytes(p[..4].try_into()?), p[4]),
                    0x86 => counters.lock().unwrap().audio_bytes += p.len() as u64,
                    0x87 => println!("AUDIO_STATE {}", if p.first() == Some(&1) { "iPad" } else { "computer" }),
                    0x88 => bail!("host busy: {}", String::from_utf8_lossy(&p)),
                    0x89 => println!("UDP_READY"),
                    other => println!("message {other:#x} ({} B)", p.len()),
                }
            }
            Ok(())
        })
    };

    // UDP receiver: reassembles frames (parity is not used; a missing chunk is NACKed once)
    let udp_thread = udp.map(|u| {
        let (link, counters, video, stop, first) = (link.clone(), counters.clone(), video.clone(), stop.clone(), first_frame_ms.clone());
        std::thread::spawn(move || -> Result<()> {
            let mut parts: HashMap<u32, (Instant, u8, usize, Vec<Option<Vec<u8>>>, bool)> = HashMap::new();
            let mut buf = vec![0u8; 2048];
            let mut done: u32 = 0;
            while !stop.load(Ordering::SeqCst) {
                let n = match u.recv(&mut buf) {
                    Ok(n) => n,
                    Err(_) => continue,
                };
                if n < 8 + 16 + 1 {
                    continue;
                }
                let seq = u64::from_be_bytes(buf[..8].try_into()?);
                let mut nonce = [0u8; 24];
                nonce[..8].copy_from_slice(&seq.to_le_bytes());
                nonce[8] = 0x75;
                let len = n - 8 - 16;
                let mut body = buf[8..8 + len].to_vec();
                let mac: [u8; 16] = buf[8 + len..n].try_into()?;
                if unsafe { crypto_aead_unlock(body.as_mut_ptr(), mac.as_ptr(), udp_key.as_ptr(), nonce.as_ptr(), std::ptr::null(), 0, body.as_ptr(), len) } != 0 {
                    println!("UDP datagram failed authentication");
                    continue;
                }
                match body[0] {
                    1 => {
                        let id = u32::from_be_bytes(body[1..5].try_into()?);
                        let idx = u16::from_be_bytes([body[5], body[6]]) as usize;
                        let count = u16::from_be_bytes([body[7], body[8]]) as usize;
                        let flags = body[9];
                        let total = u32::from_be_bytes(body[10..14].try_into()?) as usize;
                        if id <= done && done != 0 {
                            continue;
                        }
                        let e = parts.entry(id).or_insert_with(|| (Instant::now(), flags, total, vec![None; count], false));
                        if idx < e.3.len() {
                            e.3[idx] = Some(body[14..].to_vec());
                        }
                        if e.3.iter().all(|x| x.is_some()) {
                            let (_, flags, total, chunks, _) = parts.remove(&id).unwrap();
                            let mut data: Vec<u8> = chunks.into_iter().flatten().flatten().collect();
                            data.truncate(total);
                            let mut off = 0;
                            let mut v = video.lock().unwrap();
                            if flags & 2 != 0 {
                                let n1 = u16::from_be_bytes([data[0], data[1]]) as usize;
                                let sps = data[2..2 + n1].to_vec();
                                let n2 = u16::from_be_bytes([data[2 + n1], data[3 + n1]]) as usize;
                                let pps = data[4 + n1..4 + n1 + n2].to_vec();
                                v.config(&sps, &pps);
                                off = 4 + n1 + n2;
                            }
                            if first.load(Ordering::SeqCst) == 0 {
                                first.store(t0.elapsed().as_millis() as u64 + 1, Ordering::SeqCst);
                            }
                            let mut c = counters.lock().unwrap();
                            c.udp_frames += 1;
                            v.frame(&mut c, &link, id, flags & 1 != 0, &data[off..])?;
                            done = done.max(id);
                        }
                    }
                    3 => counters.lock().unwrap().audio_bytes += (body.len() - 5) as u64,
                    4 => println!("UDP probe received"),
                    _ => {}
                }
                // NACK chunks of frames older than 30 ms once; drop after 150 ms
                let now = Instant::now();
                let mut dropped = 0;
                parts.retain(|id, (t, _, _, chunks, nacked)| {
                    let age = now.duration_since(*t);
                    if age > Duration::from_millis(150) {
                        dropped += 1;
                        return false;
                    }
                    if age > Duration::from_millis(30) && !*nacked {
                        *nacked = true;
                        let missing: Vec<u16> = chunks.iter().enumerate().filter(|(_, c)| c.is_none()).map(|(i, _)| i as u16).collect();
                        let mut p = id.to_be_bytes().to_vec();
                        p.extend_from_slice(&(missing.len() as u16).to_be_bytes());
                        for m in missing {
                            p.extend_from_slice(&m.to_be_bytes());
                        }
                        let _ = link.send(0x17, &p);
                    }
                    true
                });
                if dropped > 0 {
                    counters.lock().unwrap().udp_dropped += dropped;
                    let _ = link.send(0x04, &[]);
                }
            }
            Ok(())
        })
    });

    // input / text, from this thread
    let end = Instant::now() + Duration::from_secs(args.seconds);
    let mut typed = false;
    let mut k = 0u32;
    while Instant::now() < end && !tcp_thread.is_finished() {
        std::thread::sleep(Duration::from_millis(16));
        if first_frame_ms.load(Ordering::SeqCst) == 0 {
            continue;
        }
        if args.input {
            k += 1;
            let a = k as f64 / 60.0 * std::f64::consts::TAU / 3.0;
            let (x, y) = (0.5 + 0.3 * a.cos(), 0.5 + 0.3 * a.sin());
            let mut p = vec![0u8, 0u8];
            p.extend_from_slice(&((x * 65535.0) as u16).to_be_bytes());
            p.extend_from_slice(&((y * 65535.0) as u16).to_be_bytes());
            link.send(0x05, &p)?;
        }
        if let (Some(t), false) = (&args.type_text, typed) {
            if t0.elapsed() > Duration::from_secs(2) {
                link.send(0x08, t.as_bytes())?;
                typed = true;
            }
        }
    }
    stop.store(true, Ordering::SeqCst);
    let tcp_res = tcp_thread.join().unwrap();
    if let Some(t) = udp_thread {
        t.join().unwrap()?;
    }
    let c = counters.lock().unwrap();
    let secs = t0.elapsed().as_secs_f64();
    println!(
        "--- '{host}': first frame after {} ms; {} frames ({} keyframes, {} via UDP, {} UDP frames dropped) in {:.1} s = {:.1} fps, {:.2} Mbit/s; {} configs; audio {} kB",
        first_frame_ms.load(Ordering::SeqCst).saturating_sub(1), c.frames, c.keyframes, c.udp_frames, c.udp_dropped, secs, c.frames as f64 / secs,
        c.bytes as f64 * 8.0 / secs / 1e6, c.configs, c.audio_bytes / 1000
    );
    if let Err(e) = tcp_res {
        println!("link: {e:#}");
    }
    if c.frames == 0 {
        bail!("no video received");
    }
    Ok(())
}

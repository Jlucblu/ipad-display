//! Video and audio over UDP for network sessions — see "UDP media" in PROTOCOL.md.
use crate::secure::seal_datagram;
use std::collections::VecDeque;
use std::io;
use std::borrow::Cow;
use std::net::{SocketAddr, UdpSocket};

pub const CHUNK: usize = 1200;
const GROUP: usize = 10;
/// Recent frames kept for NACKs (~0.5 s at 60 fps).
const CACHE_FRAMES: usize = 32;

const KIND_VIDEO: u8 = 1;
const KIND_PARITY: u8 = 2;
const KIND_AUDIO: u8 = 3;
const KIND_PROBE: u8 = 4;

pub struct UdpTx {
    /// tells this socket apart from the one before it (the input thread follows the current one)
    pub id: u64,
    sock: UdpSocket,
    key: [u8; 32],
    /// next datagram seq: also the nonce, so it goes on across the sockets of a session (one key)
    seq: u64,
    audio_seq: u32,
    /// frame_id → plaintext bodies of its video chunks, for resends
    cache: VecDeque<(u32, Vec<Vec<u8>>)>,
    /// counters for the bitrate controller, reset by take_counts()
    sent_chunks: u32,
    resent_chunks: u32,
}

impl UdpTx {
    /// `first_seq`: where the session's previous socket left off (0 for the first), so no seq — the
    /// nonce — is used twice with the session's key.
    pub fn new(peer: SocketAddr, key: [u8; 32], first_seq: u64) -> io::Result<Self> {
        let bind: SocketAddr = if peer.is_ipv4() { "0.0.0.0:0".parse().unwrap() } else { "[::]:0".parse().unwrap() };
        let sock = UdpSocket::bind(bind)?;
        sock.connect(peer)?;
        static NEXT: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(1);
        let id = NEXT.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        Ok(UdpTx { id, sock, key, seq: first_seq, audio_seq: 0, cache: VecDeque::new(), sent_chunks: 0, resent_chunks: 0 })
    }

    /// The seq the next socket of this session starts from.
    pub fn next_seq(&self) -> u64 {
        self.seq
    }

    fn send_body(&mut self, body: &[u8]) -> io::Result<()> {
        send_sealed(&self.sock, &self.key, &mut self.seq, body)
    }

    /// A second handle on the socket, for paced sending outside the lock.
    pub fn socket(&self) -> io::Result<UdpSocket> {
        self.sock.try_clone()
    }

    fn seal(&mut self, body: &[u8]) -> Vec<u8> {
        seal_next(&self.key, &mut self.seq, body)
    }

    /// Splits a frame into sealed datagrams: chunks plus one parity per group of chunks. The caller
    /// sends them (paced) without holding the lock, so audio is not held up behind a keyframe.
    /// `recovery`: the frame refers only to a long-term reference the client showed (flags bit 2).
    pub fn prepare_frame(&mut self, frame_id: u32, keyframe: bool, recovery: bool, config: Option<(&[u8], &[u8])>, data: &[u8]) -> Vec<Vec<u8>> {
        // only a keyframe with its SPS/PPS needs a buffer of its own
        let payload: Cow<[u8]> = match config {
            Some((sps, pps)) => {
                let mut p = Vec::with_capacity(4 + sps.len() + pps.len() + data.len());
                p.extend_from_slice(&(sps.len() as u16).to_be_bytes());
                p.extend_from_slice(sps);
                p.extend_from_slice(&(pps.len() as u16).to_be_bytes());
                p.extend_from_slice(pps);
                p.extend_from_slice(data);
                Cow::Owned(p)
            }
            None => Cow::Borrowed(data),
        };
        let flags = keyframe as u8 | (config.is_some() as u8) << 1 | (recovery as u8) << 2;
        let count = payload.len().div_ceil(CHUNK).max(1);
        let mut bodies = Vec::with_capacity(count);
        for (i, piece) in payload.chunks(CHUNK).enumerate() {
            let mut b = Vec::with_capacity(14 + piece.len());
            b.push(KIND_VIDEO);
            b.extend_from_slice(&frame_id.to_be_bytes());
            b.extend_from_slice(&(i as u16).to_be_bytes());
            b.extend_from_slice(&(count as u16).to_be_bytes());
            b.push(flags);
            b.extend_from_slice(&(payload.len() as u32).to_be_bytes());
            b.extend_from_slice(piece);
            bodies.push(b);
        }
        let mut out = Vec::with_capacity(count + count / GROUP + 1);
        for (g, group) in payload.chunks(CHUNK * GROUP).enumerate() {
            for body in &bodies[g * GROUP..g * GROUP + group.len().div_ceil(CHUNK)] {
                let dg = self.seal(body);
                out.push(dg);
            }
            // every group, also of one chunk (then a copy: on a still screen most frames are one chunk)
            let n = group.len().div_ceil(CHUNK);
            let mut parity = vec![0u8; CHUNK.min(group.len())];
            for piece in group.chunks(CHUNK) {
                for (p, x) in parity.iter_mut().zip(piece) {
                    *p ^= x;
                }
            }
            // same header as a chunk (index = first chunk of the group), then the group size
            let mut b = Vec::with_capacity(16 + parity.len());
            b.push(KIND_PARITY);
            b.extend_from_slice(&frame_id.to_be_bytes());
            b.extend_from_slice(&((g * GROUP) as u16).to_be_bytes());
            b.extend_from_slice(&(count as u16).to_be_bytes());
            b.push(flags);
            b.extend_from_slice(&(payload.len() as u32).to_be_bytes());
            b.extend_from_slice(&(n as u16).to_be_bytes());
            b.extend_from_slice(&parity);
            let dg = self.seal(&b);
            out.push(dg);
        }
        self.sent_chunks += count as u32;
        self.cache.push_back((frame_id, bodies));
        while self.cache.len() > CACHE_FRAMES {
            self.cache.pop_front();
        }
        out
    }

    /// Resends the chunks a NACK asked for, if the frame is still cached; no indices: the whole frame
    /// (the client got no datagram of it).
    pub fn resend(&mut self, frame_id: u32, indices: &[u16]) -> io::Result<()> {
        let Some((_, bodies)) = self.cache.iter().find(|(id, _)| *id == frame_id) else { return Ok(()) };
        let mut send = |b: &Vec<u8>| {
            self.resent_chunks += 1;
            send_sealed(&self.sock, &self.key, &mut self.seq, b)
        };
        if indices.is_empty() {
            bodies.iter().try_for_each(&mut send)
        } else {
            indices.iter().filter_map(|&i| bodies.get(i as usize)).try_for_each(&mut send)
        }
    }

    /// An empty datagram that tells the client UDP gets through.
    pub fn send_probe(&mut self) -> io::Result<()> {
        self.send_body(&[KIND_PROBE])
    }

    pub fn send_audio(&mut self, pcm: &[u8]) -> io::Result<()> {
        let mut b = Vec::with_capacity(5 + pcm.len());
        b.push(KIND_AUDIO);
        b.extend_from_slice(&self.audio_seq.to_be_bytes());
        b.extend_from_slice(pcm);
        self.audio_seq = self.audio_seq.wrapping_add(1);
        self.send_body(&b)
    }

    /// (chunks sent, chunks resent) since the last call.
    pub fn take_counts(&mut self) -> (u32, u32) {
        let c = (self.sent_chunks, self.resent_chunks);
        self.sent_chunks = 0;
        self.resent_chunks = 0;
        c
    }
}

fn seal_next(key: &[u8; 32], seq: &mut u64, body: &[u8]) -> Vec<u8> {
    let dg = seal_datagram(key, *seq, body);
    *seq += 1;
    dg
}

fn send_sealed(sock: &UdpSocket, key: &[u8; 32], seq: &mut u64, body: &[u8]) -> io::Result<()> {
    keep_going(sock.send(&seal_next(key, seq, body)))
}

/// A send that failed for the network's sake is a lost datagram, not a dead session: a full buffer, a
/// refused port, or the iPad's Wi-Fi gone for a moment (no route). Whether the session is over is for
/// TCP and the pings to say.
fn keep_going(r: io::Result<usize>) -> io::Result<()> {
    use io::ErrorKind::*;
    match r {
        Ok(_) => Ok(()),
        Err(e) if matches!(e.kind(), WouldBlock | ConnectionRefused | HostUnreachable | NetworkUnreachable | NetworkDown | AddrNotAvailable) => Ok(()),
        Err(e) if e.raw_os_error() == Some(ENOBUFS) || e.raw_os_error() == Some(EHOSTDOWN) => Ok(()),
        Err(e) => Err(e),
    }
}

#[cfg(target_os = "macos")]
const ENOBUFS: i32 = 55;
#[cfg(target_os = "macos")]
const EHOSTDOWN: i32 = 64;
#[cfg(not(target_os = "macos"))]
const ENOBUFS: i32 = 105;
#[cfg(not(target_os = "macos"))]
const EHOSTDOWN: i32 = 112;

/// Sends a frame's datagrams. Small frames go at once; large ones (keyframes, full-screen changes) in
/// bursts of 8 at `pace_kbps`, so the iPad's Wi-Fi queue is not flooded by a hundred packets at once.
pub fn send_paced(sock: &UdpSocket, dgs: &[Vec<u8>], pace_kbps: u32) -> io::Result<()> {
    const BURST: usize = 8;
    const UNPACED: usize = 16;
    let start = std::time::Instant::now();
    let mut sent_bytes = 0usize;
    for (i, dg) in dgs.iter().enumerate() {
        keep_going(sock.send(dg))?;
        sent_bytes += dg.len();
        if dgs.len() > UNPACED && (i + 1) % BURST == 0 {
            let due = std::time::Duration::from_secs_f64(sent_bytes as f64 * 8.0 / (pace_kbps.max(1000) as f64 * 1000.0));
            if let Some(wait) = due.checked_sub(start.elapsed()) {
                std::thread::sleep(wait);
            }
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn frame_flags_in_the_chunk_header() {
        let key = [3u8; 32];
        let mut u = UdpTx::new("127.0.0.1:9".parse().unwrap(), key, 0).unwrap();
        let flags = |dgs: Vec<Vec<u8>>| crate::secure::open_datagram(&key, &dgs[0]).unwrap().1[9];
        assert_eq!(flags(u.prepare_frame(1, true, false, Some((b"s", b"p")), b"frame")), 3);
        assert_eq!(flags(u.prepare_frame(2, false, false, None, b"frame")), 0);
        assert_eq!(flags(u.prepare_frame(3, false, true, None, b"frame")), 4); // recovery
    }

    fn open(key: &[u8; 32], dg: &[u8]) -> Vec<u8> {
        crate::secure::open_datagram(key, dg).unwrap().1.to_vec()
    }

    #[test]
    fn every_group_has_a_parity_even_of_one_chunk() {
        let key = [5u8; 32];
        let mut u = UdpTx::new("127.0.0.1:9".parse().unwrap(), key, 0).unwrap();
        // a still screen: a frame of one chunk gets a copy of it as its parity
        let dgs = u.prepare_frame(1, false, false, None, &[7u8; 700]);
        assert_eq!(dgs.len(), 2);
        let (c, p) = (open(&key, &dgs[0]), open(&key, &dgs[1]));
        assert_eq!((c[0], p[0]), (KIND_VIDEO, KIND_PARITY));
        assert_eq!(&p[1..14], &c[1..14]); // the chunk header
        assert_eq!(u16::from_be_bytes([p[14], p[15]]), 1);
        assert_eq!(&p[16..], &c[14..]);
        // 11 chunks: groups of 10 and 1, each with its parity
        let dgs = u.prepare_frame(2, false, false, None, &vec![1u8; 11 * CHUNK - 300]);
        let kinds: Vec<u8> = dgs.iter().map(|d| open(&key, d)[0]).collect();
        assert_eq!(kinds.iter().filter(|&&k| k == KIND_PARITY).count(), 2);
        assert_eq!(kinds.len(), 13);
    }

    #[test]
    fn a_nack_listing_no_chunks_resends_the_whole_frame() {
        let key = [6u8; 32];
        let rx = UdpSocket::bind("127.0.0.1:0").unwrap();
        rx.set_read_timeout(Some(std::time::Duration::from_millis(200))).unwrap();
        let mut u = UdpTx::new(rx.local_addr().unwrap(), key, 0).unwrap();
        u.prepare_frame(9, false, false, None, &vec![3u8; 3 * CHUNK - 10]); // 3 chunks, not sent
        u.resend(9, &[]).unwrap();
        let mut got = Vec::new();
        let mut buf = [0u8; 2048];
        while let Ok(n) = rx.recv(&mut buf) {
            let b = open(&key, &buf[..n]);
            got.push((b[0], u16::from_be_bytes([b[5], b[6]])));
        }
        assert_eq!(got, vec![(KIND_VIDEO, 0), (KIND_VIDEO, 1), (KIND_VIDEO, 2)]);
        assert_eq!(u.take_counts().1, 3);
        u.resend(77, &[]).unwrap(); // not cached: nothing
    }

    /// a session's next socket goes on with the seq (the nonce) where the last one stopped
    #[test]
    fn seq_goes_on_across_sockets() {
        let key = [8u8; 32];
        let mut u = UdpTx::new("127.0.0.1:9".parse().unwrap(), key, 0).unwrap();
        let dgs = u.prepare_frame(1, false, false, None, &[1u8; 100]);
        assert_eq!(dgs.len(), 2);
        assert_eq!(u.next_seq(), 2);
        let mut v = UdpTx::new("127.0.0.1:9".parse().unwrap(), key, u.next_seq()).unwrap();
        let dgs = v.prepare_frame(2, false, false, None, &[1u8; 100]);
        assert_eq!(crate::secure::open_datagram(&key, &dgs[0]).unwrap().0, 2);
    }

    #[test]
    fn network_errors_lose_a_datagram_not_the_session() {
        use io::ErrorKind::*;
        for k in [WouldBlock, ConnectionRefused, HostUnreachable, NetworkUnreachable, NetworkDown, AddrNotAvailable] {
            assert!(keep_going(Err(io::Error::from(k))).is_ok(), "{k:?}");
        }
        assert!(keep_going(Err(io::Error::from_raw_os_error(ENOBUFS))).is_ok());
        assert!(keep_going(Err(io::Error::from(PermissionDenied))).is_err());
    }

    #[test]
    fn a_nack_resends_the_chunks_it_lists() {
        let key = [9u8; 32];
        let rx = UdpSocket::bind("127.0.0.1:0").unwrap();
        rx.set_read_timeout(Some(std::time::Duration::from_millis(200))).unwrap();
        let mut u = UdpTx::new(rx.local_addr().unwrap(), key, 0).unwrap();
        u.prepare_frame(4, false, false, None, &vec![3u8; 3 * CHUNK - 10]);
        u.resend(4, &[2, 0, 9]).unwrap(); // 9: no such chunk
        let mut got = Vec::new();
        let mut buf = [0u8; 2048];
        while let Ok(n) = rx.recv(&mut buf) {
            let b = open(&key, &buf[..n]);
            got.push(u16::from_be_bytes([b[5], b[6]]));
        }
        assert_eq!(got, vec![2, 0]);
        assert_eq!(u.take_counts().1, 2);
    }

    #[test]
    fn large_frames_are_paced_small_ones_are_not() {
        let rx = UdpSocket::bind("127.0.0.1:0").unwrap();
        let tx = UdpSocket::bind("127.0.0.1:0").unwrap();
        tx.connect(rx.local_addr().unwrap()).unwrap();
        let big: Vec<Vec<u8>> = (0..100).map(|_| vec![0u8; 1240]).collect();
        let t = std::time::Instant::now();
        send_paced(&tx, &big, 40_000).unwrap();
        let ms = t.elapsed().as_secs_f64() * 1000.0;
        // 124 kB at 40 Mbit/s ≈ 25 ms (the last burst is not waited for)
        assert!((18.0..45.0).contains(&ms), "100 datagrams took {ms:.1} ms");
        let small: Vec<Vec<u8>> = (0..10).map(|_| vec![0u8; 1240]).collect();
        let t = std::time::Instant::now();
        send_paced(&tx, &small, 40_000).unwrap();
        assert!(t.elapsed().as_millis() < 5);
    }
}

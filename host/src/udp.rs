//! Video and audio over UDP for network sessions — see "UDP media" in PROTOCOL.md.
use crate::secure::seal_datagram;
use std::collections::VecDeque;
use std::io;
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
    sock: UdpSocket,
    key: [u8; 32],
    seq: u64,
    audio_seq: u32,
    /// frame_id → plaintext bodies of its video chunks, for resends
    cache: VecDeque<(u32, Vec<Vec<u8>>)>,
    /// counters for the bitrate controller, reset by take_counts()
    sent_chunks: u32,
    resent_chunks: u32,
}

impl UdpTx {
    pub fn new(peer: SocketAddr, key: [u8; 32]) -> io::Result<Self> {
        let bind: SocketAddr = if peer.is_ipv4() { "0.0.0.0:0".parse().unwrap() } else { "[::]:0".parse().unwrap() };
        let sock = UdpSocket::bind(bind)?;
        sock.connect(peer)?;
        Ok(UdpTx { sock, key, seq: 0, audio_seq: 0, cache: VecDeque::new(), sent_chunks: 0, resent_chunks: 0 })
    }

    fn send_body(&mut self, body: &[u8]) -> io::Result<()> {
        let dg = seal_datagram(&self.key, self.seq, body);
        self.seq += 1;
        match self.sock.send(&dg) {
            Ok(_) => Ok(()),
            // a full socket buffer or a refused port is a lost datagram, not a dead session
            Err(e) if matches!(e.kind(), io::ErrorKind::WouldBlock | io::ErrorKind::ConnectionRefused) => Ok(()),
            Err(e) if e.raw_os_error() == Some(55) => Ok(()), // ENOBUFS on macOS
            Err(e) => Err(e),
        }
    }

    /// Splits a frame into chunks plus one parity datagram per group of chunks.
    pub fn send_frame(&mut self, frame_id: u32, keyframe: bool, config: Option<(&[u8], &[u8])>, data: &[u8]) -> io::Result<()> {
        let mut payload = Vec::with_capacity(data.len() + 64);
        if let Some((sps, pps)) = config {
            payload.extend_from_slice(&(sps.len() as u16).to_be_bytes());
            payload.extend_from_slice(sps);
            payload.extend_from_slice(&(pps.len() as u16).to_be_bytes());
            payload.extend_from_slice(pps);
        }
        payload.extend_from_slice(data);
        let flags = keyframe as u8 | (config.is_some() as u8) << 1;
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
        for (g, group) in payload.chunks(CHUNK * GROUP).enumerate() {
            for b in &bodies[g * GROUP..(g * GROUP + group.len().div_ceil(CHUNK))] {
                self.send_body(b)?;
            }
            let n = group.len().div_ceil(CHUNK);
            if n > 1 {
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
                self.send_body(&b)?;
            }
        }
        self.sent_chunks += count as u32;
        self.cache.push_back((frame_id, bodies));
        while self.cache.len() > CACHE_FRAMES {
            self.cache.pop_front();
        }
        Ok(())
    }

    /// Resends the chunks a NACK asked for, if the frame is still cached.
    pub fn resend(&mut self, frame_id: u32, indices: &[u16]) -> io::Result<()> {
        let Some(pos) = self.cache.iter().position(|(id, _)| *id == frame_id) else { return Ok(()) };
        let bodies: Vec<Vec<u8>> = indices
            .iter()
            .filter_map(|&i| self.cache[pos].1.get(i as usize).cloned())
            .collect();
        self.resent_chunks += bodies.len() as u32;
        for b in bodies {
            self.send_body(&b)?;
        }
        Ok(())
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

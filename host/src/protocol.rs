use anyhow::{bail, Result};
use std::io::{self, Read, Write};

pub const VERSION: u16 = 2;
pub const DEFAULT_PORT: u16 = 47800;
const MAX_MSG: usize = 32 << 20;

pub mod c2h {
    pub const HELLO: u8 = 0x01;
    pub const FRAME_SHOWN: u8 = 0x02;
    pub const PONG: u8 = 0x03;
    pub const KEYFRAME_REQ: u8 = 0x04;
    pub const POINTER: u8 = 0x05;
    pub const SCROLL: u8 = 0x06;
    pub const AUDIO_MODE: u8 = 0x07;
    pub const KEY_TEXT: u8 = 0x08;
    pub const KEY: u8 = 0x09;
    pub const SEC_HELLO: u8 = 0x10;
    pub const SEC_NONCE: u8 = 0x11;
    pub const SEC_CONFIRM: u8 = 0x12;
    pub const IDENTITY: u8 = 0x13;
    pub const BUSY: u8 = 0x14;
    pub const UDP: u8 = 0x15;
    pub const UDP_OFF: u8 = 0x16;
    pub const NACK: u8 = 0x17;
    pub const LOG: u8 = 0x18;
    pub const WAKE: u8 = 0x19;
    pub const LEAVING: u8 = 0x1A;
}

pub mod h2c {
    pub const CONFIG: u8 = 0x81;
    pub const FRAME: u8 = 0x82;
    pub const PING: u8 = 0x83;
    pub const STATS: u8 = 0x84;
    pub const AUDIO_CONFIG: u8 = 0x85;
    pub const AUDIO: u8 = 0x86;
    pub const AUDIO_STATE: u8 = 0x87;
    pub const SEC_HELLO: u8 = 0x90;
    pub const SEC_NONCE: u8 = 0x91;
    pub const SEC_CONFIRM: u8 = 0x92;
    pub const IDENTITY: u8 = 0x93;
    pub const BUSY: u8 = 0x88;
    pub const UDP_READY: u8 = 0x89;
    pub const SLEEP: u8 = 0x8A;
    pub const INPUT_UDP: u8 = 0x8B;
}

/// Writes a message with a single write to avoid small packets.
pub fn write_msg(w: &mut dyn Write, ty: u8, parts: &[&[u8]]) -> io::Result<()> {
    let len = 1 + parts.iter().map(|p| p.len()).sum::<usize>();
    let mut buf = Vec::with_capacity(4 + len);
    buf.extend_from_slice(&(len as u32).to_be_bytes());
    buf.push(ty);
    for p in parts {
        buf.extend_from_slice(p);
    }
    w.write_all(&buf)
}

/// Reads one length-prefixed frame body (type + payload, or the encrypted form of it).
pub fn read_frame(r: &mut dyn Read) -> Result<Vec<u8>> {
    let mut hdr = [0u8; 4];
    r.read_exact(&mut hdr)?;
    let len = u32::from_be_bytes(hdr) as usize;
    if len == 0 || len > MAX_MSG {
        bail!("invalid message length {len}");
    }
    let mut body = vec![0u8; len];
    r.read_exact(&mut body)?;
    Ok(body)
}

/// Owns the frame so the payload can stay in place after the type byte.
pub struct Payload(Vec<u8>);

impl Payload {
    pub fn split(body: Vec<u8>) -> (u8, Self) {
        (body[0], Self(body))
    }
}

impl std::ops::Deref for Payload {
    type Target = [u8];

    fn deref(&self) -> &[u8] {
        &self.0[1..]
    }
}

pub fn read_msg(r: &mut dyn Read) -> Result<(u8, Payload)> {
    Ok(Payload::split(read_frame(r)?))
}

pub struct Hello {
    pub version: u16,
    pub width: u16,
    pub height: u16,
    pub max_fps: u8,
    /// optional byte after max_fps: 1 — client UI is Russian (otherwise English)
    pub russian: bool,
    /// optional flags byte, bit 0: the client plays audio
    pub wants_audio: bool,
    /// flags bit 1: the client decodes Opus audio (otherwise PCM)
    pub opus: bool,
    /// flags bit 2: the client takes recovery frames (FRAME flags bit 2) after a loss
    pub recovery: bool,
    /// flags bit 3: the client prefers low latency to sharpness (a smaller stream decodes faster)
    pub low_latency: bool,
}

impl Hello {
    pub fn parse(p: &[u8]) -> Result<Self> {
        if p.len() < 7 {
            bail!("HELLO too short");
        }
        Ok(Hello {
            version: u16::from_be_bytes([p[0], p[1]]),
            width: u16::from_be_bytes([p[2], p[3]]),
            height: u16::from_be_bytes([p[4], p[5]]),
            max_fps: p[6],
            russian: p.get(7) == Some(&1),
            wants_audio: p.get(8).is_some_and(|f| f & 1 != 0),
            opus: p.get(8).is_some_and(|f| f & 2 != 0),
            recovery: p.get(8).is_some_and(|f| f & 4 != 0),
            low_latency: p.get(8).is_some_and(|f| f & 8 != 0),
        })
    }
}

/// Where system audio plays. Kept by the host across sessions, switched from the client.
#[derive(Clone, Copy, Debug, PartialEq, Eq, clap::ValueEnum)]
pub enum AudioMode {
    /// only the computer (audio is not streamed)
    Computer = 0,
    /// only the iPad (the computer is muted)
    Ipad = 1,
}

impl AudioMode {
    pub fn from_u8(v: u8) -> Self {
        match v {
            1 => AudioMode::Ipad,
            _ => AudioMode::Computer,
        }
    }
}

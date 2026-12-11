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
}

pub mod h2c {
    pub const CONFIG: u8 = 0x81;
    pub const FRAME: u8 = 0x82;
    pub const PING: u8 = 0x83;
    pub const STATS: u8 = 0x84;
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

pub fn read_msg(r: &mut dyn Read) -> Result<(u8, Vec<u8>)> {
    let mut hdr = [0u8; 5];
    r.read_exact(&mut hdr)?;
    let len = u32::from_be_bytes([hdr[0], hdr[1], hdr[2], hdr[3]]) as usize;
    if len == 0 || len > MAX_MSG {
        bail!("invalid message length {len}");
    }
    let mut payload = vec![0u8; len - 1];
    r.read_exact(&mut payload)?;
    Ok((hdr[4], payload))
}

pub struct Hello {
    pub version: u16,
    pub width: u16,
    pub height: u16,
    pub max_fps: u8,
    /// optional byte after max_fps: 1 — client UI is Russian (otherwise English)
    pub russian: bool,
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
        })
    }
}

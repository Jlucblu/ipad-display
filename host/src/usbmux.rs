//! usbmuxd client: tunnels TCP to a port on an iOS device over USB.
//! macOS/Linux use the unix socket /var/run/usbmuxd, Windows uses 127.0.0.1:27015 (Apple Mobile Device Service).
use crate::conn::Conn;
use anyhow::{anyhow, bail, Context, Result};
use plist::{Dictionary, Value};

pub struct Device {
    pub id: u64,
    pub serial: String,
    pub connection_type: String,
}

fn open_mux() -> Result<Box<dyn Conn>> {
    #[cfg(unix)]
    {
        let path = "/var/run/usbmuxd";
        let s = std::os::unix::net::UnixStream::connect(path).with_context(|| format!("cannot open {path} (is usbmuxd running?)"))?;
        Ok(Box::new(s))
    }
    #[cfg(windows)]
    {
        let s = std::net::TcpStream::connect("127.0.0.1:27015").context("Apple Mobile Device Service not found (install iTunes / Apple Devices)")?;
        Ok(Box::new(s))
    }
}

fn request(kind: &str) -> Dictionary {
    let mut d = Dictionary::new();
    d.insert("MessageType".into(), kind.into());
    d.insert("ClientVersionString".into(), "ipd-host".into());
    d.insert("ProgName".into(), "ipd-host".into());
    d.insert("kLibUSBMuxVersion".into(), Value::Integer(3u64.into()));
    d
}

fn send(c: &mut dyn Conn, tag: u32, d: Dictionary) -> Result<()> {
    let mut body = Vec::new();
    plist::to_writer_xml(&mut body, &Value::Dictionary(d))?;
    let mut buf = Vec::with_capacity(16 + body.len());
    buf.extend_from_slice(&((16 + body.len()) as u32).to_le_bytes());
    buf.extend_from_slice(&1u32.to_le_bytes()); // version: plist
    buf.extend_from_slice(&8u32.to_le_bytes()); // type: plist message
    buf.extend_from_slice(&tag.to_le_bytes());
    buf.extend_from_slice(&body);
    c.write_all(&buf)?;
    Ok(())
}

fn recv(c: &mut dyn Conn) -> Result<Dictionary> {
    let mut hdr = [0u8; 16];
    c.read_exact(&mut hdr)?;
    let len = u32::from_le_bytes([hdr[0], hdr[1], hdr[2], hdr[3]]) as usize;
    if !(16..=1 << 20).contains(&len) {
        bail!("usbmux: invalid length {len}");
    }
    let mut body = vec![0u8; len - 16];
    c.read_exact(&mut body)?;
    plist::from_bytes::<Value>(&body)?.into_dictionary().ok_or_else(|| anyhow!("usbmux: reply is not a dictionary"))
}

pub fn list_devices() -> Result<Vec<Device>> {
    let mut c = open_mux()?;
    send(&mut *c, 1, request("ListDevices"))?;
    let resp = recv(&mut *c)?;
    let list = resp.get("DeviceList").and_then(|v| v.as_array()).ok_or_else(|| anyhow!("usbmux: no DeviceList"))?;
    let mut out = Vec::new();
    for item in list {
        let Some(props) = item.as_dictionary().and_then(|d| d.get("Properties")).and_then(|v| v.as_dictionary()) else { continue };
        let id = props.get("DeviceID").and_then(|v| v.as_unsigned_integer()).unwrap_or(0);
        let serial = props.get("SerialNumber").and_then(|v| v.as_string()).unwrap_or("").to_string();
        let connection_type = props.get("ConnectionType").and_then(|v| v.as_string()).unwrap_or("").to_string();
        out.push(Device { id, serial, connection_type });
    }
    Ok(out)
}

pub fn connect_device(udid: Option<&str>, port: u16) -> Result<Box<dyn Conn>> {
    let devices = list_devices()?;
    let dev = devices
        .iter()
        .filter(|d| udid.map_or(true, |u| d.serial.eq_ignore_ascii_case(u)))
        .min_by_key(|d| d.connection_type != "USB")
        .ok_or_else(|| anyhow!("no device found over USB"))?;

    let mut c = open_mux()?;
    let mut req = request("Connect");
    req.insert("DeviceID".into(), Value::Integer(dev.id.into()));
    // usbmuxd expects the port in network byte order, stored as an integer
    req.insert("PortNumber".into(), Value::Integer((port.swap_bytes() as u64).into()));
    send(&mut *c, 2, req)?;
    let resp = recv(&mut *c)?;
    match resp.get("Number").and_then(|v| v.as_unsigned_integer()) {
        Some(0) => Ok(c),
        Some(3) => bail!("port {port} on the iPad is closed — the app is not running"),
        other => bail!("usbmux Connect: code {other:?}"),
    }
}

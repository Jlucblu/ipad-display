use std::io::{self, Read, Write};
use std::net::{Shutdown, TcpStream};
use std::time::Duration;

/// Bidirectional connection to the client (TCP or a usbmuxd socket).
pub trait Conn: Read + Write + Send {
    fn try_clone_conn(&self) -> io::Result<Box<dyn Conn>>;
    fn shutdown_conn(&self);
    fn set_read_timeout_conn(&self, d: Option<Duration>) -> io::Result<()>;
    fn tune(&self) {}
    /// The remote address for network connections (None for usbmuxd).
    fn peer_addr_conn(&self) -> Option<std::net::SocketAddr> {
        None
    }
}

impl Conn for TcpStream {
    fn try_clone_conn(&self) -> io::Result<Box<dyn Conn>> {
        Ok(Box::new(self.try_clone()?))
    }
    fn shutdown_conn(&self) {
        let _ = self.shutdown(Shutdown::Both);
    }
    fn set_read_timeout_conn(&self, d: Option<Duration>) -> io::Result<()> {
        self.set_read_timeout(d)
    }
    fn tune(&self) {
        let _ = self.set_nodelay(true);
    }
    fn peer_addr_conn(&self) -> Option<std::net::SocketAddr> {
        self.peer_addr().ok()
    }
}

#[cfg(unix)]
impl Conn for std::os::unix::net::UnixStream {
    fn try_clone_conn(&self) -> io::Result<Box<dyn Conn>> {
        Ok(Box::new(self.try_clone()?))
    }
    fn shutdown_conn(&self) {
        let _ = self.shutdown(Shutdown::Both);
    }
    fn set_read_timeout_conn(&self, d: Option<Duration>) -> io::Result<()> {
        self.set_read_timeout(d)
    }
}

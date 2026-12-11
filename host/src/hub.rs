//! One session at a time (there is one virtual display): USB takes over from Wi-Fi,
//! anything else that arrives while a session runs is told the computer is busy.
use crate::conn::Conn;
use crate::platform::Display;
use anyhow::{bail, Result};
use std::sync::{Mutex, MutexGuard};
use std::time::{Duration, Instant};

/// How long the virtual display outlives a session: reconnecting, switching between Wi-Fi and the
/// cable or unlocking the iPad then reuses it instead of waiting seconds for a new one.
const DISPLAY_LINGER: Duration = Duration::from_secs(10);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Link {
    Usb,
    Net,
}

struct Active {
    link: Link,
    peer: Option<[u8; 32]>,
    cancel: Box<dyn Conn>,
}

pub struct Hub {
    display: Mutex<()>,
    active: Mutex<Option<Active>>,
    /// a display from the last session, kept for a short while
    spare: Mutex<Option<(Box<dyn Display>, Instant)>>,
}

/// Held for the lifetime of a session; dropping it frees the display for the next one.
pub struct Holding<'a> {
    hub: &'a Hub,
    _display: MutexGuard<'a, ()>,
}

impl Drop for Holding<'_> {
    fn drop(&mut self) {
        *self.hub.active.lock().unwrap_or_else(|e| e.into_inner()) = None;
    }
}

impl Hub {
    pub fn new() -> Self {
        Hub { display: Mutex::new(()), active: Mutex::new(None), spare: Mutex::new(None) }
    }

    /// The kept display if there is one, otherwise a new one.
    pub fn take_display(&self, make: &dyn Fn() -> Result<Box<dyn Display>>) -> Result<Box<dyn Display>> {
        if let Some((d, _)) = self.spare.lock().unwrap_or_else(|e| e.into_inner()).take() {
            eprintln!("reusing the virtual display");
            return Ok(d);
        }
        let d = make()?;
        eprintln!("virtual display: {}", d.describe());
        Ok(d)
    }

    /// Keeps a session's display for DISPLAY_LINGER.
    pub fn return_display(&self, d: Box<dyn Display>) {
        *self.spare.lock().unwrap_or_else(|e| e.into_inner()) = Some((d, Instant::now()));
    }

    /// Removes the kept display once it has waited long enough; call periodically.
    pub fn expire_display(&self) {
        let mut spare = self.spare.lock().unwrap_or_else(|e| e.into_inner());
        if spare.as_ref().is_some_and(|(_, since)| since.elapsed() >= DISPLAY_LINGER) {
            *spare = None; // dropping it removes the display; windows move back to the other screens
            eprintln!("virtual display removed");
        }
    }

    /// Claims the display. A USB session ends a running Wi-Fi one, and a device reconnecting
    /// replaces its own previous session (it may have dropped it before we noticed); both wait
    /// for the old session to clean up. Anything else is refused.
    pub fn claim(&self, link: Link, peer: Option<[u8; 32]>, cancel: Box<dyn Conn>) -> Result<Holding<'_>> {
        {
            let active = self.active.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(cur) = active.as_ref() {
                let same_device = peer.is_some() && cur.peer == peer;
                if link == Link::Usb && cur.link == Link::Net {
                    eprintln!("USB connected: ending the Wi-Fi session");
                    cur.cancel.shutdown_conn();
                } else if same_device {
                    eprintln!("the same device reconnected: replacing its previous session");
                    cur.cancel.shutdown_conn();
                } else {
                    bail!("busy: another session is running");
                }
            }
        }
        let guard = self.display.lock().unwrap_or_else(|e| e.into_inner());
        *self.active.lock().unwrap_or_else(|e| e.into_inner()) = Some(Active { link, peer, cancel });
        Ok(Holding { hub: self, _display: guard })
    }
}

//! One session at a time (there is one virtual display): USB takes over from Wi-Fi,
//! anything else that arrives while a session runs is told the computer is busy.
use crate::conn::Conn;
use crate::platform::{Display, Sink, Stream, StreamParams};
use std::sync::Arc;
use anyhow::{bail, Result};
use std::sync::{Mutex, MutexGuard};
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

/// How long the capture pipeline (virtual display, capture, encoder) outlives a session: reconnecting,
/// switching between Wi-Fi and the cable or unlocking the iPad then reuses it instead of waiting
/// seconds for a new one. Reusing the whole pipeline matters: on a static screen a new capture of an
/// existing display delivers no frame at all, while the running encoder can re-send its last image.
const DISPLAY_LINGER: Duration = Duration::from_secs(10);

/// A new virtual display is created no sooner than this after the last one was removed. Removing a
/// display and creating one at once crashed WindowServer on macOS 26 (2026-12-15 03:15, the iPad
/// returning right as its kept display expired): an assert creating a menu-bar surface while the
/// display configuration was still being restored. 2026-12-12 16:48 looks like the same crash.
const DISPLAY_COOLDOWN: Duration = Duration::from_secs(3);

/// How long a claim waits for the session it replaces to clean up; longer means that session is not
/// ending (or another claimer got the display first), and this one is told busy instead of hanging.
const CLAIM_WAIT: Duration = Duration::from_secs(10);

/// Display + capture + encoder. Field order is drop order: capture stops before the display goes.
pub struct Pipeline {
    pub stream: Box<dyn Stream>,
    pub sink: Arc<Sink>,
    pub display: Box<dyn Display>,
    pub params: StreamParams,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Link {
    Usb,
    Net,
}

impl Link {
    pub fn label(self) -> &'static str {
        match self {
            Self::Usb => "USB",
            Self::Net => "Wi-Fi",
        }
    }
}

struct Active {
    link: Link,
    peer: Option<[u8; 32]>,
    cancel: Box<dyn Conn>,
}

pub struct Hub {
    display: Mutex<()>,
    active: Mutex<Option<Active>>,
    /// the pipeline of the last session, kept for a short while
    spare: Mutex<Option<(Pipeline, Instant)>>,
    /// set when an iPad starts a session over the network: the cable watcher forgets the cables it was
    /// told to leave alone (Charge only, or the iPad left for another computer) — the user has picked
    /// this computer again, and the cable beats Wi-Fi
    pub cable_recheck: AtomicBool,
    /// when the last virtual display was removed
    removed_at: Mutex<Option<Instant>>,
    claim_wait: Duration,
}

/// A session's pipeline: back to the hub when dropped, however the session ends (an early error too),
/// so the display is kept for a reconnect and its removal is timed (DISPLAY_COOLDOWN).
pub struct Lease<'a> {
    hub: &'a Hub,
    pipe: Option<Pipeline>,
}

impl std::ops::Deref for Lease<'_> {
    type Target = Pipeline;
    fn deref(&self) -> &Pipeline {
        self.pipe.as_ref().expect("a lease holds its pipeline until dropped")
    }
}

impl Drop for Lease<'_> {
    fn drop(&mut self) {
        if let Some(p) = self.pipe.take() {
            p.stream.release_input(); // the client may have dropped mid-drag
            self.hub.return_pipeline(p);
        }
    }
}

/// Held for the lifetime of a session; dropping it frees the display for the next one.
pub struct Holding<'a> {
    hub: &'a Hub,
    _display: MutexGuard<'a, ()>,
}

impl Drop for Holding<'_> {
    fn drop(&mut self) {
        *self.hub.active.lock().unwrap_or_else(|e| e.into_inner()) = None;
        crate::platform::set_status(crate::platform::Status::Waiting);
    }
}

impl Hub {
    pub fn new() -> Self {
        Hub {
            display: Mutex::new(()),
            active: Mutex::new(None),
            spare: Mutex::new(None),
            cable_recheck: AtomicBool::new(false),
            removed_at: Mutex::new(None),
            claim_wait: CLAIM_WAIT,
        }
    }

    fn mark_removed(&self) {
        *self.removed_at.lock().unwrap_or_else(|e| e.into_inner()) = Some(Instant::now());
    }

    /// Lends a pipeline to a session; see Lease.
    pub fn lend(&self, p: Pipeline) -> Lease<'_> {
        Lease { hub: self, pipe: Some(p) }
    }

    /// The kept pipeline if its parameters match, otherwise a new one (reusing the display if any).
    pub fn take_pipeline(&self, params: &StreamParams, make: &dyn Fn() -> Result<Box<dyn Display>>) -> Result<Pipeline> {
        let mut spare = self.spare.lock().unwrap_or_else(|e| e.into_inner()).take();
        if spare.as_ref().is_some_and(|(p, _)| !p.stream.alive()) {
            spare = None; // its display is gone too (e.g. the screen was locked): start over
            self.mark_removed();
            eprintln!("the kept capture pipeline is dead: creating a new display");
        }
        let display = match spare {
            Some((p, _)) if p.params == *params => {
                eprintln!("reusing the capture pipeline");
                p.stream.set_bitrate(params.bitrate_kbps); // the last session may have lowered it
                return Ok(p);
            }
            Some((p, _)) => {
                let Pipeline { stream, display, .. } = p;
                drop(stream);
                display
            }
            None => {
                let since = self.removed_at.lock().unwrap_or_else(|e| e.into_inner()).map(|t| t.elapsed());
                if let Some(wait) = since.and_then(|s| DISPLAY_COOLDOWN.checked_sub(s)) {
                    eprintln!("waiting {} ms for the display configuration to settle", wait.as_millis());
                    std::thread::sleep(wait);
                }
                let t = Instant::now();
                let d = make()?;
                eprintln!("virtual display: {} ({} ms)", d.describe(), t.elapsed().as_millis());
                d
            }
        };
        let t = Instant::now();
        let sink = Arc::new(Sink::new());
        let stream = match display.start_stream(params, sink.clone()) {
            Ok(s) => s,
            Err(e) => {
                drop(display);
                self.mark_removed(); // the next display waits DISPLAY_COOLDOWN, as after any removal
                return Err(e);
            }
        };
        eprintln!("capture started ({} ms)", t.elapsed().as_millis());
        Ok(Pipeline { stream, sink, display, params: *params })
    }

    /// Keeps a session's pipeline for DISPLAY_LINGER.
    pub fn return_pipeline(&self, p: Pipeline) {
        p.sink.detach();
        *self.spare.lock().unwrap_or_else(|e| e.into_inner()) = Some((p, Instant::now()));
    }

    /// Removes the kept display once it has waited long enough; call periodically.
    /// While the lid is closed the display stays: the iPad may be the computer's only screen, and
    /// removing it would put a laptop in clamshell mode to sleep (no way back without opening the lid).
    pub fn expire_display(&self) {
        static HELD_FOR_LID: AtomicBool = AtomicBool::new(false);
        let mut spare = self.spare.lock().unwrap_or_else(|e| e.into_inner());
        let Some((p, since)) = spare.as_ref() else { return };
        let due = since.elapsed() >= DISPLAY_LINGER;
        let lid = due && p.stream.alive() && crate::platform::lid_closed();
        if HELD_FOR_LID.swap(lid, Ordering::SeqCst) != lid {
            eprintln!("{}", if lid { "lid closed: keeping the virtual display" } else { "lid open" });
        }
        if (due && !lid) || !p.stream.alive() {
            *spare = None; // stops capture, removes the display; windows move back to the other screens
            self.mark_removed();
            eprintln!("virtual display removed");
        }
    }

    /// Whether a session is running.
    pub fn busy(&self) -> bool {
        self.active.lock().unwrap_or_else(|e| e.into_inner()).is_some()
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
                } else if same_device && link == cur.link {
                    eprintln!("the same device reconnected: replacing its previous session");
                    cur.cancel.shutdown_conn();
                } else if same_device && link == Link::Net {
                    // the iPad on the cable dials over Wi-Fi only when its cable session is dead to it
                    // (seen: a stalled USB link refused it as "busy" four times); take it over Wi-Fi —
                    // the cable takes the session back as soon as it reconnects
                    eprintln!("the iPad on the cable came over Wi-Fi: its cable session is dead, replacing it");
                    cur.cancel.shutdown_conn();
                } else {
                    bail!("busy: another session is running");
                }
            }
        }
        let guard = self.wait_for_display()?;
        *self.active.lock().unwrap_or_else(|e| e.into_inner()) = Some(Active { link, peer, cancel });
        if link == Link::Net {
            self.cable_recheck.store(true, Ordering::SeqCst);
        }
        Ok(Holding { hub: self, _display: guard })
    }

    fn wait_for_display(&self) -> Result<MutexGuard<'_, ()>> {
        let until = Instant::now() + self.claim_wait;
        loop {
            match self.display.try_lock() {
                Ok(g) => return Ok(g),
                Err(std::sync::TryLockError::Poisoned(e)) => return Ok(e.into_inner()),
                Err(std::sync::TryLockError::WouldBlock) if Instant::now() < until => std::thread::sleep(Duration::from_millis(20)),
                Err(std::sync::TryLockError::WouldBlock) => bail!("busy: the running session did not end"),
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::platform::{MouseButton, PointerAction};
    use std::io::{self, Read, Write};

    struct FakeConn;
    impl Read for FakeConn {
        fn read(&mut self, _: &mut [u8]) -> io::Result<usize> {
            Ok(0)
        }
    }
    impl Write for FakeConn {
        fn write(&mut self, b: &[u8]) -> io::Result<usize> {
            Ok(b.len())
        }
        fn flush(&mut self) -> io::Result<()> {
            Ok(())
        }
    }
    impl Conn for FakeConn {
        fn try_clone_conn(&self) -> io::Result<Box<dyn Conn>> {
            Ok(Box::new(FakeConn))
        }
        fn shutdown_conn(&self) {}
        fn set_read_timeout_conn(&self, _: Option<Duration>) -> io::Result<()> {
            Ok(())
        }
    }

    struct FakeStream;
    impl Stream for FakeStream {
        fn request_keyframe(&self) {}
        fn set_bitrate(&self, _: u32) {}
        fn pointer(&self, _: PointerAction, _: MouseButton, _: f64, _: f64) {}
        fn scroll(&self, _: f64, _: f64) {}
        fn key_text(&self, _: &str) {}
        fn key(&self, _: u16, _: u8) {}
    }

    struct FakeDisplay {
        fails: bool,
    }
    impl Display for FakeDisplay {
        fn start_stream(&self, _: &StreamParams, _: Arc<Sink>) -> Result<Box<dyn Stream>> {
            if self.fails {
                bail!("capture refused");
            }
            Ok(Box::new(FakeStream))
        }
        fn describe(&self) -> String {
            "fake".into()
        }
    }

    const P: StreamParams = StreamParams { width: 1280, height: 960, fps: 60, bitrate_kbps: 8000 };

    fn removed(hub: &Hub) -> bool {
        hub.removed_at.lock().unwrap().is_some()
    }

    /// the display a failed capture start drops counts as removed: the next one waits DISPLAY_COOLDOWN
    #[test]
    fn a_display_dropped_after_a_failed_capture_start_counts_as_removed() {
        let hub = Hub::new();
        assert!(hub.take_pipeline(&P, &|| Ok(Box::new(FakeDisplay { fails: true }))).is_err());
        assert!(removed(&hub));
    }

    /// a session that ends early (an error between taking the pipeline and the end) still returns it
    #[test]
    fn a_lent_pipeline_comes_back_when_the_lease_drops() {
        let hub = Hub::new();
        let p = hub.take_pipeline(&P, &|| Ok(Box::new(FakeDisplay { fails: false }))).unwrap();
        drop(hub.lend(p));
        assert!(hub.spare.lock().unwrap().is_some());
        assert!(!removed(&hub));
    }

    /// a claimer that cannot get the display soon (the session it replaced does not end, or another
    /// claimer got there first) is told busy instead of hanging until that session ends
    #[test]
    fn a_claim_gives_up_when_the_display_stays_taken() {
        let mut hub = Hub::new();
        hub.claim_wait = Duration::from_millis(100);
        let peer = Some([1u8; 32]);
        let _first = hub.claim(Link::Net, peer, Box::new(FakeConn)).unwrap();
        let t = Instant::now();
        // the same device again: its old session is asked to end, but this one never does
        assert!(hub.claim(Link::Net, peer, Box::new(FakeConn)).is_err());
        assert!(t.elapsed() < Duration::from_secs(2));
        assert!(hub.busy()); // the first session is still the active one
    }
}

//! Knocking from the menu: the host connects to an iPad found over Bonjour (a host-initiated session).
//! The iPad asks its user first when it is showing another computer; a refusal is final.
use crate::conn::Conn;
use crate::hub::{Hub, Link};
use crate::platform::{self, Status};
use crate::secure::Security;
use crate::session;
use anyhow::Result;
use std::net::{TcpStream, ToSocketAddrs};
use std::sync::{mpsc, Mutex, OnceLock};
use std::time::{Duration, Instant};

pub struct Knock {
    pub addr: String,
    pub port: u16,
    pub name: String,
}

static TX: Mutex<Option<mpsc::Sender<Knock>>> = Mutex::new(None);
static SEC: OnceLock<&'static Security> = OnceLock::new();

pub fn set_security(s: &'static Security) {
    let _ = SEC.set(s);
}

/// Asks the knock worker to connect to an iPad; any thread.
#[allow(dead_code)] // called from the macOS menu
pub fn request(k: Knock) {
    match TX.lock().unwrap_or_else(|e| e.into_inner()).as_ref() {
        Some(tx) => {
            let _ = tx.send(k);
        }
        None => eprintln!("knock ignored: this mode does not knock (start with --target auto)"),
    }
}

/// This computer's id as announced over Bonjour.
#[allow(dead_code)]
pub fn my_id() -> String {
    SEC.get().map(|s| s.id()).unwrap_or_default()
}

/// Whether a device announcing this id (a key prefix) is paired with this computer.
#[allow(dead_code)]
pub fn is_paired(id: &str) -> bool {
    SEC.get().is_some_and(|s| s.is_trusted_prefix(id))
}

pub fn channel() -> mpsc::Receiver<Knock> {
    let (tx, rx) = mpsc::channel();
    *TX.lock().unwrap_or_else(|e| e.into_inner()) = Some(tx);
    rx
}

/// Runs knocks one at a time; a knock that leads to a session lasts as long as the session.
pub fn serve<F: Fn(Box<dyn Conn>, Link) -> Result<()>>(rx: mpsc::Receiver<Knock>, hub: &Hub, run_session: &F) {
    for k in rx {
        if hub.busy() {
            eprintln!("knock on '{}' ignored: a session is running", k.name);
            continue;
        }
        eprintln!("{} knocking on '{}' at {}:{}", session::wall_clock(), k.name, k.addr, k.port);
        platform::set_status(Status::Knocking(&k.name));
        let addr = (k.addr.as_str(), k.port).to_socket_addrs().ok().and_then(|mut a| a.next());
        let conn = match addr.map(|a| TcpStream::connect_timeout(&a, Duration::from_secs(5))) {
            Some(Ok(c)) => c,
            other => {
                let why = match other {
                    Some(Err(e)) => e.to_string(),
                    _ => "unknown address".into(),
                };
                eprintln!("knock: cannot reach '{}': {why}", k.name);
                platform::set_status(Status::Unreachable(&k.name));
                continue;
            }
        };
        match run_session(Box::new(conn), Link::Net) {
            Err(e) if e.downcast_ref::<session::Declined>().is_some() => {
                eprintln!("knock: '{}' stays with its current computer", k.name);
                forget("it declined");
                platform::set_status(Status::Declined(&k.name));
            }
            Err(e) => {
                eprintln!("knock: session with '{}' ended: {e:#}", k.name);
                if !hub.busy() {
                    platform::set_status(Status::Waiting);
                }
            }
            Ok(()) => {}
        }
    }
}

// The safety net. A Wi-Fi session that ends without the iPad leaving for another computer (a dropout,
// the iPad locked) is normally followed by the iPad's own automatic return. When that does not come
// (seen once: the iPad sat in its menu), this host knocks on that iPad by itself — on every platform
// that can browse Bonjour (platform::find_ipads; macOS: mDNSResponder, Linux: mdns-sd).
//
// It knocks only on an iPad that announces itself free and willing (TXT `auto=1`: not disconnected by
// its user, not connecting to a computer the user picked; older clients never say so and are left
// alone), and only once the iPad has been seen that way for SEEN_FREE: an iPad that just came back
// (unlocked, app reopened) returns by itself within a few seconds, and two connections at once would
// only replace each other.

/// The iPad of the last Wi-Fi session that ended by itself.
struct Lost {
    id: String,
    name: String,
    since: Instant,
    /// when the iPad was first seen free and willing, in an unbroken run of sightings
    free_since: Option<Instant>,
    last_knock: Option<Instant>,
}

static LOST: Mutex<Option<Lost>> = Mutex::new(None);

/// How often to look for the iPad.
const POLL: Duration = Duration::from_secs(4);
/// The iPad must have been seen free for this long (its own return: 1.5 s, then every 3 s).
const SEEN_FREE: Duration = Duration::from_secs(8);
/// Knock no more often than this.
const KNOCK_EVERY: Duration = Duration::from_secs(15);
/// Give up after this long.
const GIVE_UP: Duration = Duration::from_secs(10 * 60);

/// A session is running: nothing to bring back.
pub fn session_started() {
    *LOST.lock().unwrap_or_else(|e| e.into_inner()) = None;
}

/// A session ended. Only a Wi-Fi session the iPad did not leave on purpose arms the safety net.
pub fn session_ended(peer: Option<[u8; 32]>, device: &str, link: Link, left: bool) {
    let mut lost = LOST.lock().unwrap_or_else(|e| e.into_inner());
    *lost = match (link, left, peer) {
        (Link::Net, false, Some(k)) => {
            eprintln!("safety net: will bring '{device}' back if it does not return by itself");
            Some(Lost {
                id: k[..8].iter().map(|b| format!("{b:02x}")).collect(),
                name: device.to_string(),
                since: Instant::now(),
                free_since: None,
                last_knock: None,
            })
        }
        _ => None,
    };
}

/// A knock was declined, or the iPad went to another computer: it stays where it is.
fn forget(why: &str) {
    if let Some(l) = LOST.lock().unwrap_or_else(|e| e.into_inner()).take() {
        eprintln!("safety net: not bringing '{}' back ({why})", l.name);
    }
}

/// What a sighting of the lost iPad says.
#[derive(Debug, PartialEq)]
enum Seen {
    /// not on the network (app closed, iPad locked) or not free yet
    Waiting,
    /// free and willing (`auto=1`)
    Free,
    /// connected to another computer
    Elsewhere,
}

fn judge(txt: Option<&std::collections::HashMap<String, String>>, me: &str) -> Seen {
    let Some(txt) = txt else { return Seen::Waiting };
    match txt.get("at") {
        Some(at) if at != me => Seen::Elsewhere,
        Some(_) => Seen::Waiting, // connected here: a session is about to start
        None if txt.get("auto").map(String::as_str) == Some("1") => Seen::Free,
        None => Seen::Waiting, // disconnected by its user, or an older client
    }
}

/// Runs the safety net (in the mode that listens over Wi-Fi).
pub fn safety_net(hub: &Hub) {
    loop {
        std::thread::sleep(POLL);
        // (the lock is released before forget(), which takes it again)
        let state = LOST.lock().unwrap_or_else(|e| e.into_inner()).as_ref().map(|l| (l.id.clone(), l.since.elapsed() >= GIVE_UP));
        let id = match state {
            Some((_, true)) => {
                forget("it did not come back for 10 minutes");
                continue;
            }
            Some((id, false)) if !hub.busy() => id,
            _ => continue,
        };
        let found = platform::find_ipads().into_iter().find(|f| f.txt.get("id") == Some(&id));
        let seen = judge(found.as_ref().map(|f| &f.txt), &my_id());
        let knock = {
            let mut lost = LOST.lock().unwrap_or_else(|e| e.into_inner());
            let Some(l) = lost.as_mut().filter(|l| l.id == id) else { continue }; // a session started meanwhile
            match seen {
                Seen::Elsewhere => {
                    drop(lost);
                    let at = found.as_ref().and_then(|f| f.txt.get("atn").cloned()).unwrap_or_default();
                    forget(&format!("it shows another computer, '{at}'"));
                    continue;
                }
                Seen::Waiting => {
                    l.free_since = None;
                    continue;
                }
                Seen::Free => {
                    let free_since = *l.free_since.get_or_insert_with(Instant::now);
                    let due = free_since.elapsed() >= SEEN_FREE && l.last_knock.is_none_or(|t| t.elapsed() >= KNOCK_EVERY);
                    if due {
                        l.last_knock = Some(Instant::now());
                    }
                    due.then(|| l.name.clone())
                }
            }
        };
        if let (Some(name), Some(ipad)) = (knock, found) {
            if hub.busy() {
                continue;
            }
            eprintln!("{} safety net: '{name}' did not come back by itself — knocking", session::wall_clock());
            request(Knock { addr: ipad.addr, port: ipad.port, name: ipad.name });
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashMap;

    fn txt(pairs: &[(&str, &str)]) -> HashMap<String, String> {
        pairs.iter().map(|(k, v)| (k.to_string(), v.to_string())).collect()
    }

    /// Lists iPads through the platform's Bonjour: `cargo test -- --ignored --nocapture find_ipads_live`.
    #[test]
    #[ignore]
    fn find_ipads_live() {
        for f in platform::find_ipads() {
            println!("{} {}:{} {:?}", f.name, f.addr, f.port, f.txt);
        }
    }

    #[test]
    fn judges_sightings() {
        assert_eq!(judge(None, "me"), Seen::Waiting);
        assert_eq!(judge(Some(&txt(&[("id", "x"), ("auto", "1")])), "me"), Seen::Free);
        assert_eq!(judge(Some(&txt(&[("id", "x")])), "me"), Seen::Waiting); // user tapped Disconnect
        assert_eq!(judge(Some(&txt(&[("id", "x"), ("at", "other")])), "me"), Seen::Elsewhere);
        assert_eq!(judge(Some(&txt(&[("id", "x"), ("at", "me")])), "me"), Seen::Waiting);
    }
}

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

// The safety net: a Wi-Fi session that ended without the iPad leaving for another computer (a dropout)
// is followed by the iPad's own automatic return. When that does not come (seen once: the iPad sat in
// its menu), this host knocks on that iPad by itself, as long as the iPad announces itself as free and
// not disconnected by its user (TXT `auto=1`; older clients never say so and are left alone).

/// The iPad of the last Wi-Fi session that ended by itself.
struct Lost {
    id: String,
    name: String,
    since: Instant,
    last_knock: Option<Instant>,
}

static LOST: Mutex<Option<Lost>> = Mutex::new(None);

/// Wait this long for the iPad's own automatic return (1.5 s, then every 3 s) before knocking.
const GRACE: Duration = Duration::from_secs(10);
/// Knock no more often than this.
const KNOCK_EVERY: Duration = Duration::from_secs(10);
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
        (Link::Net, false, Some(k)) => Some(Lost {
            id: k[..8].iter().map(|b| format!("{b:02x}")).collect(),
            name: device.to_string(),
            since: Instant::now(),
            last_knock: None,
        }),
        _ => None,
    };
}

/// A knock was declined: the iPad stays where it is.
fn forget(why: &str) {
    if let Some(l) = LOST.lock().unwrap_or_else(|e| e.into_inner()).take() {
        eprintln!("safety net: not bringing '{}' back ({why})", l.name);
    }
}

/// Runs the safety net (only in the mode that listens over Wi-Fi).
pub fn safety_net(hub: &Hub) {
    loop {
        std::thread::sleep(Duration::from_secs(5));
        let (id, name) = {
            let mut lost = LOST.lock().unwrap_or_else(|e| e.into_inner());
            let Some(l) = lost.as_mut() else { continue };
            if l.since.elapsed() >= GIVE_UP {
                eprintln!("safety net: '{}' did not come back, giving up", l.name);
                *lost = None;
                continue;
            }
            if hub.busy() || l.since.elapsed() < GRACE || l.last_knock.is_some_and(|t| t.elapsed() < KNOCK_EVERY) {
                continue;
            }
            (l.id.clone(), l.name.clone())
        };
        // the iPad is listed only while its app is open; its TXT record says whether it is free
        let Some(ipad) = platform::find_ipads().into_iter().find(|f| f.txt.get("id").is_some_and(|v| *v == id)) else {
            continue;
        };
        if let Some(at) = ipad.txt.get("at") {
            if *at != my_id() {
                forget("it shows another computer");
            }
            continue; // connected here already (a session about to start)
        }
        if ipad.txt.get("auto").map(String::as_str) != Some("1") {
            continue; // disconnected by its user, or a client without the safety net
        }
        if hub.busy() {
            continue;
        }
        if let Some(l) = LOST.lock().unwrap_or_else(|e| e.into_inner()).as_mut() {
            l.last_knock = Some(Instant::now());
        }
        eprintln!("{} safety net: '{name}' did not come back by itself", session::wall_clock());
        request(Knock { addr: ipad.addr, port: ipad.port, name: ipad.name });
    }
}

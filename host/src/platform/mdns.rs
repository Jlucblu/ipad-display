//! Bonjour for hosts without a system responder API: a pure-Rust mDNS responder.
use anyhow::Result;

/// Announces a service with a pure-Rust responder. It needs a host name of its own: announcing the
/// machine's real name next to the system responder can make the OS rename the computer.
pub fn advertise(name: &str, service_type: &str, port: u16, txt: &[(&str, &str)]) -> Result<()> {
    use std::sync::OnceLock;
    static DAEMON: OnceLock<mdns_sd::ServiceDaemon> = OnceLock::new();
    let daemon = match DAEMON.get() {
        Some(d) => d,
        None => {
            let d = mdns_sd::ServiceDaemon::new()?;
            DAEMON.get_or_init(|| d)
        }
    };
    exit_handler(daemon);
    let id = txt.iter().find(|(k, _)| *k == "id").map(|(_, v)| *v).unwrap_or("host");
    let info = mdns_sd::ServiceInfo::new(&format!("{service_type}.local."), name, &format!("ipd-{id}.local."), "", port, txt)?
        .enable_addr_auto();
    REGISTERED.lock().unwrap_or_else(|e| e.into_inner()).push(info.get_fullname().to_string());
    daemon.register(info)?;
    Ok(())
}

static REGISTERED: std::sync::Mutex<Vec<String>> = std::sync::Mutex::new(Vec::new());
static EXIT: std::sync::atomic::AtomicI32 = std::sync::atomic::AtomicI32::new(0);

extern "C" {
    fn signal(sig: i32, handler: extern "C" fn(i32)) -> usize;
}

extern "C" fn on_signal(sig: i32) {
    EXIT.store(sig, std::sync::atomic::Ordering::SeqCst);
}

/// On Ctrl+C / SIGTERM / SIGHUP, withdraws the announcements before exiting: without the "goodbye"
/// packets iPads keep listing this computer for up to 75 minutes (the PTR record's TTL).
fn exit_handler(daemon: &'static mdns_sd::ServiceDaemon) {
    static ONCE: std::sync::Once = std::sync::Once::new();
    ONCE.call_once(|| {
        for sig in [1, 2, 15] {
            unsafe { signal(sig, on_signal) };
        }
        std::thread::spawn(move || loop {
            std::thread::sleep(std::time::Duration::from_millis(100));
            let sig = EXIT.load(std::sync::atomic::Ordering::SeqCst);
            if sig == 0 {
                continue;
            }
            let names = std::mem::take(&mut *REGISTERED.lock().unwrap_or_else(|e| e.into_inner()));
            for n in names {
                if let Ok(rx) = daemon.unregister(&n) {
                    let _ = rx.recv_timeout(std::time::Duration::from_secs(1));
                }
            }
            eprintln!("withdrawn from Bonjour, exiting");
            std::process::exit(128 + sig);
        });
    });
}

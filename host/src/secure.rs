//! Pairing and encryption for network connections — see "Secure channel" in PROTOCOL.md.
//! Crypto is Monocypher (the same C file the iPad app compiles): X25519, XChaCha20-Poly1305, BLAKE2b.
use crate::conn::Conn;
use crate::protocol::{c2h, h2c, read_frame, read_msg, write_msg, Payload};
use anyhow::{bail, Context, Result};
use std::io::{self, IsTerminal, Write};
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::Duration;

mod ffi {
    extern "C" {
        pub fn crypto_x25519_public_key(pk: *mut u8, sk: *const u8);
        pub fn crypto_x25519(shared: *mut u8, sk: *const u8, pk: *const u8);
        pub fn crypto_aead_lock(
            ct: *mut u8, mac: *mut u8, key: *const u8, nonce: *const u8,
            ad: *const u8, ad_size: usize, pt: *const u8, size: usize,
        );
        pub fn crypto_aead_unlock(
            pt: *mut u8, mac: *const u8, key: *const u8, nonce: *const u8,
            ad: *const u8, ad_size: usize, ct: *const u8, size: usize,
        ) -> i32;
        pub fn crypto_blake2b(hash: *mut u8, hash_size: usize, msg: *const u8, msg_size: usize);
        pub fn crypto_wipe(p: *mut u8, n: usize);
    }
}

static PAIRING: Mutex<()> = Mutex::new(());

const VERSION: u8 = 1;
const TAG: usize = 16;
/// Pairing waits for a person on each side.
const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(120);

fn random32() -> [u8; 32] {
    let mut b = [0u8; 32];
    getrandom::fill(&mut b).expect("system random generator");
    b
}

fn public_key(sk: &[u8; 32]) -> [u8; 32] {
    let mut pk = [0u8; 32];
    unsafe { ffi::crypto_x25519_public_key(pk.as_mut_ptr(), sk.as_ptr()) };
    pk
}

fn dh(sk: &[u8; 32], pk: &[u8; 32]) -> [u8; 32] {
    let mut s = [0u8; 32];
    unsafe { ffi::crypto_x25519(s.as_mut_ptr(), sk.as_ptr(), pk.as_ptr()) };
    s
}

fn blake2b(out: &mut [u8], msg: &[u8]) {
    unsafe { ffi::crypto_blake2b(out.as_mut_ptr(), out.len(), msg.as_ptr(), msg.len()) };
}

pub(crate) fn hex(b: &[u8]) -> String {
    b.iter().map(|x| format!("{x:02x}")).collect()
}

fn unhex(s: &str) -> Option<[u8; 32]> {
    let bytes = s.as_bytes();
    if bytes.len() != 64 || !bytes.iter().all(u8::is_ascii_hexdigit) {
        return None;
    }
    let mut out = [0u8; 32];
    for (i, o) in out.iter_mut().enumerate() {
        let pair = &bytes[i * 2..i * 2 + 2];
        *o = u8::from_str_radix(std::str::from_utf8(pair).ok()?, 16).ok()?;
    }
    Some(out)
}

fn create_private(path: &Path) -> io::Result<std::fs::File> {
    let mut options = std::fs::OpenOptions::new();
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }
    options.write(true).create_new(true).open(path)
}

#[cfg(unix)]
fn restrict_permissions(path: &Path) -> io::Result<()> {
    use std::os::unix::fs::PermissionsExt;
    if path.metadata()?.permissions().mode() & 0o177 != 0 {
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o600))?;
    }
    Ok(())
}

fn config_dir() -> PathBuf {
    let home = std::env::var_os("HOME").map(PathBuf::from).unwrap_or_else(|| PathBuf::from("."));
    if cfg!(target_os = "macos") {
        home.join("Library/Application Support/ipad-display")
    } else if cfg!(windows) {
        std::env::var_os("APPDATA").map(PathBuf::from).unwrap_or(home).join("ipad-display")
    } else {
        std::env::var_os("XDG_CONFIG_HOME").map(PathBuf::from).unwrap_or_else(|| home.join(".config")).join("ipad-display")
    }
}

/// One-direction cipher state: a key and a message counter used as the nonce.
pub struct Cipher {
    key: [u8; 32],
    counter: u64,
}

impl Cipher {
    fn new(key: &[u8]) -> Self {
        let mut k = [0u8; 32];
        k.copy_from_slice(&key[..32]);
        Cipher { key: k, counter: 0 }
    }

    fn nonce(&mut self) -> [u8; 24] {
        let mut n = [0u8; 24];
        n[..8].copy_from_slice(&self.counter.to_le_bytes());
        self.counter += 1;
        n
    }

    /// Builds a full encrypted frame: u32 BE length · ciphertext(type ‖ payload) · tag.
    pub fn seal(&mut self, ty: u8, parts: &[&[u8]]) -> Vec<u8> {
        let plain_len = 1 + parts.iter().map(|p| p.len()).sum::<usize>();
        let mut buf = Vec::with_capacity(4 + plain_len + TAG);
        buf.extend_from_slice(&((plain_len + TAG) as u32).to_be_bytes());
        buf.push(ty);
        for p in parts {
            buf.extend_from_slice(p);
        }
        buf.resize(4 + plain_len + TAG, 0);
        let nonce = self.nonce();
        let (body, mac) = buf[4..].split_at_mut(plain_len);
        unsafe {
            ffi::crypto_aead_lock(
                body.as_mut_ptr(), mac.as_mut_ptr(), self.key.as_ptr(), nonce.as_ptr(),
                std::ptr::null(), 0, body.as_ptr(), plain_len,
            )
        };
        buf
    }

    /// Decrypts a frame body in place; returns (type, payload).
    pub fn open(&mut self, mut body: Vec<u8>) -> Result<(u8, Payload)> {
        if body.len() < 1 + TAG {
            bail!("encrypted message too short");
        }
        let plain_len = body.len() - TAG;
        let nonce = self.nonce();
        let (text, mac) = body.split_at_mut(plain_len);
        let rc = unsafe {
            ffi::crypto_aead_unlock(
                text.as_mut_ptr(), mac.as_ptr(), self.key.as_ptr(), nonce.as_ptr(),
                std::ptr::null(), 0, text.as_ptr(), plain_len,
            )
        };
        if rc != 0 {
            bail!("message failed authentication");
        }
        body.truncate(plain_len);
        Ok(Payload::split(body))
    }
}

impl Drop for Cipher {
    fn drop(&mut self) {
        unsafe { ffi::crypto_wipe(self.key.as_mut_ptr(), 32) };
    }
}

impl Cipher {
    /// Key for UDP datagrams in this direction (see "UDP media" in PROTOCOL.md).
    pub fn udp_key(&self) -> [u8; 32] {
        let mut msg = b"ipd-udp/1".to_vec();
        msg.extend_from_slice(&self.key);
        let mut k = [0u8; 32];
        blake2b(&mut k, &msg);
        unsafe { ffi::crypto_wipe(msg.as_mut_ptr(), msg.len()) };
        k
    }
}

/// Encrypts one datagram: u64 BE seq · ciphertext · tag.
pub fn seal_datagram(key: &[u8; 32], seq: u64, body: &[u8]) -> Vec<u8> {
    let mut out = vec![0u8; 8 + body.len() + TAG];
    out[..8].copy_from_slice(&seq.to_be_bytes());
    let mut nonce = [0u8; 24];
    nonce[..8].copy_from_slice(&seq.to_le_bytes());
    nonce[8] = 0x75;
    let (text, mac) = out[8..].split_at_mut(body.len());
    // straight from body into the datagram: no copy to encrypt in place
    unsafe {
        ffi::crypto_aead_lock(
            text.as_mut_ptr(), mac.as_mut_ptr(), key.as_ptr(), nonce.as_ptr(),
            std::ptr::null(), 0, body.as_ptr(), body.len(),
        )
    };
    out
}

/// Opens a datagram sealed by `seal_datagram`: (seq, body), or None if it fails authentication.
pub fn open_datagram(key: &[u8; 32], dg: &[u8]) -> Option<(u64, Vec<u8>)> {
    if dg.len() < 8 + TAG + 1 {
        return None;
    }
    let seq = u64::from_be_bytes(dg[..8].try_into().unwrap());
    let mut nonce = [0u8; 24];
    nonce[..8].copy_from_slice(&seq.to_le_bytes());
    nonce[8] = 0x75;
    let len = dg.len() - 8 - TAG;
    let mut text = dg[8..8 + len].to_vec();
    let rc = unsafe {
        ffi::crypto_aead_unlock(
            text.as_mut_ptr(), dg[8 + len..].as_ptr(), key.as_ptr(), nonce.as_ptr(),
            std::ptr::null(), 0, text.as_ptr(), len,
        )
    };
    (rc == 0).then_some((seq, text))
}

/// Sending half of a connection, optionally encrypted.
pub struct Tx {
    pub conn: Box<dyn Conn>,
    pub cipher: Option<Cipher>,
}

impl Tx {
    pub fn send(&mut self, ty: u8, parts: &[&[u8]]) -> io::Result<()> {
        match &mut self.cipher {
            None => write_msg(&mut *self.conn, ty, parts),
            Some(c) => {
                let frame = c.seal(ty, parts);
                self.conn.write_all(&frame)
            }
        }
    }
}

/// Receiving half of a connection, optionally encrypted.
pub struct Rx {
    pub conn: Box<dyn Conn>,
    pub cipher: Option<Cipher>,
}

impl Rx {
    pub fn recv(&mut self) -> Result<(u8, Payload)> {
        match &mut self.cipher {
            None => read_msg(&mut *self.conn),
            Some(c) => {
                let body = read_frame(&mut *self.conn)?;
                c.open(body)
            }
        }
    }
}

// Returns client→host, host→client and the pairing code.
fn derive_session(
    c_static: &[u8; 32],
    c_eph: &[u8; 32],
    (static_sk, static_pk): (&[u8; 32], &[u8; 32]),
    (eph_sk, eph_pk): (&[u8; 32], &[u8; 32]),
    n_c: &[u8],
    n_h: &[u8; 32],
) -> (Cipher, Cipher, u64) {
    let mut t = Vec::with_capacity(14 + 32 * 6);
    t.extend_from_slice(b"ipad-display/1");
    for part in [&c_static[..], c_eph, static_pk, eph_pk, n_c, n_h] {
        t.extend_from_slice(part);
    }
    let mut km = t.clone();
    for s in [dh(eph_sk, c_eph), dh(static_sk, c_static), dh(static_sk, c_eph), dh(eph_sk, c_static)] {
        km.extend_from_slice(&s);
    }
    let mut k = [0u8; 64];
    blake2b(&mut k, &km);
    unsafe { ffi::crypto_wipe(km.as_mut_ptr(), km.len()) };
    let rx_c = Cipher::new(&k[..32]);
    let tx_c = Cipher::new(&k[32..]);
    unsafe { ffi::crypto_wipe(k.as_mut_ptr(), 64) };

    let mut sas_in = b"sas".to_vec();
    sas_in.extend_from_slice(&t);
    let mut sas = [0u8; 8];
    blake2b(&mut sas, &sas_in);
    let code = u64::from_be_bytes(sas) % 1_000_000;

    (rx_c, tx_c, code)
}

/// The host's long-term key, the devices it trusts and how it treats new ones.
pub struct Security {
    sk: [u8; 32],
    pk: [u8; 32],
    pub name: String,
    dir: PathBuf,
    trusted: Mutex<Vec<([u8; 32], String)>>,
    /// --pair: accept new devices without asking in the terminal (the iPad user still confirms)
    pub auto_pair: bool,
}

impl Security {
    pub fn load(name: Option<String>, auto_pair: bool) -> Result<Self> {
        Self::load_from(config_dir(), name, auto_pair)
    }

    fn load_from(dir: PathBuf, name: Option<String>, auto_pair: bool) -> Result<Self> {
        std::fs::create_dir_all(&dir).with_context(|| format!("cannot create {}", dir.display()))?;
        let key_path = dir.join("identity");
        let sk = match std::fs::read_to_string(&key_path) {
            Ok(text) => {
                let sk = unhex(text.trim()).with_context(|| format!("invalid identity in {}", key_path.display()))?;
                #[cfg(unix)]
                if let Err(err) = restrict_permissions(&key_path) {
                    eprintln!("cannot restrict permissions on {}: {err}", key_path.display());
                }
                sk
            }
            Err(err) if err.kind() == io::ErrorKind::NotFound => {
                let sk = random32();
                create_private(&key_path)
                    .and_then(|mut file| file.write_all(hex(&sk).as_bytes()))
                    .with_context(|| format!("cannot write {}", key_path.display()))?;
                sk
            }
            Err(err) => return Err(err).with_context(|| format!("cannot read {}", key_path.display())),
        };
        let trusted = std::fs::read_to_string(dir.join("trusted"))
            .unwrap_or_default()
            .lines()
            .filter_map(|l| {
                let (k, n) = l.split_once(' ').unwrap_or((l, ""));
                Some((unhex(k)?, n.to_string()))
            })
            .collect();
        let name = name.unwrap_or_else(|| {
            let h = gethostname::gethostname().to_string_lossy().into_owned();
            h.trim_end_matches(".local").to_string()
        });
        Ok(Security { pk: public_key(&sk), sk, name, dir, trusted: Mutex::new(trusted), auto_pair })
    }

    pub fn public_key(&self) -> [u8; 32] {
        self.pk
    }

    /// The id announced over Bonjour: the first 8 bytes of the key, hex.
    pub fn id(&self) -> String {
        hex(&self.pk[..8])
    }

    /// Whether a trusted device's key starts with these hex digits (the id it announces).
    #[allow(dead_code)]
    pub fn is_trusted_prefix(&self, prefix: &str) -> bool {
        let p = prefix.to_ascii_lowercase();
        p.len() >= 8 && self.trusted.lock().unwrap().iter().any(|(k, _)| hex(k).starts_with(&p))
    }

    fn trusted_name(&self, pk: &[u8; 32]) -> Option<String> {
        self.trusted.lock().unwrap().iter().find(|(k, _)| k == pk).map(|(_, n)| n.clone())
    }

    fn trust(&self, pk: [u8; 32], name: &str) -> Result<()> {
        let mut t = self.trusted.lock().unwrap();
        let mut next = t.clone();
        next.retain(|(k, _)| *k != pk);
        next.push((pk, name.replace('\n', " ")));
        let text: String = next.iter().map(|(k, n)| format!("{} {}\n", hex(k), n)).collect();
        let path = self.dir.join("trusted");
        let tmp = self.dir.join(format!(".trusted-{}", hex(&random32())));
        let mut file = create_private(&tmp).with_context(|| format!("cannot create {}", tmp.display()))?;
        let result = file.write_all(text.as_bytes());
        drop(file);
        if let Err(err) = result.and_then(|_| std::fs::rename(&tmp, &path)) {
            let _ = std::fs::remove_file(&tmp);
            return Err(err).with_context(|| format!("cannot write {}", path.display()));
        }
        *t = next;
        Ok(())
    }

    /// Runs the handshake after the client's SEC_HELLO; returns the ciphers and the device name.
    pub fn handshake(&self, rx: &mut Box<dyn Conn>, tx: &mut Box<dyn Conn>, hello: &[u8]) -> Result<(Cipher, Cipher, String, [u8; 32])> {
        if hello.len() < 65 || hello[0] != VERSION {
            bail!("unsupported secure handshake");
        }
        let c_static: [u8; 32] = hello[1..33].try_into().unwrap();
        let c_eph: [u8; 32] = hello[33..65].try_into().unwrap();
        let peer_name = String::from_utf8_lossy(&hello[65..]).into_owned();

        let eph_sk = random32();
        let eph_pk = public_key(&eph_sk);
        let n_h = random32();
        let mut commit = [0u8; 32];
        blake2b(&mut commit, &n_h);
        write_msg(&mut **tx, h2c::SEC_HELLO, &[&[VERSION], &self.pk, &eph_pk, &commit, self.name.as_bytes()])?;

        rx.set_read_timeout_conn(Some(HANDSHAKE_TIMEOUT))?;
        let (ty, n_c) = read_msg(&mut **rx)?;
        if ty != c2h::SEC_NONCE || n_c.len() != 32 {
            bail!("handshake: expected SEC_NONCE");
        }
        write_msg(&mut **tx, h2c::SEC_NONCE, &[&n_h])?;

        let (mut rx_c, mut tx_c, code) = derive_session(
            &c_static, &c_eph, (&self.sk, &self.pk), (&eph_sk, &eph_pk), &n_c, &n_h,
        );

        let known = self.trusted_name(&c_static).is_some();
        let accepted = known || self.ask(&peer_name, code);
        tx.write_all(&tx_c.seal(h2c::SEC_CONFIRM, &[&[accepted as u8]]))?;
        let (ty, p) = rx_c.open(read_frame(&mut **rx)?)?;
        if ty != c2h::SEC_CONFIRM || p.first() != Some(&1) {
            bail!("pairing declined on the iPad");
        }
        if !accepted {
            bail!("pairing declined on this computer");
        }
        if !known {
            self.trust(c_static, &peer_name)?;
            eprintln!("paired with '{peer_name}'");
        }
        Ok((tx_c, rx_c, peer_name, c_static))
    }

    fn ask(&self, peer: &str, code: u64) -> bool {
        let Ok(_guard) = PAIRING.try_lock() else {
            eprintln!("another pairing request is waiting for an answer");
            return false;
        };
        eprintln!("pairing request from '{peer}' — code {:03} {:03}; check that the iPad shows the same code", code / 1000, code % 1000);
        if self.auto_pair {
            return true;
        }
        if crate::platform::gui() {
            let ok = crate::platform::ask_pairing(peer, &format!("{:03} {:03}", code / 1000, code % 1000));
            eprintln!("pairing with '{peer}' {}", if ok { "accepted" } else { "declined" });
            return ok;
        }
        if !io::stdin().is_terminal() {
            eprintln!("not a terminal: run with --pair to accept new devices");
            return false;
        }
        eprint!("pair with '{peer}'? [y/N] ");
        let _ = io::stderr().flush();
        let mut line = String::new();
        io::stdin().read_line(&mut line).is_ok() && line.trim().eq_ignore_ascii_case("y")
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tcp_bytes_match_the_client() {
        let c_static = public_key(&[1; 32]);
        let c_eph = public_key(&[2; 32]);
        let h_static = public_key(&[3; 32]);
        let h_eph = public_key(&[4; 32]);
        let (mut rx, tx, code) = derive_session(
            &c_static, &c_eph, (&[3; 32], &h_static), (&[4; 32], &h_eph), &[5; 32], &[6; 32],
        );
        assert_eq!(hex(&rx.key), "ab1ab093317e2d80e7062971b4128183fcfd17b1042b44ad59762f2d91522f9d");
        assert_eq!(hex(&tx.key), "038cbafe163d4f39c7e587e4acb5be519693068ed904e553aac725ec28a242c9");
        assert_eq!(code, 315379);
        let mut sender = Cipher::new(&rx.key);
        for i in 0..3 {
            let body = sender.seal(0x21, &[b"hello"])[4..].to_vec();
            if i == 0 {
                assert_eq!(hex(&body), "e5989843a3a110e8c50df6d8e6fcd6e997ceb13a0929");
            }
            let (ty, payload) = rx.open(body).unwrap();
            assert_eq!(ty, 0x21);
            assert_eq!(&payload[..], b"hello");
        }
    }

    #[test]
    fn cipher_rejects_bad_tag_and_out_of_order_message() {
        let key = [7; 32];
        let mut tx = Cipher::new(&key);
        let mut first = tx.seal(42, &[b"frame"])[4..].to_vec();
        let second = tx.seal(42, &[b"frame"])[4..].to_vec();
        *first.last_mut().unwrap() ^= 1;
        assert!(Cipher::new(&key).open(first).is_err());
        assert!(Cipher::new(&key).open(second).is_err());
    }

    #[test]
    fn open_keeps_payload_in_place() {
        let key = [7; 32];
        let mut tx = Cipher::new(&key);
        let mut rx = Cipher::new(&key);
        for data in [b"frame".as_slice(), b""] {
            let body = tx.seal(42, &[data])[4..].to_vec();
            let start = body[1..].as_ptr();
            let (ty, payload) = rx.open(body).unwrap();
            assert_eq!(ty, 42);
            assert_eq!(&payload[..], data);
            assert_eq!(payload.as_ptr(), start);
        }
    }

    struct TestDir(PathBuf);

    impl TestDir {
        fn new() -> Self {
            let path = std::env::temp_dir().join(format!("ipd-test-{}", hex(&random32())));
            std::fs::create_dir(&path).unwrap();
            Self(path)
        }

        fn load(&self) -> Result<Security> {
            Security::load_from(self.0.clone(), Some("host".into()), false)
        }
    }

    impl Drop for TestDir {
        fn drop(&mut self) {
            std::fs::remove_dir_all(&self.0).unwrap();
        }
    }

    #[test]
    fn busy_pairing_rejects_another_request() {
        let dir = TestDir::new();
        let mut host = dir.load().unwrap();
        host.auto_pair = true;
        let guard = PAIRING.lock().unwrap();
        let accepted = host.ask("iPad", 123456);
        drop(guard);
        assert!(!accepted);
        assert!(host.ask("iPad", 123456));
    }

    #[test]
    fn unhex_requires_ascii_hex() {
        assert_eq!(unhex(&"aF".repeat(32)), Some([0xaf; 32]));
        assert_eq!(unhex("ab"), None);
        assert_eq!(unhex(&format!("aé{}", "0".repeat(61))), None);
        assert_eq!(unhex(&"+a".repeat(32)), None);
    }

    #[cfg(unix)]
    fn check_private(path: &std::path::Path) {
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(std::fs::metadata(path).unwrap().permissions().mode() & 0o777, 0o600);
    }

    #[test]
    fn identity_is_private_and_reused() {
        let dir = TestDir::new();
        let key = dir.load().unwrap().sk;
        let path = dir.0.join("identity");
        assert_eq!(std::fs::read_to_string(&path).unwrap(), hex(&key));
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            check_private(&path);
            std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o644)).unwrap();
        }
        assert_eq!(dir.load().unwrap().sk, key);
        #[cfg(unix)]
        check_private(&path);
    }

    /// an identity edited by hand may end with a newline: still the same key
    #[test]
    fn identity_with_a_trailing_newline_still_loads() {
        let dir = TestDir::new();
        std::fs::write(dir.0.join("identity"), format!("{}\n", "ab".repeat(32))).unwrap();
        assert_eq!(dir.load().unwrap().sk, [0xab; 32]);
    }

    #[test]
    fn invalid_identity_is_preserved() {
        let dir = TestDir::new();
        let path = dir.0.join("identity");
        for bytes in [b"broken".as_slice(), &[0xff]] {
            std::fs::write(&path, bytes).unwrap();
            let err = dir.load().err().expect("invalid identity accepted");
            assert!(err.to_string().contains(&path.display().to_string()));
            assert_eq!(std::fs::read(&path).unwrap(), bytes);
        }
    }

    #[test]
    fn trust_survives_reload() {
        let dir = TestDir::new();
        let key = [42; 32];
        dir.load().unwrap().trust(key, "iPad").unwrap();
        let path = dir.0.join("trusted");
        assert_eq!(std::fs::read_to_string(&path).unwrap(), format!("{} iPad\n", hex(&key)));
        #[cfg(unix)]
        check_private(&path);
        assert_eq!(dir.load().unwrap().trusted_name(&key).as_deref(), Some("iPad"));
    }

    #[test]
    fn failed_trust_does_not_authorize_device() {
        let dir = TestDir::new();
        let host = dir.load().unwrap();
        std::fs::create_dir(dir.0.join("trusted")).unwrap();
        let key = [42; 32];
        assert!(host.trust(key, "iPad").is_err());
        assert_eq!(host.trusted_name(&key), None);
        assert_eq!(std::fs::read_dir(&dir.0).unwrap().count(), 2);
    }

    /// client/tests/test_input.c seals the same body with ipd_seal_datagram and expects these bytes
    #[test]
    fn datagram_bytes_match_the_client() {
        let dg = seal_datagram(&[7u8; 32], 0x0102030405060708, b"\x21hello");
        let hex: String = dg.iter().map(|b| format!("{b:02x}")).collect();
        assert_eq!(hex, SEALED_HELLO);
    }
    const SEALED_HELLO: &str = "0102030405060708702d9ab17edbc1bc11e548406c00eda02a8bdd33720c";

    #[test]
    fn datagram_round_trip_and_tampering() {
        let key = [7u8; 32];
        let dg = seal_datagram(&key, 42, b"\x21hello");
        assert_eq!(open_datagram(&key, &dg), Some((42, b"\x21hello".to_vec())));
        let mut bad = dg.clone();
        bad[10] ^= 1;
        assert_eq!(open_datagram(&key, &bad), None);
        let mut wrong_seq = dg.clone();
        wrong_seq[7] ^= 1; // the seq is the nonce: a replay under another number fails
        assert_eq!(open_datagram(&key, &wrong_seq), None);
        assert_eq!(open_datagram(&[8u8; 32], &dg), None);
        assert_eq!(open_datagram(&key, &dg[..20]), None);
    }
}

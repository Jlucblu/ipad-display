//! Input from the client over UDP (network sessions), merged with what still comes over TCP.
//! See "UDP input" in PROTOCOL.md.
//!
//! Pointer moves ride UDP because one lost TCP segment holds every move behind it for a retransmission
//! (100–500 ms on the iPad's Wi-Fi): the cursor stalls, then jumps. A lost move does not matter, the next
//! one carries the newer position. Button presses must not get lost or doubled, so each has a number:
//! the client repeats its last presses in every datagram and also sends them over TCP; whichever copy
//! comes first is applied, the others are ignored. Over UDP a press applies only in turn; after a gap
//! the TCP copies fill it.
use crate::platform::{MouseButton, PointerAction};

/// Datagram bodies from the client.
pub const KIND_INPUT: u8 = 0x21;
pub const KIND_SHOWN: u8 = 0x22;
pub const KIND_NACK: u8 = 0x23;
/// u32 frame id · u32 client ms: the frame went to the display then (for clients told so by INPUT_UDP)
pub const KIND_SHOWN_AT: u8 = 0x24;

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Cmd {
    Pointer(PointerAction, MouseButton, f64, f64),
}

#[derive(Default)]
pub struct InputMerge {
    /// newest datagram seq whose position was applied
    last_seq: Option<u64>,
    /// number of the last press / release applied (None: none yet this session)
    applied: Option<u16>,
}

fn coord(b: &[u8]) -> f64 {
    u16::from_be_bytes([b[0], b[1]]) as f64 / 65535.0
}

fn button(b: u8) -> MouseButton {
    match b {
        1 => MouseButton::Right,
        2 => MouseButton::Middle,
        _ => MouseButton::Left,
    }
}

impl InputMerge {
    fn newer(&self, n: u16) -> bool {
        self.applied.is_none_or(|a| (n.wrapping_sub(a) as i16) > 0)
    }

    /// Over UDP only the very next press applies (a session's first is number 0). After a gap the
    /// missing one is still on its way over TCP, which brings every press in order: applying a later one
    /// now would lose it (a release before its press). And a client may still repeat presses from its
    /// previous session, which must not click again.
    fn next(&self, n: u16) -> bool {
        match self.applied {
            None => n == 0,
            Some(a) => n == a.wrapping_add(1),
        }
    }

    /// An INPUT body (after the kind byte): u16 x · u16 y · u32 client ms · u8 n ·
    /// n × (u16 number · u8 action (1 down, 2 up) · u8 button · u16 x · u16 y), oldest first.
    /// Returns the client's send time for the touch-path meter when the position was new.
    pub fn datagram(&mut self, seq: u64, p: &[u8], out: &mut Vec<Cmd>) -> Option<u32> {
        if p.len() < 9 {
            return None;
        }
        let n = p[8] as usize;
        let presses = p.get(9..9 + 8 * n)?;
        // presses first: they carry their own position, and a late datagram may still bring one
        for t in presses.as_chunks::<8>().0 {
            let num = u16::from_be_bytes([t[0], t[1]]);
            let action = match t[2] {
                1 => PointerAction::Down,
                2 => PointerAction::Up,
                _ => continue,
            };
            if self.next(num) {
                self.applied = Some(num);
                out.push(Cmd::Pointer(action, button(t[3]), coord(&t[4..6]), coord(&t[6..8])));
            }
        }
        if self.last_seq.is_some_and(|s| seq <= s) {
            return None; // reordered or repeated: an older position
        }
        self.last_seq = Some(seq);
        out.push(Cmd::Pointer(PointerAction::Move, MouseButton::Left, coord(&p[0..2]), coord(&p[2..4])));
        Some(u32::from_be_bytes([p[4], p[5], p[6], p[7]]))
    }

    /// A POINTER over TCP; `number` is the press number newer clients append. False: already applied.
    pub fn tcp(&mut self, action: PointerAction, number: Option<u16>) -> bool {
        match (action, number) {
            (PointerAction::Move, _) | (_, None) => true,
            (_, Some(n)) => {
                if !self.newer(n) {
                    return false;
                }
                self.applied = Some(n);
                true
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use MouseButton::*;
    use PointerAction::*;

    /// x, y in 0..=65535; presses as (number, action 1/2, button, x, y)
    fn body(x: u16, y: u16, ms: u32, presses: &[(u16, u8, u8, u16, u16)]) -> Vec<u8> {
        let mut b = Vec::new();
        b.extend_from_slice(&x.to_be_bytes());
        b.extend_from_slice(&y.to_be_bytes());
        b.extend_from_slice(&ms.to_be_bytes());
        b.push(presses.len() as u8);
        for &(n, a, btn, px, py) in presses {
            b.extend_from_slice(&n.to_be_bytes());
            b.push(a);
            b.push(btn);
            b.extend_from_slice(&px.to_be_bytes());
            b.extend_from_slice(&py.to_be_bytes());
        }
        b
    }

    fn run(m: &mut InputMerge, seq: u64, b: &[u8]) -> Vec<Cmd> {
        let mut out = Vec::new();
        m.datagram(seq, b, &mut out);
        out
    }

    /// the bytes client/tests/test_input.c checks the iPad writes
    #[test]
    fn client_layout() {
        let b = [0xFF, 0xFF, 0x80, 0x00, 0x01, 0x02, 0x03, 0x04, 1, 0x00, 0x07, 1, 1, 0x01, 0x02, 0x03, 0x04];
        let mut m = InputMerge::default();
        assert!(m.tcp(Up, Some(6)));
        let mut out = Vec::new();
        assert_eq!(m.datagram(1, &b, &mut out), Some(0x01020304));
        assert_eq!(
            out,
            vec![
                Cmd::Pointer(Down, Right, 0x0102 as f64 / 65535.0, 0x0304 as f64 / 65535.0),
                Cmd::Pointer(Move, Left, 1.0, 0x8000 as f64 / 65535.0),
            ]
        );
        assert!(!m.tcp(Down, Some(7)));
    }

    #[test]
    fn moves_in_order() {
        let mut m = InputMerge::default();
        let mut out = Vec::new();
        assert_eq!(m.datagram(1, &body(0, 65535, 77, &[]), &mut out), Some(77));
        assert_eq!(out, vec![Cmd::Pointer(Move, Left, 0.0, 1.0)]);
    }

    #[test]
    fn late_and_repeated_moves_are_dropped() {
        let mut m = InputMerge::default();
        assert_eq!(run(&mut m, 5, &body(100, 100, 0, &[])).len(), 1);
        assert!(run(&mut m, 4, &body(50, 50, 0, &[])).is_empty()); // overtaken
        assert!(run(&mut m, 5, &body(100, 100, 0, &[])).is_empty()); // replayed
        assert_eq!(run(&mut m, 6, &body(200, 200, 0, &[])).len(), 1);
    }

    #[test]
    fn a_press_repeated_in_later_datagrams_is_applied_once() {
        let mut m = InputMerge::default();
        let down = (0, 1, 0, 10, 20);
        let first = run(&mut m, 1, &body(10, 20, 0, &[down]));
        assert_eq!(first[0], Cmd::Pointer(Down, Left, 10.0 / 65535.0, 20.0 / 65535.0));
        assert_eq!(first.len(), 2); // the press, then the position
        let again = run(&mut m, 2, &body(30, 40, 0, &[down]));
        assert_eq!(again.len(), 1); // only the move
        assert!(matches!(again[0], Cmd::Pointer(Move, ..)));
    }

    #[test]
    fn a_lost_datagram_does_not_lose_the_click() {
        let mut m = InputMerge::default();
        // the datagrams with the press (1) and release (2) were lost; a later one still lists both
        let out = run(&mut m, 9, &body(5, 5, 0, &[(0, 1, 1, 5, 5), (1, 2, 1, 5, 5)]));
        assert_eq!(
            out[..2],
            [Cmd::Pointer(Down, Right, 5.0 / 65535.0, 5.0 / 65535.0), Cmd::Pointer(Up, Right, 5.0 / 65535.0, 5.0 / 65535.0)]
        );
    }

    #[test]
    fn a_late_datagram_still_brings_a_press_but_not_its_position() {
        let mut m = InputMerge::default();
        run(&mut m, 10, &body(500, 500, 0, &[]));
        let out = run(&mut m, 8, &body(100, 100, 0, &[(0, 1, 0, 100, 100)]));
        assert_eq!(out, vec![Cmd::Pointer(Down, Left, 100.0 / 65535.0, 100.0 / 65535.0)]);
    }

    #[test]
    fn tcp_copy_after_udp_is_ignored_and_the_other_way_round() {
        let mut m = InputMerge::default();
        assert!(m.tcp(Up, Some(6)));
        run(&mut m, 1, &body(0, 0, 0, &[(7, 1, 0, 0, 0)]));
        assert!(!m.tcp(Down, Some(7))); // UDP was first
        assert!(m.tcp(Up, Some(8))); // TCP first this time
        assert_eq!(run(&mut m, 2, &body(0, 0, 0, &[(7, 1, 0, 0, 0), (8, 2, 0, 0, 0)])).len(), 1); // just the move
    }

    #[test]
    fn older_clients_over_tcp_are_never_filtered() {
        let mut m = InputMerge::default();
        assert!(m.tcp(Down, None));
        assert!(m.tcp(Down, None));
        assert!(m.tcp(Move, Some(3)));
    }

    #[test]
    fn press_numbers_wrap() {
        let mut m = InputMerge::default();
        assert!(m.tcp(Down, Some(65535)));
        assert!(m.tcp(Up, Some(0)));
        assert!(!m.tcp(Up, Some(65535)));
    }

    /// a press over UDP applies only as the next number; one after a gap waits for TCP, which brings
    /// every press in order
    #[test]
    fn a_press_after_a_gap_waits_for_tcp() {
        let mut m = InputMerge::default();
        assert!(m.tcp(Up, Some(10)));
        // 11 was lost with its datagrams (more than the client repeats); 12 and 13 arrive over UDP
        assert_eq!(run(&mut m, 1, &body(0, 0, 0, &[(12, 1, 0, 0, 0), (13, 2, 0, 0, 0)])).len(), 1); // just the move
        assert!(m.tcp(Down, Some(11)));
        assert!(m.tcp(Down, Some(12)));
        // UDP may go on from here
        let out = run(&mut m, 2, &body(0, 0, 0, &[(12, 1, 0, 0, 0), (13, 2, 0, 0, 0)]));
        assert_eq!(out[0], Cmd::Pointer(Up, Left, 0.0, 0.0));
        assert!(!m.tcp(Up, Some(13)));
    }

    /// presses a client still repeats from its previous session must not click again in this one
    #[test]
    fn presses_left_from_a_previous_session_are_not_replayed() {
        let mut m = InputMerge::default();
        assert_eq!(run(&mut m, 1, &body(0, 0, 0, &[(57, 1, 0, 9, 9), (58, 2, 0, 9, 9)])).len(), 1);
        // the session's first press comes over TCP (an older client numbers on), UDP follows on from it
        assert!(m.tcp(Down, Some(59)));
        let out = run(&mut m, 2, &body(0, 0, 0, &[(58, 2, 0, 9, 9), (59, 1, 0, 0, 0), (60, 2, 0, 0, 0)]));
        assert_eq!(out.len(), 2);
        assert_eq!(out[0], Cmd::Pointer(Up, Left, 0.0, 0.0));
    }

    #[test]
    fn malformed_bodies_do_nothing() {
        let mut m = InputMerge::default();
        for b in [vec![], vec![0; 8], body(1, 1, 0, &[(1, 1, 0, 0, 0)])[..12].to_vec()] {
            let mut out = Vec::new();
            assert_eq!(m.datagram(1, &b, &mut out), None);
            assert!(out.is_empty());
        }
        // unknown action: skipped, the move still applies
        assert_eq!(run(&mut m, 2, &body(1, 1, 0, &[(1, 9, 0, 0, 0)])).len(), 1);
    }
}

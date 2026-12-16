//! Measures the touch path, one window (a second) at a time: how evenly pointer moves arrive from the
//! client (Wi-Fi can bunch uplink packets, which makes the cursor jump) and how long the computer takes
//! to show a move in a captured frame. With the frame latency (capture → shown) this splits the
//! "finger → cursor on the iPad" delay into its parts.

/// One window of pointer moves; `None` from `take` when there were none.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct InputWindow {
    pub moves: u32,
    /// longest pause between two moves arriving, ms
    pub max_gap_ms: f64,
    /// how much later than the fastest move of the window a move arrived (p95), ms: the uplink's
    /// queueing and bunching; needs the client's send time (0 without it)
    pub uplink_p95_ms: f64,
    /// from a move arriving to the capture of the next frame (median), ms: cursor update + compositor
    pub to_capture_ms: f64,
    /// from the client sending a move to the client handing the first frame that shows it to its display
    /// (median), on the client's clock: uplink + computer + encode + transfer; 0 without client times
    pub to_shown_ms: f64,
}

#[derive(Default)]
pub struct InputMeter {
    moves: u32,
    last_arrival_us: Option<u64>,
    max_gap_us: u64,
    /// arrival (host µs) − sent (client ms → µs), wrapping: only differences within the window matter
    delays: Vec<i64>,
    /// the client's last clock reading and the same moment unwrapped, ms
    sent: Option<(u32, i64)>,
    /// the first move not yet seen in a captured frame, and its client send time
    pending_since_us: Option<u64>,
    pending_sent_ms: Option<u32>,
    to_capture: Vec<u64>,
    /// frames that show a move (frame id → the move's client send time), until the client reports them shown
    showing: Vec<(u32, u32)>,
    to_shown: Vec<u32>,
}

impl InputMeter {
    /// A pointer move arrived at `arrival_us` (host clock); `sent_ms` is the client's clock if it sent one.
    pub fn on_move(&mut self, arrival_us: u64, sent_ms: Option<u32>) {
        self.moves += 1;
        if let Some(prev) = self.last_arrival_us {
            self.max_gap_us = self.max_gap_us.max(arrival_us.saturating_sub(prev));
        }
        self.last_arrival_us = Some(arrival_us);
        if let Some(ms) = sent_ms {
            // the client's millisecond clock wraps every ~49 days: follow it by differences
            let unwrapped = match self.sent {
                Some((last, at)) => at + ms.wrapping_sub(last) as i32 as i64,
                None => ms as i64,
            };
            self.sent = Some((ms, unwrapped));
            self.delays.push(arrival_us as i64 - unwrapped * 1000);
        }
        if self.pending_since_us.is_none() {
            self.pending_since_us = Some(arrival_us);
            self.pending_sent_ms = sent_ms;
        }
    }

    /// Frame `frame_id`, captured at `capture_us`, went out: it shows every move that arrived before it.
    pub fn on_frame(&mut self, capture_us: u64, frame_id: u32) {
        if let Some(since) = self.pending_since_us {
            if capture_us >= since {
                self.to_capture.push(capture_us - since);
                self.pending_since_us = None;
                if let Some(sent) = self.pending_sent_ms.take() {
                    if self.showing.len() >= 32 {
                        self.showing.remove(0); // never reported (lost, or an old client)
                    }
                    self.showing.push((frame_id, sent));
                }
            }
        }
    }

    /// The client handed frame `frame_id` to its display at `shown_ms` (its clock).
    pub fn on_shown(&mut self, frame_id: u32, shown_ms: u32) {
        if let Some(i) = self.showing.iter().position(|&(id, _)| id == frame_id) {
            let (_, sent) = self.showing.remove(i);
            let d = shown_ms.wrapping_sub(sent);
            if d < 5_000 {
                self.to_shown.push(d);
            }
        }
    }

    /// Ends the window. The gap clock carries over, so a pause across the boundary still counts.
    pub fn take(&mut self) -> Option<InputWindow> {
        if self.moves == 0 {
            return None;
        }
        let uplink_p95_ms = if self.delays.is_empty() {
            0.0
        } else {
            self.delays.sort_unstable();
            let min = self.delays[0];
            (self.delays[self.delays.len() * 95 / 100] - min) as f64 / 1000.0
        };
        self.to_capture.sort_unstable();
        let to_capture_ms = self.to_capture.get(self.to_capture.len() / 2).copied().unwrap_or(0) as f64 / 1000.0;
        self.to_shown.sort_unstable();
        let to_shown_ms = self.to_shown.get(self.to_shown.len() / 2).copied().unwrap_or(0) as f64;
        let w = InputWindow { moves: self.moves, max_gap_ms: self.max_gap_us as f64 / 1000.0, uplink_p95_ms, to_capture_ms, to_shown_ms };
        self.moves = 0;
        self.max_gap_us = 0;
        self.delays.clear();
        self.to_capture.clear();
        self.to_shown.clear();
        Some(w)
    }

    /// The finger was lifted: the next touch starts a new gap clock.
    pub fn on_release(&mut self) {
        self.last_arrival_us = None;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn nothing_without_moves() {
        let mut m = InputMeter::default();
        m.on_frame(1000, 1);
        assert_eq!(m.take(), None);
    }

    #[test]
    fn even_moves_from_a_steady_link() {
        let mut m = InputMeter::default();
        // 60 moves 16 ms apart, each taking 3 ms over the air (client clock 500 s behind the host's)
        for i in 0..60u64 {
            let sent_ms = 10_000 + (i * 16) as u32;
            m.on_move(510_003_000 + i * 16_000, Some(sent_ms));
            m.on_frame(510_003_000 + i * 16_000 + 9_000, i as u32); // captured 9 ms later
        }
        let w = m.take().unwrap();
        assert_eq!(w.moves, 60);
        assert_eq!(w.max_gap_ms, 16.0);
        assert_eq!(w.uplink_p95_ms, 0.0);
        assert_eq!(w.to_capture_ms, 9.0);
    }

    #[test]
    fn bunched_uplink_shows_as_gap_and_spread() {
        let mut m = InputMeter::default();
        // sent every 16 ms, but the radio holds them and lets four out at once every 64 ms
        for i in 0..40u64 {
            let sent = i * 16_000;
            let arrival = (i / 4 + 1) * 64_000 + i; // the four of a bunch 1 µs apart
            m.on_move(arrival, Some((sent / 1000) as u32));
        }
        let w = m.take().unwrap();
        assert!(w.max_gap_ms >= 63.0, "{w:?}");
        assert!(w.uplink_p95_ms >= 47.0, "{w:?}"); // the first of a bunch waited 48 ms longer than the last
    }

    #[test]
    fn one_capture_covers_several_moves() {
        let mut m = InputMeter::default();
        m.on_move(1_000_000, None);
        m.on_move(1_004_000, None);
        m.on_frame(999_000, 1); // captured before the moves: does not show them
        m.on_frame(1_020_000, 2); // shows both: counted once, from the first
        m.on_move(1_030_000, None);
        m.on_frame(1_035_000, 3);
        let w = m.take().unwrap();
        assert_eq!(w.to_capture_ms, 20.0); // median of [5, 20]: the upper one
        assert_eq!(w.uplink_p95_ms, 0.0); // no client clock
    }

    #[test]
    fn client_clock_wraps() {
        let mut m = InputMeter::default();
        m.on_move(5_000_000, Some(u32::MAX));
        m.on_move(5_016_000, Some(15)); // wrapped: 16 ms later on the client too
        let w = m.take().unwrap();
        assert!(w.uplink_p95_ms < 1.0, "{w:?}");
    }

    /// The whole path on the client's own clock: the move was sent at 10 000 ms, the first frame showing it
    /// went to the iPad's display at 10 031 ms → 31 ms, no clock sync needed.
    #[test]
    fn touch_to_shown_on_the_client_clock() {
        let mut m = InputMeter::default();
        m.on_move(900_000_000, Some(10_000));
        m.on_frame(900_009_000, 41); // frame 41 shows it
        m.on_move(900_016_000, Some(10_016)); // a later move, shown by frame 42
        m.on_frame(900_025_000, 42);
        m.on_shown(40, 10_005); // shows no move
        m.on_shown(41, 10_031);
        m.on_shown(42, 10_051);
        m.on_shown(41, 10_090); // a repeat does not count twice
        let w = m.take().unwrap();
        assert_eq!(w.to_shown_ms, 35.0); // median of [31, 35]: the upper one
    }

    #[test]
    fn touch_to_shown_without_client_times() {
        let mut m = InputMeter::default();
        m.on_move(1_000_000, None); // an old client: no send time
        m.on_frame(1_009_000, 7);
        m.on_shown(7, 123);
        m.on_move(2_000_000, Some(u32::MAX - 5)); // the client clock wraps in between
        m.on_frame(2_009_000, 8);
        m.on_shown(8, 20);
        assert_eq!(m.take().unwrap().to_shown_ms, 26.0);
        m.on_move(3_000_000, Some(500));
        m.on_frame(3_009_000, 9);
        m.on_shown(9, 400); // earlier than the move: nonsense, ignored
        assert_eq!(m.take().unwrap().to_shown_ms, 0.0);
    }

    #[test]
    fn a_lifted_finger_is_not_a_gap() {
        let mut m = InputMeter::default();
        m.on_move(1_000_000, None);
        m.on_release();
        m.on_move(3_000_000, None);
        assert_eq!(m.take().unwrap().max_gap_ms, 0.0);
    }
}

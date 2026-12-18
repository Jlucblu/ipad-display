//! Opus for system audio (see AUDIO_CONFIG in PROTOCOL.md): ~96 kbit/s instead of 1.5 Mbit/s of PCM,
//! which on the iPad's Wi-Fi was about 40 % of the air time. libopus is vendored in third_party/opus and
//! built by build.rs, the same code on every host and on the iPad.
use std::os::raw::{c_int, c_void};

extern "C" {
    fn opus_encoder_create(fs: i32, channels: c_int, application: c_int, error: *mut c_int) -> *mut c_void;
    fn opus_encoder_destroy(st: *mut c_void);
    fn opus_encode(st: *mut c_void, pcm: *const i16, frame_size: c_int, data: *mut u8, max_bytes: i32) -> i32;
    fn opus_encoder_ctl(st: *mut c_void, request: c_int, ...) -> c_int;
}

/// CELT only, the lowest delay Opus has (2.5 ms look-ahead)
const OPUS_APPLICATION_RESTRICTED_LOWDELAY: c_int = 2051;
const OPUS_SET_BITRATE_REQUEST: c_int = 4002;
const OPUS_SET_COMPLEXITY_REQUEST: c_int = 4010;

/// Codec byte of AUDIO_CONFIG.
pub const CODEC_PCM: u8 = 0;
pub const CODEC_OPUS: u8 = 1;

/// Encodes interleaved s16 PCM into one Opus packet per 10 ms.
pub struct OpusEnc {
    st: *mut c_void,
    channels: usize,
    frame: usize,
    buf: Vec<i16>,
}

// the encoder state is used by one thread at a time (the audio loop)
unsafe impl Send for OpusEnc {}

impl OpusEnc {
    /// None for a format Opus does not take (the session then sends PCM).
    pub fn new(rate: u32, channels: u8) -> Option<Self> {
        if ![8000, 12000, 16000, 24000, 48000].contains(&rate) || !(1..=2).contains(&channels) {
            return None;
        }
        let mut err = 0;
        let st = unsafe { opus_encoder_create(rate as i32, channels as c_int, OPUS_APPLICATION_RESTRICTED_LOWDELAY, &mut err) };
        if st.is_null() || err != 0 {
            return None;
        }
        unsafe {
            opus_encoder_ctl(st, OPUS_SET_BITRATE_REQUEST, 48_000 * channels as c_int);
            opus_encoder_ctl(st, OPUS_SET_COMPLEXITY_REQUEST, 5 as c_int);
        }
        Some(OpusEnc { st, channels: channels as usize, frame: rate as usize / 100, buf: Vec::new() })
    }

    /// Takes PCM as it arrives (s16 little-endian, interleaved); returns the packets now complete.
    pub fn push(&mut self, pcm_le: &[u8]) -> Vec<Vec<u8>> {
        self.buf.extend(pcm_le.as_chunks::<2>().0.iter().copied().map(i16::from_le_bytes));
        let step = self.frame * self.channels;
        let mut out = Vec::new();
        let mut used = 0;
        while self.buf.len() - used >= step {
            let mut pkt = vec![0u8; 1500];
            let n = unsafe { opus_encode(self.st, self.buf[used..].as_ptr(), self.frame as c_int, pkt.as_mut_ptr(), pkt.len() as i32) };
            used += step;
            if n > 0 {
                pkt.truncate(n as usize);
                out.push(pkt);
            }
        }
        self.buf.drain(..used);
        out
    }
}

impl Drop for OpusEnc {
    fn drop(&mut self) {
        unsafe { opus_encoder_destroy(self.st) };
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    extern "C" {
        fn opus_decoder_create(fs: i32, channels: c_int, error: *mut c_int) -> *mut c_void;
        fn opus_decoder_destroy(st: *mut c_void);
        fn opus_decode(st: *mut c_void, data: *const u8, len: i32, pcm: *mut i16, frame_size: c_int, fec: c_int) -> c_int;
    }

    fn sine(rate: u32, channels: usize, ms: usize, hz: f64) -> Vec<u8> {
        let n = rate as usize * ms / 1000;
        let mut out = Vec::new();
        for i in 0..n {
            let v = ((i as f64 * hz * 2.0 * std::f64::consts::PI / rate as f64).sin() * 12000.0) as i16;
            for _ in 0..channels {
                out.extend_from_slice(&v.to_le_bytes());
            }
        }
        out
    }

    /// Broadband sound (noise stands in for music): the bitrate the encoder really uses, and whether the
    /// treble survives. A band-limited codec ("a cheap speaker") loses most of the high-frequency energy;
    /// the first difference of a signal is a crude high-pass filter.
    #[test]
    fn full_band_at_the_set_bitrate() {
        let (rate, ch) = (48000u32, 2usize);
        let mut x: u32 = 1;
        let mut pcm = Vec::new();
        for _ in 0..rate as usize {
            x ^= x << 13;
            x ^= x >> 17;
            x ^= x << 5;
            let v = ((x as i32 >> 20) as i16).to_le_bytes(); // ±2048: noise at a moderate level
            for _ in 0..ch {
                pcm.extend_from_slice(&v);
            }
        }
        let mut e = OpusEnc::new(rate, ch as u8).unwrap();
        let pkts = e.push(&pcm);
        let kbps = pkts.iter().map(|p| p.len()).sum::<usize>() as f64 * 8.0 / 1000.0; // one second
        let mut err = 0;
        let d = unsafe { opus_decoder_create(rate as i32, ch as c_int, &mut err) };
        let mut out: Vec<f64> = Vec::new();
        for p in &pkts {
            let mut f = vec![0i16; 480 * ch];
            unsafe { opus_decode(d, p.as_ptr(), p.len() as i32, f.as_mut_ptr(), 480, 0) };
            out.extend(f.chunks_exact(ch).map(|s| s[0] as f64));
        }
        unsafe { opus_decoder_destroy(d) };
        let input: Vec<f64> = pcm.chunks_exact(2 * ch).map(|b| i16::from_le_bytes([b[0], b[1]]) as f64).collect();
        let treble = |s: &[f64]| {
            let e: f64 = s.iter().map(|v| v * v).sum();
            let d: f64 = s.windows(2).map(|w| (w[1] - w[0]).powi(2)).sum();
            d / e
        };
        let (ti, to) = (treble(&input[4800..]), treble(&out[4800..]));
        eprintln!("Opus: {kbps:.0} kbit/s, treble ratio in {ti:.2} out {to:.2}");
        assert!((70.0..=130.0).contains(&kbps), "{kbps:.0} kbit/s");
        assert!(to > ti * 0.75, "treble lost: {to:.2} vs {ti:.2}");
    }

    #[test]
    fn formats_opus_does_not_take_fall_back_to_pcm() {
        assert!(OpusEnc::new(44100, 2).is_none());
        assert!(OpusEnc::new(48000, 6).is_none());
        assert!(OpusEnc::new(48000, 2).is_some());
    }

    #[test]
    fn one_packet_per_10_ms_and_the_rest_is_kept() {
        let mut e = OpusEnc::new(48000, 2).unwrap();
        let pcm = sine(48000, 2, 25, 440.0);
        let seven = 48 * 7 * 4; // bytes for 7 ms of stereo s16
        assert_eq!(e.push(&pcm[..seven]).len(), 0);
        assert_eq!(e.push(&pcm[seven..seven + 48 * 5 * 4]).len(), 1); // 12 ms in: one packet, 2 ms kept
        assert_eq!(e.push(&pcm[seven + 48 * 5 * 4..]).len(), 1); // 25 ms in: two packets, 5 ms kept
        assert_eq!(e.buf.len(), 48 * 5 * 2);
    }

    #[test]
    fn a_tone_survives_the_round_trip_at_a_fraction_of_the_size() {
        let (rate, ch) = (48000u32, 2usize);
        let pcm = sine(rate, ch, 500, 1000.0);
        let mut e = OpusEnc::new(rate, ch as u8).unwrap();
        let pkts = e.push(&pcm);
        assert_eq!(pkts.len(), 50);
        let bytes: usize = pkts.iter().map(|p| p.len()).sum();
        assert!(bytes * 8 < pcm.len(), "{bytes} bytes of Opus for {} of PCM", pcm.len()); // < 1/8 of the size
        let mut err = 0;
        let d = unsafe { opus_decoder_create(rate as i32, ch as c_int, &mut err) };
        let mut out: Vec<i16> = Vec::new();
        for p in &pkts {
            let mut frame = vec![0i16; 480 * ch];
            let n = unsafe { opus_decode(d, p.as_ptr(), p.len() as i32, frame.as_mut_ptr(), 480, 0) };
            assert_eq!(n, 480);
            out.extend_from_slice(&frame);
        }
        unsafe { opus_decoder_destroy(d) };
        // left channel, past the start-up; the codec delays the signal a little: best alignment within 10 ms
        let input: Vec<f64> = pcm.as_chunks::<4>().0.iter().map(|b| i16::from_le_bytes([b[0], b[1]]) as f64).collect();
        let output: Vec<f64> = out.as_chunks::<2>().0.iter().map(|s| s[0] as f64).collect();
        let best = (0..480)
            .map(|lag| {
                let (a, b) = (&input[2400..20000], &output[2400 + lag..20000 + lag]);
                let dot: f64 = a.iter().zip(b).map(|(x, y)| x * y).sum();
                let na: f64 = a.iter().map(|x| x * x).sum::<f64>().sqrt();
                let nb: f64 = b.iter().map(|x| x * x).sum::<f64>().sqrt();
                dot / (na * nb)
            })
            .fold(0.0, f64::max);
        assert!(best > 0.98, "correlation {best}");
    }
}

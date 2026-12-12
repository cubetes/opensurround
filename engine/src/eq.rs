//! Per-speaker tone matching: ten one-octave peaking cuts, per channel, cut only.
use std::f64::consts::TAU;

pub const EQ_BANDS: usize = 10;
pub const EQ_FREQS: [f32; EQ_BANDS] = [31.5, 63.0, 125.0, 250.0, 500.0, 1000.0, 2000.0, 4000.0, 8000.0, 16000.0];
pub const EQ_Q: f32 = 1.41; // one octave wide peaking filters (RBJ cookbook)

/// `Eq::words` length: the active band count, then the coefficients.
pub(crate) const EQ_WORDS: usize = 1 + EQ_BANDS * 5;

/// Cascade of EQ_BANDS biquads × 2 channels, transposed direct form II.
/// f64 inside: in f32 a 31.5 Hz band at 48 kHz errs by -78 dBFS; f64 costs the same on Apple silicon.
// lean: minimum-phase EQ shifts phase up to ±37° at −12 dB near a band; linear-phase FIR if phantom images smear
#[derive(Clone, Copy)]
pub struct Eq {
    rate: f64,
    n: usize,                // active bands, packed first in `c`
    c: [[f64; 5]; EQ_BANDS], // b0 b1 b2 a1 a2, divided by a0
    z: [[[f64; 2]; 2]; EQ_BANDS], // per band: z1 [left, right], z2 [left, right]
}

impl Eq {
    pub fn new(rate: f64) -> Eq {
        Eq { rate, n: 0, c: [[0.0; 5]; EQ_BANDS], z: [[[0.0; 2]; 2]; EQ_BANDS] }
    }

    /// Each gain clamped −12…0 (NaN → 0). Bands at 0 dB or above 0.45·rate are left out, so a flat
    /// curve costs nothing. Clears the filter state.
    pub fn set_gains_db(&mut self, gains: &[f32; EQ_BANDS]) {
        *self = Eq::new(self.rate);
        for (&f, &g) in EQ_FREQS.iter().zip(gains) {
            let g = if g < 0.0 { g.max(-12.0) } else { 0.0 }; // boosts and NaN → 0
            if g < 0.0 && (f as f64) < 0.45 * self.rate {
                self.c[self.n] = peaking(f as f64 / self.rate, g as f64);
                self.n += 1;
            }
        }
    }

    /// In place on interleaved stereo; no allocation. A sample that is not finite or beyond ±1e6 counts as 0.
    pub fn process(&mut self, stereo: &mut [f32]) {
        if self.n == 0 {
            return;
        }
        let (c, z) = (&self.c[..self.n], &mut self.z[..self.n]);
        // Frame by frame through every band: each band's recursion is a serial chain, and interleaving
        // the bands lets them run side by side instead of one after another.
        for f in stereo.chunks_exact_mut(2) {
            let mut v = [f[0], f[1]].map(|v| if v.abs() <= 1e6 { v } else { 0.0 });
            for (k, (&[b0, b1, b2, a1, a2], z)) in c.iter().zip(z.iter_mut()).enumerate() {
                // A DC far below hearing enters the first band and passes them all (a peaking filter's
                // gain at DC is 1), so decaying filter state never reaches the denormal range.
                let dc = if k == 0 { 1e-20 } else { 0.0 };
                let x = v.map(|v| v as f64 + dc);
                let o: [f64; 2] = std::array::from_fn(|i| b0 * x[i] + z[0][i]);
                z[0] = std::array::from_fn(|i| b1 * x[i] - a1 * o[i] + z[1][i]);
                z[1] = std::array::from_fn(|i| b2 * x[i] - a2 * o[i]);
                v = o.map(|o| o as f32);
            }
            (f[0], f[1]) = (v[0], v[1]);
        }
    }

    /// The coefficients as seqlock words: the active count, then the coefficients. All zero when flat.
    pub(crate) fn words(&self) -> [u64; EQ_WORDS] {
        let c = self.c.as_flattened();
        std::array::from_fn(|i| if i == 0 { self.n as u64 } else { c[i - 1].to_bits() })
    }

    /// A filter with these coefficients and clear state. No allocation. It does not know its rate,
    /// so set_gains_db on it would bypass every band.
    pub(crate) fn from_words(w: &[u64; EQ_WORDS]) -> Eq {
        let mut e = Eq::new(0.0);
        e.n = (w[0] as usize).min(EQ_BANDS);
        for (i, v) in e.c.as_flattened_mut().iter_mut().enumerate() {
            *v = f64::from_bits(w[1 + i]);
        }
        e
    }
}

/// The level in dB of the whole cascade at each band centre for these gains, at 48 kHz: what the
/// overlapping bands really do. Control thread.
// lean: gain model evaluated at 48 kHz; pass the device rate if 44.1 kHz devices show > 1 dB error at 16 kHz
pub(crate) fn response_db(gains: &[f32; EQ_BANDS]) -> [f32; EQ_BANDS] {
    let mut eq = Eq::new(48000.0);
    eq.set_gains_db(gains);
    EQ_FREQS.map(|f| {
        let w = TAU * f as f64 / 48000.0;
        let (s1, c1, s2, c2) = (w.sin(), w.cos(), (2.0 * w).sin(), (2.0 * w).cos());
        // |b0 + b1·z⁻¹ + b2·z⁻²|² over |1 + a1·z⁻¹ + a2·z⁻²|², z = e^{iw}
        let p: f64 = eq.c[..eq.n]
            .iter()
            .map(|[b0, b1, b2, a1, a2]| {
                ((b0 + b1 * c1 + b2 * c2).powi(2) + (b1 * s1 + b2 * s2).powi(2))
                    / ((1.0 + a1 * c1 + a2 * c2).powi(2) + (a1 * s1 + a2 * s2).powi(2))
            })
            .product();
        (10.0 * p.log10()) as f32
    })
}

/// RBJ peaking biquad at `f` cycles per sample, `db` gain, Q = EQ_Q: b0 b1 b2 a1 a2 divided by a0.
fn peaking(f: f64, db: f64) -> [f64; 5] {
    let a = 10f64.powf(db / 40.0);
    let (s, c) = (TAU * f).sin_cos();
    let al = s / (2.0 * EQ_Q as f64);
    let a0 = 1.0 + al / a;
    [(1.0 + al * a) / a0, -2.0 * c / a0, (1.0 - al * a) / a0, -2.0 * c / a0, (1.0 - al / a) / a0]
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{Duration, Instant};

    /// Interleaved stereo sine, both channels, amplitude `a`.
    fn sine(f: f64, a: f64, rate: f64, frames: usize) -> Vec<f32> {
        (0..frames).flat_map(|i| [(a * (TAU * f * i as f64 / rate).sin()) as f32; 2]).collect()
    }

    /// Interleaved stereo white noise in -0.5..0.5, different on each channel.
    fn noise(frames: usize) -> Vec<f32> {
        let mut x = 0x9E37_79B9_7F4A_7C15u64;
        (0..2 * frames)
            .map(|_| {
                x ^= x << 13;
                x ^= x >> 7;
                x ^= x << 17;
                (x >> 40) as f32 / (1u64 << 24) as f32 - 0.5
            })
            .collect()
    }

    fn rms(x: &[f32]) -> f64 {
        (x.iter().map(|v| (*v as f64).powi(2)).sum::<f64>() / x.len() as f64).sqrt()
    }

    fn run(gains: &[f32; EQ_BANDS], rate: f64, x: &[f32]) -> Vec<f32> {
        let mut eq = Eq::new(rate);
        eq.set_gains_db(gains);
        let mut y = x.to_vec();
        eq.process(&mut y);
        y
    }

    /// Level change in dB of a 1 s sine at `f`, measured over its second half.
    fn change_db(gains: &[f32; EQ_BANDS], rate: f64, f: f64) -> f64 {
        let x = sine(f, 0.5, rate, rate as usize);
        let y = run(gains, rate, &x);
        20.0 * (rms(&y[x.len() / 2..]) / rms(&x[x.len() / 2..])).log10()
    }

    fn band(b: usize, db: f32) -> [f32; EQ_BANDS] {
        let mut g = [0.0; EQ_BANDS];
        g[b] = db;
        g
    }

    #[test]
    fn flat_gains_are_identity() {
        let x = noise(48_000);
        let mut set = Eq::new(48e3);
        set.set_gains_db(&[0.0; EQ_BANDS]);
        for mut eq in [Eq::new(48e3), set] {
            let mut y = x.clone();
            eq.process(&mut y);
            let err = y.iter().zip(&x).map(|(a, b)| (a - b).abs()).fold(0.0, f32::max);
            assert!(err <= 1e-6, "error {err}");
        }
    }

    #[test]
    fn a_cut_band_cuts_its_frequency() {
        let g = band(5, -6.0);
        let (at, lo, hi) = (change_db(&g, 48e3, 1000.0), change_db(&g, 48e3, 125.0), change_db(&g, 48e3, 8000.0));
        eprintln!("-6 dB at 1 kHz: 1 kHz {at:.3} dB, 125 Hz {lo:.3} dB, 8 kHz {hi:.3} dB");
        assert!((at + 6.0).abs() <= 0.5, "1 kHz {at}");
        assert!(lo.abs() < 1.0 && hi.abs() < 1.0, "125 Hz {lo}, 8 kHz {hi}");
    }

    #[test]
    fn gains_are_clamped() {
        let x = noise(4800);
        assert_eq!(run(&[6.0; EQ_BANDS], 48e3, &x), x, "+6 dB is 0 dB");
        assert_eq!(run(&[f32::NAN; EQ_BANDS], 48e3, &x), x, "NaN is 0 dB");
        assert_eq!(run(&band(5, -30.0), 48e3, &x), run(&band(5, -12.0), 48e3, &x), "-30 dB is -12 dB");
        assert_eq!(run(&band(5, f32::NEG_INFINITY), 48e3, &x), run(&band(5, -12.0), 48e3, &x));
        assert_ne!(run(&band(5, -12.0), 48e3, &x), x);
    }

    #[test]
    fn bands_above_nyquist_are_bypassed() {
        let rate = 22_050.0;
        let x = noise(22_050);
        assert_eq!(run(&band(9, -12.0), rate, &x), x, "a 16 kHz cut alone is a bypass");
        let all = run(&[-12.0; EQ_BANDS], rate, &x);
        let mut no16 = [-12.0; EQ_BANDS];
        no16[9] = 0.0;
        assert_eq!(all, run(&no16, rate, &x), "the 16 kHz band has no effect");
        assert!(all.iter().all(|v| v.is_finite()));
        let d = change_db(&band(9, -12.0), rate, 10_000.0);
        assert!(d.abs() < 1e-6, "10 kHz changed {d} dB");
    }

    #[test]
    fn eq_survives_non_finite_and_silence() {
        let curve = [-12.0, -6.0, -3.0, -12.0, -1.0, -6.0, -12.0, -2.0, -9.0, -12.0];
        let mut eq = Eq::new(48e3);
        eq.set_gains_db(&curve);
        let junk = [f32::NAN, f32::INFINITY, f32::NEG_INFINITY, 1e30, -1e30, 0.5, 1e-40, -1e-40];
        let mut x: Vec<f32> = junk.iter().cycle().take(256).copied().collect();
        eq.process(&mut x);
        assert!(x.iter().all(|v| v.is_finite()), "non-finite out: {x:?}");
        let mut loud = sine(40.0, 0.9, 48e3, 4800);
        eq.process(&mut loud);
        assert!(loud.iter().all(|v| v.is_finite()));
        // 10 s of silence after loud audio: the filter tails decay through the denormal range.
        let mut silence = vec![0.0f32; 2 * 480_000];
        let t = Instant::now();
        for b in silence.chunks_mut(1024) {
            eq.process(b);
        }
        let took = t.elapsed();
        let mut flat = Eq::new(48e3);
        let t = Instant::now();
        for b in silence.chunks_mut(1024) {
            flat.process(b);
        }
        eprintln!("10 s of stereo silence at 48 kHz: 10 bands {took:?}, bypass {:?}", t.elapsed());
        assert!(silence.iter().all(|v| v.is_finite()));
        assert!(silence[2 * 48_000..].iter().all(|v| v.abs() < 1e-6), "the tails die out");
        // The bound is about optimised code; an unoptimised debug build is several times slower.
        if !cfg!(debug_assertions) {
            assert!(took < Duration::from_millis(50), "took {took:?}");
        }
    }

    #[test]
    fn low_band_is_accurate_in_f32() {
        for rate in [48e3, 96e3] {
            let d = change_db(&band(0, -6.0), rate, 31.5);
            // Against the same cascade in f64: coefficient rounding plus f32 state noise.
            let gains = [-12.0; EQ_BANDS];
            let x: Vec<f32> = (0..2 * rate as usize)
                .flat_map(|i| {
                    let t = i as f64 / rate;
                    [(0.3 * (TAU * 31.5 * t).sin() + 0.3 * (TAU * 1000.0 * t).sin()) as f32; 2]
                })
                .collect();
            let y = run(&gains, rate, &x);
            let mut want: Vec<f64> = x.iter().step_by(2).map(|v| *v as f64).collect();
            for (&f, &g) in EQ_FREQS.iter().zip(&gains) {
                if (f as f64) < 0.45 * rate {
                    let c = peaking(f as f64 / rate, g as f64);
                    let (mut z1, mut z2) = (0.0, 0.0);
                    for v in want.iter_mut() {
                        let y = c[0] * *v + z1;
                        z1 = c[1] * *v - c[3] * y + z2;
                        z2 = c[2] * *v - c[4] * y;
                        *v = y;
                    }
                }
            }
            let err = (y.iter().step_by(2).zip(&want).map(|(a, b)| (*a as f64 - b).powi(2)).sum::<f64>() / want.len() as f64).sqrt();
            eprintln!("rate {rate}: 31.5 Hz cut {d:.3} dB; f32 vs f64 error {:.1} dBFS", 20.0 * err.log10());
            assert!((d + 6.0).abs() <= 0.5, "rate {rate}: 31.5 Hz {d}");
            assert!(err < 1e-4, "rate {rate}: error {err}");
        }
    }

    #[test]
    fn response_db_matches_the_filters() {
        let g = [0.0, -3.0, -12.0, -6.0, 0.0, -6.0, -6.0, -9.0, -1.0, -12.0];
        let r = response_db(&g);
        for (b, &f) in EQ_FREQS.iter().enumerate() {
            let d = change_db(&g, 48e3, f as f64);
            assert!((d - r[b] as f64).abs() < 0.05, "band {b}: sines {d}, response_db {}", r[b]);
        }
        assert_eq!(response_db(&[0.0; EQ_BANDS]), [0.0; EQ_BANDS]);
    }

    #[test]
    fn words_round_trip() {
        let mut eq = Eq::new(44_100.0);
        eq.set_gains_db(&[-1.0, 0.0, -2.0, -3.0, 0.0, -4.0, -5.0, -6.0, -7.0, -8.0]);
        let x = noise(4410);
        let (mut a, mut b) = (x.clone(), x.clone());
        Eq::from_words(&eq.words()).process(&mut a);
        eq.process(&mut b);
        assert_eq!(a, b);
        assert_eq!(Eq::new(48e3).words(), [0; EQ_WORDS], "flat is all zero");
    }
}

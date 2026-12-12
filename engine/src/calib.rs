use crate::eq::{response_db, EQ_BANDS, EQ_FREQS};
use crate::fft::Fft;
use std::f64::consts::SQRT_2;

const SWEEP_F0: f64 = 40.0;
const SWEEP_F1: f64 = 16000.0;
const SWEEP_S: f64 = 0.8; // 8.6 octaves: 93 ms per octave, so every band 63 Hz – 8 kHz gets over 80 ms

/// Top of the sweep at this rate: 16 kHz, at most 0.45 × rate.
fn sweep_top(fs: f64) -> f64 {
    SWEEP_F1.min(0.45 * fs)
}

/// Log sine sweep 40 Hz to 16 kHz (at most 0.45 × rate), 0.8 s, peak 0.5, 10 ms linear fades.
pub fn sweep(sample_rate: f32) -> Vec<f32> {
    let fs = sample_rate as f64;
    let n = (SWEEP_S * fs).round() as usize;
    let (t, f0, f1) = (n as f64 / fs, SWEEP_F0, sweep_top(fs));
    let k = (f1 / f0).ln();
    let fade = (0.010 * fs) as usize;
    (0..n)
        .map(|i| {
            let phase = 2.0 * std::f64::consts::PI * f0 * t / k * ((i as f64 / fs / t * k).exp() - 1.0);
            let g = (i.min(n - 1 - i) as f64 / fade as f64).min(1.0);
            (0.5 * g * phase.sin()) as f32
        })
        .collect()
}

pub struct Measurement {
    pub delay_samples: f32,
    pub level_db: f32,
    pub confidence: f32,
}

/// Best lag, with its measurement, before any acceptance threshold. Also returns the peak.
fn analyse(recording: &[f32], sweep: &[f32]) -> Option<(Measurement, f32)> {
    if sweep.is_empty() || recording.len() < sweep.len() {
        return None;
    }
    // lean: O(n·m), about a second per speaker in release; switch to FFT if calibration feels slow
    let corr: Vec<f32> = (0..=recording.len() - sweep.len())
        .map(|k| recording[k..].iter().zip(sweep).map(|(a, b)| a * b).sum::<f32>().abs())
        .collect();
    let (k, &peak) = corr.iter().enumerate().max_by(|a, b| a.1.total_cmp(b.1))?;
    let mut sorted = corr.clone();
    sorted.sort_by(f32::total_cmp);
    let median = sorted[sorted.len() / 2];
    let energy: f32 = sweep.iter().map(|s| s * s).sum();
    let mut delay = k as f32;
    if k > 0 && k + 1 < corr.len() {
        let (a, c) = (corr[k - 1], corr[k + 1]);
        let d = a - 2.0 * peak + c;
        if d < 0.0 {
            delay += (0.5 * (a - c) / d).clamp(-0.5, 0.5);
        }
    }
    let m = Measurement {
        delay_samples: delay,
        level_db: 20.0 * (peak / energy).log10(),
        confidence: peak / (median + 1e-12),
    };
    Some((m, peak))
}

/// Cross-correlate a mono recording with the sweep. None if no clear sweep is found.
pub fn measure(recording: &[f32], sweep: &[f32]) -> Option<Measurement> {
    let (m, peak) = analyse(recording, sweep)?;
    (peak >= 1e-6 && m.confidence >= 12.0).then_some(m)
}

/// Extra delay per speaker so all arrive together: max(latency) - latency + nudge, floored at 0.
pub fn alignment(latency_ms: &[f32], nudge_ms: &[f32]) -> Vec<f32> {
    let n = latency_ms.len().min(nudge_ms.len());
    let max = latency_ms[..n].iter().cloned().fold(0.0, f32::max);
    (0..n).map(|i| (max - latency_ms[i] + nudge_ms[i]).max(0.0)).collect()
}

/// Cut-only level trims: quietest minus own, floored at -12 dB.
pub fn trims_db(level_db: &[f32]) -> Vec<f32> {
    let min = level_db.iter().cloned().fold(f32::INFINITY, f32::min);
    level_db.iter().map(|l| (min - l).max(-12.0)).collect()
}

/// Level in dB of each octave band of `recording` relative to the same band of the reference sweep,
/// measured on the part of the recording aligned by `delay_samples`. None for a band whose level is
/// less than 10 dB above the recording's noise floor in that band (measured before the sweep).
// Method: one FFT of the aligned recording, from 10 ms before the sweep to 100 ms after it (the room's
// tail), against one FFT of the reference sweep; a band's power is the sum of its bins. The noise floor
// is the same sum over the stretch just before, scaled to the same length. FFT rather than gating by
// the sweep's instantaneous frequency: exact band edges, and a delay error of a few ms changes nothing.
pub fn band_response(recording: &[f32], sample_rate: f64, delay_samples: f64) -> [Option<f32>; EQ_BANDS] {
    let mut out = [None; EQ_BANDS];
    // The rate range engine_sweep accepts: a huge rate would allocate without bound.
    if !(8000.0..=384000.0).contains(&sample_rate) || !(delay_samples >= 0.0) {
        return out;
    }
    let sw = sweep(sample_rate as f32);
    let at = delay_samples.round() as usize; // saturates for a huge delay
    if at.saturating_add(sw.len()) > recording.len() {
        return out;
    }
    let start = at.saturating_sub((0.010 * sample_rate) as usize);
    let end = (at + sw.len() + (0.1 * sample_rate) as usize).min(recording.len());
    let win = &recording[start..end];
    let pre = &recording[start.saturating_sub(win.len())..start];
    let n = win.len().next_power_of_two();
    let fft = Fft::new(n);
    let bands = |x: &[f32]| -> [f64; EQ_BANDS] {
        let (mut re, mut im) = (vec![0.0; n], vec![0.0; n]);
        re[..x.len()].copy_from_slice(x);
        fft.forward(&mut re, &mut im);
        let bin = |f: f64| ((f * n as f64 / sample_rate).round() as usize).min(n / 2);
        EQ_FREQS.map(|c| {
            let c = c as f64;
            (bin(c / SQRT_2)..bin(c * SQRT_2)).map(|k| (re[k] as f64).powi(2) + (im[k] as f64).powi(2)).sum()
        })
    };
    let (rec, reference, noise) = (bands(win), bands(&sw), bands(pre));
    let scale = win.len() as f64 / pre.len().max(1) as f64; // no lead-in at all: no noise floor to check
    for (b, o) in out.iter_mut().enumerate() {
        let f = EQ_FREQS[b] as f64;
        // The 31.5 Hz band (22–45 Hz) is None by design: the sweep starts at 40 Hz, below what most speakers play.
        let swept = (SWEEP_F0..=sweep_top(sample_rate)).contains(&f) && f < 0.45 * sample_rate;
        let db = 10.0 * (rec[b] / reference[b]).log10();
        if swept && rec[b] >= 10.0 * noise[b] * scale && db.is_finite() {
            *o = Some(db as f32);
        }
    }
    out
}

/// Per-speaker cut-only gains that bring every speaker to the common target.
/// target[b] = median over speakers that have band b; gain = target − measured, smoothed across
/// neighbouring bands (±1 band, weights 1-2-1), bands a speaker cannot reproduce (None) get 0;
/// then each speaker's gains are shifted down so its largest is 0 and clamped to −12…0.
/// Because neighbouring bands overlap, the gains are then corrected 3 times against the cascade's real
/// response, so the filters together give that first estimate. Also returns, per speaker, `loss_db`: the
/// mean real cut over its measured bands (≤ 0), the broadband level the loudness trims must make up.
pub fn match_gains(responses: &[[Option<f32>; EQ_BANDS]]) -> (Vec<[f32; EQ_BANDS]>, Vec<f32>) {
    // A level that is not finite or beyond ±1000 dB counts as not measured.
    let level = |r: &[Option<f32>; EQ_BANDS], b: usize| r[b].filter(|v| v.abs() <= 1000.0);
    let target: [Option<f32>; EQ_BANDS] = std::array::from_fn(|b| {
        let mut v: Vec<f32> = responses.iter().filter_map(|r| level(r, b)).collect();
        v.sort_by(f32::total_cmp);
        (!v.is_empty()).then(|| (v[(v.len() - 1) / 2] + v[v.len() / 2]) / 2.0)
    });
    // Shift the measured bands so the largest is 0, clamp to −12…0; unmeasured bands are 0.
    let normalise = |g: [Option<f32>; EQ_BANDS]| -> [f32; EQ_BANDS] {
        let top = g.iter().flatten().fold(f32::NEG_INFINITY, |m, g| m.max(*g));
        g.map(|g| g.map_or(0.0, |g| (g - top).clamp(-12.0, 0.0)))
    };
    responses
        .iter()
        .map(|r| {
            let raw: [Option<f32>; EQ_BANDS] = std::array::from_fn(|b| Some(target[b]? - level(r, b)?));
            // A missing neighbour (an edge, or a band this speaker lacks) counts as the band itself.
            let smooth: [Option<f32>; EQ_BANDS] = std::array::from_fn(|b| {
                let g = raw[b]?;
                let side = |j: Option<usize>| j.and_then(|j| *raw.get(j)?).unwrap_or(g);
                Some((side(b.checked_sub(1)) + 2.0 * g + side(Some(b + 1))) / 4.0)
            });
            let want = normalise(smooth);
            let mut g = want;
            for _ in 0..3 {
                let real = response_db(&g);
                // Cut-only: clamp first, so a band next to a deep cut sags rather than every band dropping.
                let next: [Option<f32>; EQ_BANDS] =
                    std::array::from_fn(|b| smooth[b].map(|_| (g[b] + want[b] - real[b]).clamp(-12.0, 0.0)));
                g = normalise(next);
            }
            let real = response_db(&g);
            let measured: Vec<f32> = (0..EQ_BANDS).filter(|&b| smooth[b].is_some()).map(|b| real[b]).collect();
            let loss = if measured.is_empty() { 0.0 } else { measured.iter().sum::<f32>() / measured.len() as f32 };
            (g, loss.min(0.0))
        })
        .unzip()
}

#[cfg(test)]
mod tests {
    use super::*;

    struct Rng(u64);
    impl Rng {
        // xorshift64*, uniform in [-1, 1)
        fn next(&mut self) -> f32 {
            self.0 ^= self.0 >> 12;
            self.0 ^= self.0 << 25;
            self.0 ^= self.0 >> 27;
            let v = self.0.wrapping_mul(0x2545F4914F6CDD1D) >> 40;
            v as f32 / (1u64 << 23) as f32 - 1.0
        }
    }

    /// White noise, RMS 0.0316 (-30 dB).
    fn noise(seed: u64, n: usize) -> Vec<f32> {
        let mut r = Rng(seed.wrapping_mul(0x9E3779B97F4A7C15) | 1);
        let a = 0.0316 * 3f32.sqrt();
        (0..n).map(|_| r.next() * a).collect()
    }

    fn with_sweep(seed: u64, at: usize, gain: f32) -> (Vec<f32>, Vec<f32>) {
        let sw = sweep(48000.0);
        let mut rec = noise(seed, 96000);
        for (i, s) in sw.iter().enumerate() {
            rec[at + i] += s * gain;
        }
        (rec, sw)
    }

    #[test]
    fn sweep_shape() {
        let sw = sweep(48000.0);
        assert_eq!(sw.len(), 38400);
        let peak = sw.iter().fold(0.0f32, |m, v| m.max(v.abs()));
        assert!((peak - 0.5).abs() < 0.01, "peak {peak}");
        assert!(sw[0].abs() < 1e-3 && sw[38399].abs() < 1e-3);
    }

    #[test]
    fn finds_known_delay() {
        let (rec, sw) = with_sweep(1, 9600, 0.25);
        let m = measure(&rec, &sw).expect("sweep must be found");
        eprintln!("finds_known_delay confidence {} delay {}", m.confidence, m.delay_samples);
        assert!((m.delay_samples - 9600.0).abs() <= 1.0, "{}", m.delay_samples);
    }

    #[test]
    fn level_tracks_gain() {
        let (r1, sw) = with_sweep(2, 9600, 0.25);
        let (r2, _) = with_sweep(2, 9600, 0.125);
        let a = measure(&r1, &sw).unwrap().level_db;
        let b = measure(&r2, &sw).unwrap().level_db;
        assert!((a - b - 6.0).abs() <= 0.3, "{a} {b}");
    }

    #[test]
    fn noise_only_is_rejected() {
        let sw = sweep(48000.0);
        let mut worst = 0.0f32;
        for seed in 100..120 {
            let rec = noise(seed, 96000);
            worst = worst.max(analyse(&rec, &sw).unwrap().0.confidence);
            assert!(measure(&rec, &sw).is_none(), "seed {seed} accepted");
        }
        eprintln!("noise worst confidence {worst}");
    }

    #[test]
    fn silence_is_rejected() {
        assert!(measure(&vec![0.0; 96000], &sweep(48000.0)).is_none());
    }

    #[test]
    fn short_recording_is_none() {
        assert!(measure(&[0.0; 10], &sweep(48000.0)).is_none());
    }

    #[test]
    fn alignment_holds_back_fast_speakers() {
        assert_eq!(alignment(&[10.0, 200.0, 180.0], &[0.0, 0.0, 5.0]), vec![190.0, 0.0, 25.0]);
        assert!(alignment(&[], &[]).is_empty());
    }

    #[test]
    fn trims_only_cut() {
        assert_eq!(trims_db(&[-10.0, -40.0, -34.0]), vec![-12.0, 0.0, -6.0]);
        assert!(trims_db(&[]).is_empty());
    }

    // ---- tone matching ----

    /// Bands the 40 Hz – 16 kHz sweep covers at 48 kHz: 63 Hz to 16 kHz.
    const SWEPT: std::ops::RangeInclusive<usize> = 1..=9;

    /// Normalised transposed-direct-form-II biquad in f64: b0 b1 b2 a1 a2.
    fn biquad(c: [f64; 5]) -> impl FnMut(f32) -> f32 {
        let (mut z1, mut z2) = (0.0, 0.0);
        move |x| {
            let x = x as f64;
            let y = c[0] * x + z1;
            z1 = c[1] * x - c[3] * y + z2;
            z2 = c[2] * x - c[4] * y;
            y as f32
        }
    }

    /// RBJ high shelf, slope 1, at 48 kHz.
    fn high_shelf(f0: f64, db: f64) -> [f64; 5] {
        let a = 10f64.powf(db / 40.0);
        let w = std::f64::consts::TAU * f0 / 48000.0;
        let (s, c) = w.sin_cos();
        let k = 2.0 * a.sqrt() * s / 2.0 * 2f64.sqrt();
        let a0 = (a + 1.0) - (a - 1.0) * c + k;
        [
            a * ((a + 1.0) + (a - 1.0) * c + k) / a0,
            -2.0 * a * ((a - 1.0) + (a + 1.0) * c) / a0,
            a * ((a + 1.0) + (a - 1.0) * c - k) / a0,
            2.0 * ((a - 1.0) - (a + 1.0) * c) / a0,
            ((a + 1.0) - (a - 1.0) * c - k) / a0,
        ]
    }

    /// RBJ second-order Butterworth high-pass at 48 kHz.
    fn high_pass(f0: f64) -> [f64; 5] {
        let w = std::f64::consts::TAU * f0 / 48000.0;
        let (s, c) = w.sin_cos();
        let al = s / 2f64.sqrt();
        let a0 = 1.0 + al;
        [(1.0 + c) / 2.0 / a0, -(1.0 + c) / a0, (1.0 + c) / 2.0 / a0, -2.0 * c / a0, (1.0 - al) / a0]
    }

    /// Two seconds at 48 kHz: the sweep × `gain` at `at`, through `filter`, plus white noise of `noise_rms`.
    fn recording(at: usize, gain: f32, mut filter: impl FnMut(f32) -> f32, noise_rms: f32) -> Vec<f32> {
        let mut x = vec![0.0; 96000];
        for (d, s) in x[at..].iter_mut().zip(sweep(48000.0)) {
            *d = s * gain;
        }
        x.iter().zip(noise(7, 96000)).map(|(v, n)| filter(*v) + n * noise_rms / 0.0316).collect()
    }

    #[test]
    fn band_response_of_the_sweep_is_flat() {
        let r = band_response(&recording(9600, 1.0, |x| x, 0.0), 48000.0, 9600.0);
        eprintln!("identity: {r:?}");
        for (b, v) in r.iter().enumerate() {
            if SWEPT.contains(&b) {
                let v = v.unwrap_or_else(|| panic!("band {b} missing"));
                assert!(v.abs() <= 1.0, "band {b}: {v} dB");
            } else {
                assert!(v.is_none(), "band {b} is outside the sweep: {v:?}");
            }
        }
    }

    #[test]
    fn band_response_sees_a_filter() {
        let r = band_response(&recording(9600, 1.0, biquad(high_shelf(2000.0, -6.0)), 0.0003), 48000.0, 9600.0);
        eprintln!("-6 dB shelf above 2 kHz: {r:?}");
        for b in 7..=9 {
            let v = r[b].unwrap_or_else(|| panic!("band {b} missing"));
            assert!((v + 6.0).abs() <= 1.5, "band {b}: {v} dB");
        }
        for b in 1..=5 {
            let v = r[b].unwrap_or_else(|| panic!("band {b} missing"));
            assert!(v.abs() <= 1.0, "band {b}: {v} dB");
        }
    }

    #[test]
    fn quiet_bands_are_none() {
        // 48 dB per octave: 63 and 125 Hz sink below the noise; 31.5 Hz is never swept.
        let mut hp: Vec<_> = (0..4).map(|_| biquad(high_pass(500.0))).collect();
        let r = band_response(&recording(9600, 1.0, |x| hp.iter_mut().fold(x, |x, f| f(x)), 0.001), 48000.0, 9600.0);
        eprintln!("high-passed at 500 Hz, noise -60 dB: {r:?}");
        assert!(r[..3].iter().all(|v| v.is_none()), "31.5–125 Hz must be None");
        assert!(r[4..].iter().all(|v| v.is_some()), "500 Hz and up are well above the noise");
    }

    #[test]
    fn noise_floor_gates_bands() {
        let loud = band_response(&recording(9600, 1.0, |x| x, 0.001), 48000.0, 9600.0);
        let buried = band_response(&recording(9600, 0.001, |x| x, 0.001), 48000.0, 9600.0);
        eprintln!("noise -60 dB: sweep at 0 dB {loud:?}; sweep at -60 dB {buried:?}");
        assert!(SWEPT.into_iter().all(|b| loud[b].is_some_and(|v| v.abs() <= 1.0)), "{loud:?}");
        assert!(buried.iter().all(|v| v.is_none()), "{buried:?}");
    }

    #[test]
    fn band_response_rejects_bad_input() {
        let rec = recording(9600, 1.0, |x| x, 0.0);
        for (r, rate, delay) in [
            (&rec[..], 48000.0, f64::NAN),
            (&rec[..], 48000.0, -1.0),
            (&rec[..], 48000.0, 1e300),
            (&rec[..], 48000.0, 80000.0), // the sweep runs past the end
            (&rec[..20000], 48000.0, 0.0),
            (&[][..], 48000.0, 0.0),
            (&rec[..], f64::NAN, 9600.0),
            (&rec[..], 0.0, 9600.0),
            (&rec[..], 1e9, 9600.0),
        ] {
            assert_eq!(band_response(r, rate, delay), [None; EQ_BANDS], "rate {rate}, delay {delay}");
        }
        let mut bad = rec.clone();
        bad[20000] = f32::NAN;
        assert_eq!(band_response(&bad, 48000.0, 9600.0), [None; EQ_BANDS], "NaN in the recording");
    }

    /// A speaker's band levels over the bands in `has`: `tilt` dB per band, 0 dB in the middle of `has`.
    // Centred, so the shift that brings each speaker's largest gain to 0 costs both about the same
    // overall level: any difference there is the loudness trims' job and shows here as an offset.
    fn speaker(tilt: f32, has: std::ops::RangeInclusive<usize>) -> [Option<f32>; EQ_BANDS] {
        let mid = (has.start() + has.end()) as f32 / 2.0;
        std::array::from_fn(|b| has.contains(&b).then_some(tilt * (b as f32 - mid)))
    }

    #[test]
    fn match_makes_speakers_equal() {
        // Every band, and what the sweep really gives: 63 Hz – 16 kHz, the dull one missing 16 kHz.
        for (bright, dull) in [(speaker(1.0, 0..=9), speaker(-1.0, 0..=9)), (speaker(1.0, 1..=9), speaker(-1.0, 1..=8))] {
            let (g, _) = match_gains(&[bright, dull]);
            // Applied through the filters as they really combine, overlap included.
            let (r0, r1) = (response_db(&g[0]), response_db(&g[1]));
            let mut worst = 0.0f32;
            for b in 0..EQ_BANDS {
                if let (Some(x), Some(y)) = (bright[b], dull[b]) {
                    worst = worst.max(((x + r0[b]) - (y + r1[b])).abs());
                }
            }
            eprintln!("bright {:?}\ndull {:?}\ngains {g:?}\nworst difference after {worst} dB", bright, dull);
            assert!(worst < 1.5, "differ by {worst} dB");
        }
    }

    #[test]
    fn match_never_boosts() {
        let r = [
            [Some(3.0), Some(-2.0), None, Some(7.5), Some(0.0), Some(-20.0), Some(1.0), Some(30.0), None, Some(-4.0)],
            [Some(-8.0), Some(4.0), Some(1.0), Some(-1.0), Some(9.0), Some(2.0), Some(0.5), Some(-30.0), Some(6.0), None],
            [None, Some(f32::NAN), Some(-5.0), Some(2.0), Some(-6.0), Some(11.0), Some(-2.0), Some(4.0), Some(3.0), Some(1.0)],
            [None; EQ_BANDS],
        ];
        let (g, loss) = match_gains(&r);
        assert_eq!((g.len(), loss.len()), (4, 4));
        for (k, s) in g.iter().enumerate() {
            assert!(s.iter().all(|v| (-12.0..=0.0).contains(v)), "speaker {k}: {s:?}");
            assert!(s.contains(&0.0), "speaker {k}: none at 0 dB: {s:?}");
            assert!(loss[k] <= 0.0 && loss[k].is_finite(), "speaker {k}: loss {}", loss[k]);
        }
        assert_eq!((g[3], loss[3]), ([0.0; EQ_BANDS], 0.0), "nothing measured, nothing cut");
        assert_eq!(match_gains(&r[..1]), (vec![[0.0; EQ_BANDS]], vec![0.0]), "one speaker is its own target");
        assert!(match_gains(&[]).0.is_empty());
    }

    #[test]
    fn match_ignores_missing_bass() {
        let full = [Some(6.0), Some(5.0), Some(4.0), Some(0.0), Some(-1.0), Some(1.0), Some(0.0), Some(-2.0), Some(-3.0), Some(-6.0)];
        let mut thin = [Some(-3.0), Some(-3.0), Some(0.0), Some(2.0), Some(1.0), Some(-1.0), Some(0.0), Some(1.0), Some(2.0), Some(0.0)];
        // The same speaker, but with bass levels that equal `full`'s, so they cannot move the target.
        let mut neutral = thin;
        neutral[..2].copy_from_slice(&full[..2]);
        thin[..2].fill(None);
        let (g, _) = match_gains(&[full, thin]);
        eprintln!("gains with missing bass {g:?}");
        assert_eq!(g[1][..2], [0.0, 0.0], "no bass, no bass cut");
        assert_eq!(g[0], match_gains(&[full, neutral]).0[0], "the missing bass dragged the target");
    }

    /// Level change in dB of a 1 s sine at `f` through a real 48 kHz Eq, over its second half.
    fn eq_level_db(g: &[f32; EQ_BANDS], f: f64) -> f64 {
        let mut eq = crate::eq::Eq::new(48000.0);
        eq.set_gains_db(g);
        let x: Vec<f32> = (0..48000).flat_map(|i| [(0.5 * (std::f64::consts::TAU * f * i as f64 / 48000.0).sin()) as f32; 2]).collect();
        let mut y = x.clone();
        eq.process(&mut y);
        let rms = |v: &[f32]| v.iter().map(|s| (*s as f64).powi(2)).sum::<f64>().sqrt();
        20.0 * (rms(&y[48000..]) / rms(&x[48000..])).log10()
    }

    #[test]
    fn match_corrects_band_overlap() {
        // Two flat speakers and one 6 dB too loud from 250 Hz to 8 kHz. After the 1-2-1 smoothing it
        // needs exactly -6 dB at the four bands 500 Hz – 4 kHz (the edges of the bump ramp).
        let flat = [Some(0.0); EQ_BANDS];
        let loud: [Option<f32>; EQ_BANDS] = std::array::from_fn(|b| Some(if (3..=8).contains(&b) { 6.0 } else { 0.0 }));
        let (g, _) = match_gains(&[flat, loud, flat]);
        assert_eq!((g[0], g[2]), ([0.0; EQ_BANDS], [0.0; EQ_BANDS]));
        let first = [0.0, 0.0, -1.5, -4.5, -6.0, -6.0, -6.0, -6.0, -4.5, -1.5]; // the estimate before correcting
        let mut worst_first = 0.0f64;
        for b in 4..=7 {
            let f = EQ_FREQS[b] as f64;
            let (got, raw) = (eq_level_db(&g[1], f), eq_level_db(&first, f));
            eprintln!("band {b}: corrected {got:.2} dB, uncorrected {raw:.2} dB; gains {:?}", g[1]);
            assert!((got + 6.0).abs() <= 1.0, "band {b}: {got} dB");
            worst_first = worst_first.max((raw + 6.0).abs());
        }
        assert!(worst_first > 2.0, "the uncorrected estimate was already right: off by {worst_first} dB");
    }

    #[test]
    fn match_reports_loss() {
        let shape = [Some(1.0), Some(-2.0), Some(0.5), Some(3.0), Some(-1.0), Some(0.0), Some(2.0), Some(-3.0), Some(1.5), Some(0.0)];
        let louder = shape.map(|v| v.map(|v| v + 5.0));
        let other: [Option<f32>; EQ_BANDS] = std::array::from_fn(|b| Some(b as f32 * 0.5 - 2.0));
        let (g, loss) = match_gains(&[shape, louder, other]);
        eprintln!("offset pair: gains {:?} / {:?}, loss {} / {}", g[0], g[1], loss[0], loss[1]);
        assert!(g[0].iter().zip(&g[1]).all(|(a, b)| (a - b).abs() < 1e-4), "{:?} vs {:?}", g[0], g[1]);
        assert!((loss[0] - loss[1]).abs() < 1e-4, "{} vs {}", loss[0], loss[1]);
        assert!(loss[0] < 0.0);
        let nearly_flat: [Option<f32>; EQ_BANDS] = std::array::from_fn(|b| Some(if b % 2 == 0 { 0.3 } else { -0.3 }));
        let tilted: [Option<f32>; EQ_BANDS] = std::array::from_fn(|b| Some(1.5 * (b as f32 - 4.5)));
        let (_, loss) = match_gains(&[[Some(0.0); EQ_BANDS], nearly_flat, tilted]);
        eprintln!("loss: flat {}, nearly flat {}, tilted {}", loss[0], loss[1], loss[2]);
        assert!(loss[2] < loss[1] && loss[1] <= 0.0, "tilted {} vs nearly flat {}", loss[2], loss[1]);
    }
}

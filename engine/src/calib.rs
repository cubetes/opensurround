/// Log sine sweep 200 Hz to 8 kHz, 0.5 s, peak 0.5, 10 ms linear fades.
pub fn sweep(sample_rate: f32) -> Vec<f32> {
    let fs = sample_rate as f64;
    let n = (0.5 * fs).round() as usize;
    let (t, f0, f1) = (n as f64 / fs, 200.0f64, 8000.0f64);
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
        assert_eq!(sw.len(), 24000);
        let peak = sw.iter().fold(0.0f32, |m, v| m.max(v.abs()));
        assert!((peak - 0.5).abs() < 0.01, "peak {peak}");
        assert!(sw[0].abs() < 1e-3 && sw[23999].abs() < 1e-3);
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
}

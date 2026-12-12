use crate::ring::Ring;

/// Fractional-rate stereo reader over a `Ring`.
pub struct Resampler {
    pub pos: f64, // absolute source position in frames (fractional)
}

impl Resampler {
    pub fn new() -> Resampler {
        Resampler { pos: 0.0 }
    }

    /// Write `out` (stereo), stepping `pos` by `ratio` source frames per output frame,
    /// 4-point cubic Hermite around `pos`. Reads only indices < ring.written().
    /// Returns output frames produced; fewer than asked means the source ran out.
    pub fn read(&mut self, ring: &Ring, ratio: f64, out: &mut [f32]) -> usize {
        let written = ring.written();
        for (n, frame) in out.chunks_exact_mut(2).enumerate() {
            let i = self.pos.floor() as u64;
            if i + 2 >= written {
                return n;
            }
            let t = (self.pos - i as f64) as f32;
            let (a, b) = (ring.get(i.saturating_sub(1)), ring.get(i)); // index -1 reads frame 0
            let (c, d) = (ring.get(i + 1), ring.get(i + 2));
            for ch in 0..2 {
                frame[ch] = hermite(a[ch], b[ch], c[ch], d[ch], t);
            }
            self.pos += ratio;
        }
        out.len() / 2
    }
}

/// Catmull-Rom cubic Hermite between `b` (t = 0) and `c` (t = 1).
fn hermite(a: f32, b: f32, c: f32, d: f32, t: f32) -> f32 {
    let c1 = 0.5 * (c - a);
    let c2 = a - 2.5 * b + 2.0 * c - 0.5 * d;
    let c3 = 0.5 * (d - a) + 1.5 * (b - c);
    ((c3 * t + c2) * t + c1) * t + b
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::f64::consts::TAU;

    #[test]
    fn ratio_one_is_identity() {
        let ring = Ring::new(1024);
        let ramp: Vec<f32> = (0..1024).flat_map(|i| [i as f32 / 1024.0, -(i as f32) / 1024.0]).collect();
        ring.push(&ramp);
        let mut r = Resampler::new();
        let mut out = vec![0.0f32; 512 * 2];
        assert_eq!(r.read(&ring, 1.0, &mut out), 512);
        for (got, want) in out.iter().zip(&ramp) {
            assert!((got - want).abs() < 1e-5, "{got} vs {want}");
        }
        assert_eq!(r.pos, 512.0);
    }

    #[test]
    fn sine_survives_44100_to_48000() {
        let ring = Ring::new(1 << 16);
        let src: Vec<f32> = (0..44_100)
            .flat_map(|n| {
                let s = (TAU * 1000.0 * n as f64 / 44_100.0).sin() as f32;
                [s, s]
            })
            .collect();
        ring.push(&src);
        let mut r = Resampler::new();
        let mut out = vec![0.0f32; 40_000 * 2];
        let n = r.read(&ring, 44_100.0 / 48_000.0, &mut out);
        assert_eq!(n, 40_000);
        let mut sq = 0.0f64;
        for k in 0..n {
            let ideal = (TAU * 1000.0 * k as f64 / 48_000.0).sin();
            for ch in 0..2 {
                sq += (out[2 * k + ch] as f64 - ideal).powi(2);
            }
        }
        let rms = (sq / (2 * n) as f64).sqrt();
        assert!(rms < 0.01, "rms error {rms}");
    }

    #[test]
    fn source_running_out_is_reported() {
        let ring = Ring::new(16);
        ring.push(&[0.5f32; 10 * 2]);
        let mut r = Resampler::new();
        let mut out = vec![0.0f32; 64 * 2];
        let n = r.read(&ring, 1.0, &mut out);
        assert!(n <= 8, "produced {n}");
        assert_eq!(r.pos, n as f64); // left at the first unproduced position
    }
}

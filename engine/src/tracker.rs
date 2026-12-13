/// Clock tracker: turns a timestamp position error into a resampling rate multiplier.
pub struct Tracker {
    smoothed: f64, // low-passed error, frames
    integral: f64, // integral part of the multiplier offset
}

impl Tracker {
    pub fn new() -> Tracker {
        Tracker { smoothed: 0.0, integral: 0.0 }
    }

    /// Once per render block. error_frames = where the reader is − where it should be, in source
    /// frames (positive = reading too far ahead). Returns a rate multiplier in 0.995..=1.005.
    /// Smooths the error (about 1 s) and ignores |smoothed error| < 0.25 frames (deadband).
    pub fn update(&mut self, error_frames: f64, block_seconds: f64) -> f64 {
        // Bad input would poison the state with NaN for good; skip it and repeat the last answer.
        if error_frames.is_finite() && block_seconds.is_finite() && block_seconds >= 0.0 {
            self.smoothed += (error_frames - self.smoothed) * (1.0 - (-block_seconds / SMOOTH_S).exp());
            self.integral = (self.integral + KI * self.deadbanded() * block_seconds).clamp(-LIMIT, LIMIT);
        }
        (1.0 - KP * self.deadbanded() - self.integral).clamp(1.0 - LIMIT, 1.0 + LIMIT)
    }

    fn deadbanded(&self) -> f64 {
        if self.smoothed.abs() < DEADBAND { 0.0 } else { self.smoothed }
    }

    pub fn reset(&mut self) {
        *self = Tracker::new();
    }
}

const SMOOTH_S: f64 = 1.0; // error low-pass time constant
const DEADBAND: f64 = 0.25; // frames
const LIMIT: f64 = 0.005; // ±0.5 % rate range
// PI gains for a loop at WN rad/s, critically damped. The plant is d(error)/dt = 48,000 × rate offset,
// so gains are per frame: KP = 2·WN/48k, KI = WN²/48k. WN well below 1/SMOOTH_S keeps the low-pass lag small.
const WN: f64 = 0.1;
// lean: the gains assume a 48 kHz capture rate (the plant scales with it); derive them from the rate if a tap ever runs at another rate
const KP: f64 = 2.0 * WN / 48_000.0;
const KI: f64 = WN * WN / 48_000.0;

#[cfg(test)]
mod tests {
    use super::*;

    const RATE: f64 = 48_000.0;
    const BLOCK: usize = 512;
    const TARGET: f64 = 1.0 / 1.0002;

    struct Step {
        t: f64,     // host seconds at the start of the block
        ratio: f64, // multiplier returned for this block
        error: f64, // true (noise-free) position error, frames
    }

    /// Reader on a device running 200 ppm fast against a 48 kHz source clock, driven by host time.
    /// `noise` is the half-width of uniform noise added to each error sample, in frames.
    fn simulate(seconds: f64, noise: f64) -> (Tracker, Vec<Step>) {
        let mut tracker = Tracker::new();
        let mut rng = 0x9E37_79B9_7F4A_7C15u64; // xorshift64, fixed seed
        let dt = BLOCK as f64 / (RATE * 1.0002);
        let (mut t, mut reader) = (0.0f64, 0.0f64);
        let mut log = Vec::new();
        while t < seconds {
            let error = reader - RATE * t;
            rng ^= rng << 13;
            rng ^= rng >> 7;
            rng ^= rng << 17;
            let u = (rng >> 11) as f64 / (1u64 << 53) as f64 * 2.0 - 1.0; // -1..1
            let ratio = tracker.update(error + noise * u, dt);
            log.push(Step { t, ratio, error });
            reader += BLOCK as f64 * ratio;
            t += dt;
        }
        (tracker, log)
    }

    #[test]
    fn tracker_converges() {
        let (_, log) = simulate(120.0, 0.0);
        let last = log.last().unwrap();
        assert!(last.error.abs() < 24.0, "error {} frames", last.error);
        assert!((last.ratio - TARGET).abs() < 20e-6, "ratio {} vs {}", last.ratio, TARGET);
    }

    #[test]
    fn tracker_does_not_hunt() {
        let (_, log) = simulate(120.0, 0.0);
        let tail = log.iter().filter(|s| s.t >= 90.0).map(|s| s.ratio);
        let (lo, hi) = tail.fold((f64::MAX, f64::MIN), |(lo, hi), r| (lo.min(r), hi.max(r)));
        assert!(hi - lo < 30e-6, "peak-to-peak {} ppm", (hi - lo) * 1e6);
    }

    #[test]
    fn tracker_rides_out_jitter() {
        let ms = RATE / 1000.0;
        let (tracker, log) = simulate(120.0, 5.0 * ms);
        let last = log.last().unwrap();
        assert!(tracker.smoothed.abs() < ms, "smoothed error {} frames", tracker.smoothed);
        assert!(last.error.abs() < ms, "true error {} frames", last.error);
    }

    #[test]
    fn tracker_ignores_non_finite_input() {
        let dt = BLOCK as f64 / RATE;
        let bad = [(f64::NAN, dt), (f64::INFINITY, dt), (f64::NEG_INFINITY, dt), (5.0, f64::NAN), (5.0, f64::INFINITY), (5.0, -dt)];
        for (error, secs) in bad {
            let (mut hit, mut twin) = (Tracker::new(), Tracker::new());
            for _ in 0..200 {
                assert_eq!(hit.update(30.0, dt), twin.update(30.0, dt)); // move off the neutral state
            }
            let r = hit.update(error, secs);
            assert!(r.is_finite() && (0.995..=1.005).contains(&r), "{error}, {secs} gave {r}");
            assert_eq!(hit.update(10.0, dt), twin.update(10.0, dt), "{error}, {secs} changed state");
        }
    }

    #[test]
    fn tracker_is_clamped() {
        let mut t = Tracker::new();
        assert_eq!(t.update(1_000_000.0, BLOCK as f64 / RATE), 0.995);
    }
}

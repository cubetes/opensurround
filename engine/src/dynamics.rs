//! Night mode and dialogue lift: treatments of the 5.1 bed, applied in push after the upmix and before
//! the per-speaker mix, so every speaker gets the same dynamics. Both only ever cut (no gain above 1.0)
//! and add no latency. Real-time safe: no allocation; per sample only multiply-adds, min/max and one
//! division; logs and powers once per 32 frames.
use crate::BED;
use std::f64::consts::TAU;

const C: usize = 2;
const LFE: usize = 3;
const SUB: usize = 32; // frames per gain-computer step
const RAMP_S: f64 = 0.2; // a full 0 → 1 change of amount
const THRESHOLD_DB: f32 = -30.0;
const SLOPE: f32 = 0.75; // 4:1
const RMS_S: f64 = 0.010;
const ATTACK_S: f64 = 0.010;
const RELEASE_S: f64 = 0.250;
const CEILING: f32 = 0.891_250_9; // −1 dBFS
const SHELF_HZ: f64 = 120.0;
const SHELF_DB: f64 = -9.0;
const LFE_DB: f32 = -12.0;
const DIALOGUE_DB: f32 = -6.0;

/// 0..=1; NaN and below 0 → 0.
fn amount01(a: f32) -> f32 {
    if a > 0.0 { a.min(1.0) } else { 0.0 }
}

fn toward(from: f32, to: f32, step: f32) -> f32 {
    if from < to { (from + step).min(to) } else { (from - step).max(to) }
}

/// Feed-forward compressor linked across all bed channels, a limiter, and a bass shelf.
pub struct NightMode {
    k_rms: f32,          // detector, per frame
    k_att: f32,          // gain smoothing, per SUB frames
    k_rel: f32,
    k_lim: f32,          // limiter release, per frame
    step: f32,           // amount change per frame
    w: (f64, f64),       // shelf corner: sin, cos
    pos: usize,          // frames into the current step, carried across calls
    amount: f32,         // at the end of the current step
    p: f32,              // mean square of the loudest channel
    r: f32,              // compressor gain in dB at amount 1 (≤ 0)
    g0: [f32; BED],      // linear gain per channel at the start of the current step
    g: [f32; BED],       // and at its end
    lfe2: f32,           // the LFE's squared trim, its weight in the detector
    lim: f32,            // limiter gain at amount 1 (≤ 1)
    c: [f64; 5],         // shelf for `amount`: b0 b1 b2 a1 a2
    z: [[f64; 2]; BED],  // shelf state per channel (LFE's unused)
}

impl NightMode {
    pub fn new(rate: f64) -> NightMode {
        let k = |s: f64, frames: f64| (1.0 - (-frames / (s * rate)).exp()) as f32;
        let w = TAU * SHELF_HZ / rate;
        let mut n = NightMode {
            k_rms: k(RMS_S, 1.0),
            k_att: k(ATTACK_S, SUB as f64),
            k_rel: k(RELEASE_S, SUB as f64),
            k_lim: k(RELEASE_S, 1.0),
            step: (1.0 / (RAMP_S * rate)) as f32,
            w: (w.sin(), w.cos()),
            pos: 0,
            amount: 0.0,
            p: 0.0,
            r: 0.0,
            g0: [1.0; BED],
            g: [1.0; BED],
            lfe2: 1.0,
            lim: 1.0,
            c: [1.0, 0.0, 0.0, 0.0, 0.0],
            z: [[0.0; 2]; BED],
        };
        n.reset();
        n
    }

    /// Forget all history; the next non-zero amount ramps in from a bypass.
    fn reset(&mut self) {
        (self.pos, self.amount, self.p, self.r, self.lim) = (0, 0.0, 1e-25, 0.0, 1.0);
        (self.g0, self.g, self.lfe2, self.z) = ([1.0; BED], [1.0; BED], 1.0, [[0.0; 2]; BED]);
        self.c = self.shelf(0.0);
    }

    /// RBJ low shelf, S = 1, at SHELF_DB · amount.
    fn shelf(&self, amount: f32) -> [f64; 5] {
        let a = 10f64.powf(SHELF_DB * amount as f64 / 40.0);
        let (s, c) = self.w;
        let q = 2.0 * a.sqrt() * s / 2.0 * std::f64::consts::SQRT_2;
        let a0 = (a + 1.0) + (a - 1.0) * c + q;
        [
            a * ((a + 1.0) - (a - 1.0) * c + q) / a0,
            2.0 * a * ((a - 1.0) - (a + 1.0) * c) / a0,
            a * ((a + 1.0) - (a - 1.0) * c - q) / a0,
            -2.0 * ((a - 1.0) + (a + 1.0) * c) / a0,
            ((a + 1.0) + (a - 1.0) * c - q) / a0,
        ]
    }

    /// amount 0..=1. At 1: threshold −30 dBFS (RMS, 10 ms), ratio 4:1, attack 10 ms, release 250 ms,
    /// no make-up (loudness only ever cuts), then a limiter at −1 dBFS; low shelf −9 dB at 120 Hz on
    /// every channel but LFE; LFE −12 dB. At 0: bit-exact bypass. In between: parameters interpolate
    /// linearly in dB (the limiter's gain linearly). `amount` is a target, reached over 200 ms for 0 → 1.
    /// The detector sees the bed before the shelf, so bass is compressed like everything else, and the
    /// LFE at the level its trim leaves it. Everything but the per-sample work happens once every 32
    /// frames, wherever the calls split them, so the output does not depend on how pushes are sized.
    /// A sample that is not finite or beyond ±1e6 counts as 0.
    pub fn process(&mut self, bed: &mut [f32], amount: f32) {
        let want = amount01(amount);
        for f in bed.chunks_exact_mut(BED) {
            if self.pos == 0 {
                if self.amount == 0.0 && want == 0.0 {
                    return; // bypass; the state was reset when the amount reached 0
                }
                self.begin_step(want);
            }
            let t = (self.pos + 1) as f32 / SUB as f32;
            let mut loud = 0f32;
            for (c, x) in f.iter_mut().enumerate() {
                *x = if x.abs() <= 1e6 { *x } else { 0.0 };
                loud = loud.max(*x * *x * if c == LFE { self.lfe2 } else { 1.0 });
            }
            // lean: the loudest channel per sample reads dense uncorrelated multichannel content up to 2.4 dB hot; take the max of per-channel RMS if dense 5.1 sounds over-compressed
            // The floor keeps the mean square out of the denormal range in silence (−250 dB).
            self.p += (loud + 1e-25 - self.p) * self.k_rms;
            let [b0, b1, b2, a1, a2] = self.c;
            let mut peak = 0f32;
            for (c, (x, z)) in f.iter_mut().zip(&mut self.z).enumerate() {
                let y = if c == LFE {
                    *x // the LFE gets its trim, not the shelf as well
                } else {
                    // A DC far below hearing keeps the decaying state out of the denormal range.
                    let v = *x as f64 + 1e-20;
                    let y = b0 * v + z[0];
                    z[0] = b1 * v - a1 * y + z[1];
                    z[1] = b2 * v - a2 * y;
                    y as f32
                };
                *x = y * (self.g0[c] + (self.g[c] - self.g0[c]) * t);
                peak = peak.max(x.abs());
            }
            // lean: no look-ahead, so a peak is caught in one sample (a brief hard knee); add ~1 ms look-ahead and report it as latency if limiting is audible
            self.lim = (self.lim + (1.0 - self.lim) * self.k_lim).min(CEILING / peak);
            let w = 1.0 - self.amount * (1.0 - self.lim);
            f.iter_mut().for_each(|x| *x *= w);
            self.pos += 1;
            if self.pos == SUB {
                self.pos = 0;
                let finite = self.p.is_finite() && self.r.is_finite() && self.z.as_flattened().iter().all(|v| v.is_finite());
                if self.amount == 0.0 || !finite {
                    self.reset();
                }
            }
        }
    }

    /// The start of a 32-frame step: the amount moves, the gain computer runs, the gains to ramp to.
    fn begin_step(&mut self, want: f32) {
        // lean: the amount only advances while audio is pushed; a change made with capture stopped waits for it, harmless as nothing plays then
        let a = toward(self.amount, want, self.step * SUB as f32);
        if a != self.amount {
            self.c = self.shelf(a);
        }
        // Gain computer from the level so far: one step behind (≤ 0.7 ms), no look-ahead.
        let over = 10.0 * self.p.log10() - THRESHOLD_DB;
        let target = -SLOPE * over.max(0.0);
        self.r += (target - self.r) * if target < self.r { self.k_att } else { self.k_rel };
        if self.r > -1e-6 {
            self.r = 0.0; // keeps a decaying release out of the denormal range
        }
        let (main, lfe) = (10f32.powf(a * self.r / 20.0), 10f32.powf(a * LFE_DB / 20.0));
        self.g0 = self.g;
        self.g = std::array::from_fn(|c| if c == LFE { main * lfe } else { main });
        (self.lfe2, self.amount) = (lfe * lfe, a);
    }
}

/// Dialogue lift, cut-only: every bed channel except C is cut by up to 6 dB.
// lean: with an empty C (stereo with upmix Off or Ambience) this only makes things quieter; a mid/side
// lift would be a second algorithm, add one only if the owner wants dialogue lift on plain stereo
pub struct Dialogue {
    gain: f32, // on every channel but C, in effect
    step: f32, // per frame
}

impl Dialogue {
    pub fn new(rate: f64) -> Dialogue {
        Dialogue { gain: 1.0, step: ((1.0 - 10f64.powf(DIALOGUE_DB as f64 / 20.0)) / (RAMP_S * rate)) as f32 }
    }

    /// amount 0..=1, a target reached over 200 ms for 0 → 1. At 0: bit-exact bypass.
    pub fn process(&mut self, bed: &mut [f32], amount: f32) {
        let a = amount01(amount);
        let want = if a == 0.0 { 1.0 } else { 10f32.powf(DIALOGUE_DB * a / 20.0) };
        if self.gain == 1.0 && want == 1.0 {
            return;
        }
        for f in bed.chunks_exact_mut(BED) {
            self.gain = toward(self.gain, want, self.step);
            for (c, x) in f.iter_mut().enumerate() {
                *x *= if c == C { 1.0 } else { self.gain };
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::upmix3d::tests::ALLOCS;
    use std::cell::Cell;
    use std::time::Instant;

    const FS: f64 = 48_000.0;
    const L: usize = 0;
    const R: usize = 1;

    fn xorshift(x: &mut u64) -> f32 {
        *x ^= *x << 13;
        *x ^= *x >> 7;
        *x ^= *x << 17;
        (*x >> 40) as f32 / (1u64 << 23) as f32 - 1.0 // -1..1
    }

    /// Noise band-limited to about 300 Hz – 3.4 kHz, scaled to an RMS of `db` dBFS.
    fn speech(seed: u64, n: usize, db: f64) -> Vec<f32> {
        let a = |f: f64| (1.0 - (-TAU * f / FS).exp()) as f32;
        let (a_hp, a_lp) = (a(300.0), a(3400.0));
        let (mut x, mut lo, mut band) = (seed, 0.0f32, 0.0f32);
        let v: Vec<f32> = (0..n)
            .map(|_| {
                let w = xorshift(&mut x);
                lo += a_hp * (w - lo);
                band += a_lp * ((w - lo) - band);
                band
            })
            .collect();
        let k = 10f64.powf(db / 20.0) / rms(&v);
        v.iter().map(|s| (*s as f64 * k) as f32).collect()
    }

    fn sine(f: f64, a: f64, n: usize) -> Vec<f32> {
        (0..n).map(|i| (a * (TAU * f * i as f64 / FS).sin()) as f32).collect()
    }

    fn rms(x: &[f32]) -> f64 {
        (x.iter().map(|v| (*v as f64).powi(2)).sum::<f64>() / x.len() as f64).sqrt()
    }

    fn db(x: &[f32]) -> f64 {
        20.0 * rms(x).log10()
    }

    /// A bed with `sig` on the given channels, silence elsewhere.
    fn bed(sig: &[f32], chans: &[usize]) -> Vec<f32> {
        sig.iter().flat_map(|v| std::array::from_fn::<f32, BED, _>(|c| if chans.contains(&c) { *v } else { 0.0 })).collect()
    }

    fn channel(bed: &[f32], c: usize) -> Vec<f32> {
        bed.iter().skip(c).step_by(BED).copied().collect()
    }

    /// Processed in 512-frame blocks, as a capture callback would hand it over.
    fn night(bed: &mut [f32], amount: f32) -> NightMode {
        let mut n = NightMode::new(FS);
        for b in bed.chunks_mut(512 * BED) {
            n.process(b, amount);
        }
        n
    }

    #[test]
    fn night_zero_is_bypass() {
        let mut x = 7u64;
        let mut v: Vec<f32> = (0..BED * 10_000).map(|_| xorshift(&mut x) * 3.0).collect();
        v[5] = f32::NAN;
        v[11] = 1e-40; // subnormal
        v[17] = 1e9;
        let before: Vec<u32> = v.iter().map(|s| s.to_bits()).collect();
        let mut n = night(&mut v, 0.0);
        let mut d = Dialogue::new(FS);
        d.process(&mut v, 0.0);
        d.process(&mut v, f32::NAN);
        n.process(&mut v, f32::NAN);
        n.process(&mut v, -1.0);
        assert!(v.iter().map(|s| s.to_bits()).eq(before.iter().copied()), "amount 0 changed the bed");
        // On, then back to 0: once the ramp has ended it is a bypass again.
        let mut w = speech(1, 48_000, -10.0);
        let mut b = bed(&w, &[L, R]);
        n.process(&mut b, 1.0);
        d.process(&mut b, 1.0);
        let mut b = bed(&w, &[L, R]);
        n.process(&mut b, 0.0);
        d.process(&mut b, 0.0);
        w.reverse();
        let mut b = bed(&w, &[L, R, C, LFE]);
        let want = b.clone();
        n.process(&mut b, 0.0);
        d.process(&mut b, 0.0);
        assert!(b.iter().zip(&want).all(|(a, w)| a.to_bits() == w.to_bits()), "back at 0 is not a bypass");
    }

    #[test]
    fn night_tames_loud_and_lifts_quiet() {
        // 1 s of speech-band noise at −40 dBFS RMS, then 1 s at −6 dBFS: 34 dB apart.
        let mut sig = speech(3, 48_000, -40.0);
        sig.extend(speech(4, 48_000, -6.0));
        let input = sig.clone();
        let mut b = bed(&sig, &[L, R]);
        night(&mut b, 1.0);
        let out = channel(&b, L);
        let (q, burst, settled) = (24_000..48_000, 48_000..96_000, 72_000..96_000);
        let quiet = db(&out[q.clone()]);
        let gap_in = db(&input[settled.clone()]) - db(&input[q.clone()]);
        let gap_settled = db(&out[settled]) - quiet;
        let gap_whole = db(&out[burst]) - quiet;
        let peak = b.iter().fold(0f32, |p, v| p.max(v.abs()));
        let input_peak = input.iter().fold(0f32, |p, v| p.max(v.abs()));
        eprintln!(
            "night: input gap {gap_in:.2} dB; out gap settled {gap_settled:.2} dB (bound 16), whole burst {gap_whole:.2} dB \
             (bound 18); quiet in {:.2} out {quiet:.2} dBFS; peak in {:.2} out {:.3} dBFS",
            db(&input[q]),
            20.0 * (input_peak as f64).log10(),
            20.0 * (peak as f64).log10()
        );
        assert!((gap_in - 34.0).abs() < 0.1);
        // The 10 ms attack is part of the design: the burst's first moments pass before the gain
        // settles. Settled (the burst's second half) the gap is at most 16 dB; over the whole burst 18.
        assert!(gap_settled <= 16.0, "settled gap {gap_settled} dB");
        assert!(gap_whole <= 18.0, "whole-burst gap {gap_whole} dB");
        // Quiet speech is not cut (the lift is relative: everything loud is cut instead).
        assert!(quiet > -41.0, "quiet speech cut to {quiet} dBFS");
        assert!(peak <= CEILING * (1.0 + 1e-6), "peak {peak}");
    }

    #[test]
    fn night_cuts_bass() {
        // Same level, same compression (the detector is before the shelf); the shelf then cuts 60 Hz.
        let level = |f: f64| {
            let mut b = bed(&sine(f, 0.5, 96_000), &[L]);
            night(&mut b, 1.0);
            db(&channel(&b, L)[48_000..])
        };
        let input = db(&sine(1000.0, 0.5, 96_000)[48_000..]);
        let compressed = input - SLOPE as f64 * (input - THRESHOLD_DB as f64);
        let (lo, mid) = (level(60.0), level(1000.0));
        eprintln!("night bass: in {input:.2}, compressed {compressed:.2}; 1 kHz {mid:.2}, 60 Hz {lo:.2} ({:.2} dB below 1 kHz)", mid - lo);
        assert!(mid - lo >= 8.0, "60 Hz only {} dB down", mid - lo);
        assert!((mid - compressed).abs() <= 1.0, "1 kHz at {mid}, compressed level {compressed}");
    }

    #[test]
    fn night_channels_stay_linked() {
        // A loud L and a quiet R carrying the same signal: one gain for both at every sample.
        let sig = speech(5, 96_000, -6.0);
        let mut b: Vec<f32> = sig.iter().flat_map(|v| [*v, 0.01 * v, 0.0, 0.0, 0.3 * v, 0.0]).collect();
        night(&mut b, 1.0);
        let mut worst = 0f64;
        for f in b.chunks_exact(BED).filter(|f| f[L].abs() > 1e-3) {
            worst = worst.max((f[R] as f64 / f[L] as f64 / 0.01 - 1.0).abs());
            worst = worst.max((f[4] as f64 / f[L] as f64 / 0.3 - 1.0).abs());
        }
        eprintln!("night link: worst relative gain difference {worst:e}");
        assert!(worst < 1e-5, "gains differ by {worst}");
    }

    #[test]
    fn night_gain_never_exceeds_one() {
        let mut full = sine(1000.0, 1.0, 9_600);
        full.extend(vec![0.0; 9_600]);
        full.extend(sine(1000.0, 1.0, 9_600));
        let signals: [(&str, Vec<f32>); 4] = [
            ("silence", vec![0.0; 48_000]),
            ("-40 dBFS noise", speech(6, 48_000, -40.0)),
            ("full-scale bursts", full),
            ("non-finite", (0..48_000).map(|i| [f32::NAN, f32::INFINITY, 0.5, f32::NEG_INFINITY][i % 4]).collect()),
        ];
        for (name, sig) in signals {
            let mut n = NightMode::new(FS);
            let mut b = bed(&sig, &[L, C, LFE]);
            let input: f64 = b.iter().filter(|v| v.is_finite()).map(|v| (*v as f64).powi(2)).sum();
            // One frame at a time, so every gain the compressor ever holds is checked.
            for f in b.chunks_exact_mut(BED) {
                n.process(f, 1.0);
                assert!(n.g.iter().all(|g| *g <= 1.0) && n.lim <= 1.0 && n.r <= 0.0, "{name}: {:?} {} {}", n.g, n.lim, n.r);
            }
            let output: f64 = b.iter().map(|v| (*v as f64).powi(2)).sum();
            assert!(b.iter().all(|v| v.is_finite()), "{name}: not finite");
            // 1e-30: the shelf's anti-denormal DC (about −400 dBFS) is the only thing silence gets.
            assert!(output <= input * (1.0 + 1e-6) + 1e-30, "{name}: energy {output} > {input}");
        }
    }

    #[test]
    fn night_non_finite_does_not_latch() {
        let mut n = NightMode::new(FS);
        let tone = sine(1000.0, 0.5, 48_000);
        let mut b = bed(&tone, &[L]);
        n.process(&mut b, 1.0);
        let mut junk = [f32::NAN, f32::INFINITY, 1e30, -1e30, f32::NEG_INFINITY, 0.0].repeat(4800);
        n.process(&mut junk, 1.0);
        assert!(junk.iter().all(|v| v.is_finite()));
        let mut b = bed(&tone, &[L]);
        n.process(&mut b, 1.0);
        let mut fresh = bed(&tone, &[L]);
        night(&mut fresh, 1.0);
        let (after, clean) = (db(&channel(&b, L)[24_000..]), db(&channel(&fresh, L)[24_000..]));
        eprintln!("after junk {after:.3} dBFS, fresh {clean:.3} dBFS");
        assert!((after - clean).abs() < 0.1, "after junk {after}, fresh {clean}");
    }

    #[test]
    fn dialogue_cuts_everything_but_centre() {
        let mut d = Dialogue::new(FS);
        let mut b = vec![0.5f32; BED * 48_000];
        for blk in b.chunks_mut(BED * 480) {
            d.process(blk, 1.0);
        }
        let ramp = (0.2 * FS) as usize;
        for f in b.chunks_exact(BED).skip(ramp) {
            for (c, v) in f.iter().enumerate() {
                let g = 20.0 * (*v as f64 / 0.5).log10();
                if c == C {
                    assert_eq!(*v, 0.5, "C changed");
                } else {
                    assert!((g + 6.0).abs() <= 0.1, "channel {c}: {g} dB");
                }
            }
        }
        // The ramp takes 200 ms and never steps more than it must.
        let l = channel(&b, L);
        assert!(l[ramp - 10] > l[ramp], "reached the cut before 200 ms");
        let step = l.windows(2).map(|w| (w[0] - w[1]).abs()).fold(0f32, f32::max);
        assert!(step <= 0.5 * d.step * 1.01, "step {step}");
        // Half way: −3 dB.
        d.process(&mut b, 0.5);
        let mut b = vec![0.5f32; BED * 48_000];
        d.process(&mut b, 0.5);
        assert!((20.0 * (b[b.len() - BED] as f64 / 0.5).log10() + 3.0).abs() < 0.01);
    }

    #[test]
    fn night_does_not_depend_on_block_size() {
        // 2 s: quiet then loud speech on L, R and C, a 50 Hz rumble in LFE; night ramps in from 0.
        let (mut sig, rumble) = (speech(10, 48_000, -40.0), sine(50.0, 0.3, 96_000));
        sig.extend(speech(11, 48_000, -6.0));
        let src: Vec<f32> = sig.iter().zip(&rumble).flat_map(|(v, r)| [*v, 0.5 * v, 0.7 * v, *r, 0.0, 0.0]).collect();
        let run = |block: usize| {
            let (mut n, mut d, mut b) = (NightMode::new(FS), Dialogue::new(FS), src.clone());
            for blk in b.chunks_mut(block * BED) {
                d.process(blk, 1.0);
                n.process(blk, 1.0);
            }
            b
        };
        let base = run(480);
        for block in [441, 100, 7] {
            let other = run(block);
            let diff = base.iter().zip(&other).map(|(a, b)| (a - b).abs()).fold(0f32, f32::max);
            eprintln!("block {block} vs 480: largest difference {diff:e}");
            assert!(base.iter().zip(&other).all(|(a, b)| a.to_bits() == b.to_bits()), "block {block}: differs by {diff}");
        }
    }

    #[test]
    fn night_lfe_ducks_less_than_the_mains() {
        // A loud 50 Hz in the LFE, or the same in L and R, under a quiet centre tone: how much the
        // linked gain pulls the centre down. The detector hears the LFE after its −12 dB trim.
        let (rumble, voice) = (sine(50.0, 0.5, 96_000), sine(1000.0, 0.01, 96_000));
        let reduction = |chans: &[usize]| {
            let mut b: Vec<f32> =
                rumble.iter().zip(&voice).flat_map(|(r, v)| std::array::from_fn::<f32, BED, _>(|c| if c == C { *v } else if chans.contains(&c) { *r } else { 0.0 })).collect();
            night(&mut b, 1.0);
            db(&voice[48_000..]) - db(&channel(&b, C)[48_000..])
        };
        let (mains, lfe) = (reduction(&[L, R]), reduction(&[LFE]));
        eprintln!("centre pulled down {mains:.2} dB by 50 Hz in L/R, {lfe:.2} dB by the same in the LFE");
        assert!(mains - lfe >= 6.0, "LFE ducks only {} dB less", mains - lfe);
    }

    #[test]
    fn process_does_not_allocate() {
        let sig = speech(8, 30_000, -6.0);
        let mut b = bed(&sig, &[L, R, C, LFE]);
        let (mut n, mut d) = (NightMode::new(FS), Dialogue::new(FS));
        let before = ALLOCS.with(Cell::get);
        let mut at = 0;
        for (k, block) in [1, 31, 33, 480, 512, 4096, 7000].into_iter().enumerate() {
            let blk = &mut b[BED * at..BED * (at + block)];
            d.process(blk, 1.0);
            n.process(blk, if k == 5 { 0.0 } else { 1.0 });
            at += block;
        }
        assert_eq!(ALLOCS.with(Cell::get) - before, 0, "process allocated");
    }

    #[test]
    fn cost_per_second() {
        let sig = speech(9, 480_000, -12.0);
        let src = bed(&sig, &[L, R, C, LFE, 4, 5]);
        let time = |night_on: bool, dialogue_on: bool| {
            let (mut n, mut d, mut b) = (NightMode::new(FS), Dialogue::new(FS), src.clone());
            let t = Instant::now();
            for blk in b.chunks_mut(512 * BED) {
                d.process(blk, dialogue_on as u8 as f32);
                n.process(blk, night_on as u8 as f32);
            }
            std::hint::black_box(&b);
            t.elapsed() / 10
        };
        let (off, dlg, ngt, both) = (time(false, false), time(false, true), time(true, false), time(true, true));
        eprintln!("per second of 48 kHz 5.1: both off {off:?}, dialogue {dlg:?}, night {ngt:?}, both {both:?}");
        if !cfg!(debug_assertions) {
            assert!(both.as_secs_f64() < 0.02, "both on: {both:?} per second");
        }
    }
}

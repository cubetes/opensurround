//! Active stereo → 5.1 upmix in the frequency domain (STFT, sqrt-Hann, 50% overlap).
use crate::fft::RealFft;
use crate::BED;

pub const WINDOW: usize = 1024;
pub const HOP: usize = 512;

const BINS: usize = WINDOW / 2 + 1;
const EPS: f32 = 1e-12; // far below the power of any audible bin (full scale is ~1e5)
const SMOOTH_S: f64 = 0.05;
const BASS_HZ: f64 = 120.0;
/// Each output: (bed channel, gain row, weight of L, weight of R). Gain rows: 0 front, 1 centre, 2 surround.
const OUT: [(usize, usize, f32, f32); 5] = [(0, 0, 1.0, 0.0), (1, 0, 0.0, 1.0), (2, 1, 1.0, 1.0), (4, 2, 1.0, 0.0), (5, 2, 0.0, 1.0)];

/// Stereo to 5.1 bed by per-bin coherence and pan. Real-time safe: no allocation after `new`.
pub struct Upmix3d {
    fft: RealFft,
    win: Vec<f32>, // sqrt-Hann, used for analysis and synthesis
    alpha: f32,    // one-pole smoothing per hop
    cut: usize,    // bins below this (120 Hz) are not steered
    inp: [Vec<f32>; 2], // the last WINDOW input frames, per channel
    fill: usize,        // frames of the current hop received so far
    ready: Vec<f32>,    // HOP finished bed frames, played out while the next hop fills
    acc: [Vec<f32>; 5], // overlap-add, per entry of OUT
    spec: [[Vec<f32>; 4]; 2], // the last two frames' spectra, bins 0..BINS: L re, L im, R re, R im
    pll: Vec<f32>,
    prr: Vec<f32>,
    plr: Vec<f32>, // Re(L·conj R); only the real part is used
    gain: [[Vec<f32>; 3]; 2], // the last two frames' gains
    cur: usize,  // index of the latest frame in `spec` and `gain`
    hops: usize, // frames analysed since the last reset, up to 2
    synth: bool, // the output is being synthesised
    t: Vec<f32>, // WINDOW frames of scratch
    xr: Vec<f32>,
    xi: Vec<f32>,
}

impl Upmix3d {
    pub fn new(sample_rate: f64) -> Upmix3d {
        let v = |n: usize| vec![0.0f32; n];
        Upmix3d {
            fft: RealFft::new(WINDOW),
            win: (0..WINDOW).map(|i| (std::f64::consts::PI * i as f64 / WINDOW as f64).sin() as f32).collect(),
            alpha: (1.0 - (-(HOP as f64 / sample_rate) / SMOOTH_S).exp()) as f32,
            cut: ((BASS_HZ * WINDOW as f64 / sample_rate).ceil() as usize).min(BINS),
            inp: [v(WINDOW), v(WINDOW)],
            fill: 0,
            ready: v(HOP * BED),
            acc: std::array::from_fn(|_| v(WINDOW)),
            spec: std::array::from_fn(|_| std::array::from_fn(|_| v(BINS))),
            pll: v(BINS),
            prr: v(BINS),
            plr: v(BINS),
            gain: std::array::from_fn(|_| std::array::from_fn(|_| v(BINS))),
            cur: 0,
            hops: 0,
            synth: true,
            t: v(WINDOW),
            xr: v(BINS),
            xi: v(BINS),
        }
    }

    /// Forget all history, as if new. No allocation.
    pub fn reset(&mut self) {
        let Upmix3d { inp, fill, ready, acc, pll, prr, plr, hops, .. } = self;
        (*fill, *hops) = (0, 0);
        for v in inp.iter_mut().chain(acc.iter_mut()).chain([ready, pll, prr, plr]) {
            v.fill(0.0);
        }
    }

    pub fn latency_frames(&self) -> usize {
        WINDOW
    }

    /// Whether `process` synthesises its output (on by default). Off, it only analyses (the inverse
    /// transforms, two thirds of the cost, are skipped) and its output is stale. Turning it back on
    /// re-synthesises the last two analysed frames, so the output is bit for bit what it would have
    /// been had it stayed on. No allocation.
    pub fn set_synthesis(&mut self, on: bool) {
        if on && !self.synth {
            self.acc.iter_mut().for_each(|a| a.fill(0.0));
            // Older first; only frames since the last reset, which cleared the overlap-add.
            for b in [1 - self.cur, self.cur].into_iter().skip(2 - self.hops) {
                self.synthesise(b);
            }
        }
        self.synth = on;
    }

    /// stereo → bed, any block size. strength 0..=1 blends from plain stereo (0) to full 3D (1).
    /// Every output channel carries the same latency, including at strength 0.
    pub fn process(&mut self, stereo: &[f32], strength: f32, bed: &mut [f32]) {
        let s = if strength.is_finite() { strength.clamp(0.0, 1.0) } else { 0.0 };
        let frames = (stereo.len() / 2).min(bed.len() / BED);
        let mut at = 0;
        while at < frames {
            // Up to the end of the current hop at once.
            let n = (HOP - self.fill).min(frames - at);
            let i = WINDOW - HOP + self.fill;
            let [l, r] = &mut self.inp;
            for ((x, l), r) in stereo[2 * at..2 * (at + n)].chunks_exact(2).zip(&mut l[i..i + n]).zip(&mut r[i..i + n]) {
                (*l, *r) = (x[0], x[1]);
            }
            bed[BED * at..BED * (at + n)].copy_from_slice(&self.ready[BED * self.fill..BED * (self.fill + n)]);
            (self.fill, at) = (self.fill + n, at + n);
            if self.fill == HOP {
                self.fill = 0;
                self.hop(s);
            }
        }
    }

    /// One STFT frame over `inp`: analyse and steer into the next `spec` and `gain`, then (when on)
    /// synthesise it.
    // lean: no zero padding, so per-bin gains wrap in time within the frame (pre-echo on transients); zero-pad to 2×WINDOW if cymbals or applause smear
    fn hop(&mut self, s: f32) {
        self.cur = 1 - self.cur;
        self.hops = (self.hops + 1).min(2);
        let Upmix3d { fft, win, alpha, cut, inp, spec, pll, prr, plr, gain, cur, t, .. } = self;
        let [lr, li, rr, ri] = &mut spec[*cur];
        for (x, (re, im)) in inp.iter().zip([(lr, li), (rr, ri)]) {
            for ((t, x), w) in t.iter_mut().zip(x).zip(win.iter()) {
                *t = x * w;
            }
            fft.forward(t, re, im);
        }
        let [lr, li, rr, ri] = &spec[*cur];
        let [gf, gc, gs] = &mut gain[*cur];
        let powers = pll.iter_mut().zip(prr.iter_mut()).zip(plr.iter_mut());
        for (((pl, pr), px), ((a, b), (c, d))) in powers.zip(lr.iter().zip(li).zip(rr.iter().zip(ri))) {
            let (l, r, x) = (*pl + *alpha * (a * a + b * b - *pl), *pr + *alpha * (c * c + d * d - *pr), *px + *alpha * (a * c + b * d - *px));
            let ok = (l + r + x).is_finite(); // overflowed: forget rather than poison forever
            (*pl, *pr, *px) = if ok { (l, r, x) } else { (0.0, 0.0, 0.0) };
        }
        // lean: hard edge between unsteered and steered bins; taper over an octave if bass sounds split between front and centre
        let cut = *cut;
        (gf[..cut].fill(1.0), gc[..cut].fill(0.0), gs[..cut].fill(0.0));
        let gains = gf[cut..].iter_mut().zip(&mut gc[cut..]).zip(&mut gs[cut..]);
        for (((gf, gc), gs), ((&pl, &pr), &px)) in gains.zip(pll[cut..].iter().zip(&prr[cut..]).zip(&plr[cut..])) {
            let norm = (pl * pr + EPS).sqrt();
            let (phi, psi) = ((px.max(0.0) / norm).min(1.0), ((-px).max(0.0) / norm).min(1.0));
            let p = (pr - pl) / (pl + pr + EPS);
            // A hard-panned source is primary, not ambient (PCA share; = φ when the channels are balanced).
            // Anti-phase content (ψ) is ambient even when panned: C's L + R would cancel it.
            let phi = (p * p * (1.0 - psi * psi) + (1.0 - p * p) * phi * phi).sqrt().min(1.0);
            let c = 1.0 - p.abs();
            *gf = (1.0 - s * (phi * c + (1.0 - phi) * 0.5)).max(0.0).sqrt();
            *gc = s * (phi * c).sqrt() * 0.7071;
            *gs = s * ((1.0 - phi) * 0.5).sqrt();
        }
        for x in inp.iter_mut() {
            x.copy_within(HOP.., 0);
        }
        if self.synth {
            self.synthesise(self.cur);
        }
    }

    /// Frame `b` of `spec` and `gain` into the overlap-add, and the next HOP frames into `ready`.
    fn synthesise(&mut self, b: usize) {
        let Upmix3d { fft, win, ready, acc, spec, gain, t, xr, xi, .. } = self;
        let [lr, li, rr, ri] = &spec[b];
        for ((ch, row, wl, wr), acc) in OUT.into_iter().zip(acc.iter_mut()) {
            let g: &[f32] = &gain[b][row];
            for ((((xr, xi), g), (lr, li)), (rr, ri)) in xr.iter_mut().zip(xi.iter_mut()).zip(g).zip(lr.iter().zip(li)).zip(rr.iter().zip(ri)) {
                (*xr, *xi) = (g * (wl * lr + wr * rr), g * (wl * li + wr * ri));
            }
            fft.inverse(xr, xi, t); // real gains keep the spectrum Hermitian, so the output is real
            for ((a, t), w) in acc.iter_mut().zip(t.iter()).zip(win.iter()) {
                *a += t * w;
            }
            for j in 0..HOP {
                ready[j * BED + ch] = acc[j];
            }
            acc.copy_within(HOP.., 0);
            acc[WINDOW - HOP..].fill(0.0);
        }
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use std::alloc::{GlobalAlloc, Layout, System};
    use std::cell::Cell;
    use std::f64::consts::TAU;

    const FS: f64 = 48_000.0;
    const SETTLE: usize = 24_000; // 0.5 s
    const MEASURE: usize = 48_000; // 1 s
    const N: usize = SETTLE + MEASURE + WINDOW + 1000;
    const L: usize = 0;
    const R: usize = 1;
    const C: usize = 2;
    const LS: usize = 4;
    const RS: usize = 5;

    fn xorshift(x: &mut u64) -> f32 {
        *x ^= *x << 13;
        *x ^= *x >> 7;
        *x ^= *x << 17;
        (*x >> 40) as f32 / (1u64 << 23) as f32 - 1.0 // -1..1
    }

    fn noise(seed: u64) -> Vec<f32> {
        let mut x = seed;
        (0..N).map(|_| 0.5 * xorshift(&mut x)).collect()
    }

    /// A 1 kHz sine plus noise band-limited to about 300 Hz – 3.4 kHz.
    fn speech(seed: u64) -> Vec<f32> {
        let a = |f: f64| (1.0 - (-TAU * f / FS).exp()) as f32;
        let (a_hp, a_lp) = (a(300.0), a(3400.0));
        let (mut x, mut lo, mut band) = (seed, 0.0f32, 0.0f32);
        (0..N)
            .map(|i| {
                let w = xorshift(&mut x);
                lo += a_hp * (w - lo);
                band += a_lp * (w - lo - band);
                0.3 * (TAU * 1000.0 * i as f64 / FS).sin() as f32 + band
            })
            .collect()
    }

    fn sine(f: f64) -> Vec<f32> {
        (0..N).map(|i| (0.5 * (TAU * f * i as f64 / FS).sin()) as f32).collect()
    }

    fn stereo(l: &[f32], r: &[f32]) -> Vec<f32> {
        l.iter().zip(r).flat_map(|(a, b)| [*a, *b]).collect()
    }

    fn run(st: &[f32], strength: f32, block: usize) -> Vec<f32> {
        run_at(FS, st, strength, block)
    }

    fn run_at(fs: f64, st: &[f32], strength: f32, block: usize) -> Vec<f32> {
        let mut u = Upmix3d::new(fs);
        let mut bed = vec![7.0; st.len() / 2 * BED];
        for (s, b) in st.chunks(block * 2).zip(bed.chunks_mut(block * BED)) {
            u.process(s, strength, b);
        }
        bed
    }

    /// Per bed channel, energy over the measured second (the output is WINDOW frames late).
    fn energies(bed: &[f32]) -> [f64; BED] {
        let mut e = [0.0; BED];
        for f in bed.chunks(BED).skip(SETTLE + WINDOW).take(MEASURE) {
            for (e, v) in e.iter_mut().zip(f) {
                *e += (*v as f64).powi(2);
            }
        }
        e
    }

    fn input_energy(st: &[f32]) -> f64 {
        st[2 * SETTLE..2 * (SETTLE + MEASURE)].iter().map(|v| (*v as f64).powi(2)).sum()
    }

    fn shares(st: &[f32]) -> [f64; BED] {
        shares_of(&run(st, 1.0, 512))
    }

    fn shares_of(bed: &[f32]) -> [f64; BED] {
        let e = energies(bed);
        let t: f64 = e.iter().sum();
        let s = e.map(|x| x / t);
        eprintln!("shares L {:.4} R {:.4} C {:.4} LFE {:.4} Ls {:.4} Rs {:.4}", s[0], s[1], s[2], s[3], s[4], s[5]);
        s
    }

    fn mono() -> Vec<f32> {
        let v = speech(1);
        stereo(&v, &v)
    }
    fn hard_left() -> Vec<f32> {
        stereo(&speech(1), &[0.0; N])
    }
    fn uncorrelated() -> Vec<f32> {
        stereo(&noise(1), &noise(2))
    }
    fn out_of_phase() -> Vec<f32> {
        let v = speech(1);
        stereo(&v, &v.iter().map(|x| -x).collect::<Vec<f32>>())
    }

    #[test]
    fn latency_is_one_window() {
        assert_eq!(Upmix3d::new(FS).latency_frames(), WINDOW);
    }

    #[test]
    fn strength_zero_is_delayed_stereo() {
        let st = uncorrelated();
        let err = delay_error(&st, &run(&st, 0.0, 512));
        eprintln!("strength 0: max error {err:e}");
        assert!(err <= 1e-4, "max error {err}");
    }

    /// Largest difference between L, R and the input WINDOW frames earlier; C, LFE, Ls, Rs must be exactly 0.
    fn delay_error(st: &[f32], bed: &[f32]) -> f32 {
        let mut err = 0.0f32;
        for (i, f) in bed.chunks(BED).enumerate() {
            let want = if i < WINDOW { [0.0, 0.0] } else { [st[2 * (i - WINDOW)], st[2 * (i - WINDOW) + 1]] };
            err = err.max((f[L] - want[0]).abs()).max((f[R] - want[1]).abs());
            assert!(f[C] == 0.0 && f[3] == 0.0 && f[LS] == 0.0 && f[RS] == 0.0, "frame {i}: {f:?}");
        }
        err
    }

    #[test]
    fn spatial_at_44100_hz() {
        let fs = 44_100.0;
        let st = uncorrelated();
        let err = delay_error(&st, &run_at(fs, &st, 0.0, 480));
        let s = shares_of(&run_at(fs, &mono(), 1.0, 441));
        eprintln!("44.1 kHz: strength 0 max error {err:e}; mono C {:.4}, Ls+Rs {:.4}", s[C], s[LS] + s[RS]);
        assert!(err <= 1e-4, "max error {err}");
        assert!(s[C] >= 0.85, "C {}", s[C]);
        assert!(s[LS] + s[RS] < 0.02, "Ls + Rs {}", s[LS] + s[RS]);
    }

    #[test]
    fn reset_forgets_everything() {
        let st = uncorrelated();
        let mut u = Upmix3d::new(FS);
        let mut a = vec![0.0; st.len() / 2 * BED];
        u.process(&st[..2 * 5000], 0.7, &mut a[..BED * 5000]);
        u.reset();
        u.process(&st, 0.7, &mut a);
        assert!(a == run(&st, 0.7, st.len() / 2), "reset differs from new");
    }

    #[test]
    fn synthesis_back_on_is_bit_exact() {
        let (a, b) = (speech(5), noise(6));
        let st = stereo(&a, &a.iter().zip(&b).map(|(s, n)| 0.6 * s + 0.4 * n).collect::<Vec<f32>>());
        // Synthesis off for some 480-frame blocks: one block alone (within one hop), across a reset
        // (back on one hop after it), and through a reset back on before its first hop.
        let off = |k: usize| matches!(k, 3..=9 | 20 | 39..=41 | 60..=70);
        let run = |gate: bool| {
            let mut u = Upmix3d::new(FS);
            let mut bed = vec![7.0; st.len() / 2 * BED];
            for (k, (s, b)) in st.chunks(960).zip(bed.chunks_mut(480 * BED)).enumerate() {
                if k == 40 || k == 70 {
                    u.reset();
                }
                u.set_synthesis(!(gate && off(k)));
                u.process(s, 0.9, b);
            }
            bed
        };
        let (base, gated) = (run(false), run(true));
        assert!(base.iter().any(|v| v.abs() > 0.1));
        for (k, (x, y)) in base.chunks(480 * BED).zip(gated.chunks(480 * BED)).enumerate().filter(|(k, _)| !off(*k)) {
            assert!(x.iter().zip(y).all(|(x, y)| x.to_bits() == y.to_bits()), "block {k} differs");
        }
    }

    #[test]
    fn mono_goes_to_centre() {
        let s = shares(&mono());
        assert!(s[C] >= 0.85, "C {}", s[C]);
        assert!(s[LS] + s[RS] < 0.02, "Ls + Rs {}", s[LS] + s[RS]);
    }

    #[test]
    fn hard_left_stays_left() {
        let s = shares(&hard_left());
        assert!(s[L] >= 0.90, "L {}", s[L]);
        assert!(s[C] < 0.05, "C {}", s[C]);
    }

    #[test]
    fn half_left_pan_stays_front() {
        let v = speech(1);
        let s = shares(&stereo(&v, &v.iter().map(|x| 0.5 * x).collect::<Vec<f32>>()));
        assert!(s[LS] + s[RS] < 0.05, "Ls + Rs {}", s[LS] + s[RS]);
        assert!(s[L] > s[R], "L {} R {}", s[L], s[R]);
    }

    #[test]
    fn panned_out_of_phase_goes_behind() {
        let v = speech(1);
        let st = stereo(&v, &v.iter().map(|x| -0.577 * x).collect::<Vec<f32>>());
        let bed = run(&st, 1.0, 512);
        let db = 10.0 * (energies(&bed).iter().sum::<f64>() / input_energy(&st)).log10();
        let s = shares_of(&bed);
        eprintln!("panned out of phase: {db:+.3} dB, Ls+Rs {:.4}", s[LS] + s[RS]);
        assert!(db.abs() <= 1.0, "{db:+.3} dB");
        // The split sends half of all ambience behind, so 0.5 is the ceiling.
        assert!(s[LS] + s[RS] >= 0.45, "Ls + Rs {}", s[LS] + s[RS]);
    }

    #[test]
    fn left_ambience_goes_to_left_surround() {
        let s = shares(&stereo(&noise(1), &noise(2).iter().map(|x| 0.25 * x).collect::<Vec<f32>>()));
        assert!(s[LS] > 4.0 * s[RS], "Ls {} Rs {}", s[LS], s[RS]);
    }

    #[test]
    fn uncorrelated_goes_behind() {
        let s = shares(&uncorrelated());
        assert!((0.35..=0.60).contains(&(s[LS] + s[RS])), "Ls + Rs {}", s[LS] + s[RS]);
        assert!(s[C] < 0.15, "C {}", s[C]);
    }

    #[test]
    fn out_of_phase_is_ambient() {
        let s = shares(&out_of_phase());
        assert!(s[C] < 0.02, "C {}", s[C]);
    }

    #[test]
    fn energy_is_preserved() {
        for (name, st) in [("mono", mono()), ("hard left", hard_left()), ("uncorrelated", uncorrelated()), ("out of phase", out_of_phase())] {
            let out: f64 = energies(&run(&st, 1.0, 512)).iter().sum();
            let db = 10.0 * (out / input_energy(&st)).log10();
            eprintln!("energy {name}: {db:+.3} dB");
            assert!(db.abs() <= 1.0, "{name}: {db:+.3} dB");
        }
    }

    #[test]
    fn bass_is_not_steered() {
        let v = sine(60.0);
        let s = shares(&stereo(&v, &v));
        assert!(s[L] + s[R] >= 0.95, "L + R {}", s[L] + s[R]);
    }

    #[test]
    fn block_size_does_not_matter() {
        let (a, b) = (speech(3), noise(4));
        let l: Vec<f32> = a.iter().zip(&b).map(|(a, b)| a + 0.5 * b).collect();
        let r: Vec<f32> = a.iter().zip(&b).map(|(a, b)| 0.7 * a - 0.5 * b).collect();
        let st = stereo(&l, &r);
        let base = run(&st, 0.8, 64);
        assert!(base.iter().any(|v| v.abs() > 0.1));
        for block in [480, 512, 4096] {
            let other = run(&st, 0.8, block);
            let d = base.iter().zip(&other).map(|(a, b)| (a - b).abs()).fold(0.0, f32::max);
            assert!(d <= 1e-5, "block {block}: differs by {d}");
        }
    }

    // Counts allocations made by the current thread only, so parallel tests cannot disturb it.
    struct Counting;
    thread_local! {
        pub(crate) static ALLOCS: Cell<u64> = const { Cell::new(0) };
    }
    unsafe impl GlobalAlloc for Counting {
        unsafe fn alloc(&self, l: Layout) -> *mut u8 {
            let _ = ALLOCS.try_with(|c| c.set(c.get() + 1));
            System.alloc(l)
        }
        unsafe fn dealloc(&self, p: *mut u8, l: Layout) {
            System.dealloc(p, l)
        }
    }
    #[global_allocator]
    static COUNTING: Counting = Counting;

    #[test]
    fn process_does_not_allocate() {
        let st = mono();
        let mut u = Upmix3d::new(FS);
        let mut bed = vec![0.0; st.len() / 2 * BED];
        let before = ALLOCS.with(Cell::get);
        let mut at = 0;
        for (k, block) in [1, 64, 480, 512, 4096, 7000].into_iter().enumerate() {
            u.set_synthesis(k != 3); // off for one block, then back on: the rebuild must not allocate either
            u.process(&st[2 * at..2 * (at + block)], 0.6, &mut bed[BED * at..BED * (at + block)]);
            at += block;
        }
        let after = ALLOCS.with(Cell::get);
        assert!(bed.iter().any(|v| *v != 0.0), "process produced nothing");
        std::hint::black_box(vec![0u8; 16]); // the counter itself works
        assert_eq!(ALLOCS.with(Cell::get), after + 1);
        assert_eq!(after - before, 0, "process allocated");
    }
}

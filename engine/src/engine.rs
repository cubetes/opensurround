//! Engine: per-speaker slots, timestamped push and render, fades.
//! Threads: one control thread (add/remove/set_*), one capture thread (push_*), and one audio
//! thread per slot (render). Everything reachable from push_* and render is allocation- and
//! lock-free; each side's private state is guarded by a try-flag that never waits.
// lean: one control thread only (add/remove/set_* from two threads at once can race on a slot); guard them if a second caller appears
use crate::dynamics::{Dialogue, NightMode};
use crate::eq::{Eq, EQ_BANDS, EQ_WORDS};
use crate::resample::Resampler;
use crate::ring::Ring;
use crate::steer::Matrix;
use crate::tracker::Tracker;
use crate::upmix::Upmix;
use crate::upmix3d::Upmix3d;
use crate::{BASE_MS, BED, MAX_SPEAKERS};
use std::cell::UnsafeCell;
use std::sync::atomic::{fence, AtomicBool, AtomicU32, AtomicU64, Ordering::*};

const CHUNK: usize = 4096; // push scratch, frames
const MARGIN: f64 = 8192.0; // frames kept clear of the ring's overwrite point: > one chunk + one fade
// lean: MARGIN assumes at most 8,192 frames per render call; raise it (and the ring) if a device ever asks for larger buffers
const FADE_S: f64 = 0.020;
const KEEP_S: f64 = 0.010; // starvation threshold: source that must remain ahead of pos
const REALIGN_S: f64 = 0.005; // |smoothed error| above this re-aligns
const SMOOTH_S: f64 = 0.1; // error low-pass for the re-align decision; raw timestamps jitter
const GAP_S: f64 = 0.020; // a capture block this far from its predicted time starts a new run; > jitter
const STALL_S: f64 = 0.1; // |error| beyond this (a stalled callback): cut to silence, don't fade stale audio
const UNDERRUN_S: f64 = 0.5; // capture resuming within this of the last push is an underrun, else idle
const TRIES: usize = 4; // seqlock read attempts before falling back to the last good value

/// Seqlock over N words: one writer, any readers; reads never block and never tear.
struct Seq<const N: usize> {
    seq: AtomicU64,
    v: [AtomicU64; N],
}

impl<const N: usize> Seq<N> {
    fn new() -> Self {
        Seq { seq: AtomicU64::new(0), v: std::array::from_fn(|_| AtomicU64::new(0)) }
    }

    fn write(&self, vals: [u64; N]) {
        let s = self.seq.load(Relaxed);
        self.seq.store(s.wrapping_add(1), Relaxed);
        fence(Release);
        for (a, v) in self.v.iter().zip(vals) {
            a.store(v, Relaxed);
        }
        self.seq.store(s.wrapping_add(2), Release);
    }

    /// None if never written or a write kept overlapping the read.
    fn read(&self) -> Option<[u64; N]> {
        for _ in 0..TRIES {
            let s1 = self.seq.load(Acquire);
            let vals: [u64; N] = std::array::from_fn(|i| self.v[i].load(Relaxed));
            fence(Acquire);
            if s1 == 0 {
                return None;
            }
            if s1.is_multiple_of(2) && self.seq.load(Relaxed) == s1 {
                return Some(vals);
            }
            std::hint::spin_loop();
        }
        None
    }
}

/// Render-thread state of one slot.
struct RenderState {
    gen: u32,
    live: Option<(u64, u64)>, // (ring index at go-live, global frame − ring index)
    anchor: Option<[u64; 3]>, // last good anchor
    rs: Resampler,
    tracker: Tracker,
    playing: bool,
    gain: f32,
    step: f32, // fade, per output frame
    realign: bool,
    smoothed: f64, // error, frames
    delay: f64,    // ms in effect
    starved: Option<u64>, // anchor host time when the source ran out
    eq: Eq,               // the tone curve in effect
    eq_old: Eq,           // the curve it cross-fades from
    eq_fade: usize,       // frames left of that cross-fade
    eq_words: [u64; EQ_WORDS], // `eq` as set_eq handed it over
    lim: Limiter,
}

impl RenderState {
    fn new() -> RenderState {
        RenderState {
            gen: 0,
            live: None,
            anchor: None,
            rs: Resampler::new(),
            tracker: Tracker::new(),
            playing: false,
            gain: 0.0,
            step: 0.0,
            realign: false,
            smoothed: 0.0,
            delay: 0.0,
            starved: None,
            eq: Eq::from_words(&[0; EQ_WORDS]),
            eq_old: Eq::from_words(&[0; EQ_WORDS]),
            eq_fade: 0,
            eq_words: [0; EQ_WORDS],
            lim: Limiter::IDLE,
        }
    }
}

struct Slot {
    ring: Ring,
    live: AtomicBool,
    gen: AtomicU32,
    rate: AtomicU64,  // device rate, f64 bits
    delay: AtomicU32, // added ms, f32 bits
    matrix: Seq<12>,  // f32 bits; control → push
    eq: Seq<EQ_WORDS>, // Eq::words; control → render
    rec: Seq<3>,      // [gen, ring index at go-live, global frame − ring index]; push → render
    underruns: AtomicU64,
    busy: AtomicBool,
    state: UnsafeCell<RenderState>,
}

struct PushState {
    frames: u64,    // global frames pushed
    next_host: f64, // predicted host ns of the next block; NaN before the first
    run: u64,       // global frame where the current gap-free run began
    upmix: Upmix,
    upmix3d: Upmix3d,
    bed: Vec<f32>,
    bed3: Vec<f32>, // Upmix3d's bed
    mode: UpmixMode, // in effect
    prev: UpmixMode, // faded out over the next `fade` frames
    fade: usize,
    wake: usize, // frames left of the bed's silence + fade-in after an upmix reset
    st: Vec<f32>,
    gen: [u32; MAX_SPEAKERS],
    gains: [Matrix; MAX_SPEAKERS], // gains at the end of the last block
    m: [Matrix; MAX_SPEAKERS],     // last good matrix read
    last: [[f32; 2]; MAX_SPEAKERS], // last frame pushed to each ring
    solo: bool,                     // the last block was push_solo
    stereo: bool,                   // the last block was push_stereo
    night: NightMode,
    dialogue: Dialogue,
}

#[derive(Clone, Copy)]
enum Src {
    Stereo,
    Bed,
    Solo(u32),
}

/// How `push_stereo` turns stereo into the bed.
#[derive(Clone, Copy, PartialEq, Debug)]
pub enum UpmixMode {
    Off = 0,      // L, R only
    Ambience = 1, // the passive `Upmix`
    Spatial = 2,  // the active `Upmix3d`
}

pub struct Engine {
    rate: f64,
    cap: f64, // ring capacity, frames
    slots: [Slot; MAX_SPEAKERS],
    master: AtomicU32,
    surround: AtomicU32,
    mode: AtomicU32, // UpmixMode
    night: AtomicU32,    // f32 bits, 0..=1
    dialogue: AtomicU32, // f32 bits, 0..=1
    anchor: Seq<3>, // [global frame of the block's first frame, its host ns, run start]
    busy: AtomicBool,
    push: UnsafeCell<PushState>,
}

// SAFETY: every shared field is atomic; the two UnsafeCells are only touched while holding their
// try-flag (`busy`), so at most one thread is ever inside each.
unsafe impl Sync for Engine {}

const ZERO: Matrix = [[0.0; BED]; 2];

fn f32_of(a: &AtomicU32) -> f32 {
    f32::from_bits(a.load(Relaxed))
}

fn clean(x: f32, lo: f32, hi: f32) -> f32 {
    if x.is_finite() { x.clamp(lo, hi) } else { 0.0 }
}

/// Identity to 0.9, then a smooth knee to a ceiling of 1.0.
fn soft_clip(x: f32) -> f32 {
    let a = x.abs();
    if a <= 0.9 { x } else { (0.9 + 0.1 * ((a - 0.9) / 0.1).tanh()).copysign(x) }
}

const LIMIT: f32 = 0.9; // the soft clip's knee: below it the limiter and the clip both pass samples untouched
const LIM_ATTACK_S: f64 = 0.001;
const LIM_HOLD_S: f64 = 0.020; // over half a 25 Hz cycle: a steady tone keeps one gain, so no ripple
const LIM_RELEASE_S: f64 = 0.2;

/// Per-speaker peak limiter before the soft clip: cut only (gain ≤ 1), no look-ahead, no added delay,
/// one gain for both drivers. The envelope jumps to each new peak, holds 20 ms, then falls back to
/// LIMIT; the gain follows LIMIT / envelope, down with a 1 ms time constant (the soft clip catches
/// the overshoot of an onset), up at once. Exactly 1 whenever the envelope is at LIMIT.
#[derive(Clone, Copy)]
pub(crate) struct Limiter {
    env: f32, // ≥ LIMIT
    hold: u32, // frames left before the envelope falls
    gain: f32,
}

impl Limiter {
    pub(crate) const IDLE: Limiter = Limiter { env: LIMIT, hold: 0, gain: 1.0 };

    /// Callers skip it while the block's peak and `env` are at or below LIMIT: it would multiply by exactly 1.
    pub(crate) fn process(&mut self, out: &mut [f32], rate: f64) {
        let att = (1.0 - (-1.0 / (LIM_ATTACK_S * rate)).exp()) as f32;
        let rel = (-1.0 / (LIM_RELEASE_S * rate)).exp() as f32;
        let hold = (LIM_HOLD_S * rate) as u32;
        for f in out.chunks_exact_mut(2) {
            let p = f[0].abs().max(f[1].abs());
            if p >= self.env && p.is_finite() {
                (self.env, self.hold) = (p, hold);
            } else if self.hold > 0 {
                self.hold -= 1;
            } else {
                self.env = (self.env * rel).max(LIMIT);
            }
            let want = LIMIT / self.env;
            self.gain = if want < self.gain { self.gain + (want - self.gain) * att } else { want };
            f[0] *= self.gain;
            f[1] *= self.gain;
        }
    }
}

/// Copy with non-finite samples zeroed.
fn sanitise(src: &[f32], dst: &mut [f32]) {
    for (d, x) in dst.iter_mut().zip(src) {
        *d = if x.is_finite() { *x } else { 0.0 };
    }
}

/// One block of bed → stereo, gains ramping linearly from `from` to `to`.
fn mix(bed: &[f32], from: &Matrix, to: &Matrix, out: &mut [f32]) {
    if from == to {
        // No ramp: f + (g − f)·t is f + 0 at every t, so each gain is that constant.
        let e = from.map(|row| row.map(|f| f + 0.0));
        for (o, b) in out.chunks_exact_mut(2).zip(bed.chunks_exact(BED)) {
            for (od, e) in o.iter_mut().zip(&e) {
                *od = e.iter().zip(b).map(|(e, x)| e * x).sum();
            }
        }
        return;
    }
    let step = 1.0 / (out.len() / 2).max(1) as f32;
    for (j, (o, b)) in out.chunks_exact_mut(2).zip(bed.chunks_exact(BED)).enumerate() {
        let t = (j + 1) as f32 * step;
        for ((od, f), g) in o.iter_mut().zip(from).zip(to) {
            *od = f.iter().zip(g).zip(b).map(|((f, g), x)| (f + (g - f) * t) * x).sum();
        }
    }
}

/// The slot's tone curve. A new curve cross-fades in from the old one over `len` frames, both
/// running side by side; a change during a cross-fade waits for it to end.
fn apply_eq(st: &mut RenderState, want: Option<[u64; EQ_WORDS]>, out: &mut [f32], len: usize) {
    if let Some(w) = want.filter(|w| st.eq_fade == 0 && *w != st.eq_words) {
        (st.eq_old, st.eq, st.eq_fade, st.eq_words) = (st.eq, Eq::from_words(&w), len, w);
    }
    if st.eq_fade == 0 {
        return st.eq.process(out);
    }
    let mut old = [0f32; 256];
    for chunk in out.chunks_mut(256) {
        let old = &mut old[..chunk.len()];
        old.copy_from_slice(chunk);
        st.eq_old.process(old);
        st.eq.process(chunk);
        for (o, p) in chunk.chunks_exact_mut(2).zip(old.chunks_exact(2)) {
            st.eq_fade = st.eq_fade.saturating_sub(1);
            let t = st.eq_fade as f32 / len as f32; // weight of the old curve
            o[0] += (p[0] - o[0]) * t;
            o[1] += (p[1] - o[1]) * t;
        }
    }
}

impl Engine {
    pub fn new(capture_rate: f64) -> Engine {
        assert!((1000.0..=1e6).contains(&capture_rate), "capture rate {capture_rate}");
        let frames = (2.0 * capture_rate) as usize;
        Engine {
            rate: capture_rate,
            cap: frames.next_power_of_two() as f64, // the rounding Ring::new applies
            slots: std::array::from_fn(|_| Slot {
                ring: Ring::new(frames),
                live: AtomicBool::new(false),
                gen: AtomicU32::new(0),
                rate: AtomicU64::new(capture_rate.to_bits()),
                delay: AtomicU32::new(0),
                matrix: Seq::new(),
                eq: Seq::new(),
                rec: Seq::new(),
                underruns: AtomicU64::new(0),
                busy: AtomicBool::new(false),
                state: UnsafeCell::new(RenderState::new()),
            }),
            master: AtomicU32::new(1f32.to_bits()),
            surround: AtomicU32::new(1f32.to_bits()),
            mode: AtomicU32::new(UpmixMode::Ambience as u32),
            night: AtomicU32::new(0),
            dialogue: AtomicU32::new(0),
            anchor: Seq::new(),
            busy: AtomicBool::new(false),
            push: UnsafeCell::new(PushState {
                frames: 0,
                next_host: f64::NAN,
                run: 0,
                upmix: Upmix::new(capture_rate),
                upmix3d: Upmix3d::new(capture_rate),
                bed: vec![0.0; CHUNK * BED],
                bed3: vec![0.0; CHUNK * BED],
                mode: UpmixMode::Ambience,
                prev: UpmixMode::Ambience,
                fade: 0,
                wake: 0,
                st: vec![0.0; CHUNK * 2],
                gen: [0; MAX_SPEAKERS],
                gains: [ZERO; MAX_SPEAKERS],
                m: [ZERO; MAX_SPEAKERS],
                last: [[0.0; 2]; MAX_SPEAKERS],
                solo: false,
                stereo: false,
                night: NightMode::new(capture_rate),
                dialogue: Dialogue::new(capture_rate),
            }),
        }
    }

    // ---- control thread (one) ----

    pub fn add_speaker(&self, device_rate: f64) -> Option<u32> {
        if !(1000.0..=1e6).contains(&device_rate) {
            return None;
        }
        let (i, s) = self.slots.iter().enumerate().find(|(_, s)| !s.live.load(Acquire))?;
        s.rate.store(device_rate.to_bits(), Relaxed);
        s.delay.store(0f32.to_bits(), Relaxed);
        s.matrix.write([0; 12]);
        s.eq.write([0; EQ_WORDS]);
        s.underruns.store(0, Relaxed);
        s.gen.fetch_add(1, Release);
        s.live.store(true, Release);
        Some(i as u32)
    }

    pub fn remove_speaker(&self, id: u32) {
        if let Some(s) = self.slots.get(id as usize) {
            s.live.store(false, Release);
        }
    }

    pub fn set_matrix(&self, id: u32, m: &Matrix) {
        if let Some(s) = self.slots.get(id as usize) {
            s.matrix.write(std::array::from_fn(|k| clean(m[k / BED][k % BED], -1.0, 1.0).to_bits() as u64));
        }
    }

    pub fn set_delay_ms(&self, id: u32, added_ms: f32) {
        if let Some(s) = self.slots.get(id as usize) {
            s.delay.store(clean(added_ms, 0.0, 1500.0).to_bits(), Relaxed);
        }
    }

    pub fn set_master(&self, gain: f32) {
        self.master.store(clean(gain, 0.0, 1.0).to_bits(), Relaxed);
    }

    pub fn set_surround_level(&self, level: f32) {
        self.surround.store(clean(level, 0.0, 1.0).to_bits(), Relaxed);
    }

    /// Applied by the next push_stereo, crossfaded over 20 ms. Spatial delays the bed by
    /// `Upmix3d::latency_frames`, equally for every slot.
    pub fn set_upmix_mode(&self, mode: UpmixMode) {
        self.mode.store(mode as u32, Relaxed);
    }

    /// Applied by render after the mix and gain ramps, before the limiter and the soft clip; a change cross-fades over 20 ms.
    pub fn set_eq(&self, slot: usize, gains_db: &[f32; EQ_BANDS]) {
        if let Some(s) = self.slots.get(slot) {
            let mut eq = Eq::new(f64::from_bits(s.rate.load(Relaxed)));
            eq.set_gains_db(gains_db);
            s.eq.write(eq.words());
        }
    }

    /// Night mode, 0..=1 (NaN → 0): compresses loud moments (cut-only), trims bass. Applied by push
    /// to the bed after the upmix, before the per-speaker mix; a change ramps over 200 ms. 0 is a bypass.
    pub fn set_night(&self, amount: f32) {
        self.night.store(clean(amount, 0.0, 1.0).to_bits(), Relaxed);
    }

    /// Dialogue lift, 0..=1 (NaN → 0): every bed channel except C is cut by up to 6 dB. Applied like
    /// set_night, before it; ramps over 200 ms. No useful effect when the bed's centre is empty.
    pub fn set_dialogue(&self, amount: f32) {
        self.dialogue.store(clean(amount, 0.0, 1.0).to_bits(), Relaxed);
    }

    pub fn underruns(&self, id: u32) -> u64 {
        self.slots.get(id as usize).map_or(0, |s| s.underruns.load(Relaxed))
    }

    // ---- capture thread ----

    pub fn push_stereo(&self, stereo: &[f32], host_ns: u64) {
        self.push(Src::Stereo, stereo, 2, host_ns);
    }

    pub fn push_bed(&self, bed: &[f32], host_ns: u64) {
        self.push(Src::Bed, bed, BED, host_ns);
    }

    pub fn push_solo(&self, id: u32, stereo: &[f32], host_ns: u64) {
        self.push(Src::Solo(id), stereo, 2, host_ns);
    }

    fn push(&self, src: Src, data: &[f32], ch: usize, host_ns: u64) {
        if self.busy.swap(true, Acquire) {
            return; // a second capture thread: drop rather than race
        }
        // SAFETY: `busy` held, so this is the only reference.
        let ps = unsafe { &mut *self.push.get() };
        let mode = match self.mode.load(Relaxed) {
            0 => UpmixMode::Off,
            2 => UpmixMode::Spatial,
            _ => UpmixMode::Ambience,
        };
        for (k, chunk) in data.chunks(CHUNK * ch).enumerate() {
            let ns = (k * CHUNK) as f64 * 1e9 / self.rate;
            self.push_chunk(ps, src, chunk, ch, host_ns.wrapping_add(ns as u64), mode);
        }
        self.busy.store(false, Release);
    }

    fn push_chunk(&self, ps: &mut PushState, src: Src, data: &[f32], ch: usize, host: u64, want: UpmixMode) {
        let n = data.len() / ch;
        if n == 0 {
            return;
        }
        let PushState {
            frames, next_host, run, upmix, upmix3d, bed, bed3, mode, prev, fade, wake, st, gen, gains, m, last, solo, stereo, night, dialogue,
        } = ps;
        let h = host as f64;
        let new_run = next_host.is_nan() || (h - *next_host).abs() > GAP_S * 1e9;
        if new_run {
            *run = *frames;
        }
        *next_host = h + n as f64 * 1e9 / self.rate;
        let flen = (FADE_S * self.rate) as usize;
        // One bad sample would poison the upmix filter and every mix that touches it.
        let len = match src {
            Src::Stereo => {
                sanitise(&data[..n * 2], &mut st[..n * 2]);
                if new_run || !*stereo {
                    // The upmixes hold audio from before the gap (or before solo / bed): drop it, then keep
                    // the bed silent until every mode's output is new audio, and fade it in.
                    upmix.reset();
                    upmix3d.reset();
                    // lean: every resume starts with ~42 ms of silence and fade in all modes; shorten for Off/Ambience if resumes feel late
                    *wake = upmix.settle_frames().max(upmix3d.latency_frames()) + flen;
                }
                if *fade == 0 && want != *mode {
                    // A switch during a fade waits for it to end, so the output never jumps.
                    (*prev, *mode, *fade) = (*mode, want, flen);
                }
                let level = f32_of(&self.surround);
                upmix.process(&st[..n * 2], level, &mut bed[..n * BED]);
                // The 3D upmix always analyses, so a switch to it is seamless; it synthesises only while heard.
                upmix3d.set_synthesis(*mode == UpmixMode::Spatial || (*fade > 0 && *prev == UpmixMode::Spatial));
                upmix3d.process(&st[..n * 2], level, &mut bed3[..n * BED]);
                let len = flen as f32;
                for ((b, b3), x) in bed[..n * BED].chunks_exact_mut(BED).zip(bed3.chunks_exact(BED)).zip(st.chunks_exact(2)) {
                    let pick = |md: UpmixMode| -> [f32; BED] {
                        match md {
                            UpmixMode::Off => [x[0], x[1], 0.0, 0.0, 0.0, 0.0],
                            UpmixMode::Ambience => std::array::from_fn(|c| b[c]),
                            UpmixMode::Spatial => std::array::from_fn(|c| b3[c]),
                        }
                    };
                    let mut v = pick(*mode);
                    if *fade > 0 {
                        // lean: blends two beds delayed differently (0 vs WINDOW frames), combing for 20 ms; delay-match them if a switch sounds phasey
                        *fade -= 1;
                        let t = *fade as f32 / len; // weight of the old mode
                        for (v, p) in v.iter_mut().zip(pick(*prev)) {
                            *v += (p - *v) * t;
                        }
                    }
                    if *wake > 0 {
                        *wake -= 1;
                        let g = 1.0 - (*wake).min(flen) as f32 / len;
                        v.iter_mut().for_each(|v| *v *= g);
                    }
                    b.copy_from_slice(&v);
                }
                n * BED
            }
            Src::Bed => {
                sanitise(&data[..n * BED], &mut bed[..n * BED]);
                n * BED
            }
            Src::Solo(_) => {
                sanitise(&data[..n * 2], &mut bed[..n * 2]);
                n * 2
            }
        };
        if !matches!(src, Src::Solo(_)) {
            // Once, on the bed, so every speaker gets the same dynamics; state carries across runs,
            // starvation and mode switches (a resume starts from the last gain, never from a reset).
            dialogue.process(&mut bed[..len], f32_of(&self.dialogue));
            night.process(&mut bed[..len], f32_of(&self.night));
        }
        let input: &[f32] = &bed[..len];
        let entering_solo = matches!(src, Src::Solo(_)) && !*solo;
        *solo = matches!(src, Src::Solo(_));
        *stereo = matches!(src, Src::Stereo);
        let master = f32_of(&self.master);
        let out = &mut st[..n * 2];
        for (i, s) in self.slots.iter().enumerate() {
            if !s.live.load(Acquire) {
                continue;
            }
            let g = s.gen.load(Acquire);
            if let Some(v) = s.matrix.read() {
                m[i] = std::array::from_fn(|d| std::array::from_fn(|c| f32::from_bits(v[d * BED + c] as u32)));
            }
            let target: Matrix = m[i].map(|row| row.map(|x| x * master));
            if gen[i] != g {
                // Go live: this slot's ring index `start` holds global frame `frames`.
                gen[i] = g;
                let start = s.ring.written();
                s.rec.write([g as u64, start, frames.saturating_sub(start)]);
                gains[i] = target;
                last[i] = [0.0; 2];
            }
            match src {
                Src::Solo(id) => {
                    // Entering solo: the last normal frame ramps down while the solo ramps up.
                    let on = id as usize == i;
                    let step = 1.0 / n as f32;
                    for (j, (o, x)) in out.chunks_exact_mut(2).zip(input.chunks_exact(2)).enumerate() {
                        let t = if entering_solo { (j + 1) as f32 * step } else { 1.0 };
                        for ((od, x), hold) in o.iter_mut().zip(x).zip(last[i]) {
                            *od = hold * (1.0 - t) + if on { x * t } else { 0.0 };
                        }
                    }
                    gains[i] = ZERO; // normal play then ramps back up from silence
                }
                _ => {
                    mix(input, &gains[i], &target, out);
                    gains[i] = target;
                }
            }
            for v in out.iter_mut() {
                if !v.is_finite() {
                    *v = 0.0;
                }
            }
            if let [.., l, r] = out[..] {
                last[i] = [l, r];
            }
            s.ring.push(out);
        }
        self.anchor.write([*frames, host, *run]); // after the rings, so readers find the data
        *frames += n as u64;
    }

    // ---- each slot's audio thread ----

    pub fn render(&self, id: u32, out_stereo: &mut [f32], host_ns: u64) {
        out_stereo.fill(0.0);
        let Some(s) = self.slots.get(id as usize) else { return };
        if !s.live.load(Acquire) || s.busy.swap(true, Acquire) {
            return;
        }
        // SAFETY: `busy` held, so this is the only reference.
        let st = unsafe { &mut *s.state.get() };
        self.render_slot(s, st, out_stereo, host_ns);
        s.busy.store(false, Release);
    }

    fn render_slot(&self, s: &Slot, st: &mut RenderState, out: &mut [f32], host_ns: u64) {
        let gen = s.gen.load(Acquire);
        if st.gen != gen {
            *st = RenderState::new();
            st.gen = gen;
        }
        if st.live.is_none() {
            st.live = s.rec.read().filter(|r| r[0] == gen as u64).map(|r| (r[1], r[2]));
        }
        if let Some(a) = self.anchor.read() {
            st.anchor = Some(a);
        }
        let (Some((start, off)), Some([af, ah, run])) = (st.live, st.anchor) else { return };
        let (cr, dr) = (self.rate, f64::from_bits(s.rate.load(Relaxed)));
        let delay = BASE_MS + f32_of(&s.delay) as f64;
        // Source frame captured at host_ns − delay, as an index in this slot's ring.
        // lean: maps through the latest raw block stamp, no line fit; fit frames against host time if
        // capture stamps jitter more than ~1 ms (start position inherits that jitter).
        let ago_ns = host_ns.wrapping_sub(ah) as i64 as f64 - delay * 1e6;
        let target = af as f64 - off as f64 + ago_ns * cr / 1e9;
        let written = s.ring.written() as f64;
        let safe = written - self.cap + MARGIN; // below this, frames are about to be overwritten
        let frames = out.len() / 2;
        let ratio0 = cr / dr;
        let keep = KEEP_S * cr;
        let fade = (1.0 / (FADE_S * dr)) as f32;

        if !st.playing {
            if let Some(h) = st.starved.filter(|&h| h != ah) {
                if (ah.wrapping_sub(h) as f64) < UNDERRUN_S * 1e9 {
                    s.underruns.fetch_add(1, Relaxed);
                }
                st.starved = None;
            }
            let lo = (start as f64).max(run as f64 - off as f64).max(safe);
            // The resampler reads floor(pos) + 2 per frame; 1.006 covers the tracker's ±0.5 %.
            let need = frames as f64 * ratio0 * 1.006 + 3.0;
            if !(target >= lo && target + need + keep <= written) {
                return;
            }
            st.rs.pos = target;
            st.tracker.reset();
            (st.playing, st.gain, st.step, st.realign, st.smoothed, st.delay) = (true, 0.0, fade, false, 0.0, delay);
            // Starting from silence: forget the old audio still ringing in the filters.
            (st.eq, st.eq_fade) = (Eq::from_words(&st.eq_words), 0);
        }
        let error = st.rs.pos - target;
        // A stall cut and a hard re-align are gaps the listener hears: both count as dropouts. A re-align
        // caused by a delay change is the user's own doing and does not.
        if error.abs() > STALL_S * cr && delay == st.delay && !st.realign {
            s.underruns.fetch_add(1, Relaxed);
            st.playing = false; // `out` is already silent; start over at the right place
            return;
        }
        let secs = frames as f64 / dr;
        st.smoothed += (error - st.smoothed) * (1.0 - (-secs / SMOOTH_S).exp());
        if delay != st.delay || st.smoothed.abs() > REALIGN_S * cr || st.rs.pos < safe {
            if !st.realign {
                if delay == st.delay {
                    s.underruns.fetch_add(1, Relaxed);
                }
                (st.realign, st.step) = (true, -fade);
            }
            st.delay = delay;
        }
        let ratio = if st.realign { ratio0 } else { ratio0 * st.tracker.update(error, secs) };
        let avail = written - 3.0 - st.rs.pos;
        let starving = avail < frames as f64 * ratio + keep;
        if starving {
            // Fade over all the source left, across as many device blocks as that takes.
            let len = (avail / ratio).floor().max(1.0);
            st.step = st.step.min(-st.gain / len as f32);
            st.starved = Some(ah);
            st.realign = true; // back to the start state once the fade reaches 0
        }
        st.rs.read(&s.ring, ratio, out);
        let mut bad = !st.rs.pos.is_finite();
        if st.gain == 1.0 && st.step >= 0.0 {
            // Fully up and not fading out: the gain stays 1 all block, and × 1 changes nothing.
            bad |= out[..2 * frames].iter().any(|v| !v.is_finite());
        } else {
            for f in out.chunks_exact_mut(2) {
                st.gain = (st.gain + st.step).clamp(0.0, 1.0);
                for v in f.iter_mut() {
                    bad |= !v.is_finite();
                    *v *= st.gain;
                }
            }
        }
        apply_eq(st, s.eq.read(), out, (FADE_S * dr) as usize);
        let peak = out.iter().fold(0f32, |m, v| m.max(v.abs()));
        if peak > LIMIT || st.lim.env > LIMIT {
            st.lim.process(out, dr);
            if out.iter().fold(0f32, |m, v| m.max(v.abs())) > 0.9 {
                out.iter_mut().for_each(|v| *v = soft_clip(*v)); // the onset the limiter's attack lets through
            }
        }
        if bad {
            out.fill(0.0);
            let (live, anchor) = (st.live, st.anchor);
            *st = RenderState { gen, live, anchor, ..RenderState::new() };
        } else if st.realign && st.gain <= 0.0 {
            st.playing = false;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::f64::consts::TAU;

    const T0: u64 = 7_000_000_000; // arbitrary host start
    const SB: u64 = 480; // source block, frames
    const SNS: u64 = 10_000_000; // source block, ns
    const MS: f64 = 1e6;

    struct Dev {
        id: u32,
        rate: f64, // true rate
        next: f64, // host ns of the next render block
        block: usize, // frames per render block
        rec_from: f64,
        rec_start: f64,
        rec: Vec<f32>,
    }

    impl Dev {
        fn time(&self, frame: usize) -> f64 {
            self.rec_start + frame as f64 * 1e9 / self.rate
        }
        fn left(&self) -> impl Iterator<Item = f32> + '_ {
            self.rec.iter().step_by(2).copied()
        }
        fn onset(&self, from: usize) -> f64 {
            self.time(from + self.left().skip(from).position(|v| v.abs() > 0.1).expect("no onset"))
        }
    }

    struct Sim {
        e: Engine,
        blk: u64,
        devs: Vec<Dev>,
    }

    /// Devices as (rate told to the engine, true rate, first block offset in ms); matrix L→left, R→right.
    fn sim(devs: &[(f64, f64, f64)]) -> Sim {
        let e = Engine::new(48_000.0);
        let devs = devs
            .iter()
            .map(|&(nominal, rate, phase)| {
                let id = e.add_speaker(nominal).unwrap();
                e.set_matrix(id, &lr(1.0));
                Dev { id, rate, next: T0 as f64 + phase * MS, block: 512, rec_from: 0.0, rec_start: 0.0, rec: Vec::new() }
            })
            .collect();
        Sim { e, blk: 0, devs }
    }

    impl Sim {
        /// Process events in host-time order until `until` ns after T0. Source block b is stamped
        /// T0 + b·10 ms and handed to `src` when complete; each device renders 512 frames per block.
        fn run(&mut self, until_ms: f64, src: &mut impl FnMut(&Engine, u64, u64)) {
            let until = T0 as f64 + until_ms * MS;
            loop {
                let push_at = (T0 + (self.blk + 1) * SNS) as f64;
                let (dev, at) = self.devs.iter().enumerate().fold((None, push_at), |best, (i, d)| {
                    if d.next < best.1 { (Some(i), d.next) } else { best }
                });
                if at > until {
                    return;
                }
                match dev {
                    None => {
                        src(&self.e, self.blk, T0 + self.blk * SNS);
                        self.blk += 1;
                    }
                    Some(i) => {
                        let d = &mut self.devs[i];
                        let mut buf = [7.0f32; 1024];
                        let out = &mut buf[..2 * d.block];
                        self.e.render(d.id, out, d.next.round() as u64);
                        if d.next >= d.rec_from {
                            if d.rec.is_empty() {
                                d.rec_start = d.next;
                            }
                            d.rec.extend_from_slice(out);
                        }
                        d.next += d.block as f64 * 1e9 / d.rate;
                    }
                }
            }
        }
    }

    fn lr(g: f32) -> Matrix {
        let mut m = ZERO;
        m[0][0] = g;
        m[1][1] = g;
        m
    }

    /// Pushes stereo from a function of the absolute source frame.
    fn stereo(sig: impl Fn(u64) -> [f32; 2]) -> impl FnMut(&Engine, u64, u64) {
        move |e, b, t| {
            let v: Vec<f32> = (b * SB..(b + 1) * SB).flat_map(&sig).collect();
            e.push_stereo(&v, t);
        }
    }

    fn sine(f: f64, a: f64) -> impl Fn(u64) -> [f32; 2] {
        move |n| {
            let v = (a * (TAU * f * n as f64 / 48_000.0).sin()) as f32;
            [v, v]
        }
    }

    /// 5 ms, 1 kHz cosine bursts starting at the given source frames.
    fn bursts(at: Vec<u64>) -> impl Fn(u64) -> [f32; 2] {
        move |n| match at.iter().find(|&&s| n >= s && n < s + 240) {
            Some(s) => {
                let v = (0.5 * (TAU * 1000.0 * (n - s) as f64 / 48_000.0).cos()) as f32;
                [v, v]
            }
            None => [0.0, 0.0],
        }
    }

    fn capture_ns(frame: u64) -> f64 {
        T0 as f64 + frame as f64 * 1e9 / 48_000.0
    }

    fn max_step(x: impl Iterator<Item = f32>) -> f32 {
        let v: Vec<f32> = x.collect();
        v.windows(2).map(|w| (w[1] - w[0]).abs()).fold(0.0, f32::max)
    }

    fn peak(x: impl Iterator<Item = f32>) -> f32 {
        x.fold(0.0, |p, v| p.max(v.abs()))
    }

    fn sine_step(f: f64, a: f64) -> f32 {
        (2.0 * a * (std::f64::consts::PI * f / 48_000.0).sin()) as f32
    }

    #[test]
    fn plays_after_start() {
        let mut s = sim(&[(48e3, 48e3, 0.0)]);
        s.run(1500.0, &mut stereo(sine(1000.0, 0.5)));
        let d = &s.devs[0];
        assert!(d.rec.iter().all(|v| v.is_finite() && *v != 7.0));
        let first = d.rec.iter().position(|v| *v != 0.0).unwrap() / 2;
        assert!(d.time(first) >= T0 as f64 + 59.0 * MS, "sound at {} ms", (d.time(first) - T0 as f64) / MS);
        let win: Vec<[f32; 2]> = d.rec.chunks(2).skip(first + 4800).take(24_000).map(|f| [f[0], f[1]]).collect();
        assert_eq!(win.len(), 24_000);
        for ch in 0..2 {
            let p = peak(win.iter().map(|f| f[ch]));
            assert!((p - 0.5).abs() < 0.005, "peak {p}");
            let crossings = win.windows(2).filter(|w| (w[0][ch] < 0.0) != (w[1][ch] < 0.0)).count();
            assert!((990..=1010).contains(&crossings), "{crossings} crossings in 0.5 s");
        }
    }

    #[test]
    fn delay_is_timestamp_exact() {
        let mut s = sim(&[(48e3, 48e3, 0.0), (48e3, 48e3, 3.3)]);
        s.e.set_delay_ms(1, 100.0);
        let n0 = 48_000 + 123;
        s.run(1500.0, &mut stereo(bursts(vec![n0])));
        let (a, b) = (s.devs[0].onset(0), s.devs[1].onset(0));
        eprintln!("delay: diff {:.4} ms, slot 0 {:.4} ms", (b - a) / MS, (a - capture_ns(n0)) / MS);
        assert!(((b - a) - 100.0 * MS).abs() < 0.1 * MS, "diff {} ms", (b - a) / MS);
        assert!(((a - capture_ns(n0)) - BASE_MS * MS).abs() < 0.1 * MS);
    }

    #[test]
    fn restart_keeps_alignment() {
        let mut s = sim(&[(48e3, 48e3, 0.0), (48e3, 48e3, 3.3)]);
        s.e.set_delay_ms(1, 100.0);
        let (n0, n1) = (48_000 + 123, 48_000 * 5 / 2 + 77);
        let mut src = stereo(bursts(vec![n0, n1]));
        s.run(1300.0, &mut src);
        s.e.remove_speaker(1);
        s.run(1350.0, &mut src);
        assert_eq!(s.e.add_speaker(48e3), Some(1));
        s.e.set_matrix(1, &lr(1.0));
        s.e.set_delay_ms(1, 100.0);
        for d in &mut s.devs {
            d.rec.clear();
        }
        s.devs[1].next = T0 as f64 + 1357.1 * MS; // a different block phase
        s.run(3000.0, &mut src);
        let (a, b) = (s.devs[0].onset(0), s.devs[1].onset(0));
        eprintln!("restart: diff {:.4} ms", (b - a) / MS);
        assert!(((b - a) - 100.0 * MS).abs() < 0.1 * MS, "diff {} ms", (b - a) / MS);
    }

    #[test]
    fn rate_and_clock_mismatch_holds() {
        let mut s = sim(&[(44_100.0, 44_100.0, 0.0), (48e3, 48e3 * 1.0002, 1.7)]);
        for d in &mut s.devs {
            d.rec_from = T0 as f64 + 118_500.0 * MS;
        }
        let n0 = 48_000 * 119 + 311;
        s.run(120_000.0, &mut stereo(bursts(vec![n0])));
        assert_eq!((s.e.underruns(0), s.e.underruns(1)), (0, 0));
        let (a, b) = (s.devs[0].onset(0), s.devs[1].onset(0));
        eprintln!("mismatch: onsets differ {:.4} ms; slot 0 {:.4} ms after capture", (b - a) / MS, (a - capture_ns(n0)) / MS);
        assert!((b - a).abs() < 0.5 * MS, "diff {} ms", (b - a) / MS);
    }

    #[test]
    fn matrix_and_master_scale() {
        let mut s = sim(&[(48e3, 48e3, 0.0)]);
        let mut m = ZERO;
        m[0][0] = 0.5;
        s.e.set_matrix(0, &m);
        s.e.set_master(0.5);
        s.run(1000.0, &mut stereo(|_| [1.0, 1.0]));
        let tail = &s.devs[0].rec[s.devs[0].rec.len() - 20_000..];
        for f in tail.chunks(2) {
            assert!((f[0] - 0.25).abs() < 1e-4 && f[1] == 0.0, "{f:?}");
        }
    }

    #[test]
    fn matrix_change_is_ramped() {
        let mut s = sim(&[(48e3, 48e3, 0.0)]);
        let a = 0.5;
        let mut src = stereo(|n| {
            let p = TAU * 200.0 * n as f64 / 48_000.0;
            [(a * p.sin()) as f32, (a * p.cos()) as f32]
        });
        s.run(1000.0, &mut src);
        let mark = s.devs[0].rec.len() / 2;
        s.e.set_matrix(0, &lr(0.2));
        s.run(2000.0, &mut src);
        let d = &s.devs[0];
        let env: Vec<f64> = d.rec.chunks(2).skip(mark).map(|f| (f[0] as f64).hypot(f[1] as f64)).collect();
        let begin = env.iter().position(|e| *e < a * 0.999).unwrap();
        let end = env.iter().position(|e| *e <= a * 0.2 * 1.001).unwrap();
        assert!(end + 1 - begin >= SB as usize, "ramp took {} frames", end + 1 - begin);
        let step = max_step(d.left());
        assert!(step <= 1.5 * sine_step(200.0, a), "step {step}");
    }

    #[test]
    fn stereo_push_uses_upmix() {
        let mut s = sim(&[(48e3, 48e3, 0.0)]);
        let mut m = ZERO;
        m[0][4] = 1.0;
        s.e.set_matrix(0, &m);
        let mut src = stereo(|n| [sine(1000.0, 0.5)(n)[0], 0.0]);
        s.run(1000.0, &mut src);
        assert!(peak(s.devs[0].left().skip(24_000)) > 0.1);
        s.e.set_surround_level(0.0);
        s.devs[0].rec.clear();
        s.run(2000.0, &mut src);
        assert!(peak(s.devs[0].rec.iter().copied().skip(2 * 24_000)) < 1e-6);
    }

    #[test]
    fn push_solo_reaches_one_slot() {
        let mut s = sim(&[(48e3, 48e3, 0.0), (48e3, 48e3, 1.0), (44_100.0, 44_100.0, 2.0)]);
        let sig = sine(1000.0, 0.5);
        s.run(1000.0, &mut |e: &Engine, b: u64, t: u64| {
            let v: Vec<f32> = (b * SB..(b + 1) * SB).flat_map(&sig).collect();
            e.push_solo(1, &v, t);
        });
        assert!(peak(s.devs[1].rec.iter().copied()) > 0.4);
        assert!(s.devs[0].rec.iter().chain(&s.devs[2].rec).all(|v| *v == 0.0));
    }

    #[test]
    fn realign_has_no_click() {
        let mut s = sim(&[(48e3, 48e3, 0.0)]);
        let mut src = stereo(sine(200.0, 0.5));
        s.run(1000.0, &mut src);
        let mark = s.devs[0].rec.len() / 2;
        s.e.set_delay_ms(0, 80.0);
        s.run(2000.0, &mut src);
        let d = &s.devs[0];
        let l: Vec<f32> = d.left().collect();
        assert!(l[mark..].windows(100).any(|w| peak(w.iter().copied()) < 0.03), "no fade dip");
        for k in l.len() - 14_400..l.len() {
            let n = (d.time(k) - T0 as f64 - (BASE_MS + 80.0) * MS) * 48e-6; // source frame now due
            let want = 0.5 * (TAU * 200.0 * n / 48_000.0).sin();
            assert!((l[k] as f64 - want).abs() < 0.005, "frame {k}: {} vs {want}", l[k]);
        }
        let step = max_step(l.into_iter());
        assert!(step <= 1.5 * sine_step(200.0, 0.5), "step {step}");
        assert_eq!(s.e.underruns(0), 0, "a re-align for a delay change is not a dropout");
    }

    #[test]
    fn clock_jump_realigns_are_counted() {
        // A Bluetooth output whose clock runs 10 % fast for 0.86 s: coreaudiod's "audio delivery speed … multiplier
        // 1.100000", median run length in the 2026-12-12 film log (crackle-diagnosis.md, task-19-report.md). The tracker
        // (±0.5 %) cannot follow, so the slot re-aligns: a fade out and in that the listener hears, so "Dropouts" counts it.
        let mut s = sim(&[(48e3, 48e3, 0.0), (44_100.0, 44_100.0, 1.7)]);
        let mut src = stereo(sine(200.0, 0.5));
        s.run(2000.0, &mut src);
        let mark = s.devs[1].rec.len() / 2;
        s.devs[1].rate = 44_100.0 * 1.1;
        s.run(2860.0, &mut src);
        s.devs[1].rate = 44_100.0;
        s.run(5000.0, &mut src);
        let l: Vec<f32> = s.devs[1].left().collect();
        let dips = l[mark..].chunks(100).filter(|w| peak(w.iter().copied()) < 0.03).count();
        eprintln!("clock jump: slot 1 underruns {}, quiet 100-frame windows {dips}", s.e.underruns(1));
        assert!(dips > 0, "no re-align was heard");
        assert!(s.e.underruns(1) >= 1, "a heard re-align was not counted");
        assert_eq!(s.e.underruns(0), 0, "the steady slot");
    }

    #[test]
    fn starvation_fades_without_click() {
        let mut s = sim(&[(48e3, 48e3, 0.0)]);
        let gap = |b: u64| (100..200).contains(&b) || (300..315).contains(&b); // 1 s, then 150 ms
        let mut tone = stereo(sine(200.0, 0.5));
        let mut src = |e: &Engine, b: u64, t: u64| if !gap(b) { tone(e, b, t) };
        s.run(2900.0, &mut src);
        assert_eq!(s.e.underruns(0), 0, "a 1 s idle gap is not an underrun");
        s.run(4000.0, &mut src);
        assert_eq!(s.e.underruns(0), 1);
        let d = &s.devs[0];
        let l: Vec<f32> = d.left().collect();
        let at = |ms: f64| ((ms * MS + T0 as f64 - d.rec_start) * 48e-6) as usize;
        assert!(l[at(1200.0)..at(2000.0)].iter().all(|v| *v == 0.0), "silent while starved");
        for (from, to) in [(800.0, 990.0), (2500.0, 2950.0), (3600.0, 3990.0)] {
            let p = peak(l[at(from)..at(to)].iter().copied());
            assert!((p - 0.5).abs() < 0.005, "peak {p} in {from}..{to} ms");
        }
        let step = max_step(l.into_iter());
        assert!(step <= 1.5 * sine_step(200.0, 0.5), "step {step}");
    }

    #[test]
    fn full_scale_fold_down_never_exceeds_one() {
        let mut s = sim(&[(48e3, 48e3, 0.0)]);
        s.e.set_matrix(0, &[[1.0; BED]; 2]);
        s.run(1000.0, &mut |e: &Engine, b: u64, t: u64| {
            let v: Vec<f32> = (b * SB..(b + 1) * SB).flat_map(|n| [sine(1000.0, 1.0)(n)[0]; BED]).collect();
            e.push_bed(&v, t);
        });
        let p = peak(s.devs[0].rec.iter().copied());
        assert!(p > 0.95 && p <= 1.0, "peak {p}");
        assert_eq!((soft_clip(0.9), soft_clip(-0.5), soft_clip(-50.0)), (0.9, -0.5, -1.0));
    }

    /// Longest run of consecutive samples at the ceiling (|v| ≥ 0.99: the soft clip's input was above 1.05).
    fn ceiling_run(x: &[f32]) -> usize {
        x.split(|v| v.abs() < 0.99).map(<[f32]>::len).max().unwrap_or(0)
    }

    /// Everything but a sine at `f` cycles per sample, relative to that sine, in dB (least-squares fit of
    /// sin, cos over a whole number of cycles).
    fn distortion_db(x: &[f32], f: f64) -> f64 {
        let ph = |i: usize| TAU * f * i as f64;
        let n = x.len() as f64;
        let a = 2.0 / n * x.iter().enumerate().map(|(i, v)| *v as f64 * ph(i).sin()).sum::<f64>();
        let b = 2.0 / n * x.iter().enumerate().map(|(i, v)| *v as f64 * ph(i).cos()).sum::<f64>();
        let res = x.iter().enumerate().map(|(i, v)| (*v as f64 - a * ph(i).sin() - b * ph(i).cos()).powi(2)).sum::<f64>();
        10.0 * (res / (n * (a * a + b * b) / 2.0)).log10()
    }

    #[test]
    fn loud_centred_tone_is_limited_not_flat_topped() {
        // Final review I-1: a full-scale centred tone in 3D mode at Music (0.5) and Film (0.8) strength, master 1,
        // on a driver row measured for a bar in front plus one speaker behind (gains sum to 3.5).
        let mut bad = Vec::new();
        for strength in [0.5, 0.8] {
            let mut s = sim(&[(48e3, 48e3, 0.0)]);
            s.e.set_upmix_mode(UpmixMode::Spatial);
            s.e.set_surround_level(strength);
            s.e.set_matrix(0, &[[0.97, 0.0, 1.0, 1.0, 0.57, 0.0], [0.0, 0.97, 1.0, 1.0, 0.0, 0.57]]);
            s.run(1500.0, &mut stereo(sine(1000.0, 1.0)));
            let l: Vec<f32> = s.devs[0].left().collect();
            let steady = &l[l.len() - 24_000..]; // the last 0.5 s, 500 whole cycles
            let (run, dist) = (ceiling_run(&l), distortion_db(steady, 1000.0 / 48_000.0));
            eprintln!("strength {strength}: peak {}, longest run at the ceiling {run} samples, distortion {dist:.1} dB", peak(steady.iter().copied()));
            // Sampled peaks wobble by up to 0.2 %; each rise passes through the 1 ms attack, so a little lands in the knee, where the clip is still linear.
            bad.extend((peak(steady.iter().copied()) > 0.91).then(|| format!("strength {strength}: the steady tone still reaches the soft clip")));
            bad.extend((run > 4).then(|| format!("strength {strength}: {run} samples in a row at the ceiling")));
            bad.extend((dist > -60.0).then(|| format!("strength {strength}: distortion {dist:.1} dB")));
        }
        assert!(bad.is_empty(), "{bad:?}");
    }

    /// Stereo, L a 1 kHz sine at `a`, R a 230 Hz sine at a/2.
    fn two_tones(a: f32, frames: usize) -> Vec<f32> {
        (0..frames).flat_map(|i| [a * (TAU * 1000.0 * i as f64 / 48e3).sin() as f32, 0.5 * a * (TAU * 230.0 * i as f64 / 48e3).sin() as f32]).collect()
    }

    #[test]
    fn limiter_below_threshold_is_bit_identical() {
        let x = two_tones(LIMIT, 48_000); // peaks at exactly the threshold
        let mut y = x.clone();
        let mut lim = Limiter::IDLE;
        lim.process(&mut y, 48e3);
        assert!(x.iter().zip(&y).all(|(a, b)| a.to_bits() == b.to_bits()));
        assert_eq!((lim.env, lim.gain), (LIMIT, 1.0));
    }

    #[test]
    fn limiter_only_cuts_and_keeps_the_drivers_linked() {
        let mut rng = 7u64;
        let x: Vec<f32> = (0..96_000).map(|i| xorshift(&mut rng) * if i / 9600 % 2 == 0 { 8.0 } else { 0.3 }).collect();
        let mut y = x.clone();
        let mut lim = Limiter::IDLE;
        for (k, b) in y.chunks_mut(1024).enumerate() {
            lim.process(b, if k % 2 == 0 { 48e3 } else { 44_100.0 });
            assert!(lim.gain <= 1.0 && lim.gain > 0.0, "gain {}", lim.gain);
        }
        for (a, b) in x.chunks(2).zip(y.chunks(2)) {
            assert!(b[0].abs() <= a[0].abs() && b[1].abs() <= a[1].abs(), "{a:?} → {b:?}");
            assert!((b[0] * a[1] - b[1] * a[0]).abs() <= 1e-6 * a[0].abs().max(a[1].abs()).powi(2), "one gain for both drivers: {a:?} → {b:?}");
        }
    }

    #[test]
    fn limiter_recovers_after_a_burst_without_pumping() {
        // 0.5 s of a tone 4× (12 dB) over the threshold, then 2 s of quiet speech-like noise peaking near 0.3.
        let burst = two_tones(4.0 * LIMIT, 24_000);
        let mut rng = 99u64;
        let mut lo = 0f32;
        let quiet: Vec<f32> = (0..2 * 96_000).map(|_| {
            lo += 0.3 * (xorshift(&mut rng) * 0.4 - lo);
            lo
        }).collect();
        let x: Vec<f32> = burst.iter().chain(&quiet).copied().collect();
        let mut y = x.clone();
        let mut lim = Limiter::IDLE;
        let mut gains = Vec::new();
        for b in y.chunks_mut(2 * 512) {
            lim.process(b, 48e3);
            gains.push(lim.gain);
        }
        // Steady through the burst once the attack is over: one gain, not one per cycle.
        let ratios: Vec<f32> = x[4800..48_000].chunks(2).zip(y[4800..48_000].chunks(2)).filter(|(a, _)| a[0].abs() > 1.0).map(|(a, b)| b[0] / a[0]).collect();
        let (lo_r, hi_r) = ratios.iter().fold((f32::MAX, 0f32), |(l, h), r| (l.min(*r), h.max(*r)));
        let back = x.chunks(2).zip(y.chunks(2)).rposition(|(a, b)| a[0].to_bits() != b[0].to_bits() || a[1].to_bits() != b[1].to_bits()).unwrap() + 1;
        let recovery_s = (back as f64 - 24_000.0) / 48e3;
        eprintln!("burst gain {lo_r:.5}..{hi_r:.5}; untouched again {recovery_s:.3} s after the burst");
        assert!(hi_r / lo_r < 1.005, "gain ripple {lo_r}..{hi_r}");
        assert!(recovery_s <= 0.35, "recovery {recovery_s} s");
        assert_eq!((lim.env, lim.gain), (LIMIT, 1.0));
    }

    #[test]
    fn render_inactive_slot_is_silence() {
        let mut s = sim(&[(48e3, 48e3, 0.0), (48e3, 48e3, 0.5)]);
        let mut src = stereo(sine(1000.0, 0.5));
        s.run(500.0, &mut src);
        for id in [5, 99] {
            let mut out = [7.0f32; 64];
            s.e.render(id, &mut out, T0 + 500_000_000);
            assert!(out.iter().all(|v| *v == 0.0));
        }
        assert!(peak(s.devs[1].rec.iter().copied()) > 0.4);
        s.e.remove_speaker(1);
        let mark = s.devs[0].rec.len();
        s.devs[1].rec.clear();
        s.run(1000.0, &mut src);
        assert!(s.devs[1].rec.iter().all(|v| *v == 0.0), "removed slot is silent");
        assert!(peak(s.devs[0].rec[mark..].iter().copied()) > 0.4, "the other slot keeps playing");
    }

    #[test]
    fn ninth_speaker_is_refused() {
        let e = Engine::new(48_000.0);
        let ids: Vec<u32> = (0..8).map(|_| e.add_speaker(48_000.0).unwrap()).collect();
        assert_eq!(ids, (0..8).collect::<Vec<u32>>());
        assert_eq!(e.add_speaker(48_000.0), None);
        e.remove_speaker(3);
        assert_eq!(e.add_speaker(44_100.0), Some(3));
    }

    #[test]
    fn slot_reuse_starts_clean() {
        let mut s = sim(&[(48e3, 48e3, 0.0)]);
        let mut rng = 0x2545_F491_4F6C_DD1Du64;
        s.run(1000.0, &mut |e: &Engine, _b: u64, t: u64| {
            let v: Vec<f32> = (0..SB * 2).map(|_| xorshift(&mut rng) * 0.8).collect();
            e.push_stereo(&v, t);
        });
        assert!(peak(s.devs[0].rec.iter().copied()) > 0.4);
        s.e.remove_speaker(0);
        assert_eq!(s.e.add_speaker(48e3), Some(0));
        s.e.set_matrix(0, &lr(1.0));
        for k in 0..20u64 {
            let mut out = [7.0f32; 1024];
            s.e.render(0, &mut out, T0 + 1_000_000_000 + k * 10_666_667);
            assert!(out.iter().all(|v| *v == 0.0), "block {k}");
        }
    }

    #[test]
    fn non_finite_input_does_not_poison() {
        let bad = |b: u64, j: u64| b == 100 && j % 7 == 0;
        let junk = |j: u64| if j % 2 == 0 { f32::NAN } else { f32::INFINITY };
        for bed in [false, true] {
            let mut s = sim(&[(48e3, 48e3, 0.0)]);
            let sig = sine(200.0, 0.5);
            s.run(1500.0, &mut |e: &Engine, b: u64, t: u64| {
                let fr = (0..SB).map(|j| if bad(b, j) { [junk(j); 2] } else { sig(b * SB + j) });
                if bed {
                    let v: Vec<f32> = fr.flat_map(|[l, r]| [l, r, junk(0), 0.0, junk(1), 0.0]).collect();
                    e.push_bed(&v, t);
                } else {
                    e.push_stereo(&fr.flatten().collect::<Vec<f32>>(), t);
                }
            });
            let d = &s.devs[0];
            assert!(d.rec.iter().all(|v| v.is_finite()), "bed {bed}");
            let at = |ms: f64| ((ms * MS + T0 as f64 - d.rec_start) * 48e-6) as usize;
            // The bad block was captured at 1000 ms and is heard at 1060 ms.
            let p = peak(d.left().skip(at(1260.0)).take(at(1460.0) - at(1260.0)));
            assert!((p - 0.5).abs() < 0.005, "bed {bed}: peak {p} after the bad block");
        }
    }

    #[test]
    fn starvation_fade_spans_small_blocks() {
        let mut s = sim(&[(48e3, 48e3, 0.0)]);
        s.devs[0].block = 32;
        let gap = |b: u64| (100..200).contains(&b) || (300..315).contains(&b);
        let mut tone = stereo(sine(200.0, 0.5));
        s.run(4000.0, &mut |e: &Engine, b: u64, t: u64| if !gap(b) { tone(e, b, t) });
        let l: Vec<f32> = s.devs[0].left().collect();
        assert!((peak(l[l.len() - 14_400..].iter().copied()) - 0.5).abs() < 0.005);
        let step = max_step(l.into_iter());
        assert!(step <= 1.5 * sine_step(200.0, 0.5), "step {step}");
    }

    #[test]
    fn solo_transitions_are_ramped() {
        let mut s = sim(&[(48e3, 48e3, 0.0), (48e3, 48e3, 1.3)]);
        let mut tone = stereo(sine(230.0, 0.5)); // block edges at 103 and 113 fall near the sine's peak
        s.run(2000.0, &mut |e: &Engine, b: u64, t: u64| {
            if (103..113).contains(&b) {
                e.push_solo(1, &[0.0; SB as usize * 2], t);
            } else {
                tone(e, b, t);
            }
        });
        for d in &s.devs {
            let step = max_step(d.left());
            assert!(step <= 1.5 * sine_step(230.0, 0.5), "slot {}: step {step}", d.id);
        }
    }

    #[test]
    fn render_stall_does_not_replay_old_audio() {
        let mut s = sim(&[(48e3, 48e3, 0.0)]);
        let tone = sine(200.0, 0.3);
        let marker = bursts(vec![48_000 * 95 / 100]); // source 950 ms, due at 1010 ms
        let mut src = stereo(move |n| match n {
            _ if n < 48_000 * 9 / 10 || n >= 48_000 * 3 / 2 => tone(n),
            _ => marker(n).map(|v| v * 1.8),
        });
        s.run(1000.0, &mut src);
        s.devs[0].next += 1e9; // the device's callback stalls for 1 s; capture carries on
        s.run(2500.0, &mut src);
        let l: Vec<f32> = s.devs[0].left().collect();
        let p = peak(l.iter().copied());
        assert!(p < 0.35, "peak {p}: the stale marker was heard");
        assert!((peak(l[l.len() - 9600..].iter().copied()) - 0.3).abs() < 0.003);
        assert_eq!(s.e.underruns(0), 1, "the stall cut is a dropout");
    }

    #[test]
    fn negative_delay_is_zero() {
        let mut s = sim(&[(48e3, 48e3, 0.0), (48e3, 48e3, 0.0)]);
        s.e.set_delay_ms(1, -100.0);
        s.run(1500.0, &mut stereo(bursts(vec![48_000 + 50])));
        assert_eq!(s.devs[0].onset(0), s.devs[1].onset(0));
    }

    /// Left driver L + C, right driver R + C: hears the front in every upmix mode.
    fn lrc() -> Matrix {
        let mut m = lr(1.0);
        m[0][2] = 0.7071;
        m[1][2] = 0.7071;
        m
    }

    #[test]
    fn mode_switch_is_crossfaded() {
        let mut s = sim(&[(48e3, 48e3, 0.0)]);
        s.e.set_matrix(0, &lrc());
        let mut src = stereo(sine(200.0, 0.5));
        let tail = |d: &Dev| peak(d.left().skip(d.rec.len() / 2 - 14_400));
        s.run(1000.0, &mut src);
        s.e.set_upmix_mode(UpmixMode::Spatial);
        s.run(2000.0, &mut src);
        let spatial = tail(&s.devs[0]);
        s.e.set_upmix_mode(UpmixMode::Ambience);
        s.run(3000.0, &mut src);
        let ambience = tail(&s.devs[0]);
        let step = max_step(s.devs[0].left());
        eprintln!("mode switch: peak spatial {spatial}, ambience {ambience}; step {step} vs bound {}", 1.5 * sine_step(200.0, 0.5));
        assert!((spatial - 0.5).abs() < 0.01 && (ambience - 0.5).abs() < 0.01, "{spatial} {ambience}");
        assert!(step <= 1.5 * sine_step(200.0, 0.5), "step {step}");
    }

    #[test]
    fn resume_has_no_click_in_any_mode() {
        use UpmixMode::*;
        let f = 190.3; // not a whole number of cycles over any gap, so a stale splice would show
        let gap = |b: u64| (100..200).contains(&b) || (300..315).contains(&b);
        let cases: [(&str, UpmixMode, Vec<(u64, UpmixMode)>, bool); 4] = [
            ("spatial", Spatial, vec![], false),
            ("ambience", Ambience, vec![], false),
            ("switch during and just after a resume", Ambience, vec![(200, Spatial), (316, Ambience)], false),
            ("spatial after solo", Spatial, vec![], true),
        ];
        for (name, start, switches, solo) in cases {
            let mut s = sim(&[(48e3, 48e3, 0.0), (48e3, 48e3, 1.3)]);
            for id in 0..2 {
                s.e.set_matrix(id, &lrc());
            }
            s.e.set_upmix_mode(start);
            let mut tone = stereo(sine(f, 0.5));
            s.run(4000.0, &mut |e: &Engine, b: u64, t: u64| {
                if let Some((_, md)) = switches.iter().find(|(at, _)| *at == b) {
                    e.set_upmix_mode(*md);
                }
                if solo && (103..113).contains(&b) {
                    e.push_solo(1, &[0.0; SB as usize * 2], t);
                } else if solo || !gap(b) {
                    tone(e, b, t);
                }
            });
            for d in &s.devs {
                let step = max_step(d.left());
                let tail = peak(d.left().skip(d.rec.len() / 2 - 14_400));
                eprintln!("resume, {name}, slot {}: step {step} (bound {}), tail peak {tail}", d.id, 1.5 * sine_step(f, 0.5));
                assert!(step <= 1.5 * sine_step(f, 0.5), "{name}, slot {}: step {step}", d.id);
                assert!((tail - 0.5).abs() < 0.01, "{name}, slot {}: tail peak {tail}", d.id);
            }
        }
    }

    #[test]
    fn spatial_mode_keeps_alignment() {
        let n0 = 48_000 + 123;
        let onsets = |mode: UpmixMode| {
            let mut s = sim(&[(48e3, 48e3, 0.0), (48e3, 48e3, 3.3)]);
            for id in 0..2 {
                s.e.set_matrix(id, &lrc());
            }
            s.e.set_delay_ms(1, 100.0);
            s.e.set_upmix_mode(mode);
            s.run(1500.0, &mut stereo(bursts(vec![n0])));
            (s.devs[0].onset(0), s.devs[1].onset(0))
        };
        let (a0, b0) = onsets(UpmixMode::Ambience);
        let (a, b) = onsets(UpmixMode::Spatial);
        let lat = crate::upmix3d::WINDOW as f64 / 48_000.0 * 1e9;
        eprintln!("spatial: diff {:.4} ms, shifts {:.4} / {:.4} ms", (b - a) / MS, (a - a0) / MS, (b - b0) / MS);
        assert!(((b - a) - 100.0 * MS).abs() < 0.1 * MS, "diff {} ms", (b - a) / MS);
        assert!(((a - a0) - (b - b0)).abs() < 1e-3 * MS, "shifts differ");
        assert!(((a - a0) - lat).abs() < 0.1 * MS, "shift {} ms", (a - a0) / MS);
    }

    #[test]
    fn eq_change_does_not_click() {
        let mut s = sim(&[(48e3, 48e3, 0.0)]);
        let mut src = stereo(sine(200.0, 0.5));
        let tail = |d: &Dev| peak(d.left().skip(d.rec.len() / 2 - 14_400));
        s.run(1000.0, &mut src);
        let mut cut = [0.0; EQ_BANDS];
        cut[2..4].fill(-12.0); // 125 and 250 Hz, either side of the tone
        s.e.set_eq(0, &cut);
        s.run(2000.0, &mut src);
        let cut_peak = tail(&s.devs[0]);
        s.e.set_eq(0, &[-3.0; EQ_BANDS]);
        s.run(3000.0, &mut src);
        s.e.set_eq(0, &[0.0; EQ_BANDS]);
        s.run(4000.0, &mut src);
        let flat_peak = tail(&s.devs[0]);
        let step = max_step(s.devs[0].left());
        eprintln!("eq change: peak cut {cut_peak}, flat again {flat_peak}; step {step} vs bound {}", 1.5 * sine_step(200.0, 0.5));
        assert!(cut_peak < 0.25, "the cut did not apply: {cut_peak}");
        assert!((flat_peak - 0.5).abs() < 0.005, "flat is not a bypass: {flat_peak}");
        assert!(step <= 1.5 * sine_step(200.0, 0.5), "step {step}");
    }

    #[test]
    fn rapid_eq_changes_do_not_click() {
        let mut s = sim(&[(48e3, 48e3, 0.0)]);
        let mut src = stereo(sine(1000.0, 0.5));
        s.run(1000.0, &mut src);
        let curve = |k: usize| -> [f32; EQ_BANDS] { std::array::from_fn(|b| -(((k * 3 + b * 5) % 13) as f32)) };
        for k in 0..20 {
            s.e.set_eq(0, &curve(k)); // 1 ms apart: most land inside one render block or one cross-fade
            s.run(1001.0 + k as f64, &mut src);
        }
        s.run(2000.0, &mut src);
        let d = &s.devs[0];
        let want = 0.5 * 10f64.powf(crate::eq::response_db(&curve(19))[5] as f64 / 20.0);
        let tail = peak(d.left().skip(d.rec.len() / 2 - 14_400)) as f64;
        let step = max_step(d.left());
        eprintln!("rapid eq: tail {tail}, last curve wants {want}; step {step} vs bound {}", 1.5 * sine_step(1000.0, 0.5));
        assert!((tail / want - 1.0).abs() < 0.02, "ended at {tail}, the last curve gives {want}");
        assert!(step <= 1.5 * sine_step(1000.0, 0.5), "step {step}");
    }

    #[test]
    fn eq_keeps_alignment() {
        let mut s = sim(&[(48e3, 48e3, 0.0), (48e3, 48e3, 3.3)]);
        s.e.set_delay_ms(1, 100.0);
        s.e.set_eq(1, &[-12.0, -12.0, -9.0, -6.0, -3.0, -6.0, -12.0, -3.0, -12.0, -12.0]);
        let n0 = 48_000 + 123;
        s.run(1500.0, &mut stereo(bursts(vec![n0])));
        let (a, b) = (s.devs[0].onset(0), s.devs[1].onset(0));
        let pb = peak(s.devs[1].left());
        eprintln!("eq alignment: diff {:.4} ms, peak with eq {pb}", (b - a) / MS);
        assert!(pb < 0.45, "the eq did not apply: {pb}");
        assert!(((b - a) - 100.0 * MS).abs() < 0.1 * MS, "diff {} ms", (b - a) / MS);
    }

    #[test]
    fn reused_slot_has_flat_eq() {
        let mut s = sim(&[(48e3, 48e3, 0.0)]);
        s.e.set_eq(0, &[-12.0; EQ_BANDS]);
        s.e.remove_speaker(0);
        assert_eq!(s.e.add_speaker(48e3), Some(0));
        s.e.set_matrix(0, &lr(1.0));
        s.e.set_eq(99, &[-12.0; EQ_BANDS]); // ignored
        s.run(1000.0, &mut stereo(sine(1000.0, 0.5)));
        let p = peak(s.devs[0].left().skip(s.devs[0].rec.len() / 2 - 14_400));
        assert!((p - 0.5).abs() < 0.005, "peak {p}");
    }

    /// Two slots hearing L, R and C, in Spatial mode (so C carries the centre), a 230 Hz tone plus a
    /// 1.1 kHz tone panned left; `control` runs before each source block.
    fn treated(control: &mut dyn FnMut(&Engine, u64), until_ms: f64) -> Sim {
        let mut s = sim(&[(48e3, 48e3, 0.0), (44_100.0, 44_100.0, 1.3)]);
        for id in 0..2 {
            s.e.set_matrix(id, &lrc());
        }
        s.e.set_upmix_mode(UpmixMode::Spatial);
        let (a, b) = (sine(230.0, 0.4), sine(1100.0, 0.3));
        let mut tone = stereo(move |n| [a(n)[0] + b(n)[0], a(n)[0]]);
        s.run(until_ms, &mut |e: &Engine, blk: u64, t: u64| {
            control(e, blk);
            tone(e, blk, t)
        });
        s
    }

    #[test]
    fn night_and_dialogue_at_zero_are_bit_identical() {
        let base = treated(&mut |_, _| {}, 3000.0);
        // Set to 0 explicitly: the same output, sample for sample.
        let zero = treated(&mut |e, _| (e.set_night(0.0), e.set_dialogue(0.0)).1, 3000.0);
        // On for the first second, then 0: once the 200 ms ramp has played out, a bypass again.
        let after = treated(&mut |e, b| (e.set_night((b < 100) as u8 as f32), e.set_dialogue((b < 100) as u8 as f32)).1, 3000.0);
        for k in 0..2 {
            let (b, z, a) = (&base.devs[k], &zero.devs[k], &after.devs[k]);
            assert_eq!(b.rec.len(), z.rec.len());
            assert!(b.rec.iter().zip(&z.rec).all(|(x, y)| x.to_bits() == y.to_bits()), "slot {k}: set to 0 is not a bypass");
            // Source 1000 ms + 200 ms ramp, heard 60 ms (+ the spatial window) later; compare from 1500 ms.
            let from = ((1500.0 * MS + T0 as f64 - b.rec_start) * b.rate / 1e9) as usize * 2;
            assert!(peak(b.rec[from..].iter().copied()) > 0.3);
            let same = b.rec[from..].iter().zip(&a.rec[from..]).all(|(x, y)| x.to_bits() == y.to_bits());
            assert!(same, "slot {k}: back at 0 is not a bypass");
            assert!(b.rec[..from].iter().zip(&a.rec[..from]).any(|(x, y)| x != y), "slot {k}: the treatment never applied");
        }
    }

    #[test]
    fn night_change_does_not_click() {
        // One change at a time, 1 s apart: night 0 → 1, 1 → 0, then dialogue 0 → 1, 1 → 0.
        let changes = [(100, "night 0 -> 1"), (200, "night 1 -> 0"), (300, "dialogue 0 -> 1"), (400, "dialogue 1 -> 0")];
        let s = treated(
            &mut |e, b| {
                e.set_night(if (100..200).contains(&b) { 1.0 } else { 0.0 });
                e.set_dialogue(if (300..400).contains(&b) { 1.0 } else { 0.0 });
            },
            5000.0,
        );
        let mut bad = Vec::new();
        for d in &s.devs {
            let l: Vec<f32> = d.left().collect();
            let at = |ms: f64| ((ms * MS + T0 as f64 - d.rec_start) * d.rate / 1e9) as usize;
            let step = |from: f64, to: f64| max_step(l[at(from)..at(to)].iter().copied());
            for (b, name) in changes {
                // Heard 60 ms plus the spatial window after capture; the ramp lasts 200 ms.
                let h = b as f64 * 10.0 + BASE_MS + crate::upmix3d::WINDOW as f64 / 48.0;
                let (before, inside, after) = (step(h - 250.0, h - 5.0), step(h - 5.0, h + 260.0), step(h + 300.0, h + 500.0));
                let steady = before.max(after);
                eprintln!(
                    "{name}, slot {}: largest step in the transition {inside}, steady before {before}, after {after} (ratio {:.2})",
                    d.id,
                    inside / steady
                );
                bad.extend((inside > 1.5 * steady).then(|| format!("{name}, slot {}: step {inside} vs steady before {before}, after {after}", d.id)));
            }
        }
        assert!(bad.is_empty(), "{bad:?}");
    }

    #[test]
    fn night_lfe_is_cut_12_db() {
        // A 50 Hz tone in the LFE only, below the threshold: night 1 trims it by 12 dB and nothing else.
        let level = |night: f32| {
            let mut s = sim(&[(48e3, 48e3, 0.0)]);
            let mut m = ZERO;
            m[0][3] = 1.0;
            s.e.set_matrix(0, &m);
            s.e.set_night(night);
            let sig = sine(50.0, 0.03);
            s.run(2000.0, &mut |e: &Engine, b: u64, t: u64| {
                let v: Vec<f32> = (b * SB..(b + 1) * SB).flat_map(|n| [0.0, 0.0, 0.0, sig(n)[0], 0.0, 0.0]).collect();
                e.push_bed(&v, t);
            });
            let tail: Vec<f32> = s.devs[0].left().skip(s.devs[0].rec.len() / 2 - 48_000).collect();
            (tail.iter().map(|v| (*v as f64).powi(2)).sum::<f64>() / tail.len() as f64).sqrt()
        };
        let cut = 20.0 * (level(1.0) / level(0.0)).log10();
        eprintln!("LFE at night 1: {cut:.3} dB");
        assert!((cut + 12.0).abs() <= 0.5, "LFE {cut} dB");
    }

    #[test]
    fn night_resume_does_not_burst() {
        // Night on throughout; capture stops for 1 s, then for 150 ms (an underrun), then resumes.
        let f = 190.3;
        let gap = |b: u64| (100..200).contains(&b) || (300..315).contains(&b);
        let mut s = sim(&[(48e3, 48e3, 0.0)]);
        s.e.set_night(1.0);
        let mut tone = stereo(sine(f, 0.5));
        s.run(4000.0, &mut |e: &Engine, b: u64, t: u64| if !gap(b) { tone(e, b, t) });
        let d = &s.devs[0];
        let l: Vec<f32> = d.left().collect();
        let at = |ms: f64| ((ms * MS + T0 as f64 - d.rec_start) * 48e-6) as usize;
        let settled = peak(l[at(800.0)..at(990.0)].iter().copied());
        let step = max_step(l.iter().copied());
        let resumed = [peak(l[at(2000.0)..at(2600.0)].iter().copied()), peak(l[at(3150.0)..at(3700.0)].iter().copied())];
        eprintln!("night resume: settled peak {settled}, after resumes {resumed:?}; step {step} vs bound {}", 1.5 * sine_step(f, 0.5));
        assert!(settled < 0.15, "night did not apply: {settled}");
        assert!(step <= 1.5 * sine_step(f, 0.5), "step {step}");
        // No burst: nothing after a resume is more than 1 dB above the settled level.
        assert!(resumed.iter().all(|p| *p <= settled * 1.122), "burst after resume: {resumed:?} vs {settled}");
    }

    #[test]
    fn push_with_night_and_dialogue_does_not_allocate() {
        use crate::upmix3d::tests::ALLOCS;
        let e = Engine::new(48_000.0);
        let id = e.add_speaker(48_000.0).unwrap();
        e.set_matrix(id, &lrc());
        let mut x = 1u64;
        let st: Vec<f32> = (0..2 * 9000).map(|_| xorshift(&mut x) * 0.5).collect();
        let bed: Vec<f32> = (0..BED * 600).map(|_| xorshift(&mut x) * 0.5).collect();
        e.push_stereo(&st[..960], T0); // first push: the slot goes live
        e.set_night(1.0);
        e.set_dialogue(0.7);
        let before = ALLOCS.with(std::cell::Cell::get);
        for (k, n) in [1usize, 480, 512, 4096, 5000].into_iter().enumerate() {
            e.push_stereo(&st[..2 * n], T0 + (k as u64 + 1) * SNS);
        }
        e.push_bed(&bed, T0 + 9 * SNS);
        assert_eq!(ALLOCS.with(std::cell::Cell::get) - before, 0, "push allocated");
    }

    fn xorshift(x: &mut u64) -> f32 {
        *x ^= *x << 13;
        *x ^= *x >> 7;
        *x ^= *x << 17;
        (*x >> 40) as f32 / (1u64 << 23) as f32 - 1.0 // -1..1
    }

    #[test]
    fn threads_do_not_corrupt() {
        use std::sync::Arc;
        use std::thread::{sleep, spawn};
        use std::time::{Duration, Instant};
        let e = Arc::new(Engine::new(48_000.0));
        let ids: Vec<u32> = [48e3, 44_100.0, 96e3].iter().map(|&r| e.add_speaker(r).unwrap()).collect();
        for &id in &ids {
            e.set_matrix(id, &lr(1.0));
        }
        let t0 = Instant::now();
        let now = move || 1_000_000_000 + t0.elapsed().as_nanos() as u64;
        let done = move || t0.elapsed() > Duration::from_secs(2);
        let bad = |out: &[f32]| out.iter().filter(|v| !v.is_finite() || v.abs() > 1.0).count();
        let mut hs = Vec::new();
        let p = Arc::clone(&e);
        hs.push(spawn(move || {
            let (mut rng, mut blk) = (1u64, vec![0f32; 1024]);
            while !done() {
                blk.iter_mut().for_each(|v| *v = xorshift(&mut rng));
                p.push_stereo(&blk, now() - 10_666_667);
                sleep(Duration::from_micros(10_667));
            }
            (0, false)
        }));
        for &id in &ids {
            let r = Arc::clone(&e);
            hs.push(spawn(move || {
                let (mut out, mut n, mut heard) = ([0f32; 1024], 0, false);
                while !done() {
                    r.render(id, &mut out, now());
                    n += bad(&out);
                    heard |= out.iter().any(|v| *v != 0.0);
                    sleep(Duration::from_micros(10_667));
                }
                (n, heard)
            }));
        }
        let c = Arc::clone(&e);
        hs.push(spawn(move || {
            let (mut n, mut k, mut fourth) = (0, 0u32, None);
            let mut out = [0f32; 256];
            while !done() {
                k += 1;
                fourth = match fourth {
                    None => c.add_speaker(44_100.0),
                    Some(id) => {
                        c.render(id, &mut out, now());
                        n += bad(&out);
                        c.remove_speaker(id);
                        None
                    }
                };
                for id in 0..4 {
                    c.set_matrix(id, &lr(if k % 2 == 0 { 1.0 } else { 0.3 }));
                }
                if k % 100 == 0 {
                    c.set_delay_ms(k / 100 % 3, (k / 100 % 7) as f32);
                }
                c.set_master(1.0 - (k % 2) as f32 * 0.5);
                sleep(Duration::from_millis(1));
            }
            (n, false)
        }));
        let res: Vec<(usize, bool)> = hs.into_iter().map(|h| h.join().unwrap()).collect();
        assert!(res.iter().all(|r| r.0 == 0), "{res:?}");
        assert!(res.iter().any(|r| r.1), "no render thread produced sound");
    }
}

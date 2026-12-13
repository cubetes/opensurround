//! Benchmarks: `cargo test --release -- --ignored bench --nocapture --test-threads 1`. Each runs its
//! workload 5 times and prints the best (and worst) as ns per frame and % of one core at 48 kHz.
use crate::dynamics::NightMode;
use crate::engine::{Engine, Limiter, UpmixMode};
use crate::eq::{Eq, EQ_BANDS};
use crate::fft::{Fft, RealFft};
use crate::resample::Resampler;
use crate::ring::Ring;
use crate::steer::Matrix;
use crate::upmix3d::Upmix3d;
use crate::BED;
use std::hint::black_box;
use std::time::{Duration, Instant};

const FS: f64 = 48_000.0;
const SECS: usize = 2;
const M: Matrix = [[1.0, 0.0, 0.7071, 0.5, 0.8, 0.0], [0.0, 0.3, 0.7071, 0.5, 0.0, 0.2]];
const CURVE: [f32; EQ_BANDS] = [-3.0, -6.0, -1.0, -2.0, -4.0, -1.5, -4.0, -2.0, -8.0, -12.0];

/// `frames` frames of work per run; prints the best and worst of 5 runs.
fn report(name: &str, frames: usize, mut run: impl FnMut() -> Duration) {
    let ns: Vec<f64> = (0..5).map(|_| run().as_secs_f64() * 1e9 / frames as f64).collect();
    let (best, worst) = ns.iter().fold((f64::MAX, 0f64), |(b, w), &v| (b.min(v), w.max(v)));
    println!("bench {name:<34} {best:9.2} ns/frame {:7.3} % core   (worst {worst:.2})", best * FS / 1e9 * 100.0);
}

/// Speech-like stereo noise with a 220 Hz tone, partly correlated.
fn stereo(frames: usize) -> Vec<f32> {
    let (mut x, mut a, mut b) = (0x2545_F491_4F6C_DD1Du64, 0f32, 0f32);
    let mut rnd = move || {
        x ^= x << 13;
        x ^= x >> 7;
        x ^= x << 17;
        (x >> 40) as f32 / (1u64 << 23) as f32 - 1.0
    };
    (0..frames)
        .flat_map(|i| {
            a += 0.2 * (rnd() - a);
            b += 0.2 * (rnd() - b);
            let t = (std::f64::consts::TAU * 220.0 * i as f64 / FS).sin() as f32;
            [0.3 * t + 0.4 * a, 0.3 * t + 0.25 * a + 0.3 * b]
        })
        .collect()
}

fn bed(frames: usize) -> Vec<f32> {
    stereo(frames).chunks_exact(2).flat_map(|s| [s[0], s[1], 0.5 * (s[0] + s[1]), 0.3 * s[0], 0.4 * s[1], 0.4 * s[0]]).collect()
}

fn engine(slots: usize, mode: UpmixMode, eq: bool) -> Engine {
    let e = Engine::new(FS);
    e.set_upmix_mode(mode);
    for _ in 0..slots {
        let id = e.add_speaker(FS).unwrap();
        e.set_matrix(id, &M);
        if eq {
            e.set_eq(id as usize, &CURVE);
        }
    }
    e
}

/// Capture pushes 480 frames every 10 ms and each slot renders 512 frames every 10.67 ms, in host
/// time order, for 0.5 s of warm-up and then SECS seconds. Returns the time spent in the chosen calls.
fn simulate(e: &Engine, slots: usize, time_push: bool, time_render: bool) -> Duration {
    const T0: u64 = 1_000_000_000;
    let src = stereo(480);
    let (mut blk, mut next, mut out) = (0u64, vec![T0 as f64; slots], [0f32; 1024]);
    let (mut spent, mut heard) = (Duration::ZERO, false);
    let warm = T0 as f64 + 0.5e9;
    let until = warm + SECS as f64 * 1e9;
    loop {
        let push_at = (T0 + (blk + 1) * 10_000_000) as f64;
        let (i, at) = next.iter().enumerate().fold((None, push_at), |b, (i, &n)| if n < b.1 { (Some(i), n) } else { b });
        if at > until {
            break;
        }
        let t = Instant::now();
        let timed = match i {
            None => {
                e.push_stereo(&src, T0 + blk * 10_000_000);
                blk += 1;
                time_push
            }
            Some(i) => {
                e.render(i as u32, &mut out, next[i] as u64);
                heard |= out.iter().any(|v| *v != 0.0);
                next[i] += 512.0 * 1e9 / FS;
                time_render
            }
        };
        if timed && at >= warm {
            spent += t.elapsed();
        }
    }
    assert!(heard || slots == 0, "nothing rendered");
    spent
}

#[test]
#[ignore]
fn bench_push_stereo() {
    for (name, mode) in [("off", UpmixMode::Off), ("ambience", UpmixMode::Ambience), ("spatial", UpmixMode::Spatial)] {
        report(&format!("push_stereo {name}, 3 slots"), SECS * 48_000, || simulate(&engine(3, mode, false), 3, true, false));
    }
}

#[test]
#[ignore]
fn bench_render() {
    for n in [1, 4, 8] {
        report(&format!("render {n} slot(s), all together"), SECS * 48_000, || simulate(&engine(n, UpmixMode::Ambience, false), n, false, true));
    }
}

#[test]
#[ignore]
fn bench_engine_total() {
    report("engine 3 slots spatial + eq, total", SECS * 48_000, || simulate(&engine(3, UpmixMode::Spatial, true), 3, true, true));
}

#[test]
#[ignore]
fn bench_upmix3d() {
    let st = stereo(SECS * 48_000);
    let mut out = vec![0f32; SECS * 48_000 * BED];
    for (name, synth) in [("Upmix3d::process", true), ("Upmix3d::process, analysis only", false)] {
        report(name, SECS * 48_000, || {
            let mut u = Upmix3d::new(FS);
            u.set_synthesis(synth);
            let t = Instant::now();
            for (s, b) in st.chunks(960).zip(out.chunks_mut(480 * BED)) {
                u.process(s, 1.0, b);
            }
            black_box(&out);
            t.elapsed()
        });
    }
}

#[test]
#[ignore]
fn bench_eq() {
    let st = stereo(SECS * 48_000);
    report("Eq::process, 10 bands", SECS * 48_000, || {
        let (mut eq, mut x) = (Eq::new(FS), st.clone());
        eq.set_gains_db(&CURVE);
        let t = Instant::now();
        for b in x.chunks_mut(1024) {
            eq.process(b);
        }
        black_box(&x);
        t.elapsed()
    });
}

#[test]
#[ignore]
fn bench_limiter() {
    // Loud enough to limit all the way through (the cost when it works; below the threshold render skips it).
    let st: Vec<f32> = stereo(SECS * 48_000).iter().map(|v| v * 4.0).collect();
    report("Limiter::process, limiting", SECS * 48_000, || {
        let (mut lim, mut x) = (Limiter::IDLE, st.clone());
        let t = Instant::now();
        for b in x.chunks_mut(1024) {
            lim.process(b, FS);
        }
        black_box(&x);
        t.elapsed()
    });
}

#[test]
#[ignore]
fn bench_night() {
    let src = bed(SECS * 48_000);
    for amount in [1.0, 0.0] {
        report(&format!("NightMode::process, amount {amount}"), SECS * 48_000, || {
            let (mut n, mut x) = (NightMode::new(FS), src.clone());
            let t = Instant::now();
            for b in x.chunks_mut(480 * BED) {
                n.process(b, amount);
            }
            black_box(&x);
            t.elapsed()
        });
    }
}

#[test]
#[ignore]
fn bench_resampler() {
    let ring = Ring::new(1 << 17);
    ring.push(&stereo(1 << 17));
    let frames = 120_000;
    let mut out = [0f32; 1024];
    report("Resampler::read, 44.1 -> 48 kHz", frames, || {
        let mut r = Resampler::new();
        r.pos = 2.0;
        let t = Instant::now();
        for _ in 0..frames / 512 {
            r.read(&ring, 44_100.0 / 48_000.0, &mut out);
            black_box(&out);
        }
        t.elapsed()
    });
}

#[test]
#[ignore]
fn bench_fft() {
    let f = Fft::new(1024);
    let st = stereo(1024);
    let (re0, im0): (Vec<f32>, Vec<f32>) = st.chunks_exact(2).map(|s| (s[0], s[1])).unzip();
    let calls = 4000;
    // Per frame: one 1024-point transform per 512-frame hop, as Upmix3d spends it.
    report("Fft::forward 1024, per hop frame", calls * 512, || {
        let (mut re, mut im) = (re0.clone(), im0.clone());
        let t = Instant::now();
        for _ in 0..calls {
            f.forward(&mut re, &mut im);
            re.copy_from_slice(&re0);
            im.copy_from_slice(&im0);
        }
        black_box(&re);
        t.elapsed()
    });
    let r = RealFft::new(1024);
    let x: Vec<f32> = st.iter().step_by(2).copied().collect();
    let (mut re, mut im) = (vec![0f32; 513], vec![0f32; 513]);
    report("RealFft::forward 1024, per hop frame", calls * 512, || {
        let t = Instant::now();
        for _ in 0..calls {
            r.forward(&x, &mut re, &mut im);
            black_box(&re);
        }
        t.elapsed()
    });
}

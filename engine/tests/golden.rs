//! Golden guard for the performance pass: one fixed 10 s scenario per upmix mode, rendered from
//! deterministic input and compared sample for sample with references generated at 84bb55b, the
//! commit before the pass. `spatial` was regenerated with the per-speaker limiter (final review I-1, a
//! ruled change): only slot 0 changed, every changed frame within 47 ms after a frame the old build put above 0.9. Each scenario has two slots (48 kHz with a fast clock, 44.1 kHz with a
//! slow one), turns EQ, night and dialogue on and off, switches mode and back (once mid-fade),
//! changes a delay and a matrix, and has a 150 ms starvation gap.
//!
//! `GOLDEN_BLESS=1` writes a missing reference; it never overwrites one. `GOLDEN_DUMP=<dir>` also writes
//! this build's output there, to compare two commits byte for byte.
use engine::engine::{Engine, UpmixMode};
use engine::eq::EQ_BANDS;
use std::f64::consts::TAU;
use std::path::PathBuf;

const T0: u64 = 5_000_000_000;
const CAPTURE: f64 = 48_000.0;
const SB: u64 = 480; // capture block, frames
const SNS: u64 = 10_000_000; // capture block, ns
const SECONDS: u64 = 10;

/// Largest allowed |output − reference| per scenario. 0 means bit-exact (to_bits equal). A change
/// that reorders arithmetic on a path raises its scenarios to at most 1e-6 and says so in its commit.
const TOLERANCE: [(&str, f32); 3] = [("off", 0.0), ("ambience", 1e-6), ("spatial", 1e-6)]; // 3D upmix: real FFT

struct Dev {
    id: u32,
    rate: f64, // true rate
    block: usize,
    next: f64, // host ns of the next render block
    rec: Vec<f32>,
}

fn xorshift(x: &mut u64) -> f64 {
    *x ^= *x << 13;
    *x ^= *x >> 7;
    *x ^= *x << 17;
    (*x >> 11) as f64 / (1u64 << 52) as f64 - 1.0 // -1..1
}

/// Partly correlated stereo: a 220 Hz tone (R phase-shifted), a 1.5 kHz tone on L, low-passed
/// noise shared 60/40, under a slow swell from about −40 to −1 dBFS so night mode works.
fn source(frames: u64) -> Vec<f32> {
    let (mut x, mut n1, mut n2) = (0x2545_F491_4F6C_DD1Du64, 0.0f64, 0.0f64);
    let mut out = Vec::with_capacity(2 * frames as usize);
    for i in 0..frames {
        let t = i as f64 / CAPTURE;
        n1 += 0.2 * (xorshift(&mut x) - n1);
        n2 += 0.2 * (xorshift(&mut x) - n2);
        let env = 0.5 + 0.45 * (TAU * 0.3 * t).sin();
        let l = 0.4 * (TAU * 220.0 * t).sin() + 0.15 * (TAU * 1500.0 * t).sin() + 0.5 * n1;
        let r = 0.4 * (TAU * 220.0 * t + 0.4).sin() + 0.3 * n1 + 0.4 * n2;
        out.extend([(env * l) as f32, (env * r) as f32]);
    }
    out
}

const M0: [[f32; 6]; 2] = [[1.0, 0.0, 0.7071, 0.5, 0.8, 0.0], [0.0, 0.3, 0.7071, 0.5, 0.0, 0.2]];
const M1: [[f32; 6]; 2] = [[0.2, 0.9, 0.0, 1.0, 0.0, 0.7], [0.0, 0.6, 0.5, 1.0, 0.3, 0.9]];
const M1B: [[f32; 6]; 2] = [[0.0, 1.0, 0.3, 0.0, 0.0, 0.0], [0.0, 0.0, 0.3, 0.0, 0.0, 1.0]];
const EQ_A: [f32; EQ_BANDS] = [-3.0, -6.0, 0.0, -2.0, 0.0, -1.5, -4.0, 0.0, -8.0, -12.0];
const EQ_B: [f32; EQ_BANDS] = [-12.0, -9.0, -6.0, -3.0, 0.0, 0.0, 0.0, -2.0, -2.0, -2.0];
const EQ_C: [f32; EQ_BANDS] = [-1.0; EQ_BANDS];

/// Control changes before capture block `b` (100 blocks per second).
fn control(e: &Engine, b: u64, mode: UpmixMode, other: UpmixMode) {
    match b {
        0 => {
            e.set_upmix_mode(mode);
            e.set_matrix(0, &M0);
            e.set_matrix(1, &M1);
        }
        100 => {
            e.set_eq(0, &EQ_A);
            e.set_eq(1, &EQ_B);
        }
        200 => e.set_night(1.0),
        250 => e.set_dialogue(0.7),
        300 => e.set_upmix_mode(other),
        400 => e.set_upmix_mode(mode),
        450 => e.set_delay_ms(1, 30.0),
        600 => (e.set_night(0.0), e.set_dialogue(0.0)).1,
        650 => e.set_matrix(1, &M1B),
        700 => {
            e.set_eq(0, &[0.0; EQ_BANDS]);
            e.set_eq(1, &EQ_C);
        }
        750 => e.set_upmix_mode(other),
        751 => e.set_upmix_mode(mode), // inside the 20 ms fade: waits for it to end
        800 => e.set_night(0.5),
        850 => e.set_delay_ms(0, 12.5),
        900 => (e.set_surround_level(0.6), e.set_master(0.8)).1,
        _ => {}
    }
}

/// Both slots' output for 10 s, slot 0 then slot 1.
fn render(mode: UpmixMode, other: UpmixMode) -> (Vec<f32>, Vec<f32>) {
    let e = Engine::new(CAPTURE);
    let mut devs: Vec<Dev> = [(48_000.0, 48_000.0 * 1.0002, 512, 0.0), (44_100.0, 44_100.0 * 0.9999, 441, 1.3)]
        .iter()
        .map(|&(nominal, rate, block, phase_ms)| Dev {
            id: e.add_speaker(nominal).unwrap(),
            rate,
            block,
            next: T0 as f64 + phase_ms * 1e6,
            rec: Vec::new(),
        })
        .collect();
    let src = source(SECONDS * 100 * SB);
    let until = (T0 + SECONDS * 1_000_000_000) as f64;
    let mut blk = 0u64;
    loop {
        let push_at = (T0 + (blk + 1) * SNS) as f64; // a block is handed over once complete
        let (dev, at) = devs.iter().enumerate().fold((None, push_at), |best, (i, d)| if d.next < best.1 { (Some(i), d.next) } else { best });
        if at > until {
            break;
        }
        match dev {
            None => {
                control(&e, blk, mode, other);
                if !(500..515).contains(&blk) {
                    let s = (blk * SB * 2) as usize;
                    e.push_stereo(&src[s..s + 2 * SB as usize], T0 + blk * SNS);
                }
                blk += 1;
            }
            Some(i) => {
                let d = &mut devs[i];
                let mut out = vec![7.0f32; 2 * d.block];
                e.render(d.id, &mut out, d.next.round() as u64);
                d.rec.extend_from_slice(&out);
                d.next += d.block as f64 * 1e9 / d.rate;
            }
        }
    }
    let mut d = devs.into_iter();
    (d.next().unwrap().rec, d.next().unwrap().rec)
}

fn path(name: &str) -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/golden").join(format!("{name}.f32"))
}

/// Header: two u64 sample counts (little-endian), then the samples as f32 little-endian.
fn encode(a: &[f32], b: &[f32]) -> Vec<u8> {
    let mut v = Vec::with_capacity(16 + 4 * (a.len() + b.len()));
    v.extend((a.len() as u64).to_le_bytes());
    v.extend((b.len() as u64).to_le_bytes());
    for x in a.iter().chain(b) {
        v.extend(x.to_le_bytes());
    }
    v
}

fn decode(bytes: &[u8]) -> (Vec<f32>, Vec<f32>) {
    let n = |i: usize| u64::from_le_bytes(bytes[i..i + 8].try_into().unwrap()) as usize;
    let (na, nb) = (n(0), n(8));
    assert_eq!(bytes.len(), 16 + 4 * (na + nb), "reference file length");
    let all: Vec<f32> = bytes[16..].chunks_exact(4).map(|c| f32::from_le_bytes(c.try_into().unwrap())).collect();
    (all[..na].to_vec(), all[na..].to_vec())
}

fn check(name: &str, mode: UpmixMode, other: UpmixMode) {
    let (a, b) = render(mode, other);
    let p = path(name);
    if let Some(dir) = std::env::var_os("GOLDEN_DUMP") {
        std::fs::write(PathBuf::from(dir).join(format!("{name}.f32")), encode(&a, &b)).unwrap(); // to compare two commits
    }
    if std::env::var_os("GOLDEN_BLESS").is_some() && !p.exists() {
        std::fs::create_dir_all(p.parent().unwrap()).unwrap();
        std::fs::write(&p, encode(&a, &b)).unwrap();
        eprintln!("golden {name}: wrote {}", p.display());
    }
    let bytes = std::fs::read(&p).unwrap_or_else(|e| panic!("{}: {e} (GOLDEN_BLESS=1 writes it from the reference commit)", p.display()));
    let (ra, rb) = decode(&bytes);
    let tol = TOLERANCE.iter().find(|t| t.0 == name).unwrap().1;
    for (slot, (got, want)) in [(&a, &ra), (&b, &rb)].into_iter().enumerate() {
        assert_eq!(got.len(), want.len(), "{name}, slot {slot}: length");
        assert!(want.iter().any(|v| v.abs() > 0.1), "{name}, slot {slot}: reference is silent");
        let same = |x: &f32, y: &f32| if tol == 0.0 { x.to_bits() == y.to_bits() } else { (x - y).abs() <= tol };
        let differ = got.iter().zip(want).filter(|(x, y)| x.to_bits() != y.to_bits()).count();
        let max = got.iter().zip(want).map(|(x, y)| (x - y).abs()).fold(0.0f32, f32::max);
        eprintln!("golden {name}, slot {slot}: {} samples, {differ} not bit-identical, largest difference {max:e} (tolerance {tol:e})", got.len());
        if let Some(i) = got.iter().zip(want).position(|(x, y)| !same(x, y)) {
            panic!("{name}, slot {slot}: sample {i} (frame {}) is {} vs reference {}; {differ} differ, largest {max:e}", i / 2, got[i], want[i]);
        }
    }
}

#[test]
fn golden_off() {
    check("off", UpmixMode::Off, UpmixMode::Ambience);
}

#[test]
fn golden_ambience() {
    check("ambience", UpmixMode::Ambience, UpmixMode::Spatial);
}

#[test]
fn golden_spatial() {
    check("spatial", UpmixMode::Spatial, UpmixMode::Off);
}

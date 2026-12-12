//! C interface. Thin wrappers only; the header is `include/engine.h`, written by hand.
//! No wrapper indexes or unwraps in a way that can panic, so nothing unwinds across the boundary.
use crate::calib;
use crate::engine::{Engine, UpmixMode};
use crate::eq::EQ_BANDS;
use crate::steer::{self, Matrix, Pos, SpeakerGeom};
use crate::{BASE_MS, BED, MAX_SPEAKERS};
use std::slice::{from_raw_parts, from_raw_parts_mut};

#[repr(C)]
pub struct EngineSpeakerGeom {
    pub x: f32,
    pub y: f32,
    pub width: f32,
    pub has_bass: bool,
}

/// Borrow `len` items; None for a null pointer, or zero length. The caller must guarantee the pointer covers `len` items.
unsafe fn input<'a, T>(p: *const T, len: usize) -> Option<&'a [T]> {
    (!p.is_null() && len > 0).then(|| from_raw_parts(p, len))
}
unsafe fn output<'a, T>(p: *mut T, len: usize) -> Option<&'a mut [T]> {
    (!p.is_null() && len > 0).then(|| from_raw_parts_mut(p, len))
}

/// Run `f` on the engine unless the pointer is null.
unsafe fn with<R>(e: *const Engine, f: impl FnOnce(&Engine) -> R) -> Option<R> {
    e.as_ref().map(f)
}

#[no_mangle]
pub extern "C" fn engine_new(capture_rate: f64) -> *mut Engine {
    // Same range Engine::new asserts; a panic here would abort the process.
    if !(1000.0..=1e6).contains(&capture_rate) {
        return std::ptr::null_mut();
    }
    Box::into_raw(Box::new(Engine::new(capture_rate)))
}

#[no_mangle]
pub unsafe extern "C" fn engine_free(e: *mut Engine) {
    if !e.is_null() {
        drop(Box::from_raw(e));
    }
}

#[no_mangle]
pub unsafe extern "C" fn engine_add_speaker(e: *const Engine, device_rate: f64) -> i32 {
    with(e, |e| e.add_speaker(device_rate)).flatten().map_or(-1, |id| id as i32)
}

#[no_mangle]
pub unsafe extern "C" fn engine_remove_speaker(e: *const Engine, id: u32) {
    with(e, |e| e.remove_speaker(id));
}

#[no_mangle]
pub unsafe extern "C" fn engine_set_matrix(e: *const Engine, id: u32, m: *const f32) {
    if let Some(m) = input(m, 2 * BED) {
        let mut mat: Matrix = [[0.0; BED]; 2];
        mat[0].copy_from_slice(&m[..BED]);
        mat[1].copy_from_slice(&m[BED..]);
        with(e, |e| e.set_matrix(id, &mat));
    }
}

#[no_mangle]
pub unsafe extern "C" fn engine_set_delay_ms(e: *const Engine, id: u32, added_ms: f32) {
    with(e, |e| e.set_delay_ms(id, added_ms));
}

#[no_mangle]
pub unsafe extern "C" fn engine_set_master(e: *const Engine, gain: f32) {
    with(e, |e| e.set_master(gain));
}

#[no_mangle]
pub unsafe extern "C" fn engine_set_surround_level(e: *const Engine, level: f32) {
    with(e, |e| e.set_surround_level(level));
}

#[no_mangle]
pub unsafe extern "C" fn engine_set_upmix_mode(e: *const Engine, mode: u32) {
    let mode = match mode {
        0 => UpmixMode::Off,
        1 => UpmixMode::Ambience,
        2 => UpmixMode::Spatial,
        _ => return,
    };
    with(e, |e| e.set_upmix_mode(mode));
}

#[no_mangle]
pub unsafe extern "C" fn engine_set_night(e: *const Engine, amount: f32) {
    with(e, |e| e.set_night(amount));
}

#[no_mangle]
pub unsafe extern "C" fn engine_set_dialogue(e: *const Engine, amount: f32) {
    with(e, |e| e.set_dialogue(amount));
}

#[no_mangle]
pub unsafe extern "C" fn engine_underruns(e: *const Engine, id: u32) -> u64 {
    with(e, |e| e.underruns(id)).unwrap_or(0)
}

#[no_mangle]
pub extern "C" fn engine_base_ms() -> f64 {
    BASE_MS
}

#[no_mangle]
pub unsafe extern "C" fn engine_push_stereo(e: *const Engine, stereo: *const f32, frames: usize, host_ns: u64) {
    if let Some(s) = input(stereo, frames.saturating_mul(2)) {
        with(e, |e| e.push_stereo(s, host_ns));
    }
}

#[no_mangle]
pub unsafe extern "C" fn engine_push_bed(e: *const Engine, bed: *const f32, frames: usize, host_ns: u64) {
    if let Some(s) = input(bed, frames.saturating_mul(BED)) {
        with(e, |e| e.push_bed(s, host_ns));
    }
}

#[no_mangle]
pub unsafe extern "C" fn engine_push_solo(e: *const Engine, id: u32, stereo: *const f32, frames: usize, host_ns: u64) {
    if let Some(s) = input(stereo, frames.saturating_mul(2)) {
        with(e, |e| e.push_solo(id, s, host_ns));
    }
}

#[no_mangle]
pub unsafe extern "C" fn engine_render(e: *const Engine, id: u32, out_stereo: *mut f32, frames: usize, host_ns: u64) {
    if let Some(o) = output(out_stereo, frames.saturating_mul(2)) {
        with(e, |e| e.render(id, o, host_ns));
    }
}

#[no_mangle]
pub unsafe extern "C" fn engine_steer(
    listener_x: f32,
    listener_y: f32,
    speakers: *const EngineSpeakerGeom,
    count: usize,
    out_matrices: *mut f32,
    out_distance_gains: *mut f32,
) -> bool {
    let Some(sp) = input(speakers, count) else { return false };
    let geoms: Vec<SpeakerGeom> = sp
        .iter()
        .map(|g| SpeakerGeom { pos: Pos { x: g.x, y: g.y }, width: g.width, has_bass: g.has_bass })
        .collect();
    let me = Pos { x: listener_x, y: listener_y };
    if let Some(o) = output(out_matrices, count.saturating_mul(2 * BED)) {
        for (chunk, m) in o.chunks_exact_mut(2 * BED).zip(steer::steer(me, &geoms)) {
            chunk[..BED].copy_from_slice(&m[0]);
            chunk[BED..].copy_from_slice(&m[1]);
        }
    }
    if let Some(o) = output(out_distance_gains, count) {
        for (d, g) in o.iter_mut().zip(steer::distance_gains(me, &geoms)) {
            *d = g;
        }
    }
    steer::has_rear(me, &geoms)
}

#[no_mangle]
pub unsafe extern "C" fn engine_sweep(sample_rate: f32, out: *mut f32, capacity: usize) -> usize {
    // A huge or non-finite rate would make sweep() allocate without bound.
    if !(8000.0..=384000.0).contains(&sample_rate) {
        return 0;
    }
    let s = calib::sweep(sample_rate);
    if let Some(o) = output(out, capacity).filter(|o| o.len() >= s.len()) {
        o[..s.len()].copy_from_slice(&s);
    }
    s.len()
}

#[no_mangle]
pub unsafe extern "C" fn engine_measure(
    recording: *const f32,
    n: usize,
    sweep: *const f32,
    m: usize,
    out_delay_samples: *mut f32,
    out_level_db: *mut f32,
) -> bool {
    let (Some(r), Some(s)) = (input(recording, n), input(sweep, m)) else { return false };
    let Some(x) = calib::measure(r, s) else { return false };
    if !out_delay_samples.is_null() {
        *out_delay_samples = x.delay_samples;
    }
    if !out_level_db.is_null() {
        *out_level_db = x.level_db;
    }
    true
}

#[no_mangle]
pub unsafe extern "C" fn engine_alignment(latency_ms: *const f32, nudge_ms: *const f32, count: usize, out_added_ms: *mut f32) {
    if let (Some(l), Some(n), Some(o)) = (input(latency_ms, count), input(nudge_ms, count), output(out_added_ms, count)) {
        for (d, v) in o.iter_mut().zip(calib::alignment(l, n)) {
            *d = v;
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn engine_trims_db(level_db: *const f32, count: usize, out_trim_db: *mut f32) {
    if let (Some(l), Some(o)) = (input(level_db, count), output(out_trim_db, count)) {
        for (d, v) in o.iter_mut().zip(calib::trims_db(l)) {
            *d = v;
        }
    }
}

#[no_mangle]
pub unsafe extern "C" fn engine_set_eq(e: *const Engine, slot: u32, gains_db10: *const f32) {
    if let Some(g) = input(gains_db10, EQ_BANDS) {
        let g: [f32; EQ_BANDS] = std::array::from_fn(|b| g[b]);
        with(e, |e| e.set_eq(slot as usize, &g));
    }
}

#[no_mangle]
pub unsafe extern "C" fn engine_band_response(
    rec: *const f32,
    n: u32,
    rate: f64,
    delay_samples: f64,
    out_db10: *mut f32,
    valid10: *mut u8,
) -> u32 {
    let (Some(r), Some(db), Some(ok)) = (input(rec, n as usize), output(out_db10, EQ_BANDS), output(valid10, EQ_BANDS)) else {
        return 0;
    };
    let resp = calib::band_response(r, rate, delay_samples);
    for ((d, v), b) in db.iter_mut().zip(ok.iter_mut()).zip(resp) {
        (*d, *v) = (b.unwrap_or(0.0), b.is_some() as u8);
    }
    resp.iter().flatten().count() as u32
}

#[no_mangle]
pub unsafe extern "C" fn engine_match_gains(
    db: *const f32,
    valid: *const u8,
    speakers: u32,
    out_gains: *mut f32,
    out_level_db: *mut f32,
    out_loss_db: *mut f32,
) {
    if speakers as usize > MAX_SPEAKERS {
        return;
    }
    let n = speakers as usize * EQ_BANDS;
    if let (Some(d), Some(v), Some(o)) = (input(db, n), input(valid, n), output(out_gains, n)) {
        let resp: Vec<[Option<f32>; EQ_BANDS]> = d
            .chunks_exact(EQ_BANDS)
            .zip(v.chunks_exact(EQ_BANDS))
            .map(|(d, v)| std::array::from_fn(|b| (v[b] != 0).then_some(d[b])))
            .collect();
        let m = calib::match_gains(&resp);
        for (o, t) in o.chunks_exact_mut(EQ_BANDS).zip(&m) {
            o.copy_from_slice(&t.gains_db);
        }
        if let Some(l) = output(out_level_db, speakers as usize) {
            l.iter_mut().zip(&m).for_each(|(l, t)| *l = t.level_db);
        }
        if let Some(l) = output(out_loss_db, speakers as usize) {
            l.iter_mut().zip(&m).for_each(|(l, t)| *l = t.loss_db);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::steer::{self, Pos, SpeakerGeom};
    use std::ptr::{null, null_mut};

    #[test]
    fn round_trip_through_c_api() {
        unsafe {
        let e = engine_new(48000.0);
        assert!(!e.is_null());
        assert_eq!(engine_base_ms(), crate::BASE_MS);
        let id = engine_add_speaker(e, 48000.0);
        assert_eq!(id, 0);
        let mut m = [0f32; 12];
        m[0] = 1.0; // left driver gets L
        m[6 + 1] = 1.0; // right driver gets R
        engine_set_matrix(e, id as u32, m.as_ptr());
        engine_set_delay_ms(e, id as u32, 0.0);
        engine_set_master(e, 1.0);
        engine_set_surround_level(e, 1.0);
        let stereo: Vec<f32> = (0..2 * 4800).map(|i| if i % 2 == 0 { 0.5 } else { -0.5 }).collect();
        let mut out = vec![0f32; 2 * 480];
        let mut peak = 0f32;
        for k in 0..20u64 {
            let t = k * 10_000_000;
            engine_push_stereo(e, stereo[..960].as_ptr(), 480, t);
            engine_render(e, id as u32, out.as_mut_ptr(), 480, t);
            peak = out.iter().fold(peak, |p, v| p.max(v.abs()));
        }
        assert!(peak > 0.0, "audio should come out");
        let _ = engine_underruns(e, id as u32);
        engine_push_bed(e, vec![0.0; 6 * 480].as_ptr(), 480, 0);
        engine_push_solo(e, id as u32, stereo.as_ptr(), 480, 0);
        engine_remove_speaker(e, id as u32);
        engine_free(e);
        }
    }

    #[test]
    fn null_engine_is_ignored() {
        unsafe {
        let s = [0f32; 12];
        let mut o = [0f32; 12];
        let g = EngineSpeakerGeom { x: 0.0, y: 0.0, width: 0.1, has_bass: false };
        engine_free(null_mut());
        assert_eq!(engine_add_speaker(null_mut(), 48000.0), -1);
        engine_remove_speaker(null_mut(), 0);
        engine_set_matrix(null_mut(), 0, s.as_ptr());
        engine_set_delay_ms(null_mut(), 0, 1.0);
        engine_set_master(null_mut(), 1.0);
        engine_set_surround_level(null_mut(), 1.0);
        engine_set_night(null_mut(), 1.0);
        engine_set_dialogue(null_mut(), 1.0);
        assert_eq!(engine_underruns(null_mut(), 0), 0);
        engine_push_stereo(null_mut(), s.as_ptr(), 1, 0);
        engine_push_bed(null_mut(), s.as_ptr(), 1, 0);
        engine_push_solo(null_mut(), 0, s.as_ptr(), 1, 0);
        engine_render(null_mut(), 0, o.as_mut_ptr(), 1, 0);
        // null sample pointers on a live engine
        let e = engine_new(48000.0);
        let id = engine_add_speaker(e, 48000.0) as u32;
        engine_set_matrix(e, id, null());
        engine_push_stereo(e, null(), 4, 0);
        engine_push_bed(e, null(), 4, 0);
        engine_push_solo(e, id, null(), 4, 0);
        engine_render(e, id, null_mut(), 4, 0);
        engine_push_stereo(e, s.as_ptr(), 0, 0);
        engine_remove_speaker(e, 99);
        assert_eq!(engine_underruns(e, 99), 0);
        engine_free(e);
        // steer, calib
        engine_steer(0.0, 0.0, &g, 1, null_mut(), null_mut());
        assert!(!engine_steer(0.0, 0.0, null(), 1, o.as_mut_ptr(), null_mut()));
        assert!(!engine_steer(0.0, 0.0, &g, 0, o.as_mut_ptr(), null_mut()));
        assert!(!engine_measure(null(), 4, s.as_ptr(), 4, null_mut(), null_mut()));
        assert!(!engine_measure(s.as_ptr(), 4, null(), 4, null_mut(), null_mut()));
        engine_alignment(null(), s.as_ptr(), 2, o.as_mut_ptr());
        engine_alignment(s.as_ptr(), s.as_ptr(), 2, null_mut());
        engine_trims_db(null(), 2, o.as_mut_ptr());
        engine_trims_db(s.as_ptr(), 2, null_mut());
        assert_eq!(engine_sweep(48000.0, null_mut(), 0), crate::calib::sweep(48000.0).len());
        }
    }

    #[test]
    fn new_rejects_bad_rate() {
        for r in [0.0, -1.0, f64::NAN, f64::INFINITY, 999.0, 1e7] {
            assert!(engine_new(r).is_null(), "rate {r}");
        }
        let e = engine_new(48000.0);
        assert!(!e.is_null());
        unsafe { engine_free(e) };
    }

    #[test]
    fn sweep_rejects_bad_rate() {
        for r in [f32::NAN, f32::INFINITY, -1.0, 0.0, 1e9] {
            let mut buf = [7f32; 16];
            assert_eq!(unsafe { engine_sweep(r, buf.as_mut_ptr(), 16) }, 0, "rate {r}");
            assert!(buf.iter().all(|v| *v == 7.0));
        }
    }

    #[test]
    fn add_returns_minus_one_when_full() {
        unsafe {
        let e = engine_new(48000.0);
        for i in 0..crate::MAX_SPEAKERS {
            assert_eq!(engine_add_speaker(e, 48000.0), i as i32);
        }
        assert_eq!(engine_add_speaker(e, 48000.0), -1);
        engine_free(e);
        }
    }

    #[test]
    fn steer_matches_rust() {
        unsafe {
        let geoms = [
            EngineSpeakerGeom { x: -1.0, y: 2.0, width: 0.2, has_bass: true },
            EngineSpeakerGeom { x: 1.0, y: 2.0, width: 0.2, has_bass: false },
            EngineSpeakerGeom { x: 0.0, y: -2.0, width: 0.1, has_bass: false },
        ];
        let rust: Vec<SpeakerGeom> = geoms
            .iter()
            .map(|g| SpeakerGeom { pos: Pos { x: g.x, y: g.y }, width: g.width, has_bass: g.has_bass })
            .collect();
        let me = Pos { x: 0.0, y: 0.0 };
        let mut mats = [0f32; 36];
        let mut dist = [0f32; 3];
        let rear = engine_steer(me.x, me.y, geoms.as_ptr(), 3, mats.as_mut_ptr(), dist.as_mut_ptr());
        assert_eq!(rear, steer::has_rear(me, &rust));
        for (i, m) in steer::steer(me, &rust).iter().enumerate() {
            assert_eq!(mats[i * 12..i * 12 + 6], m[0]);
            assert_eq!(mats[i * 12 + 6..i * 12 + 12], m[1]);
        }
        assert_eq!(dist.to_vec(), steer::distance_gains(me, &rust));
        }
    }

    #[test]
    fn calib_wrappers_match_rust() {
        unsafe {
        let n = engine_sweep(48000.0, null_mut(), 0);
        let mut sw = vec![0f32; n];
        assert_eq!(engine_sweep(48000.0, sw.as_mut_ptr(), n - 1), n);
        assert!(sw.iter().all(|v| *v == 0.0), "too small: nothing written");
        engine_sweep(48000.0, sw.as_mut_ptr(), n);
        assert_eq!(sw, crate::calib::sweep(48000.0));
        let mut rec = vec![0f32; 100];
        rec.extend(sw.iter().map(|v| v * 0.5));
        rec.extend(vec![0f32; 1000]);
        let (mut d, mut l) = (0f32, 0f32);
        assert!(engine_measure(rec.as_ptr(), rec.len(), sw.as_ptr(), n, &mut d, &mut l));
        let want = crate::calib::measure(&rec, &sw).unwrap();
        assert_eq!((d, l), (want.delay_samples, want.level_db));
        assert!(!engine_measure(rec.as_ptr(), 3, sw.as_ptr(), n, null_mut(), null_mut()));
        let mut out = [0f32; 2];
        engine_alignment([10.0, 30.0].as_ptr(), [0.0, 0.0].as_ptr(), 2, out.as_mut_ptr());
        assert_eq!(out.to_vec(), crate::calib::alignment(&[10.0, 30.0], &[0.0, 0.0]));
        engine_trims_db([-10.0, -20.0].as_ptr(), 2, out.as_mut_ptr());
        assert_eq!(out.to_vec(), crate::calib::trims_db(&[-10.0, -20.0]));
        }
    }

    #[test]
    fn upmix_mode_through_c_api() {
        unsafe {
        assert!(include_str!("../include/engine.h").contains("engine_set_upmix_mode"));
        engine_set_upmix_mode(null_mut(), 2);
        let e = engine_new(48000.0);
        let id = engine_add_speaker(e, 48000.0) as u32;
        let mut m = [0f32; 12];
        m[2] = 1.0; // left driver: C only
        m[6 + 4] = 1.0; // right driver: Ls + Rs only
        m[6 + 5] = 1.0;
        engine_set_matrix(e, id, m.as_ptr());
        // L = 1 kHz + 3 kHz, R = 1 kHz: a mono part (Spatial: C) and a left-only part (Ambience: Ls, Rs).
        // 480 frames hold whole periods of both, so every block is the same.
        let w = |f: f64, n: usize| 0.3 * (std::f64::consts::TAU * f * n as f64 / 48000.0).sin();
        let st: Vec<f32> = (0..480).flat_map(|n| [(w(1000.0, n) + w(3000.0, n)) as f32, w(1000.0, n) as f32]).collect();
        let mut k = 0u64;
        let mut out = vec![0f32; 960];
        // One second of push and render; per driver, the peak of its last 0.3 s.
        let mut play = |e: *mut Engine| {
            let mut p = [0f32; 2];
            for j in 0..100 {
                let t = k * 10_000_000;
                engine_push_stereo(e, st.as_ptr(), 480, t);
                engine_render(e, id, out.as_mut_ptr(), 480, t);
                if j >= 70 {
                    for f in out.chunks(2) {
                        p = [p[0].max(f[0].abs()), p[1].max(f[1].abs())];
                    }
                }
                k += 1;
            }
            p
        };
        let spatial = |[c, rear]: [f32; 2]| c > 0.3 && rear < 0.05;
        let ambience = |[c, rear]: [f32; 2]| c < 0.01 && rear > 0.1;
        let off = |[c, rear]: [f32; 2]| c < 0.01 && rear < 0.01;
        engine_set_upmix_mode(e, 2);
        engine_set_upmix_mode(e, 3); // ignored
        let p = play(e);
        assert!(spatial(p), "spatial {p:?}");
        engine_set_upmix_mode(e, 1);
        let p = play(e);
        assert!(ambience(p), "ambience {p:?}");
        engine_set_upmix_mode(e, 0);
        let p = play(e);
        assert!(off(p), "off {p:?}");
        engine_set_upmix_mode(e, u32::MAX); // ignored
        let p = play(e);
        assert!(off(p), "still off {p:?}");
        engine_set_upmix_mode(e, 2);
        let p = play(e);
        assert!(spatial(p), "spatial again {p:?}");
        engine_free(e);
        }
    }

    #[test]
    fn set_eq_through_c_api() {
        unsafe {
        engine_set_eq(null_mut(), 0, [-12.0f32; EQ_BANDS].as_ptr());
        let e = engine_new(48000.0);
        let id = engine_add_speaker(e, 48000.0) as u32;
        let mut m = [0f32; 12];
        m[0] = 1.0;
        m[6 + 1] = 1.0;
        engine_set_matrix(e, id, m.as_ptr());
        let st: Vec<f32> = (0..480).flat_map(|n| [(0.5 * (std::f64::consts::TAU * 1000.0 * n as f64 / 48000.0).sin()) as f32; 2]).collect();
        let mut out = vec![0f32; 960];
        let mut k = 0u64;
        // Half a second of push and render; the peak of its last 0.2 s.
        let mut play = || {
            let mut p = 0f32;
            for j in 0..50 {
                engine_push_stereo(e, st.as_ptr(), 480, k * 10_000_000);
                engine_render(e, id, out.as_mut_ptr(), 480, k * 10_000_000);
                if j >= 30 {
                    p = out.iter().fold(p, |p, v| p.max(v.abs()));
                }
                k += 1;
            }
            p
        };
        let flat = play();
        let mut g = [0f32; EQ_BANDS];
        g[5] = -12.0;
        engine_set_eq(e, id, g.as_ptr());
        let cut = play();
        engine_set_eq(e, id, null()); // ignored
        engine_set_eq(e, 99, [0f32; EQ_BANDS].as_ptr()); // ignored
        engine_set_eq(e, u32::MAX, [0f32; EQ_BANDS].as_ptr()); // ignored
        let still = play();
        eprintln!("eq via C: flat {flat}, -12 dB at 1 kHz {cut}, still {still}");
        assert!((flat - 0.5).abs() < 0.005, "flat {flat}");
        assert!((20.0 * (cut / flat).log10() + 12.0).abs() < 0.5, "cut {cut}");
        assert_eq!(cut, still);
        engine_free(e);
        }
    }

    /// A bed with a 1 kHz tone at `a` on L and C, pushed and rendered for half a second through a speaker
    /// whose left driver hears C and right driver hears L; the peak of each over the last 0.2 s.
    unsafe fn play_bed(e: *mut Engine, id: u32, a: f64, k: &mut u64) -> [f32; 2] {
        let bed: Vec<f32> = (0..480)
            .flat_map(|n| {
                let v = (a * (std::f64::consts::TAU * 1000.0 * n as f64 / 48000.0).sin()) as f32;
                [v, 0.0, v, 0.0, 0.0, 0.0]
            })
            .collect();
        let mut out = vec![0f32; 960];
        let mut p = [0f32; 2];
        for j in 0..50 {
            engine_push_bed(e, bed.as_ptr(), 480, *k * 10_000_000);
            engine_render(e, id, out.as_mut_ptr(), 480, *k * 10_000_000);
            if j >= 30 {
                for f in out.chunks(2) {
                    p = [p[0].max(f[0].abs()), p[1].max(f[1].abs())];
                }
            }
            *k += 1;
        }
        p
    }

    unsafe fn bed_speaker() -> (*mut Engine, u32) {
        let e = engine_new(48000.0);
        let id = engine_add_speaker(e, 48000.0) as u32;
        let mut m = [0f32; 12];
        m[2] = 1.0; // left driver: C
        m[6] = 1.0; // right driver: L
        engine_set_matrix(e, id, m.as_ptr());
        (e, id)
    }

    #[test]
    fn set_dialogue_through_c_api() {
        unsafe {
        let (e, id) = bed_speaker();
        let mut k = 0;
        let db = |p: [f32; 2], q: [f32; 2]| [0, 1].map(|c| 20.0 * (p[c] / q[c]).log10());
        let flat = play_bed(e, id, 0.3, &mut k);
        engine_set_dialogue(e, 1.0);
        let lifted = db(play_bed(e, id, 0.3, &mut k), flat);
        engine_set_dialogue(e, f32::NAN); // cleaned to 0
        let nan = db(play_bed(e, id, 0.3, &mut k), flat);
        engine_set_dialogue(e, 7.0); // clamped to 1
        let big = db(play_bed(e, id, 0.3, &mut k), flat);
        engine_set_dialogue(e, -1.0); // clamped to 0
        let neg = db(play_bed(e, id, 0.3, &mut k), flat);
        eprintln!("dialogue via C (C, L in dB): 1 {lifted:?}, NaN {nan:?}, 7 {big:?}, -1 {neg:?}");
        assert!(lifted[0].abs() < 0.01 && (lifted[1] + 6.0).abs() < 0.1, "{lifted:?}");
        assert!(nan.iter().chain(&neg).all(|d| d.abs() < 0.01), "{nan:?} {neg:?}");
        assert_eq!(big, lifted);
        engine_free(e);
        }
    }

    #[test]
    fn set_night_through_c_api() {
        unsafe {
        let (e, id) = bed_speaker();
        let mut k = 0;
        let flat = play_bed(e, id, 0.5, &mut k);
        engine_set_night(e, 1.0);
        let night = play_bed(e, id, 0.5, &mut k);
        engine_set_night(e, f32::INFINITY); // not finite: cleaned to 0
        let inf = play_bed(e, id, 0.5, &mut k);
        engine_set_night(e, 3.0); // clamped to 1
        play_bed(e, id, 0.5, &mut k);
        let big = play_bed(e, id, 0.5, &mut k);
        engine_set_night(e, -2.0); // clamped to 0
        let neg = play_bed(e, id, 0.5, &mut k);
        eprintln!("night via C: flat {flat:?}, 1 {night:?}, inf {inf:?}, 3 {big:?}, -2 {neg:?}");
        let cut = 20.0 * (night[0] / flat[0]).log10();
        assert!(cut < -10.0, "night cut only {cut} dB");
        assert!((night[0] - night[1]).abs() < 1e-6, "C and L got different gains: {night:?}");
        assert!((big[0] / night[0] - 1.0).abs() < 0.02, "{big:?} vs {night:?}");
        assert!(inf.iter().chain(&neg).zip(flat.iter().chain(&flat)).all(|(a, b)| (a / b - 1.0).abs() < 1e-4), "{inf:?} {neg:?}");
        engine_free(e);
        }
    }

    #[test]
    fn tone_wrappers_match_rust() {
        unsafe {
        let sw = crate::calib::sweep(48000.0);
        let mut rec = vec![0f32; 4800];
        rec.extend(sw.iter().map(|v| v * 0.5));
        rec.extend(vec![0f32; 4800]);
        // A faint room: band_response needs some noise before the sweep.
        rec.iter_mut().enumerate().for_each(|(i, v)| *v += 1e-4 * ((i * 7919 % 1000) as f32 / 500.0 - 1.0));
        let (mut db, mut ok) = ([7f32; EQ_BANDS], [7u8; EQ_BANDS]);
        let n = engine_band_response(rec.as_ptr(), rec.len() as u32, 48000.0, 4800.0, db.as_mut_ptr(), ok.as_mut_ptr());
        let want = crate::calib::band_response(&rec, 48000.0, 4800.0);
        assert_eq!(n as usize, want.iter().flatten().count());
        assert!(n > 0);
        for b in 0..EQ_BANDS {
            assert_eq!((db[b], ok[b]), (want[b].unwrap_or(0.0), want[b].is_some() as u8), "band {b}");
        }
        // Bad input: 0, and nothing written.
        let (mut db, mut ok) = ([7f32; EQ_BANDS], [7u8; EQ_BANDS]);
        assert_eq!(engine_band_response(null(), 100, 48000.0, 0.0, db.as_mut_ptr(), ok.as_mut_ptr()), 0);
        assert_eq!(engine_band_response(rec.as_ptr(), 0, 48000.0, 0.0, db.as_mut_ptr(), ok.as_mut_ptr()), 0);
        assert_eq!(engine_band_response(rec.as_ptr(), rec.len() as u32, 48000.0, 4800.0, null_mut(), ok.as_mut_ptr()), 0);
        assert_eq!(engine_band_response(rec.as_ptr(), rec.len() as u32, 48000.0, 4800.0, db.as_mut_ptr(), null_mut()), 0);
        assert!(db.iter().all(|v| *v == 7.0) && ok.iter().all(|v| *v == 7));
        assert_eq!(engine_band_response(rec.as_ptr(), rec.len() as u32, f64::NAN, 4800.0, db.as_mut_ptr(), ok.as_mut_ptr()), 0);
        assert_eq!(engine_band_response(rec.as_ptr(), rec.len() as u32, 48000.0, f64::INFINITY, db.as_mut_ptr(), ok.as_mut_ptr()), 0);
        assert!(ok.iter().all(|v| *v == 0), "rejected bands are marked invalid");

        let levels = [[1.0f32, 2.0, 3.0, 4.0, 5.0, 6.0, 7.0, 8.0, 9.0, 10.0], [-1.0, 0.0, 1.0, -2.0, 3.0, -4.0, 5.0, 0.0, 0.0, 0.0]];
        let valid = [[1u8; EQ_BANDS], [0, 0, 1, 1, 1, 1, 1, 1, 1, 0]];
        let (mut out, mut level, mut loss) = ([[7f32; EQ_BANDS]; 2], [7f32; 2], [7f32; 2]);
        let (lp, vp) = (levels.as_flattened().as_ptr(), valid.as_flattened().as_ptr());
        engine_match_gains(lp, vp, 2, out.as_flattened_mut().as_mut_ptr(), level.as_mut_ptr(), loss.as_mut_ptr());
        let resp: Vec<[Option<f32>; EQ_BANDS]> =
            (0..2).map(|s| std::array::from_fn(|b| (valid[s][b] != 0).then_some(levels[s][b]))).collect();
        let want = crate::calib::match_gains(&resp);
        for s in 0..2 {
            assert_eq!((out[s], level[s], loss[s]), (want[s].gains_db, want[s].level_db, want[s].loss_db), "speaker {s}");
        }
        let mut again = [[7f32; EQ_BANDS]; 2];
        engine_match_gains(lp, vp, 2, again.as_flattened_mut().as_mut_ptr(), null_mut(), null_mut()); // neither wanted
        assert_eq!(again, out);
        let (mut out, mut lo) = ([7f32; 9 * EQ_BANDS], [7f32; 9]);
        let (d, v) = ([0f32; 9 * EQ_BANDS], [1u8; 9 * EQ_BANDS]);
        engine_match_gains(d.as_ptr(), v.as_ptr(), 9, out.as_mut_ptr(), lo.as_mut_ptr(), lo.as_mut_ptr()); // more than 8 speakers
        engine_match_gains(d.as_ptr(), v.as_ptr(), 0, out.as_mut_ptr(), lo.as_mut_ptr(), lo.as_mut_ptr());
        engine_match_gains(null(), v.as_ptr(), 2, out.as_mut_ptr(), lo.as_mut_ptr(), lo.as_mut_ptr());
        engine_match_gains(d.as_ptr(), null(), 2, out.as_mut_ptr(), lo.as_mut_ptr(), lo.as_mut_ptr());
        engine_match_gains(d.as_ptr(), v.as_ptr(), 2, null_mut(), lo.as_mut_ptr(), lo.as_mut_ptr());
        engine_match_gains(d.as_ptr(), v.as_ptr(), u32::MAX, out.as_mut_ptr(), lo.as_mut_ptr(), lo.as_mut_ptr());
        assert!(out.iter().chain(&lo).all(|v| *v == 7.0), "nothing written");
        }
    }

    #[test]
    fn header_declares_every_exported_function() {
        let h = include_str!("../include/engine.h");
        for name in [
            "engine_new", "engine_free", "engine_add_speaker", "engine_remove_speaker",
            "engine_set_matrix", "engine_set_delay_ms", "engine_set_master",
            "engine_set_surround_level", "engine_underruns", "engine_base_ms",
            "engine_push_stereo", "engine_push_bed", "engine_push_solo", "engine_render",
            "engine_steer", "engine_sweep", "engine_measure", "engine_alignment",
            "engine_trims_db", "EngineSpeakerGeom", "engine_set_eq", "engine_band_response",
            "engine_match_gains", "engine_set_night", "engine_set_dialogue",
        ] {
            assert!(h.contains(name), "header misses {name}");
        }
    }
}

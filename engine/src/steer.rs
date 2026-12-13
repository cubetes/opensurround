//! Room plan to speaker matrices. Control thread only: allocation is fine here.
use crate::BED;

#[derive(Clone, Copy)]
pub struct Pos {
    pub x: f32,
    pub y: f32,
}
#[derive(Clone, Copy)]
pub struct SpeakerGeom {
    pub pos: Pos,
    pub width: f32,
    pub has_bass: bool,
}
pub type Matrix = [[f32; BED]; 2]; // [left driver, right driver][bed channel]
pub const BED_ANGLES_DEG: [Option<f32>; BED] =
    [Some(-30.0), Some(30.0), Some(0.0), None, Some(-110.0), Some(110.0)];
pub const SNAP_DEG: f32 = 15.0;

const MIN_DIST: f32 = 0.05;
const HALF_POWER: f32 = 0.7071;

/// One place sound can come from: its angle, which speaker and that speaker's centre angle, and its gain onto
/// that speaker's drivers.
struct Point {
    angle: f32,
    centre: f32,
    spk: usize,
    drivers: [f32; 2],
}

/// Where `share` puts a channel: the points at an angle, or every point of the speakers centred at an angle.
#[derive(Clone, Copy)]
enum At {
    Angle(f32),
    Centre(f32),
}

fn angle_of(dx: f32, dy: f32) -> f32 {
    dx.atan2(dy).to_degrees()
}

fn points(listener: Pos, speakers: &[SpeakerGeom]) -> Vec<Point> {
    let mut out = Vec::new();
    for (spk, s) in speakers.iter().enumerate() {
        let (dx, dy) = (s.pos.x - listener.x, s.pos.y - listener.y);
        let dist = dx.hypot(dy);
        if s.width == 0.0 || dist < MIN_DIST {
            let angle = if dist < MIN_DIST { 0.0 } else { angle_of(dx, dy) };
            out.push(Point { angle, centre: angle, spk, drivers: [HALF_POWER; 2] });
            continue;
        }
        // Left of the listener when facing the speaker: (-dy, dx) / dist.
        let (lx, ly) = (-dy / dist * s.width / 2.0, dx / dist * s.width / 2.0);
        let centre = angle_of(dx, dy);
        out.push(Point { angle: angle_of(dx + lx, dy + ly), centre, spk, drivers: [1.0, 0.0] });
        out.push(Point { angle: angle_of(dx - lx, dy - ly), centre, spk, drivers: [0.0, 1.0] });
    }
    out
}

/// Short-way-round angular distance, 0..=180.
fn sep(a: f32, b: f32) -> f32 {
    let d = (a - b).rem_euclid(360.0);
    d.min(360.0 - d)
}

/// Amplitude per position for one channel at angle `a`. A speaker centred within the snap angle takes the
/// whole channel on both its drivers, so a narrow bar plays the centre from its middle, not from one end.
fn share(pts: &[Point], a: f32) -> [(At, f32); 2] {
    let nearest = pts
        .iter()
        .enumerate()
        .map(|(i, p)| (sep(p.centre, a), i))
        .filter(|(d, _)| *d <= SNAP_DEG)
        .min_by(|x, y| x.0.total_cmp(&y.0).then(x.1.cmp(&y.1)));
    if let Some((_, i)) = nearest {
        return [(At::Centre(pts[i].centre), 1.0), (At::Angle(0.0), 0.0)];
    }
    let cw = |p: &Point| (p.angle - a).rem_euclid(360.0);
    let ccw = |p: &Point| (a - p.angle).rem_euclid(360.0);
    let c = pts.iter().min_by(|x, y| cw(x).total_cmp(&cw(y))).unwrap();
    let k = pts.iter().min_by(|x, y| ccw(x).total_cmp(&ccw(y))).unwrap();
    if c.angle == k.angle {
        return [(At::Angle(c.angle), 1.0), (At::Angle(0.0), 0.0)];
    }
    let f = ccw(k) / (ccw(k) + cw(c));
    let (s, co) = (f * std::f32::consts::FRAC_PI_2).sin_cos();
    [(At::Angle(k.angle), co), (At::Angle(c.angle), s)]
}

pub fn steer(listener: Pos, speakers: &[SpeakerGeom]) -> Vec<Matrix> {
    let mut mats = vec![[[0.0; BED]; 2]; speakers.len()];
    let pts = points(listener, speakers);
    if pts.is_empty() {
        return mats;
    }
    for (ch, ang) in BED_ANGLES_DEG.iter().enumerate() {
        let Some(a) = *ang else { continue };
        for (at, amp) in share(&pts, a) {
            if amp == 0.0 {
                continue;
            }
            // Points at exactly the same angle (or of speakers at exactly the same centre) are one position: split its power equally.
            let on = |p: &&Point| match at {
                At::Angle(x) => p.angle == x,
                At::Centre(x) => p.centre == x,
            };
            let n = pts.iter().filter(on).count() as f32;
            for p in pts.iter().filter(on) {
                for d in 0..2 {
                    mats[p.spk][d][ch] += amp / n.sqrt() * p.drivers[d];
                }
            }
        }
    }
    let any_bass = speakers.iter().any(|s| s.has_bass);
    for (m, s) in mats.iter_mut().zip(speakers) {
        if s.has_bass || !any_bass {
            m[0][3] = 1.0;
            m[1][3] = 1.0;
        }
    }
    mats
}

pub fn has_rear(listener: Pos, speakers: &[SpeakerGeom]) -> bool {
    points(listener, speakers).iter().any(|p| p.angle.abs() > 90.0)
}

/// Loudness balance without calibration: own distance ÷ farthest distance, floored at 0.25.
/// The farthest speaker gets 1.0; nearer speakers are cut; none is boosted.
pub fn distance_gains(listener: Pos, speakers: &[SpeakerGeom]) -> Vec<f32> {
    let d: Vec<f32> = speakers
        .iter()
        .map(|s| (s.pos.x - listener.x).hypot(s.pos.y - listener.y).max(MIN_DIST))
        .collect();
    let far = d.iter().cloned().fold(MIN_DIST, f32::max);
    d.iter().map(|x| (x / far).max(0.25)).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    const L0: Pos = Pos { x: 0.0, y: 0.0 };

    fn at(deg: f32, r: f32) -> Pos {
        Pos { x: r * deg.to_radians().sin(), y: r * deg.to_radians().cos() }
    }
    fn spk(pos: Pos, width: f32) -> SpeakerGeom {
        SpeakerGeom { pos, width, has_bass: false }
    }
    fn near(a: f32, b: f32) -> bool {
        (a - b).abs() < 1e-3
    }
    /// Small deterministic generator (xorshift), fixed seed.
    struct Rng(u64);
    impl Rng {
        fn unit(&mut self) -> f32 {
            self.0 ^= self.0 << 13;
            self.0 ^= self.0 >> 7;
            self.0 ^= self.0 << 17;
            (self.0 >> 40) as f32 / (1u64 << 24) as f32
        }
    }

    #[test]
    fn five_speakers_on_the_bed_angles() {
        let s: Vec<_> = [-30.0, 30.0, 0.0, -110.0, 110.0].iter().map(|&a| spk(at(a, 2.0), 0.0)).collect();
        let m = steer(L0, &s);
        let chans = [0, 1, 2, 4, 5];
        for (i, mat) in m.iter().enumerate() {
            for ch in [0, 1, 2, 4, 5] {
                for d in 0..2 {
                    let want = if ch == chans[i] { 0.7071 } else { 0.0 };
                    assert!(near(mat[d][ch], want), "spk {i} ch {ch} d {d}: {}", mat[d][ch]);
                }
            }
        }
    }

    #[test]
    fn snaps_to_a_near_speaker() {
        let s = [spk(at(-40.0, 2.0), 0.0), spk(at(40.0, 2.0), 0.0)];
        let m = steer(L0, &s);
        assert!(near(m[0][0][0], 0.7071) && near(m[0][1][0], 0.7071));
        assert!(near(m[1][0][0], 0.0) && near(m[1][1][0], 0.0));
        assert!(near(m[1][0][1], 0.7071) && near(m[0][0][1], 0.0));
        // C shared equally: 0.5 on each of the four drivers.
        for mat in &m {
            for d in 0..2 {
                assert!(near(mat[d][2], 0.5), "{}", mat[d][2]);
            }
        }
    }

    #[test]
    fn single_speaker_gets_everything() {
        let m = steer(L0, &[spk(at(70.0, 3.0), 0.0)]);
        for ch in [0, 1, 2, 4, 5] {
            assert!(near(m[0][0][ch], 0.7071) && near(m[0][1][ch], 0.7071));
        }
    }

    #[test]
    fn wide_front_speaker_keeps_stereo() {
        let m = steer(L0, &[spk(Pos { x: 0.0, y: 2.0 }, 2.31)]);
        assert!(near(m[0][0][0], 1.0) && near(m[0][1][0], 0.0));
        assert!(near(m[0][1][1], 1.0) && near(m[0][0][1], 0.0));
    }

    #[test]
    fn bar_in_front_plays_the_centre_from_its_middle() {
        // Final review I-2: a 0.3 m bar 2 m ahead (drivers ±4.3°) used to put C on one driver, and a 5 cm nudge flipped it.
        for x in [0.0, 0.05, -0.05] {
            let m = steer(L0, &[spk(Pos { x, y: 2.0 }, 0.3), spk(at(180.0, 2.0), 0.0)]);
            assert!(near(m[0][0][2], HALF_POWER) && near(m[0][1][2], HALF_POWER), "bar at x {x}: C {} / {}", m[0][0][2], m[0][1][2]);
        }
        // A 0.8 m bar in front with front-left, front-right and a rear speaker: C on both bar drivers, L and R not on the bar.
        let m = steer(L0, &[spk(Pos { x: 0.0, y: 2.0 }, 0.8), spk(at(-30.0, 2.0), 0.0), spk(at(30.0, 2.0), 0.0), spk(at(180.0, 2.0), 0.0)]);
        assert!(near(m[0][0][2], HALF_POWER) && near(m[0][1][2], HALF_POWER), "C {} / {}", m[0][0][2], m[0][1][2]);
        assert!(near(m[0][0][0], 0.0) && near(m[0][1][1], 0.0));
        // A narrow speaker at −40° plays L on both drivers.
        let m = steer(L0, &[spk(at(-40.0, 2.0), 0.2), spk(at(40.0, 2.0), 0.2)]);
        assert!(near(m[0][0][0], HALF_POWER) && near(m[0][1][0], HALF_POWER), "L {} / {}", m[0][0][0], m[0][1][0]);
        assert!(near(m[1][0][0], 0.0) && near(m[1][1][0], 0.0));
    }

    fn random_layout(r: &mut Rng, min_r: f32) -> Vec<SpeakerGeom> {
        let n = 2 + (r.unit() * 7.0) as usize % 7;
        (0..n)
            .map(|_| {
                let (a, d) = (r.unit() * 360.0 - 180.0, min_r + r.unit() * 4.0);
                let width = if r.unit() < 0.3 { 0.0 } else { r.unit() * 2.0 };
                SpeakerGeom { pos: at(a, d), width, has_bass: r.unit() < 0.3 }
            })
            .collect()
    }

    #[test]
    fn power_is_preserved() {
        let mut r = Rng(0x9E3779B97F4A7C15);
        for _ in 0..500 {
            let s = random_layout(&mut r, 0.5);
            let m = steer(L0, &s);
            for ch in [0, 1, 2, 4, 5] {
                let p: f32 = m.iter().flat_map(|x| x.iter()).map(|d| d[ch] * d[ch]).sum();
                assert!(near(p, 1.0), "ch {ch} power {p}");
            }
        }
    }

    #[test]
    fn every_bed_channel_lands_somewhere() {
        let mut r = Rng(12345);
        for _ in 0..200 {
            let mut s = random_layout(&mut r, 0.5);
            for g in s.iter_mut() {
                g.pos.x = g.pos.x.abs() + 0.1;
            }
            let m = steer(L0, &s);
            for ch in 0..BED {
                let p: f32 = m.iter().flat_map(|x| x.iter()).map(|d| d[ch] * d[ch]).sum();
                assert!(p > 0.99, "ch {ch} power {p}");
            }
        }
    }

    #[test]
    fn speaker_on_listener_is_finite() {
        let s = [spk(L0, 0.0), spk(L0, 1.0), spk(at(30.0, 2.0), 0.5)];
        for m in steer(L0, &s) {
            assert!(m.iter().flatten().all(|g| g.is_finite()));
        }
        assert!(distance_gains(L0, &s).iter().all(|g| g.is_finite()));
        let only = [spk(L0, 1.0)];
        assert!(steer(L0, &only)[0].iter().flatten().all(|g| g.is_finite()));
        assert_eq!(distance_gains(L0, &only), vec![1.0]);
    }

    #[test]
    fn bass_goes_to_bass_speakers() {
        let mut s = [spk(at(-30.0, 2.0), 0.0), spk(at(30.0, 2.0), 0.0)];
        let m = steer(L0, &s);
        assert!(m.iter().all(|x| x[0][3] == 1.0 && x[1][3] == 1.0));
        s[1].has_bass = true;
        let m = steer(L0, &s);
        assert!(m[0][0][3] == 0.0 && m[0][1][3] == 0.0);
        assert!(m[1][0][3] == 1.0 && m[1][1][3] == 1.0);
    }

    #[test]
    fn has_rear_detects_rear() {
        let mut s = vec![spk(at(-30.0, 2.0), 0.0), spk(at(30.0, 2.0), 0.0)];
        assert!(!has_rear(L0, &s));
        s.push(spk(at(120.0, 2.0), 0.0));
        assert!(has_rear(L0, &s));
    }

    #[test]
    fn distance_gains_only_cut() {
        let s = [spk(Pos { x: 0.0, y: 1.0 }, 0.0), spk(Pos { x: 0.0, y: 2.5 }, 0.0), spk(Pos { x: 0.0, y: 5.0 }, 0.0)];
        let g = distance_gains(L0, &s);
        assert!(near(g[0], 0.25) && near(g[1], 0.5) && near(g[2], 1.0), "{g:?}");
    }
}

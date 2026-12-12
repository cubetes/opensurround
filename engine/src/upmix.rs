/// Stereo to 5.1 bed (L, R, C, LFE, Ls, Rs). Real-time safe: no allocation after `new`.
pub struct Upmix {
    line: Vec<f32>,
    pos: usize,
    d_ls: usize,
    d_rs: usize,
    a: f32,
    lp: f32,
}

impl Upmix {
    pub fn new(sample_rate: f64) -> Upmix {
        let d_ls = (0.015 * sample_rate).round() as usize;
        let d_rs = (0.022 * sample_rate).round() as usize;
        let a = 1.0 - (-2.0 * std::f64::consts::PI * 7000.0 / sample_rate).exp();
        Upmix { line: vec![0.0; d_rs + 1], pos: 0, d_ls, d_rs, a: a as f32, lp: 0.0 }
    }

    /// Forget all history, as if new. No allocation.
    pub fn reset(&mut self) {
        self.line.fill(0.0);
        (self.pos, self.lp) = (0, 0.0);
    }

    /// Frames after a reset until every output holds only new input.
    pub fn settle_frames(&self) -> usize {
        self.line.len()
    }

    pub fn process(&mut self, stereo: &[f32], surround_level: f32, bed: &mut [f32]) {
        let len = self.line.len();
        for (st, out) in stereo.chunks_exact(2).zip(bed.chunks_exact_mut(6)) {
            let s = 0.7071 * (st[0] - st[1]);
            self.lp += self.a * (s - self.lp);
            self.line[self.pos] = self.lp;
            let ls = self.line[(self.pos + len - self.d_ls) % len];
            let rs = self.line[(self.pos + len - self.d_rs) % len];
            self.pos = (self.pos + 1) % len;
            out.copy_from_slice(&[st[0], st[1], 0.0, 0.0, ls * surround_level, rs * surround_level]);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn run(u: &mut Upmix, stereo: &[f32], level: f32) -> Vec<f32> {
        let mut bed = vec![0.0; stereo.len() / 2 * 6];
        u.process(stereo, level, &mut bed);
        bed
    }

    #[test]
    fn mono_puts_nothing_in_surrounds() {
        let mut u = Upmix::new(48000.0);
        let mut st = Vec::new();
        for i in 0..4000 {
            let v = ((i as f32) * 0.05).sin() * 0.5;
            st.push(v);
            st.push(v);
        }
        let bed = run(&mut u, &st, 1.0);
        for f in bed.chunks(6) {
            assert_eq!(f[4], 0.0);
            assert_eq!(f[5], 0.0);
            assert_eq!(f[2], 0.0);
            assert_eq!(f[3], 0.0);
        }
        assert_eq!(bed[0], st[0]);
        assert_eq!(bed[6 * 100 + 1], st[2 * 100 + 1]);
    }

    #[test]
    fn surround_level_zero_is_silent_rear() {
        let mut u = Upmix::new(48000.0);
        let st: Vec<f32> = (0..4000).map(|i| if i % 2 == 0 { 0.7 } else { -0.3 }).collect();
        let bed = run(&mut u, &st, 0.0);
        assert!(bed.chunks(6).all(|f| f[4] == 0.0 && f[5] == 0.0));
    }

    #[test]
    fn hard_left_reaches_surrounds() {
        let mut u = Upmix::new(48000.0);
        let mut st = vec![0.0f32; 2 * 2000];
        st[0] = 1.0;
        let bed = run(&mut u, &st, 1.0);
        let first = |ch: usize| bed.chunks(6).position(|f| f[ch] != 0.0).unwrap();
        assert_eq!(first(4), 720);
        assert_eq!(first(5), 1056);
        assert!(bed[720 * 6 + 4] > 0.0 && bed[1056 * 6 + 5] > 0.0);
    }

    #[test]
    fn reset_forgets_everything() {
        let st: Vec<f32> = (0..6000).map(|i| ((i * 7 % 13) as f32 - 6.0) / 6.0).collect();
        let mut u = Upmix::new(48000.0);
        run(&mut u, &st[..3000], 0.8);
        u.reset();
        assert_eq!(u.settle_frames(), 1057);
        assert_eq!(run(&mut u, &st, 0.8), run(&mut Upmix::new(48000.0), &st, 0.8));
    }

    #[test]
    fn split_calls_match_one_call() {
        let st: Vec<f32> = (0..6000).map(|i| ((i * 7 % 13) as f32 - 6.0) / 6.0).collect();
        let whole = run(&mut Upmix::new(48000.0), &st, 0.8);
        let mut u = Upmix::new(48000.0);
        let mut parts = run(&mut u, &st[..1000], 0.8);
        parts.extend(run(&mut u, &st[1000..], 0.8));
        assert_eq!(whole, parts);
    }
}

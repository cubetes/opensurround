/// In-place radix-2 complex FFT. Tables are built in `new`; `forward` and `inverse` never allocate.
pub struct Fft {
    n: usize,
    // Twiddles stage by stage, contiguous: the stage of half-length h holds cos and sin(2πk/(2h)),
    // k < h, at h − 1.., so a stage's butterflies read them in order and vectorise.
    cos: Vec<f32>,
    sin: Vec<f32>,
    rev: Vec<usize>,
}

impl Fft {
    pub fn new(size: usize) -> Fft {
        assert!(size.is_power_of_two(), "fft size {size}");
        let bits = size.trailing_zeros();
        let angle = |k: usize| std::f64::consts::TAU * k as f64 / size as f64;
        // (h, k) → the full table's index k·stride, stride = size/(2h): the same values as before.
        let at = || (0..bits).flat_map(|b| (0..1usize << b).map(move |k| k * (size >> (b + 1))));
        Fft {
            n: size,
            cos: at().map(|i| angle(i).cos() as f32).collect(),
            sin: at().map(|i| angle(i).sin() as f32).collect(),
            rev: (0..size).map(|i| if bits == 0 { 0 } else { i.reverse_bits() >> (usize::BITS - bits) }).collect(),
        }
    }

    /// X(k) = Σ x(n)·e^(−2πikn/N), unscaled. Both slices must be `size` long.
    pub fn forward(&self, re: &mut [f32], im: &mut [f32]) {
        self.run(re, im, -1.0);
    }

    /// The exact inverse of `forward` (scaled by 1/N).
    pub fn inverse(&self, re: &mut [f32], im: &mut [f32]) {
        self.run(re, im, 1.0);
        let k = 1.0 / self.n as f32;
        re.iter_mut().chain(im.iter_mut()).for_each(|v| *v *= k);
    }

    fn run(&self, re: &mut [f32], im: &mut [f32], sign: f32) {
        let n = self.n;
        assert!(re.len() == n && im.len() == n, "fft buffers must be {n} long");
        for (i, &j) in self.rev.iter().enumerate() {
            if i < j {
                re.swap(i, j);
                im.swap(i, j);
            }
        }
        let mut half = 1;
        while half < n {
            let (wc, ws) = (&self.cos[half - 1..2 * half - 1], &self.sin[half - 1..2 * half - 1]);
            for (re, im) in re.chunks_exact_mut(2 * half).zip(im.chunks_exact_mut(2 * half)) {
                let ((ra, rb), (ia, ib)) = (re.split_at_mut(half), im.split_at_mut(half));
                for (((ra, rb), (ia, ib)), (wr, s)) in ra.iter_mut().zip(rb).zip(ia.iter_mut().zip(ib)).zip(wc.iter().zip(ws)) {
                    let wi = sign * s;
                    let tr = *rb * wr - *ib * wi;
                    let ti = *rb * wi + *ib * wr;
                    *rb = *ra - tr;
                    *ib = *ia - ti;
                    *ra += tr;
                    *ia += ti;
                }
            }
            half *= 2;
        }
    }
}

/// FFT of a real signal through a half-size complex FFT: about half the work of `Fft` on the same
/// length, and a silent input stays exactly silent. Spectra are bins 0..=n/2 (the rest is their
/// mirror). Never allocates after `new`.
pub struct RealFft {
    half: Fft,
    cos: Vec<f32>, // cos(2πk/n), k ≤ n/4
    sin: Vec<f32>,
}

impl RealFft {
    pub fn new(size: usize) -> RealFft {
        assert!(size >= 4 && size.is_power_of_two(), "real fft size {size}");
        let angle = |k: usize| std::f64::consts::TAU * k as f64 / size as f64;
        RealFft {
            half: Fft::new(size / 2),
            cos: (0..=size / 4).map(|k| angle(k).cos() as f32).collect(),
            sin: (0..=size / 4).map(|k| angle(k).sin() as f32).collect(),
        }
    }

    /// X(k) = Σ x(n)·e^(−2πikn/N) for k in 0..=N/2, unscaled. `x` is N long, `re` and `im` N/2 + 1.
    pub fn forward(&self, x: &[f32], re: &mut [f32], im: &mut [f32]) {
        let m = self.half.n;
        assert!(x.len() == 2 * m && re.len() == m + 1 && im.len() == m + 1, "real fft buffers");
        for (n, p) in x.chunks_exact(2).enumerate() {
            (re[n], im[n]) = (p[0], p[1]); // z = even + i·odd samples
        }
        self.half.run(&mut re[..m], &mut im[..m], -1.0);
        (re[0], im[0], re[m], im[m]) = (re[0] + im[0], 0.0, re[0] - im[0], 0.0);
        for k in 1..=m / 2 {
            // Z(k) and Z(m−k) give the even and odd halves' spectra E and O; X(k) = E + W^k·O and X(m−k) = conj(E − W^k·O).
            let (a, b, c, d) = (re[k], im[k], re[m - k], im[m - k]);
            let (er, ei, or, oi) = (0.5 * (a + c), 0.5 * (b - d), 0.5 * (b + d), 0.5 * (c - a));
            let (w, s) = (self.cos[k], self.sin[k]);
            let (tr, ti) = (w * or + s * oi, w * oi - s * or);
            (re[k], im[k], re[m - k], im[m - k]) = (er + tr, ei + ti, er - tr, ti - ei);
        }
    }

    /// The inverse of `forward` (scaled by 1/N): bins 0..=N/2 of a real signal's spectrum into `x`.
    /// `re` and `im` are used as scratch.
    pub fn inverse(&self, re: &mut [f32], im: &mut [f32], x: &mut [f32]) {
        let m = self.half.n;
        assert!(x.len() == 2 * m && re.len() == m + 1 && im.len() == m + 1, "real fft buffers");
        (re[0], im[0]) = (re[0] + re[m], re[0] - re[m]);
        for k in 1..=m / 2 {
            // 2E = X(k) + conj X(m−k), 2O = (X(k) − conj X(m−k))·W^−k; 2Z(k) = 2E + i·2O, 2Z(m−k) = conj 2E + i·conj 2O.
            let (a, b, c, d) = (re[k], im[k], re[m - k], im[m - k]);
            let (er, ei, tr, ti) = (a + c, b - d, a - c, b + d);
            let (w, s) = (self.cos[k], self.sin[k]);
            let (or, oi) = (w * tr - s * ti, w * ti + s * tr);
            (re[k], im[k], re[m - k], im[m - k]) = (er - oi, ei + or, er + oi, or - ei);
        }
        self.half.run(&mut re[..m], &mut im[..m], 1.0);
        let k = 0.5 / m as f32; // 1/N: 1/m for the half-size inverse, 1/2 for the doubled 2Z
        for (n, p) in x.chunks_exact_mut(2).enumerate() {
            (p[0], p[1]) = (re[n] * k, im[n] * k);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fft_round_trip() {
        let f = Fft::new(1024);
        let mut x = 0x9E37_79B9_7F4A_7C15u64;
        let mut rnd = || {
            x ^= x << 13;
            x ^= x >> 7;
            x ^= x << 17;
            (x >> 40) as f32 / (1u64 << 23) as f32 - 1.0
        };
        let (re0, im0): (Vec<f32>, Vec<f32>) = (0..1024).map(|_| (rnd(), rnd())).unzip();
        let (mut re, mut im) = (re0.clone(), im0.clone());
        f.forward(&mut re, &mut im);
        assert!(re.iter().zip(&re0).any(|(a, b)| (a - b).abs() > 0.1), "forward changed nothing");
        f.inverse(&mut re, &mut im);
        let err = re.iter().zip(&re0).chain(im.iter().zip(&im0)).map(|(a, b)| (a - b).abs()).fold(0.0, f32::max);
        assert!(err <= 1e-4, "round trip error {err}");
    }

    #[test]
    fn fft_finds_a_sine_bin() {
        let (n, bin) = (1024, 37);
        let f = Fft::new(n);
        let mut re: Vec<f32> = (0..n).map(|i| (std::f64::consts::TAU * (bin * i) as f64 / n as f64).sin() as f32).collect();
        let mut im = vec![0.0; n];
        f.forward(&mut re, &mut im);
        let mag: Vec<f32> = re.iter().zip(&im).map(|(r, i)| r.hypot(*i)).collect();
        for (k, m) in mag.iter().enumerate() {
            if k == bin || k == n - bin {
                assert!((m - n as f32 / 2.0).abs() < 1e-2, "bin {k}: {m}");
                // sin → −i·N/2 at +bin, +i·N/2 at −bin
                assert!((im[k] - if k == bin { -512.0 } else { 512.0 }).abs() < 1e-2, "bin {k} phase");
            } else {
                assert!(*m < 1e-2, "bin {k}: {m}");
            }
        }
    }

    #[test]
    fn real_fft_matches_complex() {
        let n = 1024;
        let (f, r) = (Fft::new(n), RealFft::new(n));
        let mut s = 0x2545_F491_4F6C_DD1Du64;
        let x: Vec<f32> = (0..n)
            .map(|_| {
                s ^= s << 13;
                s ^= s >> 7;
                s ^= s << 17;
                (s >> 40) as f32 / (1u64 << 23) as f32 - 1.0
            })
            .collect();
        let (mut cr, mut ci) = (x.clone(), vec![0.0; n]);
        f.forward(&mut cr, &mut ci);
        let (mut re, mut im) = (vec![0.0; n / 2 + 1], vec![0.0; n / 2 + 1]);
        r.forward(&x, &mut re, &mut im);
        let err = (0..=n / 2).map(|k| (re[k] - cr[k]).abs().max((im[k] - ci[k]).abs())).fold(0.0, f32::max);
        assert!(err <= 1e-3, "forward differs by {err}"); // bins reach ~30 here
        let mut y = vec![0.0; n];
        r.inverse(&mut re, &mut im, &mut y);
        let err = y.iter().zip(&x).map(|(a, b)| (a - b).abs()).fold(0.0, f32::max);
        assert!(err <= 1e-5, "round trip error {err}");
        // Silence stays exactly silent.
        r.forward(&[0.0; 1024], &mut re, &mut im);
        r.inverse(&mut re, &mut im, &mut y);
        assert!(re.iter().chain(&im).chain(&y).all(|v| *v == 0.0));
    }
}

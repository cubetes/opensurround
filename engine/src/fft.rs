/// In-place radix-2 complex FFT. Tables are built in `new`; `forward` and `inverse` never allocate.
pub struct Fft {
    n: usize,
    cos: Vec<f32>, // cos(2πk/n), k < n/2
    sin: Vec<f32>, // sin(2πk/n)
    rev: Vec<usize>,
}

impl Fft {
    pub fn new(size: usize) -> Fft {
        assert!(size.is_power_of_two(), "fft size {size}");
        let bits = size.trailing_zeros();
        let angle = |k: usize| std::f64::consts::TAU * k as f64 / size as f64;
        Fft {
            n: size,
            cos: (0..size / 2).map(|k| angle(k).cos() as f32).collect(),
            sin: (0..size / 2).map(|k| angle(k).sin() as f32).collect(),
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
        let mut len = 2;
        while len <= n {
            let (half, stride) = (len / 2, n / len);
            for start in (0..n).step_by(len) {
                for k in 0..half {
                    let (wr, wi) = (self.cos[k * stride], sign * self.sin[k * stride]);
                    let (a, b) = (start + k, start + k + half);
                    let tr = re[b] * wr - im[b] * wi;
                    let ti = re[b] * wi + im[b] * wr;
                    re[b] = re[a] - tr;
                    im[b] = im[a] - ti;
                    re[a] += tr;
                    im[a] += ti;
                }
            }
            len *= 2;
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
}

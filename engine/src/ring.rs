use std::sync::atomic::{AtomicU32, AtomicU64, Ordering};

/// Stereo ring with absolute frame indexing. One writer thread, one reader thread.
/// Samples are f32 bits in atomics, so a read racing a write is a torn frame, never UB.
pub struct Ring {
    data: Box<[AtomicU32]>, // 2 slots per frame
    mask: u64,
    written: AtomicU64,
}

impl Ring {
    pub fn new(capacity_frames: usize) -> Ring {
        let cap = capacity_frames.max(1).next_power_of_two();
        Ring {
            data: (0..cap * 2).map(|_| AtomicU32::new(0)).collect(),
            mask: cap as u64 - 1,
            written: AtomicU64::new(0),
        }
    }

    pub fn push(&self, stereo: &[f32]) {
        let start = self.written.load(Ordering::Relaxed); // single writer
        let frames = stereo.len() / 2;
        for (i, f) in stereo.chunks_exact(2).enumerate() {
            let slot = (((start + i as u64) & self.mask) * 2) as usize;
            self.data[slot].store(f[0].to_bits(), Ordering::Relaxed);
            self.data[slot + 1].store(f[1].to_bits(), Ordering::Relaxed);
        }
        self.written.store(start + frames as u64, Ordering::Release);
    }

    pub fn written(&self) -> u64 {
        self.written.load(Ordering::Acquire)
    }

    pub fn oldest(&self) -> u64 {
        self.written().saturating_sub(self.mask + 1)
    }

    pub fn get(&self, index: u64) -> [f32; 2] {
        let w = self.written();
        if index >= w || index < w.saturating_sub(self.mask + 1) {
            return [0.0, 0.0];
        }
        let slot = ((index & self.mask) * 2) as usize;
        [
            f32::from_bits(self.data[slot].load(Ordering::Relaxed)),
            f32::from_bits(self.data[slot + 1].load(Ordering::Relaxed)),
        ]
    }
}

// Auto-derived: AtomicU32/AtomicU64 are Sync. Kept explicit to match the interface.
unsafe impl Sync for Ring {}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Arc;

    #[test]
    fn get_returns_what_was_pushed() {
        let r = Ring::new(8);
        r.push(&[1.0, 2.0, 3.0, 4.0]);
        assert_eq!(r.written(), 2);
        assert_eq!(r.get(0), [1.0, 2.0]);
        assert_eq!(r.get(1), [3.0, 4.0]);
    }

    #[test]
    fn wraps_and_overwrites_oldest() {
        let r = Ring::new(4);
        let v: Vec<f32> = (0..6).flat_map(|i| [i as f32, -(i as f32)]).collect();
        r.push(&v);
        assert_eq!(r.written(), 6);
        assert_eq!(r.oldest(), 2);
        assert_eq!(r.get(1), [0.0, 0.0]);
        assert_eq!(r.get(5), [5.0, -5.0]);
    }

    #[test]
    fn unwritten_is_zero() {
        let r = Ring::new(4);
        r.push(&[1.0, 1.0]);
        assert_eq!(r.get(1), [0.0, 0.0]);
        assert_eq!(r.get(1_000_000), [0.0, 0.0]);
        assert_eq!(r.oldest(), 0);
    }

    #[test]
    fn two_threads_keep_order() {
        const N: u64 = 1_000_000;
        const CAP: u64 = 1 << 16;
        let r = Arc::new(Ring::new(CAP as usize));
        let checked = Arc::new(AtomicU64::new(0)); // frames the reader has verified
        let (w, seen) = (Arc::clone(&r), Arc::clone(&checked));
        let writer = std::thread::spawn(move || {
            let mut i = 0u64;
            while i < N {
                // At most half a ring ahead of the reader, so nothing it has yet to check is overwritten
                // however the threads are scheduled.
                while i + 64 > seen.load(Ordering::Acquire) + CAP / 2 {
                    std::thread::yield_now();
                }
                let chunk: Vec<f32> = (i..i + 64).flat_map(|k| [k as f32, k as f32]).collect();
                w.push(&chunk);
                i += 64;
            }
        });
        let mut pos = 0u64;
        while pos < N {
            let w = r.written();
            if pos == w {
                std::thread::yield_now();
            }
            while pos < w {
                // 2^20 < 2^24, so f32 holds every index exactly
                assert_eq!(r.get(pos), [pos as f32, pos as f32]);
                pos += 1;
            }
            checked.store(pos, Ordering::Release);
        }
        writer.join().unwrap();
    }
}

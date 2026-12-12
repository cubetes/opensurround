#[cfg(test)]
mod bench;
pub mod calib;
pub mod dynamics;
pub mod engine;
pub mod eq;
pub mod ffi;
pub mod fft;
pub mod resample;
pub mod ring;
pub mod steer;
pub mod tracker;
pub mod upmix;
pub mod upmix3d;

pub const BED: usize = 6;
pub const MAX_SPEAKERS: usize = 8;
pub const BASE_MS: f64 = 60.0;

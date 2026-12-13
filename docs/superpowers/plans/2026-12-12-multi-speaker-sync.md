# Multi-speaker surround sync — Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development to implement this plan task-by-task (the owner chose agentic building). Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A macOS menu bar app that plays the Mac's sound through several mixed-type speakers at once, time-aligned, mixed as 5.1 surround from a 2D room plan.

**Architecture:** A Rust static library (`engine`) owns everything that runs inside audio callbacks: a 5.1 bed, stereo upmix, and per speaker a stereo ring buffer, resampler and clock tracker, plus the calibration and steering maths. A Swift app owns everything Apple: process tap, device IO callbacks, microphone, permissions, SwiftUI. They meet at a C header. **Time is controlled by host timestamps, not buffer fill:** every captured block and every rendered block carries its Core Audio host time, and each speaker plays "the sound captured at (output time − its delay)".

**Tech Stack:** Rust 1.99 (std only), Swift 6 / SwiftUI, Core Audio HAL (process taps, IOProcs for output and microphone), XcodeGen.

**Spec:** `docs/superpowers/specs/2026-12-12-multi-speaker-sync-design.md` (its "Changes after red-team" section overrides earlier text where they differ).

## Global Constraints

- macOS 15.0+ deployment target (raised from 14.2 on 2026-12-12 so the room window can stay closed at launch; the owner's Mac runs macOS 27). Built from Xcode tooling, signed with the owner's installed Apple Development identity (team id in the git-ignored app/Local.xcconfig).
- No driver, kernel or audio extension. Never change the Mac's default output device.
- Audio callbacks, Rust or Swift: no allocation, no locks, no logging, no Objective-C messaging, no actor-isolated or class-dispatched Swift. Swift callbacks are `@convention(c)` free functions taking a context pointer; plain pointer loops over sample buffers are allowed.
- Engine has zero third-party crates. App has zero Swift package dependencies.
- Samples are `f32`, interleaved at the C boundary. Bed order is fixed: `L, R, C, LFE, Ls, Rs` (index 0–5).
- All times crossing the C boundary are host time in nanoseconds (`u64`), converted from mach ticks in Swift.
- At most 8 speakers at once.
- Rust tests: `cargo test --release --manifest-path engine/Cargo.toml`. Swift: `cd app && xcodegen && xcodebuild test -scheme Surround -destination 'platform=macOS'`. Both green before each commit.
- No gain anywhere may exceed 1.0 except the final soft clip's input. Loudness is balanced by cutting, never boosting.
- A deliberate shortcut gets `// lean: <limit>; <when to upgrade>`.
- Commit messages end with `Co-Authored-By: Claude Fable 5.2 <noreply@anthropic.com>`.
- A step marked 👂 needs the owner at the Mac with the speakers on. Agents never mark it passed themselves.

## Agentic build

How AI agents build this, and where a person is needed.

**Roles.** The coordinator is the main session on the top model. It does not write product code. For each task it dispatches one implementer agent, then one fresh reviewer agent, reads the reviewer's verdict, and decides: next task, send back, or stop.

| Task | Implementer | Reviewer | Why |
|---|---|---|---|
| 0 probes | sonnet | — (coordinator reads results) | short throwaway scripts |
| 1 ring, 3 steering, 4 upmix + calibration maths, 6 C interface | sonnet | sonnet | well-specified, test-driven |
| 2 resampler + tracker, 5 engine | opus | opus | concurrency and control loops; subtle |
| 7 app shell | sonnet | sonnet | standard SwiftUI and build setup |
| 8 tap + output, 10 calibration | opus | opus | Core Audio, Swift 6 threading |
| 9, 11, 12 | sonnet | sonnet | glue and UI on proven parts |
| 11b 3D upmix | opus | opus | signal processing with subtle audible failure modes |
| 13 file player | opus | opus | AVFoundation reader, host-time video sync, feeder threading |
| 14 per-app capture | sonnet | sonnet | small change on a proven path |
| 15 tone matching | opus | opus | filter design and measurement maths |
| 16 scenes | opus (engine) / sonnet (app) | opus | dynamics processing is easy to get audibly wrong |
| 17 interface | opus design, sonnet build | opus visual review from snapshots | quality bar set by the owner |
| 18 performance | opus | opus | optimising realtime code without changing its output |

**What each agent receives:** this header through "File Structure", its own task, and the spec path. Nothing else. It works only in the files its task lists.

**Rules for implementers.**
- Tests first, as written. Never weaken, skip or delete a test to get green. If a test looks wrong or cannot pass, stop and report why; the coordinator decides.
- Two failed attempts at the same problem → stop and report. The coordinator retries once on the next model tier up, then stops and tells the owner.
- Finish with: files changed, test command output (last lines), anything not done.

**Rules for reviewers.** Run the tests yourself; do not trust the implementer's report. Check the task's Interfaces block against the code character by character (names, types, order). Check the Global Constraints inside every audio callback. Verdict: PASS, or a list of concrete defects.

**Gates, in order, per task:** tests green → reviewer PASS → 👂 owner check where the task has one → commit.

**One agent at a time.** The Mac has 8 GB of memory and the tasks build on each other's interfaces. No parallel builds.

**Agent-run hardware checks.** From Task 10 the app has a self-test mode (`Surround --selftest`) that plays clicks through every enabled speaker, records them with the built-in microphone, and prints per-speaker arrival spread and underruns as JSON. Agents run it whenever the speakers are on. The owner's ears are needed only for "does it sound right", grouped into four sittings: after Task 0, after Task 9, after Task 11, and at the end.

## Review Focus

1. A speaker disconnects mid-playback or mid-calibration → the others keep playing; calibration stops with a message. (Task 5 `render_inactive_slot_is_silence`, `slot_reuse_starts_clean`; Task 12 👂.)
2. Capture stops delivering, then resumes → fade out before the data runs out, silence, clean fade in. (Task 5 `starvation_fades_without_click`.)
3. Calibration in a noisy or silent room, or the speaker is off → rejected, old value kept. (Task 4 `noise_only_is_rejected`, `silence_is_rejected`.)
4. Speaker dragged onto the listener, or all speakers on one side → finite gains, nothing silent. (Task 3 `speaker_on_listener_is_finite`, `every_bed_channel_lands_somewhere`.)
5. Loud material through several folded channels → no hard clipping. (Task 5 `full_scale_fold_down_never_exceeds_one`.)
6. Audio-capture permission denied: macOS gives no error, only silence → after 5 s of all-zero input while music should be playing, show a hint with a Settings button. (Task 8 👂.)

## File Structure

```
probes/                  throwaway scripts from Task 0 (kept for reference, not shipped)
engine/
  Cargo.toml             crate "engine", crate-type ["staticlib","rlib"]
  include/engine.h       hand-written C header
  src/lib.rs             module list; BED = 6, MAX_SPEAKERS = 8, BASE_MS = 60.0
  src/ring.rs            lock-free stereo ring, absolute frame indexing
  src/resample.rs        fractional-rate stereo reader
  src/tracker.rs         clock tracker (timestamp error → rate multiplier)
  src/steer.rs           room plan → 2×6 matrix per speaker; loudness
  src/upmix.rs           stereo → 5.1 bed
  src/calib.rs           sweep, delay + loudness measurement, alignment
  src/engine.rs          Engine: slots, push, render, fades
  src/ffi.rs             extern "C" wrappers
app/
  project.yml
  Sources/SurroundApp.swift, AppModel.swift, AudioDevices.swift, SystemTap.swift,
          SpeakerOutput.swift, MicInput.swift, Calibrator.swift, SelfTest.swift,
          Settings.swift, RoomPlanView.swift, SpeakerListView.swift
  Tests/SettingsTests.swift
```

---

### Task 0: Prove the risky assumptions first

No product code. Results decide whether and how the rest is built. Write findings to `probes/RESULTS.md`.

- [ ] **Step 1:** `git init`; `.gitignore` (`target/`, `app/*.xcodeproj`, `DerivedData/`, `.DS_Store`); commit the docs.
- [ ] **Step 2: Tap probe.** `probes/tap.swift`, run with `swift probes/tap.swift`: translate own PID to a process object (`kAudioHardwarePropertyTranslatePIDToProcessObject`), create a private stereo global tap excluding it with mute behaviour `.mutedWhenTapped`, read it through a private aggregate containing only the tap, print for 10 s: sample rate, channel count, interleaved or not, frames per callback, host time per callback, and peak level. If a tap-only aggregate will not start, retry with the default output device as main sub-device and record which worked. Record: is the original muted while tapped; does it return on exit and on `kill -9`; with nothing playing, do callbacks continue with zeros or stop; do the system volume keys change the tapped level.
- [ ] **Step 3: 👂 Owner sitting 1** (about 20 minutes, speakers on):
  1. In Audio MIDI Setup make a Multi-Output Device with the Onyx and the Creative bar; play music 10 minutes. Stutter or dropouts? This is the two-Bluetooth question, answered with no code.
  2. Run the tap probe while playing: Safari video, the TV app, IINA or VLC. Which are silent in the tap?
  3. Deny the audio-capture permission and run again: confirm the probe sees only zeros.
  4. Multi-Output with Dell + MacBook speakers, drift correction on; play speech. Is there a swishing, phasey quality at the seat? (This predicts whether a voice shared between two devices is acceptable.)
- [ ] **Step 4: Decision by the coordinator, reported to the owner.** Two Bluetooth speakers unusable → stop; the owner chooses between one Bluetooth speaker or cabling. Tap cannot be read or cannot mute → stop. Otherwise continue, and carry the measured facts (aggregate shape, tap format, zeros-when-idle, volume keys) into Task 8's brief.

### Task 1: Crate and ring buffer

**Files:** Create `engine/Cargo.toml`, `engine/src/lib.rs`, `engine/src/ring.rs`

**Interfaces — Produces:**
```rust
pub const BED: usize = 6; pub const MAX_SPEAKERS: usize = 8; pub const BASE_MS: f64 = 60.0;  // lib.rs
pub struct Ring;                                     // stereo frames; one writer thread, one reader thread
impl Ring {
    pub fn new(capacity_frames: usize) -> Ring;      // rounded up to a power of two
    pub fn push(&self, stereo: &[f32]);              // always writes; overwrites the oldest frames
    pub fn written(&self) -> u64;                    // total frames ever pushed (absolute index of the next frame)
    pub fn get(&self, index: u64) -> [f32; 2];       // absolute frame index; zeros if not yet written or already overwritten
    pub fn oldest(&self) -> u64;                     // lowest index still held
}
unsafe impl Sync for Ring {}
```
The reader owns its own position; the ring has no read pointer and no `clear`.

- [ ] **Step 1: Failing tests:** `get_returns_what_was_pushed`; `wraps_and_overwrites_oldest` (capacity 4, push 6 frames: `oldest()==2`, `get(1)==[0,0]`, `get(5)` is the last frame); `unwritten_is_zero`; `two_threads_keep_order` (writer pushes 1,000,000 counted frames in chunks of 64 while a reader follows `written()` 256 frames behind; every frame read equals its index).
- [ ] **Step 2:** Run; expect compile failure. **Step 3:** Implement (`UnsafeCell<Box<[f32]>>`, one `AtomicU64`). **Step 4:** PASS. Commit "engine: ring buffer".

### Task 2: Resampler and clock tracker

**Files:** Create `engine/src/resample.rs`, `engine/src/tracker.rs`

**Interfaces — Consumes:** `Ring`. **Produces:**
```rust
pub struct Resampler { pub pos: f64 }               // absolute source position in frames (fractional)
impl Resampler {
    pub fn new() -> Resampler;
    /// Write `out` (stereo), stepping `pos` by `ratio` source frames per output frame,
    /// 4-point cubic Hermite around `pos`. Reads only indices < ring.written().
    /// Returns output frames produced; fewer than asked means the source ran out.
    pub fn read(&mut self, ring: &Ring, ratio: f64, out: &mut [f32]) -> usize;
}
pub struct Tracker;
impl Tracker {
    pub fn new() -> Tracker;
    /// Once per render block. error_frames = where the reader is − where it should be, in source
    /// frames (positive = reading too far ahead). Returns a rate multiplier in 0.995..=1.005.
    /// Smooths the error (about 1 s) and ignores |smoothed error| < 0.25 frames (deadband).
    pub fn update(&mut self, error_frames: f64, block_seconds: f64) -> f64;
    pub fn reset(&mut self);
}
```

- [ ] **Step 1: Failing tests.**
  - `ratio_one_is_identity` (ramp in, ramp out within 1e-5).
  - `sine_survives_44100_to_48000`: 1 kHz sine, ratio 44100/48000; RMS error against an ideal 1 kHz sine at the output rate < 0.01.
  - `source_running_out_is_reported`: ring has 10 frames, `pos = 0`, ask for 64 at ratio 1 → returns ≤ 8.
  - `tracker_converges`: simulate in time. Source frames arrive at exactly 48,000 per second. The reader renders 512-frame blocks on a device whose true rate is 48,000·(1 + 200e-6) per host second, so the right ratio is 1/1.0002 ≈ 0.99980. Each block: error = reader position − (position the source clock says it should be at); ratio = `update(error, block_seconds)`. After 120 simulated seconds: |error| < 24 frames (0.5 ms) and the multiplier is within ±20 ppm of 0.99980.
  - `tracker_does_not_hunt`: same run; over the last 30 s the multiplier's peak-to-peak < 30 ppm.
  - `tracker_rides_out_jitter`: same run with ±5 ms uniform random noise added to each error sample; final smoothed position error < 1 ms.
  - `tracker_is_clamped`: error of 1,000,000 frames → 0.995 exactly.
- [ ] **Step 2:** Run; expect failure. **Step 3:** Implement (PI controller on the smoothed error; pick gains that pass). **Step 4:** PASS. Commit "engine: resampler and clock tracker".

### Task 3: Steering — room plan to speaker matrices

**Files:** Create `engine/src/steer.rs`

**Interfaces — Produces:**
```rust
#[derive(Clone, Copy)] pub struct Pos { pub x: f32, pub y: f32 }    // metres; +y is where the listener faces
#[derive(Clone, Copy)] pub struct SpeakerGeom { pub pos: Pos, pub width: f32, pub has_bass: bool }
pub type Matrix = [[f32; BED]; 2];                                   // [left driver, right driver][bed channel]
pub const BED_ANGLES_DEG: [Option<f32>; BED] = [Some(-30.0), Some(30.0), Some(0.0), None, Some(-110.0), Some(110.0)];
pub const SNAP_DEG: f32 = 15.0;
pub fn steer(listener: Pos, speakers: &[SpeakerGeom]) -> Vec<Matrix>;   // direction only, all gains ≤ 1
pub fn has_rear(listener: Pos, speakers: &[SpeakerGeom]) -> bool;       // any driver point beyond ±90°
/// Loudness balance without calibration: own distance ÷ farthest distance, floored at 0.25.
/// The farthest speaker gets 1.0; nearer speakers are cut; none is boosted.
pub fn distance_gains(listener: Pos, speakers: &[SpeakerGeom]) -> Vec<f32>;
```
Rules. A speaker is two driver points at `pos ± width/2` along the direction perpendicular to listener→speaker (left driver on the listener's left when the speaker is in front). `width == 0`, or a speaker closer than 0.05 m to the listener, is one point feeding both drivers at 0.7071 each. Angle of a point = `atan2(dx, dy)` in degrees, clockwise positive. For each directional bed channel: (1) if a driver point lies within `SNAP_DEG` of its angle, the nearest such point takes it all; (2) otherwise the nearest point on each side shares it by constant-power panning on angular position; (3) with one driver point in total, it takes everything. LFE → 1.0 to both drivers of every `has_bass` speaker, or of all speakers if none has it. Distances below 0.05 m count as 0.05 m.

- [ ] **Step 1: Failing tests.**
  - `five_speakers_on_the_bed_angles`: five width-0 speakers at 2 m on −30, 30, 0, −110, 110°; each channel has 0.7071 on both drivers of its own speaker, 0 elsewhere.
  - `snaps_to_a_near_speaker`: speakers at −40° and +40° (width 0); L is entirely on the −40° speaker, R on the +40°; C is shared equally (0.5 on each of the four drivers, ±1e-3).
  - `single_speaker_gets_everything`.
  - `wide_front_speaker_keeps_stereo`: one speaker dead ahead at 2 m, width 2.31; L only on the left driver at 1.0, R only on the right.
  - `power_is_preserved`: random layouts of 2–8 speakers; each directional channel's summed squared driver gains = 1.0 (±1e-3).
  - `every_bed_channel_lands_somewhere` (all speakers at positive x).
  - `speaker_on_listener_is_finite` (no NaN/inf in `steer` or `distance_gains`).
  - `bass_goes_to_bass_speakers`.
  - `has_rear_detects_rear` (speakers at ±30° → false; add one at 120° → true).
  - `distance_gains_only_cut`: distances 1, 2.5, 5 m → `[0.25, 0.5, 1.0]` (1 ÷ 5 = 0.2 is floored to 0.25).
- [ ] **Step 2:** Run; expect failure. **Step 3:** Implement. **Step 4:** PASS. Commit "engine: bed steering".

### Task 4: Upmix and calibration maths

**Files:** Create `engine/src/upmix.rs`, `engine/src/calib.rs`

**Interfaces — Produces:**
```rust
pub struct Upmix;
impl Upmix {
    pub fn new(sample_rate: f64) -> Upmix;       // allocates its delay lines here, never later
    /// stereo → bed. L, R pass through; C = LFE = 0. S = 0.7071·(L−R), low-passed at 7 kHz (one pole).
    /// Ls = S delayed 15 ms; Rs = S delayed 22 ms (same sign: no antiphase). Both × surround_level.
    pub fn process(&mut self, stereo: &[f32], surround_level: f32, bed: &mut [f32]);
}
pub fn sweep(sample_rate: f32) -> Vec<f32>;      // 0.5 s log sine sweep 200 Hz→8 kHz, peak 0.5, 10 ms fades
pub struct Measurement { pub delay_samples: f32, pub level_db: f32, pub confidence: f32 }
/// Cross-correlate a mono `recording` with `sweep` (both at the microphone's rate).
/// confidence = peak ÷ (median of |correlation| + 1e-12). None if the peak is below 1e-6 or confidence < 12.
pub fn measure(recording: &[f32], sweep: &[f32]) -> Option<Measurement>;
pub fn alignment(latency_ms: &[f32], nudge_ms: &[f32]) -> Vec<f32>;   // max(latency) − latency[i] + nudge[i], floored at 0
pub fn trims_db(level_db: &[f32]) -> Vec<f32>;                        // quietest − own, so all ≤ 0; floored at −12
```

- [ ] **Step 1: Failing tests** (random tests use a fixed seed from a small in-file generator).
  - `mono_puts_nothing_in_surrounds`; `surround_level_zero_is_silent_rear`.
  - `hard_left_reaches_surrounds`: L impulse at frame 0, 48 kHz, level 1 → Ls first non-zero at frame 720, Rs at frame 1,056, same sign.
  - `finds_known_delay`: 2 s of noise at −30 dB with the sweep added at sample 9,600 × 0.25 → `delay_samples` within ±1.
  - `level_tracks_gain`: sweep at 0.25 and 0.125 → `level_db` differs by 6.0 ± 0.3.
  - `noise_only_is_rejected`: 20 different seeds of −30 dB noise, all `None`. `silence_is_rejected`: all zeros → `None`. `finds_known_delay` must still pass at the chosen threshold.
  - `alignment_holds_back_fast_speakers`: `[10, 200, 180]`, nudges `[0, 0, 5]` → `[190, 0, 25]`.
  - `trims_only_cut`: levels `[-10, -40, -34]` → `[-12.0, 0.0, -6.0]` (the first would be −30, floored to −12).
- [ ] **Step 2:** Run; expect failure. **Step 3:** Implement. Correlation in plain loops with `// lean: O(n·m), about a second per speaker in release; switch to FFT if calibration feels slow`. **Step 4:** PASS. Commit "engine: upmix and calibration maths".

### Task 5: Engine — slots, push, render

**Files:** Create `engine/src/engine.rs`

**Interfaces — Consumes:** all above. **Produces:**
```rust
pub struct Engine;                       // Sync. Everything, including 8 slots with 2 s rings, allocated in new().
impl Engine {
    pub fn new(capture_rate: f64) -> Engine;
    // control thread
    pub fn add_speaker(&self, device_rate: f64) -> Option<u32>;    // None when all 8 slots are in use
    pub fn remove_speaker(&self, id: u32);                         // caller has already stopped that device's callback
    pub fn set_matrix(&self, id: u32, m: &Matrix);                 // direction × loudness, folded by the caller
    pub fn set_delay_ms(&self, id: u32, added_ms: f32);            // total delay = BASE_MS + added_ms
    pub fn set_master(&self, gain: f32);                           // 0..=1
    pub fn set_surround_level(&self, level: f32);
    pub fn underruns(&self, id: u32) -> u64;
    // capture thread. host_ns = host time of the block's first frame.
    pub fn push_stereo(&self, stereo: &[f32], host_ns: u64);       // via Upmix
    pub fn push_bed(&self, bed: &[f32], host_ns: u64);             // real 5.1
    pub fn push_solo(&self, id: u32, stereo: &[f32], host_ns: u64);// this audio to slot `id` at unity, silence to the rest (calibration)
    // that speaker's audio thread. host_ns = host time at which out's first frame reaches the device.
    pub fn render(&self, id: u32, out_stereo: &mut [f32], host_ns: u64);
}
```
Behaviour.
- **Push** applies each live slot's matrix × master to the bed, ramping linearly across the block from the previous block's gains (no zipper noise), and pushes the stereo result to that slot's ring. It then publishes the anchor "(absolute frame index of this block's first frame, host_ns)" for readers. Scratch is preallocated; blocks over 4,096 frames go through in pieces.
- **Matrix hand-over** is tear-free: two copies per slot and an atomic index; the control thread writes the spare copy then flips.
- **Render** computes where it should be reading: the source frame captured at `host_ns − (BASE_MS + added)`, from the latest anchor and `capture_rate`. `error = pos − that`. Ratio = `capture_rate / device_rate × tracker.update(error, …)`. A final soft clip (identity below 0.9, smooth knee to a ceiling of 1.0) guards the output.
- **Start and re-align.** A slot is silent until the target position exists in the ring; then it jumps `pos` there and fades in over 20 ms. If |error| exceeds 5 ms (delay changed, clock jump): fade out 20 ms, jump, fade in 20 ms, reset the tracker.
- **Starvation.** If fewer than 10 ms of source remain ahead of `pos`, fade out over what remains instead of cutting; count one underrun; go back to the start state.
- **Slot lifecycle.** Each slot has a generation counter and a live flag. `add_speaker` bumps the generation and sets live; `remove_speaker` clears live. Push skips slots that are not live. Render resets its own resampler, tracker and fade state when it sees a new generation, and writes zeros for a slot that is not live.

- [ ] **Step 1: Failing tests.** A helper simulates clocks: source blocks of 480 frames stamped at exact 10 ms steps; each device renders blocks of 512 frames stamped by its own true rate; events are processed in host-time order.
  - `plays_after_start`: 48 kHz both sides, matrix L→left, R→right at 1.0, 1 kHz sine at 0.5; output is silent at first, then a 1 kHz sine at 0.5 (±1%) after the fade-in.
  - `delay_is_timestamp_exact`: two slots with added delays 0 and 100 ms; a 5 ms tone burst pushed 1 s after start; the bursts' onsets in output host time differ by 100 ms ± 0.1 ms, and slot 0's onset is BASE_MS ± 0.1 ms after the burst's capture time.
  - `restart_keeps_alignment`: as above, but remove and re-add slot 1 at a different block phase, push a second burst: onset difference again 100 ms ± 0.1 ms.
  - `rate_and_clock_mismatch_holds`: slot A device 44,100 Hz, slot B device 48,000 Hz running 200 ppm fast, 120 simulated seconds: 0 underruns; a burst at the end has onsets within 0.5 ms of each other.
  - `matrix_and_master_scale`: L→left 0.5, master 0.5, DC 1.0 → 0.25 left, 0 right (after ramps settle).
  - `matrix_change_is_ramped`: steady sine; change the matrix gain 1.0 → 0.2; the output envelope takes at least one block to get there and the sample-to-sample step never exceeds 1.5× the sine's own maximum step.
  - `stereo_push_uses_upmix`: matrix Ls→left only; hard-left sine; surround level 1 → sound; level 0 → silence.
  - `push_solo_reaches_one_slot`: three slots; solo to slot 1 → only slot 1 non-silent.
  - `realign_has_no_click`: steady 200 Hz sine; delay 0 → 80 ms; step bound as above over the whole output.
  - `starvation_fades_without_click`: stop pushing for 1 simulated second, resume; `underruns() == 1`; step bound holds throughout; amplitude returns to full.
  - `full_scale_fold_down_never_exceeds_one`: one slot, every matrix entry 1.0, full-scale in-phase sines on all six bed channels via `push_bed`; every output sample is within ±1.0.
  - `render_inactive_slot_is_silence`; `ninth_speaker_is_refused` (then succeeds after a remove).
  - `slot_reuse_starts_clean`: play noise on a slot, remove, add again (same id), render before any new push: all zeros.
  - `threads_do_not_corrupt`: real threads for 2 s — one pushing, three rendering, one adding/removing a fourth slot and flipping matrices every millisecond; no panic, no NaN in any output.
- [ ] **Step 2:** Run; expect failure. **Step 3:** Implement. **Step 4:** PASS. Commit "engine: slots, timestamped render, fades".

### Task 6: The C interface

**Files:** Create `engine/src/ffi.rs`, `engine/include/engine.h`

**Interfaces — Produces** (every function ignores a null engine and out-of-range ids):
```c
typedef struct Engine Engine;
Engine*  engine_new(double capture_rate);
void     engine_free(Engine*);
int32_t  engine_add_speaker(Engine*, double device_rate);             // id, or -1 when full
void     engine_remove_speaker(Engine*, uint32_t id);
void     engine_set_matrix(Engine*, uint32_t id, const float m[12]);  // left driver × 6, then right driver × 6
void     engine_set_delay_ms(Engine*, uint32_t id, float added_ms);
void     engine_set_master(Engine*, float gain);
void     engine_set_surround_level(Engine*, float level);
uint64_t engine_underruns(Engine*, uint32_t id);
double   engine_base_ms(void);
void     engine_push_stereo(Engine*, const float* stereo, size_t frames, uint64_t host_ns);
void     engine_push_bed(Engine*, const float* bed, size_t frames, uint64_t host_ns);
void     engine_push_solo(Engine*, uint32_t id, const float* stereo, size_t frames, uint64_t host_ns);
void     engine_render(Engine*, uint32_t id, float* out_stereo, size_t frames, uint64_t host_ns);

typedef struct { float x, y, width; bool has_bass; } EngineSpeakerGeom;
// out_matrices: count × 12. out_distance_gains: count. Returns whether any driver point is behind the listener.
bool     engine_steer(float listener_x, float listener_y, const EngineSpeakerGeom* speakers, size_t count,
                      float* out_matrices, float* out_distance_gains);
size_t   engine_sweep(float sample_rate, float* out, size_t capacity);        // returns length needed; writes if it fits
bool     engine_measure(const float* recording, size_t n, const float* sweep, size_t m,
                        float* out_delay_samples, float* out_level_db);        // false = rejected
void     engine_alignment(const float* latency_ms, const float* nudge_ms, size_t count, float* out_added_ms);
void     engine_trims_db(const float* level_db, size_t count, float* out_trim_db);
```

- [ ] **Step 1: Failing tests:** `round_trip_through_c_api`; `null_engine_is_ignored` (every function); `add_returns_minus_one_when_full`; `steer_matches_rust`.
- [ ] **Step 2:** Run; expect failure. **Step 3:** Implement; write the header by hand. **Step 4:** PASS and `cargo build --release` produces `engine/target/release/libengine.a`. Commit "engine: C interface".

### Task 7: App shell, device list, settings

**Files:** Create `app/project.yml`, `SurroundApp.swift`, `AppModel.swift`, `AudioDevices.swift`, `Settings.swift`, `SpeakerListView.swift`, `app/Tests/SettingsTests.swift`

`project.yml`: target `Surround`, bundle id `local.surround`, macOS 14.2, `LSUIElement: true`, `NSAudioCaptureUsageDescription: "Surround reads the Mac's sound to send it to your speakers."`, `NSMicrophoneUsageDescription: "Surround listens to test sounds to line up your speakers."`, bridging header importing `engine/include/engine.h`, library search path `../engine/target/release`, links `libengine.a`, App Sandbox off, hardened runtime on with the audio-input entitlement, `ENABLE_USER_SCRIPT_SANDBOXING: NO`, a pre-build script that always runs `cargo build --release --manifest-path ../engine/Cargo.toml` with `~/.cargo/bin` on PATH, test target `SurroundTests`. `DEVELOPMENT_TEAM`: read it from `security find-identity -v -p codesigning`. **If there is no signing identity, stop and ask the owner to sign in to Xcode (Settings → Accounts) once; do not fall back to ad-hoc signing** (permissions would reset on every build).

**Interfaces — Produces:**
```swift
struct AudioDevice: Identifiable, Hashable, Sendable { let id: AudioDeviceID; let uid: String; let name: String
    let outputChannels: Int; let inputChannels: Int; let sampleRate: Double
    let isBluetooth: Bool; let reportedLatencyMs: Double }
final class AudioDevices { var onChange: (() -> Void)?     // hot-plug, any device's rate change, default-output change
    func outputs() -> [AudioDevice]; func inputs() -> [AudioDevice] }   // inputs() omits Bluetooth devices
struct SpeakerSettings: Codable, Equatable { var enabled = false; var volume: Float = 1; var nudgeMs: Float = 0
    var x: Float = 0; var y: Float = 2; var width: Float = 0.3; var hasBass = false
    var measuredLatencyMs: Float? = nil; var trimDb: Float? = nil }
struct Settings: Codable, Equatable { var speakers: [String: SpeakerSettings] = [:]   // key: device UID
    var listenerX: Float = 0; var listenerY: Float = 0; var roomWidth: Float = 4; var roomDepth: Float = 4
    var master: Float = 1; var surroundLevel: Float = 0.7; var micUID: String? = nil; var running = false
    static func load() -> Settings; func save() }           // one JSON blob, UserDefaults key "settings"; every field decodes with its default when missing
@MainActor @Observable final class AppModel { var settings: Settings; var devices: [AudioDevice]; var message: String? }
func hostNanos(_ hostTime: UInt64) -> UInt64                 // mach ticks → ns via mach_timebase_info
```

- [ ] **Step 1: Failing tests:** `roundTrip`; `emptyObjectLoadsDefaults` (decoding `{}`); `hostNanosIsMonotonic`.
- [ ] **Step 2:** Run; expect failure. **Step 3:** Implement. Menu bar: on/off toggle (inert for now), "Open room…", Quit. Room window: `SpeakerListView` with a tick box per output device. **Step 4:** PASS; `xcodebuild build` succeeds and the built app launches.
- [ ] **Step 5:** Agent check: launch the built app, confirm via `log`/a `--list-devices` flag that prints the device list and exits that the four expected outputs appear. Commit "app: shell, device list, settings".

### Task 8: Capture to one wired speaker

**Files:** Create `SystemTap.swift`, `SpeakerOutput.swift`; modify `AppModel.swift`. **Read `probes/RESULTS.md` first** and use the aggregate shape and tap format it found.

**Interfaces — Consumes:** engine C API, `AudioDevice`, `hostNanos`. **Produces:**
```swift
final class SystemTap: @unchecked Sendable { init(engine: OpaquePointer) throws
    var sampleRate: Double { get }           // known after init, before start
    var secondsOfSilence: Double { get }     // how long the input has been all zeros (atomic; for the permission hint)
    func start() throws; func stop() }       // stop destroys IOProc, aggregate and tap
final class SpeakerOutput: @unchecked Sendable { init(engine: OpaquePointer, device: AudioDevice) throws
    let slot: UInt32; func start() throws; func stop() }      // stop: stop + destroy the IOProc, then engine_remove_speaker
enum AudioError: LocalizedError { case deviceGone(String), tooManySpeakers, osStatus(OSStatus, String) }
```
Callbacks are `@convention(c)` free functions; the context pointer is an unmanaged pointer to a small final class holding the engine pointer, slot, channel layout and a preallocated scratch buffer. Capture: interleave if the tap is not, call `engine_push_stereo(…, hostNanos(inInputTime.mHostTime))`. Output: `engine_render(…, hostNanos(inOutputTime.mHostTime))` into scratch, then map to the device's buffers (1 channel → average; more than 2 → first two, rest zero; interleaved or one buffer per channel).

- [ ] **Step 1:** Implement. `running = true` creates the engine at the tap's rate, the tap, and a `SpeakerOutput` per enabled speaker with matrix L→left, R→right and added delay 0. If the tap's rate or the default output changes (`AudioDevices.onChange`), tear everything down and start again. While running, if `secondsOfSilence > 5` set `message` to "No sound is reaching Surround. If something is playing, allow audio capture in System Settings." with an "Open System Settings" button.
- [ ] **Step 2: Agent checks:** `xcodebuild build` green; launch with a `--run-seconds 20` flag while `afplay` plays a system sound file in a loop to the Dell only; exit code 0; underruns 0 printed at exit; after exit `afplay` is audible on the default device again (ask the owner only if unsure).
- [ ] **Step 3: 👂** (folded into owner sitting 2 after Task 9.) Commit "app: system capture to one speaker".

### Task 9: Several speakers, manual delay

**Files:** Modify `AppModel.swift`, `SpeakerListView.swift`

- [ ] **Step 1:** Each row: tick, volume slider (0–1), nudge slider (−100…+300 ms, value shown), latency label ("not calibrated — using the Mac's guess" when `measuredLatencyMs == nil`), underrun count (polled each second). On any change: latency = `measuredLatencyMs ?? reportedLatencyMs`; `engine_alignment` → `engine_set_delay_ms`; matrix = pass-through × volume. Menu shows "Total delay: N ms" = `engine_base_ms()` + the largest latency.
- [ ] **Step 2: 👂 Owner sitting 2**, stopping at the first failure:
  1. Dell only, 5 minutes of music: clean; turning off, quitting and force-quitting each restore normal sound at once.
  2. Dell + MacBook: nudge until a metronome click is single; 10 minutes; still single; 0 underruns. Quit and relaunch: **still single without touching the nudge** (this proves timestamp alignment survives a restart).
  3. Dell + Onyx: same.
  4. Dell + Onyx + Creative bar: same.
  4b. If the TV is connected over HDMI: add it and repeat. Note its latency and whether its sound mode changes it.
  5. Note what the system volume keys do now.
- [ ] **Step 3:** If 3 or 4 fails: stop, do not start Task 10, report what was heard with the underrun counts. Otherwise commit "app: multi-speaker playback with manual delay".

### Task 10: Calibration and self-test

**Files:** Create `MicInput.swift`, `Calibrator.swift`, `SelfTest.swift`; modify `AppModel.swift`, `SpeakerListView.swift`

**Interfaces — Produces:**
```swift
final class MicInput: @unchecked Sendable { init(device: AudioDevice) throws   // HAL IOProc on this exact device; never the system default input
    let sampleRate: Double
    func record(seconds: Double) async throws -> (samples: [Float], startHostNs: UInt64) }   // mono (channel average); buffer preallocated
struct CalibrationResult: Sendable { let uid: String; let latencyMs: Float?; let levelDb: Float? }   // nil = not heard
struct Calibrator { static func run(engine: OpaquePointer, captureRate: Double, mic: AudioDevice,
    speakers: [(uid: String, slot: UInt32)], progress: @Sendable (String) -> Void) async throws -> [CalibrationResult] }
```
Procedure. The model stops the tap first (the engine and outputs keep running) and restarts it afterwards. The calibrator sets every slot's added delay to 300 ms, then lays out one schedule in host time: speaker k's sweep is captured-stamped at `t0 + 1 s + k × 2 s`. It starts one microphone recording covering the whole schedule and feeds the engine with `engine_push_solo` in 10 ms blocks, each stamped with its scheduled host time and pushed at least 100 ms early (the 300 ms delay absorbs thread jitter, so playback timing is exact). For speaker k, the sweep leaves the engine at `stamp + BASE + 300 ms`; its arrival in the recording is `startHostNs + delay_samples / mic rate`, from `engine_measure` on that speaker's slice using a sweep generated **at the microphone's rate**. `latencyMs` = arrival − departure. The microphone's own latency is in every value equally and cancels in `engine_alignment`. Afterwards: store `measuredLatencyMs` and `trimDb` (`engine_trims_db` over the speakers that were heard), restore delays. A device that vanishes mid-run ends the run with `AudioError.deviceGone`, keeping earlier values.

`SelfTest` (`Surround --selftest`): with current settings, play eight clicks (the sweep) per enabled speaker through the normal aligned path using the same schedule idea, record with the built-in microphone, print JSON `{ "speakers": [{ "uid", "meanOffsetMs", "spreadMs", "underruns" }], "maxMutualOffsetMs" }`, exit 0 if `maxMutualOffsetMs ≤ 5` and no underruns, else 1.

- [ ] **Step 1:** Implement. UI: microphone picker (default built-in; hint "For best results put your iPhone where you sit and pick its microphone"), Calibrate button, progress line, per-speaker result or "Could not hear <name> — turn it up or move the microphone closer". Matrix loudness becomes `volume × trim` (trim as a gain when present). If microphone permission is denied (`AVCaptureDevice.authorizationStatus(for: .audio)`), show a message with an "Open System Settings" button.
- [ ] **Step 2: Agent checks** (speakers on): run calibration three times from a `--calibrate` flag that prints results; wired speakers repeat within ±2 ms, Bluetooth within ±5 ms; record the numbers. Then `--selftest` exits 0. If Bluetooth repeatability is worse than ±5 ms, report the measured spread to the owner — it sets how tight the sync can be.
- [ ] **Step 3: 👂** (owner sitting 3 after Task 11.) Commit "app: calibration and self-test".

### Task 11: Room plan and surround mix

**Files:** Create `RoomPlanView.swift`; modify `AppModel.swift`, `SpeakerListView.swift`

- [ ] **Step 1:** `RoomPlanView`: room rectangle scaled from `roomWidth × roomDepth` metres (editable), listener marker facing up, one labelled marker per enabled speaker; all draggable within the room; each is a focusable accessibility element with name and position, movable by arrow keys (0.1 m). Rows gain "Width" (0–3 m) and "Has bass" (default on for a device whose name contains "Creative"). "Surround level" slider (0–1) above the list.
- [ ] **Step 2:** Matrix = `engine_steer` matrix × volume × (trim if calibrated, else its distance gain). Update live while dragging. Surround level sent to the engine is the slider value, or 0 when `engine_steer` reports no speaker behind the listener (show "No speakers behind you — surround is off"). Plan +y is toward the top.
- [ ] **Step 3: Agent check:** `--selftest` still exits 0 with the plan active.
- [ ] **Step 4: 👂 Owner sitting 3** (speakers front-left, front-right, rear-left, rear-right, matched on the plan; iPhone at the seat as microphone): calibrate; a metronome click is single from the seat; a left-only tone comes from the front left; a centred voice comes from the front, sounds natural (no swishing) and is absent behind; music has ambience behind that goes away at surround level 0; dragging a speaker moves the sound smoothly with no clicks; loud music never crackles.
- [ ] **Step 5:** Commit "app: room plan and surround mix".

### Task 11b: 3D surround simulation from stereo (active upmix)

Added 2026-12-12 at the owner's request. The existing upmix (Task 4) is passive: it only puts the L−R difference behind the listener. This task adds an active upmix that analyses the stereo signal in frequency bands and decides, band by band, where each part belongs: sound common to both channels goes to the centre, sound panned to one side stays on that side, and sound the two channels do not share (reverb, crowd, room) goes to the surrounds.

**Files:** Create `engine/src/fft.rs`, `engine/src/upmix3d.rs`; modify `engine/src/engine.rs`, `engine/src/ffi.rs`, `engine/include/engine.h`, `engine/src/lib.rs`, `app/Sources/Settings.swift`, `AppModel.swift`, `SpeakerListView.swift`

**Interfaces — Produces:**
```rust
// fft.rs — no crates
pub struct Fft;                                   // radix-2, size fixed at construction, tables preallocated
impl Fft { pub fn new(size: usize) -> Fft;        // size must be a power of two
           pub fn forward(&self, re: &mut [f32], im: &mut [f32]);
           pub fn inverse(&self, re: &mut [f32], im: &mut [f32]); }   // inverse(forward(x)) == x within 1e-4
// upmix3d.rs
pub const WINDOW: usize = 1024; pub const HOP: usize = 512;   // sqrt-Hann analysis and synthesis, 50% overlap
pub struct Upmix3d;
impl Upmix3d {
    pub fn new(sample_rate: f64) -> Upmix3d;                  // all buffers allocated here
    pub fn latency_frames(&self) -> usize;                    // WINDOW
    /// stereo → bed, any block size. strength 0..=1 blends from plain stereo (0) to full 3D (1).
    /// Every output channel carries the same latency, including at strength 0.
    pub fn process(&mut self, stereo: &[f32], strength: f32, bed: &mut [f32]);
}
// engine.rs
pub enum UpmixMode { Off = 0, Ambience = 1, Spatial = 2 }     // Off: L,R only; Ambience: Task 4's Upmix; Spatial: Upmix3d
impl Engine { pub fn set_upmix_mode(&self, mode: UpmixMode); }   // control thread; push applies it with a 20 ms crossfade
```
```c
void engine_set_upmix_mode(Engine*, uint32_t mode);   // 0 off, 1 ambience, 2 spatial; other values ignored
```
`engine_set_surround_level` doubles as the strength for Spatial. `Settings` gains `var upmixMode: Int = 2`.

**Algorithm (per frequency bin k, per hop).** With L(k), R(k) the spectra and a one-pole smoothing of about 50 ms across hops: `Pll = ⟨|L|²⟩`, `Prr = ⟨|R|²⟩`, `Plr = ⟨L·conj(R)⟩`. Coherence `φ = |Plr| / sqrt(Pll·Prr + ε)` (0..1). Pan `p = (Prr − Pll) / (Pll + Prr + ε)` (−1 left … +1 right). The shared ("primary") part of each channel is `φ`, the unshared ("ambient") part is `1 − φ`, as power fractions. Output spectra, with `c = (1 − |p|)` and `s = strength`:
- `C  = s · sqrt(φ · c) · (L + R) · 0.7071`
- `L' = L · sqrt(1 − s·(φ·c + (1−φ)·0.5))`, `R'` likewise (what stays in front: the panned primary plus half the ambience)
- `Ls = s · sqrt((1−φ) · 0.5) · L`, `Rs = s · sqrt((1−φ) · 0.5) · R` (ambience from each side; naturally different from each other, so no added delay or polarity trick is needed)
- LFE stays empty. Bins below 120 Hz are not steered: they stay in L and R unchanged (steering bass smears it).
Negative real part of `Plr` (out-of-phase content) counts as ambient: use `φ = max(0, Re(Plr)) / sqrt(…)`. Then correct φ for panning, since a source present in one channel only is primary, not ambient: `φ ← min(1, sqrt(p² + (1 − p²)·φ²))` (amended 2026-12-12 after the first build measured a hard-left source half in the rears).

- [ ] **Step 1: Failing tests** (48 kHz, results measured after 0.5 s of settling, energies summed over 1 s):
  - `fft_round_trip`; `fft_finds_a_sine_bin`.
  - `strength_zero_is_delayed_stereo`: noise in; L and R out equal the input delayed by exactly 1,024 frames (±1e-4); C, Ls, Rs are zero.
  - `mono_goes_to_centre`: L = R = 1 kHz sine + speech-band noise; ≥ 85% of output energy in C; Ls + Rs < 2%.
  - `hard_left_stays_left`: R = 0; ≥ 90% of output energy in L; C < 5%.
  - `uncorrelated_goes_behind`: independent noise on L and R; Ls + Rs between 35% and 60% of output energy; C < 15%.
  - `out_of_phase_is_ambient`: R = −L; C < 2%.
  - `energy_is_preserved`: for each of the four signals above, total output energy within ±1 dB of input energy.
  - `bass_is_not_steered`: 60 Hz mono sine; ≥ 95% of output energy stays in L + R.
  - `block_size_does_not_matter`: the same input in blocks of 64, 480, 512 and 4,096 frames gives identical output (±1e-5).
  - `process_does_not_allocate`: structural — a counting global allocator in the test module shows zero allocations during `process`.
  - Engine: `mode_switch_is_crossfaded` (click bound as in Task 5 when switching Ambience ↔ Spatial under a steady sine); `spatial_mode_keeps_alignment` (two slots, burst onsets still 100 ms ± 0.1 ms apart; both slots later by exactly the same amount).
- [ ] **Step 2:** Run; expect failure. **Step 3:** Implement. The engine adds `latency_frames` to nothing by hand: every slot receives the same delayed bed, so alignment between speakers is unchanged and the whole system is 21 ms later in Spatial mode. In Off and Ambience modes no latency is added. **Step 4:** Rust suite green; app builds.
- [ ] **Step 5:** App: a three-way picker above the Surround level slider — "Stereo", "Ambience", "3D" — bound to `settings.upmixMode`; the slider's label reads "3D strength" in 3D mode. "Total delay" in the menu adds 21 ms in 3D mode.
- [ ] **Step 6: Agent check:** `--selftest` exits 0 in each mode.
- [ ] **Step 7: 👂 (owner sitting 4):** with four speakers around the seat, compare the three modes on a film scene with speech and on two songs. 3D should put voices firmly in front, spread instruments across the front, and wrap reverb, crowds and rain around and behind. Listen for a "watery" or "phasey" quality on cymbals and applause; if present, lower the strength and report at which value it goes away.
- [ ] **Step 8:** Commit "engine: active 3D upmix" and "app: upmix mode picker".

### Task 12: Real 5.1 experiment, hot-plug, finish

**Files:** Modify `SystemTap.swift`, `AppModel.swift`, `SurroundApp.swift`

- [ ] **Step 1: Real 5.1 experiment (half a day at most).** If the TV is connected over HDMI, first check how many output channels it reports; if six or more, try it as the Mac's output configured as 5.1 with a non-mixdown tap on it — the simplest route. Otherwise try the spec's route: a public aggregate of the enabled devices, set as output and configured as 5.1 by the owner in Audio MIDI Setup; a non-mixdown tap; a 5.1 channel-identification file in IINA. Success = six separate channels in the tap. If it works, add a "5.1 source" switch using `engine_push_bed`. If not, delete the experiment code and report; the owner decides about a virtual sound device.
- [ ] **Step 2:** Hot-plug: on `AudioDevices.onChange`, stop outputs whose device is gone or changed rate, start outputs for enabled devices that appeared, recompute alignment and matrices. Settings save on every change (debounced 0.5 s), load at launch, and `running` is restored.
- [ ] **Step 3:** Menu bar: on/off, master volume (0–1), "Total delay: N ms" with a Copy button, "Open room…", Quit.
- [ ] **Step 4: Agent checks:** all tests green; `--selftest` exits 0; a one-hour `--run-seconds 3600` soak with looping music ends with 0 underruns and `--selftest` still 0 afterwards.
- [ ] **Step 5: 👂 Owner sitting 4:** switch the Onyx off and on mid-song — the others keep playing and it rejoins in sync; quit and relaunch restores everything; force-quit restores normal sound; the 5.1 test, if step 1 succeeded.
- [ ] **Step 6:** Commit "app: hot-plug, persistence, menu bar".

### Task 13: Built-in 5.1 file player

Added 2026-12-12 at the owner's request ("get in audio sources with 5.1 sound and adapt it to the surround system"). macOS mixes every app down to the default output's channel count before the tap sees it, so discrete 5.1 cannot be captured without changing the system output (Task 12 step 1). A file the app opens itself has no such limit: its channels go straight to `engine_push_bed`.

**Files:** Create `FilePlayer.swift`, `PlayerView.swift`; modify `AppModel.swift`, `SurroundApp.swift`

**Interfaces — Produces:**
```swift
struct BedBlock { let stampNs: UInt64; let frames: Int }                       // pure schedule element
enum FilePlayerError: Error { case noAudioTrack, unreadable(String), protected }
final class FilePlayer: @unchecked Sendable {
    init(url: URL, engineRate: Double) throws      // AVAssetReader → Float32, engineRate, 6 ch in order L R C LFE Ls Rs (kAudioChannelLayoutTag_MPEG_5_1_A); mono/stereo files → 2 ch
    let channels: Int                              // 2 or 6 as delivered to the engine
    let sourceChannels: Int                        // what the file has (1, 2, 6, 8 …)
    let duration: Double
    let hasVideo: Bool
    func play(engine: OpaquePointer, startHostNs: UInt64, onEnd: @escaping @Sendable () -> Void)   // feeder thread; block k stamped startHostNs + k·10 ms, pushed ≥100 ms early
    func pause(); func resume(startHostNs: UInt64); func stop()
    var positionSeconds: Double { get }
}
```
- Six-channel files use `engine_push_bed`; stereo files use `engine_push_stereo` (so the upmix modes still apply). Files with more than six channels are read with the 5.1 layout requested from AVFoundation (its own downmix).
- While a file plays the model stops the system tap (as calibration does) and restarts it afterwards; outputs and the engine keep running. Master is faded down and up around the switch.
- Video: an `AVPlayer` with `isMuted = true` in `PlayerView` (an `AVPlayerLayer` in a second window, `Window("Player", id: "player")`, launch-suppressed), started with `setRate(1, time: .zero, atHostTime:)` at `startHostNs + totalDelay` where totalDelay = `engine_base_ms()` + the largest (latency + added delay) + upmix latency for stereo files in 3D mode. This is what keeps lips and sound together. `automaticallyWaitsToMinimizeStalling = false`.
- Pause stops the feeder and the video and fades the bed; resume re-stamps from a new start time. No seeking in this version (`// lean: no seek; add with reader.timeRange when wanted`).
- Menu: "Open file…" (`NSOpenPanel`, movie and audio types). Headless: `--play-file <path> [--seconds N] [--plan] --speaker <uid>…` prints JSON `{ "sourceChannels", "channels", "duration", "speakers":[{ "uid", "peakOut", "underruns" }] }`.

- [ ] **Step 1: Failing tests** — pure parts only: the block schedule (stamp of block k, latest push time, pause/resume re-stamping keeps position); total-delay arithmetic for the video start; a generated 6-channel test file (written by the test with `AVAudioFile`, 1 s, a different sine in each channel at 0.25) read back through `FilePlayer`'s reader gives 6 channels in bed order with each sine in its own channel (dominant frequency per channel) and nothing in the others; a stereo file gives 2 channels; a file with no audio track throws `noAudioTrack`.
- [ ] **Step 2:** Implement.
- [ ] **Step 3: Agent check (no microphone needed).** Generate `channel-id.caf`: 6 s, one second of 440 Hz at 0.25 in each bed channel in turn, silence elsewhere. Run `--play-file channel-id.caf --plan --speaker <dell> --speaker <macbook>` with `--volume` 0.05 for both: `sourceChannels` 6, both speakers `peakOut` > 0, underruns 0. Then a per-second variant (`--seconds 1` windows or a per-second peak list in the JSON) showing that with two speakers placed front-left and front-right, the L second is louder on the left speaker and the R second on the right.
- [ ] **Step 4: 👂 (owner sitting 4):** play a 5.1 film file: speech from the front, effects around; lips match speech; pause and resume stay matched; a channel-identification file names each speaker correctly.
- [ ] **Step 5:** Commit "app: built-in 5.1 file player".

### Task 14: Choose which apps play through the speakers

Added 2026-12-12 at the owner's request (Spotify to the surround system, the rest left alone).

**Files:** Modify `SystemTap.swift`, `Settings.swift`, `AppModel.swift`, `SurroundApp.swift`

- `Settings` gains `captureApps: [String] = []` (bundle identifiers; empty = everything, as today).
- `SystemTap.init(bundleIDs: [String])`: empty → today's global tap excluding our own process; otherwise a stereo mixdown tap of only the processes whose bundle identifier matches (`kAudioHardwarePropertyProcessObjectList`, `kAudioProcessPropertyBundleID`; helper processes such as "com.spotify.client.helper" match by prefix), still `.mutedWhenTapped` so only those apps are silenced on the normal output. Processes that start later: rebuild the tap when the process list changes (`kAudioHardwarePropertyProcessObjectList` listener, coalesced 0.5 s).
- Menu: "Source" submenu — "Everything", then one tick per app currently making sound or already chosen (name from `NSRunningApplication`). Changing it restarts only the tap.
- Headless: `--capture-app <bundle id>` (repeatable) for `--run-seconds`.
- [ ] **Step 1: Failing tests** for the pure matcher (bundle list + chosen ids → process objects; prefix rule; empty = all).
- [ ] **Step 2:** Implement. **Step 3: Agent check:** with the afplay loop running, `--run-seconds 5 --capture-app com.apple.afplay` (or whatever identifier `afplay` reports — check the process list; if it has none, use a small app that has one) gives `peakIn` > 0; `--capture-app com.example.none` gives `peakIn` 0 and the loop stays audible on the normal output.
- [ ] **Step 4: 👂:** Spotify chosen: music from the speakers, a system alert from the Mac's normal output.
- [ ] **Step 5:** Commit "app: choose which apps play".

### Task 15: Tone matching (make different speakers sound alike)

Added 2026-12-12 at the owner's request. Each speaker gets a 10-band equaliser set from a microphone measurement so that all speakers share one tonal balance.

**Files:** Create `engine/src/eq.rs`; modify `engine/src/calib.rs`, `engine.rs`, `ffi.rs`, `include/engine.h`, `lib.rs`; app: `Calibrator.swift`, `Settings.swift`, `AppModel.swift`, `SpeakerListView.swift`

**Interfaces — Produces:**
```rust
// eq.rs
pub const EQ_BANDS: usize = 10;
pub const EQ_FREQS: [f32; EQ_BANDS] = [31.5, 63.0, 125.0, 250.0, 500.0, 1000.0, 2000.0, 4000.0, 8000.0, 16000.0];
pub const EQ_Q: f32 = 1.41;                                  // one octave wide peaking filters (RBJ cookbook)
pub struct Eq;                                               // cascade of EQ_BANDS biquads × 2 channels, transposed direct form II
impl Eq { pub fn new(rate: f64) -> Eq;
          pub fn set_gains_db(&mut self, gains: &[f32; EQ_BANDS]);     // each clamped −12…0; bands above 0.45·rate bypassed
          pub fn process(&mut self, stereo: &mut [f32]); }              // in place; no allocation; flushes denormals
// calib.rs
/// Level in dB of each octave band of `recording` relative to the same band of the reference sweep,
/// measured on the part of the recording aligned by `delay_samples`. None for a band whose level is
/// less than 10 dB above the recording's noise floor in that band (measured before the sweep).
pub fn band_response(recording: &[f32], sample_rate: f64, delay_samples: f64) -> [Option<f32>; EQ_BANDS];
/// Per-speaker cut-only gains that bring every speaker to the common target.
/// target[b] = median over speakers that have band b; gain = target − measured, smoothed across
/// neighbouring bands (±1 band, weights 1-2-1), bands a speaker cannot reproduce (None) get 0;
/// then each speaker's gains are shifted down so its largest is 0 and clamped to −12…0.
pub fn match_gains(responses: &[[Option<f32>; EQ_BANDS]]) -> Vec<[f32; EQ_BANDS]>;
// engine.rs
impl Engine { pub fn set_eq(&self, slot: usize, gains_db: &[f32; EQ_BANDS]); }   // control thread; render applies after the mix, before the soft clip; gain changes cross-fade over 20 ms
```
```c
void engine_set_eq(Engine*, uint32_t slot, const float* gains_db10);          // NULL or bad slot ignored
uint32_t engine_band_response(const float* rec, uint32_t n, double rate, double delay_samples, float* out_db10, uint8_t* valid10);
void engine_match_gains(const float* db, const uint8_t* valid, uint32_t speakers, float* out_gains);   // speakers × 10 each
```
- [ ] **Step 1: Failing tests** (48 kHz): `flat_gains_are_identity` (output == input within 1e-6); `a_cut_band_cuts_its_frequency` (−6 dB at 1 kHz: a 1 kHz sine drops 6 ± 0.5 dB, 125 Hz and 8 kHz sines change < 1 dB); `gains_are_clamped` (+6 → 0, −30 → −12); `bands_above_nyquist_are_bypassed` (rate 22,050: 16 kHz band has no effect, no NaN); `eq_change_does_not_click` (engine, existing click bound); `eq_survives_non_finite_and_silence` (no NaN out, no denormal slowdown: 10 s of silence processes in < 50 ms); `band_response_of_the_sweep_is_flat` (reference through an identity path: every band within ±1 dB of 0); `band_response_sees_a_filter` (sweep through a −6 dB shelf above 2 kHz: bands ≥ 4 kHz read −6 ± 1.5 dB, bands ≤ 1 kHz within ±1 dB); `quiet_bands_are_none` (sweep high-passed at 500 Hz with noise at −60 dB: 31.5–125 Hz are None); `match_makes_speakers_equal` (two synthetic speakers, one bright one dull: after applying the gains, their band levels differ by < 1.5 dB in every band both have); `match_never_boosts` (all gains ≤ 0, one equals 0 per speaker); `match_ignores_missing_bass` (a speaker with None below 125 Hz gets 0 there and does not drag the target).
- [ ] **Step 2:** Implement engine part; suite green in release and debug. Commit "engine: per-speaker tone matching".
- [ ] **Step 3:** App: calibration also computes each speaker's band response from the same recording (no extra sweeps), stores `eqDb: [Float]?` per speaker (bounded −12…0 at load), calls `engine_set_eq` after adding a slot and after calibration. Room window: "Match speaker tone" switch (default on) and a small bar graph per speaker showing its ten gains. Headless `--calibrate` prints `bandDb` and `eqDb` per speaker.
- [ ] **Step 4: Agent checks:** unit tests; with microphone permission, `--calibrate` twice: each speaker's `eqDb` repeats within ±1.5 dB per band. **Step 5: 👂:** pink noise moved from speaker to speaker keeps the same colour; music does not sound thinner than before. Commit "app: tone matching".

### Task 16: Scenes — Film, Music, Game, Night

Added 2026-12-12 at the owner's request. A scene is a named bundle of settings chosen with one click; Night adds two engine effects.

**Files:** Create `engine/src/dynamics.rs`; modify `engine.rs`, `ffi.rs`, `include/engine.h`, `lib.rs`; app: create `Scene.swift`; modify `Settings.swift`, `AppModel.swift`, `SurroundApp.swift`, room views

**Interfaces — Produces:**
```rust
// dynamics.rs — applied to the bed in push, after the upmix, before the ring
pub struct NightMode;      // feed-forward compressor linked across all bed channels + bass shelf
impl NightMode { pub fn new(rate: f64) -> NightMode;
    /// amount 0..=1. At 1: threshold −30 dBFS (RMS, 10 ms), ratio 4:1, attack 10 ms, release 250 ms,
    /// make-up +9 dB applied before a limiter at −1 dBFS; low shelf −9 dB at 120 Hz on every channel; LFE −12 dB.
    /// At 0: bit-exact bypass. In between: parameters interpolate linearly in dB.
    pub fn process(&mut self, bed: &mut [f32], amount: f32); }
impl Engine { pub fn set_night(&self, amount: f32);            // control thread; ramps over 200 ms
              pub fn set_dialogue(&self, amount: f32); }        // 0..=1: every bed channel except C is cut by up to 6 dB (cut-only "lift"); ramped 200 ms
```
```c
void engine_set_night(Engine*, float amount);  void engine_set_dialogue(Engine*, float amount);
```
```swift
enum Scene: String, Codable, CaseIterable { case film, music, game, night, custom }
struct SceneValues { var upmixMode: Int; var surroundLevel: Float; var dialogue: Float; var night: Float; var wiredOnly: Bool }
extension Scene { var values: SceneValues? { get } }     // nil for custom
// film:  3D, level 0.8, dialogue 0.5, night 0,   wiredOnly false
// music: 3D, level 0.5, dialogue 0,   night 0,   wiredOnly false
// game:  Ambience, level 0.6, dialogue 0.2, night 0, wiredOnly true   (Bluetooth and AirPlay outputs are paused, so total delay is the wired minimum)
// night: 3D, level 0.6, dialogue 0.7, night 1.0, wiredOnly false
```
Choosing a scene writes its values into settings; changing any of those values by hand switches the scene to `custom`. `wiredOnly` uses the device transport type (`kAudioDevicePropertyTransportType`): Bluetooth, Bluetooth LE and AirPlay are not wired.
- [ ] **Step 1: Failing tests:** engine — `night_zero_is_bypass` (bit-exact); `night_tames_loud_and_lifts_quiet` (a −6 dBFS burst after −40 dBFS speech-band noise: the loud/quiet level difference shrinks from 34 dB to ≤ 16 dB; nothing exceeds −1 dBFS); `night_cuts_bass` (60 Hz down ≥ 8 dB, 1 kHz within ±1 dB of the compressed level); `night_channels_stay_linked` (a loud L does not shift the image: L/R gain equal at every sample); `night_change_does_not_click`; `dialogue_cuts_everything_but_centre` (at 1: C unchanged, others −6 ± 0.1 dB); no allocation; non-finite safe. App — scene values table; hand edit → custom; `wiredOnly` filter pure function; settings decode tolerant and bounded.
- [ ] **Step 2:** Implement engine; commit "engine: night mode and dialogue lift". **Step 3:** Implement app; scene picker in the menu and the room window; commit "app: scenes".
- [ ] **Step 4: Agent check:** `--run-seconds 10 --scene night` and `--scene game` run with 0 underruns; game lists only wired speakers and a smaller `totalDelayMs`. **Step 5: 👂:** each scene on a film clip and a song.

### Task 17: Interface redesign

Added 2026-12-12 at the owner's request ("an amazing UI UX interface … quality is of the utmost importance"). Runs last, when every feature exists.

**Design source:** `docs/superpowers/specs/2026-12-12-interface-design.md` (written by a design agent before this task starts; it is this task's binding spec).

**Files:** as the design doc lists; plus `app/Sources/UISnapshots.swift`

- [ ] **Step 1: Snapshot tool.** `Surround --render-ui <dir>`: renders every screen and state the design doc lists (menu popover, room window, player window, onboarding, calibration in progress, error states; light and dark; default and largest Dynamic Type-equivalent text size) to PNG with `ImageRenderer` using sample data (no audio, no permissions, no saved settings), plus `index.json` naming each file's screen and state.
- [ ] **Step 2: Build** the design, screen by screen, behind the existing model (no model rewrites): native SwiftUI for macOS 15+, system materials and SF Symbols, no third-party UI code, every control keyboard reachable with accessibility label, value and hint, respects Reduce Motion and Increase Contrast, text contrast ≥ 4.5:1, hit targets ≥ 24 pt.
- [ ] **Step 3: Visual review loop** (at most 3 rounds): a design reviewer reads the PNGs against the design doc and reports defects by file; the builder fixes; snapshots are regenerated.
- [ ] **Step 4:** Accessibility audit (labels, order, contrast from the snapshots) and a lean review. **Step 5: 👂/👀 owner:** first-run flow from a clean install to hearing sound in under two minutes without reading anything.
- [ ] **Step 6:** Commit "app: interface redesign".

### Task 17b: Placement helper ("Suggest Placement")

Added 2026-12-12 at the owner's request ("an optimizer on how to set the speakers in the best way possible. Only the ones connected/selected"). Runs after Task 17's screens exist (it draws on the room plan), before the picture review. It advises where to put the speakers in the room; it cannot move them. Timing, loudness and tone are already optimised by the line-up.

**Files:** Create `app/Sources/Placement.swift`, `app/Tests/PlacementTests.swift`; modify `RoomPlanView.swift`, `Inspector.swift`, `RoomWindow.swift`, `UISnapshots.swift`. No engine change.

**Interfaces — Produces:**
```swift
enum Placement {
    struct Speaker { var uid: String; var x: Float; var y: Float; var width: Float; var hasBass: Bool; var wired: Bool }
    struct Spot: Equatable { var uid: String; var x: Float; var y: Float; var angle: Float }   // angle in degrees, 0 = straight ahead, + = right
    /// Only speakers that are ticked AND connected are passed in. Pure; no side effects.
    static func suggest(roomWidth: Float, roomDepth: Float, listenerX: Float, listenerY: Float, speakers: [Speaker]) -> [Spot]
    static func moveText(for spot: Spot, name: String, listenerX: Float, listenerY: Float) -> String   // reuses Problems.whereText
}
```
- Target angles by count: 1: 0 · 2: ±30 · 3: ±30, 180 · 4: ±30, ±110 · 5: 0, ±30, ±110 · 6: 0, ±30, ±110, 180 · 7: 0, ±30, ±90, ±150 · 8: 0, ±30, ±90, ±150, 180.
- Distance: one radius for all spots = the largest that keeps every spot at least 0.3 m inside the walls, capped to 0.8…2.5 m; a spot that still falls outside is clamped into the room (0.3 m margin) along its ray.
- Who goes where: slots in order of importance (front pair, centre, side/rear pairs, rear centre); speakers ranked by has bass, then wider, then wired; the best speakers take the most important slots (Bluetooth ends up behind, where a dropout is least heard). Within a left/right pair the speaker now further left takes the left spot. Ties keep the device order (deterministic).
- UI: Room inspector button "Suggest Placement" (disabled with a helper line when no speaker is ticked and connected). It shows dashed ghost pucks at the spots with a thin line from each speaker's current puck, and a list "Move <name> to <where>" in the inspector; speakers already within 0.3 m of their spot read "<name> is well placed". Buttons: "Use These Positions" (moves the pucks in one undoable step; the existing "moved since lining up" notice then asks for a new line-up) and "Done" (hides the ghosts). Helper line: "Move the speakers, then press Use These Positions and line up again." Ghosts are not interactive; every list row is readable by VoiceOver; nothing animates under Reduce Motion.
- [ ] **Step 1: Failing tests:** angles table for 1…8; all spots inside the room for a 2 × 2 m room and for a listener against the back wall; equal radius when the room allows; ranking (bass + wired to the front, Bluetooth to the rear); left/right by current x; determinism; only the passed speakers appear; `moveText`; "well placed" threshold.
- [ ] **Step 2:** Implement `Placement.swift`. **Step 3:** UI + two snapshots (`49-room-suggest-light-std.png`, `50-room-suggest-dark-std.png`). **Step 4:** Commit "app: placement helper". **Step 5: 👀 owner:** the advice makes sense in the real room.

### Task 18: Performance pass

Added 2026-12-12 at the owner's request ("as performant as possible. No mistakes"). Runs after Task 17, before the final review. Rule of the task: measure, change one thing, prove the output is unchanged, measure again. No change lands without a number and a guard.

**Files:** Create `engine/benches.rs` as a test module or `engine/src/bench.rs` (std only: `std::time::Instant`, run with `cargo test --release -- --ignored bench`), `engine/tests/golden.rs`; modify what the measurements point at.

- [ ] **Step 1: Golden guard.** `golden.rs` renders a fixed 10 s scenario per mode (Off, Ambience, Spatial; with EQ, night and dialogue on and off; two slots at 44,100 and 48,000 Hz; a mode switch, a starvation gap and a delay change inside) from deterministic input and compares every output sample with a stored reference: bit-exact for paths that are not touched, ≤ 1e-6 absolute for paths whose arithmetic order changes (state which, per change). References are generated once from the commit before this task and committed.
- [ ] **Step 2: Baseline.** Benchmarks, each reporting ns per frame and % of one core at 48 kHz: `push_stereo` in each mode; `render` for 1, 4 and 8 slots; `Upmix3d::process`; `Eq::process`; `NightMode::process`; `Resampler::read`; the FFT alone. App: `--run-seconds 300` on three speakers at volume 0.05 in Release, sampling `ps -o %cpu,rss` every 30 s; idle CPU with the app on and nothing playing; energy impact from `top -l 2 -stats pid,command,cpu,power` if available. Record all in the report as the "before" table.
- [ ] **Step 3: Engine build settings** (`Cargo.toml` `[profile.release]`): `opt-level = 3`, `lto = "fat"`, `codegen-units = 1`, `panic = "abort"` (also removes unwinding across the C boundary), `debug = 1`. Re-measure; keep only if not slower.
- [ ] **Step 4: Targeted changes, in order of measured cost, each its own commit with before/after numbers:** run `Upmix3d` only in Spatial mode or during a switch to it (pre-roll one window before the crossfade starts so the switch stays seamless); real-input FFT (half-size complex) or skipping the mirrored half; precomputed window products; inner loops over `chunks_exact` with fixed-size arrays so they vectorise; steering mix skipping zero gains; EQ skipping bands at 0 dB and slots with a flat curve; night mode bypass at 0; denormal handling without per-sample branches; Swift callbacks without per-call retain/release (`Unmanaged` pointer held, `_withUnsafeGuaranteedRef` or a struct context). No `unsafe` in Rust unless a measured ≥ 20% gain on a hot path needs it, and then with a safety comment and a test under Miri-like reasoning stated in the report. No SIMD intrinsics, no new dependencies.
- [ ] **Step 5: App side.** Level meters and dropout counters update from one 30 Hz timer and redraw only their own views (verify with `Self._printChanges()` during development, removed before commit); no work on the main thread while nothing changes; timers stop when the windows are closed and when the app is off; settings saves stay debounced; the menu bar icon does not animate continuously; confirm App Nap does not stall audio threads (they are HAL threads) and that the app is idle at ≈0% CPU when nothing plays.
- [ ] **Step 6: Results.** "After" table beside the "before" table; total CPU for three speakers in 3D mode with tone matching on; memory; what was tried and reverted because it did not help. Full test suites green in release and debug; golden guard green; a 20-minute soak with 0 underruns.
- [ ] **Step 7:** Independent review (opus) of every commit of this task against the golden guard and the realtime rules.


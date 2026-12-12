# Multi-speaker sync app for macOS — design

Date: 2026-12-12. Status: awaiting approval.

## Intent

Adrián owns several speakers of different kinds and wants to use them together from his Mac as
one bespoke surround-style system. Out of the box they cannot be combined well: each kind plays
late by a different amount, so together they echo, and macOS's built-in Multi-Output Device has
no per-speaker delay, volume or role.

Use: music, videos, films, series and games.

Speakers on day one:

| Speaker | Connection | Channels |
|---|---|---|
| MacBook Air speakers | built-in | 2 |
| Dell U2724DE monitor speakers | DisplayPort | 2 |
| Harman Kardon Onyx Studio | Bluetooth | 2 |
| Creative sound bar 2.1 | Bluetooth | 2 |
| TV over HDMI (added 2026-12-12) | HDMI | 2, or more if the TV reports it |

## Goals

1. Play whatever the Mac is playing through any chosen set of output devices at once, with no
   audible echo between them.
2. Per speaker: on/off, volume, and a delay that is measured automatically and can be nudged by hand.
3. A 2D room plan. The user drags speakers and a listener marker. Positions drive what each
   speaker plays.
4. True surround sensation (added 2026-12-12 at Adrián's request). Sound is mixed as a 5.1
   channel bed (left, right, centre, bass, surround left, surround right) and each bed channel
   is steered to the real speakers nearest its direction from the listener. Stereo sources are
   upmixed into the bed. Real 5.1 sources feed the bed directly when the Mac can deliver them
   (see Real 5.1 capture).
5. Stay in sync over hours of playback, not just at start.
6. Calibration by microphone at the seat. The user picks any microphone the Mac sees
   (built-in, webcam, iPhone) and puts it at the listening seat. Calibration measures each
   speaker's delay and loudness as heard there, so the surround mix is balanced at the seat. (Added 2026-12-12 at Adrián's request.)
7. Settings survive a restart and a speaker disconnecting and reconnecting.

## Non-goals (first version)

- 7.1, Atmos and other formats beyond 5.1.
- Active "steering" upmix (detecting where each sound sits in a stereo mix and moving it). The
  stereo upmix is the simpler passive kind: it adds ambience behind the listener, it does not
  place individual sounds there. Real placement needs a real 5.1 source.
- Finding speaker positions automatically from microphones. The microphones are separate
  devices with unknown, different delays, so arrival-time differences between them cannot be
  trusted. The user places speakers on the plan by hand.
- Height (above/below). There are no height speakers; "3D" here means left/right plus front/back.
- Tone correction (equalising each speaker's frequency response).
- AirPlay speakers.
- Multiple saved rooms or profiles.
- Per-app routing, equaliser, room correction.
- Automatic background recalibration.

## Anti-goals

- Audible glitches, clicks or echo in normal playback. An app that syncs but crackles is a failure.
- Installing a system driver or kernel/audio extension.
- Leaving the Mac silent or mis-routed after the app quits or crashes.

## Constraints and known limits (told to the user, accepted)

- Bluetooth adds roughly 150–250 ms. All speakers are aligned to the slowest one, so the whole
  system is that late. Games will feel late; browser video will be out of lip sync. Players with
  an audio-offset setting (IINA, VLC) can compensate. The app shows the current total delay in
  milliseconds so the user can type it into such a player.
- Two Bluetooth speakers share one radio and may stutter. Unverified until tested on the real
  hardware. This is the first thing to test.
- Bluetooth delay wanders. The user re-runs calibration when it sounds off.
- macOS 14.2 or later (process taps). The target machine runs macOS 27.
- Some copy-protected video apps may hand the tap silence. Unverified; check during step 1 and
  report which apps are affected.
- Personal use on Adrián's own Mac. Built and run from Xcode, signed with his personal Apple
  team so the microphone and audio-capture permissions stick across rebuilds. No notarisation,
  no distribution. (Claude's call.)

## Approaches considered

| | Approach | Trade-off |
|---|---|---|
| A | Capture with a Core Audio process tap; output through one private aggregate device and let macOS do drift correction; app adds per-channel delay/gain. | Least code, no install. Little control if macOS's aggregation misbehaves with two Bluetooth devices. |
| **B (chosen)** | Same capture; the app opens each output device separately and does its own clock-drift correction, delay and mixing. | Most work and the most ways to get subtle glitches, but full control over every speaker. |
| C | BlackHole virtual device as the capture source. | Needs a third-party driver install; only useful on old macOS. |

Adrián picked B: "I want full control."

## How it works

```
apps ──▶ process tap (system mix, stereo, originals muted)
              │
              ▼
        capture callback ──▶ one ring buffer per speaker
                                   │
             ┌─────────────────────┼─────────────────────┐
             ▼                     ▼                     ▼
      speaker pipeline       speaker pipeline      speaker pipeline
      resample (drift) → delay → L/R mix + gain → device IO callback
```

### Capture

- A global stereo Core Audio process tap (`CATapDescription`, `AudioHardwareCreateProcessTap`)
  that excludes this app's own process and mutes the tapped audio at the hardware, so the
  original does not also play on the default device.
- The tap is read through a private aggregate device that contains only the tap (the standard
  way to do IO on a tap).
- Needs the system audio recording permission (`NSAudioCaptureUsageDescription`).
- The Mac's default output device is never changed. With the app off, the Mac sounds exactly as
  it did before.
- Tap and aggregate are destroyed on quit. They die with the process on a crash, which restores
  normal audio. This satisfies the "never leave the Mac silent" anti-goal.

### Output, one pipeline per speaker

- Each selected device gets its own IO callback (`AudioDeviceCreateIOProcID`) at the device's
  own sample rate.
- A lock-free single-writer single-reader ring buffer sits between capture and each device.
- **Drift correction.** Each device has its own clock. The pipeline watches its ring buffer fill
  level and steers a resampling ratio (a slow proportional-integral controller, limited to about
  ±0.5%) to hold the fill level at its target. The same resampler covers fixed rate differences
  (44.1 kHz Bluetooth against 48 kHz capture).
- **Delay.** Target fill level = base safety buffer + this speaker's added delay. Added delay =
  slowest speaker's latency − this speaker's latency + manual nudge.
- **Latency before calibration.** Use the value saved for that device UID if there is one.
  Otherwise seed from the latency Core Audio reports for the device (known to under-report on
  Bluetooth) and show the speaker as "not calibrated". (Claude's call.)
- **Re-aligning.** When the set of speakers or a latency value changes, the system delay may
  change. Fade out, re-centre the buffers, fade in (well under a second). A short dip is
  acceptable; a click is not. Ring buffers are sized for at least 1 s per device. (Claude's call.)
- **Formats.** Capture is stereo at the tap's own rate. Each pipeline resamples to its device's
  current rate and listens for rate changes, rebuilding itself when one happens.
- **Cleanup.** Every IO callback is stopped and destroyed on device removal and on quit.
- **Mix.** A 2×2 gain matrix from source L/R to the device's L/R, computed from the plan.
- No allocation, locks, logging or Swift runtime calls that can block inside audio callbacks.
- Underrun: output silence and re-centre the buffer; count it and show the count in the UI.

### Calibration

- The user picks the calibration microphone from the Mac's input devices. Default: the built-in
  microphone. Recommended: the iPhone, placed at the listening seat, because it measures what
  the listener actually hears. Bluetooth speakers' own microphones are hidden from the list.
- "Calibrate" plays a short test signal (a sweep, more robust than a click) through one speaker
  at a time via the normal pipeline with zero added delay, records it with the chosen
  microphone, and finds the arrival time by cross-correlation (Accelerate/vDSP).
- The same recording gives the speaker's loudness at the microphone (energy of the matched
  sweep). The app sets a per-speaker trim so all speakers measure equally loud, limited to
  ±12 dB. A calibrated trim replaces the plan's distance-based loudness guess for that speaker.
- One microphone per run. Microphones are not combined.
- Only differences between speakers matter, so the microphone's own latency cancels out.
- Never open a Bluetooth speaker's own microphone: that drops the speaker into low-quality
  call mode.
- Sound travel time across the room (about 3 ms per metre) is ignored. It is far smaller than
  Bluetooth's wander. The manual nudge covers it. (Claude's call.)
- A measurement with a weak correlation peak is rejected and reported ("could not hear the
  Onyx — turn it up or move closer"), keeping the previous value.
- Needs microphone permission. Normal playback is paused during calibration.

### Room plan

- A rectangle with editable width and depth in metres. Draggable markers: one per speaker and
  one for the listener. The listener faces the top of the plan.
- **Driver points.** Each device counts as two sound points, its left and right driver, placed
  either side of its marker across the line of sight to the listener. Spacing is a per-speaker
  "width" (default 0.3 m; 0 for a single-box speaker played as one point).
- **Bed directions,** as angles from straight ahead of the listener: L −30°, R +30°, C 0°,
  Ls −110°, Rs +110°. Bass (LFE) has no direction.
- **Steering.** Each bed channel goes to the two driver points nearest its direction on either
  side, shared between them by constant-power panning; if a driver sits exactly on the
  direction it takes it all. With only one device everything folds down to it. The result is one
  2×6 gain matrix per device (bed → its left and right driver).
- **Bass.** LFE goes equally to every speaker ticked "has bass" (default: the sound bar), or to
  all speakers if none is ticked.
- **Stereo upmix.** L and R pass straight through. Centre and LFE stay empty (voices stay as a
  phantom centre between the front speakers; bass stays in L and R). Surround is the difference
  signal: Ls = +0.707·(L − R), Rs = −0.707·(L − R), delayed 15 ms and softened above 7 kHz, then
  scaled by one "Surround level" slider (0 to 1). Centred sound such as voices cancels out of
  the surrounds.
- **Loudness.** Until a speaker is calibrated, gain rises with distance from the listener so far speakers are not quieter,
  capped at +6 dB. The per-speaker volume slider multiplies on top.
- Dragging updates the sound live.

### Real 5.1 capture (to verify, with fallback)

All of Adrián's devices are stereo, so apps normally hand macOS a stereo mix and the app never
sees 5.1. Possible route without installing a driver: the app creates an aggregate of the
selected devices (6 or more channels), the user sets it as the Mac's output and configures it
as 5.1 in Audio MIDI Setup; players then send real 5.1, the tap reads all six channels and
mutes the original. Unverified. Test it as a time-boxed experiment after stereo capture works.
If it fails, the app stays on the stereo upmix and reports that real 5.1 needs a virtual sound
device (a third-party install, an anti-goal today; Adrián decides then). The engine takes a
6-channel bed either way, so nothing else changes.

### App shape

- Swift, SwiftUI. Menu bar item (`MenuBarExtra`) with on/off, master volume, total delay
  readout, and "Open room…". A regular window holds the plan, the speaker list (tick, volume,
  nudge, measured delay, underrun count) and the Calibrate button.
- Device list comes from Core Audio and updates on hot-plug. A speaker that vanishes stops its
  pipeline; the rest keep playing. It resumes with its saved settings when it returns.
- Settings stored as one JSON blob in `UserDefaults`, speakers keyed by Core Audio device UID.
- **Two languages (Adrián's decision, 2026-12-12).** The sound engine is a Rust static library:
  ring buffers, resampler, drift controller, delay, mixing, and the calibration and plan maths.
  Rust is used there because code inside audio callbacks must never pause. Everything that
  touches Apple frameworks or the screen is Swift: the process tap, device listing and IO
  callbacks, microphone recording, permissions, UI, settings. They meet at a small C interface.
  Swift's audio callbacks do nothing but call into the engine.

## Testing

- Unit tests (`cargo test`) on the Rust engine, including: correlation finds a known offset in a
  synthetic noisy signal; the drift controller converges for a simulated ±200 ppm clock
  mismatch without oscillating; ring buffer wrap-around; bed steering with speakers exactly on the five
  directions, with one speaker only, and with a speaker on top of the listener; the upmix puts
  nothing in the surrounds for a centred (L = R) signal; loudness trim from
  two synthetic recordings of known level difference.
- Manual hardware checks, in this order: (1) two Bluetooth speakers at once without stutter,
  (2) calibrated click sounds like one click from all four speakers, with the iPhone microphone
  at the seat and again with the built-in microphone, (3) one hour of music with
  zero underruns and no audible drift, (4) unplug/reconnect a speaker mid-playback, (5) quit and
  force-quit restore normal Mac audio.

## Left to the builder

- Xcode project layout and how the app bundle is produced.
- Resampler quality (linear is likely not good enough for music; pick the cheapest that is clean).
- Controller constants, base safety buffer size, sweep length and level.
- Whether master volume needs its own control or the system volume keys still act on tapped
  audio — verify on the machine and do the simpler thing that works.
- Exact UI layout beyond what is stated here.

## Build order

1. Capture → one wired speaker, clean audio, clean quit.
2. Several speakers with drift correction and manual delay. Test one Bluetooth speaker alone,
   then two together; if
   they stutter, stop and report before building further.
3. Calibration: delay and loudness, with a choice of microphone.
4. Room plan driving the surround mix and loudness.
5. Persistence, hot-plug, menu bar polish.

## Changes after red-team (2026-12-12)

An independent reviewer attacked the plan. These decisions replace earlier text where they differ.

- **Timing uses Core Audio host timestamps, not buffer fill.** Each speaker plays the sound
  captured at (output time − its delay). Fill-level control would have left a random offset of
  several milliseconds after every restart, bringing the echo back.
- **Calibration measures in host time.** Test sweeps are scheduled at known host times through
  the engine; the microphone is read with a HAL IO callback on the chosen device, which gives
  host times for the recording. The sweep used for matching is generated at the microphone's rate.
- **Loudness only cuts, never boosts.** Distance balance and calibration trims reduce the nearer
  or louder speakers. Volume sliders top out at 1.0. Gains are ramped between blocks and a soft
  clip guards the output. This replaces "capped at +6 dB" and "±12 dB".
- **Steering snaps.** A bed channel within 15° of a speaker goes entirely to that speaker, to
  avoid the same sound on two devices whose timing wobbles (it would sound swishy). Sharing
  between two speakers happens only when none is close to the direction.
- **Surrounds are in phase,** with 15 ms and 22 ms delays, not opposite polarity. Surround is
  switched off when no speaker is behind the listener.
- **Base safety buffer is 60 ms,** not 30 ms.
- **Capture permission cannot be detected.** macOS gives silence, not an error. The app shows a
  hint after 5 s of pure silence.
- **Risk probes come first** (plan Task 0): two Bluetooth speakers together, the capture method,
  and cross-speaker swishing are tested before any engine code is written.
- **Built by AI agents** (Adrián's decision): one implementer and one fresh reviewer per task,
  coordinated by the main session; the app has a self-test mode so agents can check sync with
  the microphone. The owner's ears are needed at four sittings.
- **Sync target:** speakers within 5 ms of each other at the microphone (a click starts to
  sound double at about 5 ms). Whether Bluetooth can hold this is measured in Task 10.

## TV over HDMI (added 2026-12-12 at Adrián's request)

- A TV on HDMI shows up as an ordinary output device, like the Dell monitor. The app lists every
  output device the Mac sees, so no special code is needed to include it.
- TVs process sound before playing it, often adding 50–150 ms. Calibration measures this like
  any other speaker. Tip for the owner: the TV's "game" or "PC" sound mode usually shortens it.
- If the TV (or a receiver behind it) reports more than two channels, the app still feeds its
  first two. Using those extra channels as separate speakers is not in this version.
- The TV may help real 5.1: a device that reports six channels lets players send true 5.1 to
  the Mac. The plan's Task 12 experiment tries this route first when the TV is connected.
- When the TV is also the screen, the picture stays ahead of the sound by the system's total
  delay, exactly as on any other screen. Same limit, same workaround (a player with audio offset).
- Not connected at the time of writing, so nothing about this TV is verified yet.
- **Runs on macOS 15 or later** (was 14.2). Older macOS has no clean way to keep the room window
  closed at launch. The owner's Mac runs macOS 27.
- **A pause is not a fault.** The Mac sends no sound data at all while nothing plays (measured).
  The engine fades out and back in; only a gap shorter than half a second counts as a dropout.

## 3D surround simulation from stereo (added 2026-12-12 at Adrián's request)

Three modes, chosen in the app: **Stereo** (no upmix), **Ambience** (the simple passive upmix
already built) and **3D** (new, the default).

- **How 3D works.** The engine splits the stereo sound into about 500 narrow pitch bands, a
  hundred times a second. For each band it compares left and right. Sound that is the same in
  both (voices, lead instruments) is sent to the centre. Sound louder on one side stays on that
  side. Sound the two channels do not share (reverb, crowds, rain, room tone) is sent around and
  behind the listener. This is the same family of technique as Dolby Pro Logic II and DTS Neo.
- **What it gives.** Voices locked in front, a wide front stage, and a surrounding atmosphere
  behind, from any stereo source: music, YouTube, games, streaming.
- **What it cannot do.** It is an educated guess, not the film-maker's real mix. It cannot place
  one chosen sound (a helicopter) behind you unless the stereo mix already hints at it. It adds
  no height: nothing comes from above. On some music it can sound slightly "watery"; the
  strength slider turns it down.
- **Cost.** 21 thousandths of a second of extra delay for the whole system in 3D mode. Speakers
  stay aligned with each other.
- **Left out.** Splitting music into separate instruments with machine learning and placing each
  one in the room. It is far too heavy to run live on this Mac and adds seconds of delay.
  Headphone-style 3D tricks (HRTF) do not work reliably over loudspeakers in a room.

## Built-in 5.1 file player (added 2026-12-12 at Adrián's request)

- **Why.** macOS mixes every app down to stereo before the app can capture it, so real 5.1 from a
  browser or a streaming app needs the system output switched (still an open experiment). A file
  the app opens itself has no such limit.
- **What.** "Open file…" plays a film or music file. Its six channels go straight to the room
  plan's steering, so each sound comes from where the film-maker put it. Stereo files go through
  the Stereo / Ambience / 3D modes as usual.
- **Picture.** A player window shows the film, started late by exactly the speakers' total delay,
  so lips and speech match even with Bluetooth speakers.
- **Limits of the first version.** Files macOS can open (MP4, MOV, M4A and similar; not MKV; not
  copy-protected streams). Play, pause, stop; no jumping around yet. While a file plays, other Mac
  sounds use the normal output.

## Tone matching, scenes and interface (added 2026-12-12 at Adrián's request)

- **Tone matching.** During calibration the microphone also hears each speaker's tonal balance in
  ten pitch bands. The app then turns down whatever each speaker over-plays so that all speakers
  share one sound. It only ever turns bands down, never up, so nothing distorts. A band a small
  speaker cannot play at all (deep bass) is left alone rather than forced.
- **Scenes.** Film, Music, Game and Night, one click each. Film lifts speech a little. Game pauses
  Bluetooth speakers so sound is not late. Night evens out loud and quiet and cuts bass. Changing
  any setting by hand turns the scene into "Custom".
- **Interface.** Designed as a whole before it is built (see the interface design document). The
  app can save pictures of its own screens so that a reviewer can check them without anyone at the
  Mac.
- **"Lifting speech" is done by turning everything else down,** in keeping with the rule that the
  app never boosts.

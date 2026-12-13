# OpenSurround

**Turn the speakers you already own into one surround system.** A macOS menu bar app that plays the Mac's sound
through several mixed speakers at once — wired, HDMI, Bluetooth — lined up by microphone so they do not echo, and
mixed as surround from a plan of your room.

[![engine](https://github.com/cubetes/opensurround/actions/workflows/engine.yml/badge.svg)](https://github.com/cubetes/opensurround/actions/workflows/engine.yml)
![license](https://img.shields.io/badge/license-AGPL--3.0-blue)
![dependencies](https://img.shields.io/badge/dependencies-0-brightgreen)

![The room plan: four speakers around the listener, each with its role](docs/images/room.png)

> **Early version.** Every automated test passes, but the listening tests on real speakers are not finished.
> See [Status](#status) before you rely on it.

## The problem

A laptop, a monitor, a Bluetooth speaker and a sound bar each play late by a different amount: about 20 ms for
built-in speakers, over 200 ms for Bluetooth. Play them together and you hear an echo. macOS's own Multi-Output
Device has no delay, volume or role per speaker, so it cannot fix that.

## What OpenSurround does

- **Plays on any set of outputs at once.** It never changes the Mac's default output and installs no driver.
  Quit the app and the Mac sounds exactly as before.
- **Measures each speaker.** Put a microphone where you sit (an iPhone works). The app plays a quiet test sound
  on each speaker, measures how late and how loud it arrives, and delays the fast speakers to match the slowest.
- **Stays lined up for hours.** Every device has its own clock and they drift apart. Each speaker gets its own
  resampler that follows its clock.
- **Mixes surround from a room plan.** Drag the speakers and yourself on a 2D plan. Sound is mixed as 5.1 and
  each channel goes to the real speakers nearest its direction.
- **Makes surround out of stereo.** The 3D mode splits stereo into about 500 pitch bands, a hundred times a
  second. What left and right share (voices) goes to the front. What they do not share (reverb, crowds, rain)
  goes around you.
- **Tells you the total delay.** Everything waits for the slowest speaker. The menu shows the number to type
  into your video player's audio-delay setting to keep lips in sync.

<p>
  <img src="docs/images/menu.png" alt="The menu bar popover: four speakers playing, sound 309 ms late" width="300">
  <img src="docs/images/lineup.png" alt="Line-up results: three of four speakers measured, one not heard" width="470">
</p>

## How it works

```
apps ──▶ process tap (the Mac's whole mix; the original is muted)
              │
              ▼
        capture callback ──▶ upmix to 5.1 ──▶ steer by room plan
                                   │
             ┌─────────────────────┼─────────────────────┐
             ▼                     ▼                     ▼
       ring buffer            ring buffer           ring buffer
       resample (drift)       resample (drift)      resample (drift)
       delay · gain · limit   delay · gain · limit  delay · gain · limit
             ▼                     ▼                     ▼
       built-in speakers      HDMI / DisplayPort     Bluetooth
```

| Part | What | Language |
|---|---|---|
| [`engine/`](engine) | Everything that runs inside audio callbacks: ring buffers, resampler, drift tracking, upmix, steering, limiter, calibration maths, FFT. | Rust, standard library only |
| [`app/`](app) | Process tap, device input and output, microphone, and the interface. | Swift 6, SwiftUI, no packages |
| [`engine/include/engine.h`](engine/include/engine.h) | The C boundary between the two. | C header |

### Rules the code holds itself to

- **No third-party code.** No crates, no Swift packages. The FFT and the resampler are written here.
- **Audio callbacks never wait.** No allocation, no locks, no logging inside them.
- **No gain above 1.0.** Loudness is balanced by cutting, never by boosting.
- **Tested against saved output.** 139 engine tests and 277 app tests. Three golden files pin the engine's output
  sample for sample; a change that alters one sample fails.

## Build

Needs an Apple silicon Mac, macOS 15 or later, Xcode, [XcodeGen](https://github.com/yonaskolb/XcodeGen) and
[Rust](https://rustup.rs).

```bash
cd app && xcodegen && xcodebuild -scheme Surround -configuration Release build
```

The Xcode build compiles the engine itself. Before building, create `app/Local.xcconfig` with one line,
`DEVELOPMENT_TEAM = <your Apple team id>`, so macOS remembers the microphone and audio-capture permissions between
builds. That file is git-ignored.

Tests:

```bash
cargo test --release --manifest-path engine/Cargo.toml
```

```bash
cd app && xcodegen && xcodebuild test -scheme Surround -destination 'platform=macOS'
```

Pictures of every screen from sample data, with no sound: `Surround --render-ui <folder>`.

## Status

| | |
|---|---|
| Works, covered by tests | Capture, multi-device output, drift correction, microphone line-up, room plan, 5.1 steering, stereo-to-3D upmix, scenes (Film, Music, Game, Night), built-in 5.1 file player, set-up guide. |
| Not finished | Listening tests of the limiter and steering on real speakers. Long soak runs. Keyboard and VoiceOver hand tests. |
| Known limit | Two Bluetooth speakers at once share one radio and can crackle. Measured, not yet fixed. |
| Known limit | Everything is as late as the slowest speaker (150–300 ms with Bluetooth). Fine for films with an audio-delay setting; games feel late. |
| Paused | Capturing real 5.1 from other apps. Findings so far are in [`probes/RESULTS.md`](probes/RESULTS.md). |
| Not planned yet | 7.1, Atmos, AirPlay speakers, a signed download. |

The build product and its command line are still named `Surround`; on screen the app is OpenSurround.

## How it was built

This project was written by AI coding agents directed by one person, in two days. One builder per task, an
independent review after each, fix rounds until approved. The rules the agents work under are in
[`AGENTS.md`](AGENTS.md). The design, the interface spec and the plan are in
[`docs/superpowers/`](docs/superpowers).

## License

[AGPL-3.0](LICENSE). You may use, change and share it. If you share a changed version, or run one as a service,
you must share your source under the same license.

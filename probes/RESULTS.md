# Task 0 / Step 2: tap probe results

Machine: macOS 27.2, Apple M3. Probe: `probes/tap.swift`, compiled with
`swiftc -O probes/tap.swift -o <scratch>/tap-probe` (the `swift probes/tap.swift` interpreter was not tried).
Sound source during runs: a loop of `afplay Submarine.aiff` (about 1 s of sound with short gaps).
Default output at the time: HK Onyx Studio (Bluetooth, 44100 Hz). Volume and default device were not touched.

| Question | Observed | Status |
|---|---|---|
| Can own PID be translated to a process object? | Yes (e.g. object 149/150). | Confirmed by probe |
| Does a private stereo global tap (exclude self, `.mutedWhenTapped`) create? | Yes, `AudioHardwareCreateProcessTap` returned noErr. | Confirmed by probe |
| Does a tap-only private aggregate start? | Yes. Create, IOProc and Start all noErr. Fallback was not needed. | Confirmed by probe |
| Does the fallback (default output as main sub-device) also work? | Yes. Callbacks run, but the aggregate takes the output device's rate (44100) instead of 48000, so the block period becomes 11.61 ms. Tap-only is better: fixed 48000. | Confirmed by probe |
| Tap format | 48000 Hz, 2 channels, float32, 32 bits, **interleaved** (1 buffer, 2 channels per buffer, 8 bytes per frame). | Confirmed by probe |
| Aggregate nominal rate (tap only) | 48000 even while the Bluetooth output ran at 44100. | Confirmed by probe |
| Frames per callback | 512 every time (min = max = 512). | Confirmed by probe |
| Host-time step between callbacks | Tap-only: median 10.667 ms (min 10.384, max 10.726 in one run; 10.667 flat in later runs). That equals 512/48000. Fallback at 44100: 11.610 ms flat. Times come from the input timestamp `mHostTime`. | Confirmed by probe |
| Peak with sound playing | 0.3589 at the loudest. Between sounds 0.0000 to 0.0011. Real signal, not zeros. | Confirmed by probe |
| Peak with nothing playing | No data at all (see next row). | Confirmed by probe |
| Do callbacks continue when idle? | **No.** With nothing playing: 0 callbacks in 5 s and again in 4 s. While the afplay loop ran, callbacks continued at full rate through the quiet gaps (94 callbacks per second with peak 0.0000). So callbacks run while some process has an output stream open, and stop when no process outputs. The app must treat "no callbacks" as silence, not as an error. | Confirmed by probe |
| Is audio capture permission granted for this run? | Yes: real non-zero data arrived, no zeros-only run. The permission-denied case was not tested (that is Step 3 item 3). | Needs owner (denied case) |
| Mute behaviours accepted | `unmuted` (0), `muted` (1) and `mutedWhenTapped` (2) all created and read fine. Probe always passes the mode it created with and prints it. | Confirmed by probe |
| Is the original muted while tapped (`.mutedWhenTapped`)? | Cannot hear. Tap was created with mode 2 and was read for the whole run. | Needs owner's ears |
| Does sound return after clean exit? | Cleanup ran (IOProc stopped and destroyed, aggregate destroyed, tap destroyed, all status 0). Audible return not heard. | Needs owner's ears |
| Cleanup on SIGINT and SIGTERM | Both: probe stops early, runs the same cleanup, exit code 0. HAL lists 0 probe aggregates afterwards. | Confirmed by probe |
| After `kill -9`: orphan aggregate or tap left in HAL? | No. `--list` after kill -9 shows 0 probe aggregates and 0 taps (private ones go away with the process). Audible return not heard. | Orphans: confirmed by probe. Sound return: needs owner's ears |
| Do the system volume keys change the tapped level? | Not tested (cannot press keys, must not change volume). | Needs owner |

## Things to carry into Task 8

- Use a tap-only private aggregate with `kAudioAggregateDeviceTapAutoStartKey` and a tap entry with drift compensation true. It works with no sub-device.
- Tap data is 48 kHz stereo interleaved float32 in 512-frame blocks. Do not assume the output device's rate.
- `inInputTime.mHostTime` is present on every callback and steady.
- No callbacks at all means nothing is playing. Do not read it as "permission denied". Permission-denied should show as callbacks full of zeros while something plays (not tested).
- Own PID translated fine here even though the probe had no audio output of its own.

## Not tested / limits

- One short run per case (4 to 10 s), one sound type, one output device (Bluetooth).
- Probe prints the peak of the first buffer only, which is the only buffer (the tap has 1 buffer).
- The compiler warns about `getProp<T>` using `CFString`; harmless for this probe.

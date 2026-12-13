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

## 5.1 capture experiment (2026-12-12)

PARTIAL: stopped early because the owner had to restart the Mac. Probe: `probes/tap51.swift`, built with
`swiftc -O probes/tap51.swift -o <scratch>/tap51`, run from the scratch dir. Test file: `channel-id.caf`
(6 ch, 48 kHz, layout 5.1 L R C LFE Ls Rs; second k = 440 Hz at 0.25 only in channel k). Every playback was
`afplay -v 0.05` (so a full tone reads 0.0125 in the tap), every tap `.mutedWhenTapped`.

Original defaults (recorded before anything else): default output = **HK Onyx Studio**, system output = **HK Onyx Studio**.
Outputs present: HK Onyx Studio (Bluetooth, 2 ch, 44100), DELL U2724DE (DisplayPort, 2 ch, 48000),
MacBook Air Speakers (built-in, 2 ch, 48000). No aggregate devices existed before the run.

Tables below: peak per channel over the middle of each second (s+0.25 to s+0.75) unless noted.

### Step A: baseline, default output untouched (DONE)

`tap51 --baseline`. `CATapDescription(excludingProcesses: [self], deviceUID: <HK UID>, stream: 0)` creates
(status 0; mixdown=false, exclusive=true). Tap format **44100 Hz, 2 ch** float32 interleaved: the device-stream
tap takes the stream's own rate and channel count (the stereo mixdown tap is always 48000). afplay
downmixes the 6-ch file itself to the 2-ch device: L to ch1, R to ch2, C to both at -3 dB (0.0088).
This run used whole-second buckets (before the mid-second fix), so seconds 3 to 6 are smeared and LFE / Ls / Rs
placement in stereo is not cleanly read. Not re-run.

### Step B: software 4-channel device (DONE with 4 channels, not 6)

`tap51 --aggregate-test`. Only two outputs share a sample rate (48000); including the 44100 Bluetooth speaker
would have changed its rate, which is not allowed. So "Surround 5.1 Test" = MacBook Air Speakers (clock) +
DELL, a public aggregate without the `stacked` key: **2 output streams of 2 ch = 4 ch**, no volume or mute
control. Preferred layout: set by tag (`Quadraphonic`) fails `!siz` (561211770); set by 4 channel
descriptions succeeds and reads back `[L R Ls Rs]`. Default output switched only for the ~6.5 s of each
playback, then restored (system output stayed HK the whole time).

- A device-stream tap covers **one stream only**: tap on stream 0 gives 2 ch (L and R; C at -3 dB in both).
- **One tap per stream, several taps in one private reader aggregate works**: 2 taps, reader shows 2 input streams, 4 discrete channels.

2 taps (streams 0 and 1), t=0 = signal onset:

| file second (source ch) | ch1 | ch2 | ch3 | ch4 |
|---|---|---|---|---|
| 0 (L)   | 0.0125 | 0      | 0      | 0      |
| 1 (R)   | 0      | 0.0125 | 0      | 0      |
| 2 (C)   | 0.0088 | 0.0088 | 0      | 0      |
| 3 (LFE) | 0      | 0      | 0      | 0      |
| 4 (Ls)  | 0      | 0      | 0.0125 | 0      |
| 5 (Rs)  | 0      | 0      | 0      | 0.0125 |

So afplay renders to the device's preferred layout (C folded into L/R, LFE dropped because quad has none),
and the tap delivers each device channel separately with no mixdown. Sub-device layouts and rates unchanged
afterwards (48000, 48000).

### Step C: per-process taps of afplay, default output untouched (DONE)

| variant | result |
|---|---|
| C1 `stereoMixdownOfProcesses:[afplay]` | 48000 Hz, 2 ch |
| C2 `processes:[afplay], deviceUID: HK, stream: 0` (mixdown=false) | 44100 Hz, 2 ch (the device stream's format) |
| C3 stereo-mixdown description with `isMixdown = false`, no device | create returns status 0 but tap object id 0: no tap, no data |

With a stereo default output, afplay itself has already folded the 6 channels to 2 before any tap sees them.
There is no tap form that gets the pre-downmix channels: the channel count is decided by the output device.

### Step D: recipe and behaviour on default switch (PARTLY DONE)

`tap51 --aggregate-test --late-switch`: afplay started while HK was default (an extra muted tap on HK
read it), default switched to the test device 1.5 s later. The **running afplay moved to the new device
mid-playback**: the HK tap went silent and the aggregate taps carried the rest, again with Ls/Rs in
ch3/ch4 (t=0 = launch, so seconds are about 1 s late from afplay start-up). Volume keys: the aggregate has
**no volume or mute control** (properties absent), so system volume keys cannot change its level (not
pressed, not observed on screen). NOT DONE: other apps (AVFoundation players, browsers) following the switch.

### Step E: HDMI / receiver with 6+ channels (DONE: none connected)

No output with 6 or more channels is listed.

### NOT DONE

- A true 6-channel software device (needs a third 48000 Hz output, or the owner's OK to run the Bluetooth speaker at 48000). So C and LFE discrete capture is not shown.
- Clean mid-second re-run of the Step A table.
- Behaviour of other apps on default switch; owner listening checks.

### Provisional conclusion (4 channels proven, 6 not yet)

1. Works with conditions: a device-stream tap delivers discrete channels, one tap per output stream, several taps read in one private aggregate.
2. Does not work with a stereo default output: the source app downmixes before the tap; no tap form avoids that.
3. Condition: the default output must itself be a multichannel device whose preferred layout includes the wanted channels (5.1 needs 6 ch incl. C and LFE).

Recommended recipe (provisional): when "5.1 source" is on, create a public aggregate of real outputs at one
sample rate (or a virtual 6-ch device), set its preferred layout by channel descriptions (L R C LFE Ls Rs;
the tag form failed), record and make it default, tap each output stream with
`CATapDescription(excludingProcesses:deviceUID:stream:)` muted-when-tapped into one private reader aggregate,
and on off/quit/crash restore the default first, then destroy the device.

Open risks: needs 3 stereo outputs at the same rate (only 2 here); a public device left behind after a
hard crash (needs a restore-on-launch step); no volume keys while active; running apps jump devices
when the default changes; LFE/C handling by real players (not afplay) unknown; mutedWhenTapped not checked by ear.

## Two Bluetooth outputs: IOProc timestamps (task 19, 2026-12-13) — NOT MEASURED

Probe: `probes/btclock.swift` (`swiftc -O probes/btclock.swift -o <scratch>/btclock`; `btclock --list`, then
`btclock --seconds 150 --out <dir>` for every Bluetooth output at once, or `--only <name>` for one). Silent: writes
zeros; per callback it records host now, output mHostTime, mSampleTime, mRateScalar, frames and inNow into
preallocated arrays, CSV after stop. No device setting is written; inputs are turned off for its own IOProc only.

- Two-speaker run: not possible. At 01:29 only HK Onyx Studio was connected (Creative Stage Air V2 paired, not connected).
- One-speaker control: no data. Every IOProc started from the agent shell got **0 callbacks** (HK Onyx and MacBook
  speakers; a 10-line probe; a signed .app bundle; `open`; outside the sandbox; and Surround's own `--run-seconds`).
  coreaudiod ran the IO context (sample time advanced, TCC allowed). Earlier in the session the headless app did get
  callbacks; the owner had been idle about 10 minutes. Re-run with the owner active at the Mac.
- From the coreaudiod log instead (22:00–24:00, 2026-12-12): with two links, runs at x1.1 last median 0.86 s
  (max 1.70), runs at x0.9 median 0.68 s (max 1.15); off nominal 41 % of the time; largest swing of the summed
  (m−1)·dt within 3 s: 135 ms (film), 195 ms (whole). Summed over 67 min the x1.1 runs win by 19.4 s (+0.48 %), which
  a bounded queue cannot do if the multiplier were the HAL-visible clock: what reaches our timestamps is still unknown.

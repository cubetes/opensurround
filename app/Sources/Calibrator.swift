import CoreAudio
import Foundation

struct CalibrationResult: Sendable {
    let uid: String
    let latencyMs: Float?   // nil = not heard
    let levelDb: Float?
    var bandDb: [Float]? = nil          // ten octave bands, NaN where not measured; nil = no band data
    var tone: Calibrator.Tone? = nil    // the matched curve for this speaker; nil when it has no band data
}

enum CalibrationError: LocalizedError {
    case silentMicrophone, droppedAudio, noUsableAudio, lateFeed

    var errorDescription: String? {
        switch self {
        case .silentMicrophone: "Check it’s allowed in System Settings › Privacy & Security › Microphone, or choose another microphone."
        case .droppedAudio: "Try again. If it keeps happening, choose another microphone."
        case .noUsableAudio: "Choose another microphone and try again."
        case .lateFeed: "It couldn’t play the test sound in time. Close heavy apps and try again."
        }
    }

    /// What `--calibrate` and `--selftest` print on stderr: unchanged since before the interface work (design §6.4).
    var cliText: String {
        switch self {
        case .silentMicrophone: "The microphone recorded only silence. Allow microphone access in System Settings, or pick another microphone."
        case .droppedAudio: "The microphone dropped audio — try again."
        case .noUsableAudio: "The microphone gave no usable audio — try another microphone."
        case .lateFeed: "The test sound could not be prepared in time — try again."
        }
    }
}

/// Where a calibration run is. `playing` and `measuring` carry the index into the run's speaker list.
enum CalibrationPhase: Sendable, Equatable {
    case preparing, playing(Int), measuring(Int)

    /// The progress line the command-line tools and the old status text show; nil for a phase that never had one.
    func text(of count: Int) -> String? {
        switch self {
        case .preparing: "Playing test sounds…"
        case .playing: nil
        case .measuring(let k): "Measuring speaker \(k + 1) of \(count)…"
        }
    }
}

/// Measures each speaker's latency, loudness and tone: one sweep per speaker at a known host time, one recording.
struct Calibrator {
    /// Added delay on every slot during the run; it absorbs feeder jitter so playback timing is exact.
    static let addedMs = 300.0
    /// The engine's sweep peaks at 0.5; this plays it at 0.25 of full scale.
    static let sweepGain: Float = 0.5
    static let second: UInt64 = 1_000_000_000

    static func run(engine: OpaquePointer, captureRate: Double, mic: AudioDevice,
                    speakers: [(uid: String, slot: UInt32)], progress: @Sendable (CalibrationPhase) -> Void) async throws -> [CalibrationResult] {
        let input = try MicInput(device: mic)
        for s in speakers {
            engine_set_delay_ms(engine, s.slot, Float(addedMs))
            engine_set_eq(engine, s.slot, SpeakerSettings.flatEq)   // the bands must be measured without the old correction
        }
        let plan = schedule(speakers: speakers.count)
        let clips = zip(speakers, plan.stamps).map { (slot: $0.slot, offsetNs: $1) }
        progress(.preparing)
        var playingSlot: UInt32?
        let rec = try await playAndRecord(captureRate: captureRate, mic: input, clips: clips, recordUntilNs: plan.recordUntilNs) { block, frames, stampNs, slot in
            if playingSlot != slot, let k = clips.firstIndex(where: { $0.slot == slot }) { playingSlot = slot; progress(.playing(k)) }
            engine_push_solo(engine, slot, block, frames, stampNs)
        }
        try checkPresent(speakers.map(\.uid))
        let micSweep = sweep(rate: input.sampleRate)
        var found: [(latencyMs: Float, levelDb: Float, bandDb: [Float]?)?] = []
        for k in speakers.indices {
            try Task.checkCancellation()
            progress(.measuring(k))
            found.append(measureLatency(samples: rec.samples, startHostNs: rec.startHostNs, micRate: input.sampleRate,
                                        micLatencyMs: mic.inputLatencyMs, sweep: micSweep,
                                        departureNs: departureNs(stampNs: rec.t0 + clips[k].offsetNs, addedMs: addedMs)))
        }
        let latencies = lifted(found.map { $0?.latencyMs })
        let tones = matchTone(found.map { $0?.bandDb })
        return speakers.indices.map {
            CalibrationResult(uid: speakers[$0].uid, latencyMs: latencies[$0], levelDb: found[$0]?.levelDb,
                              bandDb: found[$0]?.bandDb, tone: tones[$0])
        }
    }

    // MARK: timing arithmetic (pure)

    /// Calibration schedule after t0: sweep stamps, and how long to record so the last window fits with room to spare.
    static func schedule(speakers n: Int) -> (stamps: [UInt64], recordUntilNs: UInt64) {
        let stamps = (0..<n).map { sweepStampNs(t0: 0, k: $0) }
        return (stamps, recordUntilNs(lastWindow: window(departureNs: departureNs(stampNs: stamps.last ?? 0, addedMs: addedMs))))
    }

    /// The engine's sweep is 0.8 s long.
    static let sweepNs: UInt64 = 8 * second / 10

    // lean: latency above about 1.1 s spills into the next speaker's window; lengthen the slot if AirPlay-class speakers are added.
    /// Where to look for a sweep that leaves at `departureNs`: 0.1 s before to 1.9 s after. The whole 0.8 s sweep must
    /// fit, so latencies up to 1.1 s are measurable (a slower speaker counts as not heard); the next sweep leaves 2 s
    /// after, never inside the window. The 0.1 s lead is also the noise the band measurement listens to first.
    static func window(departureNs: UInt64) -> (fromNs: UInt64, lengthNs: UInt64) {
        (departureNs - second / 10, 2 * second)
    }

    /// Records 0.5 s past the last window's end: the last callback lags acquisition by its buffer plus the input
    /// latency, which is large for Bluetooth microphones.
    static func recordUntilNs(lastWindow w: (fromNs: UInt64, lengthNs: UInt64)) -> UInt64 { w.fromNs + w.lengthNs + second / 2 }

    /// Capture stamp of sweep `k`: one second after `t0`, then every `spacingNs`.
    static func sweepStampNs(t0: UInt64, k: Int, spacingNs: UInt64 = 2 * second) -> UInt64 {
        t0 + second + UInt64(k) * spacingNs
    }

    /// When a block stamped `stampNs` leaves the engine: stamp + base delay + added delay.
    static func departureNs(stampNs: UInt64, addedMs: Double) -> UInt64 {
        stampNs + UInt64(((engine_base_ms() + addedMs) * 1e6).rounded())
    }

    /// When the sound reached the microphone (recording start + delay in samples − the mic's own input latency)
    /// minus `referenceNs`, in ms. May be negative.
    // lean: trusts the device's reported input latency, which may be wrong (Bluetooth/Continuity microphones);
    // calibrate all speakers in one run for best alignment, as the error is then the same for every speaker.
    static func offsetMs(recordingStartNs: UInt64, delaySamples: Double, micRate: Double, micLatencyMs: Double,
                         referenceNs: UInt64) -> Double {
        (Double(Int64(bitPattern: recordingStartNs &- referenceNs)) + delaySamples / micRate * 1e9) / 1e6 - micLatencyMs
    }

    /// Arrival minus departure in ms with the mic latency removed; nil (not heard) unless the raw value (mic latency
    /// still in) is within 0...2000. May be negative when the mic's reported latency is overstated: `lifted` fixes that.
    static func latencyMs(recordingStartNs: UInt64, delaySamples: Double, micRate: Double, micLatencyMs: Double,
                          departureNs: UInt64) -> Float? {
        let raw = offsetMs(recordingStartNs: recordingStartNs, delaySamples: delaySamples, micRate: micRate,
                           micLatencyMs: 0, referenceNs: departureNs)
        return raw.isFinite && (0...2000).contains(raw) ? Float(raw - micLatencyMs) : nil
    }

    /// One run's latencies, shifted up together so the smallest is at least 0; their differences are kept.
    static func lifted(_ latencies: [Float?]) -> [Float?] {
        let lift = max(0, -(latencies.compactMap { $0 }.min() ?? 0))
        return latencies.map { $0.map { $0 + lift } }
    }

    /// Sample indices covering `lengthNs` from `fromNs`; nil unless the whole window is inside the recording.
    static func sliceRange(fromNs: UInt64, lengthNs: UInt64, recordingStartNs: UInt64, rate: Double, count: Int) -> Range<Int>? {
        let start = Double(Int64(bitPattern: fromNs &- recordingStartNs)) * rate / 1e9
        guard start.isFinite, rate > 0, start.rounded() >= 0 else { return nil }
        let lo = Int(start.rounded()), n = Int((Double(lengthNs) * rate / 1e9).rounded())
        return lo + n <= count ? lo..<(lo + n) : nil
    }

    /// One speaker's latency (ms, may be negative before `lifted`), level and band levels, searched in `window`.
    /// nil = not heard. Bands are measured only for a speaker that was heard, from the same recording.
    static func measureLatency(samples: [Float], startHostNs: UInt64, micRate: Double, micLatencyMs: Double, sweep: [Float],
                               departureNs: UInt64) -> (latencyMs: Float, levelDb: Float, bandDb: [Float]?)? {
        let w = window(departureNs: departureNs)
        guard let range = sliceRange(fromNs: w.fromNs, lengthNs: w.lengthNs, recordingStartNs: startHostNs,
                                     rate: micRate, count: samples.count),
              let m = measure(samples, range: range, sweep: sweep),
              let ms = latencyMs(recordingStartNs: startHostNs, delaySamples: m.delay, micRate: micRate,
                                 micLatencyMs: micLatencyMs, departureNs: departureNs) else { return nil }
        return (ms, m.levelDb, bandResponse(samples, range: range, delay: m.delay, micRate: micRate))
    }

    // MARK: tone

    /// Recorded seconds the band measurement needs before the sweep, as room noise. The engine wants at least 60 ms
    /// and uses up to 0.2 s.
    static let preRollSeconds = 0.1

    /// The slice for `engine_band_response`: `range` (the one the sweep was found in), moved earlier if needed so at
    /// least `preRollSeconds` of real recording come before the sweep, which starts at `delay` samples from the
    /// recording start. Returns the slice and the delay relative to it; nil if the recording does not go back that far
    /// (zeros are never added). Normally nothing moves: the window starts 0.1 s before the departure and a sweep heard
    /// has arrived at or after it, so the lead is already 0.1 s.
    static func bandSlice(range: Range<Int>, delay: Double, rate: Double) -> (range: Range<Int>, delay: Double)? {
        guard delay.isFinite, rate > 0, delay >= Double(range.lowerBound) else { return nil }
        let start = min(range.lowerBound, Int(delay.rounded(.down)) - Int((preRollSeconds * rate).rounded(.up)))
        guard start >= 0 else { return nil }
        return (start..<range.upperBound, delay - Double(start))
    }

    /// The level of the ten bands of the sweep heard at `delay` (from the recording start), NaN for a band not measured;
    /// nil when no band was measured or there was not enough lead.
    static func bandResponse(_ samples: [Float], range: Range<Int>, delay: Double, micRate: Double) -> [Float]? {
        guard let s = bandSlice(range: range, delay: delay, rate: micRate), s.range.upperBound <= samples.count else { return nil }
        var db = [Float](repeating: 0, count: SpeakerSettings.eqBands), valid = [UInt8](repeating: 0, count: SpeakerSettings.eqBands)
        let n = samples.withUnsafeBufferPointer {
            engine_band_response($0.baseAddress! + s.range.lowerBound, UInt32(s.range.count), micRate, s.delay, &db, &valid)
        }
        return n == 0 ? nil : zip(db, valid).map { $1 != 0 && $0.isFinite ? $0 : .nan }
    }

    /// One speaker's tone from a run: the ten cuts, its mid-band level (nil = unknown) and what the cuts take off it.
    struct Tone: Equatable, Sendable { let eqDb: [Float]; let midLevelDb: Float?; let lossDb: Float }

    /// Matches the speakers that have band data to a common tone; nil for the others.
    static func matchTone(_ bands: [[Float]?]) -> [Tone?] {
        let have = bands.indices.filter { bands[$0]?.count == SpeakerSettings.eqBands }
        let n = have.count
        guard n > 0, n <= 8 else { return bands.map { _ in nil } }
        let db = have.flatMap { bands[$0]!.map { $0.isFinite ? $0 : 0 } }
        let valid = have.flatMap { bands[$0]!.map { UInt8($0.isFinite ? 1 : 0) } }
        var gains = [Float](repeating: 0, count: n * SpeakerSettings.eqBands)
        var level = [Float](repeating: .nan, count: n), loss = [Float](repeating: 0, count: n)
        engine_match_gains(db, valid, UInt32(n), &gains, &level, &loss)
        var tones = [Tone?](repeating: nil, count: bands.count)
        for (j, i) in have.enumerated() {
            let g = SpeakerSettings.cleanedEq(Array(gains[j * SpeakerSettings.eqBands..<(j + 1) * SpeakerSettings.eqBands]))
            tones[i] = Tone(eqDb: g, midLevelDb: level[j].isFinite ? level[j] : nil, lossDb: loss[j].isFinite ? min(loss[j], 0) : 0)
        }
        return tones
    }

    /// The level loudness trims start from: the mid-band level, minus what tone matching cuts from it when it is on.
    /// Where the mid band is unknown (or stale: a speaker heard without band data), the sweep's own level, still less
    /// the kept cuts when matching is on.
    static func trimLevel(measured: Float?, mid: Float?, loss: Float?, matchTone: Bool) -> Float? {
        let cut = matchTone ? min(loss ?? 0, 0) : 0
        if let mid, mid.isFinite { return mid + cut }
        return measured.map { $0 + cut }
    }

    /// Feeder block `k` (`buffer.count / 2` frames, stereo): its stamp, the latest host time it may be pushed, and
    /// the clip whose window it is in. Fills `buffer` so each clip's sweep starts at frame `starts[clip]`, stamped
    /// `t0 + starts[clip] / rate`. Windows switch 0.25 s before a sweep, so always in silence.
    static func feedBlock(_ k: Int, t0: UInt64, rate: Double, starts: [Int], sweep: [Float], into buffer: inout [Float])
        -> (stampNs: UInt64, latestPushNs: UInt64, clip: Int) {
        let frames = buffer.count / 2, first = k * frames
        let clip = starts.lastIndex { first >= $0 - Int(rate / 4) } ?? 0
        for i in 0..<frames {
            let f = first + i - (starts.isEmpty ? 0 : starts[clip])
            let v = f >= 0 && f < sweep.count ? sweep[f] : 0
            buffer[2 * i] = v
            buffer[2 * i + 1] = v
        }
        let stamp = t0 + UInt64((Double(first) * 1e9 / rate).rounded())
        return (stamp, stamp - second / 10, clip)
    }

    /// Cut-only level trims for the speakers that have a level, by UID.
    static func trimsDb(levels: [String: Float]) -> [String: Float] {
        let heard = levels.sorted { $0.key < $1.key }
        var trims = [Float](repeating: 0, count: heard.count)
        engine_trims_db(heard.map(\.value), heard.count, &trims)
        return Dictionary(uniqueKeysWithValues: zip(heard.map(\.key), trims))
    }

    // MARK: shared with SelfTest

    /// The engine's sweep at `rate`; empty for a rate it rejects.
    static func sweep(rate: Double) -> [Float] {
        let n = engine_sweep(Float(rate), nil, 0)
        var s = [Float](repeating: 0, count: n)
        _ = engine_sweep(Float(rate), &s, n)
        return s
    }

    /// The sweep's delay in samples from the recording start, and its level, within `range`; nil if not found.
    static func measure(_ samples: [Float], range: Range<Int>, sweep: [Float]) -> (delay: Double, levelDb: Float)? {
        guard !sweep.isEmpty, range.count >= sweep.count else { return nil }
        var delay: Float = 0, level: Float = 0
        // lean: engine_measure blocks this pool thread for about a second; move it to its own thread if that ever stalls the app.
        let found = samples.withUnsafeBufferPointer {
            engine_measure($0.baseAddress! + range.lowerBound, range.count, sweep, sweep.count, &delay, &level)
        }
        return found ? (Double(range.lowerBound) + Double(delay), level) : nil
    }

    /// Throws `deviceGone` for the first UID that is no longer an output.
    static func checkPresent(_ uids: [String]) throws {
        let present = Set(AudioDevices().outputs().map(\.uid))
        if let gone = uids.first(where: { !present.contains($0) }) { throw AudioError.deviceGone(gone) }
    }

    /// Records `mic` while handing the engine 10 ms blocks of silence with the sweep at each clip's stamp
    /// (`t0` + offset), each pushed 230–250 ms before its stamp; throws `lateFeed` if one goes in under 100 ms
    /// before it. `push(block, frames, stampNs, slot)` gets the slot whose window the block is in.
    static func playAndRecord(captureRate: Double, mic: MicInput, clips: [(slot: UInt32, offsetNs: UInt64)],
                              recordUntilNs: UInt64, push: (UnsafePointer<Float>, Int, UInt64, UInt32) -> Void) async throws
        -> (samples: [Float], startHostNs: UInt64, t0: UInt64) {
        guard !clips.isEmpty, captureRate > 0 else { return ([], 0, 0) }
        let lead = 3 * second / 10
        let t0 = hostNanos(mach_absolute_time()) + lead
        async let recording = mic.record(seconds: Double(lead + recordUntilNs) / 1e9)

        let playback = sweep(rate: captureRate).map { $0 * sweepGain }
        let block = max(1, Int((captureRate / 100).rounded()))
        let starts = clips.map { Int((Double($0.offsetNs) * captureRate / 1e9).rounded()) }
        let total = starts.last! + playback.count + Int(captureRate / 2)   // half a second of silence after the last sweep
        var buffer = [Float](repeating: 0, count: block * 2)
        var k = 0
        while k * block < total {
            let now = hostNanos(mach_absolute_time())
            while k * block < total {
                let b = feedBlock(k, t0: t0, rate: captureRate, starts: starts, sweep: playback, into: &buffer)
                guard b.stampNs < now + lead - second / 20 else { break }
                guard now <= b.latestPushNs else { throw CalibrationError.lateFeed }
                buffer.withUnsafeBufferPointer { push($0.baseAddress!, block, b.stampNs, clips[b.clip].slot) }
                k += 1
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let r = try await recording
        guard r.samples.contains(where: { $0 != 0 }) else { throw CalibrationError.silentMicrophone }
        return (r.samples, r.startHostNs, t0)
    }
}

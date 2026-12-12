import CoreAudio
import Foundation

struct CalibrationResult: Sendable { let uid: String; let latencyMs: Float?; let levelDb: Float? }   // nil = not heard

enum CalibrationError: LocalizedError {
    case silentMicrophone

    var errorDescription: String? {
        "The microphone recorded only silence. Allow microphone access in System Settings, or pick another microphone."
    }
}

/// Measures each speaker's latency and loudness: one sweep per speaker at a known host time, one recording.
struct Calibrator {
    /// Added delay on every slot during the run; it absorbs feeder jitter so playback timing is exact.
    static let addedMs = 300.0
    /// The engine's sweep peaks at 0.5; this plays it at 0.25 of full scale.
    static let sweepGain: Float = 0.5
    static let second: UInt64 = 1_000_000_000

    static func run(engine: OpaquePointer, captureRate: Double, mic: AudioDevice,
                    speakers: [(uid: String, slot: UInt32)], progress: @Sendable (String) -> Void) async throws -> [CalibrationResult] {
        let input = try MicInput(device: mic)
        for s in speakers { engine_set_delay_ms(engine, s.slot, Float(addedMs)) }
        let clips = speakers.indices.map { (slot: speakers[$0].slot, offsetNs: sweepStampNs(t0: 0, k: $0)) }
        progress("Playing test sounds…")
        let lastLeaves = departureNs(stampNs: clips.last?.offsetNs ?? 0, addedMs: addedMs)   // after t0
        let rec = try await playAndRecord(captureRate: captureRate, mic: input, clips: clips,
                                          recordUntilNs: lastLeaves + 2 * second) {
            engine_push_solo(engine, $3, $0, $1, $2)
        }
        try checkPresent(speakers.map(\.uid))
        let micSweep = sweep(rate: input.sampleRate)
        var results: [CalibrationResult] = []
        for (k, s) in speakers.enumerated() {
            try Task.checkCancellation()
            progress("Measuring speaker \(k + 1) of \(speakers.count)…")
            let leaves = departureNs(stampNs: rec.t0 + clips[k].offsetNs, addedMs: addedMs)
            // From 0.1 s before the sweep leaves to 1.9 s after: latencies up to 1.4 s, never the next sweep.
            let range = sliceRange(fromNs: leaves - second / 10, lengthNs: 2 * second, recordingStartNs: rec.startHostNs,
                                   rate: input.sampleRate, count: rec.samples.count)
            let m = measure(rec.samples, range: range, sweep: micSweep)
            let latency = m.flatMap { latencyMs(recordingStartNs: rec.startHostNs, delaySamples: $0.delay,
                                                micRate: input.sampleRate, departureNs: leaves) }
            results.append(CalibrationResult(uid: s.uid, latencyMs: latency, levelDb: latency == nil ? nil : m?.levelDb))
        }
        return results
    }

    // MARK: timing arithmetic (pure)

    /// Capture stamp of sweep `k`: one second after `t0`, then every `spacingNs`.
    static func sweepStampNs(t0: UInt64, k: Int, spacingNs: UInt64 = 2 * second) -> UInt64 {
        t0 + second + UInt64(k) * spacingNs
    }

    /// When a block stamped `stampNs` leaves the engine: stamp + base delay + added delay.
    static func departureNs(stampNs: UInt64, addedMs: Double) -> UInt64 {
        stampNs + UInt64(((engine_base_ms() + addedMs) * 1e6).rounded())
    }

    /// Arrival (recording start + delay in samples) minus `referenceNs`, in ms. May be negative.
    static func offsetMs(recordingStartNs: UInt64, delaySamples: Double, micRate: Double, referenceNs: UInt64) -> Double {
        (Double(Int64(bitPattern: recordingStartNs &- referenceNs)) + delaySamples / micRate * 1e9) / 1e6
    }

    /// Arrival minus departure in ms; nil (not heard) unless it is within 0...2000.
    static func latencyMs(recordingStartNs: UInt64, delaySamples: Double, micRate: Double, departureNs: UInt64) -> Float? {
        let ms = offsetMs(recordingStartNs: recordingStartNs, delaySamples: delaySamples, micRate: micRate, referenceNs: departureNs)
        return ms.isFinite && (0...2000).contains(ms) ? Float(ms) : nil
    }

    /// Sample indices covering `lengthNs` from `fromNs`, clipped to the recording.
    static func sliceRange(fromNs: UInt64, lengthNs: UInt64, recordingStartNs: UInt64, rate: Double, count: Int) -> Range<Int> {
        let start = Double(Int64(bitPattern: fromNs &- recordingStartNs)) * rate / 1e9
        guard start.isFinite, rate > 0 else { return 0..<0 }
        let lo = min(max(Int(start.rounded()), 0), count)
        let hi = min(max(Int((start + Double(lengthNs) * rate / 1e9).rounded()), lo), count)
        return lo..<hi
    }

    /// Cut-only level trims over the speakers that were heard, by UID.
    static func trimsDb(_ results: [CalibrationResult]) -> [String: Float] {
        let heard = results.compactMap { r in r.levelDb.map { (r.uid, $0) } }
        var trims = [Float](repeating: 0, count: heard.count)
        engine_trims_db(heard.map(\.1), heard.count, &trims)
        return Dictionary(zip(heard.map(\.0), trims), uniquingKeysWith: { a, _ in a })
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
    /// (`t0` + offset), each pushed 230–250 ms before its stamp. `push(block, frames, stampNs, slot)` gets the slot
    /// whose window the block is in; windows switch 0.25 s before a sweep, so always in silence.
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
        let total = starts.last! + Int(captureRate)   // one second of silence after the last sweep
        let quarter = Int(captureRate / 4)
        var buffer = [Float](repeating: 0, count: block * 2)
        var frame = 0, clip = 0
        while frame < total {
            let pushUntil = hostNanos(mach_absolute_time()) + lead - second / 20
            while frame < total {
                let ns = t0 + UInt64((Double(frame) * 1e9 / captureRate).rounded())
                guard ns < pushUntil else { break }
                while clip + 1 < starts.count, frame >= starts[clip + 1] - quarter { clip += 1 }
                for i in 0..<block {
                    let f = frame + i - starts[clip]
                    let v = f >= 0 && f < playback.count ? playback[f] : 0
                    buffer[2 * i] = v
                    buffer[2 * i + 1] = v
                }
                buffer.withUnsafeBufferPointer { push($0.baseAddress!, block, ns, clips[clip].slot) }
                frame += block
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let r = try await recording
        guard r.samples.contains(where: { $0 != 0 }) else { throw CalibrationError.silentMicrophone }
        return (r.samples, r.startHostNs, t0)
    }
}

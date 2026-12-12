import Foundation

struct SelfTestReport: Sendable {
    struct Speaker: Sendable { let uid: String; let heard: Int; let meanOffsetMs: Double?; let spreadMs: Double?; let underruns: UInt64 }
    let speakers: [Speaker]
    let clicks: Int                  // per speaker
    let maxMutualOffsetMs: Double?   // nil with one speaker, or if a speaker was never heard

    /// Every click heard, no underruns, and (with two or more speakers) means within 5 ms of each other.
    var passed: Bool {
        !speakers.isEmpty && speakers.allSatisfy { $0.heard == clicks && $0.underruns == 0 }
            && (speakers.count == 1 || maxMutualOffsetMs.map { $0 <= 5 } == true)
    }
}

/// Plays eight sweeps per speaker (1.5 s apart) through the normal aligned path and checks they arrive together.
enum SelfTest {
    static let clicks = 8
    static let bedChannels = [0, 1, 2, 4, 5]   // L R C Ls Rs; the bass stays empty

    /// Factor for the bed so no driver's sum over `bedChannels` (all fed the same sweep) exceeds 0.5; at most 1.
    /// lean: judged on the sum, not the real sweep peak; measure the peak if this ever hides a quiet speaker.
    static func bedScale(_ matrices: [[Float]]) -> Float {
        let sums = matrices.flatMap { m in [0, 6].map { row in bedChannels.reduce(0) { $0 + (m.count == 12 ? m[row + $1] : 0) } } }
        let top = sums.max() ?? 0
        return top > 0.5 ? 0.5 / top : 1
    }

    /// `speakers` latencies come from a calibration just before. Sets the mixing; the caller restores it.
    /// `matrices` (one per speaker) puts the room plan's mix in play: the sweep goes to every bed channel but the bass
    /// so every speaker has something to play; nil is plain stereo.
    static func run(engine: OpaquePointer, captureRate: Double, mic: AudioDevice,
                    speakers: [(uid: String, slot: UInt32, latencyMs: Double)], matrices: [[Float]]? = nil,
                    progress: @Sendable (String) -> Void) async throws -> SelfTestReport {
        let input = try MicInput(device: mic)
        // Nudge 0 and volume 1: this checks alignment only.
        let bedGain = matrices.map(bedScale) ?? 1
        let matrix = { (i: Int) in matrices?[i] ?? AppModel.passThrough(volume: 1) }
        let mix = applyMixing(engine: engine, speakers: speakers.enumerated().map {
            (slot: $1.slot, latencyMs: $1.latencyMs, nudgeMs: 0, matrix: matrix($0))
        })   // flat tone: this checks alignment only
        let before = speakers.map { engine_underruns(engine, $0.slot) }
        // Aligned, every speaker's sound arrives at stamp + total delay.
        let arrival = UInt64((mix.totalMs * 1e6).rounded())
        let plan = schedule(speakers: speakers.count, arrivalNs: arrival)
        let clips = plan.stamps.enumerated().map { (slot: speakers[$0 / clicks].slot, offsetNs: $1) }
        var current: UInt32?
        progress("Playing \(clips.count) test sounds…")
        let rec = try await Calibrator.playAndRecord(captureRate: captureRate, mic: input, clips: clips,
                                                     recordUntilNs: plan.recordUntilNs) { p, n, ns, slot in
            if slot != current {   // only the window's speaker plays; the switch lands in silence
                for (i, s) in speakers.enumerated() {
                    engine_set_matrix(engine, s.slot, s.slot == slot ? matrix(i) : AppModel.passThrough(volume: 0))
                }
                current = slot
            }
            if matrices == nil { engine_push_stereo(engine, p, n, ns); return }
            var bed = [Float](repeating: 0, count: n * 6)   // mono sweep on L R C Ls Rs
            for f in 0..<n { for c in bedChannels { bed[f * 6 + c] = p[f * 2] * bedGain } }
            engine_push_bed(engine, bed, n, ns)
        }
        let underruns = zip(speakers, before).map { engine_underruns(engine, $0.slot) &- $1 }
        try Calibrator.checkPresent(speakers.map(\.uid))
        progress("Measuring…")
        let micSweep = Calibrator.sweep(rate: input.sampleRate)
        var offsets = [[Double]](repeating: [], count: speakers.count)
        for (c, clip) in clips.enumerated() {
            try Task.checkCancellation()
            let expected = rec.t0 + clip.offsetNs + arrival
            let w = window(expectedNs: expected)
            guard let range = Calibrator.sliceRange(fromNs: w.fromNs, lengthNs: w.lengthNs,
                                                    recordingStartNs: rec.startHostNs, rate: input.sampleRate,
                                                    count: rec.samples.count),
                  let m = Calibrator.measure(rec.samples, range: range, sweep: micSweep) else { continue }
            offsets[c / clicks].append(Calibrator.offsetMs(recordingStartNs: rec.startHostNs, delaySamples: m.delay,
                                                           micRate: input.sampleRate, micLatencyMs: mic.inputLatencyMs,
                                                           referenceNs: expected))
        }
        return summary(uids: speakers.map(\.uid), offsetsMs: offsets, underruns: underruns, clicks: clicks)
    }

    /// Time between sweeps: the 0.8 s sweep plus room for the lag search, with the next window starting after this one ends.
    static let spacingNs = 3 * Calibrator.second / 2

    /// Self-test schedule after t0: `clicks` sweeps per speaker, one every 1.5 s, and how long to record.
    static func schedule(speakers n: Int, arrivalNs: UInt64) -> (stamps: [UInt64], recordUntilNs: UInt64) {
        let stamps = (0..<n * clicks).map { Calibrator.sweepStampNs(t0: 0, k: $0, spacingNs: spacingNs) }
        return (stamps, Calibrator.recordUntilNs(lastWindow: window(expectedNs: (stamps.last ?? 0) + arrivalNs)))
    }

    /// Where to look for a sweep expected at `expectedNs`: from 0.2 s before, 1.4 s long (the whole 0.8 s sweep, found
    /// anywhere from 0.2 s early to 0.4 s late, so the window ends 1.2 s after; the next sweep's window starts 1.3 s after).
    static func window(expectedNs: UInt64) -> (fromNs: UInt64, lengthNs: UInt64) {
        (expectedNs - Calibrator.second / 5, Calibrator.sweepNs + 3 * Calibrator.second / 5)
    }

    /// Mean and spread (max − min) of each speaker's heard offsets; the largest gap between speakers' means.
    static func summary(uids: [String], offsetsMs: [[Double]], underruns: [UInt64], clicks: Int) -> SelfTestReport {
        let speakers = zip(uids, zip(offsetsMs, underruns)).map { uid, v in
            let (o, u) = v
            return SelfTestReport.Speaker(uid: uid, heard: o.count, meanOffsetMs: o.isEmpty ? nil : o.reduce(0, +) / Double(o.count),
                                          spreadMs: o.isEmpty ? nil : o.max()! - o.min()!, underruns: u)
        }
        let means = speakers.compactMap(\.meanOffsetMs)
        let mutual = means.count == speakers.count && means.count >= 2 ? means.max()! - means.min()! : nil
        return SelfTestReport(speakers: speakers, clicks: clicks, maxMutualOffsetMs: mutual)
    }
}

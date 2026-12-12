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

/// Plays eight sweeps per speaker through the normal aligned path and checks they arrive together.
enum SelfTest {
    static let clicks = 8

    /// `speakers` latencies come from a calibration just before. Sets the mixing; the caller restores it.
    /// `matrices` (one per speaker) puts the room plan's mix in play: the sweep goes to every bed channel but the bass
    /// so every speaker has something to play; nil is plain stereo.
    static func run(engine: OpaquePointer, captureRate: Double, mic: AudioDevice,
                    speakers: [(uid: String, slot: UInt32, latencyMs: Double)], matrices: [[Float]]? = nil,
                    progress: @Sendable (String) -> Void) async throws -> SelfTestReport {
        let input = try MicInput(device: mic)
        // Nudge 0 and volume 1: this checks alignment only.
        let matrix = { (i: Int) in matrices?[i] ?? AppModel.passThrough(volume: 1) }
        let mix = applyMixing(engine: engine, speakers: speakers.enumerated().map {
            (slot: $1.slot, latencyMs: $1.latencyMs, nudgeMs: 0, matrix: matrix($0))
        })
        let before = speakers.map { engine_underruns(engine, $0.slot) }
        let second = Calibrator.second
        let clips = (0..<speakers.count * clicks).map {
            (slot: speakers[$0 / clicks].slot, offsetNs: Calibrator.sweepStampNs(t0: 0, k: $0, spacingNs: second))
        }
        // Aligned, every speaker's sound arrives at stamp + total delay.
        let arrival = UInt64((mix.totalMs * 1e6).rounded())
        var current: UInt32?
        progress("Playing \(clips.count) test sounds…")
        let rec = try await Calibrator.playAndRecord(captureRate: captureRate, mic: input, clips: clips,
                                                     recordUntilNs: (clips.last?.offsetNs ?? 0) + arrival + second) { p, n, ns, slot in
            if slot != current {   // only the window's speaker plays; the switch lands in silence
                for (i, s) in speakers.enumerated() {
                    engine_set_matrix(engine, s.slot, s.slot == slot ? matrix(i) : AppModel.passThrough(volume: 0))
                }
                current = slot
            }
            if matrices == nil { engine_push_stereo(engine, p, n, ns); return }
            var bed = [Float](repeating: 0, count: n * 6)   // mono sweep on L R C Ls Rs
            for f in 0..<n { for c in [0, 1, 2, 4, 5] { bed[f * 6 + c] = p[f * 2] } }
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
            // 0.2 s either side of the expected arrival.
            guard let range = Calibrator.sliceRange(fromNs: expected - second / 5, lengthNs: 9 * second / 10,
                                                    recordingStartNs: rec.startHostNs, rate: input.sampleRate,
                                                    count: rec.samples.count),
                  let m = Calibrator.measure(rec.samples, range: range, sweep: micSweep) else { continue }
            offsets[c / clicks].append(Calibrator.offsetMs(recordingStartNs: rec.startHostNs, delaySamples: m.delay,
                                                           micRate: input.sampleRate, micLatencyMs: mic.inputLatencyMs,
                                                           referenceNs: expected))
        }
        return summary(uids: speakers.map(\.uid), offsetsMs: offsets, underruns: underruns, clicks: clicks)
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

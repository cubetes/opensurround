import Foundation
import Testing
@testable import Surround

@MainActor
struct AppModelTests {
    @Test func modelUnderTestsDoesNotTouchDefaultsOrAudio() {
        #expect(isUnitTestHost)
        let defaults = UserDefaults.standard
        let sentinelKey = "surround-test-sentinel-\(UUID().uuidString)"
        defaults.set("untouched", forKey: sentinelKey)
        defer { defaults.removeObject(forKey: sentinelKey) }
        let savedBefore = defaults.data(forKey: "settings")

        let model = AppModel()
        #expect(model.settings == Settings())
        model.settings.running = true
        if let device = model.devices.first { model.settings.speakers[device.uid] = SpeakerSettings(enabled: true) }

        #expect(!model.isRunning)
        #expect(defaults.data(forKey: "settings") == savedBefore)
        #expect(defaults.string(forKey: sentinelKey) == "untouched")
    }
}

struct StartRetryTests {
    private let failed = AppModel.StartAttempt(running: true, rates: ["dell": 48000])

    @Test func sameInputsAfterFailureDoNotRetry() {
        #expect(!AppModel.shouldRetry(lastFailed: failed, now: failed))
    }

    @Test func changedInputsRetry() {
        #expect(AppModel.shouldRetry(lastFailed: failed, now: .init(running: true, rates: ["dell": 48000, "mac": 48000])))
        #expect(AppModel.shouldRetry(lastFailed: failed, now: .init(running: true, rates: [:])))
        #expect(AppModel.shouldRetry(lastFailed: failed, now: .init(running: true, rates: ["dell": 44100])))
    }

    @Test func runningOffThenOnRetries() {
        // Turning running off clears the failure (apply sets it to nil); on again starts from nothing.
        #expect(AppModel.shouldRetry(lastFailed: failed, now: .init(running: false, rates: ["dell": 48000])))
        #expect(AppModel.shouldRetry(lastFailed: nil, now: failed))
    }
}

struct DelayTests {
    private func expect(_ a: [Double], _ b: [Double]) {
        #expect(a.count == b.count && zip(a, b).allSatisfy { abs($0 - $1) < 0.001 }, "\(a) vs \(b)")
    }

    @Test func equalLatenciesAddNothing() {
        expect(AppModel.delays(latenciesMs: [50, 50, 50], nudgesMs: [0, 0, 0]).addedMs, [0, 0, 0])
    }

    @Test func fastSpeakerWaitsForSlowOne() {
        let r = AppModel.delays(latenciesMs: [20, 180], nudgesMs: [0, 0])
        expect(r.addedMs, [160, 0])
        #expect(abs(r.totalMs - (engine_base_ms() + 180)) < 0.001)
    }

    @Test func positiveNudgeDelaysOnlyThatSpeaker() {
        let r = AppModel.delays(latenciesMs: [20, 180], nudgesMs: [0, 40])
        expect(r.addedMs, [160, 40])
        #expect(abs(r.totalMs - (engine_base_ms() + 220)) < 0.001)
    }

    @Test func totalCountsAPositiveNudge() {
        let r = AppModel.delays(latenciesMs: [20], nudgesMs: [300])
        expect(r.addedMs, [300])
        #expect(abs(r.totalMs - (engine_base_ms() + 320)) < 0.001)
    }

    @Test func nudgeIsClampedAndBadNumbersAreHarmless() {
        expect(AppModel.delays(latenciesMs: [0, 0, 0, 0], nudgesMs: [1e30, -1e30, .nan, .infinity]).addedMs,
               [400, 0, 100, 100])   // nudges 300, -100, 0, 0 (non-finite = 0); lifted by 100
        let r = AppModel.delays(latenciesMs: [.nan, .infinity, -5], nudgesMs: [0, 0, 0])
        expect(r.addedMs, [0, 0, 0])
        #expect(r.totalMs == engine_base_ms())
    }

    @Test func hugeLatencyIsCapped() {
        let r = AppModel.delays(latenciesMs: [1e30, 0], nudgesMs: [0, 0])
        expect(r.addedMs, [0, 2000])
        #expect(abs(r.totalMs - (engine_base_ms() + 2000)) < 0.001)
    }

    @Test func volumeIsClamped() {
        #expect(AppModel.clampedVolume(2) == 1 && AppModel.clampedVolume(-1) == 0)
        #expect(AppModel.clampedVolume(.nan) == 0 && AppModel.clampedVolume(0.4) == 0.4)
    }

    @Test func negativeNudgeOnSlowestLiftsOthersEqually() {
        let r = AppModel.delays(latenciesMs: [20, 180], nudgesMs: [0, -50])
        expect(r.addedMs, [210, 0])
        #expect(abs(r.totalMs - (engine_base_ms() + 230)) < 0.001)
    }

    @Test func noSpeakersIsJustTheBase() {
        let r = AppModel.delays(latenciesMs: [], nudgesMs: [])
        #expect(r.addedMs.isEmpty && r.totalMs == engine_base_ms())
    }
}

struct CalibrationTimingTests {
    @Test func scheduleIsOneSecondInThenEveryTwo() {
        #expect(Calibrator.sweepStampNs(t0: 5_000_000_000, k: 0) == 6_000_000_000)
        #expect(Calibrator.sweepStampNs(t0: 5_000_000_000, k: 2) == 10_000_000_000)
        #expect(Calibrator.sweepStampNs(t0: 0, k: 3, spacingNs: 1_000_000_000) == 4_000_000_000)
    }

    @Test func departureIsStampPlusBasePlusAdded() {
        let base = UInt64((engine_base_ms() * 1e6).rounded())
        #expect(Calibrator.departureNs(stampNs: 6_000_000_000, addedMs: 300) == 6_000_000_000 + base + 300_000_000)
    }

    @Test func latencyWorkedExample() throws {
        // Recording starts at 10.000 s; the sweep leaves at 10.500 s and is found 26,400 samples in at 48 kHz
        // (0.550 s), so it arrived at 10.550 s: 50 ms latency.
        let ms = try #require(Calibrator.latencyMs(recordingStartNs: 10_000_000_000, delaySamples: 26_400, micRate: 48_000,
                                                   departureNs: 10_500_000_000))
        #expect(abs(ms - 50) < 0.001)
        let frac = try #require(Calibrator.latencyMs(recordingStartNs: 10_000_000_000, delaySamples: 26_424.5, micRate: 48_000,
                                                     departureNs: 10_500_000_000))
        #expect(abs(frac - 50.5104) < 0.001)   // sub-sample delays keep their fraction
    }

    @Test func impossibleLatenciesAreNotHeard() {
        // Arrived before it left: negative.
        #expect(Calibrator.latencyMs(recordingStartNs: 10_000_000_000, delaySamples: 4_800, micRate: 48_000,
                                     departureNs: 10_500_000_000) == nil)
        // Over 2 s.
        #expect(Calibrator.latencyMs(recordingStartNs: 10_000_000_000, delaySamples: 48_000 * 3, micRate: 48_000,
                                     departureNs: 10_500_000_000) == nil)
        #expect(Calibrator.latencyMs(recordingStartNs: 0, delaySamples: .nan, micRate: 48_000, departureNs: 0) == nil)
        #expect(Calibrator.latencyMs(recordingStartNs: 0, delaySamples: 10, micRate: 0, departureNs: 0) == nil)
        // The self-test offset itself may be negative.
        #expect(abs(Calibrator.offsetMs(recordingStartNs: 10_000_000_000, delaySamples: 4_800, micRate: 48_000,
                                        referenceNs: 10_500_000_000) + 400) < 0.001)
    }

    @Test func sliceIsClippedToTheRecording() {
        // 0.1 s after the recording start, 0.5 s long, at 48 kHz.
        #expect(Calibrator.sliceRange(fromNs: 1_100_000_000, lengthNs: 500_000_000, recordingStartNs: 1_000_000_000,
                                      rate: 48_000, count: 100_000) == 4_800..<28_800)
        // Starts before the recording, ends past it.
        #expect(Calibrator.sliceRange(fromNs: 900_000_000, lengthNs: 500_000_000, recordingStartNs: 1_000_000_000,
                                      rate: 48_000, count: 10_000) == 0..<10_000)
        #expect(Calibrator.sliceRange(fromNs: 0, lengthNs: 1, recordingStartNs: 0, rate: 0, count: 10).isEmpty)
    }

    @Test func trimsCutOnlyAndSkipUnheard() {
        let trims = Calibrator.trimsDb([CalibrationResult(uid: "a", latencyMs: 10, levelDb: -20),
                                        CalibrationResult(uid: "b", latencyMs: nil, levelDb: nil),
                                        CalibrationResult(uid: "c", latencyMs: 30, levelDb: -26)])
        #expect(trims == ["a": -6, "c": 0])
    }

    @Test func loudnessIsVolumeTimesTrimNeverAboveOne() {
        #expect(AppModel.loudness(volume: 0.8, trimDb: nil) == 0.8)
        #expect(abs(AppModel.loudness(volume: 1, trimDb: -6) - 0.5012) < 0.001)
        #expect(AppModel.loudness(volume: 1, trimDb: 6) == 1)    // a positive trim never boosts
        #expect(AppModel.loudness(volume: 3, trimDb: 0) == 1)
    }

    @Test func selfTestSummary() {
        let r = SelfTest.summary(uids: ["a", "b"], offsetsMs: [[1, 2, 3], [-1, -1]], underruns: [0, 0])
        #expect(r.speakers.map(\.meanOffsetMs) == [2, -1] && r.speakers.map(\.spreadMs) == [2, 0])
        #expect(r.maxMutualOffsetMs == 3 && r.passed)
        #expect(!SelfTest.summary(uids: ["a", "b"], offsetsMs: [[0], [6]], underruns: [0, 0]).passed)
        #expect(!SelfTest.summary(uids: ["a"], offsetsMs: [[0]], underruns: [1]).passed)
        let unheard = SelfTest.summary(uids: ["a", "b"], offsetsMs: [[0], []], underruns: [0, 0])
        #expect(unheard.maxMutualOffsetMs == nil && !unheard.passed)
    }
}

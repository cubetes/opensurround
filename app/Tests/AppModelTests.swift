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

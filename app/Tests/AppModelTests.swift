import CoreAudio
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

struct StartRetryExpiryTests {
    private let failed = AppModel.StartAttempt(running: true, rates: ["dell": 48000])

    @Test func presentSpeakerIsRetriedAfterFiveSeconds() {
        #expect(!AppModel.shouldRetry(lastFailed: failed, now: failed, secondsSinceFailure: 4.9, retries: 0))
        #expect(AppModel.shouldRetry(lastFailed: failed, now: failed, secondsSinceFailure: 5, retries: 0))
    }

    @Test func retriesStopAfterSixUntilInputsChange() {
        #expect(AppModel.shouldRetry(lastFailed: failed, now: failed, secondsSinceFailure: 60, retries: 5))
        #expect(!AppModel.shouldRetry(lastFailed: failed, now: failed, secondsSinceFailure: 60, retries: 6))
        #expect(AppModel.shouldRetry(lastFailed: failed, now: .init(running: true, rates: ["dell": 44100]), secondsSinceFailure: 0, retries: 6))
    }

    @Test func nothingPresentIsNeverRetriedByTime() {
        let none = AppModel.StartAttempt(running: true, rates: [:])
        #expect(!AppModel.shouldRetry(lastFailed: none, now: none, secondsSinceFailure: 600, retries: 0))
    }
}

struct NoSpeakerMessageTests {
    @Test func tickedButAllAbsentSaysDisconnected() {
        #expect(AppModel.noSpeakerText(ticked: ["dell"], present: ["mac"]) == "Your speakers are disconnected.")
        #expect(AppModel.noSpeakerText(ticked: ["dell"], present: []) == AppModel.disconnectedMessage)
    }

    @Test func nothingTickedKeepsTheOriginalMessage() {
        #expect(AppModel.noSpeakerText(ticked: [], present: ["mac"]) == AppModel.noSpeakerMessage)
        #expect(AppModel.noSpeakerText(ticked: [], present: []) == AppModel.noSpeakerMessage)
    }

    @Test func waitingMessageNamesTheApps() {
        #expect(AppModel.waitingText(["Spotify"]) == "Waiting for Spotify to play.")
        #expect(AppModel.waitingText(["Spotify", "Music"]) == "Waiting for Spotify or Music to play.")
    }
}

struct CaptureAppTests {
    private func p(_ id: UInt32, _ pid: pid_t, _ bundle: String) -> AudioProcess { AudioProcess(id: id, pid: pid, bundleID: bundle) }
    private var list: [AudioProcess] {
        [p(10, 100, "com.spotify.client"), p(11, 101, "com.spotify.client.helper"), p(12, 102, "com.spotifyx.other"),
         p(13, 103, "com.apple.Music"), p(14, 104, ""), p(15, 999, "local.surround")]
    }

    @Test func exactAndDottedPrefixMatch() {
        #expect(SystemTap.matches("com.spotify.client", chosen: ["com.spotify.client"]))
        #expect(SystemTap.matches("com.spotify.client.helper", chosen: ["com.spotify.client"]))
        #expect(SystemTap.matches("com.spotify.client.helper.gpu", chosen: ["com.spotify.client"]))
    }

    @Test func prefixNeedsADot() {
        #expect(!SystemTap.matches("com.spotifyx.other", chosen: ["com.spotify"]))
        #expect(!SystemTap.matches("com.spotify", chosen: ["com.spotify.client"]))
        #expect(!SystemTap.matches("", chosen: ["com.spotify.client"]))
    }

    @Test func selectsEveryProcessOfTheChosenApps() {
        #expect(SystemTap.select(list, chosen: ["com.spotify.client"], ownPID: 999) == [10, 11])
        #expect(SystemTap.select(list, chosen: ["com.spotify.client", "com.apple.Music"], ownPID: 999) == [10, 11, 13])
        #expect(SystemTap.select(list, chosen: ["no.such.app"], ownPID: 999).isEmpty)
    }

    @Test func emptyChoiceIsAllButOurOwnProcess() {
        #expect(SystemTap.select(list, chosen: [], ownPID: 999) == [10, 11, 12, 13, 14])
    }

    @Test func ourOwnProcessIsNeverChosen() {
        #expect(SystemTap.select(list, chosen: ["local.surround"], ownPID: 999).isEmpty)
    }

    @Test func scopeFollowsTheChoice() {
        #expect(SystemTap.scope(chosen: [], processes: list, ownPID: 999) == .everything)
        #expect(SystemTap.scope(chosen: [], processes: [], ownPID: 999) == .everything)
        #expect(SystemTap.scope(chosen: ["com.spotify.client"], processes: list, ownPID: 999) == .processes([10, 11]))
        #expect(SystemTap.scope(chosen: ["com.spotify.client"], processes: [], ownPID: 999) == .waiting)
    }

    @Test func rebuildOnlyWhenTheMatchedSetChanges() {
        let s = SystemTap.scope(chosen: ["com.spotify.client"], processes: list, ownPID: 999)
        // An unrelated app starting changes the process list but not the matched set.
        let more = list + [p(16, 105, "com.example.new")]
        #expect(!SystemTap.shouldRebuild(current: s, wanted: SystemTap.scope(chosen: ["com.spotify.client"], processes: more, ownPID: 999)))
        // A new Spotify helper joins: rebuild.
        let helper = list + [p(17, 106, "com.spotify.client.helper")]
        #expect(SystemTap.shouldRebuild(current: s, wanted: SystemTap.scope(chosen: ["com.spotify.client"], processes: helper, ownPID: 999)))
        // The app quits: waiting, no tap.
        #expect(SystemTap.shouldRebuild(current: s, wanted: .waiting))
        #expect(!SystemTap.shouldRebuild(current: .waiting, wanted: .waiting))
        #expect(SystemTap.shouldRebuild(current: nil, wanted: .waiting))
        // Everything never depends on the list.
        #expect(!SystemTap.shouldRebuild(current: .everything, wanted: .everything))
        #expect(SystemTap.shouldRebuild(current: .everything, wanted: s))
    }

    @Test func helpersCountAsTheirApp() {
        let apps: Set<String> = ["com.google.Chrome", "com.spotify.client"]
        let found = SystemTap.appIDs(of: ["com.google.Chrome.helper", "com.google.Chrome", "com.spotify.client.helper", "com.apple.audiomxd"]) {
            apps.contains($0)
        }
        #expect(found == ["com.google.Chrome", "com.spotify.client"])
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

    @Test func recordingOutlastsTheLastWindowByHalfASecond() {
        let half: UInt64 = 500_000_000
        // Calibration, 3 speakers: stamps 1, 3, 5 s; the last window ends 1.9 s after the last sweep leaves.
        let c = Calibrator.schedule(speakers: 3)
        #expect(c.stamps == [1_000_000_000, 3_000_000_000, 5_000_000_000])
        let lastLeaves = Calibrator.departureNs(stampNs: 5_000_000_000, addedMs: Calibrator.addedMs)
        let w = Calibrator.window(departureNs: lastLeaves)
        #expect(w.fromNs + w.lengthNs == lastLeaves + 1_900_000_000)
        #expect(c.recordUntilNs >= w.fromNs + w.lengthNs + half)
        // Self-test, 2 speakers × 8 clicks, one every 1.5 s (was 1 s: the sweep is 0.8 s now, was 0.5 s),
        // arriving 400 ms after their stamps. The last stamp is 1 s + 15 × 1.5 s.
        let t = SelfTest.schedule(speakers: 2, arrivalNs: 400_000_000)
        #expect(t.stamps.count == 16 && t.stamps.last == 23_500_000_000)
        let sw = SelfTest.window(expectedNs: 23_900_000_000)
        #expect(sw.fromNs + sw.lengthNs == 25_100_000_000)   // was 0.9 s long, ending 0.7 s after
        #expect(t.recordUntilNs >= sw.fromNs + sw.lengthNs + half)
    }

    @Test func theSweepIsTheLengthTheWindowsAssume() {
        for rate in [44_100.0, 48_000.0] {
            #expect(Double(Calibrator.sweep(rate: rate).count) == rate * 0.8)
        }
        #expect(Calibrator.sweepNs == 800_000_000)
    }

    @Test func calibrationWindowHoldsTheWholeSweepUpToTheStatedLatency() {
        let departure: UInt64 = 10_000_000_000
        let w = Calibrator.window(departureNs: departure)
        let end = w.fromNs + w.lengthNs
        // Latency 1.1 s: the 0.8 s sweep arrives 11.1 s .. 11.9 s, inside the window (ends 11.9 s).
        #expect(departure + 1_100_000_000 + Calibrator.sweepNs <= end)
        #expect(departure + 1_200_000_000 + Calibrator.sweepNs > end)
        // The next speaker's sweep leaves 2 s later, after this window.
        #expect(end <= departure + 2 * Calibrator.second)
    }

    @Test func selfTestWindowHoldsTheWholeSweepAndNeverTheNeighbours() {
        let expected: UInt64 = 20_000_000_000, spacing = SelfTest.spacingNs
        #expect(spacing >= 3 * Calibrator.second / 2)
        let w = SelfTest.window(expectedNs: expected)
        #expect(w.lengthNs >= 12 * Calibrator.second / 10)
        let end = w.fromNs + w.lengthNs
        // Aligned (0 ms), 0.2 s early and 0.4 s late sweeps fit entirely; 0.5 s late does not.
        #expect(expected + Calibrator.sweepNs <= end && expected - 200_000_000 >= w.fromNs)
        #expect(expected + 400_000_000 + Calibrator.sweepNs <= end)
        #expect(expected + 500_000_000 + Calibrator.sweepNs > end)
        // The previous sweep ends before the window starts; the next one arrives after it ends.
        #expect(expected - spacing + 400_000_000 + Calibrator.sweepNs <= w.fromNs)
        #expect(expected + spacing - 200_000_000 >= end)
    }

    @Test func overstatedMicLatencyLiftsTheWholeRun() {
        // Raw [38, 180] ms with a reported 51 ms mic: corrected [−13, 129], lifted together to [0, 142].
        #expect(Calibrator.lifted([38 - 51, 180 - 51]) == [0, 142])
        // Raw [100, 250]: corrected [49, 199], nothing negative, no shift.
        #expect(Calibrator.lifted([100 - 51, 250 - 51]) == [49, 199])
        // Not heard stays not heard and does not set the shift.
        #expect(Calibrator.lifted([-5, nil, 10]) == [0, nil, 15])
        #expect(Calibrator.lifted([]).isEmpty)
    }

    @Test func departureIsStampPlusBasePlusAdded() {
        let base = UInt64((engine_base_ms() * 1e6).rounded())
        #expect(Calibrator.departureNs(stampNs: 6_000_000_000, addedMs: 300) == 6_000_000_000 + base + 300_000_000)
    }

    @Test func latencyWorkedExample() throws {
        // Recording starts at 10.000 s; the sweep leaves at 10.500 s and is found 26,400 samples in at 48 kHz
        // (0.550 s), so it arrived at 10.550 s: 50 ms latency.
        let ms = try #require(Calibrator.latencyMs(recordingStartNs: 10_000_000_000, delaySamples: 26_400, micRate: 48_000,
                                                   micLatencyMs: 0, departureNs: 10_500_000_000))
        #expect(abs(ms - 50) < 0.001)
        let frac = try #require(Calibrator.latencyMs(recordingStartNs: 10_000_000_000, delaySamples: 26_424.5, micRate: 48_000,
                                                     micLatencyMs: 0, departureNs: 10_500_000_000))
        #expect(abs(frac - 50.5104) < 0.001)   // sub-sample delays keep their fraction
        // A microphone that reports 12.5 ms of input latency heard it that much later than it arrived.
        let corrected = try #require(Calibrator.latencyMs(recordingStartNs: 10_000_000_000, delaySamples: 26_400, micRate: 48_000,
                                                          micLatencyMs: 12.5, departureNs: 10_500_000_000))
        #expect(abs(corrected - 37.5) < 0.001)
    }

    @Test func impossibleLatenciesAreNotHeard() {
        // Arrived before it left: negative.
        #expect(Calibrator.latencyMs(recordingStartNs: 10_000_000_000, delaySamples: 4_800, micRate: 48_000,
                                     micLatencyMs: 0, departureNs: 10_500_000_000) == nil)
        // Over 2 s.
        #expect(Calibrator.latencyMs(recordingStartNs: 10_000_000_000, delaySamples: 48_000 * 3, micRate: 48_000,
                                     micLatencyMs: 0, departureNs: 10_500_000_000) == nil)
        #expect(Calibrator.latencyMs(recordingStartNs: 0, delaySamples: .nan, micRate: 48_000, micLatencyMs: 0, departureNs: 0) == nil)
        #expect(Calibrator.latencyMs(recordingStartNs: 0, delaySamples: 10, micRate: 0, micLatencyMs: 0, departureNs: 0) == nil)
        // The check applies to the raw value: 1 ms raw minus 3 ms of (overstated) mic latency is still heard, at −2 ms,
        // for `lifted` to shift with the rest of its run.
        let overstated = Calibrator.latencyMs(recordingStartNs: 10_000_000_000, delaySamples: 24_048, micRate: 48_000,
                                              micLatencyMs: 3, departureNs: 10_500_000_000)
        #expect(overstated.map { abs($0 + 2) < 0.001 } == true)
        // The self-test offset itself may be negative.
        #expect(abs(Calibrator.offsetMs(recordingStartNs: 10_000_000_000, delaySamples: 4_800, micRate: 48_000,
                                        micLatencyMs: 0, referenceNs: 10_500_000_000) + 400) < 0.001)
    }

    @Test func sliceMustFitInTheRecording() {
        // 0.1 s after the recording start, 0.5 s long, at 48 kHz.
        #expect(Calibrator.sliceRange(fromNs: 1_100_000_000, lengthNs: 500_000_000, recordingStartNs: 1_000_000_000,
                                      rate: 48_000, count: 100_000) == 4_800..<28_800)
        // Starts before the recording, or ends past it: cut short, so not measured.
        #expect(Calibrator.sliceRange(fromNs: 900_000_000, lengthNs: 500_000_000, recordingStartNs: 1_000_000_000,
                                      rate: 48_000, count: 100_000) == nil)
        #expect(Calibrator.sliceRange(fromNs: 1_100_000_000, lengthNs: 500_000_000, recordingStartNs: 1_000_000_000,
                                      rate: 48_000, count: 28_799) == nil)
        #expect(Calibrator.sliceRange(fromNs: 0, lengthNs: 1, recordingStartNs: 0, rate: 0, count: 10) == nil)
    }

    @Test func feederPlacesTheSweepAtItsStamp() {
        // 44.1 kHz: 441-frame blocks. Clip 0's sweep starts 100 frames into block 100; clip 1 starts at 2 s.
        let rate = 44_100.0, t0: UInt64 = 1_000_000_000
        let starts = [44_100 + 100, 88_200], sweep: [Float] = [1, 2, 3]
        var buffer = [Float](repeating: 9, count: 441 * 2)
        let b = Calibrator.feedBlock(100, t0: t0, rate: rate, starts: starts, sweep: sweep, into: &buffer)
        #expect(b.stampNs == 2_000_000_000 && b.latestPushNs == 1_900_000_000 && b.clip == 0)
        #expect(buffer[198] == 0 && buffer[199] == 0)                      // frame 99: silence
        #expect(buffer[200] == 1 && buffer[201] == 1 && buffer[202] == 2)  // frame 100 = stamp t0 + 44,200 / rate
        #expect(buffer[206] == 0)                                          // after the sweep: silence
        // The window switches 0.25 s (11,025 frames) before clip 1: block 175 starts at frame 77,175.
        #expect(Calibrator.feedBlock(174, t0: t0, rate: rate, starts: starts, sweep: sweep, into: &buffer).clip == 0)
        let c = Calibrator.feedBlock(175, t0: t0, rate: rate, starts: starts, sweep: sweep, into: &buffer)
        #expect(c.clip == 1 && buffer.allSatisfy { $0 == 0 })
        #expect(c.stampNs == t0 + 1_750_000_000)
    }

    @Test func measuresASyntheticRecording() throws {
        // Capture at 48 kHz: speaker 1's sweep is stamped t0 + 3 s and leaves 360 ms later.
        let captureRate = 48_000.0, micRate = 44_100.0, t0: UInt64 = 5_000_000_000
        let starts = [Int((Double(Calibrator.sweepStampNs(t0: 0, k: 1)) * captureRate / 1e9).rounded())]
        var buffer = [Float](repeating: 0, count: 480 * 2)
        let b = Calibrator.feedBlock(starts[0] / 480, t0: t0, rate: captureRate, starts: starts, sweep: [1], into: &buffer)
        #expect(buffer[0] == 1)   // the block holding the sweep's first frame
        let departure = Calibrator.departureNs(stampNs: b.stampNs, addedMs: Calibrator.addedMs)

        // The 44.1 kHz recording starts at 5.2 s: low noise, then the mic-rate sweep at a known sample.
        let recordingStart: UInt64 = 5_200_000_000, at = 141_098, micLatencyMs = 2.0
        var seed: UInt32 = 1
        var samples = (0..<230_000).map { _ in
            seed = seed &* 1_664_525 &+ 1_013_904_223
            return (Float(seed >> 8) / Float(1 << 24) - 0.5) * 0.002
        }
        let sweep = Calibrator.sweep(rate: micRate)
        for (i, v) in sweep.enumerated() { samples[at + i] += 0.1 * v }
        let expected = Double(at) / micRate * 1000 - Double(departure - recordingStart) / 1e6 - micLatencyMs   // 37.5 ms

        let m = try #require(Calibrator.measureLatency(samples: samples, startHostNs: recordingStart, micRate: micRate,
                                                       micLatencyMs: micLatencyMs, sweep: sweep, departureNs: departure))
        #expect(abs(Double(m.latencyMs) - expected) < 0.1, "\(m.latencyMs) vs \(expected)")
        // The same recording cut before the window ends is not measured.
        #expect(Calibrator.measureLatency(samples: Array(samples.prefix(200_000)), startHostNs: recordingStart, micRate: micRate,
                                          micLatencyMs: micLatencyMs, sweep: sweep, departureNs: departure) == nil)
    }

    @Test func trimsCutOnlyAndSkipUnheard() {
        // Speakers without a level ("b") are simply not in the dictionary; it takes levels, not results, so the stored
        // levels can be re-trimmed when tone matching is switched.
        let trims = Calibrator.trimsDb(levels: ["a": -20, "c": -26])
        #expect(trims == ["a": -6, "c": 0])
    }

    @Test func loudnessIsVolumeTimesTrimNeverAboveOne() {
        #expect(AppModel.loudness(volume: 0.8, trimDb: nil) == 0.8)
        #expect(abs(AppModel.loudness(volume: 1, trimDb: -6) - 0.5012) < 0.001)
        #expect(AppModel.loudness(volume: 1, trimDb: 6) == 1)    // a positive trim never boosts
        #expect(AppModel.loudness(volume: 3, trimDb: 0) == 1)
    }

    @Test func selfTestSummary() {
        let r = SelfTest.summary(uids: ["a", "b"], offsetsMs: [[1, 2, 3], [-1, -1, -1]], underruns: [0, 0], clicks: 3)
        #expect(r.speakers.map(\.meanOffsetMs) == [2, -1] && r.speakers.map(\.spreadMs) == [2, 0])
        #expect(r.maxMutualOffsetMs == 3 && r.passed)
        #expect(!SelfTest.summary(uids: ["a", "b"], offsetsMs: [[0], [6]], underruns: [0, 0], clicks: 1).passed)
        #expect(!SelfTest.summary(uids: ["a"], offsetsMs: [[0]], underruns: [1], clicks: 1).passed)
        let unheard = SelfTest.summary(uids: ["a", "b"], offsetsMs: [[0], []], underruns: [0, 0], clicks: 1)
        #expect(unheard.maxMutualOffsetMs == nil && !unheard.passed)
        // One click of eight heard is not enough, even when the offsets agree.
        #expect(!SelfTest.summary(uids: ["a", "b"], offsetsMs: [[0], [0]], underruns: [0, 0], clicks: 8).passed)
        #expect(!SelfTest.summary(uids: ["a", "b"], offsetsMs: [Array(repeating: 0, count: 8), [0]], underruns: [0, 0],
                                  clicks: 8).passed)
        // One speaker: no mutual offset; the result rests on clicks heard and underruns only.
        let one = SelfTest.summary(uids: ["a"], offsetsMs: [Array(repeating: 40, count: 8)], underruns: [0], clicks: 8)
        #expect(one.maxMutualOffsetMs == nil && one.passed)
        #expect(!SelfTest.summary(uids: ["a"], offsetsMs: [Array(repeating: 0, count: 7)], underruns: [0], clicks: 8).passed)
        #expect(!SelfTest.summary(uids: [], offsetsMs: [], underruns: [], clicks: 8).passed)
    }
}

struct SteeringTests {
    private typealias In = AppModel.MixInput
    // Spots by angle from straight ahead (clockwise), at 2 m; width 0 so each speaker is one point.
    private func at(_ deg: Float, volume: Float = 1, trimDb: Float? = nil) -> In {
        let p = (x: 2 * sin(deg * .pi / 180), y: 2 * cos(deg * .pi / 180))
        return In(x: p.x, y: p.y, width: 0, hasBass: false, volume: volume, trimDb: trimDb)
    }
    private func sum(_ m: [Float], _ driver: Int, _ ch: Int) -> Float { m[driver * 6 + ch] }
    private func steer(_ s: [In]) -> (matrices: [[Float]], behind: Bool) { AppModel.steered(listenerX: 0, listenerY: 0, speakers: s) }

    @Test func frontLeftSpeakerGetsLeftNotRight() {
        let r = steer([at(-30), at(30)])
        #expect(sum(r.matrices[0], 0, 0) > 0.5 && sum(r.matrices[0], 0, 1) == 0)   // L yes, R no
        #expect(sum(r.matrices[1], 0, 1) > 0.5 && sum(r.matrices[1], 0, 0) == 0)
        #expect(!r.behind)
    }

    @Test func speakerStraightAheadGetsCentre() {
        let r = steer([at(-30), at(0), at(30)])
        #expect(sum(r.matrices[1], 0, 2) > 0.5)
        #expect(sum(r.matrices[0], 0, 2) == 0 && sum(r.matrices[2], 0, 2) == 0)
        #expect(!r.behind)
    }

    @Test func speakerBehindLeftGetsLeftSurround() {
        let r = steer([at(-30), at(30), at(-110)])
        #expect(sum(r.matrices[2], 0, 4) > 0.5)   // Ls
        #expect(r.behind)
    }

    @Test func volumeZeroIsSilent() {
        #expect(steer([at(-30, volume: 0), at(30)]).matrices[0] == [Float](repeating: 0, count: 12))
    }

    @Test func nothingExceedsOneAndTrimReplacesDistanceGain() {
        let r = steer([at(-30), at(30), at(-110), at(110), at(0, volume: 5, trimDb: 6)])
        #expect(r.matrices.allSatisfy { $0.count == 12 && $0.allSatisfy { $0 >= 0 && $0 <= 1 } })
        // Uncalibrated, a near speaker is cut by its distance gain; calibrated at -6 dB it is cut by exactly the trim.
        let near = In(x: -0.5, y: 0.87, width: 0, hasBass: false, volume: 1, trimDb: nil)   // 1 m at -30 degrees
        let far = at(30)
        // A width-0 speaker plays each channel at 0.7071 on both drivers, so divide that out.
        let plain = steer([near, far]).matrices[0][0] / 0.7071, trimmed = steer([In(x: near.x, y: near.y, width: 0, hasBass: false, volume: 1, trimDb: -6), far]).matrices[0][0] / 0.7071
        #expect(abs(plain - 0.5) < 0.02 && abs(trimmed - 0.5012) < 0.01, "\(plain) \(trimmed)")
    }

    @Test func noSpeakersIsNothingBehind() {
        let r = steer([])
        #expect(r.matrices.isEmpty && !r.behind)
    }

    @Test func circleStartsFrontLeftAndGoesClockwise() {
        let p = (0..<4).map { AppModel.circlePosition(index: $0, count: 4) }
        #expect(p[0].x < 0 && p[0].y > 0 && p[1].x > 0 && p[1].y > 0 && p[2].x > 0 && p[2].y < 0 && p[3].x < 0 && p[3].y < 0)
        #expect(p.allSatisfy { abs(hypot($0.x, $0.y) - 2) < 0.001 })
    }

    @Test func threeDAddsItsLatency() {
        #expect(abs(AppModel.upmixLatencyMs(mode: 2, rate: 48000) - 21.333) < 0.01)
        #expect(AppModel.upmixLatencyMs(mode: 1, rate: 48000) == 0 && AppModel.upmixLatencyMs(mode: 2, rate: 0) == 0)
    }
}

struct PlanFixTests {
    private func sp(placed: Bool, _ x: Float = 0, _ y: Float = 2) -> SpeakerSettings {
        SpeakerSettings(enabled: true, x: x, y: y, placed: placed)
    }

    @Test func unplacedSpeakersAtLaunchGetDistinctSpots() {
        // An old settings file: two ticked speakers, `placed` missing, both at the default (0, 2).
        let r = AppModel.placements(speakers: ["a": sp(placed: false), "b": sp(placed: false)], present: ["a", "b"])
        #expect(r.count == 2)
        let (a, b) = (r["a"]!, r["b"]!)
        #expect(hypot(a.x - b.x, a.y - b.y) > 0.5)
        // A speaker that is not plugged in is not placed; a placed one is left alone.
        #expect(AppModel.placements(speakers: ["a": sp(placed: false), "c": sp(placed: true)], present: ["c"]).isEmpty)
    }

    @Test func aLaterSpeakerAvoidsOnesAlreadyPlacedOrDragged() {
        // "a" was dragged onto the circle's first slot (front-left, 2 m); "b" is new.
        let first = AppModel.circlePosition(index: 0, count: 2)
        let r = AppModel.placements(speakers: ["a": sp(placed: true, first.x + 0.1, first.y), "b": sp(placed: false)], present: ["a", "b"])
        let b = r["b"]!
        #expect(hypot(b.x - first.x, b.y - first.y) >= 0.5)
    }

    @Test func geometryMapsScreenToMetresWithYUp() {
        // 100 px per metre: the plan keeps a 56 pt margin on each side (design §3.3.3), so 512 = 4 m x 100 + 2 x 56.
        let size = CGSize(width: 512, height: 512), room = (w: Float(4), d: Float(4))
        let m = RoomPlanView.metres(CGPoint(x: 186, y: 186), size, room: room)   // left of and above the centre
        #expect(abs(m.x + 0.7) < 1e-4 && abs(m.y - 0.7) < 1e-4)
        for p in [CGPoint(x: 10, y: 400), CGPoint(x: 300, y: 80), CGPoint(x: 256, y: 256)] {
            let back = RoomPlanView.screen(RoomPlanView.metres(p, size, room: room).x, RoomPlanView.metres(p, size, room: room).y, size, room: room)
            #expect(abs(back.x - p.x) < 0.5 && abs(back.y - p.y) < 0.5)
        }
        let up = RoomPlanView.screen(0, 1, size, room: room)
        #expect(up.y < 256 && abs(up.x - 256) < 0.5)   // +y is toward the top
        #expect(RoomPlanView.screen(1, 0, size, room: room).x > 256)   // +x is to the right
    }

    @Test func wrongTypedNewFieldsDoNotWipeSettings() throws {
        let s = try JSONDecoder().decode(Settings.self, from: Data(#"{"master":0.4,"upmixMode":2.5}"#.utf8))
        #expect(s.master == 0.4 && s.upmixMode == 2)
        #expect(try JSONDecoder().decode(Settings.self, from: Data(#"{"master":0.4,"upmixMode":"x"}"#.utf8)).master == 0.4)
        let sp = try JSONDecoder().decode(SpeakerSettings.self, from: Data(#"{"volume":0.3,"placed":"yes"}"#.utf8))
        #expect(sp.volume == 0.3 && !sp.placed)
    }

    @Test func positionsAreClampedIntoTheRoom() throws {
        let json = #"{"roomWidth":2,"roomDepth":4,"listenerX":5,"speakers":{"a":{"x":-8,"y":9}}}"#
        let s = try JSONDecoder().decode(Settings.self, from: Data(json.utf8))
        #expect(s.listenerX == 1 && s.speakers["a"]?.x == -1 && s.speakers["a"]?.y == 2)
        var t = s
        t.roomWidth = 1
        t.fitToRoom()
        #expect(t.listenerX == 0.5 && t.speakers["a"]?.x == -0.5)
    }

    @Test func bedIsScaledSoNoDriverSumPassesHalf() {
        let wide: [Float] = [1, 1, 1, 0, 1, 1, 0, 0, 0, 0, 0, 0]   // left driver sums to 5
        #expect(abs(SelfTest.bedScale([wide]) - 0.1) < 1e-6)
        #expect(SelfTest.bedScale([AppModel.passThrough(volume: 0.2)]) == 1)   // already quiet: unchanged
        #expect(SelfTest.bedScale([]) == 1)
    }
}

struct HotPlugTests {
    private func plan(_ r: [String: Double], _ w: [String: Double]) -> (stop: [String], start: [String], keep: [String]) {
        AppModel.hotPlug(running: r, wanted: w)
    }

    @Test func nothingChangedKeepsAll() {
        let p = plan(["a": 48000, "b": 44100], ["a": 48000, "b": 44100])
        #expect(p.stop.isEmpty && p.start.isEmpty && p.keep == ["a", "b"])
    }

    @Test func goneDeviceStopsAndOthersKeepPlaying() {
        let p = plan(["a": 48000, "b": 48000], ["a": 48000])
        #expect(p.stop == ["b"] && p.start.isEmpty && p.keep == ["a"])
    }

    @Test func newDeviceStartsAndOthersKeepPlaying() {
        let p = plan(["a": 48000], ["a": 48000, "b": 44100])
        #expect(p.stop.isEmpty && p.start == ["b"] && p.keep == ["a"])
    }

    @Test func rateChangeRestartsOnlyThatOne() {
        let p = plan(["a": 48000, "b": 48000], ["a": 48000, "b": 44100])
        #expect(p.stop == ["b"] && p.start == ["b"] && p.keep == ["a"])
    }

    @Test func emptySetsAreEmpty() {
        let p = plan([:], [:])
        #expect(p.stop.isEmpty && p.start.isEmpty && p.keep.isEmpty)
    }
}

struct PersistenceTests {
    @Test func runningAndMasterComeBackFromIsolatedDefaults() throws {
        let name = "surround-test-\(UUID().uuidString)"
        let d = try #require(UserDefaults(suiteName: name))
        defer { d.removePersistentDomain(forName: name) }
        var s = Settings()
        s.running = true
        s.master = 0.25
        s.save(to: d)
        let back = Settings.load(from: d)
        #expect(back.running && back.master == 0.25)
    }

    @Test func masterIsBoundedAtLoad() throws {
        #expect(try JSONDecoder().decode(Settings.self, from: Data(#"{"master":7}"#.utf8)).master == 1)
        #expect(try JSONDecoder().decode(Settings.self, from: Data(#"{"master":-1e30}"#.utf8)).master == 0)
        #expect(try JSONDecoder().decode(Settings.self, from: Data("{}".utf8)).master == 1)
    }
}


struct ToneMatchingTests {
    @Test func trimLevelFollowsTheRecipe() {
        // On: mid + loss. Off: mid. Unknown mid (NaN or nil): the sweep's own level, whatever the switch.
        #expect(Calibrator.trimLevel(measured: -20, mid: -22, loss: -3, matchTone: true) == -25)
        #expect(Calibrator.trimLevel(measured: -20, mid: -22, loss: -3, matchTone: false) == -22)
        // Unknown mid: the fresh sweep level, less the kept cuts only while matching is on (was: no cuts added).
        #expect(Calibrator.trimLevel(measured: -20, mid: .nan, loss: -3, matchTone: true) == -23)
        #expect(Calibrator.trimLevel(measured: -20, mid: nil, loss: -3, matchTone: true) == -23)
        #expect(Calibrator.trimLevel(measured: -20, mid: nil, loss: -3, matchTone: false) == -20)
        #expect(Calibrator.trimLevel(measured: -20, mid: nil, loss: nil, matchTone: false) == -20)
        #expect(Calibrator.trimLevel(measured: nil, mid: nil, loss: nil, matchTone: true) == nil)
        #expect(Calibrator.trimLevel(measured: nil, mid: -22, loss: nil, matchTone: true) == -22)   // no loss stored: none
        #expect(Calibrator.trimLevel(measured: -20, mid: -22, loss: 4, matchTone: true) == -22)     // a loss never boosts
    }

    @Test func switchingToneMatchingRetrimsWithoutANewCalibration() {
        var s = Settings()
        s.speakers["a"] = SpeakerSettings(enabled: true, measuredLevelDb: -20, midLevelDb: -20, toneLossDb: 0)
        s.speakers["b"] = SpeakerSettings(enabled: true, measuredLevelDb: -20, midLevelDb: -20, toneLossDb: -6)
        s.speakers["c"] = SpeakerSettings(enabled: true)                       // never calibrated: untouched
        s.speakers["d"] = SpeakerSettings(enabled: false, measuredLevelDb: -50)   // not ticked: not part of the balance
        let on = AppModel.retrimmed(s, among: ["a", "b", "c"])
        #expect(on.speakers["a"]?.trimDb == -6 && on.speakers["b"]?.trimDb == 0)   // b is 6 dB quieter once cut, so a is cut to match
        #expect(on.speakers["c"]?.trimDb == nil && on.speakers["d"]?.trimDb == nil)
        s.matchTone = false
        let off = AppModel.retrimmed(s, among: ["a", "b", "c"])
        #expect(off.speakers["a"]?.trimDb == 0 && off.speakers["b"]?.trimDb == 0)
    }

    @Test func absentSpeakersDoNotChangeTheBalance() {
        var s = Settings()
        s.speakers["a"] = SpeakerSettings(enabled: true, trimDb: -1, measuredLevelDb: -20, midLevelDb: -20, toneLossDb: 0)
        s.speakers["b"] = SpeakerSettings(enabled: true, measuredLevelDb: -23, midLevelDb: -23, toneLossDb: 0)
        s.speakers["gone"] = SpeakerSettings(enabled: true, trimDb: -9, measuredLevelDb: -40, midLevelDb: -40, toneLossDb: 0)
        let present = AppModel.retrimmed(s, among: ["a", "b"])
        #expect(present.speakers["a"]?.trimDb == -3 && present.speakers["b"]?.trimDb == 0)   // "gone" at -40 does not count
        #expect(present.speakers["gone"]?.trimDb == -9)                                      // and keeps its trim
        // Unticking b (its output stops): a is re-trimmed alone, so it needs no cut.
        s.speakers["b"]?.enabled = false
        #expect(AppModel.retrimmed(s, among: ["a"]).speakers["a"]?.trimDb == 0)
    }

    @Test func loudnessIsBalancedOnlyOnUserActions() {
        #expect(AppModel.balanceSet(running: ["a", "b", "c"], notHeard: ["c"]) == ["a", "b"])
        #expect(AppModel.balanceSet(running: ["a"], notHeard: ["x"]) == ["a"])
        var s = Settings()
        s.speakers["a"] = SpeakerSettings(enabled: true, trimDb: -2, measuredLevelDb: -20, midLevelDb: -20, toneLossDb: 0)
        s.speakers["b"] = SpeakerSettings(enabled: true, trimDb: 0, measuredLevelDb: -22, midLevelDb: -22, toneLossDb: 0)
        // c is connected but was not heard this run; its stale level is far lower and its trim must stay as it was.
        s.speakers["c"] = SpeakerSettings(enabled: true, trimDb: -4, measuredLevelDb: -50, midLevelDb: -50, toneLossDb: 0)
        let run = AppModel.applying([CalibrationResult(uid: "a", latencyMs: 5, levelDb: -20),
                                     CalibrationResult(uid: "b", latencyMs: 5, levelDb: -22),
                                     CalibrationResult(uid: "c", latencyMs: nil, levelDb: nil)], to: s)
        #expect(run.speakers["a"]?.trimDb == -2 && run.speakers["b"]?.trimDb == 0 && run.speakers["c"]?.trimDb == -4)
        // After the run c is in notHeard: ticking another speaker leaves it out of the balance, so a and b keep theirs.
        let afterTick = AppModel.retrimmed(run, among: AppModel.balanceSet(running: ["a", "b", "c"], notHeard: ["c"]))
        #expect(afterTick == run)
        // A speaker vanishing from the device list triggers no re-trim at all: nothing here calls retrimmed.
        // Unticking b re-trims the rest (a alone needs no cut).
        var unticked = run
        unticked.speakers["b"]?.enabled = false
        let rest = AppModel.retrimmed(unticked, among: AppModel.balanceSet(running: ["a", "c"], notHeard: ["c"]))
        #expect(rest.speakers["a"]?.trimDb == 0 && rest.speakers["c"]?.trimDb == -4)
    }

    @Test func aHeardSpeakerWithoutBandDataUsesItsFreshLevel() {
        var s = Settings()
        s.speakers["a"] = SpeakerSettings(enabled: true, eqDb: [0, 0, 0, 0, 0, 0, -4, -4, 0, 0], measuredLevelDb: -10,
                                          midLevelDb: -10, toneLossDb: -2)
        s.speakers["b"] = SpeakerSettings(enabled: true, trimDb: -5, measuredLevelDb: -30, midLevelDb: -30, toneLossDb: 0)
        // This run: a heard at -18 with no band data; b not heard.
        let out = AppModel.applying([CalibrationResult(uid: "a", latencyMs: 10, levelDb: -18),
                                     CalibrationResult(uid: "b", latencyMs: nil, levelDb: nil)], to: s)
        let a = out.speakers["a"]!
        #expect(a.midLevelDb == nil && a.measuredLevelDb == -18 && a.toneLossDb == -2 && a.eqDb == s.speakers["a"]!.eqDb)
        #expect(a.measuredLatencyMs == 10)
        #expect(out.speakers["b"] == s.speakers["b"])   // not heard: untouched, trim included
        #expect(a.trimDb == 0)                           // balanced among heard speakers only (itself)
        // The level that counts is the fresh one plus the kept cuts.
        #expect(Calibrator.trimLevel(measured: a.measuredLevelDb, mid: a.midLevelDb, loss: a.toneLossDb, matchTone: true) == -20)
    }

    @Test func switchingOffHoldsTheCutsUntilTheTrimsArrive() {
        #expect(AppModel.eqDelayMs(wasOn: true, isOn: false, mixTotalMs: 180) == 180)
        #expect(AppModel.eqDelayMs(wasOn: false, isOn: true, mixTotalMs: 180) == 0)
        #expect(AppModel.eqDelayMs(wasOn: true, isOn: true, mixTotalMs: 180) == 0)
        #expect(AppModel.eqDelayMs(wasOn: true, isOn: false, mixTotalMs: -5) == 0)
        #expect(AppModel.eqDelayMs(wasOn: true, isOn: false, mixTotalMs: .nan) == 0)
    }

    @Test func matchesSpeakersThatHaveBandData() {
        let n = Float.nan
        let flat: [Float] = [n, -20, -20, -20, -20, -20, -20, -20, -20, -20]
        let bright: [Float] = [n, n, n, -20, -20, -20, -20, -14, -10, -8]   // no bass, loud highs
        let tones = Calibrator.matchTone([flat, nil, bright])
        #expect(tones.count == 3 && tones[1] == nil)
        let a = tones[0]!, b = tones[2]!
        for t in [a, b] {
            #expect(t.eqDb.count == 10 && t.eqDb.allSatisfy { (-12...0).contains($0) } && t.eqDb.max() == 0)
            #expect(t.lossDb <= 0)
        }
        #expect(b.eqDb[9] < a.eqDb[9])                 // the bright one is cut more at 16 kHz
        #expect(b.eqDb[0] == 0 && b.eqDb[1] == 0)      // bands it cannot play are left alone
        #expect(Calibrator.matchTone([nil, [1, 2]]) == [nil, nil])   // wrong length: no data
        #expect(Calibrator.matchTone([]).isEmpty)
    }

    @Test func bandMeasurementAlwaysHasRealLeadBeforeTheSweep() {
        let rate = 48_000.0, lead = Int(Calibrator.preRollSeconds * rate)
        // Normal case: the window starts 0.1 s before the departure, the sweep arrives later: nothing moves.
        let ok = Calibrator.bandSlice(range: 10_000..<106_000, delay: 10_000 + 4_800 + 300, rate: rate)!
        #expect(ok.range == 10_000..<106_000 && ok.delay == 5_100)
        // Less than 0.1 s of lead in the slice: the slice starts earlier, by exactly what is missing.
        let short = Calibrator.bandSlice(range: 10_000..<106_000, delay: 10_000 + 1_000, rate: rate)!
        #expect(short.range == (11_000 - lead)..<106_000 && short.delay == Double(lead))
        // The recording does not go back far enough: no zeros are added, nothing is measured.
        #expect(Calibrator.bandSlice(range: 2_000..<98_000, delay: 3_000, rate: rate) == nil)
        #expect(Calibrator.bandSlice(range: 2_000..<98_000, delay: 1_000, rate: rate) == nil)   // delay before the slice
        #expect(Calibrator.bandSlice(range: 0..<10, delay: .nan, rate: rate) == nil)
    }

    @Test func bandsOfASyntheticRecordingComeFromTheSameSlice() throws {
        // Noise, then the sweep at a known sample: the engine reports bands, and the same call with too little lead gives none.
        let rate = 48_000.0, at = 20_000
        var seed: UInt32 = 7
        var samples = (0..<80_000).map { _ in
            seed = seed &* 1_664_525 &+ 1_013_904_223
            return (Float(seed >> 8) / Float(1 << 24) - 0.5) * 0.002
        }
        for (i, v) in Calibrator.sweep(rate: rate).enumerated() { samples[at + i] += 0.2 * v }
        let bands = try #require(Calibrator.bandResponse(samples, range: 10_000..<80_000, delay: Double(at), micRate: rate))
        #expect(bands.count == 10 && bands.contains { $0.isFinite })
        #expect(Calibrator.bandResponse(samples, range: 0..<80_000, delay: 500, micRate: rate) == nil)
    }

    @Test func toneSummaryReadsTheLargestCut() {
        #expect(ToneBars.toneSummary(SpeakerSettings.flatEq) == "none")
        #expect(ToneBars.toneSummary([0, 0, 0, 0, 0, 0, -5, -1, 0, 0]) == "largest cut 5 decibels at 2 kilohertz")
        #expect(ToneBars.toneSummary([-1, 0, 0, 0, 0, 0, 0, 0, 0, 0]) == "largest cut 1 decibel at 31.5 hertz")
        #expect(ToneBars.toneSummary([0, 0, 0, 0, 0, 0, 0, 0, 0, -0.3]) == "none")
        #expect(ToneBars.toneSummary([-3]) == "none")
    }
}

@MainActor
struct SceneModelTests {
    private func device(_ uid: String, transport: UInt32) -> AudioDevice {
        AudioDevice(id: 1, uid: uid, name: uid, outputChannels: 2, inputChannels: 0, sampleRate: 48000, transport: transport,
                    reportedLatencyMs: 0, inputLatencyMs: 0)
    }

    @Test func handEditsSwitchToCustomWithoutChangingValues() {
        let model = AppModel()
        var s = model.settings
        s.choose(.film)
        model.settings = s
        #expect(model.settings.scene == .film)
        model.settings.dialogue = 0.1
        #expect(model.settings.scene == .custom && model.settings.dialogue == 0.1 && model.settings.surroundLevel == 0.8)
        let edits: [(inout Settings) -> Void] = [{ $0.upmixMode = 0 }, { $0.surroundLevel = 0.2 }, { $0.night = 0.5 }, { $0.wiredOnly = true }]
        for edit in edits {
            var s = model.settings
            s.choose(.music)
            model.settings = s
            #expect(model.settings.scene == .music)
            edit(&model.settings)
            #expect(model.settings.scene == .custom)
        }
        var other = model.settings
        other.master = 0.3   // not a scene value
        other.choose(.night)
        model.settings = other
        model.settings.master = 0.9
        #expect(model.settings.scene == .night)
    }

    @Test func dialogueNeedsACentre() {
        #expect(AppModel.effectiveDialogue(amount: 0.7, mode: 2, sourceIsSurround: false) == 0.7)
        #expect(AppModel.effectiveDialogue(amount: 0.7, mode: 0, sourceIsSurround: true) == 0.7)
        #expect(AppModel.effectiveDialogue(amount: 0.7, mode: 1, sourceIsSurround: true) == 0.7)
        #expect(AppModel.effectiveDialogue(amount: 0.7, mode: 0, sourceIsSurround: false) == 0)
        #expect(AppModel.effectiveDialogue(amount: 0.7, mode: 1, sourceIsSurround: false) == 0)
        #expect(AppModel.effectiveDialogue(amount: 5, mode: 2, sourceIsSurround: false) == 1)
        #expect(AppModel.effectiveDialogue(amount: .nan, mode: 2, sourceIsSurround: false) == 0)
    }

    @Test func wiredOnlyPausesBluetoothAndAirPlay() {
        let all = [device("bt", transport: kAudioDeviceTransportTypeBluetooth), device("ble", transport: kAudioDeviceTransportTypeBluetoothLE),
                   device("air", transport: kAudioDeviceTransportTypeAirPlay), device("builtin", transport: kAudioDeviceTransportTypeBuiltIn),
                   device("dp", transport: kAudioDeviceTransportTypeDisplayPort), device("hdmi", transport: kAudioDeviceTransportTypeHDMI),
                   device("usb", transport: kAudioDeviceTransportTypeUSB), device("unknown", transport: 0)]
        let enabled = Set(all.map(\.uid))
        #expect(AppModel.paused(devices: all, enabled: enabled, wiredOnly: true) == ["bt", "ble", "air"])
        #expect(AppModel.paused(devices: all, enabled: enabled, wiredOnly: false).isEmpty)
        #expect(AppModel.paused(devices: all, enabled: ["bt", "usb"], wiredOnly: true) == ["bt"])   // unticked ones are not "paused"
    }

    @Test func pausedSpeakersAreAStopInTheHotPlugDecision() {
        // wiredOnly on: the Bluetooth speaker leaves the wanted set, so it stops; off again, it starts.
        #expect(AppModel.hotPlug(running: ["dell": 1, "bt": 1], wanted: ["dell": 1]) == (stop: ["bt"], start: [], keep: ["dell"]))
        #expect(AppModel.hotPlug(running: ["dell": 1], wanted: ["dell": 1, "bt": 1]) == (stop: [], start: ["bt"], keep: ["dell"]))
    }

    @Test func nothingLeftToPlayExplainsWhy() {
        #expect(AppModel.noSpeakerText(ticked: ["bt"], present: ["bt"], paused: ["bt"]) == AppModel.wiredNeededMessage)
        #expect(AppModel.wiredNeededMessage == "Game needs a wired speaker. Tick one, or choose another scene.")
        #expect(AppModel.noSpeakerText(ticked: ["bt", "dell"], present: ["bt", "dell"], paused: ["bt"]) == AppModel.noSpeakerMessage)
        #expect(AppModel.noSpeakerText(ticked: ["bt"], present: [], paused: []) == AppModel.disconnectedMessage)
    }

    @Test func announcesAnErrorOrWarningOncePerAppearanceAndSaysWhoIsBack() {
        typealias P = (id: String, severity: Severity, title: String)
        let a: P = ("lost:a", .warning, "Dell disconnected"), info: P = ("moved:a", .info, "Moved")
        let first = AppModel.problemAnnouncements(known: [], current: [a, info])
        #expect(first.texts == ["Dell disconnected"] && first.known == ["lost:a"])   // info is never spoken
        #expect(AppModel.problemAnnouncements(known: first.known, current: [a, info]).texts.isEmpty)   // a redraw says nothing
        let gone = AppModel.problemAnnouncements(known: first.known, current: [])
        #expect(AppModel.problemAnnouncements(known: gone.known, current: [a]).texts == ["Dell disconnected"])   // back again: spoken again
        let b: P = ("lost:b", .error, "Sony disconnected")
        let seeded = AppModel.problemAnnouncements(known: [], current: [a, info]).known   // the launch seed
        #expect(AppModel.problemAnnouncements(known: seeded, current: [a, info, b]).texts == ["Sony disconnected"])   // only the new one
        #expect(AppModel.backAnnouncements(before: ["x"], present: ["x", "bt", "other"], enabled: ["x", "bt"], name: { $0.uppercased() }) == ["BT is back"])
    }

    @Test func levelsAreStoredOnlyWhenTheyChange() {
        let peaks: [String: Float] = ["a": 0.01]
        let next = AppModel.changedLevels(peaks: peaks, current: [:])
        #expect(next != nil)
        #expect(AppModel.changedLevels(peaks: peaks, current: next!) == nil)
    }

    @Test func soundingIsTheSpeakersWhoseMeterIsAboveZero() {
        var s = AppModel.SampleState()
        s.levels = ["a": 0.4, "b": 0, "c": 0.01]
        #expect(AppModel(sample: s).sounding == ["a", "c"])
        #expect(AppModel(sample: AppModel.SampleState()).sounding.isEmpty)
    }
}

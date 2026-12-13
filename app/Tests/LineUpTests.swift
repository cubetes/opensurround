import Foundation
import Testing
@testable import Surround

/// The line-up sheet's rules (design §3.5), the data-layer gaps it exposed, and the snapshot rows 27 to 35.
@MainActor
struct LineUpTests {
    private func name(_ uid: String) -> String { ["dell": "Dell U2724DE", "onyx": "HK Onyx Studio"][uid] ?? uid }

    // MARK: pages and rows

    @Test func theSheetsPageFollowsTheRunAndItsOutcome() {
        typealias S = LineUp.Step
        #expect(LineUp.step(calibrating: false, checkingSync: false, outcome: nil) == S.prepare)
        #expect(LineUp.step(calibrating: true, checkingSync: false, outcome: nil) == S.running)
        #expect(LineUp.step(calibrating: true, checkingSync: false, outcome: .finished) == S.running)   // a second run
        #expect(LineUp.step(calibrating: true, checkingSync: true, outcome: .finished) == S.results)    // sync check keeps the results
        #expect(LineUp.step(calibrating: false, checkingSync: false, outcome: .finished) == S.results)
        #expect(LineUp.step(calibrating: false, checkingSync: false, outcome: .stopped) == S.stopped)
        #expect(LineUp.step(calibrating: false, checkingSync: false, outcome: .failed(.lateFeed)) == S.failed(.lateFeed))
    }

    @Test func rowsWaitPlayPlayedAndMeasureInRunOrder() {
        func states(_ phase: CalibrationPhase?) -> [LineUp.RowState] { (0..<4).map { LineUp.rowState($0, phase: phase) } }
        #expect(states(nil) == [.waiting, .waiting, .waiting, .waiting] && states(.preparing) == states(nil))
        #expect(states(.playing(1)) == [.played, .playing, .waiting, .waiting])
        #expect(states(.measuring(2)) == [.played, .played, .measuring, .played])
        #expect(LineUp.RowState.allCases.map(\.words) == ["Waiting", "Playing…", "Played", "Measuring…"])
    }

    @Test func progressPlaysTheFirstEightyPercentThenMeasures() {
        #expect(LineUp.progress(nil, count: 4) == 0 && LineUp.progress(.preparing, count: 4) == 0)
        #expect(abs(LineUp.progress(.playing(1), count: 4) - 0.3) < 1e-9)   // design picture 28: second of four playing
        #expect(abs(LineUp.progress(.playing(3), count: 4) - 0.7) < 1e-9)
        #expect(abs(LineUp.progress(.measuring(0), count: 4) - 0.825) < 1e-9)
        #expect(LineUp.progress(.measuring(3), count: 4) < 1 && LineUp.progress(.playing(0), count: 0) == 0)
        #expect(LineUp.progressSpoken(.playing(1), count: 4) == "2 of 4 speakers" && LineUp.progressSpoken(nil, count: 4) == "0 of 4 speakers")
    }

    @Test func prepareStatesTheSecondsItNeeds() {
        #expect(LineUp.seconds(speakers: 4) == 13 && LineUp.seconds(speakers: 1) == 4)   // 1 s lead-in + 3 s each
    }

    // MARK: results

    @Test func resultsNameWhatWasHeardAndWhatKeepsItsOldTiming() {
        #expect(LineUp.resultsTitle(heard: 4, total: 4) == "Speakers lined up")
        #expect(LineUp.resultsTitle(heard: 3, total: 4) == "Lined up 3 of 4 speakers")
        #expect(LineUp.notHeardText(hadTiming: true) == "Couldn’t hear it. Turn it up or move the microphone closer. It keeps its old timing.")
        #expect(LineUp.notHeardText(hadTiming: false) == "Couldn’t hear it. Turn it up or move the microphone closer. It uses the Mac’s guess for timing.")
        #expect(LineUp.soundIsLate(ms: 308.6) == "Sound is now 309 ms late.")
        #expect(LineUp.finishAnnouncement(heard: 3, total: 4) == "Lined up 3 of 4 speakers, 3 of 4 speakers")
    }

    @Test func checkSyncNeedsEverySpeakerMeasuredAndHeard() {
        var s = Settings()
        s.speakers["a"] = SpeakerSettings(enabled: true, measuredLatencyMs: 10)
        s.speakers["b"] = SpeakerSettings(enabled: true, measuredLatencyMs: 20)
        s.speakers["c"] = SpeakerSettings(enabled: true)
        func can(_ playing: Set<String>, heard notHeard: Set<String> = [], running: Bool = true) -> Bool {
            LineUp.canCheckSync(running: running, playing: playing, settings: s, notHeard: notHeard)
        }
        #expect(can(["a", "b"]) && !can(["a", "b"], running: false) && !can([]))
        #expect(!can(["a", "b"], heard: ["b"]) && !can(["a", "c"]))
        #expect(LineUp.canStart(running: true, playing: ["a"], refusal: nil) && !LineUp.canStart(running: true, playing: ["a"], refusal: "x"))
        #expect(!LineUp.canStart(running: false, playing: ["a"], refusal: nil) && !LineUp.canStart(running: true, playing: [], refusal: nil))
    }

    @Test func syncTextNamesTheWorstSpeakerAndRoundsToAMillisecond() {
        let at = Date(timeIntervalSince1970: 1_797_000_000)
        let fail = InspectorText.syncResult(SyncCheck(passed: false, maxOffsetMs: 9.4, worstUID: "onyx", worstOffsetMs: 9.4, unheard: [], at: at), name: name)
        #expect(fail.lead == "Not quite in sync." && fail.rest.hasPrefix(" HK Onyx Studio arrives 9 ms off."))
        let pass = SyncCheck(passed: true, maxOffsetMs: 3, worstUID: "dell", worstOffsetMs: 3, unheard: [], at: at)
        #expect(InspectorText.syncResult(pass, name: name).rest.hasPrefix(" All speakers arrive within 3 ms of each other."))
        #expect(LineUp.syncAnnouncement(pass) == "In sync")
        #expect(LineUp.syncAnnouncement(SyncCheck(passed: false, maxOffsetMs: 9, worstUID: "onyx", worstOffsetMs: 9, unheard: [], at: at)) == "Not quite in sync")
        #expect(LineUp.syncAnnouncement(SyncCheck(passed: false, maxOffsetMs: nil, worstUID: nil, worstOffsetMs: nil, unheard: ["onyx"], at: at))
                == "Couldn’t hear every speaker during the check")
    }

    // MARK: error pages (design §3.5.5)

    @Test func everyErrorPageHasTheDesignsGlyphTitleBodyAndButton() {
        typealias F = CalibrationFailure
        let rows: [(F, String, String, String, ProblemButton?)] = [
            (.micNotAllowed, "mic.slash.fill", "OpenSurround can’t use the microphone", AppModel.micHint, .openMicSettings),
            (.silentMicrophone, "mic.slash.fill", "The microphone heard only silence",
             "Check it’s allowed in System Settings › Privacy & Security › Microphone, or choose another microphone.", .openMicSettings),
            (.droppedAudio, "exclamationmark.triangle.fill", "The microphone missed some sound",
             "Try again. If it keeps happening, choose another microphone.", .tryAgain),
            (.noUsableAudio, "exclamationmark.triangle.fill", "The microphone gave no usable sound", "Choose another microphone and try again.", .tryAgain),
            (.lateFeed, "exclamationmark.triangle.fill", "Your Mac was too busy",
             "It couldn’t play the test sound in time. Close heavy apps and try again.", .tryAgain),
            (.deviceGone("Dell"), "exclamationmark.triangle.fill", "Dell disconnected while lining up",
             "Results for the other speakers are kept. Reconnect it and line up again.", .tryAgain),
            (.noMicrophone, "mic.slash.fill", "No microphone found", "Connect a microphone, or bring your iPhone near the Mac.", nil),
            (.other("It broke."), "exclamationmark.octagon.fill", "Lining up didn’t finish", "It broke.", .tryAgain),
        ]
        for (failure, symbol, title, body, button) in rows {
            let c = failure.copy
            #expect(c.symbol == symbol && c.title == title && c.body == body && c.button == button, "\(title)")
        }
        #expect(ProblemButton.tryAgain.title == "Try Again" && ProblemButton.openMicSettings.title == "Open System Settings")
    }

    // MARK: data-layer gaps

    @Test func aMicrophoneThatDisappearsIsNotNamedAsASpeaker() {
        // `MicInput` throws the microphone's name; the calibrator throws a speaker's UID.
        let mic = CalibrationFailure(AudioError.deviceGone("iPhone Microphone"), name: { $0 }, microphone: "iPhone Microphone")
        #expect(mic == .noMicrophone && mic.copy.title == "No microphone found")
        let speaker = CalibrationFailure(AudioError.deviceGone("dell"), name: { $0 == "dell" ? "Dell U2724DE" : $0 }, microphone: "iPhone Microphone")
        #expect(speaker == .deviceGone("Dell U2724DE") && speaker.copy.title == "Dell U2724DE disconnected while lining up")
        #expect(CalibrationFailure(AudioError.deviceGone("x"), name: { $0 }) == .deviceGone("x"))   // no microphone given: as before
    }

    @Test func aSyncCheckSaysWhichPlayingSpeakersHaveNoMeasuredDelay() {
        var s = Settings()
        s.speakers["b"] = SpeakerSettings(enabled: true)
        s.speakers["a"] = SpeakerSettings(enabled: true, measuredLatencyMs: 10)
        s.speakers["c"] = SpeakerSettings(enabled: true)
        #expect(AppModel.notLinedUp(["c", "a", "b"], in: s) == ["b", "c"] && AppModel.notLinedUp(["a"], in: s).isEmpty)
        #expect(AppModel.notLinedUp(["ghost"], in: s) == ["ghost"])
        let page = CalibrationFailure.notLinedUp("Dell and Onyx").copy
        #expect(page.title == "Line up Dell and Onyx first" && page.button == .lineUpAgain && page.body.hasSuffix("have been lined up."))
    }

    @Test func aSyncCheckThatGaveNothingShowsWhyAndNeverHangs() {
        var s = UISnapshots.sample()
        s.syncFailure = .noMicrophone
        let m = AppModel(sample: s)
        #expect(!m.checkingSync && m.syncCheck == nil && m.syncFailure == .noMicrophone)
        m.lineUpSheetClosed()
        #expect(m.syncFailure == nil && m.lineUpOutcome == nil)   // the next sheet starts clean
    }

    @Test func closingTheSheetKeepsTheSyncResultAndDoesNotTouchARunningLineUp() {
        var s = UISnapshots.sample()
        s.lineUpOutcome = .finished
        s.syncCheck = SyncCheck(passed: true, maxOffsetMs: 3, worstUID: nil, worstOffsetMs: nil, unheard: [], at: Date())
        let m = AppModel(sample: s)
        m.lineUpSheetClosed()
        #expect(m.lineUpOutcome == nil && m.syncCheck != nil)
        var running = UISnapshots.sample()
        running.calibrating = true; running.lineUpOutcome = .finished
        let r = AppModel(sample: running)
        r.lineUpSheetClosed()
        #expect(r.lineUpOutcome == .finished)
    }

    // MARK: snapshot rows 27 to 35

    @Test func theLineUpRowsHaveTheDesignsNamesAndSheetWidth() {
        let rows = UISnapshots.table.dropFirst(26).prefix(9)
        #expect(rows.map(\.file) == [
            "27-lineup-prepare-light-std.png", "28-lineup-running-light-std.png", "29-lineup-running-dark-std.png",
            "30-lineup-results-light-std.png", "31-lineup-syncpass-light-std.png", "32-lineup-syncfail-dark-std.png",
            "33-lineup-micblocked-light-std.png", "34-lineup-micdropped-light-std.png", "35-lineup-results-light-largest.png"])
        #expect(rows.allSatisfy { $0.size == CGSize(width: 520, height: 0) })
        #expect(UISnapshots.shot(named: "lineup-syncpass")?.number == 31)
    }

    @Test func theLineUpSamplesShowTheStatesTheirNamesPromise() {
        func model(_ n: Int) -> AppModel { AppModel(sample: UISnapshots.shot(named: String(format: "%02d", n))!.sample()) }
        func step(_ m: AppModel) -> LineUp.Step { LineUp.step(calibrating: m.calibrating, checkingSync: m.checkingSync, outcome: m.lineUpOutcome) }
        #expect(step(model(27)) == .prepare)
        let run = model(28)
        #expect(step(run) == .running && run.calibrationOrder.count == 4 && abs(LineUp.progress(run.calibrationPhase, count: 4) - 0.3) < 1e-9)
        #expect((0..<4).map { LineUp.rowState($0, phase: run.calibrationPhase) } == [.played, .playing, .waiting, .waiting])
        #expect(step(model(29)) == .running)
        let res = model(30)
        #expect(step(res) == .results && res.notHeard == ["onyx"] && res.settings.speakers["onyx"]?.measuredLatencyMs == 228)
        #expect(model(31).syncCheck?.passed == true && model(31).syncCheck?.maxOffsetMs == 3 && model(31).notHeard.isEmpty)
        let fail = model(32).syncCheck
        #expect(fail?.passed == false && fail?.worstUID == "onyx" && fail?.worstOffsetMs == 9)
        #expect(step(model(33)) == .failed(.micNotAllowed) && model(33).showsMicHint)
        #expect(step(model(34)) == .failed(.droppedAudio))
        #expect(UISnapshots.shot(named: "35")?.textSize == "largest" && step(model(35)) == .results)
    }

    @Test func aSyncCheckWaitsLongEnoughThatItsOwnHandOversAreNotDropouts() {
        // Final review I-3. The engine counts a source that comes back within 0.5 s of running dry as a dropout,
        // and a speaker still playing when the next source's stamps jump as one too.
        let ahead = Double(FilePlayer.pushAheadNs) / 1e6, lead = Double(FilePlayer.startLeadNs) / 1e6
        for total in [nil, 0, 60, 81, 400, 1560] as [Double?] {
            let wait = AppModel.syncHandOverMs(totalDelayMs: total), t = total ?? engine_base_ms()
            #expect(wait >= t + ahead + 20, "\(String(describing: total))")   // every speaker heard the last block pushed and faded out (20 ms)
            #expect(wait + lead > 500, "\(String(describing: total))")        // start: the first click block, stamped `lead` ahead, comes over 0.5 s after the Mac's last
            #expect(wait - ahead > 500, "\(String(describing: total))")       // end: the Mac's first block comes over 0.5 s after the check's last, pushed `ahead` early
        }
    }

    @Test func tryAgainDuringALineUpLeavesTheEngineAlone() {
        // Final review R-1: "Try Again" must not stop everything (and free the engine) under a running line-up or sync check.
        var s = UISnapshots.sample()
        s.calibrating = true
        let m = AppModel(sample: s)
        let playing = m.playing
        m.tryAgain()
        #expect(!playing.isEmpty && m.playing == playing)
    }

    @Test func theSheetCannotCloseWhileSomethingMakesSound() {
        #expect(LineUp.canDismiss(calibrating: false, checkingSync: false))
        #expect(!LineUp.canDismiss(calibrating: true, checkingSync: false))
        #expect(!LineUp.canDismiss(calibrating: false, checkingSync: true))
    }
}

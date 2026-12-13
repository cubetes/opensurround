import AppKit
import CoreAudio
import Foundation
import Testing
@testable import Surround

/// The model's pieces behind the interface: derived problems, roles, line-up facts, copy.
@MainActor
struct InterfaceModelTests {
    private func device(_ uid: String, _ name: String, transport: UInt32 = 0) -> AudioDevice {
        AudioDevice(id: 1, uid: uid, name: name, outputChannels: 2, inputChannels: 0, sampleRate: 48000, transport: transport,
                    reportedLatencyMs: 10, inputLatencyMs: 0)
    }

    @Test func sampleModelNeverStartsAudioAndDerivesProblems() {
        var s = AppModel.SampleState()
        s.settings.running = true
        s.settings.speakers["a"] = SpeakerSettings(enabled: true)
        s.devices = [device("a", "Dell")]
        s.running = true
        s.playing = ["a"]
        s.dropoutsLastMinute = ["a": 6]
        s.lostDuringPlay = ["a"]
        let m = AppModel(sample: s)
        #expect(m.isRunning && m.playing == ["a"] && m.stuttering == ["a": 6])
        #expect(m.problems == [.lost("a"), .stuttering("a", 6), .guessing])   // no measured delay yet
        #expect(m.menuBarSymbol == "speaker.badge.exclamationmark.fill")
        m.dismissLost("a")
        #expect(m.problems == [.stuttering("a", 6), .guessing])
    }

    @Test func infoBannersCanBeDismissedErrorsCannot() {
        var s = AppModel.SampleState()
        s.settings.running = true
        s.settings.speakers["a"] = SpeakerSettings(enabled: true)
        s.devices = [device("a", "Dell")]
        s.running = true; s.playing = ["a"]
        s.message = AppModel.noSpeakerMessage
        let m = AppModel(sample: s)
        #expect(m.problems == [.noSpeaker(.nothingTicked), .guessing])
        m.dismiss(.guessing); m.dismiss(.noSpeaker(.nothingTicked))
        #expect(m.problems == [.noSpeaker(.nothingTicked)])
    }

    @Test func menuBarSymbolFollowsRunningAndProblems() {
        #expect(Problems.menuBarSymbol(running: false, problems: [.captureSilent]) == "hifispeaker.2")
        #expect(Problems.menuBarSymbol(running: true, problems: []) == "hifispeaker.2.fill")
        #expect(Problems.menuBarSymbol(running: true, problems: [.guessing, .notHeard(["a"]), .moved(["a"])]) == "hifispeaker.2.fill")
        #expect(Problems.menuBarSymbol(running: true, problems: [.guessing, .lost("a")]) == "speaker.badge.exclamationmark.fill")
    }

    @Test func messagesSortIntoTheirProblem() {
        func k(_ m: String?, hint: Bool = false, waiting: String? = nil, running: Bool = true, failed: String? = nil) -> (String?, Problem.NoSpeakerReason?, String?) {
            let r = AppModel.messageKind(m, hint: hint, waiting: waiting, engineRunning: running, startFailure: failed)
            return (r.startFailure, r.noSpeaker, r.notice)
        }
        #expect(k(nil) == (nil, nil, nil))
        #expect(k(AppModel.captureHint, hint: true) == (nil, nil, nil))
        #expect(k(AppModel.noSpeakerMessage, running: false) == (nil, .nothingTicked, nil))
        #expect(k(AppModel.disconnectedMessage) == (nil, .allAbsent, nil))
        #expect(k(AppModel.wiredNeededMessage) == (nil, .wiredNeeded, nil))
        #expect(k("Waiting for Spotify to play.", waiting: "Waiting for Spotify to play.") == (nil, nil, "Waiting for Spotify to play."))
        #expect(k("Dell couldn’t start.", running: false) == ("Dell couldn’t start.", nil, nil))
        #expect(k(AppModel.wiredOnlyMessage) == (nil, .wiredOnly, nil))
        // one speaker failing to start while the others play is a start failure, not a notice (design §3.9)
        #expect(k("Dell couldn’t start.", running: true, failed: "Dell couldn’t start.") == ("Dell couldn’t start.", nil, nil))
        #expect(k("Stop the file before lining up the speakers.", running: true) == (nil, nil, "Stop the file before lining up the speakers."))
    }

    @Test func lostSpeakersAreTheTickedOnesThatVanished() {
        #expect(AppModel.lost(previous: [], running: ["a", "b"], present: ["b"], enabled: ["a", "b"]) == ["a"])
        #expect(AppModel.lost(previous: ["a"], running: [], present: ["b"], enabled: ["a"]) == ["a"])          // still gone
        #expect(AppModel.lost(previous: ["a"], running: [], present: ["a", "b"], enabled: ["a"]).isEmpty)       // back
        #expect(AppModel.lost(previous: ["a"], running: ["a"], present: [], enabled: []).isEmpty)               // unticked
    }

    @Test func rolesAreTheChannelsAboveThreshold() {
        // left driver then right driver, six bed gains each: L R C LFE Ls Rs
        let m: [Float] = [0.9, 0, 0.5, 0.8, 0.1, 0,   0, 0.3, 0.2, 0, 0.36, 0]
        #expect(Problems.roles(matrix: m, hasBass: false) == [0, 2, 4])
        #expect(Problems.roles(matrix: m, hasBass: true) == [0, 3, 2, 4])
        #expect(Problems.roles(matrix: [1, 2, 3], hasBass: true).isEmpty)
        // A snapped channel is split 0.7071 on each driver: it still comes before a panned one louder on one driver only.
        #expect(Problems.roles(matrix: [0.7071, 0, 0, 0, 0, 0,   0.7071, 0, 0.86, 0, 0, 0], hasBass: false) == [0, 2])
    }

    @Test func rolesComeFromDirectionAlone() {
        // a speaker front-left of the listener carries front left; one behind-right carries the right surround
        let r = AppModel.roleChannels(listenerX: 0, listenerY: 0, speakers: [
            .init(x: -1.5, y: 2.5, width: 0, hasBass: false, volume: 0.1, trimDb: -30),
            .init(x: 1.5, y: -2, width: 0, hasBass: false, volume: 1, trimDb: nil)])
        #expect(r[0].contains(0) && !r[0].contains(5))
        #expect(r[1].contains(5))
    }

    @Test func nobodyBehindMeansNoSurroundRole() {
        // both speakers in front: the surround level is 0, so no marker may say "surround"
        let r = AppModel.roleChannels(listenerX: 0, listenerY: 0, speakers: [
            .init(x: 1.4, y: 1.0, width: 0, hasBass: false, volume: 1, trimDb: nil),
            .init(x: -1.6, y: 0.9, width: 0, hasBass: true, volume: 1, trimDb: nil)])
        #expect(r.allSatisfy { $0.allSatisfy { $0 < 4 } })
    }

    @Test func aSurroundFileKeepsSurroundRolesWithNobodyBehind() {
        let side = [AppModel.MixInput(x: 2, y: 0.4, width: 0, hasBass: false, volume: 1, trimDb: nil),
                    AppModel.MixInput(x: -2, y: 0.4, width: 0, hasBass: false, volume: 1, trimDb: nil)]
        // stereo, nobody behind: the surround level is 0, so no surround role; a 5.1 file goes through unscaled and keeps them
        #expect(AppModel.roleChannels(listenerX: 0, listenerY: 0, speakers: side).allSatisfy { $0.allSatisfy { $0 < 4 } })
        let file = AppModel.roleChannels(listenerX: 0, listenerY: 0, speakers: side, surroundSource: true)
        #expect(file[0].contains(5) && file[1].contains(4))
    }

    @Test func aStereoMixWithSomeoneBehindShowsSurroundRoles() {
        let r = AppModel.roleChannels(listenerX: 0, listenerY: 0, speakers: [.init(x: 1.5, y: -2, width: 0, hasBass: false, volume: 1, trimDb: nil)])
        #expect(r[0].contains(5))
    }

    @Test func aRoleLineIsNeverEmpty() {
        #expect(Problems.rolesText([3], stereo: false, dx: 0.2, dy: 2) == "Centre, deep bass")   // bass only: it still says where it stands
        #expect(Problems.mainRole([3], stereo: false, dx: 0.2, dy: 2) == "Centre, deep bass")
        #expect(Problems.rolesText([], stereo: true, dx: 1, dy: 1) == "Front right")
        #expect(Problems.mainRole([], stereo: false, dx: -2, dy: 0) == "Left side")
        #expect(Problems.mainRole([], stereo: false, dx: 0, dy: -2) == "Behind you")
        #expect(Problems.rolesText([0, 2, 4, 3], stereo: false, dx: 0, dy: 1) == "Front left, centre, deep bass")   // real roles win
        #expect(Problems.mainRole([4], stereo: false, dx: 1, dy: -1) == "Surround left")
        // Stereo sends nothing on the bass channel: the fallback says where it stands, without deep bass
        #expect(Problems.rolesText([3], stereo: true, dx: 0.2, dy: 2) == "Centre")
        #expect(Problems.mainRole([3], stereo: true, dx: 0.2, dy: 2) == "Centre")
    }

    @Test func aSpeakerThatPlaysNothingHasNoRoleAndTheInspectorSaysADash() {
        let on = AppModel(sample: UISnapshots.sample())
        #expect(on.rolesLine("dell") != nil && on.rolesLine("dell", one: true) != nil)   // playing: a role on the plan and in the inspector
        #expect(on.rolesLine("tv") == nil)                                               // connected, not ticked: plays nothing
        var s = UISnapshots.sample()
        s.settings.running = false; s.running = false; s.playing = []; s.roles = [:]
        #expect(AppModel(sample: s).rolesLine("dell") == nil)                            // Surround off
    }

    @Test func theFullWidthSegmentsSayTheirValueAndFollowDisabled() {
        let c = NSSegmentedControl(labels: ["Film", "Music", "Game", "Night"], trackingMode: .selectOne, target: nil, action: nil)
        FullWidthSegments(label: "Scene", hint: "Changes several sound settings at once.", titles: ["Film", "Music", "Game", "Night"],
                          selected: nil, value: Scene.custom.title, large: false, onSelect: { _ in }).configure(c, enabled: false)
        #expect(c.accessibilityLabel() == "Scene" && c.accessibilityValue() as? String == "Custom")   // no segment chosen: VoiceOver still says Custom
        #expect(c.selectedSegment == -1 && !c.isEnabled)
        FullWidthSegments(label: "Surround", hint: "How stereo sound is spread around you.", titles: ["Stereo", "Ambience", "3D"],
                          selected: 2, value: "3D", large: false, onSelect: { _ in }).configure(c, enabled: true)
        #expect(c.accessibilityValue() as? String == "3D" && c.isEnabled)
    }

    @Test func applyingStoresWhenAndHowFarTheSpeakerWas() {
        var s = Settings()
        s.listenerX = 1; s.listenerY = 1
        s.speakers["a"] = SpeakerSettings(enabled: true, x: 4, y: 5)
        let when = Date(timeIntervalSinceReferenceDate: 5000)
        let out = AppModel.applying([CalibrationResult(uid: "a", latencyMs: 5, levelDb: -20),
                                     CalibrationResult(uid: "b", latencyMs: nil, levelDb: nil)], to: s, at: when)
        #expect(out.speakers["a"]?.calibratedAt == when && out.speakers["a"]?.calibratedDistance == 5)
        #expect(out.speakers["b"] == nil)   // not heard: nothing stored
    }

    @Test func calibrationPhasesMapBackToTheOldProgressLines() {
        #expect(CalibrationPhase.preparing.text(of: 3) == "Playing test sounds…")
        #expect(CalibrationPhase.playing(1).text(of: 3) == nil)
        #expect(CalibrationPhase.measuring(1).text(of: 3) == "Measuring speaker 2 of 3…")
    }

    @Test func failuresKeepTheirCaseAndCopy() {
        let f = { (e: Error) in CalibrationFailure(e, name: { $0 == "u" ? "Dell" : $0 }) }
        #expect(f(CalibrationError.silentMicrophone) == .silentMicrophone)
        #expect(f(CalibrationError.lateFeed).copy.title == "Your Mac was too busy")
        #expect(f(AudioError.deviceGone("u")) == .deviceGone("Dell"))
        #expect(f(AudioError.deviceGone("u")).copy.title == "Dell disconnected while lining up")
        #expect(f(AudioError.tooManySpeakers) == .other("OpenSurround can play on up to 8 speakers. Untick one to add another."))
        #expect(CalibrationFailure.noMicrophone.copy.button == nil && CalibrationFailure.micNotAllowed.copy.button == .openMicSettings)
        #expect(CalibrationFailure.droppedAudio.copy.button == .tryAgain && CalibrationFailure.other("x").copy.body == "x")
    }

    @Test func syncCheckFindsTheWorstSpeakerAndTheUnheard() {
        let report = SelfTest.summary(uids: ["a", "b", "c", "d"], offsetsMs: [[1, 1], [2, 2], [9, 9], []], underruns: [0, 0, 0, 0], clicks: 2)
        let c = SyncCheck(report, at: Date(timeIntervalSinceReferenceDate: 1))
        #expect(!c.passed && c.unheard == ["d"] && c.worstUID == "c" && c.worstOffsetMs == 7)   // median of 1, 2, 9 is 2
        let ok = SyncCheck(SelfTest.summary(uids: ["a", "b"], offsetsMs: [[1, 1], [3, 3]], underruns: [0, 0], clicks: 2), at: Date())
        #expect(ok.passed && ok.maxOffsetMs == 2 && ok.unheard.isEmpty)
    }

    @Test func rewrittenStrings() {
        #expect(AppModel.noSpeakerMessage == "Tick at least one speaker in the Room window.")
        #expect(AudioError.deviceGone("Dell").errorDescription == "Dell isn’t connected.")
        #expect(AudioError.osStatus(-1, "Dell couldn’t start. Try switching it off and on.").errorDescription == "Dell couldn’t start. Try switching it off and on.")
        #expect(Problem.captureSilent.copy(popover: true, name: { $0 }, wireless: { _ in false }).body == AppModel.captureHint)
    }

    @Test func aSpeakerThatFailsToStartNamesItOnce() {
        let name = "Dell U2724DE"
        let own = AudioError.osStatus(-1, AudioError.speakerStart(name))
        let text = AppModel.startFailureText(name: name, error: own)
        #expect(text == "Dell U2724DE couldn’t start. Try switching it off and on.")
        #expect(AppModel.startFailureText(name: name, error: AudioError.tooManySpeakers).hasPrefix("\(name): OpenSurround can play"))
        #expect(AppModel.startFailureText(name: name, error: AudioError.deviceGone(name)) == "Dell U2724DE isn’t connected.")
    }

    @Test func everyAudioErrorTextIsPlainAndEndsWithAFullStop() {
        for t in AudioError.allTexts(name: "Dell") {
            #expect(t.hasSuffix("."), "\(t)")
            #expect(!t.lowercased().contains("tap") && !t.lowercased().contains("error") && !t.contains("0x"), "\(t)")
        }
    }

    @Test func syncCheckPlaysPlainStereoAtFullMaster() {
        #expect(AppModel.syncCheckSetup.upmixMode == 0 && AppModel.syncCheckSetup.master == 1)   // as `--selftest`; the run itself needs hardware
    }

    @Test func customSceneWiredOnlyTextDoesNotSayGame() {
        #expect(AppModel.noSpeakerText(ticked: ["bt"], present: ["bt"], paused: ["bt"], game: false) == "Wired only is on. Tick a wired speaker or turn it off.")
        #expect(Problem.noSpeaker(.wiredOnly).copy(popover: true, name: { $0 }, wireless: { _ in false }).body == AppModel.wiredOnlyMessage)
    }

    @Test func commandLineKeepsItsOldCalibrationWording() {
        #expect(CalibrationError.silentMicrophone.cliText == "The microphone recorded only silence. Allow microphone access in System Settings, or pick another microphone.")
        #expect(CalibrationError.lateFeed.cliText == "The test sound could not be prepared in time — try again.")
    }

    @Test func wirelessTransportsAreBluetoothAndAirPlayOnly() {
        #expect(device("a", "x", transport: kAudioDeviceTransportTypeBluetooth).isWireless)
        #expect(device("a", "x", transport: kAudioDeviceTransportTypeAirPlay).isWireless)
        #expect(!device("a", "x", transport: kAudioDeviceTransportTypeAggregate).isWireless)   // lean: counts as wired
        #expect(!device("a", "x", transport: kAudioDeviceTransportTypeUSB).isWireless)
    }
}

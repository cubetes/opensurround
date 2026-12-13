import CoreAudio
import Foundation
import Testing
@testable import Surround

/// The set-up flow's rules (design §3.4), the Player window's words (§3.6), and the snapshot rows 36 to 50.
@MainActor
struct SetUpPlayerTests {
    private func device(_ uid: String, id: AudioDeviceID) -> AudioDevice {
        AudioDevice(id: id, uid: uid, name: uid, outputChannels: 2, inputChannels: 0, sampleRate: 48000, transport: 0, reportedLatencyMs: 10, inputLatencyMs: 0)
    }

    // MARK: steps

    @Test func sixStepsRunInOrderAndStopAtBothEnds() {
        typealias S = SetUp.Step
        #expect(S.allCases == [.welcome, .speakers, .place, .listen, .lineUp, .done] && SetUp.stepCount == 6)
        #expect(S.welcome.previous == nil && S.welcome.next == .speakers && S.lineUp.next == .done && S.done.next == nil && S.done.previous == .lineUp)
        #expect(S.allCases.map(\.rawValue) == [1, 2, 3, 4, 5, 6])
        #expect(SetUp.stepSpoken(.listen) == "Step 4 of 6")
    }

    @Test func eachStepHasTheDesignsWords() {
        #expect(SetUp.Step.allCases.map(\.title) == ["Play your Mac on all your speakers", "Which speakers should play?", "Where are they?",
                                                     "Play something", "Line up your speakers", "You’re all set"])
        #expect(SetUp.Step.welcome.body.hasPrefix("OpenSurround sends your Mac’s sound to several speakers at once"))
        #expect(SetUp.Step.place.body.hasSuffix("facing the front of the room — usually your screen."))
        #expect(SetUp.Step.allCases.map(\.symbol) == ["hifispeaker.2.fill", "hifispeaker.fill", "square.grid.3x3", "speaker.wave.3.fill", "waveform.badge.mic", "checkmark.circle"])
        #expect(SetUp.Step.allCases.map(\.secondary) == ["Skip Set-Up", nil, nil, nil, "Skip for Now", nil])
        for step in SetUp.Step.allCases where step != .done { #expect(!step.body.isEmpty) }
    }

    @Test func onlyTheSpeakersAndPlaceStepsCanBeHeldBack() {
        #expect(!SetUp.canContinue(.speakers, ticked: 0) && SetUp.canContinue(.speakers, ticked: 1))
        #expect(!SetUp.canContinue(.place, ticked: 0) && SetUp.canContinue(.place, ticked: 2))   // the plan can untick the last speaker
        for step in SetUp.Step.allCases where step != .speakers && step != .place { #expect(SetUp.canContinue(step, ticked: 0)) }
        #expect(SetUp.tickOneHelp == "Tick at least one speaker.")
        #expect(SetUp.holdBackHelp(.speakers, ticked: 0) == SetUp.tickOneHelp && SetUp.holdBackHelp(.place, ticked: 0) == "Go back and tick at least one speaker.")
        #expect(SetUp.holdBackHelp(.place, ticked: 1) == nil && SetUp.holdBackHelp(.listen, ticked: 0) == nil)
    }

    @Test func thePrimaryButtonSaysWhatItDoes() {
        func title(_ step: SetUp.Step, _ page: LineUp.Step = .prepare) -> String { SetUp.primary(step, lineUp: page) }
        #expect(title(.welcome) == "Allow Sound Capture" && title(.speakers) == "Continue" && title(.place) == "Continue" && title(.listen) == "Continue")
        #expect(title(.done) == "Finish")
        #expect(title(.lineUp) == "Start" && title(.lineUp, .running) == "Stop" && title(.lineUp, .results) == "Continue" && title(.lineUp, .stopped) == "Start")
        #expect(title(.lineUp, .failed(.micNotAllowed)) == "Open System Settings" && title(.lineUp, .failed(.droppedAudio)) == "Try Again")
        #expect(title(.lineUp, .failed(.noMicrophone)) == "Try Again")   // no button of its own: try again once one is connected
    }

    @Test func theLastStepSumsUpWhatWasSetUp() {
        #expect(SetUp.doneBody(speakers: 4, linedUp: true, lateMs: 309) == "4 speakers · Lined up · Sound is 309 ms late.")
        #expect(SetUp.doneBody(speakers: 1, linedUp: false, lateMs: 90.4) == "1 speaker · Timing is the Mac’s guess · Sound is 90 ms late.")
        #expect(SetUp.doneBody(speakers: 2, linedUp: true, lateMs: nil) == "2 speakers · Lined up.")
    }

    @Test func theListHoldsSixRowsAtTheirScaledHeightAndThePlanShrinksAtTheLargerTextSizes() {
        #expect(SetUp.listHeight(devices: 4, textScale: 1.0) == 152 && SetUp.listHeight(devices: 9, textScale: 1.0) == 224)   // six rows, then it scrolls
        #expect(abs(SetUp.listHeight(devices: 6, textScale: 1.4) - 310.4) < 1e-9 && SetUp.listHeight(devices: 0, textScale: 1.0) == 44)
        #expect(SetUp.planHeight(textScale: 1.0) == 310 && abs(SetUp.planHeight(textScale: 1.4) - 230) < 1e-9)
        #expect(SetUp.noSpeakers == "No speakers found yet.")
    }

    @Test func theSetUpPlanKeepsASmallerMarginSoTheRoomIsBigger() {
        let size = CGSize(width: 600, height: 330), room: (w: Float, d: Float) = (4.5, 4)
        #expect(RoomPlanView.compactMargin == 28 && RoomPlanView.margin == 56)
        #expect(RoomPlanView.scale(size, room: room, margin: RoomPlanView.compactMargin) > RoomPlanView.scale(size, room: room) * 1.2)
        let p = RoomPlanView.screen(1, 1, size, room: room, margin: 28)
        let back = RoomPlanView.metres(p, size, room: room, margin: 28)
        #expect(abs(back.x - 1) < 1e-4 && abs(back.y - 1) < 1e-4)
    }

    @Test func aPlayingFileCountsAsSoundHeardWhileTheTapIsOff() {
        var s = UISnapshots.sample()
        s.hasHeardSound = false; s.player = nil
        #expect(!SetUp.heard(AppModel(sample: s)))
        s.player = UISnapshots.nightDrive
        #expect(SetUp.heard(AppModel(sample: s)))
        s.player?.isPlaying = false
        #expect(!SetUp.heard(AppModel(sample: s)))
        s.hasHeardSound = true
        #expect(SetUp.heard(AppModel(sample: s)))
    }

    @Test func theMacsOwnOutputIsOfferedOnlyWhenNothingIsTicked() {
        let devices = [device("a", id: 1), device("b", id: 2)]
        #expect(SetUp.defaultTick(devices: devices, defaultID: 2, ticked: 0) == "b")
        #expect(SetUp.defaultTick(devices: devices, defaultID: 2, ticked: 1) == nil)
        #expect(SetUp.defaultTick(devices: devices, defaultID: 9, ticked: 0) == nil)
    }

    // MARK: the listen step

    @Test func theListenStatusFollowsTheSoundAndTheMeters() {
        let uids = ["dell", "onyx"]
        func status(heard: Bool = true, hint: Bool = false, _ levels: [String: Float], quiet: [String: Double] = [:]) -> SetUp.Listen {
            SetUp.listen(heard: heard, captureHint: hint, uids: uids, levels: levels, quiet: quiet)
        }
        #expect(status(heard: false, [:]) == .waiting)
        #expect(status(["dell": 0.6, "onyx": 0.2]) == .coming)
        #expect(status(["dell": 0.6, "onyx": 0], quiet: ["onyx": 4.9]) == .coming)       // silent, but not for long enough yet
        #expect(status(["dell": 0.6, "onyx": 0], quiet: ["onyx": 5]) == .silent("onyx"))
        #expect(status(["dell": 0, "onyx": 0], quiet: ["dell": 9, "onyx": 9]) == .coming)   // everything paused: no speaker is to blame
        #expect(status(heard: false, hint: true, [:]) == .blocked && status(hint: true, ["dell": 1]) == .blocked)
        #expect(SetUp.silentText("HK Onyx Studio") == "No sound from HK Onyx Studio yet. Check it’s switched on and turned up.")
    }

    @Test func aSpeakerIsPlayingWhileItsMeterIsAboveZero() {
        #expect(SetUp.word(level: 0.2) == "Playing" && SetUp.word(level: 0) == "Silent")
    }

    @Test func silenceIsTimedPerSpeakerAndForgottenWhenSoundReturns() {
        let t0 = Date(timeIntervalSince1970: 1000)
        let first = SetUp.quietSince([:], levels: ["dell": 0.5, "onyx": 0], uids: ["dell", "onyx"], now: t0)
        #expect(first == ["onyx": t0])
        let later = SetUp.quietSince(first, levels: ["dell": 0.5, "onyx": 0], uids: ["dell", "onyx"], now: t0 + 6)
        #expect(later == ["onyx": t0] && SetUp.quietSeconds(later, now: t0 + 6) == ["onyx": 6])
        #expect(SetUp.quietSince(later, levels: ["dell": 0.5, "onyx": 0.1], uids: ["dell", "onyx"], now: t0 + 7).isEmpty)
    }

    @Test func theCaptureCardNamesTheSettingAndBothButtonsExist() {
        #expect(SetUp.capture.title == "OpenSurround can’t hear your Mac")
        #expect(SetUp.capture.body.contains("System Settings › Privacy & Security › Screen & System Audio Recording"))
        #expect(SetUp.capture.body.hasSuffix("quit and reopen OpenSurround."))
    }

    // MARK: the Player

    @Test func timesReadMinutesAndSecondsUnderAnHourAndHoursAbove() {
        #expect(PlayerView.time(0) == "0:00" && PlayerView.time(42) == "0:42" && PlayerView.time(3599) == "59:59")
        #expect(PlayerView.time(3600) == "1:00:00" && PlayerView.time(724) == "12:04" && PlayerView.time(6510) == "1:48:30")
        #expect(PlayerView.time(.nan) == "0:00" && PlayerView.time(-5) == "0:00")
    }

    @Test func theElapsedTimeTakesTheTotalsForm() {
        #expect(PlayerView.time(724, total: 6510) == "0:12:04" && PlayerView.time(6510, total: 6510) == "1:48:30")
        #expect(PlayerView.time(42, total: 238) == "0:42" && PlayerView.time(5, total: .nan) == "0:05" && PlayerView.time(0, total: 3600) == "0:00:00")
    }

    @Test func thePlayButtonIsNotCalledPauseWhileStarting() {
        #expect(PlayerView.playLabel(starting: true, playing: true, ended: false) == "Starting")
        #expect(PlayerView.playLabel(starting: false, playing: true, ended: false) == "Pause")
        #expect(PlayerView.playLabel(starting: false, playing: false, ended: false) == "Play")
        #expect(PlayerView.playLabel(starting: false, playing: false, ended: true) == "Play Again")
    }

    @Test func thePositionIsSpokenInWords() {
        #expect(PlayerView.positionSpoken(position: 724, duration: 6510) == "12 minutes 4 seconds of 1 hour 48 minutes")
        #expect(PlayerView.positionSpoken(position: 42, duration: 238) == "42 seconds of 3 minutes 58 seconds")
        #expect(PlayerView.spoken(61) == "1 minute 1 second" && PlayerView.spoken(0) == "0 seconds" && PlayerView.spoken(.nan) == "0 seconds")
    }

    @Test func theBadgeSaysFiveOneOrStereoAndExplainsIt() {
        #expect(PlayerView.badgeWords(channels: 6) == "5.1" && PlayerView.badgeWords(channels: 2) == "Stereo")
        #expect(PlayerView.badgeHelp(channels: 6) == "5.1: real surround from the file. Each sound comes from where the film-maker put it.")
        #expect(PlayerView.badgeHelp(channels: 2) == "Stereo: OpenSurround spreads it using your Surround setting (3D, Ambience or Stereo).")
    }

    @Test func eachWayAFileFailsHasItsOwnWords() {
        typealias E = AppModel.OpenError
        #expect(E(fileName: "x", error: .noAudioTrack).kind == .noSound && E(fileName: "x", error: .protected).kind == .protected
                && E(fileName: "x", error: .unreadable("why")).kind == .unreadable)
        let bad = PlayerView.errorCopy(E(fileName: "Holiday.mkv", kind: .unreadable))
        #expect(bad.title == "Can’t play “Holiday.mkv”" && bad.body == "macOS can’t open this kind of file. MP4, MOV and M4A files work. MKV files don’t yet.")
        let locked = PlayerView.errorCopy(E(fileName: "Film.m4v", kind: .protected))
        #expect(locked.title == "“Film.m4v” is copy-protected" && locked.body == "OpenSurround can’t play protected films or music.")
        let mute = PlayerView.errorCopy(E(fileName: "Clip.mov", kind: .noSound))
        #expect(mute.title == "“Clip.mov” has no sound" && mute.body == "Choose a file with sound.")
    }

    // MARK: the Ended page

    private let url = URL(fileURLWithPath: "/tmp/The Long Night.mp4")

    @Test func aFileThatPlayedToItsEndIsKeptAtTheEndOfItsLengthAndTheAnnouncementNamesIt() {
        let e = AppModel.ended(UISnapshots.longNight, url: url, failed: false)
        #expect(e?.url == url && e?.state.position == e?.state.duration && e?.state.isPlaying == false && e?.state.isStarting == false)
        #expect(e?.state.hasVideo == true && e?.state.channels == 6 && e?.state.fileName == "The Long Night.mp4")   // the window keeps the film's size
        #expect(AppModel.ended(UISnapshots.longNight, url: url, failed: true) == nil)   // a read failure is a message, not an ending
        #expect(AppModel.finishedText("The Long Night.mp4") == "Finished playing The Long Night.mp4")
    }

    @Test func stoppingOrClosingThePlayerForgetsTheEndedFile() {
        var s = UISnapshots.sample()
        s.endedFile = AppModel.ended(UISnapshots.nightDrive, url: url, failed: false)
        let m = AppModel(sample: s)
        #expect(m.endedFile != nil && m.player == nil)
        m.stopFile()   // what closing the window does too
        #expect(m.endedFile == nil)
    }

    @Test func aFileThatWillNotOpenLeavesItsReasonOnlyWhenNothingPlays() {
        let m = AppModel(sample: UISnapshots.sample())
        #expect(m.openFailed(FilePlayerError.protected, url: URL(fileURLWithPath: "/tmp/Film.m4v")) == true)
        #expect(m.openError == .init(fileName: "Film.m4v", kind: .protected) && m.player == nil)
        var s = UISnapshots.sample()
        s.player = UISnapshots.nightDrive
        let playing = AppModel(sample: s)
        #expect(playing.openFailed(FilePlayerError.noAudioTrack, url: URL(fileURLWithPath: "/tmp/Clip.mov")) == false)
        #expect(playing.openError == nil && playing.player == UISnapshots.nightDrive && playing.message != nil)   // it keeps playing; the menu says why
    }

    // MARK: snapshot rows 36 to 48

    @Test func theSetUpAndPlayerRowsHaveTheDesignsNamesAndSizes() {
        #expect(UISnapshots.table.count == 50)   // ruled 2026-12-12: task 17b adds 49 and 50
        let rows = UISnapshots.table.dropFirst(35)
        #expect(rows.map(\.file) == [
            "36-setup-1-welcome-light-std.png", "37-setup-2-speakers-light-std.png", "38-setup-3-place-light-std.png",
            "39-setup-4-listen-light-std.png", "40-setup-4-capture-light-std.png", "41-setup-5-micblocked-dark-std.png",
            "42-setup-6-done-light-std.png", "43-setup-2-speakers-dark-largest.png", "44-player-video-light-std.png",
            "45-player-video-dark-std.png", "46-player-audio-light-std.png", "47-player-error-light-std.png",
            "48-player-audio-dark-largest.png", "49-room-suggest-light-std.png", "50-room-suggest-dark-std.png"])
        #expect(UISnapshots.table.map(\.number) == Array(1...50) && Set(UISnapshots.table.map(\.file)).count == 50)
        #expect(rows.prefix(8).allSatisfy { $0.size == CGSize(width: 760, height: 620) })
        #expect(UISnapshots.shot(named: "44")?.size == CGSize(width: 960, height: 600) && UISnapshots.shot(named: "45")?.size == CGSize(width: 960, height: 600))
        #expect(UISnapshots.shot(named: "46")?.size == CGSize(width: 420, height: 520) && UISnapshots.shot(named: "48")?.size == CGSize(width: 420, height: 560))   // the fixed window grows 100 pt per +1.0 of text scale
        #expect(UISnapshots.shot(named: "setup-1-welcome")?.number == 36 && UISnapshots.shot(named: "player-error")?.number == 47)
    }

    @Test func theSetUpAndPlayerSamplesShowTheStatesTheirNamesPromise() {
        func model(_ n: Int) -> AppModel { AppModel(sample: UISnapshots.shot(named: String(format: "%02d", n))!.sample()) }
        #expect((36...43).allSatisfy { !model($0).settings.onboarded })
        let two = model(37)
        #expect(two.devices.count == 6 && two.settings.speakers.filter(\.value.enabled).map(\.key) == ["dell"])
        #expect(model(38).playing.count == 4)
        let listen = model(39)
        #expect(listen.hasHeardSound && listen.levels["onyx"] == 0 && (listen.levels["dell"] ?? 0) > 0 && !listen.showsCaptureHint)
        let blocked = model(40)
        #expect(blocked.showsCaptureHint && blocked.levels.values.allSatisfy { $0 == 0 })
        #expect(model(41).lineUpOutcome == .failed(.micNotAllowed))
        #expect(model(42).totalDelayMs == 309)
        #expect(UISnapshots.shot(named: "43")?.textSize == "largest" && UISnapshots.shot(named: "43")?.appearance == "dark")
        #expect(model(44).player?.channels == 6 && model(44).player?.hasVideo == true && model(44).player?.isPlaying == true)
        #expect(model(45).player?.isPlaying == false)
        let audio = model(46).player
        #expect(audio?.hasVideo == false && audio?.channels == 2 && audio?.title == "Night Drive" && audio?.artist == "Coastal Lights" && audio?.artwork == nil)
        #expect(model(47).player == nil && model(47).openError == .init(fileName: "Holiday.mkv", kind: .unreadable))
        #expect(UISnapshots.shot(named: "48")?.textSize == "largest")
    }

    // MARK: the test host stays quiet

    @Test func askingForCaptureDoesNothingInTheTestHost() async {
        let m = AppModel(sample: UISnapshots.sample())
        await m.askForCapture()   // would start a tap and mute the Mac if it ran
        #expect(isUnitTestHost && m.isRunning == m.settings.running)
    }

    @Test func askingForCaptureChangesNothingTheScreensShow() async {
        let m = AppModel(sample: UISnapshots.sample())
        let before = (m.message, m.hasHeardSound, m.showsCaptureHint, m.devices, m.playing, m.levels, m.settings)
        await m.askForCapture()
        #expect(m.message == before.0 && m.hasHeardSound == before.1 && m.showsCaptureHint == before.2)
        #expect(m.devices == before.3 && m.playing == before.4 && m.levels == before.5 && m.settings == before.6)
    }
}

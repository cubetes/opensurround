import CoreAudio
import Foundation
import Testing
@testable import Surround

/// The popover's words and rules (design §3.1 to §3.8), the snapshot table, and the model rules the popover leans on.
@MainActor
struct PopoverTests {
    @Test func statusLineFollowsTheDesignTableInOrder() {
        func line(running: Bool = true, liningUp: Bool = false, file: String? = nil, playing: Int = 4, linedUp: Bool = true) -> String {
            Problems.statusLine(running: running, liningUp: liningUp, file: file, playing: playing, linedUp: linedUp)
        }
        #expect(line(running: false, liningUp: true, file: "a.mp4") == "Off — your Mac plays sound as usual.")
        #expect(line(liningUp: true, file: "a.mp4") == "Lining up speakers…")
        #expect(line(file: "The Long Night.mp4") == "Playing “The Long Night.mp4”")
        #expect(line(playing: 0) == "On, but no speaker is playing")
        #expect(line(playing: 1) == "Playing on 1 speaker · Lined up")
        #expect(line(playing: 4) == "Playing on 4 speakers · Lined up")
        #expect(line(playing: 4, linedUp: false) == "Playing on 4 speakers · Timing is the Mac’s guess")
    }

    @Test func menuBarLabelSaysOffOnOrWhatNeedsAttention() {
        #expect(Problems.menuBarLabel(running: false, playing: 4, attention: "x") == "OpenSurround, off")
        #expect(Problems.menuBarLabel(running: true, playing: 4, attention: nil) == "OpenSurround, on, playing on 4 speakers")
        #expect(Problems.menuBarLabel(running: true, playing: 1, attention: nil) == "OpenSurround, on, playing on 1 speaker")
        #expect(Problems.menuBarLabel(running: true, playing: 0, attention: nil) == "OpenSurround, on")
        #expect(Problems.menuBarLabel(running: true, playing: 4, attention: "HK Onyx Studio is stuttering")
                == "OpenSurround, needs attention: HK Onyx Studio is stuttering")
    }

    @Test func soundFromValueNamesTheFirstAppAndCountsTheRest() {
        #expect(Problems.sourceText([]) == "Everything")
        #expect(Problems.sourceText(["Spotify"]) == "Spotify")
        #expect(Problems.sourceText(["Spotify", "Safari", "Music"]) == "Spotify and 2 more")
    }

    @Test func sceneHelperAndSymbolAreTheDesignsCopy() {
        #expect(Scene.film.helper == "Clearer voices and full surround." && Scene.film.symbol == "film")
        #expect(Scene.music.helper == "Wide, natural sound with gentle surround." && Scene.music.symbol == "music.note")
        #expect(Scene.game.helper == "Wired speakers only, so sound is less late." && Scene.game.symbol == "gamecontroller.fill")
        #expect(Scene.night.helper == "Evens out loud moments and softens bass." && Scene.night.symbol == "moon.fill")
        #expect(Scene.custom.helper == "Your own settings. Pick a scene to reset them." && Scene.custom.symbol == "slider.horizontal.3")
    }

    @Test func everySpeakerStateHasItsGlyphAndWords() {
        typealias S = Problems.SpeakerState
        let table: [(S, String, String, Bool)] = [
            (.disconnected, "speaker.slash.fill", "Not connected", false),
            (.pausedForGame, "pause.fill", "Paused for Game", false),
            (.stuttering(6), "exclamationmark.triangle.fill", "Stuttering", true),
            (.notHeard, "exclamationmark.triangle.fill", "Couldn’t hear it", true),
            (.moved, "arrow.up.and.down.and.arrow.left.and.right", "Moved since lining up", false),
            (.measured, "checkmark", "Lined up", false),
            (.guess, "circle.dashed", "Mac’s guess", false),
        ]
        for (state, symbol, words, warning) in table {
            #expect(state.symbol == symbol && state.words == words && state.isWarning == warning)
        }
    }

    @Test func rowValuesForVoiceOver() {
        #expect(Problems.rowValue(.measured, playing: true, silent: false) == "Playing, lined up")
        #expect(Problems.rowValue(.guess, playing: true, silent: false) == "Playing, Mac’s guess")
        #expect(Problems.rowValue(.measured, playing: true, silent: true) == "Silent")
        #expect(Problems.rowValue(.measured, playing: false, silent: true) == "Lined up")
        #expect(Problems.rowValue(.stuttering(6), playing: true, silent: false) == "Stuttering, 6 dropouts in the last minute")
        #expect(Problems.rowValue(.disconnected, playing: false, silent: true) == "Not connected")
        #expect(Problems.rowValue(.pausedForGame, playing: false, silent: true) == "Paused for Game")
    }

    @Test func deviceGlyphFollowsTheTransport() {
        #expect(Style.deviceSymbol(transport: kAudioDeviceTransportTypeBuiltIn) == "laptopcomputer")
        #expect(Style.deviceSymbol(transport: kAudioDeviceTransportTypeDisplayPort) == "display")
        #expect(Style.deviceSymbol(transport: kAudioDeviceTransportTypeThunderbolt) == "display")
        #expect(Style.deviceSymbol(transport: kAudioDeviceTransportTypeHDMI) == "tv")
        #expect(Style.deviceSymbol(transport: kAudioDeviceTransportTypeBluetooth) == "hifispeaker.fill")
        #expect(Style.deviceSymbol(transport: kAudioDeviceTransportTypeBluetoothLE) == "hifispeaker.fill")
        #expect(Style.deviceSymbol(transport: kAudioDeviceTransportTypeUSB) == "speaker.wave.2.fill")
        #expect(Style.deviceSymbol(transport: 0) == "speaker.wave.2.fill")
        #expect(Style.deviceSymbol(transport: kAudioDeviceTransportTypeHDMI, connected: false) == "speaker.slash.fill")
    }

    // MARK: snapshot table

    @Test func theTableHasExactlyTheDesignsFirstTwelveFiles() {
        #expect(UISnapshots.table.prefix(12).map(\.file) == [
            "01-menubar-icons-light-std.png", "02-menubar-icons-dark-std.png", "03-popover-off-light-std.png",
            "04-popover-on-light-std.png", "05-popover-on-dark-std.png", "06-popover-stutter-light-std.png",
            "07-popover-capture-dark-std.png", "08-popover-nospeaker-light-std.png", "09-popover-source-light-std.png",
            "10-popover-file-light-std.png", "11-popover-game-dark-std.png", "12-popover-on-light-largest.png"])
        #expect(Set(UISnapshots.table.map(\.file)).count == UISnapshots.table.count)
    }

    @Test func showUINamesFindTheirShot() {
        #expect(UISnapshots.shot(named: "04")?.file == "04-popover-on-light-std.png")
        #expect(UISnapshots.shot(named: "popover-on")?.number == 4)   // the first of the three
        #expect(UISnapshots.shot(named: "12-popover-on-light-largest.png")?.number == 12)
        #expect(UISnapshots.shot(named: "99") == nil)
    }

    @Test func indexJSONRoundTripsAndNamesEveryFileWritten() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("surround-snapshots-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let shots = [UISnapshots.table[0], UISnapshots.table[2]]
        #expect(UISnapshots.run(dir: dir.path, shots: shots) == 0)
        let index = try JSONDecoder().decode([UISnapshots.Entry].self, from: Data(contentsOf: dir.appendingPathComponent("index.json")))
        #expect(index == shots.map(\.entry))
        #expect(index[1] == .init(file: "03-popover-off-light-std.png", screen: "popover", state: "off", appearance: "light", textSize: "std"))
        for entry in index { #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent(entry.file).path)) }
    }

    @Test func everyShotsSampleBuildsAModelThatNeverTouchesAudio() {
        for shot in UISnapshots.table.prefix(12) {
            let m = AppModel(sample: shot.sample())
            #expect(m.isRunning == m.settings.running)
        }
    }

    @Test func sampleHasTheDesignsMicrophoneAppsAndFiles() throws {
        let m = AppModel(sample: UISnapshots.sample())
        #expect(m.microphone?.name == "iPhone Microphone")
        #expect(m.appChoices.map(\.name) == ["Music", "Safari", "Spotify"] && m.settings.captureApps == ["com.spotify.client"])
        let when = try #require(m.settings.speakers["dell"]?.calibratedAt)
        let parts = Calendar.current.dateComponents([.hour, .minute], from: when)
        #expect(parts.hour == 14 && parts.minute == 2 && Calendar.current.isDateInToday(when))
        #expect(UISnapshots.longNight.channels == 6 && UISnapshots.longNight.hasVideo && UISnapshots.longNight.duration == 6510)
        #expect(UISnapshots.nightDrive.channels == 2 && !UISnapshots.nightDrive.hasVideo && UISnapshots.nightDrive.duration == 238)
    }

    // MARK: model rules the popover leans on

    @Test func theStatusLineAndIconLabelComeFromTheModel() {
        let m = AppModel(sample: UISnapshots.sample())
        #expect(m.statusLine == "Playing on 4 speakers · Lined up")
        #expect(m.menuBarLabel == "OpenSurround, needs attention: HK Onyx Studio is stuttering")
        var s = UISnapshots.sample()
        s.settings.speakers["onyx"]?.measuredLatencyMs = nil
        #expect(AppModel(sample: s).statusLine == "Playing on 4 speakers · Timing is the Mac’s guess")
        s.settings.speakers["onyx"]?.measuredLatencyMs = 228
        s.settings.speakers["onyx"]?.y = 3   // more than 0.5 m further from the listener than when it was lined up
        #expect(AppModel(sample: s).statusLine.hasSuffix("Timing is the Mac’s guess"))
    }

    @Test func bannerWordsUseTheDevicesNameAndTransport() {
        let m = AppModel(sample: UISnapshots.sample())
        let copy = m.copy(of: .stuttering("onyx", 6), popover: true)
        #expect(copy.title == "HK Onyx Studio is stuttering" && copy.button == .wiredOnly)
        #expect(m.copy(of: .stuttering("dell", 6), popover: true).button == nil)   // wired: nothing to switch off
    }

    @Test func choosingASceneWritesItsWholeValueSet() {
        let m = AppModel(sample: UISnapshots.sample())
        m.choose(.night)
        #expect(m.settings.scene == .night && m.settings.night == 1 && m.settings.sceneValues == Scene.night.values)
    }

    @Test func aLostSpeakerThatIsUntickedNoLongerRaisesTheBanner() {
        var s = UISnapshots.sample()
        s.lostDuringPlay = ["stage"]
        let m = AppModel(sample: s)
        #expect(m.problems.contains(.lost("stage")))
        m.settings.speakers["stage"]?.enabled = false
        #expect(!m.problems.contains(.lost("stage")))
    }

    @Test func aDismissedInfoReturnsAfterItsProblemWentAwayEvenWithoutAudio() {
        let m = AppModel(sample: UISnapshots.sample())
        m.settings.speakers["onyx"]?.measuredLatencyMs = nil   // no engine runs, so syncMixing never cleans
        m.dismiss(.guessing)
        #expect(m.dismissedInfos == [Problem.guessing.id])
        m.settings.running = false   // info problems exist only while Surround is on
        #expect(m.dismissedInfos.isEmpty)
    }

    @Test func chosenAppsThatAreNotRunningStayInTheChooser() {
        var s = UISnapshots.sample()
        s.settings.captureApps = ["com.example.gone"]
        let apps = AppModel(sample: s).appChoices
        #expect(apps.map(\.bundleID) == ["com.example.gone", "com.apple.Music", "com.apple.Safari", "com.spotify.client"])   // a name it cannot find is its id
        #expect(apps.first { $0.bundleID == "com.example.gone" }?.isRunning == false)
    }

    // Ruled spec change (2026-12-12): the cap is the screen's visible height minus 40 pt, not 640 pt; whole rows, at least 3.
    @Test func theSpeakerListScrollsOnlyWhenThePopoverWouldPassTheScreen() {
        let limit: CGFloat = 860   // a 900 pt screen
        #expect(MenuPopover.scrollCap(total: 500, listNatural: 112, listShown: 112, rows: 4, limit: limit) == nil)
        #expect(MenuPopover.scrollCap(total: 860, listNatural: 224, listShown: 224, rows: 8, limit: limit) == nil)   // exactly the limit: no scroll
        #expect(MenuPopover.scrollCap(total: 900, listNatural: 224, listShown: 224, rows: 8, limit: limit) == 168)   // 6 whole rows fit
        #expect(MenuPopover.scrollCap(total: 860, listNatural: 224, listShown: 168, rows: 8, limit: limit) == 168)   // stable once capped
        #expect(MenuPopover.scrollCap(total: 900, listNatural: 224, listShown: 28, rows: 8, limit: limit) == 84)     // never fewer than 3 rows
        #expect(MenuPopover.scrollCap(total: 900, listNatural: 56, listShown: 56, rows: 2, limit: limit) == 56)      // a short list is never cut
    }
}

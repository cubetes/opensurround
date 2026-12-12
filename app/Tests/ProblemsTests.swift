import Foundation
import Testing
@testable import Surround

struct ProblemsTests {
    private func names(_ uid: String) -> String { ["a": "Dell", "b": "Onyx", "c": "Stage"][uid] ?? uid }

    @Test func nothingWrongListsNothing() {
        #expect(Problems.problems(from: .init(running: true)).isEmpty)
    }

    @Test func orderFollowsTheDesignTable() {
        var i = Problems.Inputs(running: true)
        i.startFailure = "x"; i.noSpeaker = .nothingTicked; i.captureSilent = true; i.lost = ["b", "a"]
        i.stuttering = ["c": 4, "a": 9]; i.notHeard = ["b", "a"]; i.micBlocked = true; i.moved = ["a"]
        i.noRear = true; i.guessing = true; i.notice = "Waiting"
        #expect(Problems.problems(from: i) == [
            .startFailed("x"), .noSpeaker(.nothingTicked), .captureSilent, .lost("a"), .lost("b"),
            .stuttering("a", 9), .stuttering("c", 4), .notHeard(["a", "b"]), .micBlocked, .moved(["a"]),
            .noRear, .guessing, .notice("Waiting")])
    }

    @Test func liveProblemsNeedSurroundOn() {
        var i = Problems.Inputs(running: false)
        i.startFailure = "x"; i.captureSilent = true; i.lost = ["a"]; i.noRear = true; i.guessing = true; i.notHeard = ["a"]; i.moved = ["b"]
        #expect(Problems.problems(from: i) == [.notHeard(["a"]), .moved(["b"])])   // the line-up facts stay
    }

    @Test func severityAndWhereTheyShow() {
        #expect(Problem.startFailed("x").severity == .error && Problem.captureSilent.severity == .error)
        #expect(Problem.lost("a").severity == .warning && Problem.micBlocked.severity == .warning)
        #expect(Problem.moved(["a"]).severity == .info && Problem.notice("x").severity == .info)
        #expect(Problem.lost("a").marksMenuBar && Problem.stuttering("a", 3).marksMenuBar)
        #expect(!Problem.notice("x").marksMenuBar && !Problem.notHeard(["a"]).marksMenuBar && !Problem.noRear.marksMenuBar)
        #expect(Problem.noSpeaker(.nothingTicked).inPopover && !Problem.guessing.inPopover && !Problem.micBlocked.inPopover)
    }

    @Test func copyIsTheDesignsCopy() {
        func c(_ p: Problem, popover: Bool = true, wireless: Bool = false) -> Problem.Copy { p.copy(popover: popover, name: names, wireless: { _ in wireless }) }
        #expect(c(.lost("a")).title == "Dell disconnected" && c(.lost("a")).button == .dismiss)
        #expect(c(.noSpeaker(.nothingTicked)).body == "Tick at least one speaker in the Room window." && c(.noSpeaker(.nothingTicked)).button == .openRoom)
        #expect(c(.noSpeaker(.nothingTicked), popover: false).body == "Tick at least one speaker in the list." && c(.noSpeaker(.nothingTicked), popover: false).button == nil)
        #expect(c(.stuttering("b", 6), wireless: true).button == .wiredOnly)
        #expect(c(.stuttering("b", 6), wireless: true).body?.contains("6 dropouts") == true)
        #expect(c(.stuttering("a", 4)).button == nil && c(.stuttering("a", 4)).body?.contains("Your Mac may be busy") == true)
        #expect(c(.notHeard(["a"])).title == "Couldn’t hear Dell")
        #expect(c(.notHeard(["a", "b", "c"])).title == "Couldn’t hear 3 speakers")
        #expect(c(.notHeard(["a", "b", "c"])).body?.hasPrefix("Dell, Onyx and Stage. ") == true)
        #expect(c(.moved(["a", "b"])).body == "You moved Dell and Onyx since lining up. Lining up again keeps the loudness balanced.")
        #expect(c(.startFailed("Boom")).body == "Boom" && c(.startFailed("Boom")).button == .tryAgain)
        #expect(c(.notice("Waiting for Spotify to play.")).title == "Waiting for Spotify to play.")
        #expect(ProblemButton.openMicSettings.title == "Open System Settings")
    }

    @Test func listJoinsWithAnd() {
        #expect(Problems.list([]) == "" && Problems.list(["A"]) == "A")
        #expect(Problems.list(["A", "B"]) == "A and B" && Problems.list(["A", "B", "C"]) == "A, B and C")
    }

    @Test func stutterNeedsThreeAndClearsAtZero() {
        #expect(Problems.stutterers(previous: [], counts: ["a": 2, "b": 3]) == ["b": 3])
        #expect(Problems.stutterers(previous: ["a"], counts: ["a": 1]) == ["a": 1])    // stays on while above 0
        #expect(Problems.stutterers(previous: ["a"], counts: ["a": 0]).isEmpty)        // clears at 0
        #expect(Problems.stutterers(previous: [], counts: ["a": 1]).isEmpty)           // never started
    }

    @Test func dropoutsInTheLastMinute() {
        #expect(Problems.dropoutsInLastMinute([]) == 0 && Problems.dropoutsInLastMinute([5]) == 0)
        #expect(Problems.dropoutsInLastMinute([1, 1, 4, 7]) == 6)
        let long = [UInt64(100)] + [UInt64](repeating: 103, count: 60) + [110]   // 62 samples: the first falls out
        #expect(Problems.dropoutsInLastMinute(long) == 7)
        #expect(Problems.dropoutsInLastMinute([9, 2]) == 0)   // a reset never goes negative
    }

    @Test func meterMapsMinus50ToZeroDbOntoZeroToOne() {
        #expect(Problems.meterFraction(peak: 0) == 0 && Problems.meterFraction(peak: .nan) == 0 && Problems.meterFraction(peak: -1) == 0)
        #expect(Problems.meterFraction(peak: 1) == 1 && Problems.meterFraction(peak: 4) == 1)
        #expect(Problems.meterFraction(peak: 0.001) == 0)   // -60 dB is below the floor
        #expect(abs(Problems.meterFraction(peak: 0.0316228) - 0.4) < 1e-3)   // -30 dB
        #expect(abs(Problems.meterFraction(peak: 0.1) - 0.6) < 1e-3)         // -20 dB
        #expect(Problems.meterFraction(peak: 1e-6) == 0)
    }

    @Test func holdRisesAtOnceAndFallsTwentyDbASecondAt15Hz() {
        #expect(Problems.held(peak: 0.9, previous: 0.2) == 0.9)
        var p: Float = 1
        for _ in 0..<15 { p = Problems.held(peak: 0, previous: p) }   // one second of polls
        #expect(abs(20 * log10f(p) + 20) < 0.05)
        #expect(Problems.held(peak: 0, previous: 0) == 0)
    }

    @Test func whereTextReadsLikeAPerson() {
        #expect(Problems.whereText(dx: -0.4, dy: 1.3) == "1.3 m ahead, 0.4 m left")
        #expect(Problems.whereText(dx: 0, dy: 1.3) == "1.3 m straight ahead")
        #expect(Problems.whereText(dx: 0.7, dy: -1.5) == "1.5 m behind you, 0.7 m right")
        #expect(Problems.whereText(dx: 0.7, dy: 0) == "0.7 m right")
        #expect(Problems.whereText(dx: 0.01, dy: -0.02) == "Right where you sit")
        #expect(Problems.whereText(dx: -0.4, dy: 1.3, readout: true) == "0.4 m left · 1.3 m ahead")
        #expect(Problems.listenerText(x: 0, y: 0) == "At the room’s centre")
        #expect(Problems.listenerText(x: 1, y: -0.5) == "1.0 metres right of the room’s centre, 0.5 metres behind it")
    }

    @Test func rolesInWords() {
        #expect(Problems.rolesText([0, 2, 4, 5], stereo: false) == "Front left, centre, surround left")
        #expect(Problems.rolesText([], stereo: false) == "—")
        #expect(Problems.rolesText([0, 1], stereo: true) == "Left and right")
        #expect(Problems.rolesText([1], stereo: true) == "Right")
        #expect(Problems.roleNames([3], stereo: false) == ["deep bass"])
        // deep bass is a box ticked, not a place: it comes last, and a marker's one role line is its place
        #expect(Problems.roleNames([3, 4], stereo: false) == ["surround left", "deep bass"])
        #expect(Problems.rolesText([3, 4, 5], stereo: false) == "Surround left, surround right, deep bass")
        #expect(Problems.rolesText([0, 2, 4, 3], stereo: false) == "Front left, centre, deep bass")
        #expect(Problems.mainRole([3, 4], stereo: false) == "Surround left")
        #expect(Problems.mainRole([3], stereo: false) == "Deep bass")
    }

    @Test func speakerStateFirstMatchWins() {
        func s(connected: Bool = true, paused: Bool = false, scene: Scene = .music, stutter: Int? = nil, notHeard: Bool = false, moved: Bool = false, measured: Bool = true) -> Problems.SpeakerState {
            Problems.state(connected: connected, paused: paused, scene: scene, stuttering: stutter, notHeard: notHeard, moved: moved, measured: measured)
        }
        #expect(s(connected: false, paused: true) == .disconnected)
        #expect(s(paused: true, scene: .game) == .pausedForGame && s(paused: true).words == "Paused: wired only.")
        #expect(s(stutter: 5, notHeard: true) == .stuttering(5))
        #expect(s(notHeard: true, moved: true) == .notHeard)
        #expect(s(moved: true) == .moved && s() == .measured && s(measured: false) == .guess)
        #expect(Problems.SpeakerState.stuttering(3).isWarning && Problems.SpeakerState.notHeard.isWarning && !Problems.SpeakerState.moved.isWarning)
    }
}

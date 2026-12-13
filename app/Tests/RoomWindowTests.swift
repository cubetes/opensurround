import CoreAudio
import Foundation
import Testing
@testable import Surround

/// The Room window's rules: plan editing, the sidebar's lists, the inspectors' words, and the snapshot table rows 13 to 26.
@MainActor
struct RoomWindowTests {
    private let room = (w: Float(4.5), d: Float(4))

    // MARK: plan editing

    @Test func aFinishedDragLandsOnTheTenthOrTheCentimetreWithOption() {
        #expect(PlanEdit.landing(PlanSpot(x: 0.46, y: -1.23), fine: false, room: room) == PlanSpot(x: 0.5, y: -1.2))
        #expect(PlanEdit.landing(PlanSpot(x: 0.46, y: -1.23), fine: true, room: room) == PlanSpot(x: 0.46, y: -1.23))
        // snapping never leaves the room: 2.25 m is the wall, and 2.3 is the nearest tenth
        #expect(PlanEdit.landing(PlanSpot(x: 2.26, y: 0), fine: false, room: room).x == 2.25)
    }

    @Test func arrowStepsAreATenthAndHalfAMetreWithShiftAndUpIsTheFront() {
        #expect(PlanEdit.nudge(.up, big: false) == (0, 0.1) && PlanEdit.nudge(.down, big: false) == (0, -0.1))
        #expect(PlanEdit.nudge(.left, big: false) == (-0.1, 0) && PlanEdit.nudge(.right, big: true) == (0.5, 0))
        #expect(PlanEdit.nudge(.up, big: true) == (0, 0.5))
    }

    @Test func markersStayInsideTheRoomToTheCentimetre() {
        #expect(PlanEdit.clamped(PlanSpot(x: 9, y: -9), room: room) == PlanSpot(x: 2.25, y: -2))
        #expect(PlanEdit.clamped(PlanSpot(x: .nan, y: 0.123), room: room) == PlanSpot(x: 0, y: 0.12))
        var s = Settings()
        s.roomWidth = 4; s.roomDepth = 4; s.speakers["a"] = SpeakerSettings(enabled: true)
        s.place("a", at: PlanSpot(x: 7, y: 7)); s.place(Settings.listenerID, at: PlanSpot(x: -7, y: 0))
        #expect(s.spot(of: "a") == PlanSpot(x: 2, y: 2) && s.spot(of: Settings.listenerID) == PlanSpot(x: -2, y: 0))
        s.place("ghost", at: PlanSpot(x: 1, y: 1))   // not a speaker: nothing is created
        #expect(s.speakers["ghost"] == nil)
    }

    private func undoManager() -> UndoManager {
        let u = UndoManager()
        u.groupsByEvent = false
        return u
    }

    @Test func aMoveIsOneUndoStepAndItsRedoComesBack() {
        let m = AppModel(sample: UISnapshots.sample())
        let u = undoManager()
        let old = m.settings.spot(of: "dell"), new = PlanSpot(x: 1, y: 1)
        u.beginUndoGrouping()
        RoomPlanView.commit("dell", from: old, to: new, name: "Move Dell U2724DE", model: m, undo: u)
        u.endUndoGrouping()
        #expect(m.settings.spot(of: "dell") == new && u.canUndo && u.undoActionName == "Move Dell U2724DE")
        u.undo()
        #expect(m.settings.spot(of: "dell") == old && u.canRedo)
        u.redo()
        #expect(m.settings.spot(of: "dell") == new)
        u.undo()
        #expect(m.settings.spot(of: "dell") == old && !u.canUndo)
    }

    @Test func aMoveThatChangesNothingRegistersNoUndo() {
        let m = AppModel(sample: UISnapshots.sample())
        let u = undoManager()
        let at = m.settings.spot(of: "dell")
        // no group is open: registering anything would raise, so reaching the end proves nothing was registered
        RoomPlanView.commit("dell", from: at, to: at, name: "Move", model: m, undo: u)
        #expect(!u.canUndo)
    }

    @Test func aMoveToTheWallUndoesToWhereItWas() {
        let m = AppModel(sample: UISnapshots.sample())   // the room is 4.5 x 4 m
        let u = undoManager()
        let old = m.settings.spot(of: "mba")
        u.beginUndoGrouping()
        RoomPlanView.commit("mba", from: old, to: PlanSpot(x: 50, y: 50), name: "Move", model: m, undo: u)
        u.endUndoGrouping()
        #expect(m.settings.spot(of: "mba") == PlanSpot(x: 2.25, y: 2))
        u.undo()
        #expect(m.settings.spot(of: "mba") == old)
    }

    @Test func stopUsingUntickAndUndoTicksAgain() {
        let m = AppModel(sample: UISnapshots.sample())
        let u = undoManager()
        u.beginUndoGrouping()
        RoomPlanView.setUsed("onyx", false, name: "HK Onyx Studio", model: m, undo: u)
        u.endUndoGrouping()
        #expect(m.settings.speakers["onyx"]?.enabled == false && u.undoActionName == "Stop Using HK Onyx Studio")
        u.undo()
        #expect(m.settings.speakers["onyx"]?.enabled == true)
        // already off: no step is registered
        let m2 = AppModel(sample: UISnapshots.sample()), u2 = undoManager()
        RoomPlanView.setUsed("tv", false, name: "TV", model: m2, undo: u2)   // no group open: registering would raise
        #expect(!u2.canUndo)
    }

    @Test func aNewSpeakerIsPlacedInsideARoomSmallerThanTheDefaultCircle() {
        func device(_ uid: String) -> AudioDevice {
            AudioDevice(id: 1, uid: uid, name: uid, outputChannels: 2, inputChannels: 0, sampleRate: 48000, transport: 0, reportedLatencyMs: 10, inputLatencyMs: 0)
        }
        var s = AppModel.SampleState()
        s.devices = [device("a"), device("b")]
        s.settings.roomWidth = 2; s.settings.roomDepth = 2
        let m = AppModel(sample: s)
        m.settings.speakers["a"] = SpeakerSettings(enabled: true)
        m.settings.speakers["b"] = SpeakerSettings(enabled: true)
        for uid in ["a", "b"] {
            let sp = m.settings.speakers[uid]!
            #expect(sp.placed && abs(sp.x) <= 1 && abs(sp.y) <= 1)
        }
    }

    @Test func theDragReadoutAndMarkerWordsMatchTheDesign() {
        #expect(Problems.whereText(dx: -1.5, dy: -1.3, readout: true) == "1.5 m left · 1.3 m behind you")
        #expect(Problems.mainRole([0, 2], stereo: false) == "Front left")
        #expect(Problems.mainRole([4], stereo: false) == "Surround left")
        #expect(Problems.mainRole([0, 1], stereo: true) == "Left and right")
        #expect(Problems.mainRole([], stereo: false) == nil)
        #expect(PlanEdit.puckValue(where: "1.3 m ahead, 0.4 m left", roles: Problems.rolesText([0, 2], stereo: false), level: "playing")
                == "1.3 m ahead, 0.4 m left. Plays Front left, centre. playing.")
        #expect(PlanEdit.puckValue(where: "Right where you sit", roles: nil, level: nil) == "Right where you sit.")
        // the spoken value carries deep bass too, as the inspector's line does
        #expect(PlanEdit.puckValue(where: "x", roles: Problems.rolesText([0, 2, 4, 3], stereo: false), level: nil) == "x. Plays Front left, centre, deep bass.")
        #expect(PlanEdit.summary(speakers: 4, running: true, effectsOff: false) == "4 speakers. Surround is on.")
        #expect(PlanEdit.summary(speakers: 1, running: true, effectsOff: true) == "1 speaker. Surround effects are off, no speaker is behind you.")
        #expect(PlanEdit.summary(speakers: 2, running: false, effectsOff: false) == "2 speakers. Surround is off.")
    }

    // MARK: sidebar

    @Test func theSidebarSplitsTickedFromUnusedAndSortsByName() {
        let m = AppModel(sample: UISnapshots.sample())
        let rows = SidebarRows.split(speakers: m.settings.speakers, devices: m.devices)
        #expect(rows.inRoom.map(\.name) == ["Creative Stage", "Dell U2724DE", "HK Onyx Studio", "MacBook Air Speakers"])
        #expect(rows.notInUse.map(\.name) == ["LG OLED TV — HDMI Audio Output, Living Room", "USB Audio Device"])
    }

    @Test func aTickedSpeakerThatIsUnpluggedKeepsItsSavedNameAndStaysInTheRoom() {
        var s = UISnapshots.sample()
        s.devices.removeAll { $0.uid == "stage" }
        let rows = SidebarRows.split(speakers: s.settings.speakers, devices: s.devices)
        let stage = rows.inRoom.first { $0.uid == "stage" }
        #expect(stage?.name == "Creative Stage" && stage?.connected == false)
        #expect(!rows.notInUse.contains { $0.uid == "stage" })
    }

    @Test func eightTickedSpeakersLockTheUntickedBoxes() {
        #expect(SidebarRows.canTick(isOn: false, ticked: 7))
        #expect(!SidebarRows.canTick(isOn: false, ticked: 8))
        #expect(SidebarRows.canTick(isOn: true, ticked: 8))
    }

    @Test func aRowsSecondLineAddsTheDelayForMeasuredAndGuessedSpeakersOnly() {
        #expect(SidebarRows.detail(.measured, delayMs: 32) == "Lined up ·\u{00A0}32 ms")   // the dot and the number never part at a line end
        #expect(SidebarRows.detail(.guess, delayMs: 90) == "Mac’s guess ·\u{00A0}90 ms")
        #expect(SidebarRows.detail(.moved, delayMs: 228) == "Moved since lining up ·\u{00A0}228 ms")
        #expect(SidebarRows.detail(.stuttering(6), delayMs: 228) == "Stuttering")
        #expect(SidebarRows.detail(.disconnected, delayMs: 0) == "Not connected")
    }

    @Test func aMovedSpeakerIsFoundByTheModelAndShownAsMoved() {
        var s = UISnapshots.sample()
        s.dropoutsLastMinute = [:]
        s.settings.speakers["onyx"]?.x = 0.5   // 1 m from where it was lined up
        let m = AppModel(sample: s)
        #expect(m.speakerState("onyx") == .moved)
        #expect(m.problems.contains(.moved(["onyx"])))
        #expect(m.speakerState("dell") == .measured)
        let still = AppModel(sample: UISnapshots.sample())
        #expect(still.speakerState("onyx") == .stuttering(6))   // a problem outranks moved and measured
    }

    @Test func aDisconnectedAndAPausedSpeakerHaveTheirOwnStates() {
        var s = UISnapshots.sample()
        s.devices.removeAll { $0.uid == "stage" }
        #expect(AppModel(sample: s).speakerState("stage") == .disconnected)
        s.settings.choose(.game)
        #expect(AppModel(sample: s).speakerState("onyx") == .pausedForGame)
    }

    // MARK: inspector words

    @Test func inspectorValuesCarryTheirUnits() {
        #expect(InspectorText.percent(0.7) == "70 %" && InspectorText.percentSpoken(0.7) == "70 percent")
        #expect(InspectorText.night(0) == "Off" && InspectorText.night(0.4) == "40 %")
        #expect(InspectorText.nightSpoken(0) == "off" && InspectorText.nightSpoken(0.4) == "40 percent")
        #expect(InspectorText.nudge(5) == "+5 ms" && InspectorText.nudge(0) == "0 ms" && InspectorText.nudge(-12) == "−12 ms")
        #expect(InspectorText.nudgeSpoken(5) == "plus 5 milliseconds" && InspectorText.nudgeSpoken(0) == "0 milliseconds")
        #expect(InspectorText.nudgeSpoken(-12) == "minus 12 milliseconds")
        #expect(InspectorText.metres(0.5) == "0.5 m" && InspectorText.metresSpoken(0.5) == "0.5 metres")
        #expect(InspectorText.metresSpoken(4.5) == "4.5 metres" && InspectorText.metresSpoken(4) == "4 metres")
    }

    @Test func connectionWordsFollowTheTransport() {
        #expect(InspectorText.connection(transport: kAudioDeviceTransportTypeDisplayPort, connected: true) == "DisplayPort")
        #expect(InspectorText.connection(transport: kAudioDeviceTransportTypeBuiltIn, connected: true) == "Built-in")
        #expect(InspectorText.connection(transport: kAudioDeviceTransportTypeBluetoothLE, connected: true) == "Bluetooth")
        #expect(InspectorText.connection(transport: kAudioDeviceTransportTypeHDMI, connected: true) == "HDMI")
        #expect(InspectorText.connection(transport: kAudioDeviceTransportTypeUSB, connected: true) == "USB")
        #expect(InspectorText.connection(transport: kAudioDeviceTransportTypeThunderbolt, connected: true) == "Thunderbolt")
        #expect(InspectorText.connection(transport: kAudioDeviceTransportTypeAirPlay, connected: true) == "Other")
        #expect(InspectorText.connection(transport: kAudioDeviceTransportTypeUSB, connected: false) == "Not connected")
    }

    @Test func theDelayBadgeSaysMeasuredGuessedOrMoved() {
        #expect(InspectorText.delayBadge(measured: true, moved: false) == ("checkmark", "Lined up"))
        #expect(InspectorText.delayBadge(measured: false, moved: false) == ("circle.dashed", "Mac’s guess"))
        #expect(InspectorText.delayBadge(measured: true, moved: true).words == "Moved since lining up")
        #expect(InspectorText.delaySpoken(ms: 32, measured: true, moved: false) == "32 milliseconds, lined up")
        #expect(InspectorText.delaySpoken(ms: 40, measured: false, moved: false) == "40 milliseconds, the Mac’s guess")
    }

    @Test func theLastLineUpLineSaysTodayAnEarlierDayOrNever() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        let now = Date(timeIntervalSince1970: 1_797_000_000)
        #expect(InspectorText.lastLineUp(dates: [], total: 4, now: now, calendar: cal) == "Not lined up yet")
        let today = InspectorText.lastLineUp(dates: [now.addingTimeInterval(-3600)], total: 4, now: now, calendar: cal)
        #expect(today.hasPrefix("Lined up today at ") && today.hasSuffix(" · 1 of 4 speakers"))
        let earlier = InspectorText.lastLineUp(dates: [now.addingTimeInterval(-3 * 86_400), now.addingTimeInterval(-9 * 86_400)], total: 3, now: now, calendar: cal)
        #expect(earlier.hasPrefix("Lined up on ") && earlier.hasSuffix(" · 2 of 3 speakers"))
    }

    @Test func dropoutsReadAsTotalsAndAddTheLastMinuteWhileStuttering() {
        #expect(InspectorText.dropouts(total: 0, lastMinute: 0, stuttering: false) == "0 since OpenSurround started")
        #expect(InspectorText.dropouts(total: 7, lastMinute: 6, stuttering: true) == "7 since OpenSurround started · 6 in the last minute")
        #expect(InspectorText.dropouts(total: nil, lastMinute: 0, stuttering: false) == "—")
    }

    @Test func theSyncCheckResultUsesTheDesignsWords() {
        let at = Date(timeIntervalSince1970: 1_797_000_000)
        func name(_ u: String) -> String { u == "onyx" ? "HK Onyx Studio" : u }
        let pass = InspectorText.syncResult(SyncCheck(passed: true, maxOffsetMs: 2.6, worstUID: nil, worstOffsetMs: nil, unheard: [], at: at), name: name)
        #expect(pass.passed && pass.lead == "In sync." && pass.rest.hasPrefix(" All speakers arrive within 3 ms of each other. Checked at "))
        let fail = InspectorText.syncResult(SyncCheck(passed: false, maxOffsetMs: 9, worstUID: "onyx", worstOffsetMs: 8.6, unheard: [], at: at), name: name)
        #expect(!fail.passed && fail.lead == "Not quite in sync."
                && fail.rest == " HK Onyx Studio arrives 9 ms off. Line up again, or fine-tune it in its details.")
        let deaf = InspectorText.syncResult(SyncCheck(passed: false, maxOffsetMs: nil, worstUID: nil, worstOffsetMs: nil, unheard: ["onyx"], at: at), name: name)
        #expect(!deaf.passed && deaf.lead == "Couldn’t hear HK Onyx Studio during the check." && deaf.rest == " Turn it up and try again.")
    }

    @Test func toneBarsNameTheMostCutBandInPlainWords() {
        #expect(ToneBars.mostCut(SpeakerSettings.flatEq) == nil)
        let cut = ToneBars.mostCut([-6, -4, -1, 0, -1, 0, -2, -2, 0, 0])
        #expect(cut?.band == "Deepest bass" && cut?.db == 6)
        #expect(ToneBars.spoken([0, 0, 0, 0, 0, 0, 0, 0, 0, -1]) == "Turned down most in Air, by 1 decibel.")
        #expect(ToneBars.spoken([-6, -4, -1, 0, -1, 0, -2, -2, 0, 0]) == "Turned down most in Deepest bass, by 6 decibels.")
        #expect(ToneBars.spoken(SpeakerSettings.flatEq) == "Not turned down anywhere")
        #expect(ToneBars.bandNames.count == SpeakerSettings.eqBands)
    }

    // MARK: snapshot rows 13 to 26

    @Test func theRoomRowsHaveTheDesignsNames() {
        #expect(UISnapshots.table.dropFirst(12).prefix(14).map(\.file) == [
            "13-room-healthy-light-std.png", "14-room-healthy-dark-std.png", "15-room-speaker-light-std.png",
            "16-room-speaker-dark-largest.png", "17-room-guess-light-std.png", "18-room-lost-light-std.png",
            "19-room-norear-light-std.png", "20-room-moved-dark-std.png", "21-room-notheard-light-std.png",
            "22-room-longname-light-std.png", "23-room-empty-light-std.png", "24-room-healthy-light-largest.png",
            "25-room-healthy-contrast-std.png", "26-room-dragging-light-std.png"])
        #expect(Set(UISnapshots.table.map(\.file)).count == UISnapshots.table.count)
        #expect(UISnapshots.shot(named: "15")?.screen == "room" && UISnapshots.shot(named: "26-room-dragging-light-std.png")?.number == 26)
        for shot in UISnapshots.table.dropFirst(12).prefix(14) {
            let largest = shot.textSize == "largest"
            #expect(shot.size == (largest ? CGSize(width: 1280, height: 800) : CGSize(width: 1120, height: 720)))
        }
    }

    @Test func theRoomSamplesShowTheStatesTheirNamesPromise() {
        func model(_ n: Int) -> AppModel { AppModel(sample: UISnapshots.shot(named: String(format: "%02d", n))!.sample()) }
        #expect(model(17).problems == [.guessing])
        #expect(model(18).problems == [.lost("stage")] && model(18).speakerState("stage") == .disconnected)
        #expect(model(19).problems == [.noRear] && model(19).noSurroundBehind)
        #expect(model(20).problems == [.moved(["onyx"])])
        #expect(model(21).problems == [.notHeard(["stage"])])
        #expect(model(22).settings.speakers["tv"]?.enabled == true && model(22).speakerName("tv").count > 40)
        #expect(model(23).settings.speakers.values.allSatisfy { !$0.enabled } && model(23).problems == [.noSpeaker(.nothingTicked)])
        #expect(model(13).problems.isEmpty && model(15).problems == [.stuttering("onyx", 6)])
        let moved = model(20).settings.speakers["onyx"]!
        #expect(abs(moved.x - 0.5) < 0.001 && moved.isStale(listenerX: 0, listenerY: -0.2))
    }

    @Test func theDragShotMatchesTheDesignsReadout() {
        let m = AppModel(sample: UISnapshots.shot(named: "26")!.sample())
        let p = m.settings.spot(of: "stage")
        #expect(Problems.whereText(dx: p.x - m.settings.listenerX, dy: p.y - m.settings.listenerY, readout: true) == "1.5 m left · 1.3 m behind you")
    }

    @Test func aSpeakersClickTargetIsItsRingPlusItsLabelAndNeverANeighbours() {
        #expect(RoomPlanView.puckBox == CGSize(width: 48, height: 48))   // the puck takes clicks on its ring only, so a puck 60 pt away is clear of it
        let room = CGRect(x: 0, y: 0, width: 400, height: 300)
        let size = PlanLabels.size(name: "Dell U2724DE", role: "Front left", scale: 1)
        let centres = [CGPoint(x: 150, y: 100), CGPoint(x: 210, y: 100)]
        let labels = PlanLabels.place(sizes: [size, size], centres: centres, room: room)
        for (i, c) in centres.enumerated() {
            let ring = CGRect(x: c.x - 24, y: c.y - 24, width: 48, height: 48)
            #expect(labels[i].minY - ring.maxY == PlanLabels.gap || ring.minY - labels[i].maxY == PlanLabels.gap)   // the label (its own tap target) touches its ring:
            #expect(ring.union(labels[i]).height >= 72)                                   // ring plus label is at least 48 × 72 (§3.3.4)
            let other = centres[1 - i]
            #expect(!labels[i].intersects(CGRect(x: other.x - 24, y: other.y - 24, width: 48, height: 48)))   // and never on a neighbour's ring
        }
    }

    @Test func aFocusBeforeTheWindowIsKeyOrInItsFirstTurnIsDroppedAndALaterOneIsKept() {
        var gate = FocusGate()
        let automatic = gate.admit("dell", at: 5)
        #expect(!automatic)                           // the plan was drawn in a window that is not key yet: SwiftUI's own focus
        #expect(!gate.acts(on: "dell", focus: "dell")) // shows no ring and takes no keys
        let clearing = gate.admit(nil, at: 5.01)
        #expect(clearing)                             // the clearing
        gate.windowIsKey(at: 10)                      // the window becomes key
        #expect(gate.drops("dell", at: 10.02))        // in that turn: still the window's own
        #expect(!gate.drops(nil, at: 10.02))
        let tab = gate.admit("onyx", at: 10 + FocusGate.turn + 0.1)
        #expect(tab)                                  // later: the user's Tab
        #expect(gate.acts(on: "onyx", focus: "onyx") && !gate.acts(on: "dell", focus: "onyx"))
        gate.windowIsKey(at: 30)                      // back from another app: the turn does not start again
        #expect(!gate.drops("dell", at: 30.01))
    }

    @Test func aPlanThatAppearsInAKeyWindowKeepsTheUsersFirstTab() {
        var gate = FocusGate()
        gate.windowIsKey(at: 10)                      // set-up → Room in the same window, or set-up step 3
        #expect(gate.drops("dell", at: 10.02))        // the automatic focus SwiftUI gives when the plan is first drawn
        let firstTab = gate.admit("dell", at: 10 + FocusGate.turn + 0.1)
        #expect(firstTab)                             // the user's first Tab is not swallowed
        #expect(gate.acts(on: "dell", focus: "dell"))
    }

    @Test func aClickOrTheSidebarsReturnIsAlwaysTheUsers() {
        var gate = FocusGate()
        gate.userMoved()                              // a click before the window was key (it makes the window key)
        let clicked = gate.admit("dell", at: 1)
        #expect(clicked && gate.acts(on: "dell", focus: "dell"))
        var keyed = FocusGate()
        keyed.windowIsKey(at: 10)
        keyed.userMoved()                             // the sidebar's Return, in the first turn
        let returned = keyed.admit("onyx", at: 10.01)
        #expect(returned && keyed.acts(on: "onyx", focus: "onyx"))
    }

    // MARK: marker labels

    @Test func aLabelGoesBelowItsMarkerWhenThereIsRoom() {
        let room = CGRect(x: 0, y: 0, width: 400, height: 300)
        let r = PlanLabels.place(sizes: [CGSize(width: 100, height: 28)], centres: [CGPoint(x: 200, y: 100)], room: room)
        #expect(r[0].minY == 127 && r[0].midX == 200)
    }

    @Test func aLabelAtTheBackWallMovesAboveAndNeverLeavesTheRoom() {
        let room = CGRect(x: 0, y: 0, width: 400, height: 300)
        let r = PlanLabels.place(sizes: [CGSize(width: 100, height: 28)], centres: [CGPoint(x: 20, y: 285)], room: room)
        #expect(r[0].maxY <= 285 - 24 && room.contains(r[0]))   // above the ring, and pushed in from the left wall
    }

    @Test func aLabelAgainstTheBottomWallGoesOverAnArcRatherThanThroughTheWall() {
        let room = CGRect(x: 0, y: 0, width: 400, height: 300)
        let arc = CGRect(x: 180, y: 240, width: 40, height: 10)   // a surround arc's end, right where "above" would go
        let r = PlanLabels.place(sizes: [CGSize(width: 100, height: 28)], centres: [CGPoint(x: 200, y: 285)], room: room, soft: [arc])
        #expect(room.insetBy(dx: 4, dy: 4).contains(r[0]) && r[0].maxY <= 285 - 24)   // above its ring, over the arc, inside the room
    }

    @Test func aLabelInACrowdedCornerStaysInsideTheRoom() {
        let room = CGRect(x: 0, y: 0, width: 400, height: 300)
        let size = CGSize(width: 100, height: 28)
        // the corner marker's only spot inside the room is above it, where its neighbour's ring is
        let r = PlanLabels.place(sizes: [size, size], centres: [CGPoint(x: 390, y: 290), CGPoint(x: 350, y: 240)], room: room,
                                 blocked: [CGRect(x: 0, y: 0, width: 10, height: 10)])
        for label in r { #expect(room.insetBy(dx: 4, dy: 4).contains(label)) }
    }

    @Test func labelsDoNotCoverEachOtherOrAMarker() {
        let room = CGRect(x: 0, y: 0, width: 400, height: 300)
        let size = CGSize(width: 100, height: 28)
        let centres = [CGPoint(x: 150, y: 100), CGPoint(x: 230, y: 110)]
        let r = PlanLabels.place(sizes: [size, size], centres: centres, room: room)
        #expect(!r[0].intersects(r[1]))
        for label in r { for c in centres { #expect(!label.intersects(CGRect(x: c.x - 24, y: c.y - 24, width: 48, height: 48))) } }
    }

    @Test func theNameCapGrowsWithTheTextSize() {
        let long = String(repeating: "W", count: 40)
        #expect(PlanLabels.size(name: long, role: nil, scale: 1).width == 124)
        #expect(PlanLabels.size(name: long, role: nil, scale: 1.4).width == 172)
    }
}

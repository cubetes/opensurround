import Foundation
import Testing
@testable import Surround

/// The placement helper (plan task 17b): where to put the ticked speakers for the best surround.
@MainActor
struct PlacementTests {
    private func speaker(_ uid: String, x: Float = 0, y: Float = 1, width: Float = 0.3, bass: Bool = false, wired: Bool = true) -> Placement.Speaker {
        Placement.Speaker(uid: uid, x: x, y: y, width: width, hasBass: bass, wired: wired)
    }

    private func crowd(_ n: Int) -> [Placement.Speaker] { (0..<n).map { speaker("s\($0)") } }

    private func angle(_ uid: String, _ spots: [Placement.Spot]) -> Float? { spots.first { $0.uid == uid }?.angle }

    @Test func anglesFollowTheTableForOneToEightSpeakers() {
        let table: [Int: [Float]] = [
            1: [0], 2: [-30, 30], 3: [-30, 30, 180], 4: [-110, -30, 30, 110], 5: [-110, -30, 0, 30, 110],
            6: [-110, -30, 0, 30, 110, 180], 7: [-150, -90, -30, 0, 30, 90, 150], 8: [-150, -90, -30, 0, 30, 90, 150, 180]]
        for (n, angles) in table {
            let spots = Placement.suggest(roomWidth: 10, roomDepth: 10, listenerX: 0, listenerY: 0, speakers: crowd(n))
            #expect(spots.map(\.angle).sorted() == angles, "n = \(n)")
        }
        #expect(Placement.suggest(roomWidth: 10, roomDepth: 10, listenerX: 0, listenerY: 0, speakers: []).isEmpty)
    }

    @Test func aSpotLiesOnItsAngleFromTheListener() {
        let spots = Placement.suggest(roomWidth: 10, roomDepth: 10, listenerX: 1, listenerY: -1, speakers: crowd(2))
        let right = spots.first { $0.angle > 0 }!
        #expect(right.x > 1 && right.y > -1)   // plus is to the right, and 30 degrees is ahead of it
        #expect(abs((right.x - 1) / (right.y + 1) - tan(30 * Float.pi / 180)) < 0.01)
    }

    @Test func everySpotIsInsideTheRoomEvenWhenItIsSmall() {
        let small = Placement.suggest(roomWidth: 2, roomDepth: 2, listenerX: 0, listenerY: 0, speakers: crowd(8))
        #expect(small.allSatisfy { abs($0.x) <= 0.7 + 0.001 && abs($0.y) <= 0.7 + 0.001 })   // 0.3 m inside each wall
        // listener against the back wall: the rear-centre speaker gets no spot (ruling 2026-12-13), the rest stay in the room
        let wall = Placement.suggest(roomWidth: 4, roomDepth: 4, listenerX: 0, listenerY: -1.9, speakers: crowd(6))
        #expect(wall.count == 5 && wall.allSatisfy { abs($0.x) <= 2 && abs($0.y) <= 2 })
    }

    @Test func nearAWallSpotsStayApartAndOffTheListener() {
        for (lx, ly) in [(Float(0), Float(-1.9)), (0, -1.6), (1.9, 0)] {
            for n in [2, 5, 6] {
                let r = Placement.place(roomWidth: 4, roomDepth: 4, listenerX: lx, listenerY: ly, speakers: crowd(n))
                let tag = "listener (\(lx), \(ly)), \(n) speakers"
                #expect(r.spots.allSatisfy { abs($0.x) <= 2 && abs($0.y) <= 2 && hypot($0.x - lx, $0.y - ly) >= 0.8 - 0.001 }, "\(tag)")
                for (i, a) in r.spots.enumerated() { for b in r.spots[(i + 1)...] { #expect(hypot(a.x - b.x, a.y - b.y) >= 0.5 - 0.001, "\(tag)") } }
                #expect(r.spots.allSatisfy { !Placement.moveText(for: $0, name: "X", listenerX: lx, listenerY: ly).contains("where you sit") }, "\(tag)")
                #expect(r.spots.count + r.noSpot.count == n, "\(tag)")
            }
        }
    }

    @Test func theRearSpeakerGetsNoSpotWhenThereIsNoRoomBehind() {
        for ly in [Float(-1.9), -1.6] {   // against the back wall, and on a couch
            let r = Placement.place(roomWidth: 4, roomDepth: 4, listenerX: 0, listenerY: ly, speakers: crowd(6))
            #expect(r.spots.count == 5 && !r.spots.contains { $0.angle == 180 } && r.noSpot.map(\.side) == [.behind], "ly \(ly)")
        }
        #expect(Placement.noSpotText(name: "Onyx", side: .behind) == "Onyx has no good spot behind you. Leave it where it is.")
        #expect(Placement.noSpotText(name: "Onyx", side: .ahead) == "Onyx has no good spot in front of you. Leave it where it is.")
        let roomy = Placement.place(roomWidth: 6, roomDepth: 6, listenerX: 0, listenerY: 0, speakers: crowd(6))
        #expect(roomy.spots.count == 6 && roomy.noSpot.isEmpty)
    }

    @Test func aSpotNextToACornerSeatIsNoAdvice() {
        // Final review R-5: a listener in a corner got "move it 0.28 m from you". Any spot under 0.5 m from the listener now gets the no-spot row.
        let (lx, ly): (Float, Float) = (1.9, -1.9)
        let r = Placement.place(roomWidth: 4, roomDepth: 4, listenerX: lx, listenerY: ly, speakers: crowd(4))
        #expect(r.spots.allSatisfy { hypot($0.x - lx, $0.y - ly) >= 0.5 }, "\(r.spots)")
        #expect(r.spots.count + r.noSpot.count == 4 && r.noSpot.contains { $0.side == .near })
        #expect(Placement.noSpotText(name: "Onyx", side: .near) == "Onyx has no good spot near you. Leave it where it is.")
    }

    @Test func rowsKeepTheirDistancesTogetherAndAreSpokenInMetres() {
        let row = "Move Dell to 1.3 m ahead, 0.4 m left"
        #expect(Placement.unbroken(row) == "Move Dell to 1.3\u{00A0}m ahead, 0.4\u{00A0}m left")
        #expect(Placement.spoken(row) == "Move Dell to 1.3 metres ahead, 0.4 metres left")
        #expect(Placement.spoken("Move Dell to 1.3 m straight ahead") == "Move Dell to 1.3 metres straight ahead")
    }

    @Test func oneRadiusForAllWhenTheRoomAllowsAndItIsCapped() {
        let roomy = Placement.suggest(roomWidth: 6, roomDepth: 6, listenerX: 0, listenerY: 0, speakers: crowd(5))
        let r = roomy.map { hypot($0.x, $0.y) }
        #expect(r.allSatisfy { abs($0 - r[0]) < 0.02 } && abs(r[0] - 2.5) < 0.02)   // 6 m is wide enough to reach the 2.5 m cap
        let snug = Placement.suggest(roomWidth: 3.4, roomDepth: 3.4, listenerX: 0, listenerY: 0, speakers: crowd(2))
        let q = snug.map { hypot($0.x, $0.y) }
        #expect(abs(q[0] - q[1]) < 0.02 && q[0] < 2.5 && q[0] >= 0.8)
    }

    @Test func bestSpeakersTakeTheFrontAndBluetoothEndsUpBehind() {
        let spots = Placement.suggest(roomWidth: 8, roomDepth: 8, listenerX: 0, listenerY: 0, speakers: [
            speaker("bt1", wired: false), speaker("wiredSmall"), speaker("wiredBass", bass: true), speaker("btWide", width: 0.6, wired: false)])
        #expect(abs(angle("wiredBass", spots)!) == 30)                 // bass first
        #expect(abs(angle("btWide", spots)!) == 30)                    // then wider, ahead of a wired narrow one
        #expect(abs(angle("wiredSmall", spots)!) == 110 && abs(angle("bt1", spots)!) == 110)
        let tie = Placement.suggest(roomWidth: 8, roomDepth: 8, listenerX: 0, listenerY: 0, speakers: [
            speaker("bt", wired: false), speaker("w1"), speaker("w2")])
        #expect(angle("bt", tie) == 180)   // three speakers: the one that is not wired is the rear one
    }

    @Test func leftAndRightFollowWhereTheSpeakersAreNow() {
        let spots = Placement.suggest(roomWidth: 8, roomDepth: 8, listenerX: 0, listenerY: 0, speakers: [
            speaker("onRight", x: 1.2), speaker("onLeft", x: -0.8)])
        #expect(angle("onLeft", spots) == -30 && angle("onRight", spots) == 30)
    }

    @Test func theSameInputGivesTheSameAnswerAndTiesKeepDeviceOrder() {
        let input = crowd(7)
        let a = Placement.suggest(roomWidth: 5, roomDepth: 4, listenerX: 0.2, listenerY: -0.3, speakers: input)
        #expect(a == Placement.suggest(roomWidth: 5, roomDepth: 4, listenerX: 0.2, listenerY: -0.3, speakers: input))
        #expect(angle("s0", a) == -30 && angle("s1", a) == 30 && angle("s2", a) == 0)   // identical speakers: list order
    }

    @Test func onlyThePassedSpeakersAppear() {
        let spots = Placement.suggest(roomWidth: 5, roomDepth: 4, listenerX: 0, listenerY: 0, speakers: [speaker("a"), speaker("b"), speaker("c")])
        #expect(Set(spots.map(\.uid)) == ["a", "b", "c"] && spots.count == 3)
    }

    @Test func theMoveTextSaysWhereFromTheListener() {
        let spot = Placement.Spot(uid: "a", x: -0.4, y: 1.3, angle: -17)
        #expect(Placement.moveText(for: spot, name: "Dell", listenerX: 0, listenerY: 0) == "Move Dell to 1.3 m ahead, 0.4 m left")
        let behind = Placement.Spot(uid: "a", x: 1.5, y: -1.5, angle: 135)
        #expect(Placement.moveText(for: behind, name: "Onyx", listenerX: 0.5, listenerY: -0.5) == "Move Onyx to 1.0 m behind you, 1.0 m right")
    }

    @Test func aSpeakerWithinThirtyCentimetresIsWellPlaced() {
        let spot = Placement.Spot(uid: "a", x: 1, y: 1, angle: 45)
        #expect(Placement.advice(for: spot, name: "Dell", from: speaker("a", x: 1.2, y: 1.2), listenerX: 0, listenerY: 0) == "Dell is well placed")   // 0.28 m
        #expect(Placement.advice(for: spot, name: "Dell", from: speaker("a", x: 1.3, y: 1.1), listenerX: 0, listenerY: 0) == "Move Dell to 1.0 m ahead, 1.0 m right")   // 0.32 m
    }

    @Test func onlyConnectedAndTickedSpeakersTakePart() {
        var s = UISnapshots.sample()
        s.settings.speakers["mba"]?.enabled = false          // not ticked
        s.devices.removeAll { $0.uid == "onyx" }             // ticked, not connected
        let m = AppModel(sample: s)
        #expect(Set(m.placementSuggestion().map(\.uid)) == ["dell", "stage"])
        var none = UISnapshots.sample()
        for uid in Array(none.settings.speakers.keys) { none.settings.speakers[uid]?.enabled = false }
        #expect(AppModel(sample: none).placementSuggestion().isEmpty)
    }

    @Test func useThesePositionsIsOneUndoStep() {
        let m = AppModel(sample: UISnapshots.sample())
        let u = UndoManager()
        u.groupsByEvent = false
        let before = m.settings.speakers.mapValues { PlanSpot(x: $0.x, y: $0.y) }
        let moves = m.placementSuggestion().map { (id: $0.uid, old: m.settings.spot(of: $0.uid), new: PlanSpot(x: $0.x, y: $0.y)) }
        u.beginUndoGrouping()
        RoomPlanView.commit(moves, name: "Use Suggested Positions", model: m, undo: u)
        u.endUndoGrouping()
        #expect(moves.allSatisfy { m.settings.spot(of: $0.id) == $0.new } && u.undoActionName == "Use Suggested Positions")
        u.undo()
        #expect(m.settings.speakers.mapValues { PlanSpot(x: $0.x, y: $0.y) } == before && !u.canUndo)   // one undo puts all four back
        u.redo()
        #expect(moves.allSatisfy { m.settings.spot(of: $0.id) == $0.new })
    }
}

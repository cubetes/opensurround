import Foundation

/// The placement helper: where to put the ticked speakers for the best surround. Pure; it advises and never moves anything.
enum Placement {
    struct Speaker { var uid: String; var x: Float; var y: Float; var width: Float; var hasBass: Bool; var wired: Bool }
    /// `angle` in degrees from the listener: 0 = straight ahead, + = right.
    struct Spot: Equatable { var uid: String; var x: Float; var y: Float; var angle: Float }

    static let margin: Float = 0.3                 // metres kept between a spot and the walls
    static let radii: ClosedRange<Float> = 0.8...2.5
    static let wellPlaced: Float = 0.3             // a speaker this close to its spot is left alone

    /// Slots by count, in order of importance: the front pair, the centre, the side and rear pairs, the rear centre.
    /// A pair lists its left angle first.
    private static let slots: [[[Float]]] = [
        [], [[0]], [[-30, 30]], [[-30, 30], [180]], [[-30, 30], [-110, 110]], [[-30, 30], [0], [-110, 110]],
        [[-30, 30], [0], [-110, 110], [180]], [[-30, 30], [0], [-90, 90], [-150, 150]],
        [[-30, 30], [0], [-90, 90], [-150, 150], [180]],
    ]

    static let nearest: Float = 0.8                // no spot nearer than this to the listener
    static let apart: Float = 0.5                  // no two spots nearer than this to each other

    /// Only speakers that are ticked AND connected are passed in (at most 8 are used).
    static func suggest(roomWidth: Float, roomDepth: Float, listenerX: Float, listenerY: Float, speakers: [Speaker]) -> [Spot] {
        place(roomWidth: roomWidth, roomDepth: roomDepth, listenerX: listenerX, listenerY: listenerY, speakers: speakers).spots
    }

    /// Why a speaker gets no spot: straight behind or ahead has no room, or its spot ended next to the listener.
    enum Side: Equatable { case behind, ahead, near }

    /// The spots, plus the speakers that get none: `side` says why.
    static func place(roomWidth: Float, roomDepth: Float, listenerX: Float, listenerY: Float, speakers: [Speaker])
        -> (spots: [Spot], noSpot: [(uid: String, side: Side)]) {
        let ranked = speakers.prefix(8).enumerated().sorted { a, b in   // best first; ties keep the device order
            let (p, q) = (a.element, b.element)
            if p.hasBass != q.hasBass { return p.hasBass }
            if p.width != q.width { return p.width > q.width }
            if p.wired != q.wired { return p.wired }
            return a.offset < b.offset
        }.map(\.element)
        guard !ranked.isEmpty else { return ([], []) }

        let (loX, hiX, loY, hiY) = (-roomWidth / 2 + margin, roomWidth / 2 - margin, -roomDepth / 2 + margin, roomDepth / 2 - margin)
        func inBox(_ x: Float, _ y: Float) -> (x: Float, y: Float) { (max(loX, min(hiX, x)), max(loY, min(hiY, y))) }
        // how far each ray runs before it meets the margin box
        func reach(_ angle: Float) -> Float {
            let (sx, sy) = (sin(angle * .pi / 180), cos(angle * .pi / 180))
            func along(_ unit: Float, _ from: Float, _ half: Float) -> Float {
                abs(unit) < 1e-6 ? .infinity : ((unit > 0 ? half - margin : -half + margin) - from) / unit
            }
            return min(along(sx, listenerX, roomWidth / 2), along(sy, listenerY, roomDepth / 2))
        }
        let groups = slots[ranked.count]
        // one radius for all; a ray that meets a wall nearer than the floor is clamped below, so it does not shrink the rest
        let radius = min(max(groups.joined().map(reach).filter { $0 >= radii.lowerBound }.min() ?? 0, radii.lowerBound), radii.upperBound)
        let want = nearest + 0.01   // a little over the floor, so rounding to centimetres cannot fall under it

        var spots: [Spot] = []
        var noSpot: [(uid: String, side: Side)] = []
        var next = 0
        for group in groups {
            var who = Array(ranked[next..<next + group.count])
            next += group.count
            if who.count == 2, who[1].x < who[0].x { who.swapAt(0, 1) }   // the one now further left takes the left spot
            for (s, a) in zip(who, group) {
                let (sx, cy) = (sin(a * .pi / 180), cos(a * .pi / 180))
                let straight = abs(sx) < 1e-6
                if straight, (cy > 0 ? hiY - listenerY : listenerY - loY) < apart { noSpot.append((s.uid, cy < 0 ? .behind : .ahead)); continue }
                let (rx, ry) = (listenerX + radius * sx, listenerY + radius * cy)
                var (x, y) = inBox(rx, ry)
                if !straight, hypot(x - listenerX, y - listenerY) < nearest {
                    // slide along the wall it was clamped to, away from the listener, until 0.8 m away or the corner
                    if y != ry, x == rx { x = inBox(listenerX + (sx > 0 ? 1 : -1) * max(0, want * want - (y - listenerY) * (y - listenerY)).squareRoot(), y).x }
                    if x != rx, y == ry { y = inBox(x, listenerY + (cy >= 0 ? 1 : -1) * max(0, want * want - (x - listenerX) * (x - listenerX)).squareRoot()).y }
                }
                spots.append(Spot(uid: s.uid, x: x, y: y, angle: a))
            }
        }
        // two spots can still crowd (against a side wall, or a small room): push such a pair apart, then back into the room
        if spots.indices.contains(where: { i in spots.indices.contains { $0 > i && hypot(spots[i].x - spots[$0].x, spots[i].y - spots[$0].y) < apart } }) {
            for _ in 0..<60 {
                for i in spots.indices { for j in spots.indices where j > i {
                    let (dx, dy) = (spots[j].x - spots[i].x, spots[j].y - spots[i].y), d = hypot(dx, dy)
                    guard d < apart + 0.01 else { continue }
                    let (ux, uy) = d > 1e-4 ? (dx / d, dy / d) : (Float(0), Float(1)), push = (apart + 0.01 - d) / 2
                    spots[i].x -= ux * push; spots[i].y -= uy * push; spots[j].x += ux * push; spots[j].y += uy * push
                } }
                for i in spots.indices {   // keep to the room, and off the listener
                    var (x, y) = inBox(spots[i].x, spots[i].y)
                    let (dx, dy) = (x - listenerX, y - listenerY), d = hypot(dx, dy)
                    if d < nearest, d > 1e-4 { (x, y) = inBox(listenerX + dx / d * want, listenerY + dy / d * want) }
                    (spots[i].x, spots[i].y) = (x, y)
                }
            }
            // lean: 60 passes of a simple push; a room too small to fit every spot apart ends close to it, not exact
        }
        func cm(_ v: Float) -> Float { (v * 100).rounded() / 100 }
        let rounded = spots.map { Spot(uid: $0.uid, x: cm($0.x), y: cm($0.y), angle: $0.angle) }
        // a spot pushed this close to the listener (a seat in a corner) is no advice: that speaker gets none
        let near = { (p: Spot) in hypot(p.x - listenerX, p.y - listenerY) < apart }
        return (rounded.filter { !near($0) }, noSpot + rounded.filter(near).map { ($0.uid, Side.near) })
    }

    /// The advice row for a speaker with no good spot.
    static func noSpotText(name: String, side: Side) -> String {
        "\(name) has no good spot \(side == .behind ? "behind" : side == .ahead ? "in front of" : "near") you. Leave it where it is."
    }

    /// A row's distances never split across lines ("1.3" and "m" stay together).
    static func unbroken(_ text: String) -> String { text.replacingOccurrences(of: " m ", with: "\u{00A0}m ") }
    /// A row as VoiceOver reads it.
    static func spoken(_ text: String) -> String { text.replacingOccurrences(of: " m ", with: " metres ") }

    /// "Move Dell to 1.3 m ahead, 0.4 m left".
    static func moveText(for spot: Spot, name: String, listenerX: Float, listenerY: Float) -> String {
        "Move \(name) to " + Problems.whereText(dx: spot.x - listenerX, dy: spot.y - listenerY)
    }

    /// The list row: "<name> is well placed" within 0.3 m of its spot, else the move.
    static func advice(for spot: Spot, name: String, from now: Speaker, listenerX: Float, listenerY: Float) -> String {
        hypot(now.x - spot.x, now.y - spot.y) <= wellPlaced ? "\(name) is well placed" : moveText(for: spot, name: name, listenerX: listenerX, listenerY: listenerY)
    }
}

extension AppModel {
    /// The suggestion for the speakers that are connected and ticked, in the sidebar's order, and who gets no spot.
    func placement() -> (spots: [Placement.Spot], noSpot: [(uid: String, side: Placement.Side)]) {
        let s = settings
        return Placement.place(roomWidth: s.roomWidth, roomDepth: s.roomDepth, listenerX: s.listenerX, listenerY: s.listenerY, speakers: placementSpeakers())
    }
    func placementSuggestion() -> [Placement.Spot] { placement().spots }

    /// Each connected, ticked speaker with the facts the suggestion ranks by.
    func placementSpeakers() -> [Placement.Speaker] {
        SidebarRows.split(speakers: settings.speakers, devices: devices).inRoom.compactMap { row in
            guard let sp = settings.speakers[row.uid], let d = devices.first(where: { $0.uid == row.uid }) else { return nil }
            return Placement.Speaker(uid: row.uid, x: sp.x, y: sp.y, width: sp.width, hasBass: sp.hasBass, wired: !d.isWireless)
        }
    }
}

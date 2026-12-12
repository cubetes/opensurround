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

    /// Only speakers that are ticked AND connected are passed in (at most 8 are used).
    static func suggest(roomWidth: Float, roomDepth: Float, listenerX: Float, listenerY: Float, speakers: [Speaker]) -> [Spot] {
        let ranked = speakers.prefix(8).enumerated().sorted { a, b in   // best first; ties keep the device order
            let (p, q) = (a.element, b.element)
            if p.hasBass != q.hasBass { return p.hasBass }
            if p.width != q.width { return p.width > q.width }
            if p.wired != q.wired { return p.wired }
            return a.offset < b.offset
        }.map(\.element)
        guard !ranked.isEmpty else { return [] }

        // how far each ray runs before it meets the margin box; the shortest sets one radius for all
        func reach(_ angle: Float) -> Float {
            let (sx, sy) = (sin(angle * .pi / 180), cos(angle * .pi / 180))
            func along(_ unit: Float, _ from: Float, _ half: Float) -> Float {
                abs(unit) < 1e-6 ? .infinity : ((unit > 0 ? half - margin : -half + margin) - from) / unit
            }
            return min(along(sx, listenerX, roomWidth / 2), along(sy, listenerY, roomDepth / 2))
        }
        let groups = slots[ranked.count]
        let radius = min(max(groups.joined().map(reach).min() ?? 0, radii.lowerBound), radii.upperBound)

        var spots: [Spot] = []
        var next = 0
        for group in groups {
            var who = Array(ranked[next..<next + group.count])
            next += group.count
            if who.count == 2, who[1].x < who[0].x { who.swapAt(0, 1) }   // the one now further left takes the left spot
            for (s, a) in zip(who, group) {
                let d = max(0, min(radius, reach(a)))   // a spot still outside is pulled in along its ray
                func cm(_ v: Float) -> Float { (v * 100).rounded() / 100 }
                spots.append(Spot(uid: s.uid, x: cm(listenerX + d * sin(a * .pi / 180)), y: cm(listenerY + d * cos(a * .pi / 180)), angle: a))
            }
        }
        return spots
    }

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
    /// The suggestion for the speakers that are connected and ticked, in the sidebar's order.
    func placementSuggestion() -> [Placement.Spot] {
        let s = settings
        return Placement.suggest(roomWidth: s.roomWidth, roomDepth: s.roomDepth, listenerX: s.listenerX, listenerY: s.listenerY, speakers: placementSpeakers())
    }

    /// Each connected, ticked speaker with the facts the suggestion ranks by.
    func placementSpeakers() -> [Placement.Speaker] {
        SidebarRows.split(speakers: settings.speakers, devices: devices).inRoom.compactMap { row in
            guard let sp = settings.speakers[row.uid], let d = devices.first(where: { $0.uid == row.uid }) else { return nil }
            return Placement.Speaker(uid: row.uid, x: sp.x, y: sp.y, width: sp.width, hasBass: sp.hasBass, wired: !d.isWireless)
        }
    }
}

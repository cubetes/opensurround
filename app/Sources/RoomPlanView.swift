import SwiftUI

/// The room seen from above: +y is the top of the screen and the listener faces it. Metres, origin at the room's centre,
/// the same frame the engine steers in, so a marker's position goes to the engine unchanged.
struct RoomPlanView: View {
    @Bindable var model: AppModel

    private static let step: Float = 0.1   // metres per arrow key
    @State private var dragStart: (x: Float, y: Float)?   // the dragged marker's spot when the drag began
    private var s: Settings { model.settings }

    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Text("Room")
                TextField("Width", value: roomBinding(\.roomWidth), format: .number.precision(.fractionLength(0...1)))
                    .frame(width: 56).accessibilityLabel("Room width in metres")
                Text("×")
                TextField("Depth", value: roomBinding(\.roomDepth), format: .number.precision(.fractionLength(0...1)))
                    .frame(width: 56).accessibilityLabel("Room depth in metres")
                Text("m")
            }
            GeometryReader { geo in plan(in: geo.size) }
            if model.noSurroundBehind, model.settings.upmixMode != 0 {
                Text("No speakers behind you — surround is off").font(.caption).foregroundStyle(.orange)
            }
        }
        .padding()
    }

    // MARK: plan <-> metres (the only place screen and room coordinates meet)

    /// Pixels per metre for a room of `room` metres (width, depth) drawn in `size`.
    nonisolated static func scale(_ size: CGSize, room: (w: Float, d: Float)) -> CGFloat {
        max(1, min((size.width - 40) / CGFloat(room.w), (size.height - 40) / CGFloat(room.d)))
    }

    /// Metres (x right, y ahead) to a point in the view; the view's centre is the room's centre and screen y points down.
    nonisolated static func screen(_ x: Float, _ y: Float, _ size: CGSize, room: (w: Float, d: Float)) -> CGPoint {
        let k = scale(size, room: room)
        return CGPoint(x: size.width / 2 + CGFloat(x) * k, y: size.height / 2 - CGFloat(y) * k)
    }

    /// The inverse of `screen`.
    nonisolated static func metres(_ p: CGPoint, _ size: CGSize, room: (w: Float, d: Float)) -> (x: Float, y: Float) {
        let k = scale(size, room: room)
        return (Float((p.x - size.width / 2) / k), Float((size.height / 2 - p.y) / k))
    }

    private var room: (w: Float, d: Float) { (s.roomWidth, s.roomDepth) }
    private func scale(_ size: CGSize) -> CGFloat { Self.scale(size, room: room) }
    private func screen(_ x: Float, _ y: Float, _ size: CGSize) -> CGPoint { Self.screen(x, y, size, room: room) }

    /// Inside the room, to 1 cm.
    private func clamped(_ x: Float, _ y: Float) -> (x: Float, y: Float) {
        func c(_ v: Float, _ half: Float) -> Float { (min(max(v, -half), half) * 100).rounded() / 100 }
        return (c(x, s.roomWidth / 2), c(y, s.roomDepth / 2))
    }

    // MARK: drawing

    private func plan(in size: CGSize) -> some View {
        let k = scale(size)
        let speakers = model.devices.filter { s.speakers[$0.uid]?.enabled == true }
        return ZStack {
            Rectangle().stroke(.secondary, lineWidth: 2)
                .frame(width: CGFloat(s.roomWidth) * k, height: CGFloat(s.roomDepth) * k)
                .position(x: size.width / 2, y: size.height / 2)
                .accessibilityHidden(true)
            marker("Listener", x: s.listenerX, y: s.listenerY, size: size, systemImage: "arrowtriangle.up.fill", tint: .green) { x, y in
                update { $0.listenerX = x; $0.listenerY = y }
            }
            ForEach(speakers) { device in
                let sp = s.speakers[device.uid] ?? SpeakerSettings()
                marker(device.name, x: sp.x, y: sp.y, size: size, systemImage: "hifispeaker.fill", tint: .blue) { x, y in
                    update { $0.speakers[device.uid, default: SpeakerSettings()].x = x
                             $0.speakers[device.uid, default: SpeakerSettings()].y = y }
                }
            }
        }
        .coordinateSpace(name: "plan")
        .frame(width: size.width, height: size.height)
    }

    private func marker(_ name: String, x: Float, y: Float, size: CGSize, systemImage: String, tint: Color,
                        move: @escaping (Float, Float) -> Void) -> some View {
        func go(_ nx: Float, _ ny: Float) { let p = clamped(nx, ny); move(p.x, p.y) }
        return VStack(spacing: 0) {
            Image(systemName: systemImage).font(.title2).foregroundStyle(tint)
            Text(name).font(.caption2).lineLimit(1).frame(maxWidth: 90)
        }
        .padding(4)
        .contentShape(Rectangle())
        .position(screen(x, y, size))
        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("plan")).onChanged {
            // Move by the drag's own distance, so a click on the label does not snap the marker's centre to the pointer.
            let o = dragStart ?? (x, y)
            dragStart = o
            let k = Float(scale(size))
            go(o.x + Float($0.translation.width) / k, o.y - Float($0.translation.height) / k)
        }.onEnded { _ in dragStart = nil })
        .focusable()
        .onMoveCommand { dir in
            switch dir {
            case .left: go(x - Self.step, y)
            case .right: go(x + Self.step, y)
            case .up: go(x, y + Self.step)
            case .down: go(x, y - Self.step)
            @unknown default: break
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(name), x \(String(format: "%.1f", x)) m, y \(String(format: "%.1f", y)) m")
        .accessibilityAdjustableAction { go(x, y + ($0 == .increment ? Self.step : -Self.step)) }   // VoiceOver: forward/back only
    }

    // MARK: edits

    /// One write per change, so a drag costs one mixing update.
    private func update(_ change: (inout Settings) -> Void) {
        var copy = model.settings
        change(&copy)
        model.settings = copy
    }

    /// A room size field: kept to 1...20 m; shrinking the room pulls every marker back inside it.
    private func roomBinding(_ key: WritableKeyPath<Settings, Float>) -> Binding<Float> {
        Binding(get: { s[keyPath: key] }, set: { v in
            update { copy in
                copy[keyPath: key] = v.isFinite ? min(max(v, 1), 20) : copy[keyPath: key]
                copy.fitToRoom()
            }
        })
    }
}

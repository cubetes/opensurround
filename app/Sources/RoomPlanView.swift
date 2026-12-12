import SwiftUI

/// The room seen from above: +y is the top of the screen and the listener faces it. Metres, origin at the room's centre,
/// the same frame the engine steers in, so a marker's position goes to the engine unchanged.
struct RoomPlanView: View {
    @Bindable var model: AppModel

    private static let step: Float = 0.1   // metres per arrow key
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
            if model.noSurroundBehind {
                Text("No speakers behind you — surround is off").font(.caption).foregroundStyle(.orange)
            }
        }
        .padding()
    }

    // MARK: plan <-> metres (the only place screen and room coordinates meet)

    /// Pixels per metre, and the screen point of the room's centre.
    private func scale(_ size: CGSize) -> CGFloat {
        max(1, min((size.width - 40) / CGFloat(s.roomWidth), (size.height - 40) / CGFloat(s.roomDepth)))
    }

    private func screen(_ x: Float, _ y: Float, _ size: CGSize) -> CGPoint {
        CGPoint(x: size.width / 2 + CGFloat(x) * scale(size), y: size.height / 2 - CGFloat(y) * scale(size))
    }

    private func metres(_ p: CGPoint, _ size: CGSize) -> (x: Float, y: Float) {
        (Float((p.x - size.width / 2) / scale(size)), Float((size.height / 2 - p.y) / scale(size)))
    }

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
            let m = metres($0.location, size)
            go(m.x, m.y)
        })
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
                let (hw, hd) = (copy.roomWidth / 2, copy.roomDepth / 2)
                copy.listenerX = min(max(copy.listenerX, -hw), hw)
                copy.listenerY = min(max(copy.listenerY, -hd), hd)
                copy.speakers = copy.speakers.mapValues {
                    var sp = $0
                    sp.x = min(max(sp.x, -hw), hw)
                    sp.y = min(max(sp.y, -hd), hd)
                    return sp
                }
            }
        })
    }
}

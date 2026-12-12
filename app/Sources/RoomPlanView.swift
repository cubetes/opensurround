import AppKit
import SwiftUI

/// A spot on the plan, in metres from the room's centre (+x right, +y ahead).
struct PlanSpot: Equatable, Sendable { var x: Float; var y: Float }

/// The plan's pure rules: snapping, arrow steps, the clamp, and the words.
enum PlanEdit {
    enum Direction { case left, right, up, down }

    static let step: Float = 0.1, bigStep: Float = 0.5   // metres per arrow key, and with ⇧

    /// Metres to move for an arrow key: ↑ is towards the front (+y).
    static func nudge(_ d: Direction, big: Bool) -> (dx: Float, dy: Float) {
        let s = big ? bigStep : step
        switch d {
        case .left: return (-s, 0)
        case .right: return (s, 0)
        case .up: return (0, s)
        case .down: return (0, -s)
        }
    }

    /// Inside the room, to 1 cm.
    static func clamped(_ p: PlanSpot, room: (w: Float, d: Float)) -> PlanSpot {
        func c(_ v: Float, _ half: Float) -> Float { v.isFinite ? (min(max(v, -half), half) * 100).rounded() / 100 : 0 }
        return PlanSpot(x: c(p.x, room.w / 2), y: c(p.y, room.d / 2))
    }

    /// Where a finished drag lands: on the 0.1 m grid, or left at 1 cm with ⌥. Always inside the room.
    static func landing(_ p: PlanSpot, fine: Bool, room: (w: Float, d: Float)) -> PlanSpot {
        fine ? clamped(p, room: room) : clamped(PlanSpot(x: (p.x * 10).rounded() / 10, y: (p.y * 10).rounded() / 10), room: room)
    }

    /// The plan's VoiceOver value (design §5.6).
    static func summary(speakers: Int, running: Bool, effectsOff: Bool) -> String {
        "\(speakers) speaker\(speakers == 1 ? "" : "s"). " + (!running ? "Surround is off."
            : effectsOff ? "Surround effects are off, no speaker is behind you." : "Surround is on.")
    }

    /// A marker's VoiceOver value: where it is, what it plays, and whether sound reaches it.
    static func puckValue(where place: String, roles: [Int], stereo: Bool, level: String?) -> String {
        [place, roles.isEmpty ? nil : "Plays \(Problems.roleNames(roles, stereo: stereo).prefix(3).joined(separator: ", "))", level]
            .compactMap { $0 }.joined(separator: ". ") + "."
    }
}

extension Settings {
    /// The plan id of the listener; speakers use their device UID.
    static let listenerID = "listener"

    func spot(of id: String) -> PlanSpot {
        if id == Self.listenerID { return PlanSpot(x: listenerX, y: listenerY) }
        return speakers[id].map { PlanSpot(x: $0.x, y: $0.y) } ?? PlanSpot(x: 0, y: 0)
    }

    /// Puts the listener or a speaker at `p`, kept inside the room.
    mutating func place(_ id: String, at p: PlanSpot) {
        let c = PlanEdit.clamped(p, room: (roomWidth, roomDepth))
        if id == Self.listenerID { listenerX = c.x; listenerY = c.y } else if speakers[id] != nil { speakers[id]?.x = c.x; speakers[id]?.y = c.y }
    }
}

/// The room seen from above: +y is the top of the screen and the listener faces it. Metres, origin at the room's centre,
/// the same frame the engine steers in, so a marker's position goes to the engine unchanged. Design §3.3.3, §3.3.4, §5.1.
struct RoomPlanView: View {
    @Bindable var model: AppModel
    @Binding var selection: String?   // a device UID; nil = the room
    var compact = false               // set-up step 3: no meters, no role lines
    @Binding var focusRequest: String?   // the sidebar asks for the keyboard to go to this marker
    var showDetails: () -> Void

    private struct Drag: Equatable {
        var id: String
        var origin: PlanSpot   // where the marker was when the drag began
        var moved = false
    }

    @State private var drag: Drag?
    @GestureState private var gestureActive = false   // false again however a gesture ends, even cancelled
    @FocusState private var focus: String?
    @State private var hover: String?
    @Environment(\.undoManager) private var undoManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast

    /// `dragging` (snapshots only) shows that marker mid-drag.
    init(model: AppModel, selection: Binding<String?>, compact: Bool = false, focusRequest: Binding<String?> = .constant(nil),
         dragging: String? = nil, showDetails: @escaping () -> Void = {}) {
        self.model = model
        _selection = selection
        self.compact = compact
        _focusRequest = focusRequest
        self.showDetails = showDetails
        _drag = State(initialValue: dragging.map { Drag(id: $0, origin: model.settings.spot(of: $0), moved: true) })
    }

    private var s: Settings { model.settings }
    private var room: (w: Float, d: Float) { (s.roomWidth, s.roomDepth) }
    private var spring: Animation? { reduceMotion ? nil : .spring(response: 0.25, dampingFraction: 0.9) }

    // MARK: plan <-> metres (the only place screen and room coordinates meet)

    /// Space kept free round the room, for the marker names at its edges.
    nonisolated static let margin: CGFloat = 56

    /// Pixels per metre for a room of `room` metres (width, depth) drawn in `size`.
    nonisolated static func scale(_ size: CGSize, room: (w: Float, d: Float)) -> CGFloat {
        max(1, min((size.width - 2 * margin) / CGFloat(room.w), (size.height - 2 * margin) / CGFloat(room.d)))
    }

    /// Metres (x right, y ahead) to a point in the view; the view's centre is the room's centre and screen y points down.
    /// The part of a puck's 120 x 72 box that takes clicks: the 48 pt column of ring and label, so the empty sides never hide a neighbour.
    nonisolated static func puckHit(_ box: CGSize) -> CGRect { CGRect(x: (box.width - 48) / 2, y: 0, width: 48, height: box.height) }
    nonisolated static let puckBox = CGSize(width: 120, height: 72)

    nonisolated static func screen(_ x: Float, _ y: Float, _ size: CGSize, room: (w: Float, d: Float)) -> CGPoint {
        let k = scale(size, room: room)
        return CGPoint(x: size.width / 2 + CGFloat(x) * k, y: size.height / 2 - CGFloat(y) * k)
    }

    /// The inverse of `screen`.
    nonisolated static func metres(_ p: CGPoint, _ size: CGSize, room: (w: Float, d: Float)) -> (x: Float, y: Float) {
        let k = scale(size, room: room)
        return (Float((p.x - size.width / 2) / k), Float((size.height / 2 - p.y) / k))
    }

    private func scale(_ size: CGSize) -> CGFloat { Self.scale(size, room: room) }
    private func screen(_ spot: PlanSpot, _ size: CGSize) -> CGPoint { Self.screen(spot.x, spot.y, size, room: room) }

    // MARK: edits (each one registers its own undo step)

    /// Moves `id` to `new` and registers a way back to `old`. Undoing registers the redo the same way.
    static func commit(_ id: String, from old: PlanSpot, to new: PlanSpot, name: String, model: AppModel, undo: UndoManager?,
                       animation: Animation? = nil) {
        withAnimation(animation) {
            var copy = model.settings
            copy.place(id, at: new)
            model.settings = copy
        }
        let landed = model.settings.spot(of: id)
        guard landed != old, let undo else { return }
        nonisolated(unsafe) let u = undo   // the handler runs on the main thread, where the manager lives
        undo.registerUndo(withTarget: model) { m in
            MainActor.assumeIsolated { commit(id, from: landed, to: old, name: name, model: m, undo: u, animation: animation) }
        }
        undo.setActionName(name)
    }

    /// Ticks or unticks a speaker, with a way back.
    static func setUsed(_ uid: String, _ on: Bool, name: String, model: AppModel, undo: UndoManager?, animation: Animation? = nil) {
        guard (model.settings.speakers[uid]?.enabled ?? false) != on else { return }
        withAnimation(animation) { model.settings.speakers[uid, default: SpeakerSettings()].enabled = on }
        guard let undo else { return }
        nonisolated(unsafe) let u = undo
        undo.registerUndo(withTarget: model) { m in
            MainActor.assumeIsolated { setUsed(uid, !on, name: name, model: m, undo: u, animation: animation) }
        }
        undo.setActionName(on ? "Use \(name)" : "Stop Using \(name)")
    }

    private func name(_ id: String) -> String { id == Settings.listenerID ? "You" : model.speakerName(id) }

    private func move(_ id: String, _ d: PlanEdit.Direction, big: Bool = false) {
        let now = s.spot(of: id), n = PlanEdit.nudge(d, big: big)
        Self.commit(id, from: now, to: PlanSpot(x: now.x + n.dx, y: now.y + n.dy), name: "Move \(name(id))", model: model,
                    undo: undoManager, animation: spring)
    }

    private func select(_ id: String) {
        selection = id == Settings.listenerID ? nil : id
        focus = id
    }

    /// While a marker is dragged it follows the pointer 1 : 1 and the sound follows it; on release it settles on the grid.
    private func dragChanged(_ id: String, _ translation: CGSize, _ size: CGSize) {
        if drag?.id != id {
            drag = Drag(id: id, origin: s.spot(of: id))
            select(id)
        }
        guard let d = drag else { return }
        if translation != .zero { drag?.moved = true }
        let k = Float(scale(size))
        var copy = model.settings
        copy.place(id, at: PlanSpot(x: d.origin.x + Float(translation.width) / k, y: d.origin.y - Float(translation.height) / k))
        model.settings = copy   // one write per change, so a drag costs one mixing update
    }

    private func dragEnded() {
        guard let d = drag else { return }
        drag = nil
        guard d.moved else { return }   // a plain click does not nudge the marker onto the grid
        let target = PlanEdit.landing(s.spot(of: d.id), fine: NSEvent.modifierFlags.contains(.option), room: room)
        Self.commit(d.id, from: d.origin, to: target, name: "Move \(name(d.id))", model: model, undo: undoManager, animation: spring)
    }

    private func stopUsing(_ uid: String) {
        Self.setUsed(uid, false, name: model.speakerName(uid), model: model, undo: undoManager, animation: spring)
    }

    // MARK: body

    var body: some View {
        GeometryReader { geo in plan(in: geo.size) }
            .onChange(of: focus) { _, id in if let id, id != Settings.listenerID { selection = id } }   // focus follows selection; the window's automatic first focus on the listener must not clear it
            .onChange(of: focusRequest) { _, id in if let id { focus = id; focusRequest = nil } }
            .onChange(of: gestureActive) { _, active in if !active { dragEnded() } }   // a cancelled drag still lands and registers its undo
    }

    private func plan(in size: CGSize) -> some View {
        let k = scale(size)
        let centre = CGPoint(x: size.width / 2, y: size.height / 2)
        let rows = SidebarRows.split(speakers: s.speakers, devices: model.devices).inRoom
        let high = contrast == .increased
        let roomW = CGFloat(s.roomWidth) * k, roomH = CGFloat(s.roomDepth) * k
        let listener = screen(s.spot(of: Settings.listenerID), size)
        let effectsOn = s.upmixMode != 0 && !model.noSurroundBehind
        return ZStack {
            Color.clear.contentShape(Rectangle()).onTapGesture { selection = nil; focus = nil }   // empty floor selects the room
            RoundedRectangle(cornerRadius: 4).fill(Style.surface)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(Style.outline, lineWidth: high ? 2 : 1))
                .frame(width: roomW, height: roomH).position(centre)
                .allowsHitTesting(false)
            Canvas { ctx, _ in
                let left = centre.x - roomW / 2, top = centre.y - roomH / 2
                if !high {   // grid: 1 m lines, hidden at Increase Contrast
                    var grid = Path()
                    var x = left + k
                    while x < left + roomW - 0.5 { grid.move(to: CGPoint(x: x, y: top)); grid.addLine(to: CGPoint(x: x, y: top + roomH)); x += k }
                    var y = top + k
                    while y < top + roomH - 0.5 { grid.move(to: CGPoint(x: left, y: y)); grid.addLine(to: CGPoint(x: left + roomW, y: y)); y += k }
                    ctx.stroke(grid, with: .color(Style.decorative), lineWidth: 0.5)
                }
                // sound field round the listener: front stage, and the surround arcs behind
                let r = max(k, 44)
                func arc(_ from: Double, _ to: Double) -> Path {
                    var p = Path()
                    for a in stride(from: from, through: to, by: 3) {
                        let pt = CGPoint(x: listener.x + r * sin(a * .pi / 180), y: listener.y - r * cos(a * .pi / 180))
                        if a == from { p.move(to: pt) } else { p.addLine(to: pt) }
                    }
                    return p
                }
                let round = StrokeStyle(lineWidth: 4, lineCap: .round)
                ctx.stroke(arc(-30, 30), with: .color(Color.accentColor.opacity(high ? 0.6 : 0.45)), style: round)
                for (a, b) in [(-150.0, -90.0), (90.0, 150.0)] {
                    if effectsOn {
                        ctx.stroke(arc(a, b), with: .color(Color.accentColor.opacity(high ? 0.4 : 0.25)), style: round)
                    } else {
                        ctx.stroke(arc(a, b), with: .color(Style.outline.opacity(0.6)),
                                   style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [4, 4]))
                    }
                }
                // width bars: the line between a speaker's left and right sides, across its direction from the listener
                for row in rows where row.connected {
                    guard let sp = s.speakers[row.uid], sp.width > 0 else { continue }
                    let p = screen(PlanSpot(x: sp.x, y: sp.y), size)
                    var dx = p.x - listener.x, dy = p.y - listener.y
                    let len = hypot(dx, dy)
                    if len < 1 { dx = 1; dy = 0 } else { dx /= len; dy /= len }
                    let half = CGFloat(sp.width) * k / 2
                    let a = CGPoint(x: p.x - dy * half, y: p.y + dx * half), b = CGPoint(x: p.x + dy * half, y: p.y - dx * half)
                    var bar = Path(); bar.move(to: a); bar.addLine(to: b)
                    ctx.stroke(bar, with: .color(Style.outline), style: StrokeStyle(lineWidth: 4, lineCap: .round))
                    for end in [a, b] { ctx.fill(Path(ellipseIn: CGRect(x: end.x - 3, y: end.y - 3, width: 6, height: 6)), with: .color(Style.outline)) }
                }
            }
            .allowsHitTesting(false).accessibilityHidden(true)
            HStack(spacing: 4) { Image(systemName: "chevron.up").font(.system(size: 10)); Text("Front").textStyle(.callout) }
                .foregroundStyle(Style.helper).position(x: centre.x, y: centre.y - roomH / 2 - 8 - 8).accessibilityHidden(true)
            HStack(spacing: 4) {
                ZStack(alignment: .center) {   // a 1 m bracket
                    Rectangle().fill(Style.outline).frame(width: k, height: 1)
                    HStack { Rectangle().fill(Style.outline).frame(width: 1, height: 8); Spacer(); Rectangle().fill(Style.outline).frame(width: 1, height: 8) }
                        .frame(width: k)
                }
                Text("1 m").textStyle(.callout).foregroundStyle(Style.helper)
            }
            .fixedSize().position(x: centre.x - roomW / 2 + (k + 40) / 2, y: centre.y + roomH / 2 + 46).accessibilityHidden(true)
            if rows.isEmpty { emptyState.position(x: centre.x, y: centre.y - roomH / 4) }
            listenerMarker(size: size, at: listener)
            ForEach(rows) { puck($0, size: size) }
            if let d = drag, d.id != Settings.listenerID, d.moved { readout(for: d.id, size: size) }
        }
        .coordinateSpace(name: "plan")
        .frame(width: size.width, height: size.height)
        .onKeyPress(.escape) { selection = nil; return .handled }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Room plan")
        .accessibilityValue(PlanEdit.summary(speakers: rows.count, running: s.running, effectsOff: model.noSurroundBehind && s.upmixMode != 0))
        .accessibilityHint("Use arrow keys on a speaker to move it.")
    }

    private var emptyState: some View {
        VStack(spacing: 4) {
            Image(systemName: "hifispeaker.2").font(.system(size: 32)).foregroundStyle(Style.helper).padding(.bottom, 4)
            Text("No speakers in the room yet").textStyle(.headline)
            Text("Tick a speaker in the list to place it here.").textStyle(.callout).foregroundStyle(Style.helper)
        }
        .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true).frame(width: 300)
        .padding(8).background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .windowBackgroundColor).opacity(0.9)))   // the sound-field arc must not cross the words
        .allowsHitTesting(false)
    }

    /// "1.5 m left · 1.3 m behind you", above the marker being dragged.
    private func readout(for id: String, size: CGSize) -> some View {
        let p = s.spot(of: id)
        let at = screen(p, size)
        let text = Problems.whereText(dx: p.x - s.listenerX, dy: p.y - s.listenerY, readout: true)
        return Text(text).textStyle(.callout).monospacedDigit()
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(.regularMaterial, in: Capsule())
            .fixedSize()
            .position(x: min(max(at.x, 110), max(size.width - 110, 110)), y: max(at.y - 24 - 8 - 14, 14))
            .allowsHitTesting(false).accessibilityHidden(true)
    }

    // MARK: markers

    private func moveActions(_ id: String) -> some ViewModifier { MoveActions(move: { move(id, $0) }) }

    private struct MoveActions: ViewModifier {
        var move: (PlanEdit.Direction) -> Void
        func body(content: Content) -> some View {
            content
                .accessibilityAction(named: "Move left") { move(.left) }
                .accessibilityAction(named: "Move right") { move(.right) }
                .accessibilityAction(named: "Move forward") { move(.up) }
                .accessibilityAction(named: "Move back") { move(.down) }
        }
    }

    private func gesture(_ id: String, _ size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named("plan"))
            .updating($gestureActive) { _, state, _ in state = true }
            .onChanged { dragChanged(id, $0.translation, size) }
            .onEnded { _ in dragEnded() }
    }

    private func arrowKeys(_ id: String) -> (KeyPress) -> KeyPress.Result {
        { press in
            let dir: PlanEdit.Direction
            switch press.key {
            case .leftArrow: dir = .left
            case .rightArrow: dir = .right
            case .upArrow: dir = .up
            case .downArrow: dir = .down
            default: return .ignored
            }
            move(id, dir, big: press.modifiers.contains(.shift))
            return .handled
        }
    }

    private func listenerMarker(size: CGSize, at p: CGPoint) -> some View {
        let id = Settings.listenerID
        let at = s.spot(of: id)
        return VStack(spacing: 0) {
            Image(systemName: "location.north.circle.fill").font(.system(size: 30)).foregroundStyle(.primary)   // faces the top, never rotates
            Text("You").textStyle(.captionSemibold)
        }
        .frame(width: 48, height: 48)
        .overlay { if focus == id { Circle().stroke(Color.accentColor, lineWidth: 2).frame(width: 56, height: 56) } }
        .contentShape(Rectangle())
        .gesture(gesture(id, size))
        .focusable().focused($focus, equals: id).focusEffectDisabled()
        .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow], phases: [.down, .repeat], action: arrowKeys(id))
        .pointerStyle(drag?.id == id ? .grabActive : .grabIdle)
        .help("You")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("You")
        .accessibilityValue(Problems.listenerText(x: at.x, y: at.y))
        .accessibilityHint("Drag or use arrow keys to move where you sit.")
        .modifier(moveActions(id))
        .position(p)   // last: a positioned view fills the plan, so hover, help and hits must be set on the marker's own box first
        .zIndex(drag?.id == id ? 2 : 0.5)   // above unselected pucks (0), below a selected one (1)
    }

    private func puck(_ r: SidebarRows.Row, size: CGSize) -> some View {
        let uid = r.uid
        let sp = s.speakers[uid] ?? SpeakerSettings()
        let state = model.speakerState(uid)
        let paused = model.pausedByScene.contains(uid)
        let level = model.levels[uid] ?? 0
        let stereo = s.upmixMode == 0
        let roles = model.roles[uid] ?? []
        let isDragging = drag?.id == uid
        let selected = selection == uid
        let place = Problems.whereText(dx: sp.x - s.listenerX, dy: sp.y - s.listenerY)
        let roleLine: String? = compact || !s.running ? nil
            : !r.connected ? "Not connected" : paused ? state.words
            : Problems.mainRole(roles, stereo: stereo)
        let levelWord = model.playing.contains(uid) ? (level > 0 ? "playing" : "silent") : nil
        let at = screen(PlanSpot(x: sp.x, y: sp.y), size)
        return PuckView(name: r.name, role: roleLine, transport: r.transport, connected: r.connected, selected: selected,
                        focused: focus == uid, hovering: hover == uid, dragging: isDragging, paused: paused,
                        level: !compact && s.running && r.connected && !paused ? level : nil, warning: state.isWarning)
            .zIndex(isDragging ? 2 : selected ? 1 : 0)
            .gesture(gesture(uid, size))
            .simultaneousGesture(TapGesture(count: 2).onEnded { select(uid); showDetails() })
            .focusable().focused($focus, equals: uid).focusEffectDisabled()
            .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow], phases: [.down, .repeat], action: arrowKeys(uid))
            .onKeyPress(keys: [.delete, .deleteForward]) { _ in stopUsing(uid); return .handled }
            .onHover { hover = $0 ? uid : (hover == uid ? nil : hover) }
            .pointerStyle(isDragging ? .grabActive : .grabIdle)
            .contextMenu {
                Button("Show Details") { select(uid); showDetails() }
                Button("Stop Using") { stopUsing(uid) }
            }
            .help(r.name)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(r.name)
            .accessibilityValue(PlanEdit.puckValue(where: place, roles: roles, stereo: stereo, level: levelWord))
            .accessibilityHint("Drag or use arrow keys to move it. Press Delete to stop using it.")
            .accessibilityAddTraits(selected ? .isSelected : [])
            .modifier(moveActions(uid))
            .accessibilityAction(named: "Show details") { select(uid); showDetails() }
            .accessibilityAction(named: "Stop using") { stopUsing(uid) }
            .position(x: at.x, y: at.y + 12)   // last (see listenerMarker); +12 keeps the ring on the spot, the box is 24 taller than the ring
    }
}

/// One speaker marker (design §3.3.4): a 40 pt puck inside a 48 pt meter ring, with its name and role below.
private struct PuckView: View {
    var name: String
    var role: String?
    var transport: UInt32
    var connected: Bool
    var selected: Bool
    var focused: Bool
    var hovering: Bool
    var dragging: Bool
    var paused: Bool
    var level: Float?      // nil: no meter
    var warning: Bool
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let high = contrast == .increased
        let lit = hovering || dragging
        ZStack(alignment: .top) {
            ZStack {
                if let level { LevelMeter(level: level, kind: .ring(48)) }
                Group {
                    if !connected {
                        Circle().stroke(Style.outline, style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                    } else if selected {
                        Circle().fill(Color.accentColor)
                    } else {
                        Circle().fill(Style.surface)
                            .overlay(Circle().stroke(lit ? Color.primary : Style.outline, lineWidth: lit ? 1.5 : (high ? 2 : 1)))
                    }
                }
                .frame(width: 40, height: 40)
                .shadow(color: .black.opacity(connected ? (scheme == .dark ? 0.4 : 0.15) : 0), radius: dragging ? 6 : 2, y: dragging ? 3 : 1)
                Image(systemName: Style.deviceSymbol(transport: transport, connected: connected)).font(.system(size: 18))
                    .foregroundStyle(selected && connected ? Color.white : connected ? Color.primary : Style.helper)
                if warning {
                    Image(systemName: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor).font(.system(size: 14))
                        .offset(x: 15, y: -15)
                }
                if focused { Circle().stroke(Color.accentColor, lineWidth: 2).frame(width: 56, height: 56) }
            }
            .frame(width: 48, height: 48)
            .opacity(paused ? 0.4 : 1)
            VStack(spacing: 0) {
                Text(name).textStyle(.captionMedium).lineLimit(1).truncationMode(.middle)
                if let role { Text(role).textStyle(.caption).foregroundStyle(Style.helper).lineLimit(1) }
            }
            .padding(.horizontal, 3)
            .background(RoundedRectangle(cornerRadius: 4).fill(Color(nsColor: .windowBackgroundColor).opacity(0.85)))   // keeps walls and arcs from striking through the text
            .frame(maxWidth: 120)
            .padding(.top, 52)
        }
        .frame(width: RoomPlanView.puckBox.width, height: RoomPlanView.puckBox.height, alignment: .top)   // ring (48) plus the name line; the role line may hang below
        .contentShape(Path(RoomPlanView.puckHit(RoomPlanView.puckBox)))   // a dashed (disconnected) puck is hollow: clicks in its middle must still land
    }
}

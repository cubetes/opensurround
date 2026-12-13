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
    /// `roles` is the inspector's text (`AppModel.rolesLine`), nil when the speaker plays nothing.
    static func puckValue(where place: String, roles: String?, level: String?) -> String {
        [place, roles.map { "Plays \($0)" }, level]
            .compactMap { $0 }.joined(separator: ". ") + "."
    }
}

/// SwiftUI hands the plan a first focus on the first marker by itself, with no say from the user (`.defaultFocus` did not stop it).
/// Measured in a real window: it arrives when the plan is first drawn, whether or not the window is key yet.
/// The gate decides by when a focus arrives: before the plan's window is key, or in its first turn as key, it is the window's own
/// and is dropped; after that it is the user's. A focus the plan moves itself (a click, the sidebar's Return, VoiceOver) is always kept.
/// A ring shows, and keys act, only on a focus the gate let through.
struct FocusGate: Equatable {
    /// lean: the automatic focus came 19 ms after the plan was in a key window; 0.5 s covers a slow first layout. A Tab sooner is lost once.
    static let turn: TimeInterval = 0.5
    private var keySince: TimeInterval?   // when the plan was first in a key window
    private var userGave = false
    private(set) var admitted: String?    // the last focus let through

    /// The plan is in a key window at `t` (system uptime): it appeared in one, or its window became key.
    mutating func windowIsKey(at t: TimeInterval) { if keySince == nil { keySince = t } }

    /// The plan itself moved the focus: that focus, and every later one, is the user's.
    mutating func userMoved() { userGave = true }

    /// A focus that arrives at `t`: true when the plan must clear it, because the user did not give it.
    func drops(_ id: String?, at t: TimeInterval) -> Bool {
        guard id != nil, !userGave else { return false }
        guard let since = keySince else { return true }
        return t < since + Self.turn
    }

    /// Records a change of focus to `id` at `t`; false when the plan must clear it.
    mutating func admit(_ id: String?, at t: TimeInterval) -> Bool {
        let keep = !drops(id, at: t)
        admitted = keep ? id : nil
        return keep
    }

    /// Whether marker `id` shows a ring and takes keys: it is focused, and the gate let that focus through.
    func acts(on id: String, focus: String?) -> Bool { focus == id && admitted == id }
}

/// Tells the plan whether its window was key when the plan appeared, and each time that window becomes key.
private struct KeyWindowWatcher: NSViewRepresentable {
    var appeared: (Bool) -> Void
    var becameKey: () -> Void

    func makeNSView(context: Context) -> Watcher { Watcher(self) }
    func updateNSView(_ view: Watcher, context: Context) { view.owner = self }

    final class Watcher: NSView {
        var owner: KeyWindowWatcher
        nonisolated(unsafe) private var token: NSObjectProtocol?   // nonisolated(unsafe): read once more by deinit, after the last main-thread use

        init(_ owner: KeyWindowWatcher) {
            self.owner = owner
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { nil }
        deinit { token.map(NotificationCenter.default.removeObserver) }   // a view freed while still in its window must not leave its observer behind

        override func viewDidMoveToWindow() {
            token.map(NotificationCenter.default.removeObserver)
            token = nil
            guard let window else { return }
            // queue nil: runs at once, while the window becomes key
            token = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.owner.becameKey() }
            }
            DispatchQueue.main.async { [weak self] in   // not during the view update that added this view
                MainActor.assumeIsolated { if let self, let w = self.window { self.owner.appeared(w.isKeyWindow) } }
            }
        }
    }
}

/// Where each marker's name and role line go (design §3.3.4): below its ring, else above, else beside it; always inside the room,
/// and on another marker or label only when no spot inside the room is free. Pure, so it can be tested.
enum PlanLabels {
    static let ring: CGFloat = 48, gap: CGFloat = 3

    /// The label's size: the wider of the two lines (the name capped at 120 pt, scaled with the text) and one or two lines high.
    static func size(name: String, role: String?, scale: Double) -> CGSize {
        func width(_ s: String, _ weight: NSFont.Weight) -> CGFloat { (s as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 11 * scale, weight: weight)]).width }
        let wide = max(width(name, .medium), role.map { width($0, .regular) } ?? 0)
        return CGSize(width: min(wide.rounded(.up), 120 * scale) + 4, height: (11 * scale * 1.25).rounded(.up) * (role == nil ? 1 : 2))
    }

    /// `sizes[i]` is label i's size and `centres[i]` its marker's ring centre. `blocked` are other things a label must not cover;
    /// `soft` ones (the sound-field arcs, width-bar ends) it may cover rather than leave the room. Every label stays inside the room.
    static func place(sizes: [CGSize], centres: [CGPoint], room: CGRect, blocked: [CGRect] = [], soft: [CGRect] = []) -> [CGRect] {
        let inner = room.insetBy(dx: 4, dy: 4)
        let rings = centres.map { CGRect(x: $0.x - ring / 2, y: $0.y - ring / 2, width: ring, height: ring) }
        var placed: [CGRect] = []
        for (i, size) in sizes.enumerated() {
            let c = centres[i], reach = ring / 2 + gap
            func across(_ y: CGFloat) -> CGRect {   // centred on the marker, pushed sideways to stay inside the room
                CGRect(x: min(max(c.x - size.width / 2, inner.minX), max(inner.maxX - size.width, inner.minX)), y: y, width: size.width, height: size.height)
            }
            let tries = [across(c.y + reach), across(c.y - reach - size.height),
                         CGRect(x: c.x + reach, y: c.y - size.height / 2, width: size.width, height: size.height),
                         CGRect(x: c.x - reach - size.width, y: c.y - size.height / 2, width: size.width, height: size.height)]
            let hard = rings.indices.filter { $0 != i }.map { rings[$0] } + blocked + placed
            func clear(_ t: CGRect, of avoid: [CGRect]) -> Bool { inner.contains(t) && !avoid.contains { $0.intersects(t.insetBy(dx: -2, dy: -1)) } }
            let first = tries[0], pushedIn = CGRect(x: first.minX, y: min(max(first.minY, inner.minY), max(inner.maxY - size.height, inner.minY)),
                                                    width: size.width, height: size.height)
            // rather over an arc, then over another marker or name, than on or past a wall
            placed.append(tries.first { clear($0, of: hard + soft) } ?? tries.first { clear($0, of: hard) } ?? tries.first { inner.contains($0) } ?? pushedIn)
        }
        return placed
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
    var ghosts: [Placement.Spot] = []   // the placement helper's spots: drawn, never focused or clicked

    private struct Drag: Equatable {
        var id: String
        var origin: PlanSpot   // where the marker was when the drag began
        var moved = false
    }

    @State private var drag: Drag?
    @GestureState private var gestureActive = false   // false again however a gesture ends, even cancelled
    @FocusState private var focus: String?
    @State private var gate = FocusGate()   // ring and keys only for a focus the user gave
    @State private var hover: String?
    @Environment(\.undoManager) private var undoManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast

    /// `dragging` (snapshots only) shows that marker mid-drag.
    init(model: AppModel, selection: Binding<String?>, compact: Bool = false, focusRequest: Binding<String?> = .constant(nil),
         dragging: String? = nil, ghosts: [Placement.Spot] = [], showDetails: @escaping () -> Void = {}) {
        self.model = model
        self.ghosts = ghosts
        _selection = selection
        self.compact = compact
        _focusRequest = focusRequest
        self.showDetails = showDetails
        _drag = State(initialValue: dragging.map { Drag(id: $0, origin: model.settings.spot(of: $0), moved: true) })
    }

    private static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }
    private var s: Settings { model.settings }
    private var room: (w: Float, d: Float) { (s.roomWidth, s.roomDepth) }
    private var spring: Animation? { reduceMotion ? nil : .spring(response: 0.25, dampingFraction: 0.9) }

    // MARK: plan <-> metres (the only place screen and room coordinates meet)

    /// Space kept free round the room, for the marker names at its edges.
    nonisolated static let margin: CGFloat = 56, compactMargin: CGFloat = 28   // set-up's plan is small: its names may sit inside the floor

    /// Pixels per metre for a room of `room` metres (width, depth) drawn in `size`.
    nonisolated static func scale(_ size: CGSize, room: (w: Float, d: Float), margin: CGFloat = margin) -> CGFloat {
        max(1, min((size.width - 2 * margin) / CGFloat(room.w), (size.height - 2 * margin) / CGFloat(room.d)))
    }

    /// A puck's box, which takes its clicks: the ring. Its name is drawn, and takes clicks, on its own layer (`labels`), so empty sides never hide a neighbour.
    nonisolated static let puckBox = CGSize(width: 48, height: 48)

    /// Metres (x right, y ahead) to a point in the view; the view's centre is the room's centre and screen y points down.
    nonisolated static func screen(_ x: Float, _ y: Float, _ size: CGSize, room: (w: Float, d: Float), margin: CGFloat = margin) -> CGPoint {
        let k = scale(size, room: room, margin: margin)
        return CGPoint(x: size.width / 2 + CGFloat(x) * k, y: size.height / 2 - CGFloat(y) * k)
    }

    /// The inverse of `screen`.
    nonisolated static func metres(_ p: CGPoint, _ size: CGSize, room: (w: Float, d: Float), margin: CGFloat = margin) -> (x: Float, y: Float) {
        let k = scale(size, room: room, margin: margin)
        return (Float((p.x - size.width / 2) / k), Float((size.height / 2 - p.y) / k))
    }

    private var edge: CGFloat { compact ? Self.compactMargin : Self.margin }
    private func scale(_ size: CGSize) -> CGFloat { Self.scale(size, room: room, margin: edge) }
    private func screen(_ spot: PlanSpot, _ size: CGSize) -> CGPoint { Self.screen(spot.x, spot.y, size, room: room, margin: edge) }

    // MARK: edits (each one registers its own undo step)

    /// Moves `id` to `new` and registers a way back to `old`. Undoing registers the redo the same way.
    static func commit(_ id: String, from old: PlanSpot, to new: PlanSpot, name: String, model: AppModel, undo: UndoManager?,
                       animation: Animation? = nil) {
        commit([(id, old, new)], name: name, model: model, undo: undo, animation: animation)
    }

    /// Moves several markers in one write and one undo step (the placement helper's "Use These Positions").
    static func commit(_ moves: [(id: String, old: PlanSpot, new: PlanSpot)], name: String, model: AppModel, undo: UndoManager?,
                       animation: Animation? = nil) {
        withAnimation(animation) {
            var copy = model.settings
            for m in moves { copy.place(m.id, at: m.new) }
            model.settings = copy
        }
        let back = moves.map { (id: $0.id, old: model.settings.spot(of: $0.id), new: $0.old) }
        guard back.contains(where: { $0.old != $0.new }), let undo else { return }
        nonisolated(unsafe) let u = undo   // the handler runs on the main thread, where the manager lives
        undo.registerUndo(withTarget: model) { m in
            MainActor.assumeIsolated { commit(back, name: name, model: m, undo: u, animation: animation) }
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
        gate.userMoved()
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
            .background(KeyWindowWatcher(appeared: { if $0 { gate.windowIsKey(at: Self.now) } },
                                         becameKey: { gate.windowIsKey(at: Self.now) }))
            .onChange(of: focus) { _, id in   // selection follows the keyboard (§5.3), but not the window's automatic first focus
                if !gate.admit(id, at: Self.now) { focus = nil; return }
                if let id, id != Settings.listenerID { selection = id }
            }
            .onChange(of: focusRequest) { _, id in if let id { gate.userMoved(); focus = id; focusRequest = nil } }
            .onChange(of: gestureActive) { _, active in if !active { dragEnded() } }   // a cancelled drag still lands and registers its undo
    }

    private func plan(in size: CGSize) -> some View {
        let k = scale(size)
        let centre = CGPoint(x: size.width / 2, y: size.height / 2)
        let rows = SidebarRows.split(speakers: s.speakers, devices: model.devices).inRoom
        let high = contrast == .increased
        let roomW = CGFloat(s.roomWidth) * k, roomH = CGFloat(s.roomDepth) * k
        let listener = screen(s.spot(of: Settings.listenerID), size)
        let roomRect = CGRect(x: centre.x - roomW / 2, y: centre.y - roomH / 2, width: roomW, height: roomH)
        let effectsOn = s.upmixMode != 0 && !model.noSurroundBehind && !rows.isEmpty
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
                // arcs meet 3 : 1 against the floor (ruled 2026-12-12): front at full accent, surround at 80 %; dashed still means off
                let round = StrokeStyle(lineWidth: 4, lineCap: .round)
                if !rows.isEmpty { ctx.stroke(arc(-30, 30), with: .color(Color.accentColor), style: StrokeStyle(lineWidth: 5, lineCap: .round)) }   // none in an empty room: it would run through the words
                for (a, b) in [(-150.0, -90.0), (90.0, 150.0)] where !rows.isEmpty {
                    if effectsOn {
                        ctx.stroke(arc(a, b), with: .color(Color.accentColor.opacity(high ? 1 : 0.8)), style: round)
                    } else {
                        ctx.stroke(arc(a, b), with: .color(Style.outline), style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [4, 4]))
                    }
                }
                // placement ghosts: a dashed ring at each suggested spot, with a thin line from the speaker's puck
                for g in ghosts {
                    let to = screen(PlanSpot(x: g.x, y: g.y), size), from = screen(s.spot(of: g.uid), size)
                    var line = Path(); line.move(to: from); line.addLine(to: to)
                    ctx.stroke(line, with: .color(Style.outline), style: StrokeStyle(lineWidth: high ? 2 : 1, dash: [3, 3]))
                    let ring = Path(ellipseIn: CGRect(x: to.x - 18, y: to.y - 18, width: 36, height: 36))
                    ctx.fill(ring, with: .color(Style.surface.opacity(0.7)))
                    ctx.stroke(ring, with: .color(Color.accentColor), style: StrokeStyle(lineWidth: 2, dash: [4, 3]))
                }
                // width bars: the line between a speaker's left and right sides, across its direction from the listener
                for (a, b) in widthBars(rows, size: size, listener: listener) {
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
            .fixedSize().accessibilityHidden(true).allowsHitTesting(false)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)   // left edge of the room, 8 pt below it
            .padding(.leading, centre.x - roomW / 2).padding(.top, centre.y + roomH / 2 + (compact ? 4 : 8))   // set-up's frame ends 28 pt below the room: a Largest-size line must fit
            if rows.isEmpty { emptyState.position(x: centre.x, y: centre.y - roomH / 4) }
            listenerMarker(size: size, at: listener)
            ForEach(rows) { puck($0, size: size) }
            labels(rows, size: size, room: roomRect, listener: listener)
            if let d = drag, d.id != Settings.listenerID, d.moved { readout(for: d.id, size: size, room: roomRect).zIndex(4) }
        }
        .coordinateSpace(name: "plan")
        .frame(width: size.width, height: size.height)
        .onKeyPress(.escape) { selection = nil; return .handled }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Room plan")
        .accessibilityValue(PlanEdit.summary(speakers: rows.count, running: s.running, effectsOff: model.noSurroundBehind && s.upmixMode != 0))
        .accessibilityHint("Use arrow keys on a speaker to move it.")
    }

    /// The two ends of each width bar worth drawing: the line across a speaker's direction from the listener, only when 16 pt of it
    /// shows on each side of the ring (a shorter one reads as a slash through the puck).
    private func widthBars(_ rows: [SidebarRows.Row], size: CGSize, listener: CGPoint) -> [(CGPoint, CGPoint)] {
        rows.compactMap { row in
            guard row.connected, let sp = s.speakers[row.uid], CGFloat(sp.width) * scale(size) >= PlanLabels.ring + 32 else { return nil }
            let p = screen(PlanSpot(x: sp.x, y: sp.y), size)
            var dx = p.x - listener.x, dy = p.y - listener.y
            let len = hypot(dx, dy)
            if len < 1 { dx = 1; dy = 0 } else { dx /= len; dy /= len }
            let half = CGFloat(sp.width) * scale(size) / 2
            return (CGPoint(x: p.x - dy * half, y: p.y + dx * half), CGPoint(x: p.x + dy * half, y: p.y - dx * half))
        }
    }

    private var emptyState: some View {
        VStack(spacing: 4) {
            Image(systemName: "hifispeaker.2").font(.system(size: 32)).foregroundStyle(Style.helper).padding(.bottom, 4)
            Text("No speakers in the room yet").textStyle(.headline)
            Text("Tick a speaker in the list to place it here.").textStyle(.callout).foregroundStyle(Style.helper)
        }
        .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true).frame(width: 300)
        .shadow(color: Style.surface, radius: 1.5).shadow(color: Style.surface, radius: 1.5)   // a halo, not a box: the grid stays visible round the words
        .allowsHitTesting(false)
    }

    /// "1.5 m left · 1.3 m behind you", above the marker being dragged (below it when there is no room above), inside the room.
    private func readout(for id: String, size: CGSize, room: CGRect) -> some View {
        let p = s.spot(of: id)
        let at = screen(p, size)
        let text = Problems.whereText(dx: p.x - s.listenerX, dy: p.y - s.listenerY, readout: true)
        let half = ((text as NSString).size(withAttributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: 13 * s.textScale, weight: .regular)]).width / 2).rounded(.up) + 12
        let above = at.y - 24 - 8 - 14, y = above - 14 < room.minY + 4 ? at.y + 24 + 8 + 14 : above
        return Text(text).textStyle(.callout).monospacedDigit()
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(Style.surface, in: Capsule()).overlay(Capsule().stroke(Style.outline, lineWidth: 1))   // solid: the arcs and grid must not run through it
            .fixedSize()
            .position(x: min(max(at.x, room.minX + 4 + half), max(room.maxX - 4 - half, room.minX + 4 + half)), y: y)
            .allowsHitTesting(false).accessibilityHidden(true)
    }

    // MARK: labels (one layer above every marker, so a name is never covered)

    private func roleLine(_ r: SidebarRows.Row) -> String? {
        compact || !s.running ? nil
            : !r.connected ? "Not connected" : model.pausedByScene.contains(r.uid) ? model.speakerState(r.uid).words
            : model.rolesLine(r.uid, one: true)
    }

    private func labels(_ rows: [SidebarRows.Row], size: CGSize, room: CGRect, listener: CGPoint) -> some View {
        let lines = rows.map { ($0.name, roleLine($0)) }
        let r = max(scale(size), 44)
        let side = CGSize(width: r / 2 + 6, height: r * 0.866 + 6)   // each surround arc's box (90° to 150° from the front)
        let ends = widthBars(rows, size: size, listener: listener).flatMap { [$0.0, $0.1] }.map { CGRect(x: $0.x - 6, y: $0.y - 6, width: 12, height: 12) }
        let ghostBoxes = ghosts.map { g -> CGRect in let c = screen(PlanSpot(x: g.x, y: g.y), size); return CGRect(x: c.x - 18, y: c.y - 18, width: 36, height: 36) }
        let rects = PlanLabels.place(sizes: lines.map { PlanLabels.size(name: $0.0, role: $0.1, scale: model.settings.textScale) },
                                     centres: rows.map { screen(PlanSpot(x: s.speakers[$0.uid]?.x ?? 0, y: s.speakers[$0.uid]?.y ?? 0), size) },
                                     room: room, blocked: [CGRect(x: listener.x - 24, y: listener.y - 24, width: 48, height: 48)],   // the listener;
                                     soft: [CGRect(x: listener.x - r / 2, y: listener.y - r - 3, width: r, height: r * 0.134 + 6),   // the front arc (±30° of radius r),
                                            CGRect(x: listener.x + r / 2 - 3, y: listener.y - 3, width: side.width, height: side.height),   // both surround arcs,
                                            CGRect(x: listener.x - r - 3, y: listener.y - 3, width: side.width, height: side.height)] + ends + ghostBoxes)   // the width-bar ends, and the placement ghosts
        return ZStack {
            ForEach(rows.indices.filter { rows[$0].uid != drag?.id }, id: \.self) { i in   // the readout stands in for the label being dragged
                VStack(spacing: 0) {
                    Text(lines[i].0).textStyle(.captionMedium).lineLimit(1).truncationMode(.middle)
                    if let role = lines[i].1 { Text(role).textStyle(.caption).foregroundStyle(Style.helper).lineLimit(1) }
                }
                .shadow(color: Style.surface, radius: 1.5).shadow(color: Style.surface, radius: 1.5).shadow(color: Style.surface, radius: 1.5)   // a halo, so lines under the text do not strike through it
                .frame(width: rects[i].width, height: rects[i].height)
                .contentShape(Rectangle())
                .onTapGesture { select(rows[i].uid) }   // the name is part of the marker's target (§3.3.4); a drag from it moves nothing
                .position(x: rects[i].midX, y: rects[i].midY)   // last (see listenerMarker)
            }
        }
        .accessibilityHidden(true).zIndex(3)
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
            guard gate.acts(on: id, focus: focus) else { return .ignored }   // a key never moves a speaker that shows no ring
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
        .overlay { if gate.acts(on: id, focus: focus) { Circle().stroke(Color.accentColor, lineWidth: 2).frame(width: 56, height: 56) } }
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
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { select(id) }
        .modifier(moveActions(id))
        .position(p)   // last: a positioned view fills the plan, so hover, help and hits must be set on the marker's own box first
        .zIndex(drag?.id == id ? 2 : 0.5)   // above unselected pucks (0), below a selected one (1)
    }

    private func puck(_ r: SidebarRows.Row, size: CGSize) -> some View {
        let uid = r.uid
        let sp = s.speakers[uid] ?? SpeakerSettings()
        let state = model.speakerState(uid)
        let paused = model.pausedByScene.contains(uid)
        let isDragging = drag?.id == uid
        let selected = selection == uid
        let place = Problems.whereText(dx: sp.x - s.listenerX, dy: sp.y - s.listenerY)
        let levelWord = model.playing.contains(uid) ? (model.sounding.contains(uid) ? "playing" : "silent") : nil
        let at = screen(PlanSpot(x: sp.x, y: sp.y), size)
        return PuckView(transport: r.transport, connected: r.connected, selected: selected,
                        focused: gate.acts(on: uid, focus: focus), hovering: hover == uid, dragging: isDragging, paused: paused,
                        meter: !compact && s.running && r.connected && !paused ? uid : nil, model: model, warning: state.isWarning)
            .zIndex(isDragging ? 2 : selected ? 1 : 0)
            .gesture(gesture(uid, size))
            .simultaneousGesture(TapGesture(count: 2).onEnded { select(uid); showDetails() })
            .focusable().focused($focus, equals: uid).focusEffectDisabled()
            .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow], phases: [.down, .repeat], action: arrowKeys(uid))
            .onKeyPress(keys: [.delete, .deleteForward]) { _ in
                guard gate.acts(on: uid, focus: focus) else { return .ignored }
                stopUsing(uid); return .handled
            }
            .onHover { hover = $0 ? uid : (hover == uid ? nil : hover) }
            .pointerStyle(isDragging ? .grabActive : .grabIdle)
            .contextMenu {
                Button("Show Details") { select(uid); showDetails() }
                Button("Stop Using") { stopUsing(uid) }
            }
            .help(r.name)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(r.name)
            .accessibilityValue(PlanEdit.puckValue(where: place, roles: model.rolesLine(uid), level: levelWord))
            .accessibilityHint("Drag or use arrow keys to move it. Press Delete to stop using it.")
            .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction { select(uid) }
            .modifier(moveActions(uid))
            .accessibilityAction(named: "Show details") { select(uid); showDetails() }
            .accessibilityAction(named: "Stop using") { stopUsing(uid) }
            .position(x: at.x, y: at.y)   // last (see listenerMarker)
    }
}

/// One speaker marker (design §3.3.4): a 40 pt puck inside a 48 pt meter ring. Its name and role are drawn by `labels`.
private struct PuckView: View {
    var transport: UInt32
    var connected: Bool
    var selected: Bool
    var focused: Bool
    var hovering: Bool
    var dragging: Bool
    var paused: Bool
    var meter: String?     // the speaker whose live level the ring shows; nil: no meter
    var model: AppModel
    var warning: Bool
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let high = contrast == .increased
        let lit = hovering || dragging
        ZStack(alignment: .top) {
            ZStack {
                if let meter { LiveMeter(model: model, uid: meter, kind: .ring(48), tint: selected && connected ? .primary : .accentColor) }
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
            .opacity(paused ? 0.55 : 1)   // 0.4 left the glyph under 3 : 1
        }
        .frame(width: RoomPlanView.puckBox.width, height: RoomPlanView.puckBox.height, alignment: .top)
        .contentShape(Rectangle())   // a dashed (disconnected) puck is hollow: clicks in its middle must still land
    }
}

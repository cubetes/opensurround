import AppKit
import SwiftUI

/// What the menu bar popover asks of the Room window. The popover sets `request` and opens the window; the window takes it
/// on appear (it may not exist yet) and clears it.
@MainActor @Observable
final class RoomRouter {
    enum Request: Equatable { case speaker(String), lineUp }
    var request: Request?
}

extension AppModel {
    /// Ticks or unticks a speaker (the sidebar and the set-up list).
    func setUsed(_ uid: String, _ on: Bool) { settings.speakers[uid, default: SpeakerSettings()].enabled = on }

    /// Check Sync needs a line-up that is not running, every playing speaker measured and heard (design §3.5.4). One rule for the sheet and the inspector.
    var canCheckSync: Bool { !calibrating && LineUp.canCheckSync(running: settings.running, playing: playing, settings: settings, notHeard: notHeard) }

    /// A speaker's state in words, for its row and puck (design §3.2.3).
    func speakerState(_ uid: String) -> Problems.SpeakerState {
        let s = settings
        let sp = s.speakers[uid] ?? SpeakerSettings()
        return Problems.state(connected: devices.contains { $0.uid == uid }, paused: pausedByScene.contains(uid), scene: s.scene,
                              stuttering: stuttering[uid], notHeard: notHeard.contains(uid),
                              moved: sp.isStale(listenerX: s.listenerX, listenerY: s.listenerY), measured: sp.measuredLatencyMs != nil)
    }
}

/// The sidebar's two lists (design §3.3.2).
enum SidebarRows {
    struct Row: Equatable, Identifiable {
        var uid: String
        var name: String
        var transport: UInt32
        var connected: Bool
        var id: String { uid }
    }

    static let maxSpeakers = 8

    /// "In the room": every ticked speaker, present or not. "Not in use": present devices that are not ticked. Both by name.
    static func split(speakers: [String: SpeakerSettings], devices: [AudioDevice]) -> (inRoom: [Row], notInUse: [Row]) {
        func byName(_ rows: [Row]) -> [Row] { rows.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending } }
        let inRoom = speakers.filter(\.value.enabled).map { uid, sp in
            let d = devices.first { $0.uid == uid }
            return Row(uid: uid, name: d?.name ?? sp.name ?? uid, transport: d?.transport ?? 0, connected: d != nil)
        }
        let rest = devices.filter { speakers[$0.uid]?.enabled != true }.map { Row(uid: $0.uid, name: $0.name, transport: $0.transport, connected: true) }
        return (byName(inRoom), byName(rest))
    }

    /// A box that is off cannot be ticked once eight are on.
    static func canTick(isOn: Bool, ticked: Int) -> Bool { isOn || ticked < maxSpeakers }

    /// The second line of a ticked row: the state, then the delay in use for a measured or guessed speaker.
    static func detail(_ state: Problems.SpeakerState, delayMs: Int) -> String {
        switch state {
        case .measured, .guess, .moved: "\(state.words) ·\u{00A0}\(delayMs) ms"   // no-break space: a wrapped line takes the dot down with the number
        default: state.words
        }
    }
}

/// A segmented control that fills its column (design §3.2): SwiftUI's own keeps its natural width. `selected` nil = no segment chosen.
struct FullWidthSegments: NSViewRepresentable {
    var label: String
    var hint: String
    var titles: [String]
    var tips: [String] = []
    var selected: Int?
    var value: String   // VoiceOver's value (design §5.6): what is chosen, also when no segment is ("Custom")
    var large: Bool
    var onSelect: (Int) -> Void

    final class Coordinator: NSObject {
        var onSelect: (Int) -> Void = { _ in }
        @objc func pick(_ sender: NSSegmentedControl) { onSelect(sender.selectedSegment) }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSSegmentedControl {
        let c = NSSegmentedControl(labels: titles, trackingMode: .selectOne, target: context.coordinator, action: #selector(Coordinator.pick(_:)))
        c.segmentDistribution = .fillEqually
        return c
    }

    func updateNSView(_ c: NSSegmentedControl, context: Context) {
        context.coordinator.onSelect = onSelect
        configure(c, enabled: context.environment.isEnabled)
    }

    /// Everything but the action, so a test can check it on a real control. `enabled` follows SwiftUI's `.disabled`.
    func configure(_ c: NSSegmentedControl, enabled: Bool) {
        c.controlSize = large ? .large : .regular
        c.selectedSegment = selected ?? -1
        c.isEnabled = enabled
        for (i, tip) in tips.enumerated() { c.setToolTip(tip, forSegment: i) }
        c.setAccessibilityLabel(label)
        c.setAccessibilityValue(value)
        c.setAccessibilityHelp(hint)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView c: NSSegmentedControl, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? c.fittingSize.width, height: c.fittingSize.height)
    }
}

/// Film / Music / Game / Night; Custom is shown by no segment being chosen.
struct ScenePicker: View {
    @Bindable var model: AppModel

    var body: some View {
        let scenes = Scene.allCases.filter { $0 != .custom }
        FullWidthSegments(label: "Scene", hint: "Changes several sound settings at once.", titles: scenes.map(\.title), tips: scenes.map(\.helper),
                          selected: scenes.firstIndex(of: model.settings.scene), value: model.settings.scene.title, large: model.settings.textScale >= 1.4,
                          onSelect: { if scenes.indices.contains($0) { model.choose(scenes[$0]) } })
    }
}

/// Hidden buttons for ⌘1 to ⌘4: an `LSUIElement` app has no menu bar, so every shortcut sits on a button. The popover and the Room window share them.
struct SceneShortcuts: View {
    var model: AppModel

    var body: some View {
        ForEach(Array([Scene.film, .music, .game, .night].enumerated()), id: \.offset) { i, scene in
            Button("") { model.choose(scene) }.keyboardShortcut(KeyEquivalent(Character("\(i + 1)")), modifiers: .command)
        }
        .frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
    }
}

/// The Room window (design §3.3): speaker list, room plan with a banner above it, inspector. Shows the set-up flow instead
/// while `settings.onboarded` is false.
struct RoomWindow: View {
    @Bindable var model: AppModel
    @State private var selection: String?
    @State private var inspectorShown = true
    @State private var showLineUp = false
    @State private var focusRequest: String?
    @State private var moreOpen = false
    @State private var suggesting = false   // the placement helper's ghosts are shown
    private var dragging: String?   // snapshots only: a marker shown mid-drag
    @Environment(RoomRouter.self) private var router: RoomRouter?
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.undoManager) private var undoManager
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(model: AppModel, selection: String? = nil, dragging: String? = nil, suggesting: Bool = false) {
        self.model = model
        _selection = State(initialValue: selection)
        _suggesting = State(initialValue: suggesting)
        self.dragging = dragging
    }

    var body: some View {
        let scale = model.settings.textScale
        ZStack {
            if model.settings.onboarded {
                room.frame(minWidth: 900 + (scale - 1) * 480, minHeight: 600 + (scale - 1) * 100)   // 1092 × 640 at Largest
                    .transition(.opacity)
            } else {
                Onboarding(model: model).transition(.opacity)
            }
        }
        .background { windowShortcuts }   // set-up needs ⌘W too
        .animation(.easeInOut(duration: reduceMotion ? 0.2 : 0.3), value: model.settings.onboarded)
        .textStyle(.body)
        .environment(\.textScale, scale)
        .onChange(of: router?.request, initial: true) { _, request in
            guard let request else { return }
            switch request {
            case .speaker(let uid): selection = uid; inspectorShown = true
            case .lineUp: showLineUp = true
            }
            router?.request = nil
        }
    }

    private func handle(_ button: ProblemButton, _ problem: Problem) {
        switch button {
        case .tryAgain: model.tryAgain()
        case .wiredOnly: model.settings.wiredOnly = true
        case .openCaptureSettings: model.openCaptureSettings()
        case .openMicSettings: model.openMicrophoneSettings()
        case .dismiss: model.dismiss(problem)
        case .lineUp, .lineUpAgain: showLineUp = true
        case .openRoom: break   // already here
        }
    }

    // MARK: the window

    @ViewBuilder private var room: some View {
        let scale = model.settings.textScale
        NavigationSplitView {
            sidebar.navigationSplitViewColumnWidth(min: 200 * scale, ideal: 236 * scale, max: 280 * scale)
        } detail: {
            VStack(spacing: 0) {
                bannerArea
                RoomPlanView(model: model, selection: $selection, focusRequest: $focusRequest, dragging: dragging,
                             ghosts: suggesting ? model.placementSuggestion() : [], showDetails: { inspectorShown = true })
            }
            .inspector(isPresented: $inspectorShown) {
                inspector.inspectorColumnWidth(min: 280 * scale, ideal: 300 * scale, max: 360 * scale)
            }
        }
        .navigationTitle("Room")
        .onChange(of: selection) { _, now in if now != nil { suggesting = false } }   // the ghosts never show without their panel
        .onChange(of: inspectorShown) { _, shown in if !shown { suggesting = false } }
        .onChange(of: model.placementSpeakers().isEmpty) { _, none in if none { suggesting = false } }
        .navigationSubtitle(model.statusLine.replacingOccurrences(of: "Timing is the Mac’s guess", with: "Mac’s guess"))   // the long form is cut by the scene picker (design review m2)
        .toolbar { toolbar }
        .background {
            SceneShortcuts(model: model)
            WindowVisibility { model.watchLevels($0) }   // meters poll only while the window is open
        }
        .sheet(isPresented: $showLineUp, onDismiss: { model.lineUpSheetClosed() }) { LineUpPanel(model: model) }
    }

    @ViewBuilder private var inspector: some View {
        Group {
            if let uid = selection, model.settings.speakers[uid] != nil || model.devices.contains(where: { $0.uid == uid }) {
                SpeakerInspector(model: model, uid: uid, onButton: handle)
            } else {
                RoomInspector(model: model, suggesting: $suggesting, lineUp: { showLineUp = true }, usePositions: usePositions)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: selection)
    }

    /// "Use These Positions": every suggested speaker moves in one undoable step. The line-up goes stale by itself, as after a drag.
    private func usePositions(_ spots: [Placement.Spot]) {
        RoomPlanView.commit(spots.map { (id: $0.uid, old: model.settings.spot(of: $0.uid), new: PlanSpot(x: $0.x, y: $0.y)) },
                            name: "Use Suggested Positions", model: model, undo: undoManager,
                            animation: reduceMotion ? nil : .spring(response: 0.25, dampingFraction: 0.9))
    }

    // MARK: toolbar and shortcuts (design §3.3.1, §5.4)

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        let lineUpReady = model.settings.running && !model.playing.isEmpty
        ToolbarItem(placement: .navigation) {
            HStack(spacing: 8) {
                Text("Surround").accessibilityHidden(true)
                Toggle("Surround", isOn: $model.settings.running).toggleStyle(.switch).labelsHidden().controlSize(.regular)
                    .accessibilityLabel("Surround")
                    .accessibilityValue(model.settings.running ? "on" : "off")
                    .accessibilityHint("Plays your Mac’s sound on your chosen speakers.")
            }
        }
        ToolbarItem(placement: .principal) { ScenePicker(model: model).frame(width: 220) }
        ToolbarItem(placement: .primaryAction) {
            Button { showLineUp = true } label: { Label("Line Up Speakers…", systemImage: "waveform.badge.mic").labelStyle(.titleAndIcon) }
                .keyboardShortcut("l")
                .disabled(!lineUpReady)
                .help(lineUpReady ? "Line Up Speakers…" : "Turn Surround on first.")
                .accessibilityLabel("Line up speakers")
                .accessibilityHint(lineUpReady ? "Plays a short sound from each speaker and measures it with a microphone." : "Turn Surround on first.")
        }
        ToolbarItem(placement: .primaryAction) {
            Button { if model.openFile() { openWindow(id: "player") } } label: { Label("File", systemImage: "play.rectangle").labelStyle(.titleAndIcon) }
                .keyboardShortcut("o")
                .help("Play File…")
                .accessibilityLabel("Play a file")
                .accessibilityHint("Opens a film or music file in OpenSurround’s player.")
        }
        ToolbarItem(placement: .primaryAction) {
            Button { inspectorShown.toggle() } label: { Label("Inspector", systemImage: "sidebar.right") }
                .keyboardShortcut("i", modifiers: [.command, .option])
                .help(inspectorShown ? "Hide inspector" : "Show inspector")
                .accessibilityLabel(inspectorShown ? "Hide inspector" : "Show inspector")
        }
    }

    /// Hidden buttons: an `LSUIElement` app has no menu bar, so every shortcut sits on a button.
    private var windowShortcuts: some View {
        Group {
            Button("") { dismissWindow(id: "room") }.keyboardShortcut("w")
            if model.settings.onboarded {   // set-up has its own (step 3 only)
                Button("") { undoManager?.undo() }.keyboardShortcut("z")
                Button("") { undoManager?.redo() }.keyboardShortcut("z", modifiers: [.command, .shift])
            }
        }
        .frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
    }

    // MARK: banner area (design §3.3.5)

    @ViewBuilder private var bannerArea: some View {
        let list = model.problems
        if let first = list.first {
            VStack(alignment: .trailing, spacing: 4) {
                ProblemBanner(severity: first.severity, copy: model.copy(of: first, popover: false), compact: false,
                              onButton: { handle($0, first) }, onClose: first.severity == .info ? { model.dismiss(first) } : nil)
                if list.count > 1 {
                    Button("\(list.count - 1) more…") { moreOpen = true }
                        .buttonStyle(.borderless).frame(minHeight: 24)
                        .popover(isPresented: $moreOpen) {
                            VStack(spacing: 8) {
                                ForEach(list.dropFirst(), id: \.id) { p in
                                    ProblemBanner(severity: p.severity, copy: model.copy(of: p, popover: false), compact: true,
                                                  onButton: { handle($0, p) }, onClose: p.severity == .info ? { model.dismiss(p) } : nil)
                                }
                            }
                            .padding(12).frame(width: 360)
                            .environment(\.textScale, model.settings.textScale)
                        }
                }
            }
            .padding(12)
        }
    }

    // MARK: sidebar (design §3.3.2)

    private var sidebar: some View {
        let rows = SidebarRows.split(speakers: model.settings.speakers, devices: model.devices)
        let ticked = model.settings.speakers.values.filter(\.enabled).count
        return List(selection: $selection) {
            if !rows.inRoom.isEmpty {
                Section("In the room") { ForEach(rows.inRoom) { row($0, on: true, ticked: ticked) } }
            }
            if !rows.notInUse.isEmpty {
                Section("Not in use") { ForEach(rows.notInUse) { row($0, on: false, ticked: ticked) } }
            }
        }
        .listStyle(.sidebar)
        .onKeyPress(.return) {   // Return hands the keyboard to that speaker's marker on the plan
            guard let selection else { return .ignored }
            focusRequest = selection
            return .handled
        }
        .onKeyPress(.space) {   // Space ticks or unticks the selected row (design §5.5)
            guard let selection else { return .ignored }
            let on = model.settings.speakers[selection]?.enabled ?? false
            if SidebarRows.canTick(isOn: on, ticked: ticked) { model.setUsed(selection, !on) }
            return .handled
        }
    }

    private func row(_ r: SidebarRows.Row, on: Bool, ticked: Int) -> some View {
        let sp = model.settings.speakers[r.uid] ?? SpeakerSettings()
        let state = model.speakerState(r.uid)
        let delay = Int((sp.measuredLatencyMs.map(Double.init) ?? model.devices.first { $0.uid == r.uid }?.reportedLatencyMs ?? 0).rounded())
        let detail = SidebarRows.detail(state, delayMs: delay)
        let canTick = SidebarRows.canTick(isOn: on, ticked: ticked)
        return HStack(spacing: 6 * model.settings.textScale) {
            Toggle("Use \(r.name)", isOn: Binding(get: { on }, set: { model.setUsed(r.uid, $0) }))
                .toggleStyle(.checkbox).labelsHidden()
                .disabled(!canTick)
                .help(canTick ? "" : "OpenSurround can play on up to 8 speakers. Untick one to add another.")
                .accessibilityLabel("Use \(r.name)")
                .accessibilityValue(on ? "on" : "off")
            DeviceGlyph(transport: r.transport, connected: r.connected, column: 22)
                .opacity(r.connected ? 1 : 0.6)   // only the picture fades: its words must stay readable
            VStack(alignment: .leading, spacing: 0) {
                Text(r.name).textStyle(.body).lineLimit(1).truncationMode(.tail).help(r.name)
                if on {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        if state != .disconnected { StatusLabel(state: state) }   // its glyph is the device glyph already
                        Text(detail).textStyle(.callout).foregroundStyle(Style.helper).lineLimit(3).fixedSize(horizontal: false, vertical: true)   // wraps: status words are never cut
                    }
                }
            }
            .accessibilityHidden(true)   // the row below says it once
        }
        .frame(minHeight: (on ? 44 : 28) + (on && detail.count > 24 ? 16 * model.settings.textScale : 0))   // lean: a long status gets a taller row by length; measure it if a status is ever added
        .contextMenu {
            Button("Show Details") { selection = r.uid; inspectorShown = true }
            if on { Button("Stop Using") { model.setUsed(r.uid, false) } }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(r.name)
        .accessibilityValue(on ? detail.replacingOccurrences(of: " ·\u{00A0}\(delay) ms", with: ", delay \(delay) milliseconds") : "Not in use")
        .accessibilityHint("Select to see its details.")
    }
}

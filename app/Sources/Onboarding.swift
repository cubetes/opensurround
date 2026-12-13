import CoreAudio
import SwiftUI

/// The rules and words of the first-run set-up flow (design §3.4). Pure, so they can be tested.
enum SetUp {
    enum Step: Int, CaseIterable {
        case welcome = 1, speakers, place, listen, lineUp, done

        var next: Step? { Step(rawValue: rawValue + 1) }
        var previous: Step? { Step(rawValue: rawValue - 1) }

        var symbol: String {
            switch self {
            case .welcome: "hifispeaker.2.fill"
            case .speakers: "hifispeaker.fill"
            case .place: "square.grid.3x3"
            case .listen: "speaker.wave.3.fill"
            case .lineUp: "waveform.badge.mic"
            case .done: "checkmark.circle"
            }
        }

        var title: String {
            switch self {
            case .welcome: "Play your Mac on all your speakers"
            case .speakers: "Which speakers should play?"
            case .place: "Where are they?"
            case .listen: "Play something"
            case .lineUp: "Line up your speakers"
            case .done: "You’re all set"
            }
        }

        /// The sentence under the title. The last step's is built from state: `doneBody`.
        var body: String {
            switch self {
            case .welcome: "OpenSurround sends your Mac’s sound to several speakers at once, lines them up in time, and spreads the sound around you."
            case .speakers: "Switch on the speakers you want to use. Bluetooth speakers must be connected to the Mac first."
            case .place: "Drag each speaker to where it stands. You are the arrow, facing the front of the room — usually your screen."
            case .listen: "Play a song or a video on your Mac now. You should hear it from every speaker."
            case .lineUp: "OpenSurround plays a short sound from each speaker and listens with a microphone. Then every speaker plays at exactly the same moment."
            case .done: ""
            }
        }

        /// The borderless button next to the primary one.
        var secondary: String? {
            switch self {
            case .welcome: "Skip Set-Up"
            case .lineUp: "Skip for Now"
            default: nil
            }
        }
    }

    static let stepCount = Step.allCases.count

    static func stepSpoken(_ step: Step) -> String { "Step \(step.rawValue) of \(stepCount)" }

    /// Only the speakers step and the place step can hold you back: both need one ticked (the plan can untick one).
    static func canContinue(_ step: Step, ticked: Int) -> Bool { (step != .speakers && step != .place) || ticked >= 1 }

    /// Why Continue is off, or nil.
    static func holdBackHelp(_ step: Step, ticked: Int) -> String? {
        canContinue(step, ticked: ticked) ? nil : step == .speakers ? tickOneHelp : placeNeedsOneHelp
    }

    /// Height of the speaker list: up to six rows, each as tall as the text size needs. The page scrolls if that is too much.
    static func listHeight(devices: Int, textScale: Double) -> Double { Double(min(max(devices, 1), 6)) * 36 * textScale + 8 }

    /// The speaker list's one sentence when no output device is found.
    static let noSpeakers = "No speakers found yet."

    /// Height of the room plan on the place step: 310 pt, so the step fits the window at the standard size; less at the larger text sizes.
    static func planHeight(textScale: Double) -> Double { 310 - (textScale - 1) * 200 }

    static let tickOneHelp = "Tick at least one speaker."
    static let placeNeedsOneHelp = "Go back and tick at least one speaker."
    static let silentTimingHelp = "Without lining up, timing is the Mac’s guess and you may hear an echo."

    /// The primary button. On the line-up step it follows the panel's page.
    static func primary(_ step: Step, lineUp: LineUp.Step) -> String {
        switch step {
        case .welcome: "Allow Sound Capture"
        case .speakers, .place, .listen: "Continue"
        case .done: "Finish"
        case .lineUp:
            switch lineUp {
            case .prepare, .stopped: "Start"
            case .running: "Stop"
            case .results: "Continue"
            case .failed(let failure): failure.copy.button?.title ?? "Try Again"
            }
        }
    }

    /// Body of the last step: how many speakers, whether they are lined up, and the delay.
    static func doneBody(speakers n: Int, linedUp: Bool, lateMs: Double?) -> String {
        ["\(n) speaker\(n == 1 ? "" : "s")", linedUp ? "Lined up" : "Timing is the Mac’s guess", lateMs.map { "Sound is \(Int($0.rounded())) ms late" }]
            .compactMap { $0 }.joined(separator: " · ") + "."
    }

    /// The default output is ticked when the speakers step first shows, if nothing is ticked yet.
    static func defaultTick(devices: [AudioDevice], defaultID: AudioDeviceID, ticked: Int) -> String? {
        ticked == 0 ? devices.first { $0.id == defaultID }?.uid : nil
    }

    // MARK: the listen step

    static let silentAfter = 5.0   // seconds a speaker stays silent, while others play, before it is named

    /// "Playing" while the speaker's held level is above −50 dB (the meter's zero), else "Silent".
    // lean: the held level falls 20 dB a second, so "in the last 2 s" is about right; keep a history if it must be exact.
    static func word(level: Float) -> String { level > 0 ? "Playing" : "Silent" }

    /// When each currently silent speaker went quiet; speakers that sound again are dropped.
    static func quietSince(_ since: [String: Date], levels: [String: Float], uids: [String], now: Date) -> [String: Date] {
        var next: [String: Date] = [:]
        for uid in uids where (levels[uid] ?? 0) <= 0 { next[uid] = since[uid] ?? now }
        return next
    }

    static func quietSeconds(_ since: [String: Date], now: Date) -> [String: Double] { since.mapValues { now.timeIntervalSince($0) } }

    enum Listen: Equatable {
        case waiting, coming, silent(String)   // the speaker's UID
        case blocked                           // the capture-blocked card
    }

    /// What the status line under the meters says. `uids` are the ticked speakers, in the order shown.
    static func listen(heard: Bool, captureHint: Bool, uids: [String], levels: [String: Float], quiet: [String: Double]) -> Listen {
        if captureHint { return .blocked }
        guard heard else { return .waiting }
        let somePlaying = uids.contains { (levels[$0] ?? 0) > 0 }
        if somePlaying, let uid = uids.first(where: { (levels[$0] ?? 0) <= 0 && (quiet[$0] ?? 0) >= silentAfter }) { return .silent(uid) }
        return .coming
    }

    /// Sound counts as heard when the tap delivered some, or a file plays (the tap is off while a file plays, so its flag is stale).
    @MainActor static func heard(_ model: AppModel) -> Bool { model.hasHeardSound || model.player?.isPlaying == true }

    static func silentText(_ name: String) -> String { "No sound from \(name) yet. Check it’s switched on and turned up." }

    static let capture = (title: "OpenSurround can’t hear your Mac",
                          body: "If something is playing and the meters stay still, allow OpenSurround in System Settings › Privacy & Security › Screen & System Audio Recording. Then click Try Again. If it still stays silent, quit and reopen OpenSurround.")
}

/// Hands the window a view sits in to `onWindow`.
struct WindowAccess: NSViewRepresentable {
    var onWindow: (NSWindow) -> Void

    final class Finder: NSView {
        var onWindow: (NSWindow) -> Void = { _ in }
        override func viewDidMoveToWindow() {
            guard let window else { return }
            DispatchQueue.main.async { [onWindow] in onWindow(window) }   // not during the view update that added this view
        }
    }

    func makeNSView(context: Context) -> Finder { Finder() }
    func updateNSView(_ view: Finder, context: Context) { view.onWindow = onWindow }
}

/// A bordered card (design §4.4): 10 pt corners, flat, a 1 pt outline (2 pt in the primary colour at Increase Contrast).
private struct Card: ViewModifier {
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        content.padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10).fill(Style.surface))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(contrast == .increased ? Color.primary : Style.outline,
                                                                     lineWidth: contrast == .increased ? 2 : 1))
    }
}

/// The first-run set-up (design §3.4): six steps inside the Room window while `settings.onboarded` is false.
/// `step` and `silentFor` start a snapshot at a step, and say how long a speaker has been silent.
struct Onboarding: View {
    @Bindable var model: AppModel
    @State private var step: SetUp.Step
    @State private var forward = true
    @State private var asking = false
    @State private var window: NSWindow?
    @Environment(\.undoManager) private var undoManager
    private let silentFor: [String: Double]
    @AccessibilityFocusState private var titleFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let size = CGSize(width: 760, height: 620)
    static let roomSize = CGSize(width: 1120, height: 720)

    init(model: AppModel, step: SetUp.Step = .welcome, silentFor: [String: Double] = [:]) {
        self.model = model
        _step = State(initialValue: step)
        self.silentFor = silentFor
    }

    private var scale: Double { model.settings.textScale }
    private var ticked: Int { model.settings.speakers.values.filter(\.enabled).count }
    private var lineUpStep: LineUp.Step { LineUp.step(calibrating: model.calibrating, checkingSync: model.checkingSync, outcome: model.lineUpOutcome) }
    private var canStartLineUp: Bool {
        LineUp.canStart(running: model.settings.running, playing: model.playing, refusal: AppModel.calibrationRefusal(fileActive: model.player != nil)) && !model.calibrating
    }
    /// Nothing may leave the line-up step while its sounds play.
    private var busy: Bool { step == .lineUp && !LineUp.canDismiss(calibrating: model.calibrating, checkingSync: model.checkingSync) }

    var body: some View {
        VStack(spacing: 0) {
            dots
            ZStack(alignment: .top) {
                ScrollView { page.frame(maxWidth: .infinity) }   // a long step (many rows, large text) scrolls instead of being cut off
                    .scrollBounceBehavior(.basedOnSize)
                    .id(step).transition(reduceMotion ? .opacity : .push(from: forward ? .trailing : .leading))
            }
            .frame(maxHeight: .infinity, alignment: .top).clipped()
            footer
        }
        .padding(24)
        .frame(minWidth: Self.size.width, minHeight: Self.size.height)
        .textStyle(.body)
        .environment(\.textScale, scale)
        .controlSize(scale >= 1.4 ? .large : .regular)
        .navigationTitle("Set Up OpenSurround")
        .background(WindowAccess { window = $0 })
        .background {   // ⌘Z undoes a marker move, which only step 3 has
            if step == .place {
                Group {
                    Button("") { undoManager?.undo() }.keyboardShortcut("z")
                    Button("") { undoManager?.redo() }.keyboardShortcut("z", modifiers: [.command, .shift])
                }
                .frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
            }
        }
        .onAppear { window?.setContentSize(Self.size) }   // the Room opens at 1120 × 720; set-up is smaller
        .onChange(of: window) { _, w in w?.setContentSize(Self.size) }
        .onChange(of: step) { _, _ in titleFocused = true }
    }

    // MARK: pieces

    private var dots: some View {
        HStack(spacing: 8) {
            ForEach(SetUp.Step.allCases, id: \.self) { s in
                Circle().fill(s.rawValue <= step.rawValue ? Color.accentColor : Style.outline).frame(width: 8, height: 8)
            }
            Text(SetUp.stepSpoken(step)).textStyle(.callout).foregroundStyle(Style.helper).padding(.leading, 8)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(SetUp.stepSpoken(step))
    }

    private var page: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                Image(systemName: step.symbol).font(.system(size: 40))
                    .symbolRenderingMode(step == .done ? .hierarchical : .monochrome)
                    .foregroundStyle(step == .done ? Color.accentColor : Color.primary)
                    .frame(height: 48, alignment: .leading)   // the glyphs differ in height; the title must not move between steps
                    .accessibilityHidden(true)
                Text(step.title).textStyle(.title).accessibilityAddTraits(.isHeader).accessibilityFocused($titleFocused)
                Text(step == .done ? SetUp.doneBody(speakers: ticked, linedUp: linedUp, lateMs: model.totalDelayMs) : step.body)
                    .frame(maxWidth: 520, alignment: .leading).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 16)
            content
        }
        .frame(width: 600, alignment: .topLeading)
    }

    private var linedUp: Bool {
        let on = model.settings.speakers.values.filter(\.enabled)
        return !on.isEmpty && on.allSatisfy { $0.measuredLatencyMs != nil }
    }

    @ViewBuilder private var content: some View {
        switch step {
        case .welcome: welcome
        case .speakers: SpeakersStep(model: model)
        case .place: PlaceStep(model: model)
        case .listen: ListenStep(model: model, silentFor: silentFor)
        case .lineUp: lineUp
        case .done:
            VStack(alignment: .leading, spacing: 12) {
                Tip("hifispeaker.2", "Open OpenSurround any time from the menu bar.")
                Tip("film", "Pick Film, Music, Game or Night for one-click settings.")
            }
        }
    }

    private var welcome: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Image(systemName: "waveform").font(.system(size: 20 * scale)).accessibilityHidden(true)
                Text("First, OpenSurround needs permission to hear what your Mac plays. macOS will ask you. The sound never leaves this Mac.")
                    .fixedSize(horizontal: false, vertical: true)
            }
            .modifier(Card())
            Text("If you click Don’t Allow, you can change it later in System Settings.").textStyle(.callout).foregroundStyle(Style.helper)
        }
    }

    private var lineUp: some View {
        VStack(alignment: .leading, spacing: 16) {
            LineUpPanel(model: model, embedded: true)
            if lineUpStep == .prepare {
                Text(SetUp.silentTimingHelp).textStyle(.callout).foregroundStyle(Style.helper)
            }
        }
        .onDisappear { model.lineUpSheetClosed() }   // the window closed here: do not start a line-up still waiting on the microphone question
    }

    // MARK: footer

    private var footer: some View {
        let primaryEnabled: Bool = switch step {
        case .speakers, .place: SetUp.canContinue(step, ticked: ticked)
        case .welcome: !asking
        case .lineUp:
            switch lineUpStep {
            case .running, .results: true
            case .failed(let f): f.copy.button == .openMicSettings || canStartLineUp
            default: canStartLineUp
            }
        default: true
        }
        return HStack(spacing: 8) {
            if step != .welcome {
                Button("Back") { go(step.previous, forward: false) }.keyboardShortcut(.cancelAction).disabled(busy)
                    .accessibilityHint("Goes to the step before.")
            }
            Spacer()
            if let secondary = step.secondary {
                Button(secondary) { if step == .welcome { finish() } else { go(step.next, forward: true) } }
                    .buttonStyle(.borderless).frame(minHeight: 24).disabled(busy)
                    .help(step == .lineUp ? SetUp.silentTimingHelp : "")
                    .accessibilityHint(step == .lineUp ? SetUp.silentTimingHelp : "Leaves set-up. You can run it again from the menu bar.")
            }
            Button(SetUp.primary(step, lineUp: lineUpStep)) { primary() }
                .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(!primaryEnabled)
                .help(SetUp.holdBackHelp(step, ticked: ticked) ?? "")
                .accessibilityHint(SetUp.holdBackHelp(step, ticked: ticked) ?? "")
        }
        .controlSize(scale >= 1.4 ? .extraLarge : .large)   // 28 pt tall: above the 24 pt minimum
        .frame(width: 600).frame(maxWidth: .infinity)
        .padding(.top, 16)   // clear of the last line above, which scrolls under it
    }

    private func primary() {
        switch step {
        case .welcome:
            asking = true
            Task {
                await model.askForCapture()
                asking = false
                go(.speakers, forward: true)
            }
        case .done: finish()
        case .lineUp:
            switch lineUpStep {
            case .running: model.stopLineUp()
            case .results: go(.done, forward: true)
            case .failed(let f) where f.copy.button == .openMicSettings: model.openMicrophoneSettings()
            default: model.calibrate()
            }
        default: go(step.next, forward: true)
        }
    }

    private func go(_ to: SetUp.Step?, forward isForward: Bool) {
        guard let to else { return }
        if step == .lineUp { model.lineUpSheetClosed() }   // also cancels a start still waiting for the microphone answer
        forward = isForward
        withAnimation(reduceMotion ? .easeInOut(duration: 0.2) : .easeInOut(duration: 0.3)) { step = to }
    }

    /// Set-up is over, finished or skipped: the window goes back to the Room's size and the Room replaces this view.
    private func finish() {
        if step == .lineUp { model.lineUpSheetClosed() }
        window?.setContentSize(Self.roomSize)
        model.settings.onboarded = true
    }
}

// MARK: step 2

/// One row per output device: tick, glyph, name, how it connects (design §3.4 step 2).
private struct SpeakersStep: View {
    @Bindable var model: AppModel
    @State private var offered = false

    private var devices: [AudioDevice] { model.devices.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending } }

    private func list(ticked: Int) -> some View {
        List {
            ForEach(devices) { d in
                let on = model.settings.speakers[d.uid]?.enabled == true
                let canTick = SidebarRows.canTick(isOn: on, ticked: ticked)
                HStack(spacing: 8 * model.settings.textScale) {
                    Toggle("Use \(d.name)", isOn: Binding(get: { on }, set: { model.setUsed(d.uid, $0) }))
                        .toggleStyle(.checkbox).labelsHidden().disabled(!canTick)
                        .help(canTick ? "" : "OpenSurround can play on up to 8 speakers. Untick one to add another.")
                        .accessibilityLabel("Use \(d.name)")
                        .accessibilityValue(on ? "on" : "off")
                    DeviceGlyph(transport: d.transport, column: 24)
                    Text(d.name).textStyle(.body).lineLimit(1).truncationMode(.tail).help(d.name).accessibilityHidden(true)   // the checkbox says it
                    Spacer(minLength: 8)
                    Text(InspectorText.connection(transport: d.transport, connected: true)).textStyle(.callout).foregroundStyle(Style.helper)
                }
                .frame(minHeight: 36 * model.settings.textScale)
                .listRowInsets(EdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 8))
                .accessibilityElement(children: .contain)
            }
        }
        .listStyle(.bordered)
        .environment(\.defaultMinListRowHeight, 36 * model.settings.textScale)
        .frame(height: SetUp.listHeight(devices: devices.count, textScale: model.settings.textScale))
    }

    var body: some View {
        let ticked = model.settings.speakers.values.filter(\.enabled).count
        VStack(alignment: .leading, spacing: 12) {
            if devices.isEmpty {
                Text(SetUp.noSpeakers).foregroundStyle(Style.helper).frame(maxWidth: .infinity, minHeight: 36 * model.settings.textScale)
            } else {
                list(ticked: ticked)
            }
            HStack(spacing: 8) {
                Image(systemName: "info.circle").accessibilityHidden(true)
                Text("Not listed? Connect it in Control Centre › Bluetooth and it appears here.").textStyle(.callout).foregroundStyle(Style.helper)
            }
        }
        .onAppear {
            guard !offered, !isUnitTestHost else { return }
            offered = true
            if let uid = SetUp.defaultTick(devices: model.devices, defaultID: defaultOutputDevice(), ticked: ticked) { model.setUsed(uid, true) }
        }
    }
}

// MARK: step 3

/// The room plan, and the room's size in two fields (design §3.4 step 3).
private struct PlaceStep: View {
    @Bindable var model: AppModel
    @State private var selection: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            RoomPlanView(model: model, selection: $selection, compact: true).frame(width: 600, height: SetUp.planHeight(textScale: model.settings.textScale))
            HStack(spacing: 8) {
                Text("Room size")
                RoomSizeField(model: model, name: "Width", key: \.roomWidth)
                Text("m wide  ×")
                RoomSizeField(model: model, name: "Depth", key: \.roomDepth)
                Text("m deep")
            }
            .frame(minHeight: 24)
            if let help = SetUp.holdBackHelp(.place, ticked: model.settings.speakers.values.filter(\.enabled).count) {
                Text(help).textStyle(.callout).foregroundStyle(Style.helper)
            }
        }
    }
}

// MARK: step 4

/// The meters, and what they say (design §3.4 step 4). Switches Surround on while it shows.
private struct ListenStep: View {
    @Bindable var model: AppModel
    @State private var since: [String: Date] = [:]
    @State private var quiet: [String: Double]

    init(model: AppModel, silentFor: [String: Double]) {
        self.model = model
        _quiet = State(initialValue: silentFor)
    }

    private var rows: [SidebarRows.Row] { SidebarRows.split(speakers: model.settings.speakers, devices: model.devices).inRoom }

    var body: some View {
        let uids = rows.map(\.uid)
        let status = SetUp.listen(heard: SetUp.heard(model), captureHint: model.showsCaptureHint, uids: uids, levels: model.levels, quiet: quiet)
        VStack(alignment: .leading, spacing: 12) {
            VStack(spacing: 0) { ForEach(rows) { row($0) } }
            switch status {
            case .waiting:
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Waiting for sound…") }
            case .coming:
                HStack(spacing: 8) { Image(systemName: "checkmark").accessibilityHidden(true); Text("Sound is coming through.") }
            case .silent(let uid):
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor).accessibilityHidden(true)
                    Text(SetUp.silentText(model.speakerName(uid))).fixedSize(horizontal: false, vertical: true)
                }
            case .blocked:
                blocked
            }
        }
        .onAppear {
            model.watchLevels(true)
            if !model.settings.running { model.settings.running = true }
        }
        .onDisappear { model.watchLevels(false) }
        .onChange(of: model.hasHeardSound) { _, heard in if heard { AppModel.announce("Sound is coming through") } }
        .task {
            guard !isUnitTestHost else { return }   // snapshots keep the silence they were given
            while !Task.isCancelled {
                let now = Date()
                since = SetUp.quietSince(since, levels: model.levels, uids: uids, now: now)
                quiet = SetUp.quietSeconds(since, now: now)
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func row(_ r: SidebarRows.Row) -> some View {
        let level = model.levels[r.uid] ?? 0
        let word = SetUp.word(level: level)
        return HStack(spacing: 8 * model.settings.textScale) {
            DeviceGlyph(transport: r.transport, connected: r.connected, column: 24)
            Text(r.name).lineLimit(1).truncationMode(.tail).help(r.name)
            Spacer(minLength: 8)
            LevelMeter(level: level, kind: .bar(width: 160, height: 8))
            Text(word).textStyle(.callout).foregroundStyle(Style.helper).frame(width: 56, alignment: .trailing)
        }
        .frame(minHeight: 32)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(r.name)
        .accessibilityValue(word.lowercased())
    }

    /// The card that replaces the status line when nothing reaches Surround.
    private var blocked: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.octagon.fill").symbolRenderingMode(.multicolor).font(.system(size: 16 * model.settings.textScale)).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(SetUp.capture.title).textStyle(.headline)
                Text(SetUp.capture.body).textStyle(.callout).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    Button { model.openCaptureSettings() } label: { Text("Open System Settings").hitTarget() }
                    Button { model.settings.running = false; model.settings.running = true } label: { Text("Try Again").hitTarget() }
                }
                .buttonStyle(.bordered).controlSize(.buttons(textScale: model.settings.textScale)).padding(.top, 4)
            }
        }
        .modifier(Card())
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Problem: \(SetUp.capture.title)")
    }
}

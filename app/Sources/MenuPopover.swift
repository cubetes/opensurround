import AppKit
import SwiftUI

/// Calls `onChange` with true when the hosting window becomes visible and false when it is hidden or the view goes away.
/// A `MenuBarExtra` window is only hidden when it closes, so `onAppear`/`onDisappear` alone would leave the meters polling.
struct WindowVisibility: NSViewRepresentable {
    var onChange: (Bool) -> Void

    func makeNSView(context: Context) -> Watcher { Watcher(onChange) }
    func updateNSView(_ view: Watcher, context: Context) { view.onChange = onChange }

    final class Watcher: NSView {
        var onChange: (Bool) -> Void
        nonisolated(unsafe) private var token: NSObjectProtocol?   // nonisolated(unsafe): read once more by deinit, after the last main-thread use
        private var visible = false   // so every true is followed by one false

        init(_ onChange: @escaping (Bool) -> Void) {
            self.onChange = onChange
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { nil }
        deinit { token.map(NotificationCenter.default.removeObserver) }   // a view freed while still in its window must not leave its observer behind

        override func viewDidMoveToWindow() {
            token.map(NotificationCenter.default.removeObserver)
            token = window.map { window in
                NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.report() }
                }
            }
            report()
        }

        private func report() {
            let now = window?.occlusionState.contains(.visible) ?? false
            guard now != visible else { return }
            visible = now
            onChange(now)
        }
    }
}

/// The menu bar popover (design §3.2, §3.7): the ten-second controls, and what plays where.
struct MenuPopover: View {
    @Bindable var model: AppModel
    @Environment(\.openWindow) private var openWindow
    @Environment(RoomRouter.self) private var router: RoomRouter?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var sourcesOpen: Bool
    @State private var copied = false
    // measured heights, for `scrollCap`
    @State private var total: CGFloat = 0
    @State private var listNatural: CGFloat = 0
    @State private var listShown: CGFloat = 0

    /// The popover grows with its content up to the screen's visible height minus 40 pt (design §3.2, ruled 2026-12-12). Taller than
    /// that, the speaker list scrolls at the height left over: whole rows only, never fewer than 3. nil means no scroll.
    static func scrollCap(total: CGFloat, listNatural: CGFloat, listShown: CGFloat, rows: Int, limit: CGFloat) -> CGFloat? {
        let rest = total - listShown
        guard rest + listNatural > limit, rows > 0 else { return nil }
        let row = listNatural / CGFloat(rows)
        return max(((limit - rest) / row).rounded(.down), min(3, CGFloat(rows))) * row
    }

    @State private var window: NSWindow?   // its own screen sets the height cap
    private let screenHeight: CGFloat?   // snapshots only: a fixed screen, so the pictures are the same on every Mac

    init(model: AppModel, sourcesOpen: Bool = false, screenHeight: CGFloat? = nil) {
        self.model = model
        self.screenHeight = screenHeight
        _sourcesOpen = State(initialValue: sourcesOpen)
    }

    var body: some View {
        let problem = model.problems.first(where: \.inPopover)
        VStack(alignment: .leading, spacing: 0) {
            header
            if let problem {
                divider
                banner(problem)
                    .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
            }
            divider
            scenes
            divider
            speakers
            divider
            if let file = model.player { nowPlaying(file) } else { source }
            if model.settings.running, let total = model.totalDelayMs {
                delay(total).padding(.top, 8)
            }
            divider
            footer
        }
        .animation(.easeOut(duration: reduceMotion ? 0.2 : 0.25), value: problem?.id)
        .padding(16)
        .frame(width: 340)
        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { total = $0 }
        .textStyle(.body)
        .environment(\.textScale, model.settings.textScale)
        .background {
            WindowAccess { window = $0 }
            SceneShortcuts(model: model)
            Button("") { NSApp.terminate(nil) }.keyboardShortcut("q").frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)   // ⌘Q with the More menu closed
            WindowVisibility { model.watchLevels($0) }   // meters poll only while the popover is open
        }
    }

    private var divider: some View { Divider().padding(.vertical, 12) }

    /// Opens the Room window, with a speaker selected or the line-up sheet asked for.
    private func openRoom(_ request: RoomRouter.Request? = nil) {
        router?.request = request
        NSApp.activate()
        openWindow(id: "room")
    }

    // MARK: A, B: title, status, problem

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Surround").textStyle(.title3)
                Spacer()
                Toggle("Surround", isOn: $model.settings.running).toggleStyle(.switch).labelsHidden()
                    .accessibilityLabel("Surround")
                    .accessibilityValue(model.settings.running ? "on" : "off")
                    .accessibilityHint("Plays your Mac’s sound on your chosen speakers.")
            }
            .frame(minHeight: 28)
            Text(model.statusLine).textStyle(.callout).foregroundStyle(Style.helper)
                .lineLimit(1).truncationMode(.tail).help(model.statusLine)
        }
    }

    private func banner(_ p: Problem) -> some View {
        ProblemBanner(severity: p.severity, copy: model.copy(of: p, popover: true), compact: true, onButton: { button in
            switch button {
            case .tryAgain: model.tryAgain()
            case .wiredOnly: model.settings.wiredOnly = true
            case .openCaptureSettings: model.openCaptureSettings()
            case .openMicSettings: model.openMicrophoneSettings()
            case .dismiss: model.dismiss(p)
            case .openRoom: openRoom()
            case .lineUp, .lineUpAgain: openRoom(.lineUp)
            }
        }, onClose: p.severity == .info ? { model.dismiss(p) } : nil)
    }

    // MARK: C, D: scene and volume

    private var scenes: some View {
        let scale = model.settings.textScale
        return VStack(alignment: .leading, spacing: 8) {
            ScenePicker(model: model)
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Image(systemName: model.settings.scene.symbol).font(.system(size: 12 * scale)).accessibilityHidden(true)
                Text(model.settings.scene.helper)
            }
            .textStyle(.callout).foregroundStyle(Style.helper)
            .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Image(systemName: "speaker.fill").font(.system(size: 12 * scale)).accessibilityHidden(true)
                Slider(value: $model.settings.master, in: 0...1)
                    .accessibilityLabel("Volume for all speakers")
                    .accessibilityValue("\(Int((model.settings.master * 100).rounded())) percent")
                Image(systemName: "speaker.wave.3.fill").font(.system(size: 12 * scale)).accessibilityHidden(true)
            }
            .foregroundStyle(Style.helper)
            .padding(.top, 4)
            .disabled(!model.settings.running)
        }
    }

    // MARK: E: what plays where

    private struct Row: Identifiable {
        let uid: String
        let name: String
        let transport: UInt32
        let connected: Bool
        let state: Problems.SpeakerState
        let silent: Bool
        let playing: Bool
        let showsMeter: Bool
        var id: String { uid }
    }

    private var rows: [Row] {
        let s = model.settings
        return SidebarRows.split(speakers: s.speakers, devices: model.devices).inRoom.map { r in   // the sidebar's own list, in its order
            Row(uid: r.uid, name: r.name, transport: r.transport, connected: r.connected, state: model.speakerState(r.uid),
                silent: !model.sounding.contains(r.uid), playing: model.playing.contains(r.uid),
                showsMeter: s.running && r.connected && !model.pausedByScene.contains(r.uid))
        }
    }

    private var speakers: some View {
        let rows = rows
        return VStack(alignment: .leading, spacing: 0) {
            Text(model.settings.running && !rows.isEmpty ? "Playing on" : "Speakers").textStyle(.sectionHeader).foregroundStyle(Style.helper)
                .padding(.bottom, 4)
                .accessibilityAddTraits(.isHeader)
            let list = rowList(rows).onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { listNatural = $0 }
            let limit = (screenHeight ?? window?.screen?.visibleFrame.height ?? NSScreen.main?.visibleFrame.height ?? 800) - 40
            if let cap = Self.scrollCap(total: total, listNatural: listNatural, listShown: listShown, rows: max(rows.count, 1), limit: limit) {
                ScrollView { list }.frame(height: cap).onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { listShown = $0 }
            } else {
                list.onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { listShown = $0 }
            }
        }
    }

    private func rowList(_ rows: [Row]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if rows.isEmpty {
                Text("No speakers chosen yet.").textStyle(.callout).foregroundStyle(Style.helper).frame(minHeight: 28, alignment: .leading)
            }
            ForEach(rows) { r in
                Button { openRoom(.speaker(r.uid)) } label: {
                    HStack(spacing: 8 * model.settings.textScale) {
                        DeviceGlyph(transport: r.transport, connected: r.connected, column: 26)
                        Text(r.name).lineLimit(model.settings.textScale >= 1.4 ? 2 : 1).truncationMode(.tail).help(r.name)   // Largest wraps rather than cuts (§8 item 32)
                        Spacer(minLength: 8)
                        if r.showsMeter { LiveMeter(model: model, uid: r.uid, kind: .bar(width: 44, height: 6)) }
                        StatusLabel(state: r.state).frame(width: 20).help(r.state.words)
                    }
                    .frame(minHeight: 28)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(r.name)
                .accessibilityValue(Problems.rowValue(r.state, playing: r.playing, silent: r.silent))
                .accessibilityHint("Opens its details in the Room window.")
            }
        }
    }

    // MARK: F: where sound comes from (design §3.7)

    private var chosenNames: [String] {
        model.settings.captureApps.map { id in model.appChoices.first { $0.bundleID == id }?.name ?? id }
    }

    private var source: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) { sourcesOpen.toggle() }
            } label: {
                HStack(spacing: 8) {
                    Text("Sound from")
                    Spacer()
                    Text(Problems.sourceText(chosenNames)).foregroundStyle(Style.helper).lineLimit(1)
                    Image(systemName: "chevron.right").font(.system(size: 11 * model.settings.textScale, weight: .semibold)).foregroundStyle(Style.helper)
                        .rotationEffect(.degrees(sourcesOpen ? 90 : 0))
                }
                .frame(minHeight: 28)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Sound from")
            .accessibilityValue(Problems.sourceText(chosenNames) + (sourcesOpen ? ", expanded" : ", collapsed"))
            .accessibilityHint("Choose which apps play through your speakers.")
            if sourcesOpen { chooser.transition(.opacity) }
        }
    }

    private func chosen(_ id: String) -> Binding<Bool> {
        Binding(get: { model.settings.captureApps.contains(id) },
                set: { on in
                    let apps = model.settings.captureApps
                    model.settings.captureApps = on ? Settings.cleanedApps(apps + [id]) : apps.filter { $0 != id }
                })
    }

    private var chooser: some View {
        let apps = model.appChoices
        return VStack(alignment: .leading, spacing: 0) {
            Button { model.settings.captureApps = [] } label: {
                HStack(spacing: 8) {
                    Image(systemName: model.settings.captureApps.isEmpty ? "largecircle.fill.circle" : "circle")   // a radio: the way back to everything
                        .frame(width: 16).accessibilityHidden(true)
                    Image(systemName: "laptopcomputer").frame(width: 16, height: 16).accessibilityHidden(true)
                    Text("Everything on this Mac")
                    Spacer()
                }
                .frame(minHeight: 28)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Everything on this Mac")
            .accessibilityValue(model.settings.captureApps.isEmpty ? "selected" : "")
            Text("Only these apps").textStyle(.sectionHeader).foregroundStyle(Style.helper)
                .padding(.top, 8).padding(.bottom, 4)
                .accessibilityAddTraits(.isHeader)
            if apps.isEmpty {
                Text("No other apps are playing sound right now.").textStyle(.callout).foregroundStyle(Style.helper)
                    .frame(minHeight: 28, alignment: .leading)
            }
            ForEach(apps) { app in
                Toggle(isOn: chosen(app.bundleID)) {
                    HStack(spacing: 8) {
                        Group {
                            if let icon = app.icon { Image(nsImage: icon).resizable() } else { Image(systemName: "app.dashed") }
                        }
                        .frame(width: 16, height: 16)
                        Text(app.isRunning ? app.name : "\(app.name) (not open)").lineLimit(1)
                    }
                }
                .toggleStyle(.checkbox)
                .frame(minHeight: 28)
                .opacity(app.isRunning ? 1 : 0.6)
                .accessibilityLabel(app.name)
                .accessibilityValue(model.settings.captureApps.contains(app.bundleID) ? "chosen" : "not chosen")
            }
            Text("Apps you don’t choose play through your Mac’s normal speakers.").textStyle(.callout).foregroundStyle(Style.helper)
                .fixedSize(horizontal: false, vertical: true).padding(.top, 4)
        }
    }

    // MARK: file playing (design §3.2.4)

    private func nowPlaying(_ p: AppModel.PlayerState) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: "play.fill").font(.system(size: 12 * model.settings.textScale)).foregroundStyle(Style.helper).accessibilityHidden(true)
                Text(p.fileName).lineLimit(1).truncationMode(.middle).help(p.fileName)
                ChannelBadge(channels: p.channels)
                Spacer(minLength: 0)
                Button { model.playPause() } label: {
                    Image(systemName: p.isPlaying ? "pause.fill" : "play.fill").frame(width: 24, height: 24).contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .disabled(p.isStarting)   // as in the Player window
                .accessibilityLabel(PlayerView.playLabel(starting: p.isStarting, playing: p.isPlaying, ended: false))
                Button { model.stopFile() } label: {
                    Image(systemName: "stop.fill").frame(width: 24, height: 24).contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Stop")
            }
            .frame(minHeight: 28)
            Text("Other sounds play through your Mac’s normal speakers until the file stops.")
                .textStyle(.callout).foregroundStyle(Style.helper).fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: G: how late the sound is

    private func delay(_ total: Double) -> some View {
        let ms = Int(total.rounded())
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Sound is \(ms) ms late").monospacedDigit()
                    .accessibilityLabel("Sound is \(ms) milliseconds late")
                Spacer()
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString("\(ms)", forType: .string)
                    AccessibilityNotification.Announcement("Copied \(ms) milliseconds").post()
                    withAnimation(reduceMotion ? nil : .default) { copied = true }
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        withAnimation(reduceMotion ? nil : .default) { copied = false }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")   // a glyph, so it reads as a button
                        Text(copied ? "Copied" : "Copy")
                    }
                    .frame(minHeight: 24)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Copy delay")
                .accessibilityHint("Copies \(ms) for your video player’s audio delay setting.")
            }
            Text("Type \(ms) into your video player’s audio delay setting to keep lips in sync.")
                .textStyle(.callout).foregroundStyle(Style.helper).fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: H: footer

    private var footer: some View {
        HStack(spacing: 8) {
            Button { if model.openFile() { openWindow(id: "player") } } label: { Text("Play File…").textStyle(.body).hitTarget() }
                .keyboardShortcut("o")
                .accessibilityLabel("Play a file").accessibilityInputLabels(["Play File", "Play a file"])
                .accessibilityHint("Opens a film or music file in OpenSurround’s player.")
            Button { openRoom() } label: { Text("Open Room…").textStyle(.body).hitTarget() }
                .keyboardShortcut("r")
                .accessibilityLabel("Open Room window")
            Spacer()
            Menu {
                Menu("Text Size") {
                    Picker("Text Size", selection: $model.settings.textScale) {
                        Text("Standard").tag(1.0)
                        Text("Large").tag(1.2)
                        Text("Largest").tag(1.4)
                    }
                    .pickerStyle(.inline)
                }
                Button("Set Up Again…") {
                    model.settings.onboarded = false
                    openRoom()
                }
                Divider()
                Button("Quit OpenSurround") { NSApp.terminate(nil) }   // ⌘Q lives on the hidden button in the popover's background
            } label: {
                Image(systemName: "ellipsis.circle").frame(minWidth: 24, minHeight: 24)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .accessibilityLabel("More")
            .accessibilityHint("Text size, set-up and quit.")
        }
        .buttonStyle(.bordered).controlSize(.buttons(textScale: model.settings.textScale))
    }
}

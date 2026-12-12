import SwiftUI

/// The rules behind the line-up sheet (design §3.5). Pure, so they can be tested.
enum LineUp {
    /// Which page the sheet shows. A sync check keeps the results page, with its own block in place of the outcome line.
    enum Step: Equatable { case prepare, running, results, stopped, failed(CalibrationFailure) }

    static func step(calibrating: Bool, checkingSync: Bool, outcome: LineUpOutcome?) -> Step {
        if calibrating { return checkingSync ? .results : .running }
        switch outcome {
        case nil: return .prepare
        case .finished?: return .results
        case .stopped?: return .stopped
        case .failed(let failure)?: return .failed(failure)
        }
    }

    /// One speaker's row while the run goes on.
    enum RowState: Equatable, CaseIterable {
        case waiting, playing, played, measuring

        var words: String {
            switch self {
            case .waiting: "Waiting"
            case .playing: "Playing…"
            case .played: "Played"
            case .measuring: "Measuring…"
            }
        }

        var symbol: String {
            switch self {
            case .waiting: "circle"
            case .playing: "speaker.wave.3.fill"
            case .played: "checkmark"
            case .measuring: "waveform"
            }
        }
    }

    /// Speaker `k` of the run order. The sweeps play one after another, then each is measured from the one recording.
    static func rowState(_ k: Int, phase: CalibrationPhase?) -> RowState {
        switch phase {
        case nil, .preparing?: .waiting
        case .playing(let p)?: k < p ? .played : k == p ? .playing : .waiting
        case .measuring(let m)?: k == m ? .measuring : .played
        }
    }

    /// 0...1: playing covers 0...0.8 by speaker, measuring 0.8...1 (design §3.5.2).
    static func progress(_ phase: CalibrationPhase?, count n: Int) -> Double {
        guard n > 0 else { return 0 }
        switch phase {
        case nil, .preparing?: return 0
        case .playing(let k)?: return 0.8 * (Double(k) + 0.5) / Double(n)
        case .measuring(let k)?: return 0.8 + 0.2 * (Double(k) + 0.5) / Double(n)
        }
    }

    /// VoiceOver's value of the progress bar.
    static func progressSpoken(_ phase: CalibrationPhase?, count n: Int) -> String {
        switch phase {
        case nil, .preparing?: "0 of \(n) speakers"
        case .playing(let k)?, .measuring(let k)?: "\(min(k + 1, n)) of \(n) speakers"
        }
    }

    /// 1 s lead-in, then 2 s of sound and about 1 s of measuring for each speaker.
    static func seconds(speakers n: Int) -> Int { 1 + 3 * n }

    static func resultsTitle(heard: Int, total: Int) -> String { heard == total ? "Speakers lined up" : "Lined up \(heard) of \(total) speakers" }

    /// What the results say of a speaker that was not heard. It keeps a delay measured before, else the one the device reports.
    static func notHeardText(hadTiming: Bool) -> String {
        "Couldn’t hear it. Turn it up or move the microphone closer. "
            + (hadTiming ? "It keeps its old timing." : "It uses the Mac’s guess for timing.")
    }

    static func soundIsLate(ms: Double) -> String { "Sound is now \(Int(ms.rounded())) ms late." }

    /// Check Sync needs every playing speaker measured, and heard in this run.
    static func canCheckSync(running: Bool, playing: Set<String>, settings: Settings, notHeard: Set<String>) -> Bool {
        running && !playing.isEmpty && playing.allSatisfy { settings.speakers[$0]?.measuredLatencyMs != nil && !notHeard.contains($0) }
    }

    /// Start needs Surround on with a speaker playing, and no file in the way.
    static func canStart(running: Bool, playing: Set<String>, refusal: String?) -> Bool { running && !playing.isEmpty && refusal == nil }

    /// The sheet may close (Done, Esc) only while no line-up or sync check is making sound.
    static func canDismiss(calibrating: Bool, checkingSync: Bool) -> Bool { !calibrating && !checkingSync }

    /// Spoken when the line-up ends (design §5.6).
    static func finishAnnouncement(heard: Int, total: Int) -> String { "\(resultsTitle(heard: heard, total: total)), \(heard) of \(total) speakers" }

    static func syncAnnouncement(_ c: SyncCheck) -> String {
        c.passed ? "In sync" : c.unheard.isEmpty ? "Not quite in sync" : "Couldn’t hear every speaker during the check"
    }
}

/// The line-up sheet (design §3.5): prepare, running, results with the sync check, and the error pages.
/// `embedded` hides the title and the footer; the first-run guide brings its own.
struct LineUpPanel: View {
    @Bindable var model: AppModel
    var embedded = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AccessibilityFocusState private var titleFocused: Bool

    private var step: LineUp.Step { LineUp.step(calibrating: model.calibrating, checkingSync: model.checkingSync, outcome: model.lineUpOutcome) }
    private var refusal: String? { AppModel.calibrationRefusal(fileActive: model.player != nil) }
    private var canStart: Bool { LineUp.canStart(running: model.settings.running, playing: model.playing, refusal: refusal) && !model.calibrating }
    private var heard: [String] { model.calibrationOrder.filter { !model.notHeard.contains($0) } }
    private var scale: Double { model.settings.textScale }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            content
            if !embedded { footer }
        }
        .padding(embedded ? 0 : 24)
        .frame(width: embedded ? nil : 520)
        .textStyle(.body)
        .environment(\.textScale, scale)
        .controlSize(scale >= 1.4 ? .large : .regular)
        .interactiveDismissDisabled(!LineUp.canDismiss(calibrating: model.calibrating, checkingSync: model.checkingSync))
        .onChange(of: step) { _, now in
            titleFocused = true
            switch now {
            case .results: post(LineUp.finishAnnouncement(heard: heard.count, total: model.calibrationOrder.count))
            case .stopped: post("Lining up stopped")
            case .failed(let failure): post(failure.copy.title)
            default: break
            }
        }
        .onChange(of: model.calibrationPhase) { _, phase in
            if case .playing(let k)? = phase, model.calibrationOrder.indices.contains(k) { post("Playing \(model.speakerName(model.calibrationOrder[k]))") }
        }
        .onChange(of: model.syncCheck) { _, check in if let check { post(LineUp.syncAnnouncement(check)) } }
    }

    private func post(_ text: String) { AccessibilityNotification.Announcement(text).post() }

    // MARK: pages

    @ViewBuilder private var content: some View {
        switch step {
        case .prepare: prepare
        case .running: running
        case .results: results
        case .stopped:
            title("Line Up Speakers")
            Text("Lining up stopped. Nothing was changed.").fixedSize(horizontal: false, vertical: true)
        case .failed(let failure): failed(failure)
        }
    }

    private func title(_ text: String) -> some View {
        Group {
            if !embedded {
                Text(text).textStyle(.title2).accessibilityAddTraits(.isHeader).accessibilityFocused($titleFocused)
            }
        }
    }

    private func tip(_ symbol: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol).foregroundStyle(Style.helper).frame(width: 20).accessibilityHidden(true)
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var micPicker: some View {
        Picker("Microphone", selection: Binding(get: { model.microphone?.uid }, set: { model.settings.micUID = $0 })) {
            ForEach(model.inputs) { Text($0.name).tag(Optional($0.uid)) }
        }
        .accessibilityLabel("Microphone for lining up")
        .accessibilityValue(model.microphone?.name ?? "none")
    }

    private var prepare: some View {
        VStack(alignment: .leading, spacing: 16) {
            title("Line Up Speakers")
            if !embedded {   // the set-up step's own text says this
                Text("Surround plays a short sound from each speaker, one at a time, and listens with a microphone. Then it sets each speaker’s delay, loudness and tone.")
                    .fixedSize(horizontal: false, vertical: true)
            }
            micPicker
            tip("iphone", "For the best result, put your iPhone where you sit and choose it here.")
            tip("ear", "Keep the room quiet. It takes about \(LineUp.seconds(speakers: model.playing.count)) seconds. Music pauses while it runs.")
            if let refusal { Text(refusal).textStyle(.callout).fixedSize(horizontal: false, vertical: true) }
        }
    }

    private var running: some View {
        let order = model.calibrationOrder
        return VStack(alignment: .leading, spacing: 16) {
            title("Lining up…")
            ProgressView(value: LineUp.progress(model.calibrationPhase, count: order.count))
                .accessibilityLabel("Lining up")
                .accessibilityValue(LineUp.progressSpoken(model.calibrationPhase, count: order.count))
            VStack(spacing: 0) {
                ForEach(Array(order.enumerated()), id: \.element) { k, uid in
                    let state = LineUp.rowState(k, phase: model.calibrationPhase)
                    runningRow(model.speakerName(uid), state)
                }
            }
        }
    }

    private func runningRow(_ name: String, _ state: LineUp.RowState) -> some View {
        HStack(spacing: 8) {
            Group {
                switch state {
                case .measuring: ProgressView().controlSize(.small)
                case .playing:
                    Image(systemName: state.symbol).foregroundStyle(Color.accentColor).symbolEffect(.variableColor.iterative, isActive: !reduceMotion)
                default: Image(systemName: state.symbol).foregroundStyle(Style.helper)
                }
            }
            .font(.system(size: 14)).frame(width: 20).accessibilityHidden(true)
            Text(name).lineLimit(1).truncationMode(.tail).help(name)
            Spacer(minLength: 8)
            Text(state.words).textStyle(.callout).foregroundStyle(Style.helper)
        }
        .frame(minHeight: 28)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(name)
        .accessibilityValue(state.words)
    }

    private var results: some View {
        let order = model.calibrationOrder
        return VStack(alignment: .leading, spacing: 16) {
            title(LineUp.resultsTitle(heard: heard.count, total: order.count))
            ScrollView {
                VStack(spacing: 0) { ForEach(order, id: \.self) { resultRow($0) } }
            }
            .frame(maxHeight: 320 * scale).fixedSize(horizontal: false, vertical: true)   // lean: scrolls past about 8 rows; fixed height if it collapses
            if let ms = model.totalDelayMs { Text(LineUp.soundIsLate(ms: ms)).monospacedDigit() }
            SyncBlock(model: model)
        }
    }

    @ViewBuilder private func resultRow(_ uid: String) -> some View {
        let name = model.speakerName(uid)
        let sp = model.settings.speakers[uid]
        if model.notHeard.contains(uid) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor).font(.system(size: 14)).frame(width: 20).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(name).lineLimit(1).truncationMode(.tail).help(name)
                    Text(LineUp.notHeardText(hadTiming: sp?.measuredLatencyMs != nil)).textStyle(.callout).foregroundStyle(Style.helper)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 4)
            .accessibilityElement(children: .ignore).accessibilityLabel(name).accessibilityValue("Couldn’t hear it")
        } else {
            let ms = Int((sp?.measuredLatencyMs ?? 0).rounded())
            HStack(spacing: 8) {
                Image(systemName: "checkmark").foregroundStyle(Style.helper).font(.system(size: 14)).frame(width: 20).accessibilityHidden(true)
                Text(name).lineLimit(1).truncationMode(.tail).help(name)
                Spacer(minLength: 8)
                Text("\(ms) ms").textStyle(.callout).monospacedDigit().foregroundStyle(Style.helper)
            }
            .frame(minHeight: 28)
            .accessibilityElement(children: .ignore).accessibilityLabel(name).accessibilityValue("\(ms) milliseconds")
        }
    }

    private func failed(_ failure: CalibrationFailure) -> some View {
        let c = failure.copy
        return VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: c.symbol).symbolRenderingMode(.multicolor).font(.system(size: 20)).frame(width: 24).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    if embedded { Text(c.title).textStyle(.headline) } else { title(c.title) }
                    Text(c.body).fixedSize(horizontal: false, vertical: true)
                }
            }
            micPicker   // switch and try again
        }
    }

    // MARK: footer

    private func act(_ button: ProblemButton) {
        switch button {
        case .openMicSettings: model.openMicrophoneSettings()
        default: model.calibrate()   // Try Again, Line Up Again
        }
    }

    private var footer: some View {
        HStack(spacing: 8) {
            switch step {
            case .prepare:
                Spacer()
                Button { dismiss() } label: { Text("Cancel").textStyle(.body) }.keyboardShortcut(.cancelAction)
                Button { model.calibrate() } label: { Text("Start").textStyle(.body) }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(!canStart)
                    .help(canStart ? "" : "Turn Surround on first.")
                    .accessibilityHint(canStart ? "" : "Turn Surround on first.")
            case .running:
                Spacer()
                Button { model.stopLineUp() } label: { Text("Stop").textStyle(.body) }.keyboardShortcut(.cancelAction)
            case .results:
                Button { model.checkSync() } label: { Text("Check Sync").textStyle(.body) }
                    .disabled(!model.canCheckSync)
                    .accessibilityLabel("Check sync")
                    .accessibilityHint(model.canCheckSync ? "Plays clicks from every speaker and checks they arrive together." : "Line up every speaker first.")
                Spacer()
                Button { model.calibrate() } label: { Text("Line Up Again").textStyle(.body) }.disabled(model.checkingSync || !canStart)
                Button { dismiss() } label: { Text("Done").textStyle(.body) }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .disabled(!LineUp.canDismiss(calibrating: model.calibrating, checkingSync: model.checkingSync))
            case .stopped:
                Spacer()
                Button { model.calibrate() } label: { Text("Line Up Again").textStyle(.body) }.disabled(!canStart)
                Button { dismiss() } label: { Text("Done").textStyle(.body) }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            case .failed(let failure):
                Spacer()
                Button { dismiss() } label: { Text("Close").textStyle(.body) }.keyboardShortcut(.cancelAction)
                if let button = failure.copy.button {
                    Button { act(button) } label: { Text(button.title).textStyle(.body) }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                        .disabled(button != .openMicSettings && !canStart)
                }
            }
        }
    }
}

/// The sync check's own block: working, why it gave nothing, or its outcome (design §3.5.4). In the line-up sheet and the Room inspector.
struct SyncBlock: View {
    @Bindable var model: AppModel

    var body: some View {
        if model.checkingSync {
            VStack(alignment: .leading, spacing: 8) {
                Text("Checking sync…").textStyle(.headline)
                Text("Surround plays 8 clicks from each speaker.").textStyle(.callout).foregroundStyle(Style.helper)
                ProgressView().progressViewStyle(.linear).accessibilityLabel("Checking sync")
            }
        } else if let failure = model.syncFailure {
            let c = failure.copy
            outcome(symbol: c.symbol, multicolor: true, lead: c.title, rest: " " + c.body)
            if c.button == .openMicSettings { Button(c.button!.title) { model.openMicrophoneSettings() } }
        } else if let check = model.syncCheck {
            let r = InspectorText.syncResult(check, name: model.speakerName)
            outcome(symbol: r.passed ? "checkmark" : "exclamationmark.triangle.fill", multicolor: !r.passed, lead: r.lead, rest: r.rest)
        }
    }

    private func outcome(symbol: String, multicolor: Bool, lead: String, rest: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol).symbolRenderingMode(multicolor ? .multicolor : .monochrome).frame(width: 20).accessibilityHidden(true)
            (Text(lead).fontWeight(.semibold) + Text(rest)).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }
}

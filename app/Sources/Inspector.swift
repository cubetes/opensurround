import CoreAudio
import SwiftUI

/// The words and numbers of the two inspectors (design §3.3.6, §3.3.7, §5.6). Pure, so they can be tested.
enum InspectorText {
    static func percent(_ v: Float) -> String { "\(Int((v * 100).rounded())) %" }
    static func percentSpoken(_ v: Float) -> String { "\(Int((v * 100).rounded())) percent" }

    /// Night mode reads "Off" at 0.
    static func night(_ v: Float) -> String { v < 0.005 ? "Off" : percent(v) }
    static func nightSpoken(_ v: Float) -> String { v < 0.005 ? "off" : percentSpoken(v) }

    /// "+5 ms", "0 ms", "−12 ms" (a real minus sign).
    static func nudge(_ ms: Float) -> String {
        let n = Int(ms.rounded())
        return n > 0 ? "+\(n) ms" : n < 0 ? "−\(-n) ms" : "0 ms"
    }

    static func nudgeSpoken(_ ms: Float) -> String {
        let n = Int(ms.rounded())
        return n > 0 ? "plus \(n) milliseconds" : n < 0 ? "minus \(-n) milliseconds" : "0 milliseconds"
    }

    static func metres(_ v: Float) -> String { String(format: "%.1f m", v) }

    /// "4.5 metres", "4 metres": a whole number drops its decimal.
    static func metresSpoken(_ v: Float) -> String { v == v.rounded() ? "\(Int(v)) metres" : String(format: "%.1f metres", v) }

    /// The connection line under a speaker's name (design §3.3.7).
    static func connection(transport: UInt32, connected: Bool) -> String {
        guard connected else { return "Not connected" }
        switch transport {
        case kAudioDeviceTransportTypeBuiltIn: return "Built-in"
        case kAudioDeviceTransportTypeDisplayPort: return "DisplayPort"
        case kAudioDeviceTransportTypeHDMI: return "HDMI"
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: return "Bluetooth"
        case kAudioDeviceTransportTypeUSB: return "USB"
        case kAudioDeviceTransportTypeThunderbolt: return "Thunderbolt"
        default: return "Other"
        }
    }

    /// The delay row's badge: measured, the Mac's guess, or measured but moved since.
    static func delayBadge(measured: Bool, moved: Bool) -> (symbol: String, words: String) {
        if measured && moved { return ("arrow.up.and.down.and.arrow.left.and.right", "Moved since lining up") }
        return measured ? ("checkmark", "Lined up") : ("circle.dashed", "Mac’s guess")
    }

    static func delaySpoken(ms: Int, measured: Bool, moved: Bool) -> String {
        "\(ms) milliseconds, " + (measured ? (moved ? "moved since lining up" : "lined up") : "the Mac’s guess")
    }

    /// "Lined up today at 14:02 · 4 of 4 speakers", "Lined up on 10 Dec · 3 of 4 speakers", "Not lined up yet".
    /// `dates` holds the line-up time of each speaker in the room that has one; `total` counts the speakers in the room.
    static func lastLineUp(dates: [Date], total: Int, now: Date = Date(), calendar: Calendar = .current) -> String {
        guard let newest = dates.max() else { return "Not lined up yet" }
        let when = calendar.isDate(newest, inSameDayAs: now)
            ? "today at " + newest.formatted(.dateTime.hour().minute())
            : "on " + newest.formatted(.dateTime.day().month(.abbreviated))
        return "Lined up \(when) · \(dates.count) of \(total) speakers"
    }

    /// "0 since OpenSurround started", with the last minute added while the speaker stutters. "—" while off.
    static func dropouts(total: UInt64?, lastMinute: Int, stuttering: Bool) -> String {
        guard let total else { return "—" }
        return "\(total) since OpenSurround started" + (stuttering ? " · \(lastMinute) in the last minute" : "")
    }

    /// The sync check's result line (design §3.5.4): a bold lead and the rest.
    static func syncResult(_ c: SyncCheck, name: (String) -> String) -> (lead: String, rest: String, passed: Bool) {
        if !c.unheard.isEmpty {
            return ("Couldn’t hear \(Problems.list(c.unheard.map(name))) during the check.", " Turn it up and try again.", false)
        }
        if c.passed {
            let time = c.at.formatted(.dateTime.hour().minute())
            return ("In sync.", " All speakers arrive within \(Int((c.maxOffsetMs ?? 0).rounded())) ms of each other. Checked at \(time).", true)
        }
        let who = c.worstUID.map(name) ?? "A speaker"
        return ("Not quite in sync.", " \(who) arrives \(Int((c.worstOffsetMs ?? 0).rounded())) ms off. Line up again, or fine-tune it in its details.", false)
    }
}

/// Ten bars hanging from a zero line, one per band, longer = turned down more (design §4.7). Read only.
struct ToneBars: View {
    var gains: [Float]
    var dimmed = false
    @Environment(\.textScale) private var scale

    static let bandNames = ["Deepest bass", "Deep bass", "Bass", "Warmth", "Low middle", "Middle", "Upper middle", "Presence", "Brilliance", "Air"]

    /// The band cut most and by how many whole decibels; nil when nothing is turned down by a decibel or more.
    static func mostCut(_ gains: [Float]) -> (band: String, db: Int)? {
        guard gains.count == bandNames.count, let i = gains.indices.min(by: { gains[$0] < gains[$1] }) else { return nil }
        let db = Int((-gains[i]).rounded())
        return db < 1 ? nil : (bandNames[i], db)
    }

    /// VoiceOver's value for the bars (design §5.6).
    static func spoken(_ gains: [Float]) -> String {
        guard let cut = mostCut(gains) else { return "Not turned down anywhere" }
        return "Turned down most in \(cut.band), by \(cut.db) decibel\(cut.db == 1 ? "" : "s")."
    }

    private nonisolated static let hertzNames = ["31.5 hertz", "63 hertz", "125 hertz", "250 hertz", "500 hertz", "1 kilohertz", "2 kilohertz",
                                                 "4 kilohertz", "8 kilohertz", "16 kilohertz"]

    /// "none", or the largest cut in whole decibels and where it is, in hertz.
    nonisolated static func toneSummary(_ eqDb: [Float]) -> String {
        guard let top = eqDb.indices.min(by: { eqDb[$0] < eqDb[$1] }), eqDb.count == hertzNames.count else { return "none" }
        let db = Int((-eqDb[top]).rounded())
        return db < 1 ? "none" : "largest cut \(db) decibel\(db == 1 ? "" : "s") at \(hertzNames[top])"
    }

    var body: some View {
        let g = gains.count == Self.bandNames.count ? gains : SpeakerSettings.flatEq
        VStack(spacing: 4) {
            GeometryReader { geo in
                let barWidth = min(16, (geo.size.width - 28 - 9 * 8) / 10)
                ZStack(alignment: .topLeading) {
                    HStack(spacing: 0) {
                        Rectangle().fill(Style.outline).frame(height: 1)
                        Text("0").textStyle(.caption).foregroundStyle(Style.helper).frame(width: 28, alignment: .trailing).offset(y: -7)
                    }
                    HStack(alignment: .top, spacing: 8) {   // the words stay at full strength; only the bars dim
                        ForEach(g.indices, id: \.self) { i in
                            let cut = Double(-g[i])
                            UnevenRoundedRectangle(bottomLeadingRadius: 2, bottomTrailingRadius: 2)
                                .fill(cut < 0.5 ? Style.decorative : Color.accentColor)
                                .frame(width: barWidth, height: cut < 0.5 ? 2 : CGFloat(cut / 12 * 52))
                                .help(cut < 0.5 ? "\(Self.bandNames[i]): not turned down" : "\(Self.bandNames[i]): turned down \(Int(cut.rounded())) dB")
                        }
                    }
                    .padding(.top, 1)
                    .opacity(dimmed ? 0.4 : 1)
                }
            }
            .frame(height: 64)
            HStack {
                Text("Low"); Spacer(); Text("High")
            }
            .textStyle(.caption).foregroundStyle(Style.helper)
            .padding(.trailing, 28)
        }
        .accessibilityElement(children: .ignore)
    }
}

/// A helper line: the helper colour, wrapping instead of clipping.
private struct Helper: View {
    var text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).textStyle(.callout).foregroundStyle(Style.helper).fixedSize(horizontal: false, vertical: true)
    }
}

/// Label, slider, value: one row of an inspector.
private struct SliderRow: View {
    var label: String
    var value: Binding<Float>
    var range: ClosedRange<Float> = 0...1
    var step: Float?   // a stepped slider moves by whole steps from the keyboard and VoiceOver (a rounded binding would swallow smaller ones)
    var text: String
    var spoken: String
    var hint: String?
    var spokenLabel: String?   // when VoiceOver should say more than the visible label
    var showsLabel = true      // false under a section header that says it already
    var textWidth: CGFloat = 44
    @Environment(\.textScale) private var scale

    var body: some View {
        HStack(spacing: 8) {
            if showsLabel { Text(label).accessibilityHidden(true) }
            Group {
                if let step { Slider(value: value, in: range, step: step) } else { Slider(value: value, in: range) }
            }
            .accessibilityLabel(spokenLabel ?? label)
            .accessibilityValue(spoken)
            .accessibilityHint(hint ?? "")
            Text(text).monospacedDigit().foregroundStyle(Style.helper).lineLimit(1)
                .frame(width: textWidth * scale, alignment: .trailing).accessibilityHidden(true)
        }
    }
}

// MARK: Room

extension AppModel {
    /// A room size field: kept to 1...20 m; shrinking the room pulls every marker back inside it.
    func roomBinding(_ key: WritableKeyPath<Settings, Float>) -> Binding<Float> {
        Binding(get: { self.settings[keyPath: key] }, set: { v in
            var copy = self.settings
            copy[keyPath: key] = v.isFinite ? min(max(v, 1), 20) : copy[keyPath: key]
            copy.fitToRoom()
            self.settings = copy
        })
    }
}

/// A room size in metres as a text field: the Room inspector's, and set-up step 3's.
struct RoomSizeField: View {
    let model: AppModel
    let name: String   // "Width" or "Depth"
    let key: WritableKeyPath<Settings, Float>

    var body: some View {
        TextField(name, value: model.roomBinding(key), format: .number.precision(.fractionLength(0...1)))
            .labelsHidden().multilineTextAlignment(.trailing).frame(width: 56)
            .accessibilityLabel("Room \(name.lowercased())")
            .accessibilityValue(InspectorText.metresSpoken(model.settings[keyPath: key]))
    }
}

/// What is shown when nothing, or the listener, is selected (design §3.3.6).
struct RoomInspector: View {
    @Bindable var model: AppModel
    @Binding var suggesting: Bool
    var lineUp: () -> Void
    var usePositions: ([Placement.Spot]) -> Void

    private enum Target { case use, done, suggest }
    @FocusState private var focus: Target?
    @AccessibilityFocusState private var axFocus: Target?

    /// The placement helper (plan task 17b): the button, then the advice with Use These Positions and Done.
    @ViewBuilder private func placement(_ plan: (spots: [Placement.Spot], noSpot: [(uid: String, side: Placement.Side)])) -> some View {
        let s = model.settings
        let spots = plan.spots
        let empty = spots.isEmpty && plan.noSpot.isEmpty
        let now = Dictionary(uniqueKeysWithValues: model.placementSpeakers().map { ($0.uid, $0) })
        let rows = spots.compactMap { spot in now[spot.uid].map { (spot.uid, Placement.advice(for: spot, name: model.speakerName(spot.uid), from: $0, listenerX: s.listenerX, listenerY: s.listenerY)) } }
            + plan.noSpot.map { ($0.uid, Placement.noSpotText(name: model.speakerName($0.uid), side: $0.side)) }
        let toMove = spots.filter { sp in now[sp.uid].map { hypot($0.x - sp.x, $0.y - sp.y) > Placement.wellPlaced } ?? false }.count
        if suggesting && !empty {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(rows, id: \.0) { row in
                    Text(Placement.unbroken(row.1)).fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel(Placement.spoken(row.1))
                }
            }
            .accessibilityElement(children: .contain).accessibilityLabel("Suggested placement")
            Helper("Move the speakers, then press Use These Positions and line up again.")
            HStack {
                Button { usePositions(spots); suggesting = false } label: { Text("Use These Positions").frame(maxWidth: .infinity).hitTarget() }
                    .buttonStyle(.borderedProminent).controlSize(s.textScale >= 1.4 ? .large : .regular)
                    .focused($focus, equals: .use).accessibilityFocused($axFocus, equals: .use)
                    .accessibilityHint("Moves the speakers on the plan to the suggested spots. You can undo it.")
                Button { suggesting = false } label: { Text("Done").hitTarget() }
                    .buttonStyle(.bordered).controlSize(s.textScale >= 1.4 ? .large : .regular)
                    .focused($focus, equals: .done).accessibilityFocused($axFocus, equals: .done)
                    .accessibilityHint("Hides the suggested spots.")
            }
            .onAppear {   // the panel replaced the button: move focus in, and read the advice out
                let target: Target = toMove > 0 ? .use : .done
                (focus, axFocus) = (target, target)
                AccessibilityNotification.Announcement(rows.map { Placement.spoken($0.1) }.joined(separator: ". ")).post()
            }
            .onDisappear { Task { @MainActor in (focus, axFocus) = (.suggest, .suggest) } }   // and back to the button when it closes
        } else {
            Button { suggesting = true } label: { Text("Suggest Placement").frame(maxWidth: .infinity).hitTarget() }
                .buttonStyle(.bordered).controlSize(s.textScale >= 1.4 ? .large : .regular)
                .focused($focus, equals: .suggest).accessibilityFocused($axFocus, equals: .suggest)
                .disabled(empty)
                .accessibilityHint(empty ? "Tick a speaker that is connected first." : "Shows where to put your speakers for the best surround.")
            if empty { Helper("Tick a speaker that is connected, then ask where to put it.") }
        }
    }

    private func sizeRow(_ name: String, _ key: WritableKeyPath<Settings, Float>) -> some View {
        LabeledContent(name) {
            HStack(spacing: 4) {
                RoomSizeField(model: model, name: name, key: key)
                Stepper("", value: model.roomBinding(key), in: 1...20, step: 0.5).labelsHidden()
                    .accessibilityLabel("Room \(name.lowercased()) steps")
                Text("m").foregroundStyle(Style.helper).accessibilityHidden(true)
            }
        }
    }

    var body: some View {
        let s = model.settings
        let mode = s.upmixMode
        let strength = mode == 2 ? "3D strength" : "Surround level"
        let present = Set(model.devices.map(\.uid))
        let inRoom = s.speakers.filter { $0.value.enabled }
        let measured = inRoom.filter { present.contains($0.key) && $0.value.measuredLatencyMs != nil }
        let lineUpReady = s.running && !model.playing.isEmpty && !model.calibrating
        Form {
            Section("Room") {
                sizeRow("Width", \.roomWidth)
                sizeRow("Depth", \.roomDepth)
                placement(model.placement())
                Helper("The plan is the room seen from above. You are the arrow, facing the front.")
            }
            Section("Lining up") {
                Picker("Microphone", selection: Binding(get: { model.microphone?.uid }, set: { model.settings.micUID = $0 })) {
                    ForEach(model.inputs) { Text($0.name).tag(Optional($0.uid)) }
                }
                .accessibilityLabel("Microphone for lining up")
                .accessibilityValue(model.microphone?.name ?? "none")
                Text(InspectorText.lastLineUp(dates: measured.values.compactMap(\.calibratedAt), total: inRoom.count))
                    .textStyle(.callout).foregroundStyle(Style.helper).fixedSize(horizontal: false, vertical: true)
                Button(action: lineUp) { Text("Line Up Speakers…").frame(maxWidth: .infinity).hitTarget() }
                    .buttonStyle(.borderedProminent).controlSize(s.textScale >= 1.4 ? .large : .regular)   // grows with the text around it
                    .disabled(!lineUpReady)
                    .accessibilityLabel("Line up speakers")
                    .accessibilityHint(lineUpReady ? "Plays a short sound from each speaker and measures it with a microphone." : "Turn Surround on first.")
                if model.checkingSync {
                    Button { model.stopLineUp() } label: { Text("Stop").frame(maxWidth: .infinity).hitTarget() }
                        .buttonStyle(.bordered).controlSize(s.textScale >= 1.4 ? .large : .regular)
                } else {
                    Button { model.checkSync() } label: { Text("Check Sync").frame(maxWidth: .infinity).hitTarget() }
                        .buttonStyle(.bordered).controlSize(s.textScale >= 1.4 ? .large : .regular)
                        .disabled(!model.canCheckSync)
                        .accessibilityLabel("Check sync")
                        .accessibilityHint(model.canCheckSync ? "Plays clicks from every speaker and checks they arrive together." : "Line up every speaker first.")
                }
                SyncBlock(model: model)
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "iphone").font(.system(size: 14)).foregroundStyle(Style.helper).accessibilityHidden(true)
                    Helper("For the best result, put your iPhone where you sit and choose it here. It appears when it’s near the Mac and unlocked.")
                }
            }   // the tip comes last: the result and both buttons must show without scrolling
            Section("Sound") {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Surround").accessibilityHidden(true)
                    let modes = ["Stereo", "Ambience", "3D"]
                    FullWidthSegments(label: "Surround", hint: "How stereo sound is spread around you.", titles: modes,
                                      selected: min(max(mode, 0), 2), value: modes[min(max(mode, 0), 2)], large: s.textScale >= 1.4,
                                      onSelect: { if (0...2).contains($0) { model.settings.upmixMode = $0 } })
                    Helper(["Plays left and right only. No surround.",
                            "Adds the room’s echo behind you. Voices stay in front.",
                            "Puts voices in front and atmosphere around you. Adds 21 ms of delay."][min(max(mode, 0), 2)])
                    if model.noSurroundBehind && mode != 0 { Helper("No speaker is behind you, so surround is off.") }
                }
                if mode != 0 {
                    SliderRow(label: strength, value: $model.settings.surroundLevel, text: InspectorText.percent(s.surroundLevel),
                              spoken: InspectorText.percentSpoken(s.surroundLevel))
                }
                VStack(alignment: .leading, spacing: 4) {
                    SliderRow(label: "Clearer voices", value: $model.settings.dialogue, text: InspectorText.percent(s.dialogue),
                              spoken: InspectorText.percentSpoken(s.dialogue), hint: "Turns everything except voices down.")
                        .disabled(!model.dialogueWorks)
                    Helper(model.dialogueWorks ? "Turns everything except voices down a little." : "Works with 5.1 files and in 3D mode.")
                }
                VStack(alignment: .leading, spacing: 4) {
                    SliderRow(label: "Night mode", value: $model.settings.night, text: InspectorText.night(s.night),
                              spoken: InspectorText.nightSpoken(s.night), hint: "Evens out loud and quiet moments.")
                    Helper("Evens out loud and quiet moments and cuts deep bass.")
                }
                VStack(alignment: .leading, spacing: 4) {
                    Toggle("Wired speakers only", isOn: $model.settings.wiredOnly)
                        .accessibilityValue(s.wiredOnly ? "on" : "off")
                        .accessibilityHint("Pauses Bluetooth speakers so sound is less late.")
                    Helper("Pauses Bluetooth speakers so sound is less late. Good for games.")
                }
                VStack(alignment: .leading, spacing: 4) {
                    Toggle("Match speaker tone", isOn: $model.settings.matchTone)
                        .accessibilityValue(s.matchTone ? "on" : "off")
                    Helper("Makes your speakers sound alike. OpenSurround measures each one when you line them up.")
                }
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: Speaker

/// What is shown when a speaker is selected (design §3.3.7).
struct SpeakerInspector: View {
    @Bindable var model: AppModel
    var uid: String
    var onButton: (ProblemButton, Problem) -> Void
    @Environment(\.textScale) private var scale

    private func field<T>(_ key: WritableKeyPath<SpeakerSettings, T>) -> Binding<T> {
        Binding(get: { (model.settings.speakers[uid] ?? SpeakerSettings())[keyPath: key] },
                set: { model.settings.speakers[uid, default: SpeakerSettings()][keyPath: key] = $0 })
    }

    /// A slider writes whole steps (1 ms, 0.1 m) itself: a stepped `Slider` draws tick marks on macOS.
    private func rounded(_ key: WritableKeyPath<SpeakerSettings, Float>, to step: Float) -> Binding<Float> {
        Binding(get: { field(key).wrappedValue }, set: { field(key).wrappedValue = ($0 / step).rounded() * step })
    }

    private func problems(for uid: String) -> [Problem] {
        model.problems.filter {
            switch $0 {
            case .lost(let u), .stuttering(let u, _): u == uid
            case .notHeard(let us), .moved(let us): us.contains(uid)
            default: false
            }
        }
    }

    var body: some View {
        let s = model.settings
        let sp = s.speakers[uid] ?? SpeakerSettings()
        let device = model.devices.first { $0.uid == uid }
        let connected = device != nil
        let name = model.speakerName(uid)
        let moved = sp.isStale(listenerX: s.listenerX, listenerY: s.listenerY)
        let measured = sp.measuredLatencyMs != nil
        let ticked = s.speakers.values.filter(\.enabled).count
        let delay = Int((sp.measuredLatencyMs.map(Double.init) ?? device?.reportedLatencyMs ?? 0).rounded())
        let badge = InspectorText.delayBadge(measured: measured, moved: moved)
        let stutter = model.stuttering[uid]
        let toneKnown = sp.hasTone
        let eq = sp.eqDb
        let dropouts = InspectorText.dropouts(total: s.running && connected && sp.enabled ? (model.underruns[uid] ?? 0) : nil,   // "—" for one that does not play
                                              lastMinute: model.dropoutsLastMinute[uid] ?? 0, stuttering: stutter != nil)
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 8 * scale) {
                DeviceGlyph(transport: device?.transport ?? 0, connected: connected, size: 24, column: 32)
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).textStyle(.title3).lineLimit(2).truncationMode(.tail).fixedSize(horizontal: false, vertical: true).help(name)
                    Text(InspectorText.connection(transport: device?.transport ?? 0, connected: connected))
                        .textStyle(.callout).foregroundStyle(Style.helper)
                }
                Spacer(minLength: 0)
                Toggle("Use this speaker", isOn: field(\.enabled)).toggleStyle(.switch).labelsHidden()
                    .disabled(!sp.enabled && ticked >= 8)
                    .help(!sp.enabled && ticked >= 8 ? "OpenSurround can play on up to 8 speakers. Untick one to add another." : "Use this speaker")
                    .accessibilityLabel("Use \(name)")
                    .accessibilityValue(sp.enabled ? "on" : "off")
            }
            .padding([.horizontal, .top], 16).padding(.bottom, 8)
            let mine = problems(for: uid)
            if let p = mine.first {
                let status = { var c = model.copy(of: p, popover: false); if p.severity == .info { c.button = nil }; return c }()   // info: no button here (§3.3.7)
                ProblemBanner(severity: p.severity, copy: status, compact: true,
                              onButton: { onButton($0, p) }, onClose: nil)
                    .padding(.horizontal, 16).padding(.bottom, 8)
            }
            Form {
                Section("Volume") {
                    SliderRow(label: "Volume", value: field(\.volume), text: InspectorText.percent(sp.volume),
                              spoken: InspectorText.percentSpoken(sp.volume), spokenLabel: "Volume for \(name)", showsLabel: false)
                }
                Section("Timing") {
                    VStack(alignment: .leading, spacing: 4) {
                        LabeledContent("Delay") {
                            HStack(spacing: 8) {
                                Text("\(delay) ms").monospacedDigit()
                                Label(badge.words, systemImage: badge.symbol).labelStyle(.titleAndIcon).foregroundStyle(Style.helper)
                            }
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Delay")
                        .accessibilityValue(InspectorText.delaySpoken(ms: delay, measured: measured, moved: moved))
                        Helper("How late this speaker plays. OpenSurround holds the others back to match. ms = thousandths of a second.")
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 4) {
                            Text("Fine-tune").lineLimit(1).fixedSize().accessibilityHidden(true)
                            Button { field(\.nudgeMs).wrappedValue = max(sp.nudgeMs - 1, -100) } label: {
                                Image(systemName: "minus").frame(minWidth: 24, minHeight: 24).contentShape(Rectangle())
                            }
                            .buttonStyle(.borderless).buttonRepeatBehavior(.enabled)
                            .accessibilityLabel("Play earlier").accessibilityHint("By 1 millisecond.")
                            Slider(value: rounded(\.nudgeMs, to: 1), in: -100...300)
                                .accessibilityLabel("Fine-tune timing for \(name)")
                                .accessibilityValue(InspectorText.nudgeSpoken(sp.nudgeMs))
                                .accessibilityHint("Higher plays this speaker later.")
                            Button { field(\.nudgeMs).wrappedValue = min(sp.nudgeMs + 1, 300) } label: {
                                Image(systemName: "plus").frame(minWidth: 24, minHeight: 24).contentShape(Rectangle())
                            }
                            .buttonStyle(.borderless).buttonRepeatBehavior(.enabled)
                            .accessibilityLabel("Play later").accessibilityHint("By 1 millisecond.")
                            Text(InspectorText.nudge(sp.nudgeMs)).monospacedDigit().foregroundStyle(Style.helper).lineLimit(1)
                                .frame(width: 56 * scale, alignment: .trailing).accessibilityHidden(true)
                        }
                        HStack(alignment: .firstTextBaseline) {
                            Helper("If it sounds early or late, move this. Right plays it later.")
                            if sp.nudgeMs != 0 {
                                Button { field(\.nudgeMs).wrappedValue = 0 } label: { Text("Reset").frame(minHeight: 24).contentShape(Rectangle()) }
                                    .buttonStyle(.borderless)
                                    .accessibilityLabel("Reset fine-tune")
                            }
                        }
                    }
                }
                Section("Placement") {
                    LabeledContent("Plays") {
                        Text(model.rolesLine(uid) ?? "—").multilineTextAlignment(.trailing)   // "—" while it plays nothing (§3.3.7)
                    }
                    LabeledContent("Where") {
                        Text(Problems.whereText(dx: sp.x - s.listenerX, dy: sp.y - s.listenerY)).multilineTextAlignment(.trailing)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        SliderRow(label: "Width", value: field(\.width), range: 0...3, step: 0.1, text: InspectorText.metres(sp.width),
                                  spoken: InspectorText.metresSpoken(sp.width), hint: "The space between its left and right sides.",
                                  spokenLabel: "Width of \(name)", textWidth: 52)
                        Helper("The space between its left and right sides. Use 0 for one small box.")
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Toggle("Plays deep bass", isOn: field(\.hasBass)).toggleStyle(.checkbox)
                            .accessibilityLabel("\(name) plays deep bass")
                            .accessibilityValue(sp.hasBass ? "on" : "off")
                        Helper("Turn on for a sound bar or a speaker with a subwoofer.")
                    }
                }
                Section("Tone") {
                    VStack(alignment: .leading, spacing: 4) {
                        if toneKnown {
                            ToneBars(gains: eq, dimmed: !s.matchTone)
                                .accessibilityLabel("Tone match for \(name)")
                                .accessibilityValue(s.matchTone ? ToneBars.spoken(eq) : "Tone matching is off.")
                            if !s.matchTone { Helper("Tone matching is off.") }
                            Helper("How much OpenSurround turns each pitch down so this speaker sounds like the others. Longer bar = turned down more.")
                        } else {
                            Helper("Not measured yet. Line up your speakers to match their tone.")
                                .accessibilityLabel("Tone match for \(name)").accessibilityValue("Not measured yet")
                        }
                    }
                }
                Section("Dropouts") {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(dropouts).accessibilityLabel("Dropouts").accessibilityValue(dropouts)
                            .accessibilityHint("A dropout is a short gap in the sound.")
                        Helper("A dropout is a short gap in the sound.")
                    }
                }
            }
            .formStyle(.grouped)
            .disabled(!connected)   // the controls grey; the words keep full strength (they are information)
        }
    }
}

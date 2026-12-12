import SwiftUI

struct SpeakerListView: View {
    @Bindable var model: AppModel
    @State private var choosingApps = false   // "Chosen apps" picked, even before any app is ticked

    var body: some View {
        HStack(spacing: 0) {
            RoomPlanView(model: model).frame(minWidth: 320)
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                calibration.padding([.horizontal, .top])
                source.padding(.horizontal)
                sceneControls.padding(.horizontal)
                mixControls.padding(.horizontal)
                toneControls.padding(.horizontal)
                List(model.devices) { device in row(device) }
            }
            .frame(minWidth: 420)
        }
        .frame(minHeight: 320)
    }

    private var sceneControls: some View {
        func percent(_ v: Float) -> String { "\(Int((v * 100).rounded())) percent" }
        return VStack(alignment: .leading, spacing: 4) {
            ScenePicker(model: model)
            HStack {
                Text("Clearer voices")
                Slider(value: $model.settings.dialogue, in: 0...1)
                    .accessibilityLabel("Clearer voices")
                    .accessibilityValue(percent(model.settings.dialogue))
            }
            .disabled(!model.dialogueWorks)
            if !model.dialogueWorks { Text("Works with 5.1 files and in 3D mode.").font(.caption).foregroundStyle(.secondary) }
            HStack {
                Text("Night")
                Slider(value: $model.settings.night, in: 0...1)
                    .accessibilityLabel("Night")
                    .accessibilityValue(percent(model.settings.night))
            }
            Text("Evens out loud moments and softens bass.").font(.caption).foregroundStyle(.secondary)
        }
    }

    private var mixControls: some View {
        let mode = model.settings.upmixMode
        let label = mode == 2 ? "3D strength" : "Surround level"
        return VStack(alignment: .leading, spacing: 4) {
            Picker("Stereo to surround", selection: $model.settings.upmixMode) {
                Text("Stereo").tag(0)
                Text("Ambience").tag(1)
                Text("3D").tag(2)
            }
            .pickerStyle(.segmented)
            if mode == 0 { Text("Stereo plays only the front left and right channels.").font(.caption).foregroundStyle(.secondary) }
            HStack {
                Text(label)
                Slider(value: $model.settings.surroundLevel, in: 0...1)
                    .accessibilityLabel(label)
                    .accessibilityValue("\(Int((model.settings.surroundLevel * 100).rounded())) percent")
            }
            .disabled(mode == 0)   // plain stereo has no surround to scale
        }
    }

    private var toneControls: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle("Match speaker tone", isOn: $model.settings.matchTone)
                .accessibilityLabel("Match speaker tone")
            Text("Uses the last speaker check to make all speakers sound alike.").font(.caption).foregroundStyle(.secondary)
            if !model.settings.speakers.values.contains(where: \.hasTone) {
                Text("Line up the speakers to measure their tone.").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private nonisolated static let bandNames = ["31.5 hertz", "63 hertz", "125 hertz", "250 hertz", "500 hertz", "1 kilohertz", "2 kilohertz",
                                    "4 kilohertz", "8 kilohertz", "16 kilohertz"]

    /// "none", or the largest cut in whole decibels and where it is, for a screen reader.
    nonisolated static func toneSummary(_ eqDb: [Float]) -> String {
        guard let top = eqDb.indices.min(by: { eqDb[$0] < eqDb[$1] }), eqDb.count == bandNames.count else { return "none" }
        let db = Int((-eqDb[top]).rounded())
        return db < 1 ? "none" : "largest cut \(db) decibel\(db == 1 ? "" : "s") at \(bandNames[top])"
    }

    /// Ten bars, one per band, hanging down by the size of the cut (12 dB = full height). Read only.
    private func toneBars(_ device: AudioDevice, _ speaker: SpeakerSettings) -> some View {
        let eq = model.settings.matchTone ? speaker.eqDb : SpeakerSettings.flatEq
        return HStack(alignment: .top, spacing: 2) {
            ForEach(eq.indices, id: \.self) { i in
                Rectangle().fill(Color.accentColor).frame(width: 8, height: max(1, CGFloat(-eq[i]) / 12 * 20))
                    .frame(height: 20, alignment: .top)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Tone correction for \(device.name)")
        .accessibilityValue(Self.toneSummary(eq))
    }

    private var source: some View {
        let chosen = choosingApps || !model.settings.captureApps.isEmpty
        let mode = Binding(get: { chosen }, set: { on in
            choosingApps = on
            if !on { model.settings.captureApps = [] }
        })
        return VStack(alignment: .leading, spacing: 4) {
            Picker("Sound from", selection: mode) {
                Text("Everything").tag(false)
                Text("Chosen apps").tag(true)
            }
            .pickerStyle(.segmented)
            .accessibilityLabel("Sound from")
            if chosen {
                if model.appChoices.isEmpty { Text("No app is using sound yet.").font(.caption).foregroundStyle(.secondary) }
                ForEach(model.appChoices) { app in
                    Toggle(app.name, isOn: Binding(
                        get: { model.settings.captureApps.contains(app.bundleID) },
                        set: { on in
                            choosingApps = true
                            var apps = model.settings.captureApps.filter { $0 != app.bundleID }
                            if on, apps.count < Settings.maxCaptureApps { apps.append(app.bundleID) }
                            model.settings.captureApps = apps
                        }))
                        .accessibilityLabel("Play sound from \(app.name)")
                }
                if model.settings.captureApps.isEmpty {
                    Text("Nothing ticked: all sound plays through Surround.").font(.caption).foregroundStyle(.secondary)
                }
                Text("Other apps keep playing on the Mac's own speakers.").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var calibration: some View {
        let mic = Binding(get: { model.microphone?.uid }, set: { model.settings.micUID = $0 })
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Picker("Microphone", selection: mic) {
                    ForEach(model.inputs) { Text($0.name).tag(Optional($0.uid)) }
                }
                .accessibilityLabel("Microphone for calibration")
                Button("Calibrate") { model.calibrate() }
                    .disabled(!model.isRunning || model.calibrating || model.player != nil)
                    .accessibilityLabel("Calibrate speakers")
            }
            Text("For best results put your iPhone where you sit and pick its microphone.")
                .font(.caption).foregroundStyle(.secondary)
            if !model.notHeard.isEmpty {
                Text("Some speakers were not heard. Calibrate all speakers in one run for the best alignment.")
                    .font(.caption).foregroundStyle(.orange)
            }
            if let status = model.calibrationStatus {
                Text(status)
                if model.showsMicHint {
                    Button("Open System Settings") { model.openMicrophoneSettings() }
                        .accessibilityLabel("Open microphone settings")
                }
            }
        }
    }

    private func row(_ device: AudioDevice) -> some View {
        let uid = device.uid
        // Each control writes only its own field, so it never overwrites calibration results stored meanwhile.
        func field<T>(_ key: WritableKeyPath<SpeakerSettings, T>) -> Binding<T> {
            Binding(get: { (model.settings.speakers[uid] ?? SpeakerSettings())[keyPath: key] },
                    set: { model.settings.speakers[uid, default: SpeakerSettings()][keyPath: key] = $0 })
        }
        let speaker = model.settings.speakers[uid] ?? SpeakerSettings()
        let on = speaker.enabled
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Toggle(device.name, isOn: field(\.enabled))
                    .accessibilityLabel("Play through \(device.name)")
                Spacer()
                if let n = model.underruns[uid] { Text("Underruns: \(n)").foregroundStyle(.secondary) }
            }
            HStack {
                Text("Volume")
                Slider(value: field(\.volume), in: 0...1)
                    .accessibilityLabel("Volume for \(device.name)")
                    .accessibilityValue("\(Int((speaker.volume * 100).rounded())) percent")
            }
            .disabled(!on)
            HStack {
                Text("Width")
                Slider(value: field(\.width), in: 0...3, step: 0.1)
                    .accessibilityLabel("Width of \(device.name)")
                    .accessibilityValue(String(format: "%.1f metres", speaker.width))
                Text(String(format: "%.1f m", speaker.width)).monospacedDigit().frame(width: 60, alignment: .trailing)
                Toggle("Has bass", isOn: field(\.hasBass))
                    .accessibilityLabel("\(device.name) has bass")
            }
            .disabled(!on)
            HStack {
                Text("Nudge")
                Slider(value: field(\.nudgeMs), in: -100...300, step: 1)
                    .accessibilityLabel("Delay nudge for \(device.name)")
                    .accessibilityValue("\(Int(speaker.nudgeMs)) milliseconds")
                Text("\(Int(speaker.nudgeMs)) ms").monospacedDigit().frame(width: 60, alignment: .trailing)
            }
            .disabled(!on)
            Text(speaker.measuredLatencyMs.map { ms in
                "Measured latency: \(Int(ms.rounded())) ms" + (speaker.trimDb.map { String(format: ", trim %.1f dB", $0) } ?? "")
            } ?? "not calibrated — using the Mac's guess")
                .font(.caption).foregroundStyle(.secondary)
            if speaker.hasTone { toneBars(device, speaker) }
            if model.pausedByScene.contains(uid) {
                Text(model.settings.scene == .game ? "Paused for Game: wireless adds delay." : "Paused: wired only.").font(.caption).foregroundStyle(.orange)
            }
            if model.notHeard.contains(uid) {
                Text("Could not hear \(device.name) — turn it up or move the microphone closer")
                    .font(.caption).foregroundStyle(.orange)
            }
        }
        .padding(.vertical, 4)
    }
}

/// Film / Music / Game / Night; "Custom" appears only while the values have been changed by hand.
struct ScenePicker: View {
    @Bindable var model: AppModel

    var body: some View {
        let scene = Binding(get: { model.settings.scene }, set: { new in
            var copy = model.settings
            copy.choose(new)
            model.settings = copy   // one write: one save, one engine sync
        })
        Picker("Scene", selection: scene) {
            ForEach(Scene.allCases.filter { $0 != .custom || model.settings.scene == .custom }, id: \.self) { Text($0.title).tag($0) }
        }
        .pickerStyle(.segmented)
        .accessibilityLabel("Scene")
    }
}

import SwiftUI

struct SpeakerListView: View {
    @Bindable var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            calibration.padding([.horizontal, .top])
            List(model.devices) { device in row(device) }
        }
        .frame(minWidth: 420, minHeight: 240)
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
                    .disabled(!model.isRunning || model.calibrating)
                    .accessibilityLabel("Calibrate speakers")
            }
            Text("For best results put your iPhone where you sit and pick its microphone.")
                .font(.caption).foregroundStyle(.secondary)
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
            }
            .disabled(!on)
            HStack {
                Text("Nudge")
                Slider(value: field(\.nudgeMs), in: -100...300, step: 1)
                    .accessibilityLabel("Delay nudge for \(device.name)")
                Text("\(Int(speaker.nudgeMs)) ms").monospacedDigit().frame(width: 60, alignment: .trailing)
            }
            .disabled(!on)
            Text(speaker.measuredLatencyMs.map { ms in
                "Measured latency: \(Int(ms.rounded())) ms" + (speaker.trimDb.map { String(format: ", trim %.1f dB", $0) } ?? "")
            } ?? "not calibrated — using the Mac's guess")
                .font(.caption).foregroundStyle(.secondary)
            if model.notHeard.contains(uid) {
                Text("Could not hear \(device.name) — turn it up or move the microphone closer")
                    .font(.caption).foregroundStyle(.orange)
            }
        }
        .padding(.vertical, 4)
    }
}

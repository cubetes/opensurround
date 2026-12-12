import SwiftUI

struct SpeakerListView: View {
    @Bindable var model: AppModel

    var body: some View {
        List(model.devices) { device in row(device) }
            .frame(minWidth: 420, minHeight: 240)
    }

    private func row(_ device: AudioDevice) -> some View {
        let speaker = Binding(get: { model.settings.speakers[device.uid] ?? SpeakerSettings() },
                              set: { model.settings.speakers[device.uid] = $0 })
        let on = speaker.wrappedValue.enabled
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Toggle(device.name, isOn: speaker.enabled)
                    .accessibilityLabel("Play through \(device.name)")
                Spacer()
                if let n = model.underruns[device.uid] { Text("Underruns: \(n)").foregroundStyle(.secondary) }
            }
            HStack {
                Text("Volume")
                Slider(value: speaker.volume, in: 0...1)
                    .accessibilityLabel("Volume for \(device.name)")
            }
            .disabled(!on)
            HStack {
                Text("Nudge")
                Slider(value: speaker.nudgeMs, in: -100...300, step: 1)
                    .accessibilityLabel("Delay nudge for \(device.name)")
                Text("\(Int(speaker.wrappedValue.nudgeMs)) ms").monospacedDigit().frame(width: 60, alignment: .trailing)
            }
            .disabled(!on)
            Text(speaker.wrappedValue.measuredLatencyMs.map { "Measured latency: \(Int($0)) ms" }
                 ?? "not calibrated — using the Mac's guess")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
    }
}

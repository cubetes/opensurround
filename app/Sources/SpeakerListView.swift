import SwiftUI

struct SpeakerListView: View {
    @Bindable var model: AppModel

    var body: some View {
        List(model.devices) { device in
            Toggle(device.name, isOn: Binding(
                get: { model.settings.speakers[device.uid]?.enabled ?? false },
                set: { model.settings.speakers[device.uid, default: SpeakerSettings()].enabled = $0 }))
                .accessibilityLabel("Play through \(device.name)")
        }
        .frame(minWidth: 320, minHeight: 240)
    }
}

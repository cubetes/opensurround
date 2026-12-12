import SwiftUI

/// PLACEHOLDER. The set-up flow of design §3.4 arrives with its own dispatch and replaces this view (same name, same
/// `model` argument). It must set `settings.onboarded = true` when set-up finishes or is skipped.
struct Onboarding: View {
    @Bindable var model: AppModel

    var body: some View {
        VStack(spacing: 16) {
            Text("Set Up Surround").textStyle(.title)
            Text("The set-up flow is not built yet.").textStyle(.body)
            Button("Skip Set-up") { model.settings.onboarded = true }.buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

import SwiftUI

/// PLACEHOLDER. The line-up sheet of design §3.5 arrives with its own dispatch and replaces this view (same name, same
/// `model` argument). Until then it only says so and closes.
struct LineUpPanel: View {
    @Bindable var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Line Up Speakers").textStyle(.title2)
            Text("The line-up sheet is not built yet.").textStyle(.body)
            HStack {
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(24)
        .frame(width: 520)
    }
}

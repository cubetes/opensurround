import SwiftUI

@main
enum Launcher {
    static func main() {
        if CommandLine.arguments.contains("--list-devices") {
            listDevices()
            exit(0)
        }
        prepareHostClock()
        SurroundApp.main()
    }

    private static func listDevices() {
        let audio = AudioDevices()
        func line(_ d: AudioDevice, _ channels: Int) -> String {
            "\(d.name) | \(d.uid) | \(channels) | \(d.sampleRate) | \(d.isBluetooth) | \(String(format: "%.2f", d.reportedLatencyMs))"
        }
        for d in audio.outputs() { print("output: " + line(d, d.outputChannels)) }
        for d in audio.inputs() { print("input: " + line(d, d.inputChannels)) }
    }
}

struct SurroundApp: App {
    @State private var model = AppModel()
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        MenuBarExtra("Surround", systemImage: "hifispeaker.2") {
            Toggle("Play on all speakers", isOn: $model.settings.running)
                .accessibilityLabel("Play on all speakers")
            Button("Open room…") {
                NSApp.activate()
                openWindow(id: "room")
            }
            .accessibilityLabel("Open room window")
            Divider()
            Button("Quit") { NSApp.terminate(nil) }
                .accessibilityLabel("Quit Surround")
        }
        roomWindow
    }

    // The Room window must open only from the menu. `Window` + defaultLaunchBehavior needs macOS 15,
    // so use a WindowGroup whose empty external-event match stops it opening at launch (works on 14.2).
    @SceneBuilder private var roomWindow: some Scene {
        WindowGroup("Room", id: "room") { SpeakerListView(model: model) }
            .handlesExternalEvents(matching: [])
    }
}


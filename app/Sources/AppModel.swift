import Foundation
import Observation

@MainActor @Observable
final class AppModel {
    var settings = Settings.load() { didSet { settings.save() } }
    var devices: [AudioDevice] = []
    var message: String?

    @ObservationIgnored private let audio = AudioDevices()

    init() {
        refresh()
        audio.onChange = { [weak self] in
            MainActor.assumeIsolated { self?.refresh() }   // onChange fires on the main queue
        }
    }

    private func refresh() { devices = audio.outputs() }
}

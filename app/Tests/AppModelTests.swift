import Foundation
import Testing
@testable import Surround

@MainActor
struct AppModelTests {
    @Test func modelUnderTestsDoesNotTouchDefaultsOrAudio() {
        #expect(isUnitTestHost)
        let defaults = UserDefaults.standard
        let sentinelKey = "surround-test-sentinel-\(UUID().uuidString)"
        defaults.set("untouched", forKey: sentinelKey)
        defer { defaults.removeObject(forKey: sentinelKey) }
        let savedBefore = defaults.data(forKey: "settings")

        let model = AppModel()
        #expect(model.settings == Settings())
        model.settings.running = true
        if let device = model.devices.first { model.settings.speakers[device.uid] = SpeakerSettings(enabled: true) }

        #expect(!model.isRunning)
        #expect(defaults.data(forKey: "settings") == savedBefore)
        #expect(defaults.string(forKey: sentinelKey) == "untouched")
    }
}

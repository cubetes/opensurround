import Foundation
import Testing
@testable import Surround

struct SettingsTests {
    private func suite() -> UserDefaults {
        let name = "surround-test-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        return d
    }

    @Test func roundTrip() {
        let d = suite()
        var s = Settings()
        s.master = 0.5
        s.running = true
        s.micUID = "mic-1"
        s.speakers["uid-a"] = SpeakerSettings(enabled: true, volume: 0.8, nudgeMs: 3, x: 1, y: -2, width: 0.5,
                                              hasBass: true, measuredLatencyMs: 42, trimDb: -1.5)
        s.save(to: d)
        #expect(Settings.load(from: d) == s)
    }

    @Test func emptyObjectLoadsDefaults() throws {
        let s = try JSONDecoder().decode(Settings.self, from: Data("{}".utf8))
        #expect(s == Settings())
        let sp = try JSONDecoder().decode(SpeakerSettings.self, from: Data("{}".utf8))
        #expect(sp == SpeakerSettings())
        #expect(Settings.load(from: suite()) == Settings())
    }

    @Test func hostNanosIsMonotonic() {
        let a = hostNanos(mach_absolute_time())
        let b = hostNanos(mach_absolute_time())
        #expect(b >= a)
        #expect(a > 0)
    }
}

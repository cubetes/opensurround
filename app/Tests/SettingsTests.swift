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

    @Test func wildStoredValuesAreBoundedAtLoad() throws {
        let json = #"{"nudgeMs":1e30,"volume":-5,"measuredLatencyMs":1e30}"#
        let sp = try JSONDecoder().decode(SpeakerSettings.self, from: Data(json.utf8))
        #expect(sp.nudgeMs == 300 && sp.volume == 0 && sp.measuredLatencyMs == 2000)
        let low = try JSONDecoder().decode(SpeakerSettings.self, from: Data(#"{"nudgeMs":-1e30,"measuredLatencyMs":-3}"#.utf8))
        #expect(low.nudgeMs == -100 && low.measuredLatencyMs == 0)
        let trims = try JSONDecoder().decode([SpeakerSettings].self, from: Data(#"[{"trimDb":5},{"trimDb":-1e30},{"trimDb":-3}]"#.utf8))
        #expect(trims.map(\.trimDb) == [0, -60, -3])
    }

    @Test func planAndUpmixValuesAreBounded() throws {
        #expect(try JSONDecoder().decode(Settings.self, from: Data(#"{"upmixMode":7}"#.utf8)).upmixMode == 2)
        #expect(try JSONDecoder().decode(Settings.self, from: Data(#"{"upmixMode":1}"#.utf8)).upmixMode == 1)
        let s = try JSONDecoder().decode(Settings.self, from: Data(#"{"roomWidth":1e30,"roomDepth":0,"listenerX":-1e30,"surroundLevel":9}"#.utf8))
        #expect(s.roomWidth == 20 && s.roomDepth == 1 && s.listenerX == -10 && s.surroundLevel == 1)
        let sp = try JSONDecoder().decode(SpeakerSettings.self, from: Data(#"{"x":1e30,"width":-1}"#.utf8))
        #expect(sp.x == 10 && sp.width == 0 && !sp.placed)
    }

    private func apps(_ json: String) throws -> [String] {
        try JSONDecoder().decode(Settings.self, from: Data(json.utf8)).captureApps
    }

    @Test func captureAppsRoundTripAndDefaultEmpty() {
        let d = suite()
        var s = Settings()
        #expect(s.captureApps.isEmpty)
        s.captureApps = ["com.spotify.client", "com.apple.Music"]
        s.save(to: d)
        #expect(Settings.load(from: d).captureApps == ["com.spotify.client", "com.apple.Music"])
    }

    @Test func captureAppsDropNonStringsAndKeepTheRest() throws {
        #expect(try apps(#"{"captureApps":["a.b",3,null,{"x":1},["c"],true,"d.e"],"master":0.5}"#) == ["a.b", "d.e"])
        let s = try JSONDecoder().decode(Settings.self, from: Data(#"{"captureApps":["a.b",7],"master":0.5}"#.utf8))
        #expect(s.master == 0.5)
    }

    @Test func wrongTypedCaptureAppsDoNotWipeOtherSettings() throws {
        let s = try JSONDecoder().decode(Settings.self, from: Data(#"{"captureApps":"com.spotify.client","master":0.25}"#.utf8))
        #expect(s.captureApps.isEmpty && s.master == 0.25)
        #expect(try apps(#"{"captureApps":{"a":1}}"#).isEmpty)
    }

    @Test func captureAppsLoseDuplicatesAndEmptyEntries() throws {
        #expect(try apps(#"{"captureApps":["a","b","a","","b","c"]}"#) == ["a", "b", "c"])
    }

    @Test func captureAppsAreCappedAtSixteen() throws {
        let many = (0..<40).map { "\"app.\($0)\"" }.joined(separator: ",")
        let result = try apps(#"{"captureApps":["#.appending(many).appending("]}"))
        #expect(result.count == 16 && result.first == "app.0" && result.last == "app.15")
    }

    @Test func captureAppsDropEntriesLongerThan255() throws {
        let ok = String(repeating: "a", count: 255), long = String(repeating: "a", count: 256)
        #expect(try apps(#"{"captureApps":["\#(long)","\#(ok)","x"]}"#) == [ok, "x"])
    }

    @Test func hostNanosIsMonotonic() {
        let a = hostNanos(mach_absolute_time())
        let b = hostNanos(mach_absolute_time())
        #expect(b >= a)
        #expect(a > 0)
    }

    @Test func hostNanosMatchesTimebase() {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        let ticks: UInt64 = 123_456_789_012
        let expected = Double(ticks) * Double(tb.numer) / Double(tb.denom)
        #expect(abs(Double(hostNanos(ticks)) - expected) <= expected / 1e9 + 1)
        #expect(hostNanos(1_000_000_000_000_000) > 0)   // ~460 days of uptime: no overflow trap
    }
}

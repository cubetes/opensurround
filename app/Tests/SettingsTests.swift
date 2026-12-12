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
                                              hasBass: true, measuredLatencyMs: 42, trimDb: -1.5,
                                              eqDb: [0, 0, -1, -2, -3, -4, -5, -6, -7, -8], measuredLevelDb: -20,
                                              midLevelDb: -22, toneLossDb: -3)
        s.matchTone = false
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

    @Test func toneDefaultsAreFlatAndOn() throws {
        let s = try JSONDecoder().decode(Settings.self, from: Data("{}".utf8))
        #expect(s.matchTone)
        let sp = try JSONDecoder().decode(SpeakerSettings.self, from: Data("{}".utf8))
        #expect(sp.eqDb == [Float](repeating: 0, count: 10) && sp.midLevelDb == nil && sp.toneLossDb == nil && !sp.hasTone)
    }

    @Test func eqIsCleanedAtLoad() throws {
        func eq(_ json: String) throws -> [Float] { try JSONDecoder().decode(SpeakerSettings.self, from: Data(json.utf8)).eqDb }
        let flat = [Float](repeating: 0, count: 10)
        #expect(try eq(#"{"eqDb":[0,-1,-2,-3,-4,-5,-6,-7,-8,-9]}"#) == [0, -1, -2, -3, -4, -5, -6, -7, -8, -9])
        #expect(try eq(#"{"eqDb":[5,-1e30,-2,-3,-4,-5,-6,-7,-8,-13]}"#) == [0, -12, -2, -3, -4, -5, -6, -7, -8, -12])   // clamped
        #expect(try eq(#"{"eqDb":[-1,-2,-3]}"#) == flat)                                  // wrong count: flat
        #expect(try eq(#"{"eqDb":[-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1]}"#) == flat)
        #expect(try eq(#"{"eqDb":"loud"}"#) == flat)                                     // wrong type
        #expect(try eq(#"{"eqDb":[1,2,"x",4,5,6,7,8,9,0]}"#) == flat)                     // wrong element type
        #expect(try eq(#"{"eqDb":null}"#) == flat)
        // Non-finite values (cannot come from JSON, but can come from code) are cleaned too.
        let wild = SpeakerSettings.cleanedEq([.nan, .infinity, -.infinity, 1, -50, -3, 0, -12, -0.5, -11.9])
        #expect(wild == [0, 0, -12, 0, -12, -3, 0, -12, -0.5, -11.9])
    }

    @Test func aWrongTypedToneFieldDoesNotWipeTheOtherSettings() throws {
        let json = #"{"matchTone":"yes","master":0.4,"speakers":{"u":{"enabled":true,"volume":0.5,"eqDb":7,"midLevelDb":"x","toneLossDb":[1],"measuredLevelDb":{}}}}"#
        let s = try JSONDecoder().decode(Settings.self, from: Data(json.utf8))
        #expect(s.matchTone && s.master == 0.4)
        let u = try #require(s.speakers["u"])
        #expect(u.enabled && u.volume == 0.5 && !u.hasTone && u.midLevelDb == nil && u.toneLossDb == nil && u.measuredLevelDb == nil)
        #expect(try JSONDecoder().decode(Settings.self, from: Data(#"{"matchTone":false}"#.utf8)).matchTone == false)
    }

    @Test func toneLevelsAreBounded() throws {
        let sp = try JSONDecoder().decode(SpeakerSettings.self, from: Data(#"{"midLevelDb":1e30,"measuredLevelDb":-1e30,"toneLossDb":5}"#.utf8))
        #expect(sp.midLevelDb == 100 && sp.measuredLevelDb == -200 && sp.toneLossDb == 0)
        let low = try JSONDecoder().decode(SpeakerSettings.self, from: Data(#"{"toneLossDb":-40}"#.utf8))
        #expect(low.toneLossDb == -12)
    }

    @Test func eqCommandLineValueIsValidatedAndClamped() {
        let ok = SpeakerSettings.parseEq("UID-1=0,0,0,0,0,-12,-12,-12,-12,-12")
        #expect(ok?.uid == "UID-1" && ok?.gains == [0, 0, 0, 0, 0, -12, -12, -12, -12, -12])
        #expect(SpeakerSettings.parseEq("a=3,-30,0,0,0,0,0,0,0,0")?.gains == [0, -12, 0, 0, 0, 0, 0, 0, 0, 0])
        #expect(SpeakerSettings.parseEq("a=0,0,0")?.gains == nil)             // wrong count
        #expect(SpeakerSettings.parseEq("a=0,0,0,0,0,0,0,0,0,x") == nil)       // not a number
        #expect(SpeakerSettings.parseEq("a=0,0,0,0,0,0,0,0,0,nan") == nil)     // not finite
        #expect(SpeakerSettings.parseEq("a=0,0,0,0,0,0,0,0,0,") == nil)        // empty value
        #expect(SpeakerSettings.parseEq("no equals sign") == nil)
    }
}

struct SceneSettingsTests {
    private func decode(_ json: String) throws -> Settings { try JSONDecoder().decode(Settings.self, from: Data(json.utf8)) }

    @Test func sceneTable() throws {
        let film = try #require(Scene.film.values), music = try #require(Scene.music.values)
        let game = try #require(Scene.game.values), night = try #require(Scene.night.values)
        #expect(film == SceneValues(upmixMode: 2, surroundLevel: 0.8, dialogue: 0.5, night: 0, wiredOnly: false))
        #expect(music == SceneValues(upmixMode: 2, surroundLevel: 0.5, dialogue: 0, night: 0, wiredOnly: false))
        #expect(game == SceneValues(upmixMode: 1, surroundLevel: 0.6, dialogue: 0, night: 0, wiredOnly: true))   // no centre in Ambience
        #expect(night == SceneValues(upmixMode: 2, surroundLevel: 0.6, dialogue: 0.7, night: 1, wiredOnly: false))
        #expect(Scene.custom.values == nil)
    }

    @Test func choosingWritesTheWholeSetAndCustomIsNotAChoice() {
        var s = Settings()
        s.choose(.game)
        #expect(s.scene == .game && s.sceneValues == Scene.game.values)
        s.choose(.custom)
        #expect(s.scene == .game && s.sceneValues == Scene.game.values)
    }

    @Test func roundTripKeepsTheScene() throws {
        var s = Settings()
        s.choose(.night)
        #expect(try JSONDecoder().decode(Settings.self, from: JSONEncoder().encode(s)) == s)
    }

    @Test func decodingIsTolerantAndBounded() throws {
        #expect(try decode("{}").scene == .music)   // the defaults are the Music scene
        #expect(try decode(#"{"scene":"film"}"#).scene == .film)
        #expect(try decode(#"{"scene":"party"}"#).scene == .custom)
        let wrong = try decode(#"{"master":0.4,"scene":7,"dialogue":"x","night":[1],"wiredOnly":"yes"}"#)
        #expect(wrong.master == 0.4 && wrong.scene == .custom && wrong.dialogue == 0 && wrong.night == 0 && !wrong.wiredOnly)
        let wild = try decode(#"{"dialogue":5,"night":-2,"wiredOnly":true}"#)
        #expect(wild.dialogue == 1 && wild.night == 0 && wild.wiredOnly)
        #expect(try decode(#"{"dialogue":1e999,"night":1e999}"#).night == 0)   // not finite: the default
    }

    @Test func sceneIsInferredFromValuesWhenTheKeyIsMissing() throws {
        #expect(try decode(#"{"upmixMode":2,"surroundLevel":0.8,"dialogue":0.5}"#).scene == .film)
        #expect(try decode(#"{"upmixMode":1,"surroundLevel":0.6,"wiredOnly":true}"#).scene == .game)
        #expect(try decode(#"{"surroundLevel":0.33}"#).scene == .custom)
        #expect(try decode(#"{"surroundLevel":0.33,"scene":"film"}"#).scene == .film)   // a stored name wins
        #expect(Settings().scene == .music && Settings().surroundLevel == 0.5)
    }

    @Test func onboardedIsTrueForAnInstallWithSpeakersTicked() throws {
        #expect(try decode("{}").onboarded == false)
        #expect(try decode(#"{"speakers":{"a":{"enabled":true}}}"#).onboarded)
        #expect(try decode(#"{"speakers":{"a":{"enabled":false}}}"#).onboarded == false)
        #expect(try decode(#"{"speakers":{"a":{"enabled":true}},"onboarded":false}"#).onboarded == false)
        #expect(try decode(#"{"onboarded":true}"#).onboarded)
        #expect(try decode(#"{"onboarded":"yes"}"#).onboarded == false)   // wrong type: the default
    }

    @Test func textScaleAllowsOnlyThreeValues() throws {
        #expect(try decode(#"{"textScale":1.2}"#).textScale == 1.2)
        #expect(try decode(#"{"textScale":1.4}"#).textScale == 1.4)
        #expect(try decode(#"{"textScale":1.3}"#).textScale == 1)
        #expect(try decode(#"{"textScale":"big"}"#).textScale == 1)
        #expect(try decode("{}").textScale == 1)
    }

    @Test func lineUpFactsDecodeBoundedAndRoundTrip() throws {
        let sp = try JSONDecoder().decode(SpeakerSettings.self, from: Data(#"{"name":"Dell","calibratedAt":1e30,"calibratedDistance":99}"#.utf8))
        #expect(sp.name == "Dell" && sp.calibratedDistance == 30 && sp.calibratedAt != nil)
        let bad = try JSONDecoder().decode(SpeakerSettings.self, from: Data(#"{"name":7,"calibratedAt":"x","calibratedDistance":-1e999,"volume":0.5}"#.utf8))
        #expect(bad.name == nil && bad.calibratedAt == nil && bad.calibratedDistance == nil && bad.volume == 0.5)
        #expect(try JSONDecoder().decode(SpeakerSettings.self, from: Data(#"{"name":""}"#.utf8)).name == nil)
        #expect(SpeakerSettings.cleanedName(String(repeating: "a", count: 500))?.count == 200)
        let s = SpeakerSettings(name: "Dell", calibratedAt: Date(timeIntervalSinceReferenceDate: 1000), calibratedDistance: 2.5)
        #expect(try JSONDecoder().decode(SpeakerSettings.self, from: JSONEncoder().encode(s)) == s)
    }

    @Test func staleMeansMovedMoreThanHalfAMetre() {
        let s = SpeakerSettings(x: 0, y: 3, calibratedDistance: 3)
        #expect(!s.isStale(listenerX: 0, listenerY: 0))
        #expect(!s.isStale(listenerX: 0, listenerY: -0.4))   // 3.4 m: 0.4 away from 3
        #expect(s.isStale(listenerX: 0, listenerY: -0.6))
        #expect(s.isStale(listenerX: 0, listenerY: 0.6))
        #expect(!SpeakerSettings(x: 0, y: 9).isStale(listenerX: 0, listenerY: 0))   // never lined up
    }
}

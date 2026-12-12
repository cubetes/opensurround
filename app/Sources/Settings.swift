import Foundation

struct SpeakerSettings: Codable, Equatable {
    var enabled = false
    var volume: Float = 1
    var nudgeMs: Float = 0
    var x: Float = 0
    var y: Float = 2
    var width: Float = 0.3
    var hasBass = false
    var measuredLatencyMs: Float? = nil
    var trimDb: Float? = nil
    var placed = false   // false until the model gives it a first spot on the plan
    // Tone matching, from the last calibration. eqDb: the ten cuts (31.5 Hz ... 16 kHz), 0 = flat.
    var eqDb = SpeakerSettings.flatEq
    var measuredLevelDb: Float? = nil   // the sweep's level; what loudness trims start from
    var midLevelDb: Float? = nil        // mid-band level (250 Hz..4 kHz); nil = unknown
    var toneLossDb: Float? = nil        // how much the cuts lower that mid band (<= 0)
    var name: String? = nil             // the device's last seen name, for its row while it is unplugged
    var calibratedAt: Date? = nil       // when a line-up last measured it
    var calibratedDistance: Float? = nil   // metres from the listener at that moment; a move of more than 0.5 m marks it stale

    /// "Moved since lining up": its distance from `listener` differs from the measured one by more than 0.5 m.
    func isStale(listenerX: Float, listenerY: Float) -> Bool {
        guard let was = calibratedDistance else { return false }
        return abs(hypot(x - listenerX, y - listenerY) - was) > 0.5
    }

    /// Whether a calibration has given this speaker tone data.
    var hasTone: Bool { midLevelDb != nil || eqDb != Self.flatEq }

    static let eqBands = 10
    static let flatEq = [Float](repeating: 0, count: eqBands)

    /// A stored curve cleaned: exactly ten values, each clamped to -12...0 (NaN counts as 0); any other length is flat.
    static func cleanedEq(_ gains: [Float]) -> [Float] {
        gains.count == eqBands ? gains.map { $0.isNaN ? 0 : min(max($0, -12), 0) } : flatEq
    }

    /// `<uid>=g0,g1,...,g9` (ten finite dB values, clamped to -12...0) from the command line; nil if malformed.
    static func parseEq(_ text: String) -> (uid: String, gains: [Float])? {
        guard let eq = text.lastIndex(of: "=") else { return nil }
        let values = text[text.index(after: eq)...].split(separator: ",", omittingEmptySubsequences: false).map { Double($0) }
        guard values.count == eqBands, values.allSatisfy({ $0?.isFinite == true }) else { return nil }
        return (String(text[..<eq]), cleanedEq(values.map { Float(max(min($0!, 0), -12)) }))
    }

    init(enabled: Bool = false, volume: Float = 1, nudgeMs: Float = 0, x: Float = 0, y: Float = 2,
         width: Float = 0.3, hasBass: Bool = false, measuredLatencyMs: Float? = nil, trimDb: Float? = nil, placed: Bool = false,
         eqDb: [Float] = SpeakerSettings.flatEq, measuredLevelDb: Float? = nil, midLevelDb: Float? = nil, toneLossDb: Float? = nil,
         name: String? = nil, calibratedAt: Date? = nil, calibratedDistance: Float? = nil) {
        self.name = name; self.calibratedAt = calibratedAt; self.calibratedDistance = calibratedDistance
        self.eqDb = Self.cleanedEq(eqDb); self.measuredLevelDb = measuredLevelDb; self.midLevelDb = midLevelDb
        self.toneLossDb = toneLossDb
        self.enabled = enabled; self.volume = volume; self.nudgeMs = nudgeMs; self.x = x; self.y = y
        self.width = width; self.hasBass = hasBass; self.measuredLatencyMs = measuredLatencyMs; self.trimDb = trimDb
        self.placed = placed
    }

    fileprivate static func bounded(_ v: Float?, _ range: ClosedRange<Float>, default d: Float?) -> Float? {
        guard let v else { return d }
        return v.isFinite ? min(max(v, range.lowerBound), range.upperBound) : d
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        // Stored values are bounded here so no view or sum downstream sees a wild number.
        volume = Self.bounded(try c.decodeIfPresent(Float.self, forKey: .volume), 0...1, default: 1) ?? 1
        nudgeMs = Self.bounded(try c.decodeIfPresent(Float.self, forKey: .nudgeMs), -100...300, default: 0) ?? 0
        x = Self.bounded(try c.decodeIfPresent(Float.self, forKey: .x), -10...10, default: 0) ?? 0   // room is at most 20 m
        y = Self.bounded(try c.decodeIfPresent(Float.self, forKey: .y), -10...10, default: 2) ?? 2
        width = Self.bounded(try c.decodeIfPresent(Float.self, forKey: .width), 0...3, default: 0.3) ?? 0.3
        hasBass = try c.decodeIfPresent(Bool.self, forKey: .hasBass) ?? false
        measuredLatencyMs = Self.bounded(try c.decodeIfPresent(Float.self, forKey: .measuredLatencyMs), 0...2000, default: nil)
        trimDb = Self.bounded(try c.decodeIfPresent(Float.self, forKey: .trimDb), -60...0, default: nil)
        placed = (try? c.decodeIfPresent(Bool.self, forKey: .placed)) ?? false   // a wrong type must not wipe the file
        // Tone fields: a wrong type loses only that field.
        eqDb = Self.cleanedEq((try? c.decodeIfPresent([Float].self, forKey: .eqDb)) ?? [])
        measuredLevelDb = Self.bounded((try? c.decodeIfPresent(Float.self, forKey: .measuredLevelDb)) ?? nil, -200...100, default: nil)
        midLevelDb = Self.bounded((try? c.decodeIfPresent(Float.self, forKey: .midLevelDb)) ?? nil, -200...100, default: nil)
        toneLossDb = Self.bounded((try? c.decodeIfPresent(Float.self, forKey: .toneLossDb)) ?? nil, -12...0, default: nil)
        // Line-up facts: a wrong type or a wild number loses only that field.
        name = Self.cleanedName((try? c.decodeIfPresent(String.self, forKey: .name)) ?? nil)
        calibratedAt = Self.bounded((try? c.decodeIfPresent(Double.self, forKey: .calibratedAt)) ?? nil, 0...5e9).map(Date.init(timeIntervalSinceReferenceDate:))
        calibratedDistance = Self.bounded((try? c.decodeIfPresent(Float.self, forKey: .calibratedDistance)) ?? nil, 0...30, default: nil)
    }

    static let maxNameLength = 200

    /// A stored device name: non-empty, at most 200 characters.
    static func cleanedName(_ name: String?) -> String? {
        guard let name, !name.isEmpty else { return nil }
        return String(name.prefix(maxNameLength))
    }

    private static func bounded(_ v: Double?, _ range: ClosedRange<Double>) -> Double? {
        guard let v, v.isFinite else { return nil }
        return min(max(v, range.lowerBound), range.upperBound)
    }
}

struct Settings: Codable, Equatable {
    var speakers: [String: SpeakerSettings] = [:]   // key: device UID
    var listenerX: Float = 0
    var listenerY: Float = 0
    var roomWidth: Float = 4
    var roomDepth: Float = 4
    var master: Float = 1
    var surroundLevel: Float = 0.5
    var upmixMode = 2   // 0 Stereo, 1 Ambience, 2 3D
    var micUID: String? = nil
    var running = false
    var captureApps: [String] = []   // bundle ids whose sound is played; empty = everything
    var matchTone = true             // apply each speaker's tone correction from the last calibration
    var scene = Scene.music          // the scene last chosen; custom once any of its values is changed by hand (the defaults are Music)
    var dialogue: Float = 0          // "Clearer voices", 0...1
    var night: Float = 0             // Night mode amount, 0...1
    var wiredOnly = false            // Bluetooth and AirPlay speakers are paused
    var onboarded = false            // first-run set-up finished or skipped
    var textScale = 1.0              // 1.0 Standard, 1.2 Large, 1.4 Largest

    static let textScales = [1.0, 1.2, 1.4]

    /// The five values a scene sets.
    var sceneValues: SceneValues {
        SceneValues(upmixMode: upmixMode, surroundLevel: surroundLevel, dialogue: dialogue, night: night, wiredOnly: wiredOnly)
    }

    /// Picking a scene writes its whole value set at once. `custom` is a label, not a choice.
    mutating func choose(_ scene: Scene) {
        guard let v = scene.values else { return }
        upmixMode = v.upmixMode; surroundLevel = v.surroundLevel; dialogue = v.dialogue; night = v.night; wiredOnly = v.wiredOnly
        self.scene = scene
    }

    init() {}

    static let maxCaptureApps = 16, maxBundleIDLength = 255

    /// A stored list reduced to valid ids: strings only, non-empty, at most 255 characters, no repeats, first 16.
    static func cleanedApps(_ apps: [String?]) -> [String] {
        var seen = Set<String>(), result: [String] = []
        for id in apps.compactMap({ $0 }) where !id.isEmpty && id.count <= maxBundleIDLength && seen.insert(id).inserted {
            result.append(id)
            if result.count == maxCaptureApps { break }
        }
        return result
    }

    private struct LossyString: Decodable {
        let value: String?
        init(from decoder: Decoder) throws { value = try? decoder.singleValueContainer().decode(String.self) }
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        speakers = try c.decodeIfPresent([String: SpeakerSettings].self, forKey: .speakers) ?? [:]
        listenerX = SpeakerSettings.bounded(try c.decodeIfPresent(Float.self, forKey: .listenerX), -10...10, default: 0) ?? 0
        listenerY = SpeakerSettings.bounded(try c.decodeIfPresent(Float.self, forKey: .listenerY), -10...10, default: 0) ?? 0
        roomWidth = SpeakerSettings.bounded(try c.decodeIfPresent(Float.self, forKey: .roomWidth), 1...20, default: 4) ?? 4
        roomDepth = SpeakerSettings.bounded(try c.decodeIfPresent(Float.self, forKey: .roomDepth), 1...20, default: 4) ?? 4
        master = SpeakerSettings.bounded(try c.decodeIfPresent(Float.self, forKey: .master), 0...1, default: 1) ?? 1
        surroundLevel = SpeakerSettings.bounded(try c.decodeIfPresent(Float.self, forKey: .surroundLevel), 0...1, default: 0.5) ?? 0.5
        let mode = (try? c.decodeIfPresent(Int.self, forKey: .upmixMode)) ?? 2   // a wrong type must not wipe the file
        upmixMode = (0...2).contains(mode) ? mode : 2
        micUID = try c.decodeIfPresent(String.self, forKey: .micUID)
        running = try c.decodeIfPresent(Bool.self, forKey: .running) ?? false
        // A wrong-typed list, or entry, must not wipe the file.
        captureApps = Self.cleanedApps(((try? c.decodeIfPresent([LossyString].self, forKey: .captureApps)) ?? nil)?.map(\.value) ?? [])
        matchTone = (try? c.decodeIfPresent(Bool.self, forKey: .matchTone)) ?? true
        // Scene fields: a wrong type or an unknown name loses only that field.
        scene = ((try? c.decodeIfPresent(String.self, forKey: .scene)) ?? nil).flatMap(Scene.init(rawValue:)) ?? .custom
        dialogue = SpeakerSettings.bounded((try? c.decodeIfPresent(Float.self, forKey: .dialogue)) ?? nil, 0...1, default: 0) ?? 0
        night = SpeakerSettings.bounded((try? c.decodeIfPresent(Float.self, forKey: .night)) ?? nil, 0...1, default: 0) ?? 0
        wiredOnly = (try? c.decodeIfPresent(Bool.self, forKey: .wiredOnly)) ?? false
        if !c.contains(.scene) { scene = Scene.inferred(from: sceneValues) }   // a file from before scenes
        // An install that already has speakers ticked has been set up.
        onboarded = (try? c.decodeIfPresent(Bool.self, forKey: .onboarded)) ?? speakers.values.contains(where: \.enabled)
        let scale = (try? c.decodeIfPresent(Double.self, forKey: .textScale)) ?? 1
        textScale = Self.textScales.contains(scale) ? scale : 1
        fitToRoom()
    }

    /// Pulls the listener and every speaker inside the room (origin at its centre).
    mutating func fitToRoom() {
        let (hw, hd) = (roomWidth / 2, roomDepth / 2)
        listenerX = min(max(listenerX, -hw), hw)
        listenerY = min(max(listenerY, -hd), hd)
        speakers = speakers.mapValues {
            var sp = $0
            sp.x = min(max(sp.x, -hw), hw)
            sp.y = min(max(sp.y, -hd), hd)
            return sp
        }
    }

    private static let key = "settings"

    static func load(from defaults: UserDefaults = .standard) -> Settings {
        guard let data = defaults.data(forKey: key),
              let s = try? JSONDecoder().decode(Settings.self, from: data) else { return Settings() }
        return s
    }

    func save(to defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Settings.key) }
    }
}

private let timebase: mach_timebase_info_data_t = {
    var tb = mach_timebase_info_data_t()
    mach_timebase_info(&tb)
    return tb
}()

/// Call once on the main thread at launch so the lazy global is built before any audio callback uses it.
func prepareHostClock() { _ = timebase }

/// Mach ticks to nanoseconds. No allocation or locks once prepared.
func hostNanos(_ hostTime: UInt64) -> UInt64 {
    // 128-bit intermediate avoids overflow of ticks x numer
    let (hi, lo) = hostTime.multipliedFullWidth(by: UInt64(timebase.numer))
    return UInt64(timebase.denom).dividingFullWidth((hi, lo)).quotient
}

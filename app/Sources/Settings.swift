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

    init(enabled: Bool = false, volume: Float = 1, nudgeMs: Float = 0, x: Float = 0, y: Float = 2,
         width: Float = 0.3, hasBass: Bool = false, measuredLatencyMs: Float? = nil, trimDb: Float? = nil, placed: Bool = false) {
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
    }
}

struct Settings: Codable, Equatable {
    var speakers: [String: SpeakerSettings] = [:]   // key: device UID
    var listenerX: Float = 0
    var listenerY: Float = 0
    var roomWidth: Float = 4
    var roomDepth: Float = 4
    var master: Float = 1
    var surroundLevel: Float = 0.7
    var upmixMode = 2   // 0 Stereo, 1 Ambience, 2 3D
    var micUID: String? = nil
    var running = false
    var captureApps: [String] = []   // bundle ids whose sound is played; empty = everything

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
        surroundLevel = SpeakerSettings.bounded(try c.decodeIfPresent(Float.self, forKey: .surroundLevel), 0...1, default: 0.7) ?? 0.7
        let mode = (try? c.decodeIfPresent(Int.self, forKey: .upmixMode)) ?? 2   // a wrong type must not wipe the file
        upmixMode = (0...2).contains(mode) ? mode : 2
        micUID = try c.decodeIfPresent(String.self, forKey: .micUID)
        running = try c.decodeIfPresent(Bool.self, forKey: .running) ?? false
        // A wrong-typed list, or entry, must not wipe the file.
        captureApps = Self.cleanedApps(((try? c.decodeIfPresent([LossyString].self, forKey: .captureApps)) ?? nil)?.map(\.value) ?? [])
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

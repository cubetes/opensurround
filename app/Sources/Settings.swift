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

    init(enabled: Bool = false, volume: Float = 1, nudgeMs: Float = 0, x: Float = 0, y: Float = 2,
         width: Float = 0.3, hasBass: Bool = false, measuredLatencyMs: Float? = nil, trimDb: Float? = nil) {
        self.enabled = enabled; self.volume = volume; self.nudgeMs = nudgeMs; self.x = x; self.y = y
        self.width = width; self.hasBass = hasBass; self.measuredLatencyMs = measuredLatencyMs; self.trimDb = trimDb
    }

    private static func bounded(_ v: Float?, _ range: ClosedRange<Float>, default d: Float?) -> Float? {
        guard let v else { return d }
        return v.isFinite ? min(max(v, range.lowerBound), range.upperBound) : d
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        // Stored values are bounded here so no view or sum downstream sees a wild number.
        volume = Self.bounded(try c.decodeIfPresent(Float.self, forKey: .volume), 0...1, default: 1) ?? 1
        nudgeMs = Self.bounded(try c.decodeIfPresent(Float.self, forKey: .nudgeMs), -100...300, default: 0) ?? 0
        x = try c.decodeIfPresent(Float.self, forKey: .x) ?? 0
        y = try c.decodeIfPresent(Float.self, forKey: .y) ?? 2
        width = try c.decodeIfPresent(Float.self, forKey: .width) ?? 0.3
        hasBass = try c.decodeIfPresent(Bool.self, forKey: .hasBass) ?? false
        measuredLatencyMs = Self.bounded(try c.decodeIfPresent(Float.self, forKey: .measuredLatencyMs), 0...2000, default: nil)
        trimDb = Self.bounded(try c.decodeIfPresent(Float.self, forKey: .trimDb), -60...0, default: nil)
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
    var micUID: String? = nil
    var running = false

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        speakers = try c.decodeIfPresent([String: SpeakerSettings].self, forKey: .speakers) ?? [:]
        listenerX = try c.decodeIfPresent(Float.self, forKey: .listenerX) ?? 0
        listenerY = try c.decodeIfPresent(Float.self, forKey: .listenerY) ?? 0
        roomWidth = try c.decodeIfPresent(Float.self, forKey: .roomWidth) ?? 4
        roomDepth = try c.decodeIfPresent(Float.self, forKey: .roomDepth) ?? 4
        master = try c.decodeIfPresent(Float.self, forKey: .master) ?? 1
        surroundLevel = try c.decodeIfPresent(Float.self, forKey: .surroundLevel) ?? 0.7
        micUID = try c.decodeIfPresent(String.self, forKey: .micUID)
        running = try c.decodeIfPresent(Bool.self, forKey: .running) ?? false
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

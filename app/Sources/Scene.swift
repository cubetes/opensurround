import Foundation

/// A named bundle of settings chosen with one click. `custom` is only a label: it means the values were changed by hand.
enum Scene: String, Codable, CaseIterable {
    case film, music, game, night, custom
}

struct SceneValues: Equatable {
    var upmixMode: Int        // 0 Stereo, 1 Ambience, 2 3D
    var surroundLevel: Float
    var dialogue: Float       // "Clearer voices"
    var night: Float
    var wiredOnly: Bool       // Bluetooth and AirPlay speakers are paused: wireless adds delay
}

extension Scene {
    /// nil for custom.
    var values: SceneValues? {
        switch self {
        case .film: SceneValues(upmixMode: 2, surroundLevel: 0.8, dialogue: 0.5, night: 0, wiredOnly: false)
        case .music: SceneValues(upmixMode: 2, surroundLevel: 0.5, dialogue: 0, night: 0, wiredOnly: false)
        // Dialogue 0: Game uses Ambience, which leaves the centre empty, so a lift would only make everything quieter.
        case .game: SceneValues(upmixMode: 1, surroundLevel: 0.6, dialogue: 0, night: 0, wiredOnly: true)
        case .night: SceneValues(upmixMode: 2, surroundLevel: 0.6, dialogue: 0.7, night: 1, wiredOnly: false)
        case .custom: nil
        }
    }

    var title: String { rawValue.capitalized }

    /// The one-line helper under the scene picker (design §3.2.2).
    var helper: String {
        switch self {
        case .film: "Clearer voices and full surround."
        case .music: "Wide, natural sound with gentle surround."
        case .game: "Wired speakers only, so sound is less late."
        case .night: "Evens out loud moments and softens bass."
        case .custom: "Your own settings. Pick a scene to reset them."
        }
    }

    var symbol: String {
        switch self {
        case .film: "film"
        case .music: "music.note"
        case .game: "gamecontroller.fill"
        case .night: "moon.fill"
        case .custom: "slider.horizontal.3"
        }
    }
}

extension Scene {
    /// The scene whose values these are, else custom.
    static func inferred(from values: SceneValues) -> Scene {
        allCases.first { $0.values == values } ?? .custom
    }
}

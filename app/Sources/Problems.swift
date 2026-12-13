import Foundation

/// How bad a problem is: error and warning get a coloured glyph and an announcement, info a plain one.
enum Severity: Equatable { case error, warning, info }

/// What a banner's button does.
enum ProblemButton: Equatable {
    case tryAgain, wiredOnly, openRoom, openCaptureSettings, openMicSettings, dismiss, lineUpAgain, lineUp

    var title: String {
        switch self {
        case .tryAgain: "Try Again"
        case .wiredOnly: "Wired Speakers Only"
        case .openRoom: "Open Room…"
        case .openCaptureSettings, .openMicSettings: "Open System Settings"
        case .dismiss: "OK"
        case .lineUpAgain: "Line Up Again"
        case .lineUp: "Line Up Speakers…"
        }
    }
}

/// One thing the user should know about. `Problems.problems(from:)` lists them in the order of the design's table;
/// the first one a window shows is the banner.
enum Problem: Equatable {
    enum NoSpeakerReason: Equatable { case nothingTicked, allAbsent, wiredNeeded, wiredOnly }

    case startFailed(String)
    case noSpeaker(NoSpeakerReason)
    case captureSilent
    case lost(String)                // device UID
    case stuttering(String, Int)     // device UID, dropouts in the last minute
    case notHeard([String])
    case micBlocked
    case moved([String])
    case noRear
    case guessing
    case notice(String)              // a model message that has no case of its own, e.g. "Waiting for Spotify to play."

    /// Stable key for "dismissed until it goes and comes back".
    var id: String {
        switch self {
        case .startFailed(let t), .notice(let t): "text:\(t)"
        case .noSpeaker(let r): "noSpeaker:\(r)"
        case .captureSilent: "captureSilent"
        case .lost(let u): "lost:\(u)"
        case .stuttering(let u, _): "stuttering:\(u)"
        case .notHeard(let u): "notHeard:\(u.joined(separator: ","))"
        case .micBlocked: "micBlocked"
        case .moved(let u): "moved:\(u.joined(separator: ","))"
        case .noRear: "noRear"
        case .guessing: "guessing"
        }
    }

    var severity: Severity {
        switch self {
        case .startFailed, .noSpeaker, .captureSilent: .error
        case .lost, .stuttering, .notHeard, .micBlocked: .warning
        case .moved, .noRear, .guessing, .notice: .info
        }
    }

    /// Whether the popover (and so the menu bar icon) shows it. The rest appear in the Room window only.
    var inPopover: Bool {
        switch self {
        case .startFailed, .noSpeaker, .captureSilent, .lost, .stuttering, .notice: true
        case .notHeard, .micBlocked, .moved, .noRear, .guessing: false
        }
    }

    /// Whether the menu bar icon turns into the problem symbol.
    var marksMenuBar: Bool { inPopover && severity != .info }

    struct Copy: Equatable {
        var title: String
        var body: String?
        var button: ProblemButton?
    }

    /// The words. `name` turns a device UID into its name; `wireless` says whether a speaker is Bluetooth or AirPlay.
    func copy(popover: Bool, name: (String) -> String, wireless: (String) -> Bool) -> Copy {
        switch self {
        case .startFailed(let text):
            return Copy(title: "OpenSurround couldn’t start", body: text, button: .tryAgain)
        case .noSpeaker(.nothingTicked):
            return Copy(title: "No speakers chosen",
                        body: popover ? "Tick at least one speaker in the Room window." : "Tick at least one speaker in the list.",
                        button: popover ? .openRoom : nil)
        case .noSpeaker(.allAbsent):
            return Copy(title: "No speakers playing", body: AppModel.disconnectedMessage, button: nil)
        case .noSpeaker(.wiredNeeded):
            return Copy(title: "No speakers playing", body: AppModel.wiredNeededMessage, button: nil)
        case .noSpeaker(.wiredOnly):
            return Copy(title: "No speakers playing", body: AppModel.wiredOnlyMessage, button: nil)
        case .captureSilent:
            return Copy(title: "No sound is reaching OpenSurround",
                        body: AppModel.captureHint,
                        button: .openCaptureSettings)
        case .lost(let uid):
            return Copy(title: "\(name(uid)) disconnected",
                        body: "The other speakers keep playing. It rejoins by itself when it’s back.", button: .dismiss)
        case .stuttering(let uid, let n):
            return wireless(uid)
                ? Copy(title: "\(name(uid)) is stuttering",
                       body: "It had \(n) dropouts in the last minute. Move it closer to the Mac, or play only through wired speakers for now.",
                       button: .wiredOnly)
                : Copy(title: "\(name(uid)) is stuttering",
                       body: "It had \(n) dropouts in the last minute. Your Mac may be busy. Closing heavy apps can help.", button: nil)
        case .notHeard(let uids):
            return uids.count == 1
                ? Copy(title: "Couldn’t hear \(name(uids[0]))",
                       body: "Turn it up, or move the microphone closer, then line up again. It keeps its old timing.", button: .lineUpAgain)
                : Copy(title: "Couldn’t hear \(uids.count) speakers",
                       body: "\(Problems.list(uids.map(name))). Turn them up, or move the microphone closer, then line up again. They keep their old timing.",
                       button: .lineUpAgain)
        case .micBlocked:
            return Copy(title: "OpenSurround can’t use the microphone",
                        body: AppModel.micHint,
                        button: .openMicSettings)
        case .moved(let uids):
            return Copy(title: "Line up again after moving speakers",
                        body: "You moved \(Problems.list(uids.map(name))) since lining up. Lining up again keeps the loudness balanced.",
                        button: .lineUpAgain)
        case .noRear:
            return Copy(title: "No speakers behind you",
                        body: "Surround effects are off. Drag a speaker behind the arrow to turn them on.", button: nil)
        case .guessing:
            return Copy(title: "Timing is the Mac’s guess",
                        body: "Line up your speakers so they play at exactly the same moment.", button: .lineUp)
        case .notice(let text):
            return Copy(title: text, body: nil, button: nil)
        }
    }
}

/// Why a line-up ended badly. Keeps the error case so the sheet can show its own title, glyph and button (design §3.5.5).
enum CalibrationFailure: Equatable {
    case micNotAllowed, silentMicrophone, droppedAudio, noUsableAudio, lateFeed, noMicrophone
    case deviceGone(String)   // the speaker's name
    case notLinedUp(String)   // the names of playing speakers with no measured delay: a sync check needs one for each
    case other(String)        // the error's own text

    struct Copy: Equatable { var symbol: String; var title: String; var body: String; var button: ProblemButton? }

    /// `microphone` is the chosen microphone's name: `MicInput` reports its own disappearance by name, a speaker by UID.
    init(_ error: Error, name: (String) -> String, microphone: String? = nil) {
        switch error {
        case CalibrationError.silentMicrophone: self = .silentMicrophone
        case CalibrationError.droppedAudio: self = .droppedAudio
        case CalibrationError.noUsableAudio: self = .noUsableAudio
        case CalibrationError.lateFeed: self = .lateFeed
        case AudioError.deviceGone(let id) where id == microphone: self = .noMicrophone
        case AudioError.deviceGone(let uid): self = .deviceGone(name(uid))
        default: self = .other(error.localizedDescription)
        }
    }

    var copy: Copy {
        switch self {
        case .micNotAllowed:
            Copy(symbol: "mic.slash.fill", title: "OpenSurround can’t use the microphone", body: AppModel.micHint, button: .openMicSettings)
        case .silentMicrophone:
            Copy(symbol: "mic.slash.fill", title: "The microphone heard only silence", body: CalibrationError.silentMicrophone.localizedDescription, button: .openMicSettings)
        case .droppedAudio:
            Copy(symbol: "exclamationmark.triangle.fill", title: "The microphone missed some sound", body: CalibrationError.droppedAudio.localizedDescription, button: .tryAgain)
        case .noUsableAudio:
            Copy(symbol: "exclamationmark.triangle.fill", title: "The microphone gave no usable sound", body: CalibrationError.noUsableAudio.localizedDescription, button: .tryAgain)
        case .lateFeed:
            Copy(symbol: "exclamationmark.triangle.fill", title: "Your Mac was too busy", body: CalibrationError.lateFeed.localizedDescription, button: .tryAgain)
        case .deviceGone(let name):
            Copy(symbol: "exclamationmark.triangle.fill", title: "\(name) disconnected while lining up",
                 body: "Results for the other speakers are kept. Reconnect it and line up again.", button: .tryAgain)
        case .noMicrophone:
            Copy(symbol: "mic.slash.fill", title: "No microphone found", body: "Connect a microphone, or bring your iPhone near the Mac.", button: nil)
        case .notLinedUp(let names):
            Copy(symbol: "exclamationmark.triangle.fill", title: "Line up \(names) first",
                 body: "Sync is only checked for speakers that have been lined up.", button: .lineUpAgain)
        case .other(let text):
            Copy(symbol: "exclamationmark.octagon.fill", title: "Lining up didn’t finish", body: text, button: .tryAgain)
        }
    }
}

/// How a line-up ended.
enum LineUpOutcome: Equatable {
    case finished, stopped
    case failed(CalibrationFailure)
}

/// What a sync check found. `worst` is the speaker furthest from the median arrival.
struct SyncCheck: Equatable {
    var passed: Bool
    var maxOffsetMs: Double?
    var worstUID: String?
    var worstOffsetMs: Double?
    var unheard: [String]
    var at: Date

    init(passed: Bool, maxOffsetMs: Double?, worstUID: String?, worstOffsetMs: Double?, unheard: [String], at: Date) {
        self.passed = passed; self.maxOffsetMs = maxOffsetMs; self.worstUID = worstUID
        self.worstOffsetMs = worstOffsetMs; self.unheard = unheard; self.at = at
    }

    init(_ report: SelfTestReport, at: Date) {
        let means = report.speakers.compactMap { s in s.meanOffsetMs.map { (uid: s.uid, mean: $0) } }
        let sorted = means.map(\.mean).sorted()
        let median = sorted.isEmpty ? 0 : sorted.count % 2 == 1 ? sorted[sorted.count / 2] : (sorted[sorted.count / 2 - 1] + sorted[sorted.count / 2]) / 2
        let worst = means.max { abs($0.mean - median) < abs($1.mean - median) }
        self.init(passed: report.passed, maxOffsetMs: report.maxMutualOffsetMs, worstUID: worst?.uid,
                  worstOffsetMs: worst.map { abs($0.mean - median) }, unheard: report.speakers.filter { $0.heard == 0 }.map(\.uid), at: at)
    }
}

/// Pure rules behind the interface: problems, wording of places and roles, meter mapping.
enum Problems {
    /// Everything `problems(from:)` needs, already read from the model.
    struct Inputs {
        var running = false
        var startFailure: String?
        var noSpeaker: Problem.NoSpeakerReason?
        var captureSilent = false
        var lost: [String] = []
        var stuttering: [String: Int] = [:]   // speakers past the stutter rule, with their dropouts in the last minute
        var notHeard: [String] = []
        var micBlocked = false
        var moved: [String] = []
        var noRear = false
        var guessing = false
        var notice: String?
    }

    /// In the order of the design's table. Live problems exist only while Surround is on; the others describe the last line-up.
    static func problems(from i: Inputs) -> [Problem] {
        var list: [Problem] = []
        if i.running {
            if let text = i.startFailure { list.append(.startFailed(text)) }
            if let reason = i.noSpeaker { list.append(.noSpeaker(reason)) }
            if i.captureSilent { list.append(.captureSilent) }
            list += i.lost.sorted().map { .lost($0) }
            list += i.stuttering.sorted { ($1.value, $0.key) < ($0.value, $1.key) }.map { .stuttering($0.key, $0.value) }
        }
        if !i.notHeard.isEmpty { list.append(.notHeard(i.notHeard.sorted())) }
        if i.micBlocked { list.append(.micBlocked) }
        if !i.moved.isEmpty { list.append(.moved(i.moved.sorted())) }
        if i.running {
            if i.noRear { list.append(.noRear) }
            if i.guessing { list.append(.guessing) }
            if let text = i.notice { list.append(.notice(text)) }
        }
        return list
    }

    /// The menu bar icon: off, on, or the problem symbol.
    static func menuBarSymbol(running: Bool, problems: [Problem]) -> String {
        !running ? "hifispeaker.2" : problems.contains(where: \.marksMenuBar) ? "speaker.badge.exclamationmark.fill" : "hifispeaker.2.fill"
    }

    /// Bed channels a speaker mainly carries from its steering matrix (12 floats: left driver's six bed gains, then the right's):
    /// those with gain of 0.35 or more on either driver, strongest (most power on the speaker) first. The bass channel (3) only for a
    /// speaker with bass. Power, not one driver's gain: a channel the steering snaps to a speaker is split 0.7071 on each driver.
    static func roles(matrix m: [Float], hasBass: Bool) -> [Int] {
        guard m.count == 12 else { return [] }
        return (0..<6).map { (c: $0, g: max(m[$0], m[6 + $0]), p: hypot(m[$0], m[6 + $0])) }
            .filter { $0.g >= 0.35 && ($0.c != 3 || hasBass) }
            .sorted { ($1.p, $0.c) < ($0.p, $1.c) }.map(\.c)
    }

    /// "A", "A and B", "A, B and C".
    static func list(_ names: [String]) -> String {
        names.count < 2 ? names.first ?? "" : names.dropLast().joined(separator: ", ") + " and " + names.last!
    }

    static let stutterAt = 3

    /// A speaker stutters from 3 dropouts in the last minute and stops only when the count is back to 0.
    static func stutterers(previous: Set<String>, counts: [String: Int]) -> [String: Int] {
        counts.filter { $0.value >= stutterAt || (previous.contains($0.key) && $0.value > 0) }
    }

    /// Dropouts in the last minute from per-second samples of the running total (the newest last, at most 61 kept).
    static func dropoutsInLastMinute(_ totals: [UInt64]) -> Int {
        guard let first = totals.suffix(61).first, let last = totals.last else { return 0 }
        return Int(last &- min(first, last))
    }

    /// Meter position 0...1 from a block's peak: -50 dB or less is empty, 0 dB is full.
    static func meterFraction(peak: Float) -> Float {
        guard peak.isFinite, peak > 0 else { return 0 }
        return min(max((20 * log10f(peak) + 50) / 50, 0), 1)
    }

    /// The meter's hold at 15 Hz (design §6.3): instant rise, then 0.858 a step, which is 20 dB a second.
    static func held(peak: Float, previous: Float) -> Float { max(peak, previous * 0.858) }

    // MARK: popover words

    /// The popover's status line (design §3.2.1): the first condition that matches.
    static func statusLine(running: Bool, liningUp: Bool, file: String?, playing: Int, linedUp: Bool) -> String {
        if !running { return "Off — your Mac plays sound as usual." }
        if liningUp { return "Lining up speakers…" }
        if let file { return "Playing “\(file)”" }
        if playing == 0 { return "On, but no speaker is playing" }
        return "Playing on \(playing) speaker\(playing == 1 ? "" : "s") · " + (linedUp ? "Lined up" : "Timing is the Mac’s guess")
    }

    /// The menu bar icon's VoiceOver label (design §3.1). `attention` is the title of the problem that marks the icon.
    static func menuBarLabel(running: Bool, playing: Int, attention: String?) -> String {
        if !running { return "OpenSurround, off" }
        if let attention { return "OpenSurround, needs attention: \(attention)" }
        return playing == 0 ? "OpenSurround, on" : "OpenSurround, on, playing on \(playing) speaker\(playing == 1 ? "" : "s")"
    }

    /// The "Sound from" row's value (design §3.7): nothing chosen is everything.
    static func sourceText(_ names: [String]) -> String {
        guard let first = names.first else { return "Everything" }
        return names.count == 1 ? first : "\(first) and \(names.count - 1) more"
    }

    /// A speaker row's VoiceOver value (design §5.6). A playing speaker with no sound says so.
    static func rowValue(_ state: SpeakerState, playing: Bool, silent: Bool) -> String {
        switch state {
        case .stuttering(let n): return "Stuttering, \(n) dropouts in the last minute"
        case .measured, .guess:
            guard playing else { return state.words }
            return silent ? "Silent" : "Playing, " + (state == .measured ? "lined up" : state.words)
        default: return state.words
        }
    }

    // MARK: where and what

    private static func metres(_ v: Float) -> String { String(format: "%.1f", v) }

    /// "1.3 m ahead, 0.4 m left" from the listener's position (+x right, +y ahead). The readout puts left/right first and joins with " · ".
    static func whereText(dx: Float, dy: Float, readout: Bool = false) -> String {
        let ahead = dy > 0.05 ? "\(metres(dy)) m ahead" : dy < -0.05 ? "\(metres(-dy)) m behind you" : nil
        let side = dx > 0.05 ? "\(metres(dx)) m right" : dx < -0.05 ? "\(metres(-dx)) m left" : nil
        switch (ahead, side) {
        case (nil, nil): return "Right where you sit"
        case (let a?, nil): return a.replacingOccurrences(of: " m ", with: " m straight ")
        case (nil, let s?): return s
        case (let a?, let s?): return readout ? "\(s) · \(a)" : "\(a), \(s)"
        }
    }

    /// For VoiceOver on the listener: relative to the room's centre.
    static func listenerText(x: Float, y: Float) -> String {
        let ahead = y > 0.05 ? "\(metres(y)) metres ahead of it" : y < -0.05 ? "\(metres(-y)) metres behind it" : nil
        let side = x > 0.05 ? "\(metres(x)) metres right of the room’s centre" : x < -0.05 ? "\(metres(-x)) metres left of the room’s centre" : nil
        return [side, ahead].compactMap { $0 }.joined(separator: ", ").nonEmpty ?? "At the room’s centre"
    }

    private static let channelNames = ["front left", "front right", "centre", "deep bass", "surround left", "surround right"]

    /// Names for bed channels (0 L, 1 R, 2 C, 3 LFE, 4 Ls, 5 Rs), in order, deep bass last: it is a box ticked, not a place.
    /// In Stereo only left and right exist.
    static func roleNames(_ channels: [Int], stereo: Bool) -> [String] {
        guard stereo else { return (channels.filter { $0 != 3 } + channels.filter { $0 == 3 }).compactMap { channelNames.indices.contains($0) ? channelNames[$0] : nil } }
        let l = channels.contains(0), r = channels.contains(1)
        return l && r ? ["left and right"] : l ? ["left"] : r ? ["right"] : []
    }

    private static func capitalised(_ s: String) -> String { s.prefix(1).uppercased() + s.dropFirst() }

    /// "Front left, centre, deep bass": up to three names, the first capitalised, deep bass kept when it is played. "—" for none.
    static func rolesText(_ channels: [Int], stereo: Bool) -> String {
        let all = roleNames(channels, stereo: stereo), bass = all.contains("deep bass")
        let names = Array(all.filter { $0 != "deep bass" }.prefix(bass ? 2 : 3)) + (bass ? ["deep bass"] : [])
        guard let first = names.first else { return "—" }
        return ([capitalised(first)] + names.dropFirst()).joined(separator: ", ")
    }

    /// A marker's one role line: its strongest place ("Front left"), never deep bass unless that is all it plays; nil when it has none.
    static func mainRole(_ channels: [Int], stereo: Bool) -> String? {
        (roleNames(channels.filter { $0 != 3 }, stereo: stereo).first ?? roleNames(channels, stereo: stereo).first).map(capitalised)
    }

    /// Where a speaker stands, as a role, for one that plays no place of its own ("Centre", "Front left", "Right side", "Behind you").
    static func positionRole(dx: Float, dy: Float) -> String {
        let a = abs(atan2(dx, dy)) * 180 / .pi, left = dx < 0
        if a <= 20 || (dx == 0 && dy == 0) { return "Centre" }
        if a <= 80 { return left ? "Front left" : "Front right" }
        return a <= 135 ? (left ? "Left side" : "Right side") : "Behind you"
    }

    /// `rolesText`, but a speaker that plays no place of its own says where it stands, so the line is never empty.
    static func rolesText(_ channels: [Int], stereo: Bool, dx: Float, dy: Float) -> String {
        guard roleNames(channels.filter { $0 != 3 }, stereo: stereo).isEmpty else { return rolesText(channels, stereo: stereo) }
        return ([positionRole(dx: dx, dy: dy)] + (!stereo && channels.contains(3) ? ["deep bass"] : [])).joined(separator: ", ")   // Stereo sends nothing on the bass channel
    }

    /// A marker's one role line with the same fallback: "Front left", or "Centre, deep bass" for a speaker that only plays bass.
    static func mainRole(_ channels: [Int], stereo: Bool, dx: Float, dy: Float) -> String {
        guard roleNames(channels.filter { $0 != 3 }, stereo: stereo).isEmpty else { return mainRole(channels, stereo: stereo) ?? "" }
        return rolesText(channels, stereo: stereo, dx: dx, dy: dy)
    }

    // MARK: a speaker's state, in words

    enum SpeakerState: Equatable {
        case disconnected, pausedForGame, pausedWiredOnly, stuttering(Int), notHeard, moved, measured, guess

        var words: String {
            switch self {
            case .disconnected: "Not connected"
            case .pausedForGame: "Paused for Game"
            case .pausedWiredOnly: "Paused: wired only."
            case .stuttering: "Stuttering"
            case .notHeard: "Couldn’t hear it"
            case .moved: "Moved since lining up"
            case .measured: "Lined up"
            case .guess: "Mac’s guess"
            }
        }

        var symbol: String {
            switch self {
            case .disconnected: "speaker.slash.fill"
            case .pausedForGame, .pausedWiredOnly: "pause.fill"
            case .stuttering, .notHeard: "exclamationmark.triangle.fill"
            case .moved: "arrow.up.and.down.and.arrow.left.and.right"
            case .measured: "checkmark"
            case .guess: "circle.dashed"
            }
        }

        /// Only the two warnings are drawn in colour (multicolor symbols); everything else is neutral.
        var isWarning: Bool { if case .stuttering = self { true } else { self == .notHeard } }
    }

    /// The first state that matches, in the order of the design's table.
    static func state(connected: Bool, paused: Bool, scene: Scene, stuttering: Int?, notHeard: Bool, moved: Bool, measured: Bool) -> SpeakerState {
        if !connected { return .disconnected }
        if paused { return scene == .game ? .pausedForGame : .pausedWiredOnly }
        if let n = stuttering { return .stuttering(n) }
        if notHeard { return .notHeard }
        if moved { return .moved }
        return measured ? .measured : .guess
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}

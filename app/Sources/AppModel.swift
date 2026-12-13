import AppKit
import AVFoundation
import CoreAudio
import Foundation
import Observation
import SwiftUI

@MainActor @Observable
final class AppModel {
    var settings = isUnitTestHost ? Settings() : Settings.load() {
        didSet {
            placeNewSpeakers()
            scheduleSave()
            dismissedInfos.formIntersection(Set(allProblems.map(\.id)))   // an info that went away comes back un-dismissed, audio or not
            // A scene's value changed by hand: the scene becomes custom, the values stay. (Picking a scene changes `scene` itself.)
            if settings.scene != .custom, settings.scene == oldValue.scene, settings.sceneValues != oldValue.sceneValues {
                settings.scene = .custom
            }
            if calibrating {   // the run's end applies whatever changed meanwhile
                if !settings.running { calibrationTask?.cancel() }
                return
            }
            let balanced = Self.balanceSet(running: Set(outputs.keys), notHeard: notHeard)
            if settings.matchTone != oldValue.matchTone {   // the trims follow the switch; the write comes back here and syncs
                holdEq(delayMs: Self.eqDelayMs(wasOn: oldValue.matchTone, isOn: settings.matchTone, mixTotalMs: mixTotalMs))
                let trimmed = Self.retrimmed(settings, among: balanced)
                if trimmed != settings { settings = trimmed; return }
            }
            // Slider drags (volume, nudge) only retune running speakers; ticks and running rebuild.
            if settings.running == oldValue.running, enabledUIDs(settings) == enabledUIDs(oldValue),
               settings.wiredOnly == oldValue.wiredOnly {   // a wired-only change starts or stops speakers
                syncMixing()
                if settings.captureApps != oldValue.captureApps { processesSettling() }   // only the tap restarts
            } else {
                apply()
                if enabledUIDs(settings) != enabledUIDs(oldValue) {   // the user ticked or unticked a speaker: loudness is re-balanced
                    let trimmed = Self.retrimmed(settings, among: Self.balanceSet(running: Set(outputs.keys), notHeard: notHeard))
                    if trimmed != settings { settings = trimmed }
                }
            }
        }
    }
    var devices: [AudioDevice] = []
    private(set) var inputs: [AudioDevice] = []
    var message: String?
    private(set) var underruns: [String: UInt64] = [:]   // key: device UID; running speakers only
    private(set) var totalDelayMs: Double?               // nil while not running
    private(set) var showsCaptureHint = false   // `message` is the capture-permission hint
    private(set) var calibrating = false
    private(set) var calibrationStatus: String?   // progress, then the outcome
    private(set) var showsMicHint = false         // `calibrationStatus` is the microphone-permission hint
    private(set) var notHeard: Set<String> = []   // device UIDs the last calibration could not hear
    private(set) var noSurroundBehind = false     // running, and no speaker is behind the listener
    private(set) var player: PlayerState?          // the open file; nil = none
    private(set) var openError: OpenError?         // the last file that could not be opened, for the Player window; nil = none
    private(set) var endedFile: EndedFile?         // the file that just played to its end, for the Player window's Ended page; nil = none
    private(set) var picture: AVPlayer?            // the open file's muted picture; nil for sound-only files
    private(set) var audibleApps: [AudibleApp] = []   // apps with an audio process now, for the chooser
    private(set) var playing: Set<String> = []        // device UIDs with a running output
    private(set) var levels: [String: Float] = [:]    // live meter position 0...1 per playing speaker; filled while `watchLevels` is on
    private(set) var sounding: Set<String> = []       // speakers whose meter is above 0: views that only say "playing" or "silent" read this, not every meter tick
    private(set) var dropoutsLastMinute: [String: Int] = [:]
    private(set) var stuttering: [String: Int] = [:]  // speakers past the stutter rule, with their dropouts in the last minute
    private(set) var roles: [String: [Int]] = [:]     // bed channels each playing speaker mainly carries, strongest first
    private(set) var lostDuringPlay: Set<String> = [] // ticked speakers that vanished while running
    private(set) var hasHeardSound = false            // the tap has delivered sound since it started
    private(set) var dismissedInfos: Set<String> = [] // `Problem.id`s of info banners the user closed
    private(set) var calibrationPhase: CalibrationPhase?
    private(set) var calibrationOrder: [String] = []  // UIDs in the order the last line-up ran them
    private(set) var lineUpOutcome: LineUpOutcome?
    private(set) var checkingSync = false
    private(set) var syncCheck: SyncCheck?
    private(set) var syncFailure: CalibrationFailure?   // why the last sync check gave no result; nil while it has one

    struct AudibleApp: Identifiable, Equatable {
        let bundleID: String
        let name: String
        var icon: NSImage? = nil
        var isRunning = true
        var id: String { bundleID }
        static func == (a: AudibleApp, b: AudibleApp) -> Bool { a.bundleID == b.bundleID && a.name == b.name && a.isRunning == b.isRunning }   // not the icon: it is a new object each read
    }

    nonisolated static let noSpeakerMessage = "Tick at least one speaker in the Room window."
    nonisolated static let disconnectedMessage = "Your speakers are disconnected."
    nonisolated static let wiredNeededMessage = "Game needs a wired speaker. Tick one, or choose another scene."
    nonisolated static let wiredOnlyMessage = "Wired only is on. Tick a wired speaker or turn it off."   // the Custom scene's version

    /// Nothing to play on: the ticked speakers are all absent, all paused by the scene, or none is ticked.
    nonisolated static func noSpeakerText(ticked: Set<String>, present: Set<String>, paused: Set<String> = [], game: Bool = true) -> String {
        if !ticked.isEmpty && ticked.isDisjoint(with: present) { return disconnectedMessage }
        let there = ticked.intersection(present)
        return !there.isEmpty && there.isSubset(of: paused) ? (game ? wiredNeededMessage : wiredOnlyMessage) : noSpeakerMessage
    }

    nonisolated static func waitingText(_ names: [String]) -> String { "Waiting for \(names.joined(separator: " or ")) to play." }

    /// The rate used while no tap exists yet (chosen apps not playing); a tap with another rate restarts the engine.
    // lean: the tap-only aggregate ran at 48 kHz on this Mac whatever the output's rate; read it if a Mac differs.
    nonisolated static let waitingRate = 48000.0
    nonisolated static let captureHint = "Play something. If it stays silent, allow OpenSurround in System Settings › Privacy & Security › Screen & System Audio Recording."
    nonisolated static let micHint = "It needs the microphone only while lining up speakers. Allow it in System Settings › Privacy & Security › Microphone."

    @ObservationIgnored private lazy var audio = AudioDevices()   // lazy: the snapshot model never touches Core Audio
    @ObservationIgnored private var sampleRunning = false           // `isRunning` for a snapshot model
    @ObservationIgnored private var levelWatchers = 0
    @ObservationIgnored private var levelTask: Task<Void, Never>?
    @ObservationIgnored private var dropoutHistory: [String: [UInt64]] = [:]   // per-second samples of `underruns`
    @ObservationIgnored private var engine: OpaquePointer?
    @ObservationIgnored private var engineRate: Double = 0
    @ObservationIgnored private var defaultOutput = AudioDeviceID(kAudioObjectUnknown)
    @ObservationIgnored private var tap: SystemTap?
    @ObservationIgnored private var outputs: [String: SpeakerOutput] = [:]   // key: device UID
    @ObservationIgnored private var silenceWatch: Task<Void, Never>?
    @ObservationIgnored private var underrunWatch: Task<Void, Never>?
    @ObservationIgnored private var deviceDebounce: Task<Void, Never>?
    @ObservationIgnored private var pendingSave: Task<Void, Never>?
    @ObservationIgnored private var failedStart: StartAttempt?   // inputs of the last failed start; nil = none
    @ObservationIgnored private var failedAt: Date?              // when it failed
    @ObservationIgnored private var failedRetries = 0            // retries made since the inputs last changed
    @ObservationIgnored private var retryTask: Task<Void, Never>?   // wakes `apply` for the next retry; nil when none is due
    @ObservationIgnored private var captureScope: CaptureScope?   // what capture is built for; nil = not built
    @ObservationIgnored private var waitingMessage: String?       // `message` while the chosen apps are not playing
    @ObservationIgnored private var processDebounce: Task<Void, Never>?
    @ObservationIgnored private var calibrationTask: Task<Void, Never>?
    @ObservationIgnored private var eqHeldSlots: Set<UInt32> = []   // slots whose cuts stay on for a moment after matching is switched off
    @ObservationIgnored private var eqHold: Task<Void, Never>?
    @ObservationIgnored private var toneAtCalibrationStart = true
    @ObservationIgnored private var appliedUpmix: Int?   // last mode sent to this engine; nil = none yet
    @ObservationIgnored private var filePlayer: FilePlayer?    // the file feeding the engine
    @ObservationIgnored private var playingURL: URL?           // where the open file came from, for Play Again
    @ObservationIgnored private var pendingFile: FilePlayer?   // opened, waiting for the source switch
    @ObservationIgnored private var fileSource = false         // capture is off for a file (playing, starting or ending)
    @ObservationIgnored private var levelPeaks: [String: Float] = [:]   // held peaks behind `levels`
    @ObservationIgnored private var announcedProblems: Set<String> = []   // error/warning ids already spoken while they stay
    @ObservationIgnored private var startFailure: String?   // the last speaker start error; shown as a problem while `message` still equals it
    @ObservationIgnored private var masterHeld = false         // a source switch holds master at 0
    @ObservationIgnored private var sourceSwitch: Task<Void, Never>?   // the last queued switch; they run one at a time
    @ObservationIgnored private var playerWatch: Task<Void, Never>?
    @ObservationIgnored private var mixTotalMs = 0.0           // base + the latest speaker, without upmix latency
    @ObservationIgnored private var syncedPicture: (runStartNs: UInt64, delayMs: Double, atNs: UInt64)?

    init() {
        devices = audio.outputs()
        inputs = audio.inputs()
        placeNewSpeakers()   // a settings file from before the plan has speakers ticked and never placed
        audio.onChange = { [weak self] in
            MainActor.assumeIsolated { self?.devicesSettling() }   // onChange fires on the main queue
        }
        audio.onProcessesChange = { [weak self] in
            MainActor.assumeIsolated { self?.processesSettling() }
        }
        refreshApps()
        _ = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil,
                                                   queue: nil) { [weak self] _ in   // nil: runs before terminate returns
            MainActor.assumeIsolated {
                self?.flushSave()
                // Mid-calibration the calibrator still uses the engine; process exit reclaims everything.
                if self?.calibrating == false { self?.stopAll() }
            }
        }
        apply()
        announcedProblems = Self.problemAnnouncements(known: [], current: problems.map { ($0.id, $0.severity, "") }).known   // launch problems are on screen already; only later ones are announced
        trackProblems()
    }

    /// What a snapshot shows: every value the views read, set directly. See `UISnapshots`.
    struct SampleState {
        var settings = Settings()
        var devices: [AudioDevice] = []
        var inputs: [AudioDevice] = []
        var running = false
        var playing: Set<String> = []
        var levels: [String: Float] = [:]
        var dropoutsLastMinute: [String: Int] = [:]
        var underruns: [String: UInt64] = [:]
        var totalDelayMs: Double?
        var message: String?
        var showsCaptureHint = false
        var showsMicHint = false
        var notHeard: Set<String> = []
        var noSurroundBehind = false
        var roles: [String: [Int]] = [:]
        var lostDuringPlay: Set<String> = []
        var hasHeardSound = false
        var calibrating = false
        var calibrationStatus: String?
        var calibrationPhase: CalibrationPhase?
        var calibrationOrder: [String] = []
        var lineUpOutcome: LineUpOutcome?
        var checkingSync = false
        var syncCheck: SyncCheck?
        var syncFailure: CalibrationFailure?
        var player: PlayerState?
        var openError: OpenError?
        var endedFile: EndedFile?
        var audibleApps: [AudibleApp] = []
    }

    /// A model for snapshots: no audio, no devices, no saved settings (`isUnitTestHost` is on, so none is read or written).
    init(sample s: SampleState) {
        settings = s.settings; devices = s.devices; inputs = s.inputs; sampleRunning = s.running
        playing = s.playing; show(levels: s.levels); dropoutsLastMinute = s.dropoutsLastMinute
        stuttering = Problems.stutterers(previous: [], counts: s.dropoutsLastMinute)
        underruns = s.underruns; totalDelayMs = s.totalDelayMs; message = s.message
        showsCaptureHint = s.showsCaptureHint; showsMicHint = s.showsMicHint; notHeard = s.notHeard
        noSurroundBehind = s.noSurroundBehind; roles = s.roles; lostDuringPlay = s.lostDuringPlay
        hasHeardSound = s.hasHeardSound; calibrating = s.calibrating; calibrationStatus = s.calibrationStatus
        calibrationPhase = s.calibrationPhase; calibrationOrder = s.calibrationOrder; lineUpOutcome = s.lineUpOutcome
        checkingSync = s.checkingSync; syncCheck = s.syncCheck; syncFailure = s.syncFailure; player = s.player; openError = s.openError; endedFile = s.endedFile; audibleApps = s.audibleApps
    }

    /// Whether capture and outputs are live.
    var isRunning: Bool { engine != nil || sampleRunning }

    /// Everything the user should know about now, most urgent first (design §3.9).
    var problems: [Problem] { allProblems.filter { !($0.severity == .info && dismissedInfos.contains($0.id)) } }

    private var allProblems: [Problem] {
        let kind = Self.messageKind(message, hint: showsCaptureHint, waiting: waitingMessage, engineRunning: isRunning, startFailure: startFailure)
        let present = Set(devices.map(\.uid))
        let list = Problems.problems(from: Problems.Inputs(
            running: settings.running, startFailure: kind.startFailure, noSpeaker: kind.noSpeaker, captureSilent: showsCaptureHint,
            lost: Array(lostDuringPlay.intersection(enabledUIDs(settings))), stuttering: stuttering, notHeard: Array(notHeard), micBlocked: showsMicHint,
            moved: settings.speakers.filter { $0.value.enabled && present.contains($0.key) && $0.value.isStale(listenerX: settings.listenerX, listenerY: settings.listenerY) }.map(\.key),
            noRear: noSurroundBehind && settings.upmixMode != 0,
            guessing: playing.contains { settings.speakers[$0]?.measuredLatencyMs == nil }, notice: kind.notice))
        return list
    }

    /// The menu bar icon's symbol (design §3.1).
    var menuBarSymbol: String { Problems.menuBarSymbol(running: settings.running, problems: problems) }

    /// Sorts `message` into the problem it belongs to. The capture hint and the waiting text have their own places.
    nonisolated static func messageKind(_ message: String?, hint: Bool, waiting: String?, engineRunning: Bool, startFailure: String? = nil)
        -> (startFailure: String?, noSpeaker: Problem.NoSpeakerReason?, notice: String?) {
        guard let message, !hint else { return (nil, nil, nil) }
        switch message {
        case noSpeakerMessage: return (nil, .nothingTicked, nil)
        case disconnectedMessage: return (nil, .allAbsent, nil)
        case wiredNeededMessage: return (nil, .wiredNeeded, nil)
        case wiredOnlyMessage: return (nil, .wiredOnly, nil)
        // A speaker that fails to start while others play is still a start failure (design §3.9), not a notice.
        default: return message == startFailure || (message != waiting && !engineRunning) ? (message, nil, nil) : (nil, nil, message)
        }
    }

    /// A problem's words, with device names and wired or wireless looked up here.
    func copy(of problem: Problem, popover: Bool) -> Problem.Copy {
        problem.copy(popover: popover, name: speakerName, wireless: { uid in devices.first { $0.uid == uid }?.isWireless ?? false })
    }

    /// The status line of the popover and the Room window (design §3.2.1).
    var statusLine: String {
        let linedUp = playing.allSatisfy { uid in
            guard let s = settings.speakers[uid] else { return false }
            return s.measuredLatencyMs != nil && !s.isStale(listenerX: settings.listenerX, listenerY: settings.listenerY)
        }
        return Problems.statusLine(running: settings.running, liningUp: calibrating, file: player?.fileName, playing: playing.count, linedUp: linedUp)
    }

    /// VoiceOver label of the menu bar icon (design §3.1).
    var menuBarLabel: String {
        Problems.menuBarLabel(running: settings.running, playing: playing.count,
                              attention: problems.first(where: \.marksMenuBar).map { copy(of: $0, popover: true).title })
    }

    /// Picking a scene writes its whole value set in one write: one save, one engine sync.
    func choose(_ scene: Scene) {
        var copy = settings
        copy.choose(scene)
        settings = copy
    }

    /// "Try Again" on a start failure: forget the failure and start what is wanted once more.
    func tryAgain() {
        message = nil; startFailure = nil
        clearFailure()
        apply()
    }

    /// Design §5.6: an error or warning is announced once when it appears, and again only if it went away and came back.
    nonisolated static func problemAnnouncements(known: Set<String>, current: [(id: String, severity: Severity, title: String)])
        -> (texts: [String], known: Set<String>) {
        let loud = current.filter { $0.severity != .info }
        return (loud.filter { !known.contains($0.id) }.map(\.title), Set(loud.map(\.id)))
    }

    /// "<name> is back" for each ticked speaker that was not there and now is.
    nonisolated static func backAnnouncements(before: Set<String>, present: Set<String>, enabled: Set<String>, name: (String) -> String) -> [String] {
        present.subtracting(before).intersection(enabled).map(name).sorted().map { "\($0) is back" }
    }

    nonisolated static func announce(_ text: String) {
        guard !isUnitTestHost else { return }
        AccessibilityNotification.Announcement(text).post()
    }

    /// The meter positions to store, or nil when they match the stored ones (an unchanged write still redraws every view reading it).
    nonisolated static func changedLevels(peaks: [String: Float], current: [String: Float]) -> [String: Float]? {
        let next = peaks.mapValues(Problems.meterFraction)
        return next == current ? nil : next
    }

    /// Watches `problems` for the lifetime of the model (not in tests or snapshots).
    private func trackProblems() {
        guard !isUnitTestHost else { return }
        withObservationTracking { _ = problems } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                let r = Self.problemAnnouncements(known: self.announcedProblems, current: self.problems.map { ($0.id, $0.severity, self.copy(of: $0, popover: true).title) })
                self.announcedProblems = r.known
                for text in r.texts { Self.announce(text) }
                self.trackProblems()
            }
        }
    }

    /// The user closed an info banner, or a "disconnected" banner.
    func dismiss(_ problem: Problem) {
        if case .lost(let uid) = problem { dismissLost(uid) } else if problem.severity == .info { dismissedInfos.insert(problem.id) }
    }

    func dismissLost(_ uid: String) { lostDuringPlay.remove(uid) }

    /// Views showing meters call this with true on appear and false on disappear; polling runs while any is showing.
    func watchLevels(_ on: Bool) {
        levelWatchers = max(0, levelWatchers + (on ? 1 : -1))
        pollLevels()
    }

    /// One 15 Hz poll for every meter, running only while a view shows meters and a speaker plays: with Surround off, nothing wakes.
    private func pollLevels() {
        guard !isUnitTestHost else { return }
        if levelWatchers == 0 || outputs.isEmpty { levelTask?.cancel(); levelTask = nil; show(levels: [:]); levelPeaks = [:]; return }
        guard levelTask == nil else { return }
        levelTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(67))
                guard let self, !Task.isCancelled else { return }
                self.levelPeaks = self.outputs.mapValues {
                    Problems.held(peak: $0.context.lastBlockPeak, previous: self.levelPeaks[$0.device.uid] ?? 0)
                }
                if let next = Self.changedLevels(peaks: self.levelPeaks, current: self.levels) { self.show(levels: next) }
            }
        }
    }

    /// Meter positions, and which speakers they show sound on (an equal write notifies nobody, so `sounding` rarely redraws).
    private func show(levels next: [String: Float]) {
        levels = next
        sounding = Set(next.filter { $0.value > 0 }.keys)
    }

    func openCaptureSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture")!)
    }

    /// Makes macOS ask for permission to hear the Mac's sound, by starting capture on a throwaway engine for half a second
    /// (the Mac's sound is muted meanwhile). macOS gives no answer to read; the set-up's listen step finds out.
    // lean: not run on hardware; if no dialog appears, the first real start asks instead.
    func askForCapture() async {
        guard !isUnitTestHost, engine == nil else { return }   // a running engine has asked already
        guard let t = try? SystemTap(), let e = engine_new(t.sampleRate) else { return }
        if (try? t.start(engine: e)) != nil { try? await Task.sleep(for: .milliseconds(500)) }
        t.stop()
        engine_free(e)
    }

    func openMicrophoneSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
    }

    /// The chosen microphone, else the built-in one.
    var microphone: AudioDevice? { inputs.first { $0.uid == settings.micUID } ?? MicInput.builtIn(inputs) }

    /// Measures every playing speaker's latency and loudness and stores them. Playback pauses meanwhile.
    func calibrate() {
        if let refusal = Self.calibrationRefusal(fileActive: fileSource || pendingFile != nil || player != nil) {
            message = refusal
            return
        }
        guard calibrationTask == nil, let engine, !outputs.isEmpty else { return }   // no tap needed while waiting for a chosen app
        calibrationTask = Task {
            await runCalibration(engine: engine)
            calibrationTask = nil
        }
    }

    private func runCalibration(engine: OpaquePointer) async {
        notHeard = []
        showsMicHint = false
        calibrationStatus = nil
        lineUpOutcome = nil
        syncCheck = nil   // it described the old line-up
        syncFailure = nil
        let allowed = await MicInput.allowed()
        guard !Task.isCancelled else { return }
        guard allowed else {
            calibrationStatus = Self.micHint
            showsMicHint = true
            lineUpOutcome = .failed(.micNotAllowed)
            return
        }
        guard let mic = microphone else { calibrationStatus = "No microphone found."; lineUpOutcome = .failed(.noMicrophone); return }
        guard self.engine == engine, !outputs.isEmpty else { return }   // stopped while asking
        calibrating = true
        holdEq(delayMs: 0)
        toneAtCalibrationStart = settings.matchTone
        calibrationStatus = "Getting ready…"
        let speakers = outputs.map { (uid: $0.key, slot: $0.value.slot) }
        calibrationOrder = speakers.map(\.uid)
        calibrationPhase = .preparing
        let count = speakers.count
        silenceWatch?.cancel()
        silenceWatch = nil
        engine_set_master(engine, 0)
        engine_set_night(engine, 0)      // the sweep must not be compressed or cut
        engine_set_dialogue(engine, 0)
        try? await Task.sleep(for: .milliseconds(50))   // a few capture blocks carry the fade before capture stops
        tap?.stop()
        tap = nil
        nonisolated(unsafe) let e = engine   // used by the calibrator only; nothing frees it while `calibrating`
        do {
            let results = try await Calibrator.run(engine: e, captureRate: engineRate, mic: mic, speakers: speakers) { phase in
                Task { @MainActor [weak self] in
                    guard let self, calibrating else { return }
                    calibrationPhase = phase
                    if let text = phase.text(of: count) { calibrationStatus = text }
                }
            }
            store(results)
            calibrationStatus = notHeard.isEmpty ? "Calibrated \(results.count) speaker\(results.count == 1 ? "" : "s")." : nil
            lineUpOutcome = .finished
        } catch is CancellationError {
            calibrationStatus = "Calibration stopped."
            lineUpOutcome = .stopped
        } catch CalibrationError.silentMicrophone {
            calibrationStatus = Self.micHint
            showsMicHint = true
            lineUpOutcome = .failed(.silentMicrophone)
        } catch {
            calibrationStatus = error.localizedDescription
            lineUpOutcome = .failed(CalibrationFailure(error, name: speakerName, microphone: mic.name))
        }
        finishCalibration(engine: engine)
    }

    /// Every exit path: capture back on, master up, then the normal mixing (delays, matrices) and any changes made meanwhile.
    private func finishCalibration(engine: OpaquePointer) {
        resumeCapture(engine: engine)
        calibrating = false
        calibrationPhase = nil
        if settings.matchTone != toneAtCalibrationStart {   // the switch was flipped during the run (its didSet did nothing)
            let trimmed = Self.retrimmed(settings, among: Self.balanceSet(running: Set(outputs.keys), notHeard: notHeard))
            if trimmed != settings { settings = trimmed }
        }
        devicesChanged()   // a missing or mismatched tap restarts everything here
    }

    /// Capture back on, only while running with at least one output (the tap mutes the Mac), then master up.
    private func resumeCapture(engine: OpaquePointer) {
        // A tap with another rate is dropped here; `devicesChanged` then sees no tap and restarts everything.
        if settings.running, !outputs.isEmpty { _ = startCapture(engine: engine) }
        masterHeld = false
        engine_set_master(engine, Self.clampedVolume(settings.master))
        syncScene(engine: engine)
    }

    /// Night and dialogue lift, from settings. The calibration's start path sets both to 0; its end path comes here.
    private func syncScene(engine: OpaquePointer) {
        engine_set_night(engine, Self.clampedVolume(settings.night))
        engine_set_dialogue(engine, Self.effectiveDialogue(amount: settings.dialogue, mode: settings.upmixMode,
                                                           sourceIsSurround: player?.channels == 6))
    }

    /// Heard speakers get their latency, levels, tone and trim; the others keep their old values.
    private func store(_ results: [CalibrationResult]) {
        notHeard.formUnion(results.filter { $0.latencyMs == nil }.map(\.uid))
        settings = Self.applying(results, to: settings)
    }

    /// A speaker's name for a message: the device's, else the one last seen, else `uid` itself.
    func speakerName(_ uid: String) -> String {
        devices.first { $0.uid == uid }?.name ?? settings.speakers[uid]?.name ?? uid
    }

    /// Sound is checked for sync: the speakers play clicks, the microphone listens, and the offsets between speakers are reported.
    func checkSync() {
        if let refusal = Self.calibrationRefusal(fileActive: fileSource || pendingFile != nil || player != nil) {
            message = refusal
            return
        }
        guard calibrationTask == nil, let engine, !outputs.isEmpty else { return }
        calibrationTask = Task {
            await runSyncCheck(engine: engine)
            calibrationTask = nil
        }
    }

    /// The speakers among `uids` with no measured delay, by name: the sync check cannot judge them.
    nonisolated static func notLinedUp(_ uids: some Sequence<String>, in settings: Settings) -> [String] {
        uids.filter { settings.speakers[$0]?.measuredLatencyMs == nil }.sorted()
    }

    /// Stop button of a line-up or a sync check: the run ends through its normal cancellation path and keeps every old value.
    func stopLineUp() { calibrationTask?.cancel() }

    /// The sheet closed: the next one starts at its first page. The sync result stays; the Room inspector shows it too.
    func lineUpSheetClosed() {
        guard !calibrating else { return }
        calibrationTask?.cancel()   // closed while the first microphone question was open: do not start once it is answered
        lineUpOutcome = nil
        syncFailure = nil
    }

    /// What the sync check's clicks need: plain stereo at full master (the `--selftest` setup).
    nonisolated static let syncCheckSetup: (upmixMode: Int, master: Float) = (0, 1)

    /// The same envelope as `runCalibration`: capture off, `calibrating` holds the mixing; every exit resumes it.
    private func runSyncCheck(engine: OpaquePointer) async {
        syncCheck = nil
        syncFailure = nil
        showsMicHint = false
        let allowed = await MicInput.allowed()
        guard !Task.isCancelled else { return }   // the sheet closed while the microphone question was open
        guard allowed else { calibrationStatus = Self.micHint; showsMicHint = true; syncFailure = .micNotAllowed; return }
        guard let mic = microphone else { calibrationStatus = "No microphone found."; syncFailure = .noMicrophone; return }
        guard self.engine == engine, !outputs.isEmpty else { return }
        let unmeasured = Self.notLinedUp(outputs.keys, in: settings)   // every playing speaker needs a measured delay
        guard unmeasured.isEmpty else { syncFailure = .notLinedUp(Problems.list(unmeasured.map(speakerName))); return }
        let speakers = outputs.compactMap { uid, output in
            settings.speakers[uid]?.measuredLatencyMs.map { (uid: uid, slot: output.slot, latencyMs: Double($0)) }
        }
        calibrating = true
        checkingSync = true
        toneAtCalibrationStart = settings.matchTone
        silenceWatch?.cancel()
        silenceWatch = nil
        engine_set_master(engine, 0)
        engine_set_night(engine, 0)
        engine_set_dialogue(engine, 0)
        try? await Task.sleep(for: .milliseconds(50))
        tap?.stop()
        tap = nil
        let testTotalMs = Self.delays(latenciesMs: speakers.map(\.latencyMs), nudgesMs: speakers.map { _ in 0 }).totalMs
        let handOver = Duration.milliseconds(Int(Self.syncHandOverMs(totalDelayMs: max(totalDelayMs ?? 0, testTotalMs)).rounded()))
        try? await Task.sleep(for: handOver)   // the Mac's sound plays out first, so the switch to the clicks is not counted as a dropout
        // The clicks go through the stereo push, which master scales and the 3D mode moves to the centre: set up as the command-line self-test does.
        engine_set_upmix_mode(engine, UInt32(Self.syncCheckSetup.upmixMode))
        engine_set_master(engine, Self.syncCheckSetup.master)
        appliedUpmix = nil   // `syncMixing` sends the user's mode and master again at the end
        nonisolated(unsafe) let e = engine   // used by the check only; nothing frees it while `calibrating`
        do {
            let report = try await SelfTest.run(engine: e, captureRate: engineRate, mic: mic, speakers: speakers, progress: { _ in })
            syncCheck = SyncCheck(report, at: Date())
        } catch is CancellationError {
        } catch {
            calibrationStatus = error.localizedDescription
            syncFailure = CalibrationFailure(error, name: speakerName, microphone: mic.name)
        }
        await Task { try? await Task.sleep(for: handOver) }.value   // the clicks play out before capture resumes, after a Stop too (not cancelled with the run)
        checkingSync = false
        finishCalibration(engine: engine)
    }

    /// `settings` with a run's results stored. A heard speaker without band data (`tone == nil`) has no fresh mid level:
    /// its old one is dropped so the fresh sweep level is used; its old cuts and their loss are kept.
    // lean: an unheard speaker keeps a curve matched to an older target; clear it if it sounds off after a partial calibration.
    nonisolated static func applying(_ results: [CalibrationResult], to settings: Settings, at now: Date = Date()) -> Settings {
        var s = settings
        var heard = Set<String>()
        for r in results {
            guard let ms = r.latencyMs else { continue }
            heard.insert(r.uid)
            s.speakers[r.uid, default: SpeakerSettings()].measuredLatencyMs = ms
            s.speakers[r.uid, default: SpeakerSettings()].calibratedAt = now
            s.speakers[r.uid, default: SpeakerSettings()].calibratedDistance =
                s.speakers[r.uid].map { hypot($0.x - s.listenerX, $0.y - s.listenerY) }
            if let level = r.levelDb { s.speakers[r.uid, default: SpeakerSettings()].measuredLevelDb = level }
            if let t = r.tone {
                s.speakers[r.uid, default: SpeakerSettings()].eqDb = t.eqDb
                s.speakers[r.uid, default: SpeakerSettings()].midLevelDb = t.midLevelDb
                s.speakers[r.uid, default: SpeakerSettings()].toneLossDb = t.lossDb
            } else {
                s.speakers[r.uid, default: SpeakerSettings()].midLevelDb = nil
            }
        }
        return retrimmed(s, among: heard)
    }

    /// Loudness trims (mid-band level, less the tone cuts when matching is on) balanced among the speakers in `among`
    /// that have a stored level; every other speaker keeps its trim.
    // lean: speakers present may hold levels from different runs; recalibrate all in one run if balance is off
    nonisolated static func retrimmed(_ settings: Settings, among: Set<String>) -> Settings {
        var s = settings
        var levels: [String: Float] = [:]
        for (uid, sp) in s.speakers where among.contains(uid) {
            if let l = Calibrator.trimLevel(measured: sp.measuredLevelDb, mid: sp.midLevelDb, loss: sp.toneLossDb, matchTone: s.matchTone) {
                levels[uid] = l
            }
        }
        for (uid, t) in Calibrator.trimsDb(levels: levels) { s.speakers[uid]?.trimDb = t }
        return s
    }

    /// The speakers whose loudness is balanced when the user ticks or unticks one or flips tone matching: the running
    /// ones, less those the last calibration could not hear (their stored level is stale). Never on device changes.
    nonisolated static func balanceSet(running: Set<String>, notHeard: Set<String>) -> Set<String> { running.subtracting(notHeard) }

    /// Switching tone matching off takes the cuts away at once, but the new trims reach the sound only after the slot's
    /// delay: hold the cuts that long so a speaker does not swell. Everything else applies at once.
    nonisolated static func eqDelayMs(wasOn: Bool, isOn: Bool, mixTotalMs: Double) -> Double {
        wasOn && !isOn && mixTotalMs.isFinite ? max(mixTotalMs, 0) : 0
    }

    /// Keeps the tone cuts applied for `delayMs` more (0 = release now); replaces any hold running.
    private func holdEq(delayMs: Double) {
        eqHold?.cancel()
        eqHold = nil
        eqHeldSlots = delayMs > 0 ? Set(outputs.values.map(\.slot)) : []   // a slot added later gets its tone at once
        guard !eqHeldSlots.isEmpty else { return }
        eqHold = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(delayMs.rounded(.up))))
            guard !Task.isCancelled, let self else { return }
            eqHeldSlots = []
            syncMixing()
        }
    }

    // MARK: file player

    /// What the Player window shows of the open file.
    struct PlayerState: Equatable {
        var fileName: String
        var sourceChannels: Int   // what the file has
        var channels: Int         // 6 (5.1) or 2, as played
        var hasVideo: Bool
        var isPlaying: Bool       // what the user asked for; a starting file counts as playing
        var position: Double      // seconds of the file heard so far
        var duration: Double
        var isStarting = false    // opened, not yet playing
        var title: String?        // from the file's metadata; the views fall back to `fileName`
        var artist: String?
        var artwork: NSImage?
    }

    /// Why the last file would not open (design §3.6, Error).
    struct OpenError: Equatable {
        enum Kind: Equatable { case unreadable, protected, noSound }
        var fileName: String
        var kind: Kind

        init(fileName: String, kind: Kind) { self.fileName = fileName; self.kind = kind }

        init(fileName: String, error: FilePlayerError) {
            self.fileName = fileName
            switch error {
            case .noAudioTrack: kind = .noSound
            case .protected: kind = .protected
            case .unreadable: kind = .unreadable
            }
        }
    }

    /// A file that played to its end (design §3.6, Ended): the Player window keeps its size and offers Play Again from `url`.
    struct EndedFile: Equatable {
        var url: URL
        var state: PlayerState
    }

    /// The Ended page's state: the position is the total and nothing plays. Nil when the reader failed (that is a message, not an ending).
    nonisolated static func ended(_ p: PlayerState, url: URL, failed: Bool) -> EndedFile? {
        guard !failed else { return nil }
        var s = p
        s.position = s.duration; s.isPlaying = false; s.isStarting = false
        return EndedFile(url: url, state: s)
    }

    nonisolated static func finishedText(_ fileName: String) -> String { "Finished playing \(fileName)" }

    nonisolated static let readFailedMessage = "OpenSurround stopped the file: part of it could not be read."

    /// Asks for a film or music file and plays it. Returns whether the Player window has something to show (a file opening, or why it would not open).
    @discardableResult func openFile() -> Bool {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.movie, .audio]
        NSApp.activate()
        guard panel.runModal() == .OK, let url = panel.url else { return false }
        return open(url)
    }

    /// Plays `url` instead of the Mac's sound. Surround turns on first if it is off, as with its switch.
    @discardableResult func open(_ url: URL) -> Bool {
        if let refusal = Self.openRefusal(calibrating: calibrating || calibrationTask != nil) {   // also the turn before it starts
            message = refusal
            return false
        }
        if !settings.running { settings.running = true }   // starts the ticked speakers, or sets the message
        guard engine != nil, !outputs.isEmpty else {
            if message == nil { message = Self.noSpeakerMessage }
            return false
        }
        let file: FilePlayer
        openError = nil
        endedFile = nil
        do { file = try FilePlayer(url: url, engineRate: engineRate) } catch { return openFailed(error, url: url) }
        dropFile()
        pendingFile = file
        playingURL = url
        let name = url.lastPathComponent
        player = PlayerState(fileName: name, sourceChannels: file.sourceChannels, channels: file.channels,
                             hasVideo: file.hasVideo, isPlaying: true, position: 0, duration: file.duration, isStarting: true)
        queueSwitch { await $0.startFile(file, url: url) }
        Task { [weak self] in
            let meta = await PlayerMetadata.load(url)
            guard let self, player?.fileName == name else { return }   // the file was closed or replaced meanwhile
            player?.title = meta.title; player?.artist = meta.artist; player?.artwork = meta.artwork
        }
        return true
    }

    /// A file that would not open: the Player window says why, unless a file already plays (it keeps playing and the menu says why).
    func openFailed(_ error: Error, url: URL) -> Bool {
        if let failure = error as? FilePlayerError, player == nil {
            openError = OpenError(fileName: url.lastPathComponent, error: failure)
            return true
        }
        message = error.localizedDescription
        return false
    }

    /// The Player window closed or a new file was chosen: forget why the last one failed.
    func clearOpenError() { openError = nil }

    /// Pause holds the picture where the sound stops; play starts a new run from there.
    func playPause() {
        guard let file = filePlayer, var p = player else { return }
        p.isPlaying.toggle()
        if p.isPlaying {
            queueSwitch { await $0.resumeFile(file) }
        } else {
            file.pause()
            p.position = min(file.positionSeconds, p.duration)
            picture?.pause()
            picture?.seek(to: CMTime(seconds: file.positionSeconds, preferredTimescale: 1_000_000_000), toleranceBefore: .zero,
                          toleranceAfter: .zero)
        }
        player = p
    }

    /// Back to the Mac's sound.
    func stopFile() {
        endedFile = nil
        guard player != nil || fileSource else { return }
        dropFile()
        queueSwitch { await $0.endFile() }
    }

    /// Source switches wait for each other, so a quick open–stop–open plays out in order.
    private func queueSwitch(_ work: @escaping @MainActor (AppModel) async -> Void) {
        let previous = sourceSwitch
        sourceSwitch = Task { [weak self] in
            await previous?.value
            if let self { await work(self) }
        }
    }

    /// The file's feeder and picture off at once; capture comes back in `endFile`.
    private func dropFile() {
        filePlayer?.stop()
        filePlayer = nil
        pendingFile = nil
        picture?.pause()
        picture = nil
        player = nil
        refreshTotalDelay()
        syncedPicture = nil
        playerWatch?.cancel()
        playerWatch = nil
    }

    /// The menu's total delay is the picture's: no 3D upmix latency while a 5.1 file plays.
    private func refreshTotalDelay() { if totalDelayMs != nil { totalDelayMs = pictureDelayMs } }

    nonisolated static func calibrationRefusal(fileActive: Bool) -> String? {
        fileActive ? "Stop the file before lining up the speakers." : nil
    }

    nonisolated static func openRefusal(calibrating: Bool) -> String? {
        calibrating ? "Wait for the speaker check to finish, then open the file." : nil
    }

    /// Long enough for every block already pushed (up to the start lead ahead) to be heard and fade out, so the next
    /// source's first block never cuts into sound still playing.
    private var playOutMs: Double { Self.playOutMs(totalDelayMs: totalDelayMs) }

    nonisolated static func playOutMs(totalDelayMs: Double?) -> Double { (totalDelayMs ?? engine_base_ms()) + Double(FilePlayer.startLeadNs) / 1e6 }

    /// The wait at each end of a sync check, between one source stopping and the next starting: every speaker plays out, and
    /// the next source's first block is stamped over 0.5 s (the engine's underrun window) after the last one, even when that
    /// one was pushed early (the test feeder pushes `FilePlayer.pushAheadNs` ahead, as files do). Neither hand-over is a dropout.
    nonisolated static func syncHandOverMs(totalDelayMs: Double?) -> Double {
        max(playOutMs(totalDelayMs: totalDelayMs), 500 + Double(FilePlayer.pushAheadNs) / 1e6 + 50)
    }

    private var pictureDelayMs: Double {
        FilePlayer.pictureDelayMs(mixTotalMs: mixTotalMs, channels: filePlayer?.channels ?? 2, upmixMode: settings.upmixMode,
                                  rate: engineRate)
    }

    private func startFile(_ file: FilePlayer, url: URL) async {
        guard pendingFile === file, let engine, !outputs.isEmpty else { return }
        if !fileSource {   // the Mac's sound: fade it down and stop capture
            fileSource = true
            masterHeld = true
            engine_set_master(engine, 0)
            silenceWatch?.cancel()
            silenceWatch = nil
            if showsCaptureHint { message = nil; showsCaptureHint = false }
            clearWaiting()   // no "Waiting for … to play." while a file plays
            try? await Task.sleep(for: .milliseconds(50))   // a few capture blocks carry the fade before capture stops
            tap?.stop()
            tap = nil
        }
        try? await Task.sleep(for: .milliseconds(Int(playOutMs.rounded())))
        guard pendingFile === file else { return }   // stopped or replaced meanwhile
        if file.hasVideo {
            let p = AVPlayer(url: url)
            p.isMuted = true
            p.automaticallyWaitsToMinimizeStalling = false
            p.sourceClock = CMClockGetHostTimeClock()   // the sound follows host time; the default audio clock would drift
            picture = p
            await preroll(p)
        }
        guard pendingFile === file, self.engine == engine, fileSource else { return }
        pendingFile = nil
        filePlayer = file   // from here play/pause works
        refreshTotalDelay()
        masterHeld = false
        engine_set_master(engine, Self.clampedVolume(settings.master))
        syncScene(engine: engine)   // a 5.1 file has a centre
        file.play(engine: engine, startHostNs: hostNanos(mach_absolute_time()) + FilePlayer.startLeadNs) { [weak self] in
            Task { @MainActor in self?.fileEnded(file) }
        }
        syncPicture()
        player?.isStarting = false
        syncMixing()   // a 5.1 file's surround roles show now
        watchPlayer()
    }

    private func resumeFile(_ file: FilePlayer) async {
        if let picture { await preroll(picture) }
        guard filePlayer === file, player?.isPlaying == true else { return }
        file.resume(startHostNs: hostNanos(mach_absolute_time()) + FilePlayer.startLeadNs)
        syncPicture()
    }

    /// End of file, or the reader failed: like stop, with a message for the failure.
    private func fileEnded(_ file: FilePlayer) {
        guard file === filePlayer else { return }
        // lean: no playlist; the next file would be opened here.
        let state = player, url = playingURL
        dropFile()
        if let state {
            endedFile = url.flatMap { Self.ended(state, url: $0, failed: file.failed) }
            if !file.failed { Self.announce(Self.finishedText(state.fileName)) }
        }
        queueSwitch { await $0.endFile(message: file.failed ? Self.readFailedMessage : nil) }
    }

    /// The file's last pushed sound plays out, then capture comes back with master faded down and up.
    private func endFile(message text: String? = nil) async {
        guard fileSource, let engine else { return }
        try? await Task.sleep(for: .milliseconds(Int(playOutMs.rounded())))
        guard fileSource, self.engine == engine, filePlayer == nil, pendingFile == nil else { return }
        fileSource = false
        masterHeld = true
        engine_set_master(engine, 0)
        resumeCapture(engine: engine)
        syncMixing()   // back to the Mac's stereo: the roles follow
        if let text { message = text }
        devicesChanged()   // a missing or mismatched tap restarts everything here
    }

    /// Waits (up to 2 s) for the picture to load, then pre-rolls it so the timed start is exact.
    private func preroll(_ p: AVPlayer) async {
        for _ in 0..<100 where p.currentItem?.status == .unknown {
            try? await Task.sleep(for: .milliseconds(20))
        }
        guard p.status == .readyToPlay, p.currentItem?.status == .readyToPlay else { return }   // preroll throws otherwise
        _ = await p.preroll(atRate: 1)
    }

    /// Starts, or re-times, the picture so each frame shows when its sound is heard.
    private func syncPicture() {
        guard let file = filePlayer, file.isPlaying else { return }
        let run = file.run, delay = pictureDelayMs
        let now = hostNanos(mach_absolute_time())
        syncedPicture = (run.startHostNs, delay, now)
        guard let picture else { return }
        // lean: display latency (1–2 frames) is not compensated; subtract it if lips lead.
        let start = FilePlayer.pictureStart(nowNs: now + Calibrator.second / 20,
                                            runStartNs: run.startHostNs, runPosition: run.positionSeconds, delayMs: delay)
        picture.setRate(1, time: CMTime(seconds: start.seconds, preferredTimescale: 1_000_000_000),
                        atHostTime: FilePlayer.hostTime(ns: start.hostNs))
    }

    /// 4 Hz: the position heard, and a picture re-sync after a stall (new run) or a delay change (speaker added, nudge).
    private func watchPlayer() {
        playerWatch?.cancel()
        playerWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard let self, !Task.isCancelled, let file = self.filePlayer, var p = self.player else { return }
                let run = file.run, delay = self.pictureDelayMs
                let now = hostNanos(mach_absolute_time())
                if file.isPlaying, let synced = self.syncedPicture, synced.runStartNs == run.startHostNs, synced.delayMs == delay {
                    if let picture = self.picture,
                       FilePlayer.shouldResync(pictureSeconds: picture.currentTime().seconds, nowNs: now, runStartNs: run.startHostNs,
                                               runPosition: run.positionSeconds, delayMs: delay, lastSyncNs: synced.atNs) {
                        self.syncPicture()   // drifted (a missed start, a stutter)
                    }
                } else if file.isPlaying {
                    self.syncPicture()   // a new run after a stall, or the delay changed
                }
                let heard = FilePlayer.pictureStart(nowNs: now, runStartNs: run.startHostNs,
                                                    runPosition: run.positionSeconds, delayMs: delay).seconds
                p.position = min(file.isPlaying ? min(heard, file.positionSeconds) : file.positionSeconds, p.duration)
                self.player = p
            }
        }
    }

    // lean: a crash or force-quit loses up to 0.5 s of slider changes; save on every change if that matters.
    /// Writes settings at most once per 0.5 s while they change, and once more after the last change.
    private func scheduleSave() {
        guard !isUnitTestHost, pendingSave == nil else { return }
        pendingSave = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            self?.flushSave()
        }
    }

    private func flushSave() {
        guard pendingSave != nil else { return }
        pendingSave?.cancel()
        pendingSave = nil
        settings.save()
    }

    /// A Bluetooth speaker fires several notifications in a moment: handle them once, 0.3 s after the last.
    private func devicesSettling() {
        deviceDebounce?.cancel()
        deviceDebounce = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            self?.devicesChanged()
        }
    }

    /// Ticked speakers that vanished while playing, plus those already lost and still gone.
    nonisolated static func lost(previous: Set<String>, running: Set<String>, present: Set<String>, enabled: Set<String>) -> Set<String> {
        previous.union(running).subtracting(present).intersection(enabled)
    }

    private func devicesChanged() {
        let before = Set(devices.map(\.uid))
        devices = audio.outputs()
        let present = Set(devices.map(\.uid))
        for text in Self.backAnnouncements(before: before, present: present, enabled: enabledUIDs(settings), name: speakerName) { Self.announce(text) }
        lostDuringPlay = Self.lost(previous: lostDuringPlay, running: Set(outputs.keys).intersection(before), present: present,
                                   enabled: enabledUIDs(settings))
        inputs = audio.inputs()
        placeNewSpeakers()   // a speaker that appears later (replug) gets its spot too
        guard !calibrating else { return }   // the run checks its own devices; its end calls this again
        // While a file plays capture is off on purpose; its end calls this again.
        if engine != nil, !fileSource,
           (captureScope != .waiting && tap?.sampleRate != engineRate) || defaultOutputDevice() != defaultOutput { stopAll() }
        apply()
    }

    /// Apps start and stop in bursts: handle them once, 0.3 s after the last, like devices.
    // lean: each settled burst rescans every audio process (refreshApps and syncCapture each list them); cache one list if rescans ever show in a profile
    private func processesSettling() {
        guard !isUnitTestHost else { return }
        processDebounce?.cancel()
        processDebounce = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            self?.refreshApps()
            self?.syncCapture()
        }
    }

    /// Apps (not daemons, not helpers) that have an audio process now; no audio is touched.
    private func refreshApps() {
        guard !isUnitTestHost else { return }
        let own = getpid()
        let ids = SystemTap.appIDs(of: SystemTap.audioProcesses().filter { $0.pid != own }.map(\.bundleID).filter { !$0.isEmpty }) { id in
            NSRunningApplication.runningApplications(withBundleIdentifier: id).contains { $0.activationPolicy == .regular }
        }
        let apps = ids.map { AudibleApp(bundleID: $0, name: Self.appName($0), icon: Self.appIcon($0)) }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        if apps != audibleApps { audibleApps = apps }
    }

    /// The chooser's rows: apps with sound now, plus chosen ones that are not running (so they can be unticked).
    var appChoices: [AudibleApp] {
        (audibleApps + settings.captureApps.filter { id in !audibleApps.contains { $0.bundleID == id } }
            .map { AudibleApp(bundleID: $0, name: Self.appName($0), icon: Self.appIcon($0), isRunning: false) })
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private static func appIcon(_ bundleID: String) -> NSImage? {
        if let icon = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first?.icon { return icon }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID).map { NSWorkspace.shared.icon(forFile: $0.path) }
    }

    private static func appName(_ bundleID: String) -> String {
        if let name = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first?.localizedName { return name }
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
        }
        return bundleID
    }

    /// Capture for the chosen apps: a tap, or none while none of them has an audio process (outputs then stay silent).
    /// Returns false when the new tap's rate differs from the engine's.
    private func startCapture(engine: OpaquePointer) -> Bool {
        captureScope = nil
        clearWaiting()
        let chosen = settings.captureApps
        guard SystemTap.scope(chosen: chosen, processes: SystemTap.audioProcesses(), ownPID: getpid()) != .waiting else {
            setWaiting()
            return true
        }
        do {
            let t = try SystemTap(bundleIDs: chosen)
            guard t.sampleRate == engineRate else { t.stop(); return false }
            try t.start(engine: engine)
            tap = t
            captureScope = t.scope
            watchSilence()
        } catch { message = error.localizedDescription }   // scope stays nil, so the next process change tries again
        return true
    }

    private func setWaiting() {
        captureScope = .waiting
        waitingMessage = Self.waitingText(settings.captureApps.map(Self.appName))
        if message == nil { message = waitingMessage }
    }

    private func clearWaiting() {
        if message == waitingMessage { message = nil }
        waitingMessage = nil
    }

    /// The chosen apps changed, or one started or stopped: rebuild the tap only if what it listens to differs.
    private func syncCapture() {
        guard let engine, settings.running, !fileSource, !calibrating, !outputs.isEmpty else { return }   // those paths rebuild capture themselves
        let wanted = SystemTap.scope(chosen: settings.captureApps, processes: SystemTap.audioProcesses(), ownPID: getpid())
        if captureScope == .waiting, wanted == .waiting {   // still waiting, maybe for another app: refresh the name
            clearWaiting()
            setWaiting()
        }
        guard SystemTap.shouldRebuild(current: captureScope, wanted: wanted) else { return }
        silenceWatch?.cancel()
        silenceWatch = nil
        tap?.stop()   // the engine fades a stream that stops delivering
        tap = nil
        if showsCaptureHint { message = nil; showsCaptureHint = false }
        if !startCapture(engine: engine) {
            stopAll()
            apply()
        }
    }

    /// Bring the running audio in line with `settings` and `devices`.
    /// The tap mutes the Mac while it runs, so it runs only while at least one output plays.
    private func apply() {
        guard !calibrating else { return }   // a running line-up or sync check still uses the engine; its end calls this again
        guard settings.running, !isUnitTestHost else {
            clearFailure()
            stopAll()
            if let m = message, [Self.noSpeakerMessage, Self.disconnectedMessage, Self.wiredNeededMessage, Self.wiredOnlyMessage].contains(m) { message = nil }
            return
        }
        guard engine != nil else {
            let attempt = currentAttempt
            guard Self.shouldRetry(lastFailed: failedStart, now: attempt, secondsSinceFailure: failedAt.map { -$0.timeIntervalSinceNow } ?? 0,
                                   retries: failedRetries) else { return }
            if start() { clearFailure() } else { recordFailure(attempt) }
            return
        }
        let failure = syncOutputs()
        if outputs.isEmpty {
            stopAll()
            message = failure ?? noSpeakerText
            recordFailure(currentAttempt)
        }
    }

    private var noSpeakerText: String {
        Self.noSpeakerText(ticked: enabledUIDs(settings), present: Set(devices.map(\.uid)), paused: pausedByScene, game: settings.scene == .game)
    }

    private func clearFailure() {
        failedStart = nil
        failedAt = nil
        failedRetries = 0
        retryTask?.cancel()
        retryTask = nil
    }

    /// Remembers the failure, and while a wanted speaker is present wakes `apply` again in 5 s, up to 6 times.
    // lean: the retry clock is Date (a wall-clock change can retry early or late) and a failed tap is retried only on the next app or
    // device change, not by time; use a monotonic clock and a timed tap retry if either is ever seen
    private func recordFailure(_ attempt: StartAttempt) {
        failedRetries = failedStart == attempt ? failedRetries + 1 : 0
        failedStart = attempt
        failedAt = Date()
        retryTask?.cancel()
        retryTask = nil
        guard !attempt.rates.isEmpty, failedRetries < Self.maxRetries else { return }
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.retryEverySeconds + 0.1))   // a little over, so the clock check passes
            guard !Task.isCancelled else { return }
            self?.apply()
        }
    }

    /// What a start attempt depends on: whether running is on, and each wanted speaker's rate.
    struct StartAttempt: Equatable {
        var running: Bool
        var rates: [String: Double]   // key: device UID
    }

    private var currentAttempt: StartAttempt {
        StartAttempt(running: settings.running, rates: wantedDevices.mapValues(\.sampleRate))
    }

    nonisolated static let retryEverySeconds = 5.0, maxRetries = 6

    /// A failed start is retried when its inputs change. With the same inputs and a speaker present (it may just not be
    /// ready, like Bluetooth) it is retried every 5 s, at most 6 times; then it waits for the inputs to change.
    nonisolated static func shouldRetry(lastFailed: StartAttempt?, now: StartAttempt, secondsSinceFailure: Double = 0,
                                        retries: Int = 0) -> Bool {
        lastFailed != now || (!now.rates.isEmpty && secondsSinceFailure >= retryEverySeconds && retries < maxRetries)
    }

    /// Returns whether audio is now running.
    private func start() -> Bool {
        lostDuringPlay.subtract(devices.map(\.uid))   // back since it went
        message = nil
        showsCaptureHint = false
        guard !wantedDevices.isEmpty else { message = noSpeakerText; return false }
        do {
            // The engine needs the tap's rate and outputs need the engine, so the tap is made first (but started last).
            // With chosen apps that are not playing there is no tap: the outputs run silent until one appears.
            let chosen = settings.captureApps
            let waiting = SystemTap.scope(chosen: chosen, processes: SystemTap.audioProcesses(), ownPID: getpid()) == .waiting
            let tap = waiting ? nil : try SystemTap(bundleIDs: chosen)
            let rate = tap?.sampleRate ?? Self.waitingRate
            guard let engine = engine_new(rate) else {
                tap?.stop()
                message = AudioError.soundSettings
                return false
            }
            self.engine = engine
            engine_set_upmix_mode(engine, UInt32(settings.upmixMode))
            appliedUpmix = settings.upmixMode
            ProcessInfo.processInfo.disableSuddenTermination()   // balanced in stopAll
            self.tap = tap
            engineRate = rate
            defaultOutput = defaultOutputDevice()
            let failure = syncOutputs()
            guard !outputs.isEmpty else {
                stopAll()
                message = failure ?? noSpeakerText
                return false
            }
            if let tap {
                try tap.start(engine: engine)
                captureScope = tap.scope
                watchSilence()
            } else { setWaiting() }
            watchUnderruns()
            return true
        } catch {
            stopAll()
            message = error.localizedDescription
            return false
        }
    }

    /// Order matters: capture, then outputs, then the engine they use.
    private func stopAll() {
        holdEq(delayMs: 0)
        mixTotalMs = 0   // a restart must not hold the tone for a delay measured on the old mix
        silenceWatch?.cancel()
        silenceWatch = nil
        underrunWatch?.cancel()
        underrunWatch = nil
        underruns = [:]
        totalDelayMs = nil
        noSurroundBehind = false
        appliedUpmix = nil
        dropFile()   // before the engine goes: after stop() the feeder never pushes again
        fileSource = false
        masterHeld = false
        tap?.stop()
        tap = nil
        captureScope = nil
        clearWaiting()
        for output in outputs.values { output.stop() }
        outputs = [:]
        playing = []
        show(levels: [:]); levelPeaks = [:]
        pollLevels()   // stops the meter poll
        roles = [:]
        dropoutHistory = [:]
        dropoutsLastMinute = [:]
        stuttering = [:]
        hasHeardSound = false
        if let engine {
            engine_free(engine)
            ProcessInfo.processInfo.enableSuddenTermination()
        }
        engine = nil
        if showsCaptureHint { message = nil; showsCaptureHint = false }
    }

    /// Enabled speakers that are present and not paused by the scene, by UID. Pausing is a stop in the hot-plug decision, resuming a start.
    private var wantedDevices: [String: AudioDevice] {
        let paused = pausedByScene
        return Dictionary(devices.filter { settings.speakers[$0.uid]?.enabled == true && !paused.contains($0.uid) }.map { ($0.uid, $0) },
                          uniquingKeysWith: { first, _ in first })
    }

    /// Ticked speakers the scene keeps off: wireless ones while "wired only" is on. They stay ticked.
    var pausedByScene: Set<String> { Self.paused(devices: devices, enabled: enabledUIDs(settings), wiredOnly: settings.wiredOnly) }

    nonisolated static func paused(devices: [AudioDevice], enabled: Set<String>, wiredOnly: Bool) -> Set<String> {
        wiredOnly ? Set(devices.filter { enabled.contains($0.uid) && $0.isWireless }.map(\.uid)) : []
    }

    /// The dialogue lift only helps when the 5.1 bed has a centre: a 5.1 file, or stereo in 3D mode.
    nonisolated static func hasCentre(mode: Int, sourceIsSurround: Bool) -> Bool { sourceIsSurround || mode == 2 }

    /// What is sent to the engine: the amount, or 0 when the centre is empty (the lift would only make everything quieter).
    nonisolated static func effectiveDialogue(amount: Float, mode: Int, sourceIsSurround: Bool) -> Float {
        hasCentre(mode: mode, sourceIsSurround: sourceIsSurround) ? clampedVolume(amount) : 0
    }

    /// Whether "Clearer voices" does anything now.
    var dialogueWorks: Bool { Self.hasCentre(mode: settings.upmixMode, sourceIsSurround: player?.channels == 6) }

    /// What an output's device looks like to hot-plug: a new id or rate means a new output.
    struct OutputSpec: Equatable {
        let id: AudioDeviceID
        let rate: Double
        init(_ d: AudioDevice) { id = d.id; rate = d.sampleRate }
    }

    /// Hot-plug decision: stop what is gone or changed, start what is new or changed, keep the rest playing.
    nonisolated static func hotPlug<V: Equatable>(running: [String: V], wanted: [String: V])
        -> (stop: [String], start: [String], keep: [String]) {
        let same = Set(running.keys.filter { wanted[$0] == running[$0] })
        return (running.keys.filter { !same.contains($0) }.sorted(), wanted.keys.filter { !same.contains($0) }.sorted(), same.sorted())
    }

    /// One output per wanted speaker; a vanished device, or one with a new id or rate, loses its output.
    /// Returns the last start error, if any.
    @discardableResult private func syncOutputs() -> String? {
        guard let engine else { return nil }
        let wanted = wantedDevices
        let plan = Self.hotPlug(running: outputs.mapValues { OutputSpec($0.device) }, wanted: wanted.mapValues(OutputSpec.init))
        for uid in plan.stop {
            outputs[uid]?.stop()
            outputs[uid] = nil
        }
        var failure: String?
        for uid in plan.start {
            guard let device = wanted[uid] else { continue }
            do { outputs[uid] = try startOutput(engine: engine, device: device) }
            catch { failure = Self.startFailureText(name: device.name, error: error); message = failure; startFailure = failure }
        }
        playing = Set(outputs.keys)
        pollLevels()   // starts or stops the meter poll with the first or last speaker
        syncMixing()
        return failure
    }

    /// A speaker's start error as the user reads it. Its own texts already name the speaker; "too many" does not.
    nonisolated static func startFailureText(name: String, error: Error) -> String {
        if case AudioError.tooManySpeakers = error { return "\(name): \(error.localizedDescription)" }
        return error.localizedDescription
    }

    /// Set every running speaker's delay, tone and matrix, and the surround level. One speaker's latency or nudge moves all the others' delays.
    /// Drags come here too: only `engine_set_*` calls, no start, stop or rebuild. A calibration run owns the mixing meanwhile.
    private func syncMixing() {
        guard let engine, !outputs.isEmpty, !calibrating else { return }
        let running = outputs.map { uid, output in (uid: uid, s: settings.speakers[uid] ?? SpeakerSettings(), output: output) }
        let mix = Self.steered(listenerX: settings.listenerX, listenerY: settings.listenerY,
                               speakers: running.map { Self.MixInput(x: $0.s.x, y: $0.s.y, width: $0.s.width, hasBass: $0.s.hasBass,
                                                                       volume: $0.s.volume, trimDb: $0.s.trimDb) })
        let result = applyMixing(engine: engine, speakers: running.indices.map { i in
            let (_, s, output) = running[i]
            return (slot: output.slot, latencyMs: Double(s.measuredLatencyMs ?? Float(output.device.reportedLatencyMs)),
                    nudgeMs: Double(s.nudgeMs), matrix: mix.matrices[i])
        }, eqDb: running.map { settings.matchTone || eqHeldSlots.contains($0.output.slot) ? $0.s.eqDb : SpeakerSettings.flatEq })
        if appliedUpmix != settings.upmixMode {
            engine_set_upmix_mode(engine, UInt32(settings.upmixMode))
            appliedUpmix = settings.upmixMode
        }
        engine_set_master(engine, masterHeld ? 0 : Self.clampedVolume(settings.master))
        // Surround (or 3D strength) is off when nothing is behind the listener.
        engine_set_surround_level(engine, mix.behind ? Self.clampedVolume(settings.surroundLevel) : 0)
        syncScene(engine: engine)
        noSurroundBehind = !mix.behind
        let found = Dictionary(uniqueKeysWithValues: zip(running.map { $0.uid }, Self.roleChannels(listenerX: settings.listenerX, listenerY: settings.listenerY, speakers: running.map {
            MixInput(x: $0.s.x, y: $0.s.y, width: $0.s.width, hasBass: $0.s.hasBass, volume: 1, trimDb: nil) },
            surroundSource: fileIsSurround)))
        if found != roles { roles = found }
        dismissedInfos.formIntersection(Set(allProblems.map(\.id)))   // an info that went away comes back un-dismissed
        mixTotalMs = result.totalMs   // the picture follows a change within a poll (watchPlayer)
        totalDelayMs = pictureDelayMs   // the Mac's sound counts as stereo

    }

    /// Gives each ticked, present speaker that was never placed its spot on the default circle, and a bass default by name.
    private func placeNewSpeakers() {
        var copy = settings
        for (uid, p) in Self.placements(speakers: settings.speakers, present: Set(devices.map(\.uid))) {
            copy.speakers[uid]!.x = p.x
            copy.speakers[uid]!.y = p.y
            copy.speakers[uid]!.hasBass = devices.first { $0.uid == uid }?.name.contains("Creative") == true
            copy.speakers[uid]!.placed = true
        }
        copy.fitToRoom()   // the default circle is 2 m out: a smaller room pulls the new spots back inside
        for d in devices where copy.speakers[d.uid] != nil && copy.speakers[d.uid]?.name != d.name {
            copy.speakers[d.uid]?.name = SpeakerSettings.cleanedName(d.name)   // for its row while it is unplugged
        }
        if copy != settings { settings = copy }   // one write; the re-entry finds nothing left to place
    }

    /// Spots for the ticked, present speakers never placed: each takes the first slot of the default circle
    /// that is at least 0.5 m from every speaker already on the plan (placed, dragged, or given a spot a moment ago).
    nonisolated static func placements(speakers: [String: SpeakerSettings], present: Set<String>) -> [String: (x: Float, y: Float)] {
        let on = speakers.filter { $0.value.enabled && present.contains($0.key) }
        var taken = on.values.filter(\.placed).map { ($0.x, $0.y) }
        var result: [String: (x: Float, y: Float)] = [:]
        for uid in on.filter({ !$0.value.placed }).keys.sorted() {
            let slots = (0..<on.count).map { circlePosition(index: $0, count: on.count) }
            let spot = slots.first { c in taken.allSatisfy { hypot($0.0 - c.x, $0.1 - c.y) >= 0.5 } } ?? slots[0]   // full circle: stack
            taken.append((spot.x, spot.y))
            result[uid] = spot
        }
        return result
    }

    private func enabledUIDs(_ s: Settings) -> Set<String> { Set(s.speakers.filter(\.value.enabled).keys) }

    private func watchUnderruns() {
        underrunWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, !Task.isCancelled, let engine = self.engine else { return }
                self.underruns = self.outputs.mapValues { engine_underruns(engine, $0.slot) }
                self.dropoutHistory = self.underruns.reduce(into: [:]) { h, u in h[u.key] = Array(((self.dropoutHistory[u.key] ?? []) + [u.value]).suffix(61)) }
                self.dropoutsLastMinute = self.dropoutHistory.mapValues(Problems.dropoutsInLastMinute)
                self.stuttering = Problems.stutterers(previous: Set(self.stuttering.keys), counts: self.dropoutsLastMinute)
            }
        }
    }

    /// Nudge limited to the slider range; a non-finite value (bad stored settings) counts as 0.
    nonisolated static func clampedNudge(_ ms: Double) -> Double { ms.isFinite ? min(max(ms, -100), 300) : 0 }

    /// Volume limited to 0...1; a non-finite value is silence.
    nonisolated static func clampedVolume(_ v: Float) -> Float { v.isFinite ? min(max(v, 0), 1) : 0 }

    /// A 5.1 file is playing (or starting).
    var fileIsSurround: Bool { player?.channels == 6 }

    /// A speaker's roles as the plan and the inspector say them: nil while it plays nothing (Surround off, unticked, unplugged),
    /// never empty while it plays (it says where it stands).
    func rolesLine(_ uid: String, one: Bool = false) -> String? {
        guard let ch = roles[uid] else { return nil }
        let sp = settings.speakers[uid] ?? SpeakerSettings()
        let (dx, dy) = (sp.x - settings.listenerX, sp.y - settings.listenerY), stereo = settings.upmixMode == 0 && !fileIsSurround
        return one ? Problems.mainRole(ch, stereo: stereo, dx: dx, dy: dy) : Problems.rolesText(ch, stereo: stereo, dx: dx, dy: dy)
    }

    /// Matrix gain: volume × the calibration trim as a gain (cut only), never above 1.
    nonisolated static func loudness(volume: Float, trimDb: Float?) -> Float {
        clampedVolume(clampedVolume(volume) * powf(10, min(trimDb ?? 0, 0) / 20))
    }

    /// Plan position of the `index`th of `count` speakers spread evenly on a circle around the listener: the first at
    /// front-left, then clockwise. Metres, +x right, +y ahead (the engine's own axes).
    nonisolated static func circlePosition(index: Int, count: Int, radius: Float = 2) -> (x: Float, y: Float) {
        let angle = (-45 + 360 * Float(index) / Float(max(count, 1))) * .pi / 180
        return (radius * sin(angle), radius * cos(angle))
    }

    /// One speaker's inputs to `steered`.
    struct MixInput { var x, y, width: Float; var hasBass: Bool; var volume: Float; var trimDb: Float? }

    /// Every speaker's 12-float matrix (left driver x 6 bed gains, then right driver) and whether any speaker is behind the listener.
    /// Plan and engine share one frame (metres, +x right, +y ahead of the listener, angle = atan2(dx, dy)), so positions go through unchanged.
    /// Each matrix is scaled by volume x (the calibration trim, else the engine's distance gain), so nothing exceeds 1.
    nonisolated static func steered(listenerX: Float, listenerY: Float, speakers: [MixInput]) -> (matrices: [[Float]], behind: Bool) {
        let n = speakers.count
        let geoms = speakers.map { EngineSpeakerGeom(x: $0.x, y: $0.y, width: $0.width, has_bass: $0.hasBass) }
        var m = [Float](repeating: 0, count: n * 12), distance = [Float](repeating: 1, count: n)
        let behind = engine_steer(listenerX, listenerY, geoms, n, &m, &distance)
        let matrices = speakers.indices.map { i -> [Float] in
            let v = speakers[i]
            let gain = v.trimDb != nil ? loudness(volume: v.volume, trimDb: v.trimDb) : clampedVolume(v.volume) * distance[i]
            return m[i * 12..<(i + 1) * 12].map { min($0 * gain, 1) }
        }
        return (matrices, behind)
    }

    /// Each speaker's main bed channels by direction alone (before volume and loudness), strongest first.
    /// `surroundSource`: a 5.1 file plays, and the engine pans its surround channels onto the nearest speakers unscaled.
    nonisolated static func roleChannels(listenerX: Float, listenerY: Float, speakers: [MixInput], surroundSource: Bool = false) -> [[Int]] {
        let geoms = speakers.map { EngineSpeakerGeom(x: $0.x, y: $0.y, width: $0.width, has_bass: $0.hasBass) }
        var m = [Float](repeating: 0, count: speakers.count * 12)
        let behind = engine_steer(listenerX, listenerY, geoms, speakers.count, &m, nil)
        // With nobody behind, the surround level is 0 and the upmixed surrounds carry nothing, so they are no speaker's role; a 5.1 file keeps them.
        return speakers.indices.map { Problems.roles(matrix: Array(m[$0 * 12..<($0 + 1) * 12]), hasBass: speakers[$0].hasBass).filter { behind || surroundSource || $0 < 4 } }
    }

    /// Plain stereo into one speaker at `volume`.
    nonisolated static func passThrough(volume: Float) -> [Float] {
        let v = clampedVolume(volume)
        return [v, 0, 0, 0, 0, 0, 0, v, 0, 0, 0, 0]
    }

    /// The 3D upmix delays everything by 1024 capture frames; the other modes add none.
    nonisolated static func upmixLatencyMs(mode: Int, rate: Double) -> Double { mode == 2 && rate > 0 ? 1024 / rate * 1000 : 0 }

    /// Added delay per speaker so all arrive together, plus each speaker's nudge; and the total delay.
    /// The engine clamps added delay to 0...1500 ms, so a negative result is lifted for all speakers equally.
    nonisolated static func delays(latenciesMs: [Double], nudgesMs: [Double]) -> (addedMs: [Double], totalMs: Double) {
        let n = min(latenciesMs.count, nudgesMs.count)
        guard n > 0 else { return ([], engine_base_ms()) }
        let latencies = latenciesMs.prefix(n).map { $0.isFinite ? Float(min(max($0, 0), 2000)) : 0 }
        var added = [Float](repeating: 0, count: n)
        engine_alignment(latencies, [Float](repeating: 0, count: n), n, &added)   // nudges added below, unfloored
        var raw = (0..<n).map { Double(added[$0]) + clampedNudge(nudgesMs[$0]) }
        let lift = max(0, -(raw.min() ?? 0))
        raw = raw.map { $0 + lift }
        // The sound lands at the latest of (latency + added delay) after the base delay.
        return (raw, engine_base_ms() + (0..<n).map { Double(latencies[$0]) + raw[$0] }.max()!)
    }

    private func watchSilence() {
        hasHeardSound = false
        silenceWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, let tap = self.tap else { return }
                if tap.heardSound {
                    hasHeardSound = true
                    if showsCaptureHint { message = nil; showsCaptureHint = false }
                    return   // the hint is only for "nothing ever arrived"
                }
                if tap.secondsOfSilence > 5, !showsCaptureHint {
                    message = Self.captureHint
                    showsCaptureHint = true
                }
            }
        }
    }
}

/// True inside the unit-test host, and for `--render-ui` and `--show-ui`: no saved settings are read or written and no audio starts.
let isUnitTestHost = ProcessInfo.processInfo.environment["XCTestBundlePath"] != nil || CommandLine.arguments.contains("--render-ui") || CommandLine.arguments.contains("--show-ui")

/// Sets every speaker's 12-float matrix, added delay and, when `eqDb` is given (ten gains per speaker, in order),
/// tone correction. Returns what `AppModel.delays` computed.
@discardableResult
func applyMixing(engine: OpaquePointer, speakers: [(slot: UInt32, latencyMs: Double, nudgeMs: Double, matrix: [Float])],
                 eqDb: [[Float]]? = nil) -> (addedMs: [Double], totalMs: Double) {
    let result = AppModel.delays(latenciesMs: speakers.map(\.latencyMs), nudgesMs: speakers.map(\.nudgeMs))
    for (i, (speaker, ms)) in zip(speakers, result.addedMs).enumerated() where speaker.matrix.count == 12 {
        // Delay, then tone, then matrix: a new slot's matrix is zero (silent) until the last line, so it is never heard
        // late or untoned.
        engine_set_delay_ms(engine, speaker.slot, Float(ms))
        if let eqDb, eqDb.indices.contains(i), eqDb[i].count == SpeakerSettings.eqBands { engine_set_eq(engine, speaker.slot, eqDb[i]) }
        engine_set_matrix(engine, speaker.slot, speaker.matrix)
    }
    return result
}

/// Starts `device` on its own slot. The slot starts with a zero matrix, so it is silent until
/// the caller sets the real volume and delay with `applyMixing`.
func startOutput(engine: OpaquePointer, device: AudioDevice) throws -> SpeakerOutput {
    let output = try SpeakerOutput(engine: engine, device: device)
    do { try output.start() } catch { output.stop(); throw error }
    return output
}

func defaultOutputDevice() -> AudioDeviceID {
    audioProperty(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice,
                  as: AudioDeviceID.self) ?? AudioDeviceID(kAudioObjectUnknown)
}

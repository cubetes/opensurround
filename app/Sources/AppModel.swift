import AppKit
import AVFoundation
import CoreAudio
import Foundation
import Observation

@MainActor @Observable
final class AppModel {
    var settings = isUnitTestHost ? Settings() : Settings.load() {
        didSet {
            placeNewSpeakers()
            scheduleSave()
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
    private(set) var picture: AVPlayer?            // the open file's muted picture; nil for sound-only files
    private(set) var audibleApps: [AudibleApp] = []   // apps with an audio process now, for the chooser

    struct AudibleApp: Identifiable, Equatable {
        let bundleID: String
        let name: String
        var id: String { bundleID }
    }

    nonisolated static let noSpeakerMessage = "Tick at least one speaker in the room window."
    nonisolated static let disconnectedMessage = "Your speakers are disconnected."
    nonisolated static let wiredNeededMessage = "Game needs a wired speaker. Tick one, or choose another scene."

    /// Nothing to play on: the ticked speakers are all absent, all paused by the scene, or none is ticked.
    nonisolated static func noSpeakerText(ticked: Set<String>, present: Set<String>, paused: Set<String> = []) -> String {
        if !ticked.isEmpty && ticked.isDisjoint(with: present) { return disconnectedMessage }
        let there = ticked.intersection(present)
        return !there.isEmpty && there.isSubset(of: paused) ? wiredNeededMessage : noSpeakerMessage
    }

    nonisolated static func waitingText(_ names: [String]) -> String { "Waiting for \(names.joined(separator: " or ")) to play." }

    /// The rate used while no tap exists yet (chosen apps not playing); a tap with another rate restarts the engine.
    // lean: the tap-only aggregate ran at 48 kHz on this Mac whatever the output's rate; read it if a Mac differs.
    nonisolated static let waitingRate = 48000.0
    static let captureHint = "No sound is reaching Surround yet. Play something. If it stays silent, allow audio capture in System Settings."
    static let micHint = "Surround needs the microphone to line up your speakers. Allow it in System Settings."

    @ObservationIgnored private let audio = AudioDevices()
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
    @ObservationIgnored private var pendingFile: FilePlayer?   // opened, waiting for the source switch
    @ObservationIgnored private var fileSource = false         // capture is off for a file (playing, starting or ending)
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
    }

    /// Whether capture and outputs are live.
    var isRunning: Bool { engine != nil }

    func openCaptureSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture")!)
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
        guard await MicInput.allowed() else {
            calibrationStatus = Self.micHint
            showsMicHint = true
            return
        }
        guard let mic = microphone else { calibrationStatus = "No microphone found."; return }
        guard self.engine == engine, !outputs.isEmpty else { return }   // stopped while asking
        calibrating = true
        holdEq(delayMs: 0)
        toneAtCalibrationStart = settings.matchTone
        calibrationStatus = "Getting ready…"
        let speakers = outputs.map { (uid: $0.key, slot: $0.value.slot) }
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
            let results = try await Calibrator.run(engine: e, captureRate: engineRate, mic: mic, speakers: speakers) { text in
                Task { @MainActor [weak self] in if self?.calibrating == true { self?.calibrationStatus = text } }
            }
            store(results)
            calibrationStatus = notHeard.isEmpty ? "Calibrated \(results.count) speaker\(results.count == 1 ? "" : "s")." : nil
        } catch is CancellationError {
            calibrationStatus = "Calibration stopped."
        } catch CalibrationError.silentMicrophone {
            calibrationStatus = Self.micHint
            showsMicHint = true
        } catch {
            calibrationStatus = error.localizedDescription
        }
        finishCalibration(engine: engine)
    }

    /// Every exit path: capture back on, master up, then the normal mixing (delays, matrices) and any changes made meanwhile.
    private func finishCalibration(engine: OpaquePointer) {
        resumeCapture(engine: engine)
        calibrating = false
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

    /// `settings` with a run's results stored. A heard speaker without band data (`tone == nil`) has no fresh mid level:
    /// its old one is dropped so the fresh sweep level is used; its old cuts and their loss are kept.
    // lean: an unheard speaker keeps a curve matched to an older target; clear it if it sounds off after a partial calibration.
    nonisolated static func applying(_ results: [CalibrationResult], to settings: Settings) -> Settings {
        var s = settings
        var heard = Set<String>()
        for r in results {
            guard let ms = r.latencyMs else { continue }
            heard.insert(r.uid)
            s.speakers[r.uid, default: SpeakerSettings()].measuredLatencyMs = ms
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
    }

    nonisolated static let readFailedMessage = "Surround stopped the file: part of it could not be read."

    /// Asks for a film or music file and plays it. Returns whether one is opening, so the caller can show the Player window.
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
        do { file = try FilePlayer(url: url, engineRate: engineRate) } catch {
            message = error.localizedDescription
            return false
        }
        dropFile()
        pendingFile = file
        player = PlayerState(fileName: url.lastPathComponent, sourceChannels: file.sourceChannels, channels: file.channels,
                             hasVideo: file.hasVideo, isPlaying: true, position: 0, duration: file.duration)
        queueSwitch { await $0.startFile(file, url: url) }
        return true
    }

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
    private var playOutMs: Double { (totalDelayMs ?? engine_base_ms()) + Double(FilePlayer.startLeadNs) / 1e6 }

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
        dropFile()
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

    private func devicesChanged() {
        devices = audio.outputs()
        inputs = audio.inputs()
        placeNewSpeakers()   // a speaker that appears later (replug) gets its spot too
        guard !calibrating else { return }   // the run checks its own devices; its end calls this again
        // While a file plays capture is off on purpose; its end calls this again.
        if engine != nil, !fileSource,
           (captureScope != .waiting && tap?.sampleRate != engineRate) || defaultOutputDevice() != defaultOutput { stopAll() }
        apply()
    }

    /// Apps start and stop in bursts: handle them once, 0.3 s after the last, like devices.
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
        let apps = ids.map { AudibleApp(bundleID: $0, name: Self.appName($0)) }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        if apps != audibleApps { audibleApps = apps }
    }

    /// The chooser's rows: apps with sound now, plus chosen ones that are not running (so they can be unticked).
    var appChoices: [AudibleApp] {
        audibleApps + settings.captureApps.filter { id in !audibleApps.contains { $0.bundleID == id } }.map { AudibleApp(bundleID: $0, name: Self.appName($0)) }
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
        guard settings.running, !isUnitTestHost else {
            clearFailure()
            stopAll()
            if let m = message, [Self.noSpeakerMessage, Self.disconnectedMessage, Self.wiredNeededMessage].contains(m) { message = nil }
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
        Self.noSpeakerText(ticked: enabledUIDs(settings), present: Set(devices.map(\.uid)), paused: pausedByScene)
    }

    private func clearFailure() {
        failedStart = nil
        failedAt = nil
        failedRetries = 0
        retryTask?.cancel()
        retryTask = nil
    }

    /// Remembers the failure, and while a wanted speaker is present wakes `apply` again in 5 s, up to 6 times.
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
                message = "Surround cannot use the capture rate of \(rate) Hz."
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
            catch { failure = "\(device.name): \(error.localizedDescription)"; message = failure }
        }
        syncMixing()
        return failure
    }

    /// Set every running speaker's delay, tone and matrix, and the surround level. One speaker's latency or nudge moves all the others' delays.
    /// Drags come here too: only `engine_set_*` calls, no start, stop or rebuild. A calibration run owns the mixing meanwhile.
    private func syncMixing() {
        guard let engine, !outputs.isEmpty, !calibrating else { return }
        let running = outputs.map { uid, output in (s: settings.speakers[uid] ?? SpeakerSettings(), output: output) }
        let mix = Self.steered(listenerX: settings.listenerX, listenerY: settings.listenerY,
                               speakers: running.map { Self.MixInput(x: $0.s.x, y: $0.s.y, width: $0.s.width, hasBass: $0.s.hasBass,
                                                                       volume: $0.s.volume, trimDb: $0.s.trimDb) })
        let result = applyMixing(engine: engine, speakers: running.indices.map { i in
            let (s, output) = running[i]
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
            }
        }
    }

    /// Nudge limited to the slider range; a non-finite value (bad stored settings) counts as 0.
    nonisolated static func clampedNudge(_ ms: Double) -> Double { ms.isFinite ? min(max(ms, -100), 300) : 0 }

    /// Volume limited to 0...1; a non-finite value is silence.
    nonisolated static func clampedVolume(_ v: Float) -> Float { v.isFinite ? min(max(v, 0), 1) : 0 }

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
        silenceWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, let tap = self.tap else { return }
                if tap.heardSound {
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

/// True inside the unit-test host: no saved settings are read or written and no audio starts.
let isUnitTestHost = ProcessInfo.processInfo.environment["XCTestBundlePath"] != nil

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

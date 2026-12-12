import AppKit
import CoreAudio
import Foundation
import Observation

@MainActor @Observable
final class AppModel {
    var settings = isUnitTestHost ? Settings() : Settings.load() {
        didSet { if !isUnitTestHost { settings.save() }; apply() }
    }
    var devices: [AudioDevice] = []
    var message: String?
    private(set) var showsCaptureHint = false   // `message` is the capture-permission hint

    static let noSpeakerMessage = "Tick at least one speaker in the room window."
    static let captureHint = "No sound is reaching Surround yet. Play something. If it stays silent, allow audio capture in System Settings."

    @ObservationIgnored private let audio = AudioDevices()
    @ObservationIgnored private var engine: OpaquePointer?
    @ObservationIgnored private var engineRate: Double = 0
    @ObservationIgnored private var defaultOutput = AudioDeviceID(kAudioObjectUnknown)
    @ObservationIgnored private var tap: SystemTap?
    @ObservationIgnored private var outputs: [String: SpeakerOutput] = [:]   // key: device UID
    @ObservationIgnored private var silenceWatch: Task<Void, Never>?
    @ObservationIgnored private var failedStart: StartAttempt?   // inputs of the last failed start; nil = none

    init() {
        devices = audio.outputs()
        audio.onChange = { [weak self] in
            MainActor.assumeIsolated { self?.devicesChanged() }   // onChange fires on the main queue
        }
        _ = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil,
                                                   queue: nil) { [weak self] _ in   // nil: runs before terminate returns
            MainActor.assumeIsolated { self?.stopAll() }
        }
        apply()
    }

    /// Whether capture and outputs are live.
    var isRunning: Bool { engine != nil }

    func openCaptureSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture")!)
    }

    private func devicesChanged() {
        devices = audio.outputs()
        if engine != nil, tap?.sampleRate != engineRate || defaultOutputDevice() != defaultOutput { stopAll() }
        apply()
    }

    /// Bring the running audio in line with `settings` and `devices`.
    /// The tap mutes the Mac while it runs, so it runs only while at least one output plays.
    private func apply() {
        guard settings.running, !isUnitTestHost else {
            failedStart = nil
            stopAll()
            if message == Self.noSpeakerMessage { message = nil }
            return
        }
        guard engine != nil else {
            let attempt = currentAttempt
            guard Self.shouldRetry(lastFailed: failedStart, now: attempt) else { return }
            failedStart = start() ? nil : attempt
            return
        }
        let failure = syncOutputs()
        if outputs.isEmpty {
            stopAll()
            message = failure ?? Self.noSpeakerMessage
            failedStart = currentAttempt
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

    /// A failed start is retried only once its inputs change, so settings edits do not rebuild the tap each time.
    nonisolated static func shouldRetry(lastFailed: StartAttempt?, now: StartAttempt) -> Bool { lastFailed != now }

    /// Returns whether audio is now running.
    private func start() -> Bool {
        message = nil
        showsCaptureHint = false
        guard !wantedDevices.isEmpty else { message = Self.noSpeakerMessage; return false }
        do {
            // The engine needs the tap's rate and outputs need the engine, so the tap is made first (but started last).
            let tap = try SystemTap()
            guard let engine = engine_new(tap.sampleRate) else {
                tap.stop()
                message = "Surround cannot use the capture rate of \(tap.sampleRate) Hz."
                return false
            }
            self.engine = engine
            ProcessInfo.processInfo.disableSuddenTermination()   // balanced in stopAll
            self.tap = tap
            engineRate = tap.sampleRate
            defaultOutput = defaultOutputDevice()
            let failure = syncOutputs()
            guard !outputs.isEmpty else {
                stopAll()
                message = failure ?? Self.noSpeakerMessage
                return false
            }
            try tap.start(engine: engine)
            watchSilence()
            return true
        } catch {
            stopAll()
            message = error.localizedDescription
            return false
        }
    }

    /// Order matters: capture, then outputs, then the engine they use.
    private func stopAll() {
        silenceWatch?.cancel()
        silenceWatch = nil
        tap?.stop()
        tap = nil
        for output in outputs.values { output.stop() }
        outputs = [:]
        if let engine {
            engine_free(engine)
            ProcessInfo.processInfo.enableSuddenTermination()
        }
        engine = nil
        if showsCaptureHint { message = nil; showsCaptureHint = false }
    }

    /// Enabled speakers that are present, by UID.
    private var wantedDevices: [String: AudioDevice] {
        Dictionary(devices.filter { settings.speakers[$0.uid]?.enabled == true }.map { ($0.uid, $0) },
                   uniquingKeysWith: { first, _ in first })
    }

    /// One output per wanted speaker; a vanished device, or one with a new id or rate, loses its output.
    /// Returns the last start error, if any.
    @discardableResult private func syncOutputs() -> String? {
        guard let engine else { return nil }
        let wanted = wantedDevices
        for (uid, output) in outputs
        where wanted[uid]?.id != output.device.id || wanted[uid]?.sampleRate != output.device.sampleRate {
            output.stop()
            outputs[uid] = nil
        }
        var failure: String?
        for (uid, device) in wanted where outputs[uid] == nil {
            do { outputs[uid] = try startStereoOutput(engine: engine, device: device) }
            catch { failure = "\(device.name): \(error.localizedDescription)"; message = failure }
        }
        return failure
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

/// Starts `device` on its own slot with L→left driver, R→right driver at gain 1 and no added delay.
func startStereoOutput(engine: OpaquePointer, device: AudioDevice) throws -> SpeakerOutput {
    let output = try SpeakerOutput(engine: engine, device: device)
    let matrix: [Float] = [1, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0]
    engine_set_matrix(engine, output.slot, matrix)
    engine_set_delay_ms(engine, output.slot, 0)
    do { try output.start() } catch { output.stop(); throw error }
    return output
}

func defaultOutputDevice() -> AudioDeviceID {
    audioProperty(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice,
                  as: AudioDeviceID.self) ?? AudioDeviceID(kAudioObjectUnknown)
}

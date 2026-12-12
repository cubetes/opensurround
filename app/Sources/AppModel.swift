import AppKit
import CoreAudio
import Foundation
import Observation

@MainActor @Observable
final class AppModel {
    var settings = Settings.load() { didSet { settings.save(); apply() } }
    var devices: [AudioDevice] = []
    var message: String?
    private(set) var showsCaptureHint = false   // `message` is the capture-permission hint

    static let captureHint = "No sound is reaching Surround yet. Play something. If it stays silent, allow audio capture in System Settings."

    @ObservationIgnored private let audio = AudioDevices()
    @ObservationIgnored private var engine: OpaquePointer?
    @ObservationIgnored private var engineRate: Double = 0
    @ObservationIgnored private var defaultOutput = AudioDeviceID(kAudioObjectUnknown)
    @ObservationIgnored private var tap: SystemTap?
    @ObservationIgnored private var outputs: [String: SpeakerOutput] = [:]   // key: device UID
    @ObservationIgnored private var silenceWatch: Task<Void, Never>?

    init() {
        devices = audio.outputs()
        audio.onChange = { [weak self] in
            MainActor.assumeIsolated { self?.devicesChanged() }   // onChange fires on the main queue
        }
        _ = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil,
                                                   queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.stopAll() }
        }
        apply()
    }

    func openCaptureSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture")!)
    }

    private func devicesChanged() {
        devices = audio.outputs()
        if engine != nil, tap?.sampleRate != engineRate || defaultOutputDevice() != defaultOutput { stopAll() }
        apply()
    }

    /// Bring the running audio in line with `settings` and `devices`.
    private func apply() {
        guard settings.running else { stopAll(); return }
        if engine == nil { start() } else { syncOutputs() }
    }

    private func start() {
        message = nil
        showsCaptureHint = false
        do {
            let tap = try SystemTap()
            guard let engine = engine_new(tap.sampleRate) else {
                tap.stop()
                message = "Surround cannot use the capture rate of \(tap.sampleRate) Hz."
                return
            }
            self.engine = engine
            self.tap = tap
            engineRate = tap.sampleRate
            defaultOutput = defaultOutputDevice()
            syncOutputs()
            try tap.start(engine: engine)
            watchSilence()
        } catch {
            stopAll()
            message = error.localizedDescription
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
        if let engine { engine_free(engine) }
        engine = nil
        if showsCaptureHint { message = nil; showsCaptureHint = false }
    }

    /// One output per enabled speaker that is present; a changed or vanished device loses its output.
    private func syncOutputs() {
        guard let engine else { return }
        let wanted = Dictionary(devices.filter { settings.speakers[$0.uid]?.enabled == true }.map { ($0.uid, $0) },
                                uniquingKeysWith: { first, _ in first })
        for (uid, output) in outputs where wanted[uid] != output.device {
            output.stop()
            outputs[uid] = nil
        }
        for (uid, device) in wanted where outputs[uid] == nil {
            do { outputs[uid] = try startStereoOutput(engine: engine, device: device) }
            catch { message = "\(device.name): \(error.localizedDescription)" }
        }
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

import SwiftUI

@main
enum Launcher {
    static func main() {
        if CommandLine.arguments.contains("--list-devices") {
            listDevices()
            exit(0)
        }
        prepareHostClock()
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--run-seconds") {
            guard i + 1 < args.count, let seconds = Double(args[i + 1]), seconds > 0 else {
                FileHandle.standardError.write(Data("usage: Surround --run-seconds N [--speaker <uid>]...\n".utf8))
                exit(1)
            }
            let uids = args.indices.dropLast().filter { args[$0] == "--speaker" }.map { args[$0 + 1] }
            let sources = onStopSignals { CFRunLoopStop(CFRunLoopGetMain()) }
            withExtendedLifetime(sources) { exit(run(seconds: seconds, uids: uids)) }
        }
        // Quit through AppKit so applicationWillTerminate tears the audio down.
        let sources = onStopSignals { MainActor.assumeIsolated { NSApp.terminate(nil) } }
        withExtendedLifetime(sources) { SurroundApp.main() }
    }

    /// SIGINT/SIGTERM run `handler` on the main queue instead of killing the process.
    private static func onStopSignals(_ handler: @escaping @Sendable () -> Void) -> [DispatchSourceSignal] {
        [SIGINT, SIGTERM].map { sig in
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler(handler: handler)
            source.resume()
            return source
        }
    }

    /// Agent check: capture to the given speakers for `seconds`, print one JSON line. No UI, no saved settings.
    private static func run(seconds: Double, uids: [String]) -> Int32 {
        let devices = AudioDevices().outputs()
        var tap: SystemTap?
        var engine: OpaquePointer?
        var outputs: [SpeakerOutput] = []
        func stopAll() {   // capture, then outputs, then the engine
            tap?.stop()
            for o in outputs { o.stop() }
            if let engine { engine_free(engine) }
        }
        do {
            let t = try SystemTap()
            tap = t
            guard let e = engine_new(t.sampleRate) else {
                throw AudioError.osStatus(0, "The engine rejected the capture rate \(t.sampleRate) Hz")
            }
            engine = e
            for uid in uids {
                guard let d = devices.first(where: { $0.uid == uid }) else { throw AudioError.deviceGone(uid) }
                outputs.append(try startStereoOutput(engine: e, device: d))
            }
            try t.start(engine: e)
        } catch {
            stopAll()
            FileHandle.standardError.write(Data("Surround: \(error.localizedDescription)\n".utf8))
            return 1
        }

        _ = CFRunLoopRunInMode(.defaultMode, seconds, false)
        let underruns = outputs.map { engine_underruns(engine, $0.slot) }   // before teardown adds its own
        let rate = tap?.sampleRate ?? 0
        stopAll()

        let c = tap?.context?.stats.pointee ?? CaptureStats()
        let rms = c.steps > 0 ? (c.sumSqStepErrorNs / Double(c.steps)).squareRoot() : 0
        let speakers = zip(outputs, underruns).map { o, u in
            Report.Speaker(uid: o.device.uid, underruns: u, callbacks: o.context.stats.pointee.callbacks,
                           peakOut: o.context.stats.pointee.peak)
        }
        let report = Report(captureRate: rate, blocks: c.blocks,
                            stepJitterMs: .init(min: c.minStepErrorNs / 1e6, max: c.maxStepErrorNs / 1e6, rms: rms / 1e6),
                            peakIn: c.peak, speakers: speakers)
        guard let json = try? JSONEncoder().encode(report) else { return 1 }
        print(String(decoding: json, as: UTF8.self))
        return 0
    }

    private struct Report: Encodable {
        struct Jitter: Encodable { let min, max, rms: Double }
        struct Speaker: Encodable { let uid: String; let underruns: UInt64; let callbacks: Int; let peakOut: Float }
        let captureRate: Double
        let blocks: Int
        let stepJitterMs: Jitter
        let peakIn: Float
        let speakers: [Speaker]
    }

    private static func listDevices() {
        let audio = AudioDevices()
        func line(_ d: AudioDevice, _ channels: Int) -> String {
            "\(d.name) | \(d.uid) | \(channels) | \(d.sampleRate) | \(d.isBluetooth) | \(String(format: "%.2f", d.reportedLatencyMs))"
        }
        for d in audio.outputs() { print("output: " + line(d, d.outputChannels)) }
        for d in audio.inputs() { print("input: " + line(d, d.inputChannels)) }
    }
}

struct SurroundApp: App {
    @State private var model = AppModel()
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        MenuBarExtra("Surround", systemImage: "hifispeaker.2") {
            Toggle("Play on all speakers", isOn: $model.settings.running)
                .accessibilityLabel("Play on all speakers")
            if let message = model.message {
                Text(message)
                if model.showsCaptureHint {
                    Button("Open System Settings") { model.openCaptureSettings() }
                        .accessibilityLabel("Open audio capture settings")
                }
                Divider()
            }
            Button("Open room…") {
                NSApp.activate()
                openWindow(id: "room")
            }
            .accessibilityLabel("Open room window")
            Divider()
            Button("Quit") { NSApp.terminate(nil) }
                .accessibilityLabel("Quit Surround")
        }
        roomWindow
    }

    // Unique window, never opened at launch; "Open room…" is the only way in.
    @SceneBuilder private var roomWindow: some Scene {
        Window("Room", id: "room") { SpeakerListView(model: model) }
            .defaultLaunchBehavior(.suppressed)
    }
}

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
                FileHandle.standardError.write(Data("usage: Surround --run-seconds N [--speaker <uid>]... [--nudge <uid>=<ms>]... [--volume <uid>=<0..1>]...\n".utf8))
                exit(1)
            }
            let uids = args.indices.dropLast().filter { args[$0] == "--speaker" }.map { args[$0 + 1] }
            let nudges = pairs("--nudge", in: args), volumes = pairs("--volume", in: args)
            guard let nudges, let volumes else {
                FileHandle.standardError.write(Data("Surround: --nudge and --volume take <uid>=<finite number>.\n".utf8))
                exit(1)
            }
            let sources = onStopSignals { CFRunLoopStop(CFRunLoopGetMain()) }
            withExtendedLifetime(sources) { exit(run(seconds: seconds, uids: uids, nudges: nudges, volumes: volumes)) }
        }
        // Quit through AppKit so applicationWillTerminate tears the audio down.
        let sources = onStopSignals { MainActor.assumeIsolated { NSApp.terminate(nil) } }
        withExtendedLifetime(sources) { SurroundApp.main() }
    }

    /// Every `flag <uid>=<number>` pair; nil if one is malformed.
    private static func pairs(_ flag: String, in args: [String]) -> [String: Double]? {
        var result: [String: Double] = [:]
        for i in args.indices.dropLast() where args[i] == flag {
            guard let eq = args[i + 1].lastIndex(of: "="), let v = Double(args[i + 1][args[i + 1].index(after: eq)...]), v.isFinite
            else { return nil }
            result[String(args[i + 1][..<eq])] = v
        }
        return result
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
    private static func run(seconds: Double, uids: [String], nudges: [String: Double], volumes: [String: Double]) -> Int32 {
        guard !uids.isEmpty else {
            FileHandle.standardError.write(Data("Surround: give at least one --speaker <uid>.\n".utf8))
            return 1
        }
        let devices = AudioDevices().outputs()
        var tap: SystemTap?
        var engine: OpaquePointer?
        var outputs: [SpeakerOutput] = []
        var mix: (addedMs: [Double], totalMs: Double) = ([], 0)
        func stopAll() {   // capture, then outputs, then the engine
            tap?.stop()
            for o in outputs { o.stop() }
            if let engine { engine_free(engine) }
        }
        do {
            // The tap mutes the Mac, so it is made only when every speaker is there, and run only once they play.
            let wanted = try uids.map { uid in
                guard let d = devices.first(where: { $0.uid == uid }) else { throw AudioError.deviceGone(uid) }
                return d
            }
            let t = try SystemTap()
            tap = t
            guard let e = engine_new(t.sampleRate) else {
                throw AudioError.osStatus(0, "The engine rejected the capture rate \(t.sampleRate) Hz")
            }
            engine = e
            for d in wanted { outputs.append(try startOutput(engine: e, device: d)) }
            mix = applyMixing(engine: e, speakers: outputs.map {
                (slot: $0.slot, latencyMs: $0.device.reportedLatencyMs, nudgeMs: nudges[$0.device.uid] ?? 0,
                 volume: Float(volumes[$0.device.uid] ?? 1))
            })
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
        let speakers = zip(outputs.indices, underruns).map { i, u in
            let o = outputs[i]
            return Report.Speaker(uid: o.device.uid, underruns: u, callbacks: o.context.stats.pointee.callbacks,
                                  peakOut: o.context.stats.pointee.peak, inputDisabled: o.inputDisabled,
                                  addedDelayMs: mix.addedMs[i])
        }
        let report = Report(captureRate: rate, blocks: c.blocks,
                            stepJitterMs: .init(min: c.minStepErrorNs / 1e6, max: c.maxStepErrorNs / 1e6, rms: rms / 1e6),
                            peakIn: c.peak, totalDelayMs: mix.totalMs, speakers: speakers)
        guard let json = try? JSONEncoder().encode(report) else { return 1 }
        print(String(decoding: json, as: UTF8.self))
        return 0
    }

    private struct Report: Encodable {
        struct Jitter: Encodable { let min, max, rms: Double }
        struct Speaker: Encodable {
            let uid: String, underruns: UInt64, callbacks: Int, peakOut: Float, inputDisabled: Bool?, addedDelayMs: Double
            enum CodingKeys: CodingKey { case uid, underruns, callbacks, peakOut, inputDisabled, addedDelayMs }
            func encode(to encoder: Encoder) throws {   // written out so a nil inputDisabled prints as null
                var c = encoder.container(keyedBy: CodingKeys.self)
                try c.encode(uid, forKey: .uid)
                try c.encode(underruns, forKey: .underruns)
                try c.encode(callbacks, forKey: .callbacks)
                try c.encode(peakOut, forKey: .peakOut)
                try c.encode(inputDisabled, forKey: .inputDisabled)
                try c.encode(addedDelayMs, forKey: .addedDelayMs)
            }
        }
        let captureRate: Double
        let blocks: Int
        let stepJitterMs: Jitter
        let peakIn: Float
        let totalDelayMs: Double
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
            if let total = model.totalDelayMs { Text("Total delay: \(Int(total.rounded())) ms") }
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

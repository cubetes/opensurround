import AVFoundation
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
        if let i = args.firstIndex(of: "--render-ui") {
            guard i + 1 < args.count else {
                FileHandle.standardError.write(Data("usage: Surround --render-ui <dir>\n".utf8))
                exit(1)
            }
            exit(MainActor.assumeIsolated { UISnapshots.run(dir: args[i + 1]) })   // no audio, no permissions, no saved settings
        }
        if let i = args.firstIndex(of: "--play-file") { exit(playFile(args, at: i)) }
        if let i = args.firstIndex(of: "--run-seconds") {
            guard i + 1 < args.count, let seconds = Double(args[i + 1]), seconds > 0 else {
                FileHandle.standardError.write(Data("usage: Surround --run-seconds N [--speaker <uid>]... [--capture-app <bundle id>]... [--nudge <uid>=<ms>]... [--volume <uid>=<0..1>]... [--eq <uid>=g0,...,g9]... [--scene film|music|game|night]\n".utf8))
                exit(1)
            }
            let eqArgs = args.indices.dropLast().filter { args[$0] == "--eq" }.map { SpeakerSettings.parseEq(args[$0 + 1]) }
            guard !eqArgs.contains(where: { $0 == nil }) else {
                FileHandle.standardError.write(Data("Surround: --eq takes <uid>=<ten comma-separated dB values>.\n".utf8))
                exit(1)
            }
            let eqs = Dictionary(eqArgs.compactMap { $0 }.map { ($0.uid, $0.gains) }, uniquingKeysWith: { _, last in last })
            let uids = args.indices.dropLast().filter { args[$0] == "--speaker" }.map { args[$0 + 1] }
            if args.last == "--eq" || eqs.keys.contains(where: { !uids.contains($0) }) {
                FileHandle.standardError.write(Data("Surround: --eq needs a value, and a UID that is also given with --speaker.\n".utf8))
                exit(1)
            }
            let nudges = pairs("--nudge", in: args), volumes = pairs("--volume", in: args)
            guard let nudges, let volumes else {
                FileHandle.standardError.write(Data("Surround: --nudge and --volume take <uid>=<finite number>.\n".utf8))
                exit(1)
            }
            let scene = sceneFlag(args)
            let sources = onStopSignals { CFRunLoopStop(CFRunLoopGetMain()) }
            let apps = Settings.cleanedApps(args.indices.dropLast().filter { args[$0] == "--capture-app" }.map { args[$0 + 1] })
            withExtendedLifetime(sources) { exit(run(seconds: seconds, uids: uids, apps: apps, nudges: nudges, volumes: volumes, eqs: eqs, scene: scene)) }
        }
        if args.contains("--calibrate") || args.contains("--selftest") {
            let task = Task { exit(await measure(args)) }
            let sources = onStopSignals {
                task.cancel()   // tears down cleanly; the fallback covers waits that ignore cancellation
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    FileHandle.standardError.write(Data("Surround: stopped.\n".utf8))
                    exit(1)
                }
            }
            withExtendedLifetime(sources) { dispatchMain() }
        }
        // Quit through AppKit so applicationWillTerminate tears the audio down.
        let sources = onStopSignals { MainActor.assumeIsolated { NSApp.terminate(nil) } }
        withExtendedLifetime(sources) { SurroundApp.main() }
    }

    /// Agent check: `--calibrate [--mic <uid>] --speaker <uid>... [--repeat N] [--plan] [--no-match-tone]` prints one JSON line per run
    /// (per speaker latency, level, `bandDb`, `eqDb`, `midLevelDb`, `toneLossDb`; and `matchTone`);
    /// `--selftest` calibrates once, then plays through the aligned path and prints the self-test JSON line;
    /// with `--plan` the speakers sit on the room plan's default circle and play its steered 5.1 mix.
    /// Exit 0 when every speaker is heard (and the self-test passes), 2 without microphone access, else 1.
    /// Saved settings are neither read nor written; the Mac's sound is not captured.
    /// `--permission-timeout <s>` (default 60) bounds the wait for an answer to the microphone dialog.
    private static func measure(_ args: [String]) async -> Int32 {
        func fail(_ text: String, _ code: Int32 = 1) -> Int32 {
            FileHandle.standardError.write(Data("Surround: \(text)\n".utf8))
            return code
        }
        let log: @Sendable (String) -> Void = { FileHandle.standardError.write(Data("\($0)\n".utf8)) }
        func values(_ flag: String) -> [String] { args.indices.dropLast().filter { args[$0] == flag }.map { args[$0 + 1] } }
        let uids = values("--speaker")
        let matchTone = !args.contains("--no-match-tone")   // reported with the run; off reports flat curves
        let repeats = values("--repeat").last.map { Int($0) ?? 0 } ?? 1
        guard !uids.isEmpty, repeats > 0 else {
            return fail("usage: Surround --calibrate|--selftest [--mic <uid>] --speaker <uid>... [--repeat N]")
        }
        var timeout = 60.0
        if let text = values("--permission-timeout").last {
            guard let t = Double(text), t.isFinite else { return fail("--permission-timeout takes a number of seconds.") }
            timeout = min(max(t, 1), 600)
        }
        let grant = "to allow the microphone, run this again and click Allow in the macOS dialog, or turn it on in "
            + "System Settings > Privacy & Security > Microphone for the app this was started from (e.g. Terminal)."
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: break
        case .notDetermined:
            log("Surround: asking for microphone access; click Allow in the macOS dialog (waiting up to \(Int(timeout)) s).")
            let giveUp = DispatchWorkItem {   // requestAccess cannot be cancelled, so the timeout ends the process
                FileHandle.standardError.write(Data("Surround: no answer to the microphone dialog; \(grant)\n".utf8))
                exit(2)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: giveUp)
            let granted = await AVCaptureDevice.requestAccess(for: .audio)
            giveUp.cancel()
            guard granted else { return fail("microphone access was not allowed; \(grant)", 2) }
        default:
            return fail("microphone access is not allowed; \(grant)", 2)
        }
        let audio = AudioDevices()
        let inputs = audio.inputs(), devices = audio.outputs()
        guard let mic = values("--mic").last.map({ uid in inputs.first { $0.uid == uid } }) ?? MicInput.builtIn(inputs) else {
            return fail("microphone not found; see --list-devices.")
        }
        // The rate the system tap would deliver: the default output's.
        let rate = devices.first { $0.id == defaultOutputDevice() }?.sampleRate ?? 48000
        guard let engine = engine_new(rate) else { return fail("the engine rejected the rate \(rate) Hz.") }
        engine_set_upmix_mode(engine, 0)   // plain L/R, so the self-test's offsets carry no upmix filter delay
        var outputs: [SpeakerOutput] = []
        defer {   // outputs, then the engine they use
            for o in outputs { o.stop() }
            engine_free(engine)
        }
        func json(_ object: Any) {
            if let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) {
                print(String(decoding: data, as: UTF8.self))
            }
        }
        func rounded(_ v: Double?) -> Any { v.map { ($0 * 100).rounded() / 100 } ?? NSNull() }
        do {
            for uid in uids {
                guard let d = devices.first(where: { $0.uid == uid }) else { throw AudioError.deviceGone(uid) }
                outputs.append(try startOutput(engine: engine, device: d))
            }
            let speakers = outputs.map { (uid: $0.device.uid, slot: $0.slot) }
            var results: [CalibrationResult] = []
            var allHeard = true
            for run in 1...(args.contains("--calibrate") ? repeats : 1) {
                results = try await Calibrator.run(engine: engine, captureRate: rate, mic: mic, speakers: speakers,
                                                 progress: { if let t = $0.text(of: speakers.count) { log(t) } })
                allHeard = allHeard && results.allSatisfy { $0.latencyMs != nil }
                func list(_ v: [Float]?) -> Any { v.map { $0.map { $0.isFinite ? rounded(Double($0)) : NSNull() } } ?? NSNull() }
                json(["run": run, "mic": mic.uid, "matchTone": matchTone, "speakers": results.map {
                    ["uid": $0.uid, "latencyMs": rounded($0.latencyMs.map(Double.init)), "levelDb": rounded($0.levelDb.map(Double.init)),
                     "bandDb": list($0.bandDb), "eqDb": list(matchTone ? $0.tone?.eqDb ?? SpeakerSettings.flatEq : SpeakerSettings.flatEq),
                     "midLevelDb": rounded($0.tone?.midLevelDb.map(Double.init)), "toneLossDb": rounded($0.tone.map { Double($0.lossDb) })]
                }])
            }
            guard args.contains("--selftest") else { return allHeard ? 0 : 1 }
            let latencies = results.compactMap(\.latencyMs)
            guard latencies.count == speakers.count else { return fail("the self-test needs every speaker heard in its calibration.") }
            // --plan: speakers evenly on a 2 m circle round a listener at the origin, first at front-left, then clockwise.
            let plan = args.contains("--plan") ? AppModel.steered(listenerX: 0, listenerY: 0, speakers: speakers.indices.map {
                let p = AppModel.circlePosition(index: $0, count: speakers.count)
                return AppModel.MixInput(x: p.x, y: p.y, width: 0.3, hasBass: false, volume: 1, trimDb: nil)
            }).matrices : nil
            let report = try await SelfTest.run(engine: engine, captureRate: rate, mic: mic, speakers: zip(speakers, latencies).map {
                (uid: $0.uid, slot: $0.slot, latencyMs: Double($1))
            }, matrices: plan, progress: log)
            json(["speakers": report.speakers.map {
                ["uid": $0.uid, "heard": $0.heard, "meanOffsetMs": rounded($0.meanOffsetMs), "spreadMs": rounded($0.spreadMs),
                 "underruns": $0.underruns]
            }, "maxMutualOffsetMs": rounded(report.maxMutualOffsetMs)])
            return report.passed ? 0 : 1
        } catch CalibrationError.silentMicrophone {
            return fail(CalibrationError.silentMicrophone.cliText, 2)
        } catch is CancellationError {
            return fail("stopped.")
        } catch {
            return fail((error as? CalibrationError)?.cliText ?? error.localizedDescription)
        }
    }

    /// Agent check: `--play-file <path> [--seconds N] [--plan] --speaker <uid>... [--volume <uid>=<0..1>]...` plays the
    /// file's sound (no window, no picture) for N seconds or to its end and prints one JSON line with per-speaker
    /// peaks for each second of the file. With `--plan` the speakers sit on the room plan's default circle (first at
    /// front-left, then clockwise) and play its steered 5.1 mix. Exit 0, or 1 with a line on stderr.
    private static func playFile(_ args: [String], at index: Int) -> Int32 {
        func fail(_ text: String) -> Int32 {
            FileHandle.standardError.write(Data("Surround: \(text)\n".utf8))
            return 1
        }
        let uids = args.indices.dropLast().filter { args[$0] == "--speaker" }.map { args[$0 + 1] }
        let seconds = args.firstIndex(of: "--seconds").map { $0 + 1 < args.count ? Double(args[$0 + 1]) ?? -1 : -1 }
        guard index + 1 < args.count, !uids.isEmpty, seconds.map({ $0 > 0 && $0.isFinite }) ?? true, let volumes = pairs("--volume", in: args) else {
            return fail("usage: Surround --play-file <path> [--seconds N] [--plan] --speaker <uid>... [--volume <uid>=<0..1>]...")
        }
        let scene = sceneFlag(args)
        let devices = AudioDevices().outputs()
        let rate = devices.first { $0.id == defaultOutputDevice() }?.sampleRate ?? 48000   // the rate the tap would deliver
        let file: FilePlayer
        do { file = try FilePlayer(url: URL(fileURLWithPath: args[index + 1]), engineRate: rate) } catch {
            return fail(error.localizedDescription)
        }
        guard let engine = engine_new(rate) else { return fail("the engine rejected the rate \(rate) Hz.") }
        let upmixMode = scene?.values?.upmixMode ?? Settings().upmixMode
        engine_set_upmix_mode(engine, UInt32(upmixMode))
        let dialogue = applyScene(scene, to: engine, sourceIsSurround: file.channels == 6)
        var outputs: [SpeakerOutput] = []
        defer {   // feeder, then outputs, then the engine they use
            file.stop()
            for o in outputs { o.stop() }
            engine_free(engine)
        }
        var paused: Set<String> = []
        do {
            let wanted = try uids.map { uid in
                guard let d = devices.first(where: { $0.uid == uid }) else { throw AudioError.deviceGone(uid) }
                return d
            }
            paused = AppModel.paused(devices: wanted, enabled: Set(uids), wiredOnly: scene?.values?.wiredOnly == true)
            guard paused.count < Set(uids).count else { return fail(AppModel.wiredNeededMessage) }
            for d in wanted where !paused.contains(d.uid) { outputs.append(try startOutput(engine: engine, device: d)) }
        } catch { return fail(error.localizedDescription) }
        let volume = { (i: Int) in Float(volumes[outputs[i].device.uid] ?? 1) }
        let matrices = args.contains("--plan") ? AppModel.steered(listenerX: 0, listenerY: 0, speakers: outputs.indices.map {
            let p = AppModel.circlePosition(index: $0, count: outputs.count)
            return AppModel.MixInput(x: p.x, y: p.y, width: 0.3, hasBass: false, volume: volume($0), trimDb: nil)
        }).matrices : outputs.indices.map { AppModel.passThrough(volume: volume($0)) }
        let mix = applyMixing(engine: engine, speakers: outputs.indices.map {
            (slot: outputs[$0].slot, latencyMs: outputs[$0].device.reportedLatencyMs, nudgeMs: 0, matrix: matrices[$0])
        })
        let start = hostNanos(mach_absolute_time()) + FilePlayer.startLeadNs
        let upmixMs = FilePlayer.pictureDelayMs(mixTotalMs: 0, channels: file.channels, upmixMode: upmixMode, rate: rate)
        for (o, added) in zip(outputs, mix.addedMs) {   // each speaker plays second 0 at stamp + base + its added delay (+ 3D upmix)
            o.context.peakOriginNs.store(start + UInt64(((engine_base_ms() + added + upmixMs) * 1e6).rounded()), ordering: .relaxed)
        }
        let done = DispatchSemaphore(value: 0)
        let sources = onStopSignals { done.signal() }
        file.play(engine: engine, startHostNs: start) { done.signal() }
        let limit = seconds ?? .infinity
        withExtendedLifetime(sources) {
            while done.wait(timeout: .now() + 0.005) == .timedOut, file.positionSeconds < limit {
                _ = CFRunLoopRunInMode(.defaultMode, 0, true)   // lets the signal handlers run
            }
        }
        file.stop()   // N seconds pushed (to within a block or two); they play out now
        Thread.sleep(forTimeInterval: (mix.totalMs + upmixMs + Double(FilePlayer.startLeadNs) / 1e6) / 1000)
        let underruns = outputs.map { engine_underruns(engine, $0.slot) }   // before teardown adds its own
        for o in outputs { o.stop() }
        let played = min(Int(min(file.positionSeconds, limit).rounded(.up)), outputs.first?.context.peakSeconds ?? 0)
        func r(_ v: Float) -> NSDecimalNumber { NSDecimalNumber(string: String(format: "%.4f", v)) }   // prints as 0.0125, not 0.012500000000000001
        let report: [String: Any] = [
            "sourceChannels": file.sourceChannels, "channels": file.channels, "duration": (file.duration * 1000).rounded() / 1000,
            "stalls": file.stalls, "scene": scene?.rawValue ?? "none", "night": scene?.values?.night ?? 0, "dialogue": dialogue,
            "pausedByScene": paused.sorted(),
            "speakers": zip(outputs, underruns).map { o, u in
                ["uid": o.device.uid, "peakOut": r(o.context.stats.pointee.peak), "underruns": u,
                 "peakPerSecond": (0..<played).map { r(o.context.secondPeaks[$0]) }] as [String: Any]
            },
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]) else { return fail("no report.") }
        print(String(decoding: data, as: UTF8.self))
        return file.failed ? fail(AppModel.readFailedMessage) : 0
    }

    /// The `--scene` name (film, music, game or night), nil when absent. Anything else exits 1 with a line on stderr.
    private static func sceneFlag(_ args: [String]) -> Scene? {
        guard let i = args.lastIndex(of: "--scene") else { return nil }
        guard i + 1 < args.count, let scene = Scene(rawValue: args[i + 1]), scene.values != nil else {
            FileHandle.standardError.write(Data("Surround: --scene takes film, music, game or night.\n".utf8))
            exit(1)
        }
        return scene
    }

    /// Sends a scene's surround level, night and (effective) dialogue to the engine; returns the dialogue sent.
    @discardableResult
    private static func applyScene(_ scene: Scene?, to engine: OpaquePointer, sourceIsSurround: Bool) -> Float {
        guard let v = scene?.values else { return 0 }
        engine_set_upmix_mode(engine, UInt32(v.upmixMode))
        engine_set_surround_level(engine, AppModel.clampedVolume(v.surroundLevel))
        engine_set_night(engine, AppModel.clampedVolume(v.night))
        let dialogue = AppModel.effectiveDialogue(amount: v.dialogue, mode: v.upmixMode, sourceIsSurround: sourceIsSurround)
        engine_set_dialogue(engine, dialogue)
        return dialogue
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
    private static func run(seconds: Double, uids: [String], apps: [String], nudges: [String: Double], volumes: [String: Double],
                            eqs: [String: [Float]], scene: Scene?) -> Int32 {
        guard !uids.isEmpty else {
            FileHandle.standardError.write(Data("Surround: give at least one --speaker <uid>.\n".utf8))
            return 1
        }
        let devices = AudioDevices().outputs()
        var tap: SystemTap?
        var engine: OpaquePointer?
        var outputs: [SpeakerOutput] = []
        var mix: (addedMs: [Double], totalMs: Double) = ([], 0)
        var matched = 0
        var rate = 0.0
        var paused: Set<String> = []
        var dialogue: Float = 0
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
            paused = AppModel.paused(devices: wanted, enabled: Set(uids), wiredOnly: scene?.values?.wiredOnly == true)
            guard paused.count < Set(uids).count else {   // nothing is started yet
                FileHandle.standardError.write(Data("Surround: \(AppModel.wiredNeededMessage)\n".utf8))
                return 1
            }
            // Chosen apps that are not playing: no tap at all (so nothing is muted), the speakers stay silent.
            // lean: the process list is read once; the app rebuilds on changes, this check does not.
            matched = SystemTap.select(SystemTap.audioProcesses(), chosen: apps, ownPID: getpid()).count
            if apps.isEmpty || matched > 0 { tap = try SystemTap(bundleIDs: apps) }
            rate = tap?.sampleRate ?? AppModel.waitingRate
            guard let e = engine_new(rate) else {
                throw AudioError.osStatus(0, "The engine rejected the capture rate \(rate) Hz")
            }
            engine = e
            dialogue = applyScene(scene, to: e, sourceIsSurround: false)   // the Mac's sound is stereo
            for d in wanted where !paused.contains(d.uid) { outputs.append(try startOutput(engine: e, device: d)) }
            mix = applyMixing(engine: e, speakers: outputs.map {
                (slot: $0.slot, latencyMs: $0.device.reportedLatencyMs, nudgeMs: nudges[$0.device.uid] ?? 0,
                 matrix: AppModel.passThrough(volume: Float(volumes[$0.device.uid] ?? 1)))
            }, eqDb: outputs.map { eqs[$0.device.uid] ?? SpeakerSettings.flatEq })
            try tap?.start(engine: e)
        } catch {
            stopAll()
            FileHandle.standardError.write(Data("Surround: \(error.localizedDescription)\n".utf8))
            return 1
        }

        _ = CFRunLoopRunInMode(.defaultMode, seconds, false)
        let underruns = outputs.map { engine_underruns(engine, $0.slot) }   // before teardown adds its own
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
                            peakIn: c.peak, totalDelayMs: mix.totalMs, captureApps: apps, matchedProcesses: matched, speakers: speakers,
                            scene: scene?.rawValue ?? "none", night: scene?.values?.night ?? 0, dialogue: dialogue,
                            pausedByScene: paused.sorted())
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
        let captureApps: [String]
        let matchedProcesses: Int
        let speakers: [Speaker]
        let scene: String
        let night: Float
        let dialogue: Float
        let pausedByScene: [String]
    }

    private static func listDevices() {
        let audio = AudioDevices()
        func line(_ d: AudioDevice, _ channels: Int, _ latencyMs: Double) -> String {
            "\(d.name) | \(d.uid) | \(channels) | \(d.sampleRate) | \(d.isBluetooth) | \(String(format: "%.2f", latencyMs))"
        }
        for d in audio.outputs() { print("output: " + line(d, d.outputChannels, d.reportedLatencyMs)) }
        for d in audio.inputs() { print("input: " + line(d, d.inputChannels, d.inputLatencyMs)) }
    }
}

struct SurroundApp: App {
    @State private var model = AppModel()
    @Environment(\.openWindow) private var openWindow

    var body: some SwiftUI.Scene {
        MenuBarExtra("Surround", systemImage: "hifispeaker.2") {
            // lean: window style, because a Slider does not render reliably in a plain menu.
            VStack(alignment: .leading, spacing: 8) {
                Toggle("Play on all speakers", isOn: $model.settings.running)
                    .accessibilityLabel("Play on all speakers")
                HStack {
                    Text("Volume")
                    Slider(value: $model.settings.master, in: 0...1)
                        .accessibilityLabel("Master volume")
                        .accessibilityValue("\(Int((model.settings.master * 100).rounded())) percent")
                }
                ScenePicker(model: model)
                if model.settings.scene == .night {
                    Text("Evens out loud moments and softens bass.").font(.caption).foregroundStyle(.secondary)
                }
                if let total = model.totalDelayMs {
                    let text = "\(Int(total.rounded())) ms"
                    HStack {
                        Text("Total delay: \(text)")
                        Spacer()
                        Button("Copy") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(text, forType: .string)
                        }
                        .accessibilityLabel("Copy total delay")
                    }
                }
                if let message = model.message {
                    Text(message).fixedSize(horizontal: false, vertical: true)
                    if model.showsCaptureHint {
                        Button("Open System Settings") { model.openCaptureSettings() }
                            .accessibilityLabel("Open audio capture settings")
                    }
                }
                Divider()
                Button("Open room…") {
                    NSApp.activate()
                    openWindow(id: "room")
                }
                .accessibilityLabel("Open room window")
                Button("Open file…") {
                    if model.openFile() { openWindow(id: "player") }
                }
                .accessibilityLabel("Play a film or music file")
                Button("Quit") { NSApp.terminate(nil) }
                    .accessibilityLabel("Quit Surround")
            }
            .padding(12)
            .frame(width: 280)
        }
        .menuBarExtraStyle(.window)
        roomWindow
        playerWindow
    }

    @SceneBuilder private var playerWindow: some SwiftUI.Scene {
        Window("Player", id: "player") { PlayerView(model: model) }
            .defaultLaunchBehavior(.suppressed)
    }

    // Unique window, never opened at launch; "Open room…" is the only way in.
    @SceneBuilder private var roomWindow: some SwiftUI.Scene {
        Window("Room", id: "room") { SpeakerListView(model: model) }
            .defaultLaunchBehavior(.suppressed)
    }
}

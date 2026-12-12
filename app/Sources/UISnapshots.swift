import AppKit
import CoreAudio
import SwiftUI

/// `Surround --render-ui <dir>`: draws screens with sample data into PNGs, for design review. No audio, no microphone, no
/// permission prompt, no saved settings (`isUnitTestHost` is on for this flag).
@MainActor
enum UISnapshots {
    struct Entry: Codable, Equatable {
        var file: String
        var screen: String
        var state: String
        var appearance: String   // light, dark, contrast
        var textSize: String     // std, largest
    }

    /// A window that stays where it is put, so it can sit off every screen.
    private final class OffscreenWindow: NSWindow {
        override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
        // Controls draw their active look only in the key window; this one is never really key (the app stays in the background).
        override var isKeyWindow: Bool { true }
        override var isMainWindow: Bool { true }
        override var canBecomeKey: Bool { true }
    }

    /// `root` in a real window (its toolbar and inspector are real AppKit), drawn at 2x. `size` is the content size in points.
    /// `ImageRenderer` cannot draw sliders, text fields or pop-ups on macOS; a hosted window can.
    static func render<V: View>(_ root: V, size: CGSize, appearance: NSAppearance.Name) -> NSBitmapImageRep? {
        let host = NSHostingController(rootView: root)
        host.sceneBridgingOptions = [.toolbars, .title]
        let window = OffscreenWindow(contentViewController: host)
        window.styleMask = [.titled, .closable, .resizable, .miniaturizable]
        NSApp.appearance = NSAppearance(named: appearance)   // some AppKit layers read the app's appearance, not the window's
        window.appearance = NSAppearance(named: appearance)
        host.view.appearance = NSAppearance(named: appearance)
        window.setContentSize(size)
        window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        window.orderFrontRegardless()   // a window that was never ordered in lays out no toolbar
        NSApp.activate()   // controls and the title bar draw their active look only in an active app's key window
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        for _ in 0..<6 {   // let SwiftUI settle: layout, toolbar items, inspector, first draw
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
            window.contentView?.superview?.layoutSubtreeIfNeeded()
        }
        guard let frameView = window.contentView?.superview else { return nil }
        let bounds = frameView.bounds
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(bounds.width * 2), pixelsHigh: Int(bounds.height * 2),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = bounds.size   // 2 pixels per point
        frameView.cacheDisplay(in: bounds, to: rep)
        return rep
    }

    /// The sample room of design §7.2.
    static func sample() -> AppModel.SampleState {
        func dev(_ uid: String, _ name: String, _ transport: UInt32) -> AudioDevice {
            AudioDevice(id: AudioDeviceID(abs(uid.hashValue % 1000) + 1), uid: uid, name: name, outputChannels: 2, inputChannels: 0,
                        sampleRate: 48000, transport: transport, reportedLatencyMs: 90, inputLatencyMs: 0)
        }
        var s = AppModel.SampleState()
        s.settings.roomWidth = 4.5; s.settings.roomDepth = 4; s.settings.listenerX = 0; s.settings.listenerY = -0.2
        s.settings.choose(.film)
        s.settings.running = true; s.settings.onboarded = true
        let when = Date(timeIntervalSinceReferenceDate: 800_000_000)
        func sp(_ x: Float, _ y: Float, _ w: Float, bass: Bool, ms: Float, eq: [Float]) -> SpeakerSettings {
            SpeakerSettings(enabled: true, x: x, y: y, width: w, hasBass: bass, measuredLatencyMs: ms, placed: true, eqDb: eq,
                            calibratedAt: when, calibratedDistance: hypot(x, y + 0.2))
        }
        s.settings.speakers = [
            "dell": sp(-0.6, 1.4, 0.5, bass: false, ms: 32, eq: [0, 0, -1, -2, -1, 0, -1, -3, -2, 0]),
            "mba": sp(0.7, 1.1, 0.25, bass: false, ms: 18, eq: [0, 0, 0, -4, -2, -1, 0, -1, -2, -3]),
            "onyx": sp(1.5, -1.5, 0.3, bass: false, ms: 228, eq: [-3, -5, -2, 0, 0, -1, -1, 0, -2, 0]),
            "stage": sp(-1.5, -1.5, 0.6, bass: true, ms: 196, eq: [-6, -4, -1, 0, -1, 0, -2, -2, 0, 0]),
        ]
        s.devices = [dev("dell", "Dell U2724DE", kAudioDeviceTransportTypeDisplayPort),
                     dev("mba", "MacBook Air Speakers", kAudioDeviceTransportTypeBuiltIn),
                     dev("onyx", "HK Onyx Studio", kAudioDeviceTransportTypeBluetooth),
                     dev("stage", "Creative Stage", kAudioDeviceTransportTypeBluetooth),
                     dev("tv", "LG OLED TV — HDMI Audio Output, Living Room", kAudioDeviceTransportTypeHDMI),
                     dev("usb", "USB Audio Device", kAudioDeviceTransportTypeUSB)]
        s.running = true
        s.playing = ["dell", "mba", "onyx", "stage"]
        s.levels = ["dell": 0.62, "mba": 0.48, "onyx": 0.20, "stage": 0.71]
        s.dropoutsLastMinute = ["onyx": 6]
        s.underruns = ["onyx": 7]
        s.totalDelayMs = 309
        s.hasHeardSound = true
        s.roles = Dictionary(uniqueKeysWithValues: zip(s.playing.sorted(), AppModel.roleChannels(
            listenerX: 0, listenerY: -0.2, speakers: s.playing.sorted().map {
                let p = s.settings.speakers[$0]!
                return AppModel.MixInput(x: p.x, y: p.y, width: p.width, hasBass: p.hasBass, volume: 1, trimDb: nil)
            })))
        return s
    }

    /// `index.json` and the PNGs in `dir`. Returns the exit code.
    static func run(dir: String) -> Int32 {
        NSApplication.shared.setActivationPolicy(.accessory)
        let url = URL(fileURLWithPath: dir, isDirectory: true)
        do { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) } catch {
            FileHandle.standardError.write(Data("Surround: cannot create \(dir).\n".utf8))
            return 1
        }
        var index: [Entry] = []
        var failed = false
        for (appearance, name) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
            for (scale, size, window) in [(1.0, "std", CGSize(width: 1120, height: 720)), (1.4, "largest", CGSize(width: 1280, height: 800))] {
                let file = "01-proof-split-inspector-\(name)-\(size).png"
                let model = AppModel(sample: sample())
                guard let rep = render(ProofScreen(model: model, scale: scale), size: window, appearance: appearance),
                      let png = rep.representation(using: .png, properties: [:]),
                      (try? png.write(to: url.appendingPathComponent(file))) != nil else { failed = true; continue }
                index.append(Entry(file: file, screen: "proof", state: "split-inspector", appearance: name, textSize: size))
            }
        }
        let json = try? JSONEncoder().encode(index)
        try? json?.write(to: url.appendingPathComponent("index.json"))
        return failed ? 1 : 0
    }
}

/// The proof screen: a split view with a sidebar, toolbar and inspector, and one of each control the design uses.
struct ProofScreen: View {
    @Bindable var model: AppModel
    var scale: Double
    @State private var selection: String? = "dell"

    private var name: Binding<String> {
        Binding(get: { model.settings.speakers[selection ?? ""]?.name ?? "Dell U2724DE" },
                set: { model.settings.speakers[selection ?? ""]?.name = $0 })
    }

    var body: some View {
        NavigationSplitView {
            List(model.devices, selection: $selection) { d in
                Label(d.name, systemImage: d.isBluetooth ? "hifispeaker" : "speaker.wave.2").tag(d.uid)
            }
            .navigationSplitViewColumnWidth(min: 200, ideal: 240, max: 300)
        } detail: {
            VStack(spacing: 8) {
                Image(systemName: "person.crop.circle").font(.system(size: 48))
                Text("Room plan goes here").font(.system(size: 17 * scale, weight: .bold))
                Text("Listener at the centre. \(model.playing.count) speakers playing.")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .inspector(isPresented: .constant(true)) {
            Form {
                Section("Speaker") {
                    Slider(value: $model.settings.master, in: 0...1) { Text("Volume") }
                    Picker("Mode", selection: $model.settings.upmixMode) {
                        Text("Stereo").tag(0); Text("Ambience").tag(1); Text("3D").tag(2)
                    }
                    Toggle("Match tone", isOn: $model.settings.matchTone)
                    TextField("Name", text: name)
                }
            }
            .formStyle(.grouped)
            .inspectorColumnWidth(min: 280, ideal: 300, max: 360)
        }
        .toolbar {
            ToolbarItem(placement: .navigation) { Toggle("Surround", isOn: $model.settings.running).toggleStyle(.switch) }
            ToolbarItem { Button("Line Up…", systemImage: "waveform") {} }
            ToolbarItem { Button("Add", systemImage: "plus") {} }
        }
        .navigationTitle("Room")
        .font(.system(size: 13 * scale))
    }
}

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
    }

    /// `root` in a real window (its toolbar and inspector are real AppKit), drawn at 2x. `size` is the content size in points;
    /// a height of 0 fits the content. Untitled: just the content, no title bar (the popover).
    /// `ImageRenderer` cannot draw sliders, text fields or pop-ups on macOS; a hosted window can.
    static func render<V: View>(_ root: V, size: CGSize, appearance: NSAppearance.Name, titled: Bool = true) -> NSBitmapImageRep? {
        let host = NSHostingController(rootView: root)
        host.sceneBridgingOptions = [.toolbars, .title]
        let window = OffscreenWindow(contentViewController: host)
        window.styleMask = titled ? [.titled, .closable, .resizable, .miniaturizable] : [.borderless]
        window.isReleasedWhenClosed = false   // the `defer` below closes it; ARC owns it
        window.appearance = NSAppearance(named: appearance)
        host.view.appearance = NSAppearance(named: appearance)
        window.setContentSize(CGSize(width: size.width, height: size.height > 0 ? size.height : host.view.fittingSize.height))
        window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        window.orderFrontRegardless()   // a window that was never ordered in lays out no toolbar
        defer { window.close() }
        for _ in 0..<6 {   // let SwiftUI settle: layout, toolbar items, inspector, first draw
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
            window.contentView?.superview?.layoutSubtreeIfNeeded()
        }
        guard let captured = window.contentView?.superview else { return nil }   // the frame view: it draws the window's background
        let bounds = captured.bounds
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(bounds.width * 2), pixelsHigh: Int(bounds.height * 2),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = bounds.size   // 2 pixels per point
        captured.cacheDisplay(in: bounds, to: rep)
        return rep
    }

    /// The sample room of design §7.2: Film, Onyx stuttering.
    static func sample() -> AppModel.SampleState {
        var nextID: AudioDeviceID = 100   // fixed ids: the same sample every run
        func dev(_ uid: String, _ name: String, _ transport: UInt32, input: Bool = false) -> AudioDevice {
            nextID += 1
            return AudioDevice(id: nextID, uid: uid, name: name, outputChannels: input ? 0 : 2, inputChannels: input ? 1 : 0,
                        sampleRate: 48000, transport: transport, reportedLatencyMs: 90, inputLatencyMs: 0)
        }
        var s = AppModel.SampleState()
        s.settings.roomWidth = 4.5; s.settings.roomDepth = 4; s.settings.listenerX = 0; s.settings.listenerY = -0.2
        s.settings.choose(.film)
        s.settings.running = true; s.settings.onboarded = true
        s.settings.micUID = "iphone"
        s.settings.captureApps = ["com.spotify.client"]
        let when = Calendar.current.date(bySettingHour: 14, minute: 2, second: 0, of: Date()) ?? Date()   // lined up today at 14:02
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
        s.inputs = [dev("iphone", "iPhone Microphone", kAudioDeviceTransportTypeUnknown, input: true)]
        func app(_ id: String, _ name: String) -> AppModel.AudibleApp {
            let icon = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id).map { NSWorkspace.shared.icon(forFile: $0.path) }
            return AppModel.AudibleApp(bundleID: id, name: name, icon: icon, isRunning: true)
        }
        s.audibleApps = [app("com.apple.Music", "Music"), app("com.apple.Safari", "Safari"), app("com.spotify.client", "Spotify")]
        s.running = true
        s.playing = ["dell", "mba", "onyx", "stage"]
        s.levels = ["dell": 0.62, "mba": 0.48, "onyx": 0.20, "stage": 0.71]
        s.dropoutsLastMinute = ["onyx": 6]
        s.underruns = ["onyx": 7]
        s.totalDelayMs = 309
        s.hasHeardSound = true
        for d in s.devices where s.settings.speakers[d.uid] != nil { s.settings.speakers[d.uid]?.name = d.name }   // for a row that is unplugged
        s.roles = roles(of: s)
        return s
    }

    /// Each playing speaker's roles from where it sits.
    private static func roles(of s: AppModel.SampleState) -> [String: [Int]] {
        let uids = s.playing.sorted()
        return Dictionary(uniqueKeysWithValues: zip(uids, AppModel.roleChannels(
            listenerX: s.settings.listenerX, listenerY: s.settings.listenerY, speakers: uids.map {
                let p = s.settings.speakers[$0]!
                return AppModel.MixInput(x: p.x, y: p.y, width: p.width, hasBass: p.hasBass, volume: 1, trimDb: nil)
            }, surroundSource: s.player?.channels == 6)))
    }

    /// The two files of design §7.2.
    static let longNight = AppModel.PlayerState(fileName: "The Long Night.mp4", sourceChannels: 6, channels: 6, hasVideo: true,
                                                isPlaying: true, position: 12 * 60 + 4, duration: 3600 + 48 * 60 + 30)
    static let nightDrive = AppModel.PlayerState(fileName: "Night Drive.m4a", sourceChannels: 2, channels: 2, hasVideo: false,
                                                 isPlaying: true, position: 42, duration: 3 * 60 + 58, title: "Night Drive", artist: "Coastal Lights")

    // MARK: state variants (each says only what differs from the base)

    /// Healthy: nobody stutters, scene Music.
    private static func healthy(_ s: inout AppModel.SampleState) {
        s.dropoutsLastMinute = [:]; s.underruns = [:]; s.settings.choose(.music)
    }

    private static func off(_ s: inout AppModel.SampleState) {
        s.settings.running = false; s.running = false
        s.playing = []; s.levels = [:]; s.roles = [:]; s.totalDelayMs = nil; s.hasHeardSound = false
        s.dropoutsLastMinute = [:]; s.underruns = [:]
    }

    private static func captureBlocked(_ s: inout AppModel.SampleState) {
        s.showsCaptureHint = true; s.message = AppModel.captureHint; s.hasHeardSound = false
        s.levels = s.levels.mapValues { _ in 0 }
    }

    private static func nobodyTicked(_ s: inout AppModel.SampleState) {
        for uid in s.settings.speakers.keys { s.settings.speakers[uid]?.enabled = false }
        s.playing = []; s.levels = [:]; s.roles = [:]; s.totalDelayMs = nil; s.dropoutsLastMinute = [:]; s.underruns = [:]
        s.message = AppModel.noSpeakerMessage
    }

    private static func game(_ s: inout AppModel.SampleState) {   // the two Bluetooth speakers are paused, so the delay drops
        s.settings.choose(.game)
        s.playing = ["dell", "mba"]
        s.levels = s.levels.filter { s.playing.contains($0.key) }; s.roles = s.roles.filter { s.playing.contains($0.key) }
        s.dropoutsLastMinute = [:]; s.underruns = [:]
        s.totalDelayMs = 92
    }

    /// Creative Stage unplugged while playing.
    private static func lost(_ s: inout AppModel.SampleState) {
        s.devices.removeAll { $0.uid == "stage" }
        s.lostDuringPlay = ["stage"]; s.playing.remove("stage"); s.levels["stage"] = nil; s.roles["stage"] = nil
    }

    /// Nobody is behind the listener.
    private static func noRear(_ s: inout AppModel.SampleState) {
        s.settings.speakers["onyx"]?.x = 1.4; s.settings.speakers["onyx"]?.y = 1.0
        s.settings.speakers["stage"]?.x = -1.6; s.settings.speakers["stage"]?.y = 0.9
        s.noSurroundBehind = true
        s.roles = roles(of: s)
    }

    /// Onyx moved 1 m since the line-up.
    private static func moved(_ s: inout AppModel.SampleState) {
        s.settings.speakers["onyx"]?.x = 0.5
        s.roles = roles(of: s)
    }

    private static func notHeard(_ s: inout AppModel.SampleState) { s.notHeard = ["stage"] }

    /// Onyx, which has an older measured delay, was not heard in this run.
    private static func onyxNotHeard(_ s: inout AppModel.SampleState) { s.notHeard = ["onyx"] }

    /// No speaker has been lined up: delays are the Mac's guess and no tone is known.
    private static func unmeasured(_ s: inout AppModel.SampleState) {
        for uid in s.settings.speakers.keys {
            s.settings.speakers[uid]?.measuredLatencyMs = nil; s.settings.speakers[uid]?.calibratedAt = nil
            s.settings.speakers[uid]?.calibratedDistance = nil; s.settings.speakers[uid]?.eqDb = SpeakerSettings.flatEq
        }
    }

    /// The TV, with its long name, ticked and playing at the front.
    private static func longName(_ s: inout AppModel.SampleState) {
        s.settings.speakers["tv"] = SpeakerSettings(enabled: true, x: 0, y: 1.8, width: 0.3, placed: true,
                                                    name: s.devices.first { $0.uid == "tv" }?.name)
        s.playing.insert("tv"); s.levels["tv"] = 0.4
        s.roles = roles(of: s)
    }

    // MARK: line-up sheet states

    private static let order = ["dell", "mba", "onyx", "stage"]

    /// The sheet's earlier pages: a run is on, or has ended.
    private static func running(_ s: inout AppModel.SampleState) {
        s.calibrating = true; s.calibrationOrder = order; s.calibrationPhase = .playing(1)
    }

    private static func finished(_ s: inout AppModel.SampleState) {
        s.calibrationOrder = order; s.lineUpOutcome = .finished
    }

    private static func syncPass(_ s: inout AppModel.SampleState) {
        let at = Calendar.current.date(bySettingHour: 14, minute: 5, second: 0, of: Date()) ?? Date()
        s.syncCheck = SyncCheck(passed: true, maxOffsetMs: 3, worstUID: "mba", worstOffsetMs: 3, unheard: [], at: at)
    }

    private static func syncFail(_ s: inout AppModel.SampleState) {
        let at = Calendar.current.date(bySettingHour: 14, minute: 5, second: 0, of: Date()) ?? Date()
        s.syncCheck = SyncCheck(passed: false, maxOffsetMs: 9, worstUID: "onyx", worstOffsetMs: 9, unheard: [], at: at)
    }

    private static func failed(_ failure: CalibrationFailure) -> Edit {
        { s in s.calibrationOrder = order; s.lineUpOutcome = .failed(failure); s.showsMicHint = failure == .micNotAllowed }
    }

    // MARK: set-up and player states

    /// Only Dell is ticked: the Mac's own output, as set-up offers it.
    private static func onlyDell(_ s: inout AppModel.SampleState) {
        for uid in s.settings.speakers.keys where uid != "dell" { s.settings.speakers[uid]?.enabled = false }
        s.playing = ["dell"]; s.levels = s.levels.filter { $0.key == "dell" }; s.roles = s.roles.filter { $0.key == "dell" }
        s.dropoutsLastMinute = [:]; s.underruns = [:]
    }

    /// Sound arrives, but Onyx stays silent.
    private static func onyxSilent(_ s: inout AppModel.SampleState) { s.levels["onyx"] = 0 }

    private static func paused(_ s: inout AppModel.SampleState) { s.player?.isPlaying = false }

    private static func unreadable(_ s: inout AppModel.SampleState) {
        s.player = nil
        s.openError = AppModel.OpenError(fileName: "Holiday.mkv", kind: .unreadable)
    }

    // MARK: the table

    /// One picture: its place in the list, what it shows, how it is drawn.
    struct Shot {
        var number: Int
        var screen: String
        var state: String
        var appearance: String   // light, dark, contrast
        var textSize: String     // std, largest
        var size: CGSize         // content size in points; height 0 fits the content
        var titled = true
        var sample: () -> AppModel.SampleState
        var view: (AppModel) -> AnyView

        var file: String { String(format: "%02d-%@-%@-%@-%@.png", number, screen, state, appearance, textSize) }
        var entry: Entry { Entry(file: file, screen: screen, state: state, appearance: appearance, textSize: textSize) }
    }

    private typealias Edit = @MainActor (inout AppModel.SampleState) -> Void

    private static func popover(_ n: Int, _ state: String, _ appearance: String, _ textSize: String = "std", sourcesOpen: Bool = false,
                                edits: [Edit] = []) -> Shot {
        Shot(number: n, screen: "popover", state: state, appearance: appearance, textSize: textSize, size: CGSize(width: 340, height: 0),
             titled: false, sample: { var s = sample(); for e in edits { e(&s) }; return s },
             view: { AnyView(MenuPopover(model: $0, sourcesOpen: sourcesOpen, screenHeight: 900)) })   // a fixed screen: the same picture on every Mac
    }

    private static func icons(_ n: Int, _ appearance: String) -> Shot {
        Shot(number: n, screen: "menubar", state: "icons", appearance: appearance, textSize: "std", size: CGSize(width: 240, height: 64),
             titled: false, sample: { AppModel.SampleState() }, view: { _ in AnyView(MenuBarIcons(dark: appearance == "dark")) })
    }

    /// The Room window, 1120 x 720 (1280 x 800 at Largest). `selected` is the speaker open in the inspector, `dragging` one shown mid-drag, `suggesting` the placement helper open.
    private static func room(_ n: Int, _ state: String, _ appearance: String, _ textSize: String = "std", selected: String? = nil,
                             dragging: String? = nil, suggesting: Bool = false, edits: [Edit] = []) -> Shot {
        Shot(number: n, screen: "room", state: state, appearance: appearance, textSize: textSize,
             size: textSize == "largest" ? CGSize(width: 1280, height: 800) : CGSize(width: 1120, height: 720),
             sample: { var s = sample(); for e in edits { e(&s) }; return s },
             view: { AnyView(RoomWindow(model: $0, selection: selected, dragging: dragging, suggesting: suggesting)) })
    }

    /// The line-up sheet, 520 pt wide, as tall as its content. It is a sheet over the Room window; drawn alone, on the window colour.
    private static func lineUp(_ n: Int, _ state: String, _ appearance: String, _ textSize: String = "std", edits: [Edit] = []) -> Shot {
        Shot(number: n, screen: "lineup", state: state, appearance: appearance, textSize: textSize, size: CGSize(width: 520, height: 0),
             titled: false, sample: { var s = sample(); for e in edits { e(&s) }; return s },
             view: { AnyView(LineUpPanel(model: $0)) })
    }

    /// The set-up flow at `step`, 760 × 620. `silentFor` says how long speakers have been silent (the clock is not running in a picture).
    private static func setUp(_ n: Int, _ state: String, _ appearance: String, _ textSize: String = "std", step: SetUp.Step,
                              silentFor: [String: Double] = [:], edits: [Edit] = []) -> Shot {
        Shot(number: n, screen: "setup", state: state, appearance: appearance, textSize: textSize, size: Onboarding.size,
             sample: { var s = sample(); s.settings.onboarded = false; for e in edits { e(&s) }; return s },
             view: { AnyView(Onboarding(model: $0, step: step, silentFor: silentFor)) })
    }

    /// The Player window: video 960 × 600, sound only 420 × 520, and the error page 420 × 300.
    private static func player(_ n: Int, _ state: String, _ appearance: String, _ textSize: String = "std", size: CGSize,
                               edits: [Edit]) -> Shot {
        Shot(number: n, screen: "player", state: state, appearance: appearance, textSize: textSize, size: size,
             sample: { var s = sample(); for e in edits { e(&s) }; return s }, view: { AnyView(PlayerView(model: $0)) })
    }

    private static let videoSize = CGSize(width: 960, height: 600), audioSize = CGSize(width: 420, height: 520)

    /// Design §7.3, rows 01 to 48, and 49 to 50 from the plan's task 17b (ruled: the table grows from 48 to 50).
    static let table: [Shot] = [
        icons(1, "light"),
        icons(2, "dark"),
        popover(3, "off", "light", edits: [off]),
        popover(4, "on", "light", edits: [healthy]),
        popover(5, "on", "dark", edits: [healthy]),
        popover(6, "stutter", "light"),
        popover(7, "capture", "dark", edits: [captureBlocked]),
        popover(8, "nospeaker", "light", edits: [nobodyTicked]),
        popover(9, "source", "light", sourcesOpen: true, edits: [healthy]),
        popover(10, "file", "light", edits: [healthy, { $0.player = longNight }]),
        popover(11, "game", "dark", edits: [game]),
        popover(12, "on", "light", "largest"),
        room(13, "healthy", "light", edits: [healthy]),
        room(14, "healthy", "dark", edits: [healthy]),
        room(15, "speaker", "light", selected: "onyx"),
        room(16, "speaker", "dark", "largest", selected: "dell", edits: [healthy]),
        room(17, "guess", "light", selected: "dell", edits: [healthy, unmeasured]),
        room(18, "lost", "light", edits: [healthy, lost]),
        room(19, "norear", "light", edits: [healthy, noRear]),
        room(20, "moved", "dark", edits: [healthy, moved]),
        room(21, "notheard", "light", selected: "stage", edits: [healthy, notHeard]),
        room(22, "longname", "light", selected: "tv", edits: [healthy, longName]),
        room(23, "empty", "light", edits: [healthy, nobodyTicked]),
        room(24, "healthy", "light", "largest", edits: [healthy]),
        room(25, "healthy", "contrast", edits: [healthy]),
        room(26, "dragging", "light", dragging: "stage", edits: [healthy]),
        lineUp(27, "prepare", "light", edits: [healthy]),
        lineUp(28, "running", "light", edits: [healthy, running]),
        lineUp(29, "running", "dark", edits: [healthy, running]),
        lineUp(30, "results", "light", edits: [healthy, finished, onyxNotHeard]),
        lineUp(31, "syncpass", "light", edits: [healthy, finished, syncPass]),
        lineUp(32, "syncfail", "dark", edits: [healthy, finished, syncFail]),
        lineUp(33, "micblocked", "light", edits: [healthy, failed(.micNotAllowed)]),
        lineUp(34, "micdropped", "light", edits: [healthy, failed(.droppedAudio)]),
        lineUp(35, "results", "light", "largest", edits: [healthy, finished, onyxNotHeard]),
        setUp(36, "1-welcome", "light", step: .welcome, edits: [healthy]),
        setUp(37, "2-speakers", "light", step: .speakers, edits: [healthy, onlyDell]),
        setUp(38, "3-place", "light", step: .place, edits: [healthy]),
        setUp(39, "4-listen", "light", step: .listen, silentFor: ["onyx": 6], edits: [healthy, onyxSilent]),
        setUp(40, "4-capture", "light", step: .listen, edits: [healthy, captureBlocked]),
        setUp(41, "5-micblocked", "dark", step: .lineUp, edits: [healthy, failed(.micNotAllowed)]),
        setUp(42, "6-done", "light", step: .done, edits: [healthy]),
        setUp(43, "2-speakers", "dark", "largest", step: .speakers, edits: [healthy, onlyDell]),
        player(44, "video", "light", size: videoSize, edits: [healthy, { $0.player = longNight }]),
        player(45, "video", "dark", size: videoSize, edits: [healthy, { $0.player = longNight }, paused]),
        player(46, "audio", "light", size: audioSize, edits: [healthy, { $0.player = nightDrive }]),
        player(47, "error", "light", size: CGSize(width: 420, height: 300), edits: [healthy, unreadable]),
        player(48, "audio", "dark", "largest", size: CGSize(width: 420, height: 560), edits: [healthy, { $0.player = nightDrive }]),
        room(49, "suggest", "light", suggesting: true, edits: [healthy]),
        room(50, "suggest", "dark", suggesting: true, edits: [healthy]),
    ]

    /// The shot a `--show-ui` argument names: its number ("04"), its `screen-state` ("popover-on", the first), or its file name.
    static func shot(named name: String) -> Shot? {
        table.first { String(format: "%02d", $0.number) == name || "\($0.screen)-\($0.state)" == name || $0.file == name }
    }

    private static let appearances: [String: NSAppearance.Name] = ["light": .aqua, "dark": .darkAqua, "contrast": .accessibilityHighContrastAqua]

    /// A shot's model: its sample, at its text size.
    private static func model(for shot: Shot, textScale: Double) -> AppModel {
        var s = shot.sample()
        s.settings.textScale = textScale
        return AppModel(sample: s)
    }

    private static func textScale(_ size: String) -> Double { size == "largest" ? 1.4 : 1.0 }

    /// `index.json` and the PNGs in `dir`. Returns the exit code.
    static func run(dir: String, shots: [Shot] = table) -> Int32 {
        NSApplication.shared.setActivationPolicy(.accessory)
        let url = URL(fileURLWithPath: dir, isDirectory: true)
        do { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) } catch {
            FileHandle.standardError.write(Data("Surround: cannot create \(dir).\n".utf8))
            return 1
        }
        var index: [Entry] = []
        var failed = false
        for shot in shots {
            let m = model(for: shot, textScale: textScale(shot.textSize))
            guard let rep = render(shot.view(m), size: shot.size, appearance: appearances[shot.appearance] ?? .aqua, titled: shot.titled),
                  let png = rep.representation(using: .png, properties: [:]),
                  (try? png.write(to: url.appendingPathComponent(shot.file))) != nil else { failed = true; continue }
            index.append(shot.entry)
        }
        let json = try? JSONEncoder().encode(index)
        try? json?.write(to: url.appendingPathComponent("index.json"))
        return failed ? 1 : 0
    }

    /// `--show-ui <name> [--dark] [--largest]`: the shot in one ordinary window, until it is closed or the app quits.
    /// Same sample, same guard as `run`: no audio, no microphone, no permission request, no saved settings.
    static func show(name: String, dark: Bool, largest: Bool) -> Int32 {
        guard let shot = shot(named: name) else {
            FileHandle.standardError.write(Data("Surround: no picture called \(name); try 04, popover-on or a file name from --render-ui.\n".utf8))
            return 1
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let scale = largest ? 1.4 : textScale(shot.textSize)
        let host = NSHostingController(rootView: shot.view(model(for: shot, textScale: scale)))
        host.sceneBridgingOptions = [.toolbars, .title]
        let window = NSWindow(contentViewController: host)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.title = shot.file
        window.appearance = NSAppearance(named: dark ? .darkAqua : appearances[shot.appearance] ?? .aqua)
        window.setContentSize(CGSize(width: shot.size.width, height: shot.size.height > 0 ? shot.size.height : host.view.fittingSize.height))
        window.center()
        window.isReleasedWhenClosed = false
        let closing = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { _ in
            MainActor.assumeIsolated { NSApp.terminate(nil) }
        }
        window.makeKeyAndOrderFront(nil)
        app.activate()
        app.run()
        NotificationCenter.default.removeObserver(closing)
        return 0
    }
}

/// Design §3.8: the three menu bar symbols at 16 pt on a strip coloured like the menu bar, each with its state word below.
struct MenuBarIcons: View {
    var dark: Bool

    var body: some View {
        let strip = dark ? Color(red: 0x2B / 255, green: 0x2B / 255, blue: 0x2B / 255) : Color(red: 0xF6 / 255, green: 0xF6 / 255, blue: 0xF6 / 255)
        let states = [("Off", Problems.menuBarSymbol(running: false, problems: [])),
                      ("On", Problems.menuBarSymbol(running: true, problems: [])),
                      ("Problem", Problems.menuBarSymbol(running: true, problems: [.lost("x")]))]
        VStack(spacing: 8) {
            HStack(spacing: 0) {
                ForEach(states, id: \.0) { Image(systemName: $0.1).font(.system(size: 16)).frame(maxWidth: .infinity) }
            }
            .frame(height: 24)
            .background(strip)
            HStack(spacing: 0) {
                ForEach(states, id: \.0) { Text($0.0).textStyle(.caption).foregroundStyle(Style.helper).frame(maxWidth: .infinity) }
            }
        }
        .frame(width: 240, height: 64, alignment: .top)
    }
}

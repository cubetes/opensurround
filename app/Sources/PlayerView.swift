import AVFoundation
import SwiftUI

/// A file's title, artist and artwork from its common metadata (design §3.6). Empty where the file has none.
enum PlayerMetadata {
    struct Info { var title: String?; var artist: String?; var artwork: NSImage? }

    @MainActor static func load(_ url: URL) async -> Info {
        let asset = AVURLAsset(url: url)
        guard let items = try? await asset.load(.commonMetadata) else { return Info() }
        func text(_ id: AVMetadataIdentifier) async -> String? {
            guard let item = AVMetadataItem.metadataItems(from: items, filteredByIdentifier: id).first,
                  let value = try? await item.load(.stringValue), !value.isEmpty else { return nil }
            return value
        }
        var artwork: NSImage?
        if let item = AVMetadataItem.metadataItems(from: items, filteredByIdentifier: .commonIdentifierArtwork).first,
           let data = try? await item.load(.dataValue) { artwork = NSImage(data: data) }
        return Info(title: await text(.commonIdentifierTitle), artist: await text(.commonIdentifierArtist), artwork: artwork)
    }
}

/// "5.1" or "Stereo" in a capsule (design §3.6). One component for the popover's now-playing row and the Player window.
struct ChannelBadge: View {
    var channels: Int
    @Environment(\.colorSchemeContrast) private var contrast

    private var surround: Bool { channels == 6 }

    var body: some View {
        Text(PlayerView.badgeWords(channels: channels)).textStyle(.captionSemibold)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(Capsule().inset(by: 0.5).stroke(contrast == .increased ? Color.primary : Style.outline, lineWidth: contrast == .increased ? 2 : 1))
            .padding(1)   // the stroke stays off the view's edge, so it is not cut flat there
            .fixedSize()
            .help(PlayerView.badgeHelp(channels: channels))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Sound")
            .accessibilityValue(surround ? "5.1 surround" : "Stereo")
    }
}

/// The Player window (design §3.6): the open file's picture or album view with its controls, or why it would not open.
/// Closing the window stops the file.
struct PlayerView: View {
    let model: AppModel
    @Environment(\.dismissWindow) private var dismissWindow
    private enum Control { case play, stop, choose }
    @FocusState private var focus: Control?

    /// The file that just ended, while nothing else is open: the window keeps its size and offers Play Again.
    private var ended: AppModel.EndedFile? { model.player == nil && model.openError == nil ? model.endedFile : nil }

    var body: some View {
        let scale = model.settings.textScale
        Group {
            if let p = model.player ?? ended?.state {
                if p.hasVideo { video(p) } else { album(p) }
            } else if let e = model.openError {
                failure(e)
            } else {
                VStack(spacing: 8) {
                    Text("No file is playing.")
                    Button("Open file…") { model.openFile() }.accessibilityLabel("Open file").accessibilityHint("Opens a film or music file.")
                }
                .padding(24).frame(minWidth: 360, minHeight: 200)
            }
        }
        .textStyle(.body)
        .environment(\.textScale, scale)
        .background { shortcuts }
        .navigationTitle(model.player?.fileName ?? model.openError?.fileName ?? model.endedFile?.state.fileName ?? "Player")
        .onDisappear { model.stopFile(); model.clearOpenError() }
    }

    /// Space plays and pauses from anywhere in the window except on a focused control (it presses that one), ⌘. stops,
    /// ⌘W closes (an `LSUIElement` app has no menu bar).
    private var shortcuts: some View {
        Group {
            Button("") { play() }.keyboardShortcut(.space, modifiers: [])
                .disabled(focus != nil || model.player?.isStarting == true || (model.player == nil && ended == nil))
            Button("") { model.stopFile() }.keyboardShortcut(".")
            Button("") { dismissWindow(id: "player") }.keyboardShortcut("w")
        }
        .frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
    }

    // MARK: video

    private func video(_ p: AppModel.PlayerState) -> some View {
        VStack(spacing: 0) {
            Group {
                if let picture = model.picture {
                    // lean: no subtitles; an AVPlayerItemLegibleOutput on the picture would attach here.
                    PictureView(player: picture)
                } else {
                    isUnitTestHost ? Color(white: 0.12) : Color.black   // before the picture is made (and at its end); pictures show it dark grey
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityHidden(true)
            HStack(spacing: 8) {
                playButton(p)
                stopButton
                Text(elapsed(p)).textStyle(.callout).monospacedDigit().accessibilityHidden(true)
                position(p)
                Text(Self.time(p.duration)).textStyle(.callout).monospacedDigit().accessibilityHidden(true)
                ChannelBadge(channels: p.channels)
            }
            .padding(.horizontal, 16).frame(height: 60).frame(maxWidth: .infinity)
            .background(.bar)
        }
        .frame(minWidth: 640, idealWidth: 960, minHeight: 420, idealHeight: 600)
    }

    // MARK: sound only

    private func album(_ p: AppModel.PlayerState) -> some View {
        VStack(spacing: 16) {
            Group {
                if let art = p.artwork {
                    Image(nsImage: art).resizable().scaledToFill()
                } else {
                    ZStack {
                        Color(nsColor: .quaternaryLabelColor)
                        Image(systemName: "music.note").font(.system(size: 64)).foregroundStyle(Style.helper)
                    }
                }
            }
            .frame(width: 280, height: 280).clipShape(RoundedRectangle(cornerRadius: 12))
            .accessibilityHidden(true)
            VStack(spacing: 4) {
                Text(p.title ?? p.fileName).textStyle(.title3).lineLimit(2).multilineTextAlignment(.center)
                if let artist = p.artist { Text(artist).textStyle(.body).foregroundStyle(Style.helper).lineLimit(1) }
            }
            Spacer(minLength: 0)
            HStack(spacing: 8) {
                Text(elapsed(p)).textStyle(.callout).monospacedDigit().accessibilityHidden(true)
                position(p)
                Text(Self.time(p.duration)).textStyle(.callout).monospacedDigit().accessibilityHidden(true)
            }
            HStack(spacing: 16) { playButton(p); stopButton }
                .frame(maxWidth: .infinity)   // the transport is centred under the artwork, the badge sits at the trailing edge
                .overlay(alignment: .trailing) { ChannelBadge(channels: p.channels) }
        }
        .padding(24)
        .frame(width: 420, height: 520 + (model.settings.textScale - 1) * 100)   // fixed (design §3.6), but taller with larger text
    }

    // MARK: parts

    private func elapsed(_ p: AppModel.PlayerState) -> String { p.isStarting ? "Starting…" : Self.time(p.position, total: p.duration) }

    /// Play or pause, or play the ended file again.
    private func play() {
        if let ended { model.open(ended.url) } else if model.player != nil { model.playPause() }
    }

    private func playButton(_ p: AppModel.PlayerState) -> some View {
        Button { play() } label: {
            Group {
                if p.isStarting { ProgressView().controlSize(.small) }
                else { Image(systemName: ended != nil ? "arrow.counterclockwise" : p.isPlaying ? "pause.fill" : "play.fill").font(.system(size: 17)).foregroundStyle(.primary) }
            }
            .frame(width: 32, height: 32).contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .focused($focus, equals: .play)
        .disabled(p.isStarting)
        .accessibilityLabel(Self.playLabel(starting: p.isStarting, playing: p.isPlaying, ended: ended != nil))
    }

    private var stopButton: some View {
        Button { model.stopFile() } label: { Image(systemName: "stop.fill").foregroundStyle(.primary).frame(width: 28, height: 28).contentShape(Rectangle()) }
            .buttonStyle(.borderless)
            .focused($focus, equals: .stop)
            .accessibilityLabel("Stop")
    }

    /// A progress bar, not a slider: jumping to a point does not exist yet.
    private func position(_ p: AppModel.PlayerState) -> some View {
        ProgressView(value: min(max(p.position, 0), p.duration), total: max(p.duration, 0.001))
            .help("Jumping to a point isn’t available yet.")
            .accessibilityLabel("Position")
            .accessibilityValue(Self.positionSpoken(position: p.position, duration: p.duration))
    }

    private func failure(_ e: AppModel.OpenError) -> some View {
        let copy = Self.errorCopy(e)
        return VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor).font(.system(size: 32)).accessibilityHidden(true)
            Text(copy.title).textStyle(.title2).multilineTextAlignment(.center)
                .lineLimit(2).truncationMode(.middle).help(copy.title)   // a long file name must not push the page past the fixed window
            Text(copy.body).multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            Button("Choose Another File…") { model.openFile() }.buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction).focused($focus, equals: .choose)
        }
        .frame(width: 360)
        .accessibilityElement(children: .contain)
        .padding(24).frame(width: 420, height: 300 + (model.settings.textScale - 1) * 200)   // fixed, but taller with larger text
    }

    // MARK: words (pure)

    /// m:ss under an hour, else h:mm:ss. Give the total so the elapsed time takes the total's form ("0:12:04" of 1:48:30).
    static func time(_ seconds: Double, total: Double = 0) -> String {
        let s = seconds.isFinite ? max(Int(seconds), 0) : 0
        return max(s, total.isFinite ? Int(total) : 0) < 3600 ? String(format: "%d:%02d", s / 60, s % 60) : String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
    }

    /// "12 minutes 4 seconds": the parts that are not zero. `dropSeconds` leaves the seconds out of a long time.
    static func spoken(_ seconds: Double, dropSeconds: Bool = false) -> String {
        let s = seconds.isFinite ? max(Int(seconds), 0) : 0
        let parts = [(s / 3600, "hour"), (s / 60 % 60, "minute"), (dropSeconds && s >= 3600 ? 0 : s % 60, "second")]
            .filter { $0.0 > 0 }.map { "\($0.0) \($0.1)\($0.0 == 1 ? "" : "s")" }
        return parts.isEmpty ? "0 seconds" : parts.joined(separator: " ")
    }

    /// The progress bar's VoiceOver value (design §5.6): "12 minutes 4 seconds of 1 hour 48 minutes".
    static func positionSpoken(position: Double, duration: Double) -> String {
        "\(spoken(position)) of \(spoken(duration, dropSeconds: true))"
    }

    /// The play button's VoiceOver label: not "Pause" while the file is still starting.
    static func playLabel(starting: Bool, playing: Bool, ended: Bool) -> String {
        ended ? "Play Again" : starting ? "Starting" : playing ? "Pause" : "Play"
    }

    static func badgeWords(channels: Int) -> String { channels == 6 ? "5.1" : "Stereo" }

    static func badgeHelp(channels: Int) -> String {
        channels == 6 ? "5.1: real surround from the file. Each sound comes from where the film-maker put it."
                      : "Stereo: OpenSurround spreads it using your Surround setting (3D, Ambience or Stereo)."
    }

    /// Title and body of the error page (design §3.6).
    static func errorCopy(_ e: AppModel.OpenError) -> (title: String, body: String) {
        switch e.kind {
        case .unreadable: ("Can’t play “\(e.fileName)”", "macOS can’t open this kind of file. MP4, MOV and M4A files work. MKV files don’t yet.")
        case .protected: ("“\(e.fileName)” is copy-protected", "OpenSurround can’t play protected films or music.")
        case .noSound: ("“\(e.fileName)” has no sound", "Choose a file with sound.")
        }
    }
}

/// The muted picture, aspect-fit on black.
private struct PictureView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let layer = AVPlayerLayer(player: player)
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = .black
        view.layer = layer   // layer-hosting: set before wantsLayer
        view.wantsLayer = true
        return view
    }

    func updateNSView(_ view: NSView, context: Context) { (view.layer as? AVPlayerLayer)?.player = player }
}

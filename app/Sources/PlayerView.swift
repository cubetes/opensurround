import AVFoundation
import SwiftUI

/// The open file: its picture (or name and channel badge), play/pause, stop and time. Closing the window stops it.
struct PlayerView: View {
    let model: AppModel

    var body: some View {
        Group {
            if let p = model.player {
                VStack(spacing: 0) {
                    if p.hasVideo, let picture = model.picture {
                        // lean: no subtitles; an AVPlayerItemLegibleOutput on the picture would attach here.
                        PictureView(player: picture).frame(minWidth: 480, minHeight: 270)
                    } else {
                        VStack(spacing: 8) {
                            Text(p.fileName).font(.title3).multilineTextAlignment(.center)
                            badge(p)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .padding()
                    }
                    controls(p).padding(12)
                }
            } else {
                VStack(spacing: 8) {
                    Text("No file is playing.")
                    Button("Open file…") { model.openFile() }
                        .accessibilityLabel("Open a film or music file")
                }
                .padding()
            }
        }
        .frame(minWidth: 360, minHeight: 200)
        .navigationTitle(model.player?.fileName ?? "Player")
        .onDisappear { model.stopFile() }
    }

    private func controls(_ p: AppModel.PlayerState) -> some View {
        HStack {
            Button { model.playPause() } label: { Image(systemName: p.isPlaying ? "pause.fill" : "play.fill") }
                .accessibilityLabel(p.isPlaying ? "Pause" : "Play")
            Button { model.stopFile() } label: { Image(systemName: "stop.fill") }
                .accessibilityLabel("Stop")
            Text(Self.time(p.position)).monospacedDigit()
                .accessibilityLabel("Elapsed \(Self.time(p.position))")
            ProgressView(value: min(p.position, p.duration), total: max(p.duration, 0.001))
                .accessibilityLabel("Position")
            Text(Self.time(p.duration)).monospacedDigit()
                .accessibilityLabel("Total \(Self.time(p.duration))")
            badge(p)
        }
    }

    private func badge(_ p: AppModel.PlayerState) -> some View {
        Text(p.channels == 6 ? "5.1" : "Stereo")
            .font(.caption).bold()
            .padding(.horizontal, 6).padding(.vertical, 2)
            .overlay(Capsule().stroke(.secondary))
            .accessibilityLabel(p.channels == 6 ? "5.1 surround" : "Stereo")
    }

    /// m:ss under an hour, else h:mm:ss.
    static func time(_ seconds: Double) -> String {
        let s = seconds.isFinite ? max(Int(seconds), 0) : 0
        return s < 3600 ? String(format: "%d:%02d", s / 60, s % 60) : String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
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

import AppKit
import CoreAudio
import SwiftUI

private struct TextScaleKey: EnvironmentKey { static let defaultValue = 1.0 }

extension EnvironmentValues {
    /// The app's own text size (1.0, 1.2 or 1.4). macOS does not scale text by itself (design §0).
    var textScale: Double {
        get { self[TextScaleKey.self] }
        set { self[TextScaleKey.self] = newValue }
    }
}

/// The type scale of design §4.2. (`largeTitle` is reserved there and not used, so it is not here.)
enum TextStyle {
    case title, title2, title3, headline, body, callout, caption, captionMedium, captionSemibold, sectionHeader

    var size: Double {
        switch self {
        case .title: 22
        case .title2: 17
        case .title3: 15
        case .headline, .body: 13
        case .callout: 12
        case .caption, .captionMedium, .captionSemibold, .sectionHeader: 11
        }
    }

    var weight: Font.Weight {
        switch self {
        case .title, .title2: .bold
        case .title3, .headline, .captionSemibold, .sectionHeader: .semibold
        case .captionMedium: .medium
        case .body, .callout, .caption: .regular
        }
    }
}

private struct TextStyleModifier: ViewModifier {
    @Environment(\.textScale) private var scale
    let style: TextStyle

    func body(content: Content) -> some View {
        content
            .font(.system(size: style.size * scale, weight: style.weight))
            .textCase(style == .sectionHeader ? .uppercase : nil)
            .tracking(style == .sectionHeader ? 0.5 : 0)
    }
}

extension View {
    /// A font from the type scale, scaled by the text size. Set `.textStyle(.body)` at each scene root so controls inherit it.
    func textStyle(_ style: TextStyle) -> some View { modifier(TextStyleModifier(style: style)) }
}

/// Colours and glyph names of design §4. Text is never `.secondary`: it fails 4.5 : 1 (design §0).
enum Style {
    private static func isHighContrast(_ appearance: NSAppearance) -> Bool {
        let match = appearance.bestMatch(from: [.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua])
        return match == .accessibilityHighContrastAqua || match == .accessibilityHighContrastDarkAqua
    }

    /// Helper lines, status words and values: black or white at 62 % (80 % with Increase Contrast).
    static let helper = Color(nsColor: NSColor(name: nil) { appearance in
        let match = appearance.bestMatch(from: [.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua])
        let dark = match == .darkAqua || match == .accessibilityHighContrastDarkAqua
        return (dark ? NSColor.white : NSColor.black).withAlphaComponent(isHighContrast(appearance) ? 0.8 : 0.62)
    })

    /// Room outline, width bars, puck stroke, scale bar and badge stroke. Increase Contrast turns it to the primary colour.
    static let outline = Color(nsColor: NSColor(name: nil) { appearance in
        isHighContrast(appearance) ? .labelColor : .secondaryLabelColor
    })

    static let surface = Color(nsColor: .controlBackgroundColor)
    static let decorative = Color(nsColor: .quaternaryLabelColor)   // grid and meter track

    /// The glyph for a device (design §4.6).
    static func deviceSymbol(transport: UInt32, connected: Bool = true) -> String {
        guard connected else { return "speaker.slash.fill" }
        switch transport {
        case kAudioDeviceTransportTypeBuiltIn: return "laptopcomputer"
        case kAudioDeviceTransportTypeDisplayPort, kAudioDeviceTransportTypeThunderbolt: return "display"
        case kAudioDeviceTransportTypeHDMI: return "tv"
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: return "hifispeaker.fill"
        default: return "speaker.wave.2.fill"
        }
    }
}

extension ControlSize {
    /// Small bordered buttons (design §3.2), one size up for each larger text size: system controls do not follow `textScale` themselves.
    static func buttons(textScale: Double) -> ControlSize { textScale >= 1.4 ? .large : textScale >= 1.2 ? .regular : .small }
}

extension View {
    /// 19 pt of label plus the small bezel's padding makes the 24 pt hit target of design §4.5.
    func hitTarget() -> some View { frame(minHeight: 19) }
}

/// A glyph and a sentence beside it: the line-up and set-up tips.
struct Tip: View {
    let symbol: String
    let text: String
    init(_ symbol: String, _ text: String) { self.symbol = symbol; self.text = text }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol).foregroundStyle(Style.helper).frame(width: 20).accessibilityHidden(true)
            Text(text).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// A device's glyph, in the helper colour (design §4.6).
struct DeviceGlyph: View {
    var transport: UInt32
    var connected = true
    var size = 16.0
    var column: Double?   // a fixed slot that grows with the text size, so a wide glyph (a laptop) never touches the name beside it
    @Environment(\.textScale) private var scale

    var body: some View {
        Image(systemName: Style.deviceSymbol(transport: transport, connected: connected))
            .font(.system(size: size * scale))
            .frame(width: column.map { $0 * scale })
            .foregroundStyle(Style.helper)
            .accessibilityHidden(true)
    }
}

/// The meter of design §4.7: `level` is the model's 0...1 value, already mapped from loudness. Hidden from VoiceOver;
/// the owning row says the level in words.
struct LevelMeter: View {
    enum Kind { case ring(Double), bar(width: Double, height: Double) }
    var level: Float
    var kind: Kind
    var tint = Color.accentColor   // a selected puck is accent-filled, so its ring uses the text colour to stay readable

    var body: some View {
        let level = Double(min(max(level, 0), 1))
        Group {
            switch kind {
            case .ring(let diameter):
                ZStack {
                    Circle().stroke(Style.decorative, lineWidth: 3)
                    Circle().trim(from: 0, to: level).stroke(tint, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
                .frame(width: diameter, height: diameter)
            case .bar(let width, let height):
                ZStack(alignment: .leading) {
                    Capsule().fill(Style.decorative)
                    Capsule().fill(Color.accentColor).frame(width: width * level)
                }
                .frame(width: width, height: height)
            }
        }
        .accessibilityHidden(true)
    }
}

/// A `LevelMeter` that reads the speaker's live level itself, so a 15 Hz meter tick redraws only the meter, not the view around it.
struct LiveMeter: View {
    let model: AppModel
    let uid: String
    var kind: LevelMeter.Kind
    var tint = Color.accentColor

    var body: some View { LevelMeter(level: model.levels[uid] ?? 0, kind: kind, tint: tint) }
}

/// A speaker's state as a glyph, and with `words` also as words (design §3.2.3). Only the two warnings are drawn in colour.
struct StatusLabel: View {
    var state: Problems.SpeakerState
    var words = false
    @Environment(\.textScale) private var scale

    var body: some View {
        HStack(spacing: 4) {
            if state.isWarning {
                Image(systemName: state.symbol).symbolRenderingMode(.multicolor)
            } else {
                Image(systemName: state.symbol).foregroundStyle(Style.helper)
            }
            if words { Text(state.words).textStyle(.callout).foregroundStyle(Style.helper) }
        }
        .font(.system(size: 14 * scale))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(state.words)
    }
}

/// One problem as a card (design §3.9). The text is always the primary colour and always wraps.
struct ProblemBanner: View {
    var severity: Severity
    var copy: Problem.Copy
    var compact: Bool
    var onButton: (ProblemButton) -> Void
    var onClose: (() -> Void)?
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.textScale) private var scale

    private var glyph: some View {
        Group {
            switch severity {
            case .error: Image(systemName: "exclamationmark.octagon.fill").symbolRenderingMode(.multicolor)
            case .warning: Image(systemName: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor)
            case .info: Image(systemName: "info.circle.fill").foregroundStyle(Color.accentColor)
            }
        }
        .font(.system(size: 16))
        .accessibilityHidden(true)
    }

    private var button: some View {
        Group {
            if let b = copy.button {
                Button { onButton(b) } label: { Text(b.title).hitTarget() }.buttonStyle(.bordered).controlSize(.buttons(textScale: scale))
            }
        }
    }

    var body: some View {
        let high = contrast == .increased
        HStack(alignment: .top, spacing: 8) {
            glyph
            VStack(alignment: .leading, spacing: 4) {
                Text(copy.title).textStyle(.headline).foregroundStyle(.primary)
                if let text = copy.body { Text(text).textStyle(.callout).foregroundStyle(.primary) }
                if compact { button.padding(.top, 4) }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(minWidth: 160, maxWidth: .infinity, alignment: .leading)   // a floor: asked for its minimum size, the text would wrap one word per line and the window would demand ~1800 pt of height
            if !compact { button }
            if let onClose {
                Button(action: onClose) { Image(systemName: "xmark").frame(minWidth: 24, minHeight: 24).contentShape(Rectangle()) }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Dismiss")
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Style.surface))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(high ? Color.primary : Style.outline, lineWidth: high ? 2 : 1))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Problem: \(copy.title)")
    }
}

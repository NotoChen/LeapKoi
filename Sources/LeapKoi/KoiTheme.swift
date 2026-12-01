import AppKit
import SwiftUI

// The interface is built from warm sand paper and ink, with one iris accent
// for controls and jade, amber, and red reserved for status. The scales follow
// Radix Colors (sand, iris, jade, amber, red) so light and dark keep the same
// roles without tinting the whole window.
enum Koi {
    static let paper = adaptive("KoiPaper", light: 0xF9F9F8, dark: 0x111110)
    static let paper2 = adaptive("KoiPaper2", light: 0xF1F0EF, dark: 0x191918)
    static let surface = adaptive("KoiSurface", light: 0xFDFDFC, dark: 0x222221)
    static let ink = adaptive("KoiInk", light: 0x21201C, dark: 0xEEEEEC)
    static let ink2 = adaptive("KoiInk2", light: 0x575651, dark: 0xB5B3AD)
    static let ink3 = adaptive("KoiInk3", light: 0x6B6A63, dark: 0x9A9890)
    static let line = adaptive("KoiLine", light: 0x000000, lightAlpha: 0.10,
                               dark: 0xFFFFFF, darkAlpha: 0.10)
    static let lineStrong = adaptive("KoiLineStrong", light: 0x000000, lightAlpha: 0.20,
                                     dark: 0xFFFFFF, darkAlpha: 0.22)
    static let wash = adaptive("KoiWash", light: 0x000000, lightAlpha: 0.04,
                               dark: 0xFFFFFF, darkAlpha: 0.06)
    static let accent = adaptive("KoiAccent", light: 0x5B5BD6, dark: 0x5B5BD6)
    static let accentStrong = adaptive("KoiAccentStrong", light: 0x5753C6, dark: 0xB1A9FF)
    static let accentSoft = adaptive("KoiAccentSoft", light: 0xF0F1FE, dark: 0x202248)
    // A 1 pt focus ring needs a lighter tone on dark surfaces; the solid accent
    // is only 2.9:1 against the dark surface.
    static let focus = adaptive("KoiFocus", light: 0x5B5BD6, dark: 0xB1A9FF)
    static let onAccent = Color.white
    static let cinnabar = adaptive("KoiCinnabar", light: 0xCE2C31, dark: 0xFF9592)
    static let cinnabarSoft = adaptive("KoiCinnabarSoft", light: 0xFEEBEC, dark: 0x3B1219)
    static let mint = adaptive("KoiMint", light: 0x29A383, dark: 0x29A383)
    static let mintStrong = adaptive("KoiMintStrong", light: 0x1B7A62, dark: 0x1FD8A4)
    static let mintSoft = adaptive("KoiMintSoft", light: 0xE6F7ED, dark: 0x0F2E22)
    static let ochre = adaptive("KoiOchre", light: 0x9A5B00, dark: 0xFFCA16)
    static let ochreSoft = adaptive("KoiOchreSoft", light: 0xFEFBE9, dark: 0x302008)
    static let paperNSColor = NSColor(name: NSColor.Name("KoiPaperWindow")) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? nsColor(0x111110, alpha: 1)
            : nsColor(0xF9F9F8, alpha: 1)
    }

    static func display(_ size: CGFloat, weight: Font.Weight = .semibold) -> Font {
        .system(size: size, weight: weight, design: .serif)
    }

    static func sans(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .default)
    }

    static func mono(_ size: CGFloat, weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .monospaced)
    }

    private static func adaptive(_ name: String, light: UInt32, lightAlpha: CGFloat = 1,
                                 dark: UInt32, darkAlpha: CGFloat = 1) -> Color {
        Color(nsColor: NSColor(name: NSColor.Name(name)) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? nsColor(dark, alpha: darkAlpha)
                : nsColor(light, alpha: lightAlpha)
        })
    }

    private static func nsColor(_ hex: UInt32, alpha: CGFloat) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
                green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255,
                alpha: alpha)
    }
}

struct KoiBackground: View {
    var body: some View {
        Koi.paper
            .ignoresSafeArea()
            .allowsHitTesting(false)
    }
}

struct KoiPaperTone: View {
    let color: Color

    var body: some View {
        color
    }
}

struct PaperSurface: ViewModifier {
    var radius: CGFloat = 12
    var elevated = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .background(Koi.surface, in: shape)
            .overlay(shape.strokeBorder(Koi.line, lineWidth: 0.8))
            .shadow(color: .black.opacity(scheme == .dark ? (reduceTransparency ? 0 : 0.22) : (elevated ? 0.07 : 0.03)),
                    radius: elevated ? 20 : 8, x: 0, y: elevated ? 9 : 3)
    }
}

extension View {
    func paperSurface(radius: CGFloat = 12, elevated: Bool = false) -> some View {
        modifier(PaperSurface(radius: radius, elevated: elevated))
    }
}

struct KoiButtonStyle: ButtonStyle {
    var prominent = false
    var compact = false

    func makeBody(configuration: Configuration) -> some View {
        ButtonBody(configuration: configuration, prominent: prominent, compact: compact)
    }

    private struct ButtonBody: View {
        let configuration: ButtonStyleConfiguration
        let prominent: Bool
        let compact: Bool
        @Environment(\.isEnabled) private var isEnabled
        @State private var hovered = false

        private var radius: CGFloat { compact ? 7 : 8 }

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
            configuration.label
                .font(Koi.sans(compact ? 10 : 11, weight: .medium))
                .foregroundStyle(prominent ? Koi.onAccent : Koi.ink2)
                .padding(.horizontal, compact ? 9 : 12)
                .padding(.vertical, compact ? 5 : 7)
                .background {
                    shape.fill(prominent ? Koi.accent : (hovered ? Koi.accentSoft : Koi.surface))
                        .overlay(shape.fill(.white.opacity(prominent && hovered ? 0.10 : 0)))
                }
                .overlay(shape.strokeBorder(prominent ? Koi.accent : Koi.line, lineWidth: 0.8))
                .opacity(isEnabled ? (configuration.isPressed ? 0.72 : 1) : 0.4)
                .contentShape(Rectangle())
                .onHover { hovered = $0 }
        }
    }
}

extension View {
    func koiButton(prominent: Bool = false, compact: Bool = false) -> some View {
        buttonStyle(KoiButtonStyle(prominent: prominent, compact: compact))
    }
}

struct KoiIconButtonStyle: ButtonStyle {
    var size: CGFloat = 28

    func makeBody(configuration: Configuration) -> some View {
        IconButtonBody(configuration: configuration, size: size)
    }

    private struct IconButtonBody: View {
        let configuration: ButtonStyleConfiguration
        let size: CGFloat
        @Environment(\.isEnabled) private var isEnabled
        @State private var hovered = false

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
            configuration.label
                .font(Koi.sans(11, weight: .medium))
                .foregroundStyle(Koi.ink2)
                .frame(width: size, height: size)
                .background(hovered ? Koi.accentSoft : Koi.surface, in: shape)
                .overlay(shape.strokeBorder(Koi.line, lineWidth: 0.8))
                .opacity(isEnabled ? (configuration.isPressed ? 0.7 : 1) : 0.4)
                .contentShape(Rectangle())
                .onHover { hovered = $0 }
        }
    }
}

extension View {
    func koiIconButton(size: CGFloat = 28) -> some View {
        buttonStyle(KoiIconButtonStyle(size: size))
    }
}


struct KoiSwitchToggleStyle: ToggleStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        Button {
            configuration.isOn.toggle()
        } label: {
            ZStack(alignment: configuration.isOn ? .trailing : .leading) {
                Capsule()
                    .fill(configuration.isOn ? Koi.accent : Koi.lineStrong.opacity(0.35))
                    .frame(width: 34, height: 20)
                    .overlay(Capsule().strokeBorder(configuration.isOn ? Koi.accentStrong.opacity(0.55) : Koi.line,
                                                   lineWidth: 0.7))
                Circle()
                    .fill(Koi.onAccent)
                    .frame(width: 16, height: 16)
                    .padding(2)
                    .shadow(color: .black.opacity(0.16), radius: 1.2, x: 0, y: 0.6)
            }
            .opacity(isEnabled ? 1 : 0.45)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityRepresentation {
            Toggle(isOn: Binding(get: { configuration.isOn },
                                 set: { configuration.isOn = $0 })) {
                configuration.label
            }
            .toggleStyle(.switch)
        }
    }
}

struct KoiChoice: Identifiable {
    let id: String
    let title: String
    init(_ id: String, _ title: String) {
        self.id = id
        self.title = title
    }
}

struct KoiSelect: View {
    let choices: [KoiChoice]
    @Binding var selection: String
    var width: CGFloat = 170

    private var selectionTitle: String {
        choices.first(where: { $0.id == selection })?.title ?? selection
    }

    var body: some View {
        Menu {
            ForEach(choices) { choice in
                Button {
                    selection = choice.id
                } label: {
                    if choice.id == selection {
                        Label(choice.title, systemImage: "checkmark")
                    } else {
                        Text(choice.title)
                    }
                }
            }
        } label: {
            Text(selectionTitle)
                .font(Koi.sans(10, weight: .medium))
                .foregroundStyle(Koi.ink)
                .lineLimit(1)
                .padding(.leading, 9)
                .padding(.trailing, 26)
                .frame(width: width, height: 28, alignment: .leading)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .frame(width: width, height: 28, alignment: .leading)
        .background(Koi.surface, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(alignment: .trailing) {
            Image(systemName: "chevron.up.chevron.down")
                .font(.system(size: 7, weight: .semibold))
                .foregroundStyle(Koi.ink3)
                .padding(.trailing, 9)
                .allowsHitTesting(false)
        }
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous)
            .strokeBorder(Koi.line, lineWidth: 0.8)
            .allowsHitTesting(false))
        .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        .accessibilityLabel(selectionTitle)
    }
}


struct KoiStatusPill: View {
    let status: String
    var label: String?
    var compact = false

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(statusColor(status)).frame(width: 5, height: 5)
            Text(label ?? statusTitle(status))
                .font(Koi.sans(compact ? 9 : 10, weight: .medium))
                .lineLimit(1)
        }
        .foregroundStyle(Koi.ink2)
        .padding(.horizontal, compact ? 7 : 9)
        .padding(.vertical, compact ? 3 : 5)
        .background(Koi.wash, in: Capsule())
        .overlay(Capsule().strokeBorder(Koi.line, lineWidth: 0.6))
    }
}

enum KoiRuleTone {
    case normal, accent, hold
}

struct KoiRuleStep {
    let title: String
    var tone: KoiRuleTone = .normal
}

struct KoiRulePreview: View {
    let steps: [KoiRuleStep]

    private func foreground(_ tone: KoiRuleTone) -> Color {
        switch tone {
        case .normal: Koi.ink2
        case .accent: Koi.onAccent
        case .hold: Koi.ochre
        }
    }

    private func background(_ tone: KoiRuleTone) -> Color {
        switch tone {
        case .normal: Koi.surface
        case .accent: Koi.accent
        case .hold: Koi.ochreSoft
        }
    }

    var body: some View {
        HStack(spacing: 6) {
            Text("当前规则")
                .font(Koi.mono(8, weight: .medium))
                .tracking(0.7)
                .foregroundStyle(Koi.ink3)
                .padding(.trailing, 3)
            ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                Text(step.title)
                    .font(Koi.sans(9, weight: .medium))
                    .foregroundStyle(foreground(step.tone))
                    .lineLimit(1)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(background(step.tone), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(step.tone == .normal ? Koi.line : Koi.onAccent.opacity(0.28),
                                      lineWidth: 0.7)
                        .padding(step.tone == .normal ? 0 : 2))
                if index < steps.count - 1 {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 6, weight: .semibold))
                        .foregroundStyle(Koi.ink3)
                }
            }
            Spacer(minLength: 8)
            Text("修改后即时更新")
                .font(Koi.mono(8))
                .foregroundStyle(Koi.ink3)
                .lineLimit(1)
                .layoutPriority(-1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(Koi.paper2, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Koi.line, lineWidth: 0.8))
    }
}

struct KoiHairline: View {
    var strong = false

    var body: some View {
        Rectangle()
            .fill(strong ? Koi.lineStrong : Koi.line)
            .frame(height: 1)
    }
}

extension Color {
    static let ink = Koi.ink
    static let action = Koi.accent
    static let brand = Koi.accent
    static let canvas = Koi.paper
    static let surface = Koi.surface
    static let subtle = Koi.wash
}

func statusColor(_ status: String) -> Color {
    if status == "completed" { return Koi.mintStrong }
    if ["listening", "ready"].contains(status) { return Koi.mintStrong }
    if ["failed", "error", "invalid"].contains(status) { return Koi.cinnabar }
    if ["partial", "paused", "locked", "reconnecting"].contains(status) { return Koi.ochre }
    if ["running", "preflight", "approving", "merging", "starting", "checking"].contains(status) { return Koi.accent }
    return Koi.ink3
}

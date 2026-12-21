import AppKit
import SwiftUI

/// Ardvis Dark design tokens, metrics, spacing, and motion adapted directly from
/// Cleven's Apple design system (`docs/design/theming.md`, `apple-ui.md`, `ArdvisTheme`).
///
/// Key contracts:
/// - Strictly dark appearance forced once at app launch (`NSAppearance.Name.darkAqua`).
/// - Surfaces and chrome text derive from macOS semantic dark colors so they follow
///   Increase Contrast and future OS updates automatically.
/// - Single neutral monochrome grey accent (`#A3A3A3` / `#BCBCBC` Increase Contrast);
///   color is reserved strictly for semantic status and signal telemetry.
/// - Flat content layer (no borders or drop shadows on cards/rows); native Liquid Glass
///   on the functional chrome layer.
public struct ArdvisTheme: Sendable, Equatable {
    public var canvas: Color
    public var panel: Color
    public var hover: Color
    public var elevatedSurface: Color
    public var selection: Color
    public var fill: Color

    public var text: Color
    public var secondaryText: Color
    public var plainText: Color

    public var accent: Color
    public var accentText: Color
    public var positive: Color
    public var warning: Color
    public var destructive: Color
    public var info: Color

    public var spectrumPrimary: Color
    public var spectrumSecondary: Color
    public var spectrumHighlight: Color

    public var chromeAccent: Color { accent.opacity(0.75) }

    @MainActor public static func applyToApplication() {
        NSApplication.shared.appearance = NSAppearance(named: .darkAqua)
    }

    public static let ardvisDark: ArdvisTheme = {
        var theme = standard
        theme.plainText = adaptive(standard.plainText, hex(0xC8CDD5))
        theme.accent = adaptive(standard.accent, hex(0xBCBCBC))
        theme.positive = adaptive(standard.positive, hex(0x98D7AD))
        theme.warning = adaptive(standard.warning, hex(0xECD6B6))
        theme.destructive = adaptive(standard.destructive, hex(0xFF917D))
        theme.info = adaptive(standard.info, hex(0x96B6F2))
        return theme
    }()

    private static let standard = ArdvisTheme(
        canvas: Color(nsColor: .windowBackgroundColor),
        panel: raised(.quaternarySystemFill),
        hover: raised(.quaternarySystemFill),
        elevatedSurface: raised(.tertiarySystemFill),
        selection: raised(.secondarySystemFill),
        fill: Color(nsColor: .systemFill),
        text: Color(nsColor: .labelColor),
        secondaryText: Color(nsColor: .secondaryLabelColor),
        plainText: hex(0xABB2BF),
        accent: hex(0xA3A3A3),
        accentText: Color(nsColor: .windowBackgroundColor),
        positive: hex(0x73C990),
        warning: hex(0xE2C08D),
        destructive: hex(0xFF664A),
        info: hex(0x6897ED),
        spectrumPrimary: hex(0x6897ED),
        spectrumSecondary: hex(0xE2C08D),
        spectrumHighlight: hex(0xC678DD)
    )

    private static func raised(_ fill: NSColor) -> Color {
        opaque([Color(nsColor: .windowBackgroundColor), Color(nsColor: fill)])
    }

    private static func opaque(_ layers: [Color]) -> Color {
        func over(_ base: SIMD4<Double>, _ top: SIMD4<Double>) -> SIMD4<Double> {
            var mixed = base + (top - base) * top.w
            mixed.w = 1
            return mixed
        }
        let nsLayers = layers.map { NSColor($0) }
        func components(_ color: NSColor) -> SIMD4<Double> {
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            color.usingColorSpace(.sRGB)?.getRed(&r, green: &g, blue: &b, alpha: &a)
            return SIMD4(r, g, b, a)
        }
        return Color(nsColor: NSColor(name: nil) { appearance in
            var mixed = SIMD4<Double>(repeating: 0)
            appearance.performAsCurrentDrawingAppearance {
                mixed = nsLayers.dropFirst().reduce(components(nsLayers[0])) { over($0, components($1)) }
            }
            return NSColor(srgbRed: mixed.x, green: mixed.y, blue: mixed.z, alpha: mixed.w)
        })
    }

    private static func adaptive(_ standard: Color, _ increased: Color) -> Color {
        let s = NSColor(standard)
        let hi = NSColor(increased)
        return Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .accessibilityHighContrastDarkAqua]) == .accessibilityHighContrastDarkAqua
                ? hi : s
        })
    }

    private static func hex(_ rgb: UInt32, alpha: UInt8 = 0xFF) -> Color {
        Color(
            .sRGB,
            red: Double((rgb >> 16) & 0xFF) / 255,
            green: Double((rgb >> 8) & 0xFF) / 255,
            blue: Double(rgb & 0xFF) / 255,
            opacity: Double(alpha) / 255
        )
    }
}

public extension ShapeStyle where Self == Color {
    static func ardvis(_ role: KeyPath<ArdvisTheme, Color>) -> Color {
        ArdvisTheme.ardvisDark[keyPath: role]
    }
}

public enum ArdvisSpacing {
    public static let hairline: CGFloat = 1
    public static let space1: CGFloat = 2
    public static let space2: CGFloat = 4
    public static let space3: CGFloat = 6
    public static let space4: CGFloat = 8
    public static let space5: CGFloat = 12
    public static let space6: CGFloat = 16
    public static let space7: CGFloat = 20
    public static let space8: CGFloat = 24
    public static let space9: CGFloat = 32
}

public enum ArdvisMetrics {
    public static let controlVisualSize: CGFloat = 32
    public static let stripHeight: CGFloat = controlVisualSize + 2 * ArdvisSpacing.space2 // 40 pt
    public static let rowCornerRadius: CGFloat = controlVisualSize / 2 // 16 pt capsule
    public static let containerInset: CGFloat = 10
    public static let cardInset: CGFloat = ArdvisSpacing.space6 // 16 pt
    public static let columnMargin: CGFloat = containerInset // 10 pt on Mac
    public static let glassGlyph: CGFloat = controlVisualSize - 12 // 20 pt on Mac .large
    public static let lineWidth: CGFloat = 1
    public static let gutter: CGFloat = 1

    public static func concentricCornerRadius(
        inner: CGFloat = rowCornerRadius,
        inset: CGFloat = containerInset
    ) -> CGFloat {
        inner + inset
    }
}

public enum ArdvisMotion {
    public static func panel(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .easeInOut(duration: 0.22)
    }

    public static func control(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .smooth(duration: 0.16)
    }

    public static func selection(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .smooth(duration: 0.18)
    }

    public static func status(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .smooth(duration: 0.30)
    }

    public static func arrival(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .easeOut(duration: 0.20)
    }

    public static func numericText(value: Double? = nil, reduceMotion: Bool) -> ContentTransition {
        if reduceMotion { return .identity }
        return value.map { .numericText(value: $0) } ?? .numericText()
    }
}

/// Capsule while row-tall, preserving `rowCornerRadius` when rows wrap taller.
public struct ArdvisRowShape: InsettableShape {
    private var insetAmount: CGFloat = 0

    public init() {}

    public func path(in rect: CGRect) -> Path {
        let r = rect.insetBy(dx: insetAmount, dy: insetAmount)
        return RoundedRectangle(
            cornerRadius: max(0, min(r.height / 2, ArdvisMetrics.rowCornerRadius)),
            style: .continuous
        ).path(in: r)
    }

    public func inset(by amount: CGFloat) -> ArdvisRowShape {
        var copy = self
        copy.insetAmount += amount
        return copy
    }
}

/// Canonical Ardvis drop target state mark (only drawn while a drag hovers).
public struct ArdvisDropHighlight: View {
    var cornerRadius: CGFloat = ArdvisMetrics.concentricCornerRadius()

    public init(cornerRadius: CGFloat = ArdvisMetrics.concentricCornerRadius()) {
        self.cornerRadius = cornerRadius
    }

    public var body: some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(Color.ardvis(\.chromeAccent).opacity(0.16))
            .strokeBorder(Color.ardvis(\.chromeAccent), lineWidth: ArdvisMetrics.lineWidth)
            .allowsHitTesting(false)
    }
}

/// Raises macOS `.large` buttons to Cleven's 32 pt visual control height.
struct ArdvisControlHeightButtonStyle<Style: PrimitiveButtonStyle>: PrimitiveButtonStyle {
    let style: Style
    var titleColor: Color? = nil

    func makeBody(configuration: Configuration) -> some View {
        Button(role: configuration.role) { configuration.trigger() } label: {
            if let titleColor {
                configuration.label
                    .foregroundStyle(titleColor)
                    .frame(minHeight: ArdvisMetrics.glassGlyph)
            } else {
                configuration.label
                    .frame(minHeight: ArdvisMetrics.glassGlyph)
            }
        }
        .buttonStyle(style)
    }
}

private struct ArdvisProminentButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(isEnabled ? ArdvisTheme.ardvisDark.accentText : Color.ardvis(\.secondaryText))
            .padding(.horizontal, ArdvisSpacing.space5)
            .frame(minHeight: ArdvisMetrics.controlVisualSize)
            .background(
                isEnabled ? ArdvisTheme.ardvisDark.accent : Color.ardvis(\.elevatedSurface),
                in: Capsule()
            )
            .opacity(isEnabled && configuration.isPressed ? 0.78 : 1.0)
            .contentShape(Capsule())
    }
}

public extension View {
    /// Applies Ardvis Dark chrome tint, 32 pt Mac control metrics, and soft Liquid Glass scroll edges.
    @ViewBuilder
    func ardvisTheme() -> some View {
        let base = tint(ArdvisTheme.ardvisDark.accent)
            .controlSize(.large)
            .buttonStyle(ArdvisControlHeightButtonStyle(style: .automatic))
        if #available(macOS 26.0, *) {
            base.scrollEdgeEffectStyle(.soft, for: .all)
        } else {
            base
        }
    }

    /// Flat content card with concentric corners and 16 pt card inset — zero borders or shadows.
    func ardvisCard(background: KeyPath<ArdvisTheme, Color> = \.elevatedSurface) -> some View {
        padding(ArdvisMetrics.cardInset)
            .background(
                Color.ardvis(background),
                in: RoundedRectangle(cornerRadius: ArdvisMetrics.concentricCornerRadius(inner: 0, inset: ArdvisMetrics.cardInset), style: .continuous)
            )
    }

    func ardvisSelectionSurface(isSelected: Bool, isHovered: Bool = false) -> some View {
        background(
            isSelected ? Color.ardvis(\.selection) : (isHovered ? Color.ardvis(\.hover) : Color.clear),
            in: ArdvisRowShape()
        )
    }

    func ardvisForm() -> some View {
        formStyle(.grouped)
    }

    /// Prominent primary task button in neutral grey accent with high-contrast canvas ink (6.6:1).
    func ardvisProminentButton() -> some View {
        buttonStyle(ArdvisProminentButtonStyle())
    }

    /// Secondary content button (bordered fill, never glass-on-glass).
    func ardvisContentButton() -> some View {
        buttonStyle(ArdvisControlHeightButtonStyle(style: .bordered))
    }
}

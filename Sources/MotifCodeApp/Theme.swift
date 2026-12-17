import SwiftUI
import AppKit

public enum MotifTheme {
    // Motif Code canonical light lavender palette
    public static let canvasBackdrop = Color(red: 0.969, green: 0.969, blue: 0.988) // #F7F7FC
    public static let surfaceSolid = Color.white                                   // #FFFFFF
    public static let surfaceSubtle = Color(red: 0.949, green: 0.945, blue: 0.984) // #F2F1FB
    public static let accent = Color(red: 0.475, green: 0.400, blue: 0.914)        // #7966E9
    public static let accentSoft = Color(red: 0.475, green: 0.400, blue: 0.914).opacity(0.14)
    public static let amberDirty = Color(red: 0.878, green: 0.576, blue: 0.231)    // #E0933B
    public static let emeraldOK = Color(red: 0.145, green: 0.659, blue: 0.439)
    public static let roseWarn = Color(red: 0.855, green: 0.294, blue: 0.369)
    public static let inkPrimary = Color(red: 0.13, green: 0.13, blue: 0.18)
    public static let inkSecondary = Color(red: 0.42, green: 0.42, blue: 0.52)
    public static let hairline = Color(red: 0.475, green: 0.400, blue: 0.914).opacity(0.15)

    // WebKit serializes solid sRGB paints as rgb(...) or rgba(...), regardless
    // of whether they came from a presentation attribute, CSS or an animation.
    static func paintComponents(_ input: String) -> (r: Double, g: Double, b: Double, a: Double)? {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if value == "transparent" { return (0, 0, 0, 0) }
        if (value.hasPrefix("rgb(") || value.hasPrefix("rgba(")), value.hasSuffix(")") {
            let fields = value.dropFirst(value.hasPrefix("rgba(") ? 5 : 4).dropLast()
                .split { $0 == "," || $0 == "/" || $0.isWhitespace }
            func channel(_ part: Substring, scale: Double) -> Double? {
                let percent = part.hasSuffix("%")
                guard let number = Double(percent ? part.dropLast() : part), number.isFinite else { return nil }
                return min(1, max(0, number / (percent ? 100 : scale)))
            }
            guard fields.count == 3 || fields.count == 4,
                  let red = channel(fields[0], scale: 255), let green = channel(fields[1], scale: 255),
                  let blue = channel(fields[2], scale: 255),
                  let alpha = fields.count == 4 ? channel(fields[3], scale: 1) : 1 else { return nil }
            return (red, green, blue, alpha)
        }
        var digits = value.hasPrefix("#") ? String(value.dropFirst()) : value
        if digits.count == 3 || digits.count == 4 { digits = digits.map { "\($0)\($0)" }.joined() }
        if digits.count == 6 { digits += "ff" }
        guard digits.count == 8, let bits = UInt32(digits, radix: 16) else { return nil }
        return (Double(bits >> 24) / 255, Double(bits >> 16 & 255) / 255,
                Double(bits >> 8 & 255) / 255, Double(bits & 255) / 255)
    }

    public static func color(fromHex hex: String) -> Color {
        guard let paint = paintComponents(hex) else { return accent }
        return Color(red: paint.r, green: paint.g, blue: paint.b, opacity: paint.a)
    }

    static func paintText(_ value: String) -> String {
        guard let paint = paintComponents(value), paint.a == 1 else { return value }
        return String(format: "#%02X%02X%02X", Int((paint.r * 255).rounded()),
                      Int((paint.g * 255).rounded()), Int((paint.b * 255).rounded()))
    }

    public static func layerTint(hue: Double) -> Color {
        let normalized = (hue.truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360) / 360.0
        return Color(hue: normalized == 0 ? 0.70 : normalized, saturation: 0.48, brightness: 0.86)
    }
}

private struct MotifSoftwareSnapshotKey: EnvironmentKey {
    static let defaultValue: Bool = false
}

public extension EnvironmentValues {
    /// Enabled only during offscreen `NSView.cacheDisplay` preview verification so Liquid Glass
    /// panels rasterize deterministically without affecting live macOS Liquid Glass rendering.
    var motifSoftwareSnapshot: Bool {
        get { self[MotifSoftwareSnapshotKey.self] }
        set { self[MotifSoftwareSnapshotKey.self] = newValue }
    }
}

public struct FloatingGlassModuleModifier: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.motifSoftwareSnapshot) private var softwareSnapshot
    let cornerRadius: CGFloat
    let tint: Color

    public init(cornerRadius: CGFloat = 18, tint: Color = Color.white.opacity(0.32)) {
        self.cornerRadius = cornerRadius
        self.tint = tint
    }

    public func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if reduceTransparency || softwareSnapshot {
            content
                .background(MotifTheme.surfaceSolid.opacity(softwareSnapshot ? 0.94 : 1.0), in: shape)
                .overlay(shape.stroke(MotifTheme.hairline, lineWidth: 1))
                .shadow(color: Color.black.opacity(0.08), radius: 14, y: 6)
        } else {
            content
                .glassEffect(.regular.tint(tint), in: shape)
                .overlay(shape.stroke(Color.white.opacity(0.55), lineWidth: 0.75))
                .shadow(color: Color(red: 0.25, green: 0.20, blue: 0.45).opacity(0.09), radius: 18, y: 8)
        }
    }
}

public struct CapsuleGlassModifier: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.motifSoftwareSnapshot) private var softwareSnapshot

    public func body(content: Content) -> some View {
        if reduceTransparency || softwareSnapshot {
            content
                .background(MotifTheme.surfaceSolid.opacity(softwareSnapshot ? 0.94 : 1.0), in: Capsule())
                .overlay(Capsule().stroke(MotifTheme.hairline, lineWidth: 1))
                .shadow(color: Color.black.opacity(0.08), radius: 10, y: 4)
        } else {
            content
                .glassEffect(.regular.tint(MotifTheme.accent.opacity(0.08)), in: Capsule())
                .overlay(Capsule().stroke(Color.white.opacity(0.60), lineWidth: 0.75))
                .shadow(color: Color(red: 0.25, green: 0.20, blue: 0.45).opacity(0.10), radius: 14, y: 5)
        }
    }
}

public extension View {
    func motifFloatingGlass(cornerRadius: CGFloat = 18, tint: Color = MotifTheme.accent.opacity(0.05)) -> some View {
        modifier(FloatingGlassModuleModifier(cornerRadius: cornerRadius, tint: tint))
    }

    func motifCapsuleGlass() -> some View {
        modifier(CapsuleGlassModifier())
    }
}

public enum MotifHaptics {
    @MainActor
    public static func snap() {
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
    }

    @MainActor
    public static func generic() {
        NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
    }
}

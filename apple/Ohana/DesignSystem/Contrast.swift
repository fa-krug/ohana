import SwiftUI

/// WCAG contrast: what reads on what.
nonisolated enum Contrast {
    /// Large or semibold text, and symbols.
    static let large = 3.0
    /// Text of normal size.
    static let text = 4.5

    /// The relative luminance of an sRGB color, components 0…1.
    static func luminance(red: Double, green: Double, blue: Double) -> Double {
        func linear(_ part: Double) -> Double { part <= 0.04045 ? part / 12.92 : pow((part + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }

    static func luminance(_ color: Color.Resolved) -> Double {
        luminance(red: Double(color.red), green: Double(color.green), blue: Double(color.blue))
    }

    /// 1…21, of two luminances.
    static func ratio(_ one: Double, _ other: Double) -> Double { (max(one, other) + 0.05) / (min(one, other) + 0.05) }

    static func white(on luminance: Double) -> Double { ratio(1, luminance) }

    /// Black instead of white: only where white wouldn't read (`large`), so most colors keep it.
    static func prefersDarkInk(on luminance: Double) -> Bool { white(on: luminance) < large }
}

/// The color of a round badge (initials, a type's symbol), a little darker towards the bottom.
/// (`Color.gradient` starts much lighter than the color: white on it reads on none of the members'
/// colors.)
nonisolated struct BadgeFill: ShapeStyle {
    let tint: Color
    /// How much black the bottom has.
    static let shade = 0.12

    init(_ tint: Color) { self.tint = tint }

    func resolve(in environment: EnvironmentValues) -> LinearGradient {
        let top = tint.resolve(in: environment)
        return LinearGradient(colors: [Color(top), Color(Self.bottom(top))], startPoint: .top, endPoint: .bottom)
    }

    static func bottom(_ top: Color.Resolved) -> Color.Resolved {
        let keep = Float(1 - shade)
        return Color.Resolved(red: top.red * keep, green: top.green * keep, blue: top.blue * keep, opacity: top.opacity)
    }
}

/// What reads on a `BadgeFill`: white, or black on a light color. Judged by the top, where the
/// fill is lightest; black has more than enough room at the bottom.
nonisolated struct BadgeInk: ShapeStyle {
    let tint: Color

    init(on tint: Color) { self.tint = tint }

    func resolve(in environment: EnvironmentValues) -> Color {
        Contrast.prefersDarkInk(on: Contrast.luminance(tint.resolve(in: environment))) ? .black : .white
    }
}

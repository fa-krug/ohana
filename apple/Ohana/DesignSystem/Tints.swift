import SwiftUI

// Shared with the widgets (OhanaWidgets), which don't have the app's asset catalog.

extension Color {
    /// Ohana's teal, as `OhanaTeal` has it for each appearance; the asset catalog's AccentColor is
    /// the same (`ContrastTests` compares them).
    nonisolated static let ohana = Color(light: OhanaTeal.light, dark: OhanaTeal.dark,
                                         lightHighContrast: OhanaTeal.lightHighContrast,
                                         darkHighContrast: OhanaTeal.darkHighContrast)

    /// An sRGB color, 0xRRGGBB.
    nonisolated init(rgb: UInt32) {
        self.init(.sRGB, red: Double((rgb >> 16) & 0xFF) / 255, green: Double((rgb >> 8) & 0xFF) / 255,
                  blue: Double(rgb & 0xFF) / 255)
    }

    /// A color (0xRRGGBB) of its own for light and dark, and with Increase Contrast on.
    nonisolated init(light: UInt32, dark: UInt32, lightHighContrast: UInt32? = nil, darkHighContrast: UInt32? = nil) {
        let lightHighContrast = lightHighContrast ?? light, darkHighContrast = darkHighContrast ?? dark
        #if canImport(UIKit)
        self.init(uiColor: UIColor { @Sendable traits in
            let high = traits.accessibilityContrast == .high
            return UIColor(Color(rgb: traits.userInterfaceStyle == .dark ? (high ? darkHighContrast : dark)
                                                                         : (high ? lightHighContrast : light)))
        })
        #else
        self.init(nsColor: NSColor(name: nil) { @Sendable appearance in
            let rgb: UInt32 = switch appearance.bestMatch(from: [.aqua, .darkAqua, .accessibilityHighContrastAqua,
                                                                 .accessibilityHighContrastDarkAqua]) {
            case .darkAqua: dark
            case .accessibilityHighContrastAqua: lightHighContrast
            case .accessibilityHighContrastDarkAqua: darkHighContrast
            default: light
            }
            return NSColor(Color(rgb: rgb))
        })
        #endif
    }
}

/// The accent color: text in it reads (4.5:1) on the pages and cards, and white reads (3:1, for the
/// semibold labels of prominent buttons) on it.
nonisolated enum OhanaTeal {
    static let light: UInt32 = 0x0C6D66
    static let lightHighContrast: UInt32 = 0x0B534E
    /// Between the two rules there is no room in the dark: lighter, a button's white label doesn't read;
    /// darker, text on a sheet's card doesn't. So Increase Contrast has the same.
    static let dark: UInt32 = 0x11A698
    static let darkHighContrast: UInt32 = 0x11A698
    /// The app icon's and the logo's own teal (the web app's `--primary`), in every appearance.
    static let mark: UInt32 = 0x0D9488
}

/// The modules' colors, used for their icons and accents throughout.
enum ModuleTint {
    static let overview = Color.ohana
    static let calendar = Color.blue
    static let finance = Color.green
    static let meals = Color.orange
    static let appointments = Color.pink
    static let chores = Color.indigo
    static let assistant = Color.purple
    static let knowledge = Color.brown
    static let health = Color.teal
    static let settings = Color.gray

    /// The meals' orange for text: darker in light mode, where the system's hardly reads (2.2:1).
    static let mealsText = Color(light: 0xB45309, dark: 0xFF9F0A,
                                 lightHighContrast: 0x8A3F06, darkHighContrast: 0xFFB340)
    /// The meals' orange behind a white label (prominent buttons).
    static let mealsFill = Color(rgb: 0xB85A0A)
    /// The assistant's purple behind white text (the user's messages, its buttons).
    static let assistantFill = Color(light: 0xA024B4, dark: 0xA83ABB)
}

import SwiftUI
import Testing
@testable import Ohana

/// WCAG contrast of the app's own colors: the accent in every appearance, the initials on the members'
/// colors, the calendar types' ink.
@MainActor
struct ContrastTests {
    private func luminance(_ rgb: UInt32) -> Double {
        Contrast.luminance(red: Double((rgb >> 16) & 0xFF) / 255, green: Double((rgb >> 8) & 0xFF) / 255,
                           blue: Double(rgb & 0xFF) / 255)
    }

    private func ratio(_ one: UInt32, _ other: UInt32) -> Double { Contrast.ratio(luminance(one), luminance(other)) }

    /// `top` at `opacity` over `bottom`.
    private func over(_ top: UInt32, _ opacity: Double, _ bottom: UInt32) -> UInt32 {
        [16, 8, 0].reduce(UInt32(0)) { sum, shift in
            let above = Double((top >> UInt32(shift)) & 0xFF), below = Double((bottom >> UInt32(shift)) & 0xFF)
            return sum | (UInt32((above * opacity + below * (1 - opacity)).rounded()) << UInt32(shift))
        }
    }

    @Test func computesTheRatiosOfWCAG() {
        #expect(abs(ratio(0x000000, 0xFFFFFF) - 21) < 0.001)
        #expect(abs(ratio(0xFFFFFF, 0xFFFFFF) - 1) < 0.001)
        // The accent before: too light for text, and in the dark for a white label.
        #expect(abs(ratio(0x0D9488, 0xFFFFFF) - 3.74) < 0.01)
        #expect(abs(ratio(0x0D9488, 0xF2F2F7) - 3.36) < 0.01)
        #expect(abs(ratio(0x2DD4BF, 0xFFFFFF) - 1.86) < 0.01)
    }

    @Test func theAccentReadsInLightMode() {
        // Cards, the grouped page (with its wash of the accent, `OhanaBackground`), a tinted card, the Mac's window.
        let backgrounds: [UInt32] = [0xFFFFFF, 0xF2F2F7, over(OhanaTeal.light, 0.10, 0xF2F2F7),
                                     over(OhanaTeal.light, 0.12, 0xFFFFFF), 0xECECEC]
        for background in backgrounds {
            #expect(ratio(OhanaTeal.light, background) >= Contrast.text)
            #expect(ratio(OhanaTeal.lightHighContrast, background) >= 6.5)
        }
        #expect(ratio(OhanaTeal.lightHighContrast, 0xF2F2F7) >= 7)
        #expect(ratio(OhanaTeal.light, 0xFFFFFF) >= Contrast.text) // white labels on it
    }

    @Test func theAccentReadsInTheDark() {
        // The page, cards, a sheet's cards, the Mac's window and cards.
        for background: UInt32 in [0x000000, 0x1C1C1E, 0x2C2C2E, 0x1E1E1E, 0x2B2B2B] {
            #expect(ratio(OhanaTeal.dark, background) >= Contrast.text)
            #expect(ratio(OhanaTeal.darkHighContrast, background) >= Contrast.text)
        }
        // Increase Contrast's lighter cards.
        #expect(ratio(OhanaTeal.darkHighContrast, 0x242426) >= Contrast.text)
        #expect(ratio(OhanaTeal.dark, 0xFFFFFF) >= Contrast.large)
        #expect(ratio(OhanaTeal.darkHighContrast, 0xFFFFFF) >= Contrast.large)
    }

    @Test func whiteReadsOnTheAssistantsPurple() {
        for scheme in [ColorScheme.light, .dark] {
            var env = EnvironmentValues()
            env.colorScheme = scheme
            #expect(Contrast.white(on: Contrast.luminance(ModuleTint.assistantFill.resolve(in: env))) >= Contrast.text)
        }
    }

    @Test func theMealsOrangeReads() {
        let env = EnvironmentValues()
        let fill = Contrast.luminance(ModuleTint.mealsFill.resolve(in: env))
        #expect(Contrast.white(on: fill) >= Contrast.text)
        #expect(ratio(0xB45309, 0xFFFFFF) >= Contrast.text && ratio(0xB45309, 0xF2F2F7) >= 4.49)
        #expect(ratio(0xFF9F0A, 0x1C1C1E) >= Contrast.text)
    }

    #if os(macOS)
    /// `Color.ohana` and the asset catalog's accent color say the same. (Increase Contrast's appearances
    /// can't be made by name: AppKit gives the plain ones.)
    @Test func theCodesAccentIsTheAssets() throws {
        let asset = try #require(NSColor(named: "AccentColor"))
        for (name, rgb) in [(NSAppearance.Name.aqua, OhanaTeal.light), (.darkAqua, OhanaTeal.dark)] {
            let appearance = try #require(NSAppearance(named: name))
            var found: [UInt32?] = []
            appearance.performAsCurrentDrawingAppearance {
                found = [asset, NSColor(Color.ohana)].map { color in
                    color.usingColorSpace(.sRGB).map { srgb in
                        [srgb.redComponent, srgb.greenComponent, srgb.blueComponent]
                            .reduce(UInt32(0)) { ($0 << 8) | UInt32(($1 * 255).rounded()) }
                    }
                }
            }
            #expect(found == [rgb, rgb], "\(name.rawValue)")
        }
    }
    #endif

    @Test func initialsReadOnEveryMembersColor() {
        let env = EnvironmentValues()
        var dark: [MemberColor] = []
        for member in MemberColor.allCases {
            let top = member.color.resolve(in: env)
            let ink = BadgeInk(on: member.color).resolve(in: env)
            let inkLuminance = Contrast.luminance(ink.resolve(in: env))
            // Over the whole of the badge's fill.
            for stop in [top, BadgeFill.bottom(top)] {
                #expect(Contrast.ratio(inkLuminance, Contrast.luminance(stop)) >= Contrast.large, "\(member.rawValue)")
            }
            if ink == .black { dark.append(member) }
        }
        // Only where white doesn't read (yellow 1.8, orange 2.97): the others keep it.
        #expect(dark == [.orange, .yellow])
    }

    @Test func theInkOnATypesColorReads() {
        let others = ["#22c55e", "#3b82f6", "#8e8e93", "#c8c8c8", "#47474b", "#ffffff", "#000000"]
        for hex in MemberColor.allCases.map(\.hex) + others {
            for isDark in [false, true] {
                guard let rgb = CalendarMath.typeRGB(hex, dark: isDark) else { Issue.record("\(hex)"); continue }
                let fill = Contrast.luminance(red: rgb.r, green: rgb.g, blue: rgb.b)
                let ink: Double = CalendarMath.prefersDarkText(onType: hex, dark: isDark) ? 0 : 1
                #expect(Contrast.ratio(ink, fill) >= Contrast.large, "\(hex)")
            }
        }
    }
}

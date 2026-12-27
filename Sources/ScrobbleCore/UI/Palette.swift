import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// One colour in its four versions: light mode, dark mode, and a stronger
/// version of each for Increase Contrast. A colour that is readable on white
/// is too dark on a dark row, so no colour here has one value for both.
struct AdaptiveColor: Sendable {
    let light: UInt32
    let dark: UInt32
    let strongLight: UInt32
    let strongDark: UInt32

    func hex(dark isDark: Bool, strong: Bool) -> UInt32 {
        isDark ? (strong ? strongDark : dark) : (strong ? strongLight : light)
    }

    /// The colour, which changes with the mode of the view it's in.
    var color: Color {
        #if os(macOS)
        Color(nsColor: NSColor(name: nil) { appearance in
            let match = appearance.bestMatch(from: [
                .aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua,
            ])
            let hex = hex(dark: match == .darkAqua || match == .accessibilityHighContrastDarkAqua,
                          strong: match == .accessibilityHighContrastAqua || match == .accessibilityHighContrastDarkAqua)
            return NSColor(srgbRed: Self.part(hex, 16), green: Self.part(hex, 8), blue: Self.part(hex, 0), alpha: 1)
        })
        #else
        Color(uiColor: UIColor { traits in
            let hex = hex(dark: traits.userInterfaceStyle == .dark, strong: traits.accessibilityContrast == .high)
            return UIColor(red: Self.part(hex, 16), green: Self.part(hex, 8), blue: Self.part(hex, 0), alpha: 1)
        })
        #endif
    }

    private static func part(_ hex: UInt32, _ shift: UInt32) -> CGFloat {
        CGFloat((hex >> shift) & 0xFF) / 255
    }
}

/// The app's own colours. The accent colour itself is in each app's asset
/// catalog. `PaletteTests` checks the contrast of all of them, so change a
/// value here and run the tests.
///
/// Each colour has one meaning. Pink is for what you can tap and for the bars
/// that count plays. Green, orange and red are for a state, and always come
/// with a symbol or words. A service's colour is only on its tile.
enum Palette {
    static let good = AdaptiveColor(light: 0x248A3D, dark: 0x30D158, strongLight: 0x1A6B2E, strongDark: 0x30DB5B)
    static let attention = AdaptiveColor(light: 0xC26400, dark: 0xFF9F0A, strongLight: 0x8F4700, strongDark: 0xFFB340)
    static let problem = AdaptiveColor(light: 0xD70015, dark: 0xFF453A, strongLight: 0xA80010, strongDark: 0xFF6961)

    /// Shapes on iPhone. The accent colour of dark mode is a light pink, made
    /// for words on black. White can't be read on it, and it glares in a bar.
    static let accentFill = AdaptiveColor(light: 0xC2206A, dark: 0xD3387B, strongLight: 0x901248, strongDark: 0xD3387B)

    /// Tiles behind a white symbol. In dark mode they are lighter than the
    /// service's own colour, which almost disappears on a dark row.
    static let listenbrainz = AdaptiveColor(light: 0x544A9E, dark: 0x7468C6, strongLight: 0x3F3683, strongDark: 0x7468C6)
    static let lastfm = AdaptiveColor(light: 0xD60F08, dark: 0xDE3A30, strongLight: 0xA80A05, strongDark: 0xDE3A30)
}

extension Color {
    /// It worked, or it's on.
    public static let statusGood = Palette.good.color
    /// It waits, or it needs the user, but nothing is lost.
    public static let statusAttention = Palette.attention.color
    /// It stopped.
    public static let statusProblem = Palette.problem.color

    /// The accent colour for a shape: a button with white text, the chosen
    /// day, a bar that counts plays. Words and symbols use `accentColor`.
    #if os(macOS)
    // The accent colour chosen in System Settings, which goes behind white
    // text everywhere on the Mac.
    public static let accentFill = Color.accentColor
    #else
    public static let accentFill = Palette.accentFill.color
    #endif

    static let listenbrainzTile = Palette.listenbrainz.color
    static let lastfmTile = Palette.lastfm.color
}

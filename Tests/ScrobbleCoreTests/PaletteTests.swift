import XCTest
@testable import ScrobbleCore

/// Every colour against what it's drawn on, in light and dark mode, with and
/// without Increase Contrast. The limits are WCAG's: 4.5 for text, 3 for
/// symbols and shapes. With Increase Contrast, text gets 7 where one colour
/// can reach it.
final class PaletteTests: XCTestCase {
    /// What the app draws on: list rows, the page behind them, a sheet's rows,
    /// a Mac window.
    private let lightGrounds: [UInt32] = [0xFFFFFF, 0xF2F2F7, 0xECECEC]
    private let darkGrounds: [UInt32] = [0x000000, 0x1C1C1E, 0x2C2C2E, 0x1E1E1E]
    /// A grey iPhone button, "Sync" for example.
    private let greyButton: (light: UInt32, dark: UInt32) = (0xE9E9EB, 0x39393D)

    func testStatusSymbolsShowOnEveryGround() {
        for (name, colour) in [("good", Palette.good), ("attention", Palette.attention), ("problem", Palette.problem)] {
            check(name, colour, atLeast: 3, strong: 4.5)
        }
    }

    func testServiceTilesShowOnEveryGroundAndTheirWhiteSymbolOnThem() {
        for (name, colour) in [("ListenBrainz", Palette.listenbrainz), ("Last.fm", Palette.lastfm)] {
            check(name, colour, atLeast: 3, strong: 3)
            for hex in [colour.light, colour.dark, colour.strongLight, colour.strongDark] {
                XCTAssertGreaterThanOrEqual(Self.contrast(0xFFFFFF, hex), 3, "white symbol on \(name)")
            }
        }
    }

    func testWhiteTextIsReadableOnTheAccentFill() throws {
        let mac = try accent(of: "ScrobbleKitMac")
        for (name, colour) in [("iPhone", Palette.accentFill), ("Mac", mac)] {
            for hex in [colour.light, colour.dark, colour.strongLight, colour.strongDark] {
                XCTAssertGreaterThanOrEqual(Self.contrast(0xFFFFFF, hex), 4.5, "white on the \(name) fill")
            }
            check("\(name) fill", colour, atLeast: 3, strong: 3)
        }
    }

    func testAccentTextIsReadableOnIPhone() throws {
        let colour = try accent(of: "ScrobbleKitiOS")
        check("accent", colour, atLeast: 4.5, strong: 7)
        XCTAssertGreaterThanOrEqual(Self.contrast(colour.light, greyButton.light), 4.5)
        XCTAssertGreaterThanOrEqual(Self.contrast(colour.dark, greyButton.dark), 4.5)
    }

    /// Red and orange say different things, so they stay apart in hue too.
    func testAttentionAndProblemDoNotLookAlike() {
        for (attention, problem) in [(Palette.attention.light, Palette.problem.light), (Palette.attention.dark, Palette.problem.dark)] {
            let apart = abs(Self.hue(attention) - Self.hue(problem))
            XCTAssertGreaterThan(min(apart, 360 - apart), 25)
        }
    }

    // MARK: - Helpers

    private func check(_ name: String, _ colour: AdaptiveColor, atLeast limit: Double, strong: Double,
                       file: StaticString = #filePath, line: UInt = #line) {
        for isDark in [false, true] {
            for ground in isDark ? darkGrounds : lightGrounds {
                for (isStrong, limit) in [(false, limit), (true, strong)] {
                    let hex = colour.hex(dark: isDark, strong: isStrong)
                    XCTAssertGreaterThanOrEqual(
                        Self.contrast(hex, ground), limit,
                        "\(name) #\(String(hex, radix: 16)) on #\(String(ground, radix: 16))", file: file, line: line)
                }
            }
        }
    }

    /// The accent colour of an app, from its asset catalog.
    private func accent(of app: String) throws -> AdaptiveColor {
        struct Catalog: Decodable {
            struct Entry: Decodable {
                struct Appearance: Decodable { let appearance, value: String }
                struct Value: Decodable { let components: [String: String] }
                let appearances: [Appearance]?
                let color: Value
            }
            let colors: [Entry]
        }
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let file = root.appendingPathComponent("Apps/\(app)/Assets.xcassets/AccentColor.colorset/Contents.json")
        let catalog = try JSONDecoder().decode(Catalog.self, from: Data(contentsOf: file))
        func hex(_ appearances: Set<String>) throws -> UInt32 {
            let entry = try XCTUnwrap(catalog.colors.first { Set(($0.appearances ?? []).map(\.value)) == appearances },
                                      "\(app) has no accent colour for \(appearances)")
            return try ["red", "green", "blue"].reduce(0) { sum, part in
                let text = try XCTUnwrap(entry.color.components[part])
                return try sum << 8 | XCTUnwrap(UInt32(text.dropFirst(2), radix: 16))
            }
        }
        return try AdaptiveColor(light: hex([]), dark: hex(["dark"]), strongLight: hex(["high"]), strongDark: hex(["dark", "high"]))
    }

    private static func parts(_ hex: UInt32) -> [Double] {
        [16, 8, 0].map { Double((hex >> UInt32($0)) & 0xFF) / 255 }
    }

    /// WCAG 2's contrast ratio, from 1 to 21.
    private static func contrast(_ a: UInt32, _ b: UInt32) -> Double {
        func luminance(_ hex: UInt32) -> Double {
            zip(parts(hex), [0.2126, 0.7152, 0.0722]).reduce(0) { sum, pair in
                sum + pair.1 * (pair.0 <= 0.04045 ? pair.0 / 12.92 : pow((pair.0 + 0.055) / 1.055, 2.4))
            }
        }
        let (one, other) = (luminance(a), luminance(b))
        return (max(one, other) + 0.05) / (min(one, other) + 0.05)
    }

    private static func hue(_ hex: UInt32) -> Double {
        let part = parts(hex)
        let (red, green, blue) = (part[0], part[1], part[2])
        let high = max(red, green, blue), spread = high - min(red, green, blue)
        guard spread > 0 else { return 0 }
        let sixth = high == red ? (green - blue) / spread : high == green ? 2 + (blue - red) / spread : 4 + (red - green) / spread
        return (sixth * 60 + 360).truncatingRemainder(dividingBy: 360)
    }
}

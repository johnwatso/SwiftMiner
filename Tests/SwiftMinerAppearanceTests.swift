import SwiftUI
import XCTest
@testable import SwiftMiner

final class SwiftMinerAppearanceTests: XCTestCase {
    func testTwitchPurpleTextContrastAtGradientStops() {
        for scheme in [ColorScheme.light, .dark] {
            let appearance = SwiftMinerAppearance(colorScheme: scheme, style: .atomicPurple)
            for color in appearance.prominentColors {
                XCTAssertGreaterThanOrEqual(contrast(.white, color), 4.5, "Selected sidebar label")
            }
            for color in appearance.surfaceColors(.secondary, opaque: true) {
                XCTAssertGreaterThanOrEqual(contrast(appearance.accent, color), 4.5, "Mining percentage")
            }
        }
    }

    func testReduceTransparencyMakesEveryStopOpaque() {
        for scheme in [ColorScheme.light, .dark] {
            let appearance = SwiftMinerAppearance(colorScheme: scheme, style: .atomicPurple)
            for role in [AppearanceSurfaceRole.window, .sidebar, .secondary, .elevated, .selected] {
                for color in appearance.surfaceColors(role, opaque: true) {
                    XCTAssertEqual(color.resolve(in: EnvironmentValues()).opacity, 1)
                }
            }
        }
    }

    func testOnlyActiveMiningAdoptsTheAccent() {
        let purple = SwiftMinerAppearance(colorScheme: .dark, style: .atomicPurple)
        let standard = SwiftMinerAppearance(colorScheme: .dark, style: .standard)
        XCTAssertEqual(purple.activityAccent(.green), purple.accent)
        XCTAssertEqual(standard.activityAccent(.green), .green)
        for color in [Color.orange, .red, .secondary] {
            XCTAssertEqual(purple.activityAccent(color), color)
        }
    }

    private func contrast(_ first: Color, _ second: Color) -> Float {
        func luminance(_ color: Color) -> Float {
            let rgb = color.resolve(in: EnvironmentValues())
            return 0.2126 * rgb.linearRed + 0.7152 * rgb.linearGreen + 0.0722 * rgb.linearBlue
        }
        let a = luminance(first)
        let b = luminance(second)
        return (max(a, b) + 0.05) / (min(a, b) + 0.05)
    }
}

import SwiftUI
import XCTest
@testable import SwiftMiner
import SwiftMinerService

@MainActor
final class SwiftBotIntegrationSettingsTests: XCTestCase {
    func testDisabledIntegrationIgnoresLastConnection() {
        let status = SwiftBotIntegrationStatus(enabled: false, connection: .connected)
        XCTAssertEqual(status.title, "Off")
        XCTAssertFalse(status.needsPairing)
    }

    func testPairingShortcutIsAvailableUntilConnected() {
        for state in [SwiftBotConnectionState.unpaired, .notConfigured, .disconnected] {
            XCTAssertTrue(SwiftBotIntegrationStatus(enabled: true, connection: state).needsPairing)
        }
        XCTAssertFalse(SwiftBotIntegrationStatus(enabled: true, connection: .connected).needsPairing)
    }

    func testCompanionIconIsBundledForBothAppearances() throws {
        let light = try XCTUnwrap(SwiftBotIcon.image(for: .light))
        let dark = try XCTUnwrap(SwiftBotIcon.image(for: .dark))
        XCTAssertTrue(light.isValid)
        XCTAssertTrue(dark.isValid)
        XCTAssertNotEqual(light.name(), dark.name())
    }
}

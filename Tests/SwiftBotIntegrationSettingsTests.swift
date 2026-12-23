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

    func testPairingShortcutIsOfferedOnlyWhenPairingIsNeeded() {
        for state in [SwiftBotConnectionState.unpaired, .notConfigured] {
            let status = SwiftBotIntegrationStatus(enabled: true, connection: state)
            XCTAssertTrue(status.needsPairing)
            XCTAssertFalse(status.isOffline)
        }
        XCTAssertFalse(SwiftBotIntegrationStatus(enabled: true, connection: .connected).needsPairing)
    }

    /// SwiftBot not answering says nothing about pairing, so it must not ask to pair again.
    func testOfflineSwiftBotAsksToReconnectInsteadOfPairing() {
        let status = SwiftBotIntegrationStatus(enabled: true, connection: .disconnected)
        XCTAssertEqual(status.title, "Offline")
        XCTAssertTrue(status.isOffline)
        XCTAssertFalse(status.needsPairing)
        XCTAssertFalse(SwiftBotIntegrationStatus(enabled: false, connection: .disconnected).isOffline)
    }

    func testCompanionIconIsBundledForBothAppearances() throws {
        let light = try XCTUnwrap(SwiftBotIcon.image(for: .light))
        let dark = try XCTUnwrap(SwiftBotIcon.image(for: .dark))
        XCTAssertTrue(light.isValid)
        XCTAssertTrue(dark.isValid)
        XCTAssertNotEqual(light.name(), dark.name())
    }
}

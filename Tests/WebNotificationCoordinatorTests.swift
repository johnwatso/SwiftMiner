import Foundation
import XCTest
@testable import SwiftMiner
import SwiftMinerService

@MainActor
final class WebNotificationCoordinatorTests: XCTestCase {
    private final class Store {
        var preferences: [String: MinerNotificationPreferences] = [:]
        var tokens: [String: String] = [:]
        var miners: Set<String> = ["a1", "a2"]
        var now = Date(timeIntervalSince1970: 1_000_000)
    }

    private actor Sent {
        private(set) var messages: [(NtfyMessage, NtfyDestination)] = []
        var failure: NtfyError?
        func record(_ m: NtfyMessage, _ d: NtfyDestination) throws(NtfyError) {
            if let failure { throw failure }
            messages.append((m, d))
        }
        func fail(with error: NtfyError?) { failure = error }
    }

    private func makeCoordinator(_ store: Store, sent: Sent) -> WebNotificationCoordinator {
        WebNotificationCoordinator(dependencies: .init(
            minerExists: { store.miners.contains($0) },
            discordAvailable: { $0 == "a1" },
            preferences: { store.preferences[$0] ?? MinerNotificationPreferences() },
            setPreferences: { store.preferences[$1] = $0 },
            token: { store.tokens[$0] },
            setToken: { token, id in
                let trimmed = token?.trimmingCharacters(in: .whitespaces) ?? ""
                store.tokens[id] = trimmed.isEmpty ? nil : trimmed
            },
            send: { message, destination throws(NtfyError) in try await sent.record(message, destination) },
            minerName: { $0 == "a1" ? "quietcomet" : nil },
            now: { store.now }
        ))
    }

    private func update(_ json: String) throws -> WebNotificationSettingsUpdate {
        try JSONDecoder().decode(WebNotificationSettingsUpdate.self, from: Data(json.utf8))
    }

    func testDefaultsAndUnknownMiner() async throws {
        let coordinator = makeCoordinator(Store(), sent: Sent())
        let settings = try await coordinator.notificationSettings(accountId: "a1")
        XCTAssertTrue(settings.events.campaignClaimed)
        XCTAssertTrue(settings.events.signInRequired)
        XCTAssertTrue(settings.discord.available)
        XCTAssertFalse(settings.ntfy.enabled)
        XCTAssertFalse(settings.ntfy.hasToken)

        do {
            _ = try await coordinator.notificationSettings(accountId: "gone")
            XCTFail("unknown miner")
        } catch {
            XCTAssertEqual(error, .minerNotFound)
        }
    }

    func testPartialUpdateKeepsOmittedFieldsAndTokenIsWriteOnly() async throws {
        let store = Store()
        let coordinator = makeCoordinator(store, sent: Sent())

        var settings = try await coordinator.updateNotificationSettings(accountId: "a1", update(
            #"{"events":{"campaignDetected":false},"ntfy":{"enabled":true,"topic":"swiftminer-abc","token":"tk_1"}}"#
        ))
        XCTAssertFalse(settings.events.campaignDetected)
        XCTAssertTrue(settings.events.campaignClaimed, "Omitted events keep their value")
        XCTAssertTrue(settings.ntfy.enabled)
        XCTAssertTrue(settings.ntfy.hasToken)
        XCTAssertEqual(store.tokens["a1"], "tk_1")

        // Omitting the token keeps it; an empty string clears it.
        settings = try await coordinator.updateNotificationSettings(accountId: "a1", update(#"{"discord":{"enabled":false}}"#))
        XCTAssertFalse(settings.discord.enabled)
        XCTAssertTrue(settings.ntfy.hasToken)
        settings = try await coordinator.updateNotificationSettings(accountId: "a1", update(#"{"ntfy":{"token":""}}"#))
        XCTAssertFalse(settings.ntfy.hasToken)
        XCTAssertNil(store.tokens["a1"])
    }

    func testValidationRejectsBeforeWritingAnything() async throws {
        let store = Store()
        let coordinator = makeCoordinator(store, sent: Sent())

        for (json, expected) in [
            (#"{"ntfy":{"enabled":true}}"#, WebNotificationError.invalidTopic),
            (#"{"ntfy":{"topic":"bad topic"}}"#, .invalidTopic),
            (#"{"ntfy":{"server":"http://ntfy.sh","topic":"ok","token":"tk"}}"#, .invalidServer),
        ] {
            let body = try update(json)
            do {
                _ = try await coordinator.updateNotificationSettings(accountId: "a1", body)
                XCTFail("\(json) should be rejected")
            } catch {
                XCTAssertEqual(error, expected)
            }
        }
        XCTAssertTrue(store.preferences.isEmpty)
        XCTAssertTrue(store.tokens.isEmpty, "A rejected update must not store its token")

        // An empty server resets to the public default.
        let settings = try await coordinator.updateNotificationSettings(accountId: "a1", update(#"{"ntfy":{"server":"  "}}"#))
        XCTAssertEqual(settings.ntfy.server, NtfyClient.defaultServer)
    }

    func testAccountsAreIsolated() async throws {
        let store = Store()
        let coordinator = makeCoordinator(store, sent: Sent())
        _ = try await coordinator.updateNotificationSettings(accountId: "a1", update(
            #"{"events":{"campaignClaimed":false},"ntfy":{"enabled":true,"topic":"one","token":"tk_1"}}"#
        ))
        let other = try await coordinator.notificationSettings(accountId: "a2")
        XCTAssertTrue(other.events.campaignClaimed)
        XCTAssertFalse(other.ntfy.enabled)
        XCTAssertEqual(other.ntfy.topic, "")
        XCTAssertFalse(other.ntfy.hasToken)
        XCTAssertFalse(other.discord.available)
    }

    func testTestMessageNeedsNtfyAndIsRateLimited() async throws {
        let store = Store()
        let sent = Sent()
        let coordinator = makeCoordinator(store, sent: sent)

        do {
            try await coordinator.sendTestNotification(accountId: "a1")
            XCTFail("not configured")
        } catch {
            XCTAssertEqual(error, .ntfyNotConfigured)
        }

        _ = try await coordinator.updateNotificationSettings(accountId: "a1", update(
            #"{"ntfy":{"enabled":true,"server":"https://push.example.com","topic":"swiftminer-abc","token":"tk_1"}}"#
        ))
        try await coordinator.sendTestNotification(accountId: "a1")
        let messages = await sent.messages
        XCTAssertEqual(messages.count, 1)
        XCTAssertEqual(messages.first?.1, NtfyDestination(server: URL(string: "https://push.example.com")!, topic: "swiftminer-abc", token: "tk_1"))
        XCTAssertEqual(messages.first?.0.body, "Notifications for quietcomet will arrive here.")

        do {
            try await coordinator.sendTestNotification(accountId: "a1")
            XCTFail("rate limited")
        } catch {
            XCTAssertEqual(error, .testRateLimited)
        }

        store.now = store.now.addingTimeInterval(WebNotificationCoordinator.testInterval)
        await sent.fail(with: .unauthorized)
        do {
            try await coordinator.sendTestNotification(accountId: "a1")
            XCTFail("delivery failure")
        } catch {
            XCTAssertEqual(error, .delivery(.unauthorized))
        }
    }

    // MARK: - Settings storage and routing

    func testSettingsRoutingIsPerAccountAndRemovalForgetsEverything() {
        let settings = Settings.shared
        let ids = ["notif-a", "notif-b"]
        defer { ids.forEach { settings.removeNotificationSettings(forAccountId: $0) } }

        var a = MinerNotificationPreferences()
        a.campaignClaimed = false
        a.discordEnabled = false
        a.ntfyEnabled = true
        a.ntfyTopic = "swiftminer-a"
        settings.setNotificationPreferences(a, forAccountId: "notif-a")
        settings.setNtfyToken("tk_a", forAccountId: "notif-a")

        XCTAssertEqual(settings.notificationRouting(accountId: "notif-a", event: .campaignClaimed), .none)
        let linking = settings.notificationRouting(accountId: "notif-a", event: .accountLinking)
        XCTAssertFalse(linking.discord)
        XCTAssertEqual(linking.ntfy, NtfyDestination(server: URL(string: "https://ntfy.sh")!, topic: "swiftminer-a", token: "tk_a"))
        XCTAssertNil(settings.notificationRouting(accountId: "notif-a", event: nil).ntfy, "Courtesy messages are never pushed")

        // Another account is untouched: default Discord-only routing, no token.
        XCTAssertEqual(settings.notificationRouting(accountId: "notif-b", event: .campaignClaimed), .discordOnly)
        XCTAssertNil(settings.ntfyToken(forAccountId: "notif-b"))

        settings.removeNotificationSettings(forAccountId: "notif-a")
        XCTAssertEqual(settings.notificationPreferences(forAccountId: "notif-a"), MinerNotificationPreferences())
        XCTAssertNil(settings.ntfyToken(forAccountId: "notif-a"))
    }
}

import Foundation
import XCTest
@testable import SwiftMiner
import SwiftMinerService

@MainActor
final class WebNotificationCoordinatorTests: XCTestCase {
    private final class Store {
        var preferences: [String: MinerNotificationPreferences] = [:]
        var miners: Set<String> = ["a1", "a2"]
        var warnings: [String: [WebLinkWarning]] = [:]
        var suppressions: [String: [LinkWarningSuppression]] = [:]
        var now = Date(timeIntervalSince1970: 2_000_000_000)
    }

    private func makeCoordinator(_ store: Store) -> WebNotificationCoordinator {
        WebNotificationCoordinator(dependencies: .init(
            minerExists: { store.miners.contains($0) },
            discordAvailable: { $0 == "a1" },
            preferences: { store.preferences[$0] ?? MinerNotificationPreferences() },
            setPreferences: { store.preferences[$1] = $0 },
            currentLinkWarnings: { store.warnings[$0] ?? [] },
            suppressions: { store.suppressions[$0] ?? [] },
            setSuppressions: { store.suppressions[$1] = $0.isEmpty ? nil : $0 },
            now: { store.now }
        ))
    }

    private func rivals(_ campaigns: [String] = ["c1"]) -> WebLinkWarning {
        WebLinkWarning(gameKey: "g-rivals", gameName: "Marvel Rivals", campaignIds: campaigns, awaitingDelivery: false)
    }

    // MARK: - Link warnings

    func testSuppressUsesTheServersCampaignsAndUndoRestores() async throws {
        let store = Store()
        store.warnings["a1"] = [rivals(["c2", "c1"])]
        let coordinator = makeCoordinator(store)

        let request = try JSONDecoder().decode(WebLinkWarningSuppressRequest.self, from: Data(#"{"gameKey":"g-rivals","kind":"campaign"}"#.utf8))
        var result = try await coordinator.suppressLinkWarning(accountId: "a1", request)
        XCTAssertTrue(result.warnings.isEmpty)
        XCTAssertEqual(result.suppressed.first?.campaignIds, ["c1", "c2"])
        XCTAssertEqual(store.preferences.count, 0, "Suppressions never touch other preferences")

        result = try await coordinator.restoreLinkWarnings(accountId: "a1", gameKey: "g-rivals")
        XCTAssertEqual(result.warnings.map(\.gameKey), ["g-rivals"])
        XCTAssertNil(store.suppressions["a1"])
    }

    func testRemindLaterLastsADay() async throws {
        let store = Store()
        store.warnings["a1"] = [rivals()]
        let coordinator = makeCoordinator(store)
        let request = try JSONDecoder().decode(WebLinkWarningSuppressRequest.self, from: Data(#"{"gameKey":"g-rivals","kind":"remindLater"}"#.utf8))
        _ = try await coordinator.suppressLinkWarning(accountId: "a1", request)
        XCTAssertEqual(store.suppressions["a1"]?.first?.until, store.now.addingTimeInterval(86_400))

        store.now = store.now.addingTimeInterval(86_401)
        let later = try await coordinator.linkWarnings(accountId: "a1")
        XCTAssertEqual(later.warnings.count, 1)
        XCTAssertNil(store.suppressions["a1"], "The spent snooze is pruned from storage")
    }

    func testOnlyLiveWarningsCanBeSuppressedAndMinersAreIsolated() async throws {
        let store = Store()
        store.warnings["a1"] = [rivals()]
        store.warnings["a2"] = [rivals()]
        let coordinator = makeCoordinator(store)
        let unknown = try JSONDecoder().decode(WebLinkWarningSuppressRequest.self, from: Data(#"{"gameKey":"made-up","kind":"game"}"#.utf8))
        do {
            _ = try await coordinator.suppressLinkWarning(accountId: "a1", unknown)
            XCTFail("not a live warning")
        } catch {
            XCTAssertEqual(error, .warningNotFound)
        }

        let game = try JSONDecoder().decode(WebLinkWarningSuppressRequest.self, from: Data(#"{"gameKey":"g-rivals","kind":"game"}"#.utf8))
        _ = try await coordinator.suppressLinkWarning(accountId: "a1", game)
        let other = try await coordinator.linkWarnings(accountId: "a2")
        XCTAssertEqual(other.warnings.count, 1, "Another miner keeps its warning")

        let restored = try await coordinator.restoreLinkWarnings(accountId: "a1", gameKey: nil)
        XCTAssertEqual(restored.warnings.count, 1)
        XCTAssertTrue(restored.suppressed.isEmpty)
    }

    private func update(_ json: String) throws -> WebNotificationSettingsUpdate {
        try JSONDecoder().decode(WebNotificationSettingsUpdate.self, from: Data(json.utf8))
    }

    func testDefaultsAndUnknownMiner() async throws {
        let coordinator = makeCoordinator(Store())
        let settings = try await coordinator.notificationSettings(accountId: "a1")
        XCTAssertTrue(settings.events.campaignClaimed)
        XCTAssertTrue(settings.events.signInRequired)
        XCTAssertTrue(settings.discordAvailable)

        do {
            _ = try await coordinator.notificationSettings(accountId: "gone")
            XCTFail("unknown miner")
        } catch {
            XCTAssertEqual(error, .minerNotFound)
        }
        let empty = try update(#"{"events":{}}"#)
        do {
            _ = try await coordinator.updateNotificationSettings(accountId: "gone", empty)
            XCTFail("unknown miner")
        } catch {
            XCTAssertEqual(error, .minerNotFound)
        }
    }

    func testPartialUpdateKeepsOmittedFields() async throws {
        let store = Store()
        let coordinator = makeCoordinator(store)

        var settings = try await coordinator.updateNotificationSettings(accountId: "a1", update(#"{"events":{"campaignDetected":false}}"#))
        XCTAssertFalse(settings.events.campaignDetected)
        XCTAssertTrue(settings.events.campaignClaimed, "Omitted events keep their value")

        settings = try await coordinator.updateNotificationSettings(accountId: "a1", update(#"{"events":{"campaignClaimed":false}}"#))
        XCTAssertFalse(settings.events.campaignDetected)
        XCTAssertFalse(settings.events.campaignClaimed)
        XCTAssertTrue(settings.events.signInRequired)
    }

    func testAccountsAreIsolated() async throws {
        let store = Store()
        let coordinator = makeCoordinator(store)
        _ = try await coordinator.updateNotificationSettings(accountId: "a1", update(#"{"events":{"campaignClaimed":false}}"#))
        let other = try await coordinator.notificationSettings(accountId: "a2")
        XCTAssertTrue(other.events.campaignClaimed)
        XCTAssertFalse(other.discordAvailable)
    }

    // MARK: - Settings storage and filtering

    func testSettingsFilterIsPerAccountAndRemovalForgetsEverything() {
        let settings = Settings.shared
        let ids = ["notif-a", "notif-b"]
        defer { ids.forEach { settings.removeNotificationSettings(forAccountId: $0) } }

        var a = MinerNotificationPreferences()
        a.campaignClaimed = false
        settings.setNotificationPreferences(a, forAccountId: "notif-a")

        XCTAssertFalse(settings.allowsNotification(accountId: "notif-a", event: .campaignClaimed))
        XCTAssertTrue(settings.allowsNotification(accountId: "notif-a", event: .accountLinking))
        XCTAssertTrue(settings.allowsNotification(accountId: "notif-a", event: .signInRequired))
        XCTAssertTrue(settings.allowsNotification(accountId: "notif-a", event: nil), "Courtesy messages have no toggle")
        XCTAssertTrue(settings.allowsNotification(accountId: "notif-b", event: .campaignClaimed))
        XCTAssertTrue(settings.allowsNotification(accountId: nil, event: .campaignClaimed))

        settings.setLinkWarningSuppressions(
            [LinkWarningSuppression(gameKey: "g", gameName: "G", kind: .game, createdAt: Date(timeIntervalSince1970: 1_000))],
            forAccountId: "notif-a"
        )
        XCTAssertEqual(settings.linkWarningSuppressions(forAccountId: "notif-a").map(\.gameKey), ["g"], "Survives a round trip through storage")
        XCTAssertTrue(settings.linkWarningSuppressions(forAccountId: "notif-b").isEmpty)
        XCTAssertFalse(settings.ignoredWarnings.contains { $0.hasPrefix("notif-a:") }, "Kept apart from the engine's warning mutes")

        settings.removeNotificationSettings(forAccountId: "notif-a")
        XCTAssertEqual(settings.notificationPreferences(forAccountId: "notif-a"), MinerNotificationPreferences())
        XCTAssertTrue(settings.linkWarningSuppressions(forAccountId: "notif-a").isEmpty)
    }
}

import Foundation
import XCTest
@testable import SwiftMinerService

final class MinerNotificationsTests: XCTestCase {

    func testPreferencesDefaultToPreviousBehaviourAndDecodeOtherRecords() throws {
        let defaults = MinerNotificationPreferences()
        XCTAssertTrue(defaults.campaignClaimed && defaults.accountLinking && defaults.campaignDetected)
        XCTAssertTrue(defaults.allows(.signInRequired))

        // Partial records keep defaults; keys from the parked ntfy build are ignored.
        let partial = try JSONDecoder().decode(
            MinerNotificationPreferences.self,
            from: Data(#"{"campaignDetected":false,"discordEnabled":false,"ntfyEnabled":true,"ntfyTopic":"t"}"#.utf8)
        )
        XCTAssertFalse(partial.campaignDetected)
        XCTAssertTrue(partial.campaignClaimed)

        var off = MinerNotificationPreferences()
        off.campaignClaimed = false
        off.accountLinking = false
        off.campaignDetected = false
        XCTAssertTrue(off.allows(.signInRequired), "Sign-in problems stop mining, so they cannot be silenced")
    }

    func testSettingsResponseShape() throws {
        var preferences = MinerNotificationPreferences()
        preferences.campaignDetected = false
        let settings = WebNotificationSettings(preferences: preferences, discordAvailable: false)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as? [String: Any])

        let events = try XCTUnwrap(json["events"] as? [String: Bool])
        XCTAssertEqual(events, ["campaignClaimed": true, "accountLinking": true, "campaignDetected": false, "signInRequired": true])
        XCTAssertEqual(json["discordAvailable"] as? Bool, false)
        XCTAssertEqual(Set(json.keys), ["events", "discordAvailable"])
    }

    func testErrorCodes() throws {
        let cases: [(WebNotificationError, String, Int)] = [
            (.unavailable, "notifications_unavailable", 503),
            (.minerNotFound, "miner_not_found", 404),
        ]
        for (error, code, status) in cases {
            let response = error.response
            XCTAssertEqual(response.statusCode, status)
            let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: response.body) as? [String: Any])
            XCTAssertEqual(body["error"] as? String, code)
        }
    }

    // MARK: - Link-warning suppressions

    private let now = Date(timeIntervalSince1970: 2_000_000_000)

    private func warning(_ key: String, campaigns: [String]) -> WebLinkWarning {
        WebLinkWarning(gameKey: key, gameName: key.capitalized, campaignIds: campaigns, awaitingDelivery: false)
    }

    private func suppression(_ key: String, _ kind: LinkWarningSuppression.Kind, until: Date? = nil, campaigns: [String] = []) -> LinkWarningSuppression {
        LinkWarningSuppression(gameKey: key, gameName: key.capitalized, kind: kind, until: until, campaignIds: campaigns, createdAt: now)
    }

    func testRemindLaterHidesUntilItExpires() {
        let current = [warning("rivals", campaigns: ["c1"])]
        let snoozed = [suppression("rivals", .remindLater, until: now.addingTimeInterval(60))]
        XCTAssertTrue(WebLinkWarnings.resolve(current: current, stored: snoozed, now: now).warnings.isEmpty)

        let later = WebLinkWarnings.resolve(current: current, stored: snoozed, now: now.addingTimeInterval(61))
        XCTAssertEqual(later.warnings.map(\.gameKey), ["rivals"])
        XCTAssertTrue(later.suppressed.isEmpty, "A spent snooze is dropped")
    }

    func testCampaignDismissalReturnsForANewCampaign() {
        let dismissed = [suppression("rivals", .campaign, campaigns: ["c1"])]
        let same = WebLinkWarnings.resolve(current: [warning("rivals", campaigns: ["c1"])], stored: dismissed, now: now)
        XCTAssertTrue(same.warnings.isEmpty)
        XCTAssertEqual(same.suppressed.count, 1)

        let newer = WebLinkWarnings.resolve(current: [warning("rivals", campaigns: ["c1", "c2"])], stored: dismissed, now: now)
        XCTAssertEqual(newer.warnings.map(\.gameKey), ["rivals"])
        XCTAssertTrue(newer.suppressed.isEmpty)

        // The game has no warning right now: keep the dismissal.
        XCTAssertEqual(WebLinkWarnings.resolve(current: [], stored: dismissed, now: now).suppressed.count, 1)
    }

    func testGameSuppressionIsPerGameAndIndefinite() {
        let current = [warning("rivals", campaigns: ["c1"]), warning("finals", campaigns: ["c9"])]
        let stored = [suppression("rivals", .game)]
        let resolved = WebLinkWarnings.resolve(current: current, stored: stored, now: now.addingTimeInterval(365 * 86_400))
        XCTAssertEqual(resolved.warnings.map(\.gameKey), ["finals"])
        XCTAssertEqual(resolved.suppressed.map(\.gameKey), ["rivals"])
    }
}

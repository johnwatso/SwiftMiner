import Foundation
import SwiftMinerCore
import SwiftMinerService

/// Per-miner notification preferences: which events the owner hears about as
/// a Discord DM.
///
/// The host's global DM switches and quiet hours still apply first; these
/// only narrow what an individual owner receives.
extension Settings {
    private var allNotificationPreferences: [String: MinerNotificationPreferences] {
        get {
            guard let data = notificationPreferencesData.data(using: .utf8),
                  let decoded = try? JSONDecoder().decode([String: MinerNotificationPreferences].self, from: data) else {
                return [:]
            }
            return decoded
        }
        set {
            guard let data = try? JSONEncoder().encode(newValue),
                  let encoded = String(data: data, encoding: .utf8),
                  notificationPreferencesData != encoded else { return }
            notificationPreferencesData = encoded
        }
    }

    public func notificationPreferences(forAccountId accountId: String) -> MinerNotificationPreferences {
        allNotificationPreferences[accountId] ?? MinerNotificationPreferences()
    }

    public func setNotificationPreferences(_ preferences: MinerNotificationPreferences, forAccountId accountId: String) {
        var all = allNotificationPreferences
        all[accountId] = preferences == MinerNotificationPreferences() ? nil : preferences
        allNotificationPreferences = all
    }

    /// Forgets everything stored for an account that has been removed.
    public func removeNotificationSettings(forAccountId accountId: String) {
        var all = allNotificationPreferences
        all[accountId] = nil
        allNotificationPreferences = all
        setLinkWarningSuppressions([], forAccountId: accountId)
    }

    // MARK: - Dashboard link-warning suppressions

    private var allLinkWarningSuppressions: [String: [LinkWarningSuppression]] {
        get {
            guard let data = linkWarningSuppressionsData.data(using: .utf8),
                  let decoded = try? Self.suppressionDecoder.decode([String: [LinkWarningSuppression]].self, from: data) else {
                return [:]
            }
            return decoded
        }
        set {
            guard let data = try? Self.suppressionEncoder.encode(newValue),
                  let encoded = String(data: data, encoding: .utf8),
                  linkWarningSuppressionsData != encoded else { return }
            linkWarningSuppressionsData = encoded
        }
    }

    private static let suppressionEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = .sortedKeys
        return encoder
    }()

    private static let suppressionDecoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    public func linkWarningSuppressions(forAccountId accountId: String) -> [LinkWarningSuppression] {
        allLinkWarningSuppressions[accountId] ?? []
    }

    public func setLinkWarningSuppressions(_ suppressions: [LinkWarningSuppression], forAccountId accountId: String) {
        var all = allLinkWarningSuppressions
        all[accountId] = suppressions.isEmpty ? nil : suppressions
        allLinkWarningSuppressions = all
    }

    /// Whether `accountId`'s owner wants `event`. `event` nil is a courtesy
    /// message with no toggle of its own, so it is always allowed.
    public func allowsNotification(accountId: String?, event: MinerNotificationEvent?) -> Bool {
        guard let accountId, let event else { return true }
        return notificationPreferences(forAccountId: accountId).allows(event)
    }
}

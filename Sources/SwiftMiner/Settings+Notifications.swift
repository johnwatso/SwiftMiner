import Foundation
import SwiftMinerCore
import SwiftMinerService

/// Per-miner notification preferences: which events the owner hears about and
/// whether they arrive as a Discord DM, an ntfy push, or both.
///
/// The operator's global DM switches and quiet hours still apply first; these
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

    // MARK: - ntfy tokens (Keychain)

    private static func ntfyTokens() -> [String: String] {
        guard let data = readSecret(.ntfyAccessTokens).data(using: .utf8),
              let decoded = try? JSONDecoder().decode([String: String].self, from: data) else {
            return [:]
        }
        return decoded
    }

    private static func writeNtfyTokens(_ tokens: [String: String]) {
        guard !tokens.isEmpty,
              let data = try? JSONEncoder().encode(tokens),
              let encoded = String(data: data, encoding: .utf8) else {
            writeSecret(.ntfyAccessTokens, "")
            return
        }
        writeSecret(.ntfyAccessTokens, encoded)
    }

    public func ntfyToken(forAccountId accountId: String) -> String? {
        Self.ntfyTokens()[accountId]
    }

    /// Stores the token, or removes it when `token` is nil or empty.
    public func setNtfyToken(_ token: String?, forAccountId accountId: String) {
        var tokens = Self.ntfyTokens()
        let trimmed = token?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        tokens[accountId] = trimmed.isEmpty ? nil : trimmed
        Self.writeNtfyTokens(tokens)
    }

    /// Forgets everything stored for an account that has been removed.
    public func removeNotificationSettings(forAccountId accountId: String) {
        var all = allNotificationPreferences
        all[accountId] = nil
        allNotificationPreferences = all
        if ntfyToken(forAccountId: accountId) != nil {
            setNtfyToken(nil, forAccountId: accountId)
        }
    }

    // MARK: - Routing

    /// Where `event` for `accountId` should go. `event` nil is a courtesy
    /// message with no toggle of its own: it follows the Discord choice only.
    public func notificationRouting(accountId: String?, event: MinerNotificationEvent?) -> MinerNotificationRouting {
        guard let accountId else { return .discordOnly }
        let preferences = notificationPreferences(forAccountId: accountId)
        if let event, !preferences.allows(event) { return .none }
        return MinerNotificationRouting(
            discord: preferences.discordEnabled,
            ntfy: event == nil ? nil : ntfyDestination(for: preferences, accountId: accountId)
        )
    }

    func ntfyDestination(for preferences: MinerNotificationPreferences, accountId: String) -> NtfyDestination? {
        guard preferences.ntfyEnabled,
              NtfyClient.isValidTopic(preferences.ntfyTopic),
              let server = NtfyClient.validatedServer(preferences.ntfyServer) else { return nil }
        return NtfyDestination(server: server, topic: preferences.ntfyTopic, token: ntfyToken(forAccountId: accountId))
    }
}

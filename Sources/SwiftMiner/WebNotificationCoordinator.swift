import Foundation
import SwiftMinerCore
import SwiftMinerService

/// Backs the web dashboard's per-miner notification settings. The routes have
/// already checked the viewer may manage the account; this owns validation,
/// storage and the test message.
@MainActor
final class WebNotificationCoordinator: WebNotificationProvider {
    /// Minimum gap between test messages for one account.
    static let testInterval: TimeInterval = 10

    struct Dependencies {
        var minerExists: @MainActor (String) -> Bool
        /// The miner has a Discord owner and SwiftBot is enabled.
        var discordAvailable: @MainActor (String) -> Bool
        var preferences: @MainActor (String) -> MinerNotificationPreferences
        var setPreferences: @MainActor (MinerNotificationPreferences, String) -> Void
        var token: @MainActor (String) -> String?
        var setToken: @MainActor (String?, String) -> Void
        var send: @Sendable (NtfyMessage, NtfyDestination) async throws(NtfyError) -> Void
        var minerName: @MainActor (String) -> String?
        var now: @MainActor () -> Date
    }

    private let dependencies: Dependencies
    private var lastTestAt: [String: Date] = [:]

    init(dependencies: Dependencies) {
        self.dependencies = dependencies
    }

    convenience init(model: NavigationModel) {
        self.init(dependencies: .live(model: model))
    }

    // MARK: - WebNotificationProvider

    func notificationSettings(accountId: String) async throws(WebNotificationError) -> WebNotificationSettings {
        guard dependencies.minerExists(accountId) else { throw .minerNotFound }
        return settings(for: accountId)
    }

    func updateNotificationSettings(
        accountId: String,
        _ update: WebNotificationSettingsUpdate
    ) async throws(WebNotificationError) -> WebNotificationSettings {
        guard dependencies.minerExists(accountId) else { throw .minerNotFound }
        var preferences = dependencies.preferences(accountId)

        if let events = update.events {
            if let value = events.campaignClaimed { preferences.campaignClaimed = value }
            if let value = events.accountLinking { preferences.accountLinking = value }
            if let value = events.campaignDetected { preferences.campaignDetected = value }
        }
        if let enabled = update.discord?.enabled { preferences.discordEnabled = enabled }

        if let ntfy = update.ntfy {
            if let server = ntfy.server {
                let trimmed = server.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    preferences.ntfyServer = NtfyClient.defaultServer
                } else {
                    guard let url = NtfyClient.validatedServer(trimmed) else { throw .invalidServer }
                    preferences.ntfyServer = url.absoluteString
                }
            }
            if let topic = ntfy.topic {
                let trimmed = topic.trimmingCharacters(in: .whitespacesAndNewlines)
                guard trimmed.isEmpty || NtfyClient.isValidTopic(trimmed) else { throw .invalidTopic }
                preferences.ntfyTopic = trimmed
            }
            if let enabled = ntfy.enabled { preferences.ntfyEnabled = enabled }
        }
        // ntfy cannot be on without somewhere to deliver to.
        if preferences.ntfyEnabled && !NtfyClient.isValidTopic(preferences.ntfyTopic) {
            throw .invalidTopic
        }

        // Validate everything before writing anything.
        dependencies.setPreferences(preferences, accountId)
        if let token = update.ntfy?.token {
            dependencies.setToken(token, accountId)
        }
        return settings(for: accountId)
    }

    func sendTestNotification(accountId: String) async throws(WebNotificationError) {
        guard dependencies.minerExists(accountId) else { throw .minerNotFound }
        let preferences = dependencies.preferences(accountId)
        guard preferences.ntfyEnabled,
              NtfyClient.isValidTopic(preferences.ntfyTopic),
              let server = NtfyClient.validatedServer(preferences.ntfyServer) else {
            throw .ntfyNotConfigured
        }
        let now = dependencies.now()
        if let last = lastTestAt[accountId], now.timeIntervalSince(last) < Self.testInterval {
            throw .testRateLimited
        }
        // Reserved before suspending, so a second click cannot slip through.
        lastTestAt[accountId] = now

        let destination = NtfyDestination(server: server, topic: preferences.ntfyTopic, token: dependencies.token(accountId))
        let name = dependencies.minerName(accountId) ?? "your miner"
        let message = NtfyMessage(
            title: "SwiftMiner test",
            body: "Notifications for \(name) will arrive here.",
            tags: ["white_check_mark"]
        )
        do {
            try await dependencies.send(message, destination)
        } catch {
            throw .delivery(error)
        }
    }

    // MARK: - Helpers

    private func settings(for accountId: String) -> WebNotificationSettings {
        WebNotificationSettings(
            preferences: dependencies.preferences(accountId),
            discordAvailable: dependencies.discordAvailable(accountId),
            hasToken: dependencies.token(accountId) != nil
        )
    }
}

extension WebNotificationCoordinator.Dependencies {
    static func live(model: NavigationModel) -> Self {
        let client = NtfyClient()
        return Self(
            minerExists: { [weak model] accountId in
                model?.minerManager.miners.contains { $0.accountId == accountId } ?? false
            },
            discordAvailable: { [weak model] accountId in
                guard Settings.shared.swiftBotEnabled else { return false }
                return model?.minerManager.miners.first { $0.accountId == accountId }?.ownerDiscordId != nil
            },
            preferences: { Settings.shared.notificationPreferences(forAccountId: $0) },
            setPreferences: { Settings.shared.setNotificationPreferences($0, forAccountId: $1) },
            token: { Settings.shared.ntfyToken(forAccountId: $0) },
            setToken: { Settings.shared.setNtfyToken($0, forAccountId: $1) },
            send: { message, destination throws(NtfyError) in
                try await client.send(message, to: destination)
            },
            minerName: { [weak model] accountId in
                model?.minerManager.miners.first { $0.accountId == accountId }?.displayName
            },
            now: { Date() }
        )
    }
}

import Foundation
import SwiftMinerCore
import SwiftMinerService

/// Backs the web dashboard's per-miner notification settings. The routes have
/// already checked the viewer may manage the account; this owns storage.
@MainActor
final class WebNotificationCoordinator: WebNotificationProvider {
    struct Dependencies {
        var minerExists: @MainActor (String) -> Bool
        /// The miner has a Discord owner and SwiftBot is enabled.
        var discordAvailable: @MainActor (String) -> Bool
        var preferences: @MainActor (String) -> MinerNotificationPreferences
        var setPreferences: @MainActor (MinerNotificationPreferences, String) -> Void
        /// The miner's account-link warnings right now, before suppressions.
        var currentLinkWarnings: @MainActor (String) -> [WebLinkWarning]
        var suppressions: @MainActor (String) -> [LinkWarningSuppression]
        var setSuppressions: @MainActor ([LinkWarningSuppression], String) -> Void
        var now: @MainActor () -> Date
    }

    private let dependencies: Dependencies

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
        dependencies.setPreferences(preferences, accountId)
        return settings(for: accountId)
    }

    // MARK: - Link warnings

    func linkWarnings(accountId: String) async throws(WebNotificationError) -> WebLinkWarnings {
        guard dependencies.minerExists(accountId) else { throw .minerNotFound }
        return resolvedLinkWarnings(for: accountId)
    }

    func suppressLinkWarning(
        accountId: String,
        _ request: WebLinkWarningSuppressRequest
    ) async throws(WebNotificationError) -> WebLinkWarnings {
        guard dependencies.minerExists(accountId) else { throw .minerNotFound }
        // Only a warning that is live can be dismissed, and its campaigns come
        // from the server's view, not the request.
        guard let warning = dependencies.currentLinkWarnings(accountId).first(where: { $0.gameKey == request.gameKey }) else {
            throw .warningNotFound
        }
        let now = dependencies.now()
        let suppression = LinkWarningSuppression(
            gameKey: warning.gameKey,
            gameName: warning.gameName,
            kind: request.kind,
            until: request.kind == .remindLater ? now.addingTimeInterval(LinkWarningSuppression.remindLaterInterval) : nil,
            campaignIds: request.kind == .campaign ? warning.campaignIds.sorted() : [],
            createdAt: now
        )
        var stored = dependencies.suppressions(accountId).filter { $0.gameKey != warning.gameKey }
        stored.append(suppression)
        dependencies.setSuppressions(stored, accountId)
        return resolvedLinkWarnings(for: accountId)
    }

    func restoreLinkWarnings(accountId: String, gameKey: String?) async throws(WebNotificationError) -> WebLinkWarnings {
        guard dependencies.minerExists(accountId) else { throw .minerNotFound }
        let stored = gameKey.map { key in dependencies.suppressions(accountId).filter { $0.gameKey != key } } ?? []
        dependencies.setSuppressions(stored, accountId)
        return resolvedLinkWarnings(for: accountId)
    }

    /// Applies the live suppressions and drops spent ones from storage.
    private func resolvedLinkWarnings(for accountId: String) -> WebLinkWarnings {
        let stored = dependencies.suppressions(accountId)
        let resolved = WebLinkWarnings.resolve(
            current: dependencies.currentLinkWarnings(accountId),
            stored: stored,
            now: dependencies.now()
        )
        if resolved.suppressed.count != stored.count {
            dependencies.setSuppressions(resolved.suppressed, accountId)
        }
        return resolved
    }

    // MARK: - Helpers

    private func settings(for accountId: String) -> WebNotificationSettings {
        WebNotificationSettings(
            preferences: dependencies.preferences(accountId),
            discordAvailable: dependencies.discordAvailable(accountId)
        )
    }
}

extension WebNotificationCoordinator.Dependencies {
    static func live(model: NavigationModel) -> Self {
        Self(
            minerExists: { [weak model] accountId in
                model?.minerManager.miners.contains { $0.accountId == accountId } ?? false
            },
            discordAvailable: { [weak model] accountId in
                guard Settings.shared.swiftBotEnabled else { return false }
                return model?.minerManager.miners.first { $0.accountId == accountId }?.ownerDiscordId != nil
            },
            preferences: { Settings.shared.notificationPreferences(forAccountId: $0) },
            setPreferences: { Settings.shared.setNotificationPreferences($0, forAccountId: $1) },
            currentLinkWarnings: { [weak model] accountId in
                guard let miner = model?.minerManager.miners.first(where: { $0.accountId == accountId }) else { return [] }
                return WebNotificationCoordinator.linkWarnings(for: miner, settings: .shared)
            },
            suppressions: { Settings.shared.linkWarningSuppressions(forAccountId: $0) },
            setSuppressions: { Settings.shared.setLinkWarningSuppressions($0, forAccountId: $1) },
            now: { Date() }
        )
    }
}

extension WebNotificationCoordinator {
    /// One warning per prioritised game with a live campaign whose game account
    /// isn't linked. Same rule as the app's link reminder
    /// (`MinerAttention.accountLinkReminderCampaign`), but every game rather
    /// than the first, and without the engine's alert mutes: the dashboard has
    /// its own suppressions.
    static func linkWarnings(for miner: MinerManager.ManagedMiner, settings: Settings) -> [WebLinkWarning] {
        guard !miner.campaignsAreProvisional else { return [] }
        let priorityKeys = Set(
            settings.priorityGames(forAccountId: miner.accountId)
                .map(NavigationModel.normalizedGameKey)
                .filter { !$0.isEmpty }
        )
        guard !priorityKeys.isEmpty else { return [] }

        let blockers = miner.allCampaigns.filter { campaign in
            campaign.isTimeActive
                && campaign.status != .disabled
                && miner.needsAccountLink(campaign)
                && (priorityKeys.contains(NavigationModel.normalizedGameKey(campaign.game.name))
                    || priorityKeys.contains(NavigationModel.normalizedGameKey(campaign.game.id)))
        }
        let byGame = Dictionary(grouping: blockers, by: MinerAttention.warningGameId(for:))
        return byGame.compactMap { gameKey, campaigns -> WebLinkWarning? in
            guard let sample = campaigns.first else { return nil }
            return WebLinkWarning(
                gameKey: gameKey,
                gameName: sample.game.name,
                campaignIds: campaigns.map(\.id).sorted(),
                awaitingDelivery: campaigns.allSatisfy(\.isFullyComplete)
            )
        }
        .sorted { $0.gameName.localizedCaseInsensitiveCompare($1.gameName) == .orderedAscending }
    }
}

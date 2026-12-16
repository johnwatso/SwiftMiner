// Bridges NavigationModel state into DiscordUserProjection lookups for the
// web dashboard and SwiftBot. Split from NavigationModel.swift.
import SwiftUI
import SwiftMinerCore
import SwiftMinerService

final class NavigationProjectionStateProvider: ProjectionStateProvider, @unchecked Sendable {
    private weak var model: NavigationModel?

    init(model: NavigationModel) {
        self.model = model
    }

    func activeCampaign(for discordUserId: String) async -> DiscordUserProjection.ActiveCampaign? {
        let optionalMiner = await MainActor.run { model?.minerForDiscordUser(discordUserId) }
        guard let miner = optionalMiner else { return nil }
        let summary = await model?.minerManager.getMinerActivitySummary(minerId: miner.id)
        
        return await MainActor.run {
            guard let campaignId = miner.currentCampaignId,
                  let campaign = miner.allCampaigns.first(where: { $0.id == campaignId }) else {
                return nil
            }
            return Self.activeCampaignProjection(
                from: campaign,
                miner: miner,
                currentChannelName: summary?.currentChannelName,
                currentChannelId: summary?.currentChannelId
            )
        }
    }

    func recentCompletedCampaigns(
        for discordUserId: String,
        limit: Int
    ) async -> [DiscordUserProjection.RecentCampaign] {
        let accountId = await MainActor.run {
            model?.minerForDiscordUser(discordUserId)?.accountId
        }
        guard let accountId else { return [] }
        return await completedCampaigns(forAccountId: accountId, limit: limit)
    }

    func projectionState(for discordUserId: String) async -> DiscordUserProjection.ProjectionState? {
        await MainActor.run {
            guard let miner = model?.minerForDiscordUser(discordUserId) else { return nil }
            if miner.needsAuth || miner.status == .blockedAccountNotLinked || miner.status == .error {
                return .blocked
            }
            if miner.currentCampaignId != nil {
                return .active
            }
            return nil
        }
    }

    func priorityGames(for discordUserId: String) async -> [String] {
        await MainActor.run {
            guard let model, let miner = model.minerForDiscordUser(discordUserId) else { return [] }
            return model.priorityGames(for: miner)
        }
    }

    func priorityGameArtwork(for discordUserId: String) async -> [String: String] {
        let accountId = await MainActor.run {
            model?.minerForDiscordUser(discordUserId)?.accountId
        }
        guard let accountId else { return [:] }
        return await resolvedPriorityGameArtwork(forAccountId: accountId)
    }

    func personalPriorityGames(for discordUserId: String) async -> [String] {
        await MainActor.run {
            guard let model, let miner = model.minerForDiscordUser(discordUserId) else { return [] }
            return Settings.shared.personalPriorityGames(forAccountId: miner.accountId)
        }
    }

    func includesGlobalPriorityGames(for discordUserId: String) async -> Bool {
        await MainActor.run {
            guard let model, let miner = model.minerForDiscordUser(discordUserId) else { return true }
            return Settings.shared.includesGlobalPriorityGames(forAccountId: miner.accountId)
        }
    }

    func prioritySource(for discordUserId: String) async -> String {
        await MainActor.run {
            guard let model, let miner = model.minerForDiscordUser(discordUserId) else { return "global" }
            return Settings.shared.prioritySource(forAccountId: miner.accountId).rawValue
        }
    }

    func excludedGames(for discordUserId: String) async -> [String] {
        await MainActor.run {
            guard let model, let miner = model.minerForDiscordUser(discordUserId) else { return [] }
            return Settings.shared.accountExcludedGames[miner.accountId, default: []]
        }
    }

    func diagnostics(for discordUserId: String) async -> DiscordUserProjection.Diagnostics? {
        let optionalMiner = await MainActor.run { model?.minerForDiscordUser(discordUserId) }
        guard let miner = optionalMiner else { return nil }
        let summary = await model?.minerManager.getMinerActivitySummary(minerId: miner.id)
        return await MainActor.run {
            Self.diagnosticsProjection(from: miner, summary: summary)
        }
    }

    /// The person whose shared (global) priority list every miner on this host
    /// falls back to: the account marked as operator in the app. SwiftBot's
    /// Discord handle wins when the operator is linked, because that is the
    /// name a miner already knows them by; the Twitch login is the fallback.
    func sharedPriorityOwner() async -> DiscordUserProjection.PriorityOwner? {
        await MainActor.run {
            guard let model else { return nil }
            let miners = model.minerManager.miners
            // The flagged operator when there is one. Otherwise only a
            // single-miner host can answer this without guessing: on a host
            // with several accounts and nobody marked, naming one of them
            // would be an invention, so the dashboard falls back to generic
            // copy instead.
            let candidate = miners.first(where: { $0.isOperator }) ?? (miners.count == 1 ? miners.first : nil)
            guard let operatorMiner = candidate else { return nil }
            let discordUser = operatorMiner.ownerDiscordId.flatMap { model.discordUsersById[$0] }
            let discordDisplayName = operatorMiner.ownerDiscordId.flatMap { model.discordDisplayNamesById[$0] }
            return DiscordUserProjection.PriorityOwner.resolve(
                discordUsername: discordUser?.username,
                discordDisplayName: discordUser?.displayName ?? discordDisplayName,
                twitchUsername: operatorMiner.username
            )
        }
    }

    // MARK: - Twitch-principal variants (keyed by mined account id)

    func activeCampaign(forTwitchAccount accountId: String) async -> DiscordUserProjection.ActiveCampaign? {
        let optionalMiner = await MainActor.run { model?.minerForAccount(accountId) }
        guard let miner = optionalMiner else { return nil }
        let summary = await model?.minerManager.getMinerActivitySummary(minerId: miner.id)
        
        return await MainActor.run {
            guard let campaignId = miner.currentCampaignId,
                  let campaign = miner.allCampaigns.first(where: { $0.id == campaignId }) else {
                return nil
            }
            return Self.activeCampaignProjection(
                from: campaign,
                miner: miner,
                currentChannelName: summary?.currentChannelName,
                currentChannelId: summary?.currentChannelId
            )
        }
    }

    func recentCompletedCampaigns(forTwitchAccount accountId: String, limit: Int) async -> [DiscordUserProjection.RecentCampaign] {
        await completedCampaigns(forAccountId: accountId, limit: limit)
    }

    func projectionState(forTwitchAccount accountId: String) async -> DiscordUserProjection.ProjectionState? {
        await MainActor.run {
            guard let miner = model?.minerForAccount(accountId) else { return nil }
            if miner.needsAuth || miner.status == .blockedAccountNotLinked || miner.status == .error {
                return .blocked
            }
            if miner.currentCampaignId != nil {
                return .active
            }
            return nil
        }
    }

    func priorityGames(forTwitchAccount accountId: String) async -> [String] {
        await MainActor.run {
            guard let model, let miner = model.minerForAccount(accountId) else { return [] }
            return model.priorityGames(for: miner)
        }
    }

    func priorityGameArtwork(forTwitchAccount accountId: String) async -> [String: String] {
        await resolvedPriorityGameArtwork(forAccountId: accountId)
    }

    func personalPriorityGames(forTwitchAccount accountId: String) async -> [String] {
        await MainActor.run {
            guard let model, model.minerForAccount(accountId) != nil else { return [] }
            return Settings.shared.personalPriorityGames(forAccountId: accountId)
        }
    }

    func includesGlobalPriorityGames(forTwitchAccount accountId: String) async -> Bool {
        await MainActor.run {
            guard let model, model.minerForAccount(accountId) != nil else { return true }
            return Settings.shared.includesGlobalPriorityGames(forAccountId: accountId)
        }
    }

    func prioritySource(forTwitchAccount accountId: String) async -> String {
        await MainActor.run {
            guard let model, model.minerForAccount(accountId) != nil else { return "global" }
            return Settings.shared.prioritySource(forAccountId: accountId).rawValue
        }
    }

    func excludedGames(forTwitchAccount accountId: String) async -> [String] {
        await MainActor.run {
            guard let model, model.minerForAccount(accountId) != nil else { return [] }
            return Settings.shared.accountExcludedGames[accountId, default: []]
        }
    }

    func diagnostics(forTwitchAccount accountId: String) async -> DiscordUserProjection.Diagnostics? {
        let optionalMiner = await MainActor.run { model?.minerForAccount(accountId) }
        guard let miner = optionalMiner else { return nil }
        let summary = await model?.minerManager.getMinerActivitySummary(minerId: miner.id)
        return await MainActor.run {
            Self.diagnosticsProjection(from: miner, summary: summary)
        }
    }

    @MainActor
    private static func priorityGameArtwork(
        for miner: MinerManager.ManagedMiner,
        knownCampaigns: [CampaignViewData]
    ) -> [String: String] {
        var artworkByGame = [String: String]()

        func addArtwork(_ url: URL?, for gameName: String) {
            let key = gameName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !key.isEmpty,
                  let url,
                  url.scheme?.lowercased() == "https" else { return }
            artworkByGame[key] = url.absoluteString
        }

        let artworkIndex = OverviewArtworkResolver.ArtworkIndex(
            campaigns: knownCampaigns,
            fallbackCampaigns: miner.allCampaigns
        )
        for preference in Settings.shared.gamePreferences where preference.state == .preferred {
            addArtwork(
                artworkIndex.artworkURL(for: preference) ?? preference.resolvedBoxArtURL,
                for: preference.gameName
            )
            // Only remote custom URLs can be served to the dashboard.
            addArtwork(preference.customArtworkURL, for: preference.gameName)
            // The dashboard looks a wildcard up by its token, not its display
            // name. Give it the franchise's newest known title, as the app's
            // queue does, so the page never falls back to guessing art from
            // the bare series name (Twitch's dated "Call of Duty" category).
            if let wildcard = preference.wildcard {
                let newest = knownCampaigns
                    .filter { wildcard.matches(gameName: $0.gameName) && $0.artworkURL?.scheme?.lowercased() == "https" }
                    .max { $0.startDate < $1.startDate }?
                    .artworkURL
                addArtwork(newest ?? preference.resolvedBoxArtURL, for: wildcard.priorityToken)
                addArtwork(preference.customArtworkURL, for: wildcard.priorityToken)
            }
        }
        for campaign in miner.allCampaigns {
            let key = campaign.game.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if artworkByGame[key] == nil {
                addArtwork(campaign.game.boxArtURL, for: campaign.game.name)
            }
        }
        return artworkByGame
    }

    /// Older preferences stored only a display name. Fill those gaps from Twitch's
    /// category search once, then persist the canonical box art with the existing
    /// preference so dashboard refreshes never have to infer a CDN URL from a name.
    private func resolvedPriorityGameArtwork(forAccountId accountId: String) async -> [String: String] {
        let snapshot = await MainActor.run { priorityArtworkSnapshot(forAccountId: accountId) }
        guard !snapshot.unresolvedGames.isEmpty else { return snapshot.artwork }

        for gameName in snapshot.unresolvedGames {
            guard let match = await matchingTwitchCategory(for: gameName) else { continue }
            await MainActor.run {
                persistArtwork(match, forPreferredGameNamed: gameName)
            }
        }

        return await MainActor.run {
            priorityArtworkSnapshot(forAccountId: accountId).artwork
        }
    }

    @MainActor
    private func priorityArtworkSnapshot(forAccountId accountId: String) -> (
        artwork: [String: String],
        unresolvedGames: [String]
    ) {
        guard let model, let miner = model.minerForAccount(accountId) else { return ([:], []) }
        let artwork = Self.priorityGameArtwork(
            for: miner,
            knownCampaigns: model.minerManager.dataCoordinator.lastKnownAllCampaigns
        )
        let preferredNames = Set(
            Settings.shared.gamePreferences
                .filter { $0.state == .preferred }
                .map { Self.normalizedGameName($0.gameName) }
        )
        let unresolvedGames = model.priorityGames(for: miner).filter { gameName in
            let normalized = Self.normalizedGameName(gameName)
            let artworkKey = gameName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return !normalized.isEmpty && preferredNames.contains(normalized) && artwork[artworkKey] == nil
        }
        return (artwork, unresolvedGames)
    }

    @MainActor
    private func matchingTwitchCategory(for gameName: String) async -> Game? {
        guard let model else { return nil }
        guard let categories = try? await model.minerManager.dataCoordinator.searchCategories(query: gameName) else {
            return nil
        }
        let requested = Self.normalizedGameName(gameName)
        return categories.first { Self.normalizedGameName($0.name) == requested }
    }

    @MainActor
    private func persistArtwork(_ game: Game, forPreferredGameNamed gameName: String) {
        guard game.boxArtURL?.scheme?.lowercased() == "https" else { return }
        let requested = Self.normalizedGameName(gameName)
        guard Settings.shared.gamePreferences.contains(where: {
            $0.state == .preferred && Self.normalizedGameName($0.gameName) == requested
        }) else { return }

        // Preserve the user's displayed priority name while adding Twitch's ID and
        // durable artwork URL to the existing preference.
        Settings.shared.setGamePreference(
            Game(id: game.id, name: gameName, boxArtURL: game.boxArtURL),
            state: .preferred
        )
    }

    private static func normalizedGameName(_ value: String) -> String {
        value
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .joined()
            .lowercased()
    }

    // Progress must come from the same reconciliation the native GUI uses:
    // Twitch's inventory payload alone (`drop.progress`) is absent for drops the
    // API isn't currently reporting, so the web showed 0 for minutes the miner's
    // persisted ledger already knows about.
    @MainActor
    private static func activeCampaignProjection(
        from campaign: Campaign,
        miner: MinerManager.ManagedMiner,
        currentChannelName: String? = nil,
        currentChannelId: String? = nil
    ) -> DiscordUserProjection.ActiveCampaign {
        let aggregate = MinerOperatorPresentation.aggregateProgress(for: campaign, miner: miner)
        let totalRequired = aggregate?.requiredMinutes ?? 0
        let totalCurrent = aggregate?.currentMinutes ?? 0
        let pct = aggregate?.percent ?? 0
        // The host's campaign list can belong to another Twitch account.
        let next = campaign.earnableDrops.first
        return DiscordUserProjection.ActiveCampaign(
            campaignId: campaign.id,
            game: campaign.game.name,
            progress: DiscordUserProjection.Progress(
                current: totalCurrent,
                required: totalRequired,
                unit: "minutes",
                pct: pct
            ),
            endsAt: campaign.endDate,
            boxArtURL: campaign.game.boxArtURL?.absoluteString,
            currentChannelName: currentChannelName,
            currentChannelId: currentChannelId,
            campaignName: campaign.name,
            nextDropName: next.map { $0.name.isEmpty ? ($0.reward?.name ?? "") : $0.name },
            nextDropImageURL: WebCampaignReward.artworkURL(next?.imageURL)
                ?? WebCampaignReward.artworkURL(next?.reward?.imageURL)
        )
    }

    /// Mirrors the native Drops > Completed filter, including completed campaigns
    /// outside the normal curated mining feed, then groups them by game.
    @MainActor
    private func completedCampaigns(
        forAccountId accountId: String,
        limit: Int
    ) async -> [DiscordUserProjection.RecentCampaign] {
        guard let model, let miner = model.minerForAccount(accountId),
              let service = model.minerManager.dataCoordinator.getDataService(for: miner.id) else { return [] }
        // Account-local persisted/cache snapshot only. Fleet aggregates can contain
        // another account's successful claims and must never back a self-service API.
        let campaigns = await service.allCampaigns()
        let claimTimes = await model.claimTimes(forAccountId: accountId)
        return Self.completedCampaignProjections(
            campaigns,
            excludedGames: Settings.shared.excludedGames(forAccountId: accountId),
            limit: limit,
            claimedAtByDropId: Self.claimDates(for: miner, claimTimes: claimTimes)
        )
    }

    /// Maps each of the miner's drops to when it was claimed, using the same
    /// `accountId:benefitId` key the claim ledger is written with.
    @MainActor
    static func claimDates(for miner: MinerManager.ManagedMiner, claimTimes: [String: Date]) -> [String: Date] {
        claimDates(accountId: miner.accountId, drops: miner.allCampaigns.flatMap(\.drops), claimTimes: claimTimes)
    }

    static func claimDates(accountId: String, drops: [Drop], claimTimes: [String: Date]) -> [String: Date] {
        guard !claimTimes.isEmpty else { return [:] }
        var dates: [String: Date] = [:]
        for drop in drops {
            // Must match how NavigationModel records claims into the ledger.
            let benefitId = drop.benefitIds.first ?? drop.benefitID.nilIfBlank ?? drop.id
            if let date = claimTimes["\(accountId):\(benefitId)"] { dates[drop.id] = date }
        }
        return dates
    }

    @MainActor
    static func completedCampaignProjections(
        _ accountCampaigns: [CampaignViewData], excludedGames: [String], limit: Int,
        claimedAtByDropId: [String: Date] = [:]
    ) -> [DiscordUserProjection.RecentCampaign] {
        let excluded = GameMatchIndex(gamePreferences: [], priorityGames: [], excludedGames: excludedGames)
        return accountCampaigns
            .filter { shouldIncludeInCompletedCampaigns($0, excluded: excluded) }
            .sorted {
                if $0.endDate != $1.endDate { return $0.endDate > $1.endDate }
                return $0.id < $1.id
            }
            .prefix(max(limit, 0))
            .map { recentCampaignProjection(from: $0, claimedAtByDropId: claimedAtByDropId) }
    }

    /// Completed-drop history must be backed by an actual successful claim.
    /// A campaign with completed watch progress but no claim is still pending
    /// work, and should not appear as a completion in the web dashboard.
    ///
    /// A user's exclusions remain authoritative, but claimed campaigns are
    /// intentionally not limited to the normal curated mining feed.
    @MainActor
    static func shouldIncludeInCompletedCampaigns(
        _ campaign: CampaignViewData,
        excludedGames: [String]
    ) -> Bool {
        shouldIncludeInCompletedCampaigns(
            campaign,
            excluded: GameMatchIndex(
                gamePreferences: [],
                priorityGames: [],
                excludedGames: excludedGames
            )
        )
    }

    @MainActor
    static func shouldIncludeInCompletedCampaigns(
        _ campaign: CampaignViewData,
        excluded: GameMatchIndex
    ) -> Bool {
        guard campaign.dropsClaimed > 0 else { return false }
        return !excluded.isExcluded(gameName: campaign.gameName, gameId: campaign.gameId)
    }

    private static func recentCampaignProjection(
        from campaign: CampaignViewData,
        claimedAtByDropId: [String: Date]
    ) -> DiscordUserProjection.RecentCampaign {
        DiscordUserProjection.RecentCampaign(
            campaignId: campaign.id,
            campaignName: campaign.campaignName,
            game: campaign.gameName,
            // The latest claim among this campaign's own rewards.
            completedAt: campaign.drops.compactMap { claimedAtByDropId[$0.id] }.max(),
            claimedDrops: campaign.dropsClaimed,
            totalDrops: campaign.totalDrops,
            endsAt: campaign.endDate,
            boxArtURL: campaign.artworkURL?.absoluteString,
            rewards: campaign.drops.isEmpty ? nil : campaign.drops.map { drop in
                WebCampaignReward(
                    id: drop.id, name: drop.name,
                    imageURL: WebCampaignReward.artworkURL(drop.imageURL),
                    isClaimed: drop.isClaimed, isClaimable: drop.isClaimable,
                    requiresSubscription: drop.isSubscriptionRequired
                )
            }
        )
    }

    @MainActor
    private static func diagnosticsProjection(
        from miner: MinerManager.ManagedMiner,
        summary: MinerManager.MinerActivitySummary?
    ) -> DiscordUserProjection.Diagnostics {
        let snapshot = MinerHealthSnapshot.make(miner: miner)
        return DiscordUserProjection.Diagnostics(
            health: snapshot.health.rawValue,
            statusRaw: miner.status.rawValue,
            statusLabel: snapshot.statusLabel,
            isRunning: miner.isRunning,
            isHealthy: miner.isHealthy,
            isStalled: miner.isStalled,
            stallConfidencePercent: snapshot.stallConfidencePercent,
            stallSignals: snapshot.stallSignals,
            lastSuccessfulPollAt: snapshot.lastSuccessfulPollAt,
            lastEventAt: snapshot.lastEventAt,
            lastCampaignRefreshAt: snapshot.lastCampaignRefreshAt,
            minutesSinceLastProgress: summary?.minutesSinceLastProgress,
            currentChannelName: summary?.currentChannelName,
            currentChannelId: summary?.currentChannelId,
            lastSwitchReason: summary?.lastSwitchReason?.summary,
            lastSwitchAt: summary?.lastSwitchAt,
            recentEvents: summary?.recentEvents.map {
                DiscordUserProjection.DiagnosticEvent(
                    timestamp: $0.timestamp,
                    type: $0.type.rawValue,
                    summary: $0.summary
                )
            } ?? []
        )
    }

}

extension NavigationModel {
    func minerForDiscordUser(_ discordUserId: String) -> MinerManager.ManagedMiner? {
        minerManager.miners.first { miner in
            miner.ownerDiscordId == discordUserId
        }
    }

    func minerForAccount(_ accountId: String) -> MinerManager.ManagedMiner? {
        minerManager.miners.first { $0.accountId == accountId }
    }
}

// MARK: - Supporting Models

// SwiftBot connectivity, pairing, and projection-push integration for
// NavigationModel. Split from NavigationModel.swift; same class, same
// @MainActor isolation.
import SwiftUI
import SwiftMinerCore
import SwiftMinerService

extension NavigationModel {
    // MARK: - SwiftBot Integration

    /// Trigger a SwiftBot connectivity check and update local state.
    public func checkSwiftBotConnection() async {
        guard Settings.shared.swiftBotEnabled else {
            self.swiftBotState = .notConfigured
            return
        }
        let newState = await swiftBotConnectionService.checkHealth()
        if swiftBotState != newState { swiftBotState = newState }
        if newState == .connected {
            // Health and the user directory become ready independently while
            // SwiftBot launches. Refreshing identities on every connected
            // health pass lets a failed startup lookup recover without the
            // user having to reopen Settings or relaunch either app.
            await refreshDiscordDisplayNames()
        }
    }

    /// Update the SwiftBot endpoint and refresh connectivity.
    public func updateSwiftBotEndpoint(_ urlString: String) async {
        guard Settings.shared.swiftBotEnabled else { return }
        await swiftBotConnectionService.updateEndpoint(urlString)
        await checkSwiftBotConnection()
    }

    /// Monitor the setting even when the integration pane is closed, for example
    /// when a backup is restored or preferences are reset.
    func observeSwiftBotEnabled() {
        _ = withObservationTracking {
            Settings.shared.swiftBotEnabled
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.observeSwiftBotEnabled()
                await self?.updateSwiftBotWebhookConfig()
            }
        }
    }

    /// Refresh webhook delivery settings after the user edits the SwiftBot callback URL or HMAC secret.
    public func updateSwiftBotWebhookConfig() async {
        guard Settings.shared.swiftBotEnabled else {
            await eventOutboxService.stop()
            return
        }
        await eventOutboxService.updateConfig(
            webhookURL: URL(string: Settings.shared.swiftBotWebhookURL),
            hmacSecret: Settings.shared.swiftBotHmacSecret
        )
        if Settings.shared.swiftBotEnabled {
            await eventOutboxService.start()
        }
    }

    /// Dismiss the account-link ("needs linking") warning for a game across all
    /// of the requesting Discord user's miners — the same state the GUI dismiss
    /// sets, so it both stops future DMs and clears the GUI warning.
    /// Returns true when at least one owned miner was updated.
    public func handleDiscordIgnoreLinkWarning(discordUserId: String, gameName: String) async -> Bool {
        let owned = minerManager.miners.filter { $0.ownerDiscordId == discordUserId }
        guard !owned.isEmpty else { return false }

        // Prefer a real game id resolved from loaded campaigns; fall back to the
        // lowercased name (the engine suppresses by either id or lowercased name).
        let gameKey = accountLinkWarningGameKey(for: gameName)

        for miner in owned {
            await minerManager.setAccountLinkWarningIgnored(minerId: miner.id, gameId: gameKey, ignored: true)
            Settings.shared.setIgnoreAccountLinkWarnings(true, for: miner.accountId, gameId: gameKey)
        }
        return true
    }

    public func handleDiscordPauseLinkWarning(discordUserId: String, gameName: String, expiresAt: Date) async -> Bool {
        let owned = minerManager.miners.filter { $0.ownerDiscordId == discordUserId }
        guard !owned.isEmpty else { return false }

        let gameKey = accountLinkWarningGameKey(for: gameName)
        for miner in owned {
            await minerManager.setAccountLinkWarningIgnored(minerId: miner.id, gameId: gameKey, ignored: true)
            Settings.shared.setTemporaryIgnoreWarning(
                until: expiresAt,
                accountId: miner.accountId,
                gameId: gameKey,
                type: .accountLink
            )
        }
        return true
    }

    /// Turns a miner's "follow shared priorities" switch on or off. Game lists in
    /// the request are ignored: per-miner lists are retired. Older clients that
    /// send `include_global_priorities` or the retired Hybrid source still map
    /// onto the switch. Returns the resulting effective list, or nil when the
    /// Discord user doesn't own the miner.
    public func handleDiscordSetPriorities(
        discordUserId: String,
        accountId: String,
        includeGlobalPriorities: Bool? = nil,
        prioritySource: String? = nil
    ) async -> [String]? {
        guard minerManager.miners.contains(where: { $0.ownerDiscordId == discordUserId && $0.accountId == accountId }) else {
            return nil
        }
        return await handleSetPrioritiesByAccount(
            accountId: accountId,
            includeGlobalPriorities: includeGlobalPriorities,
            prioritySource: prioritySource
        )
    }

    public func handleSetPrioritiesByAccount(
        accountId: String,
        includeGlobalPriorities: Bool? = nil,
        prioritySource: String? = nil
    ) async -> [String]? {
        guard let miner = minerManager.miners.first(where: { $0.accountId == accountId }) else {
            return nil
        }
        let previousSource = Settings.shared.prioritySource(forAccountId: accountId)
        if let prioritySource,
           let source = Settings.AccountPrioritySource(rawValue: prioritySource) {
            Settings.shared.setPrioritySource(source, forAccountId: accountId)
        } else if let includeGlobalPriorities {
            Settings.shared.setIncludesGlobalPriorityGames(includeGlobalPriorities, forAccountId: accountId)
        }
        let priorities = Settings.shared.priorityGames(forAccountId: accountId)
        auditPriorityChange(
            actor: miner.username,
            old: [],
            new: [],
            oldSource: previousSource,
            newSource: Settings.shared.prioritySource(forAccountId: accountId)
        )
        minerManager.updatePriorityGames(priorities, forMinerId: miner.id)
        if miner.isRunning {
            await minerManager.forceRefreshMiner(minerId: miner.id)
        }
        return priorities
    }

    /// The native switch: follow the shared list, or mine without priorities.
    public func setFollowsSharedPriorities(_ follows: Bool, forAccountId accountId: String) async {
        _ = await handleSetPrioritiesByAccount(
            accountId: accountId,
            prioritySource: (follows ? Settings.AccountPrioritySource.global : .personal).rawValue
        )
    }

    /// Whether every link-blocked campaign for this game is already claimed, so
    /// the DM can say the rewards are waiting on the link rather than that they
    /// cannot be earned. Matches the rule the miner's Pending list applies.
    static func linkBlockedCampaignsAreClaimed(
        miner: MinerManager.ManagedMiner,
        gameName: String,
        gameId: String
    ) -> Bool {
        let blocked = miner.allCampaigns.filter { campaign in
            guard campaign.isTimeActive, campaign.status != .disabled, miner.needsAccountLink(campaign) else {
                return false
            }
            return campaign.game.id == gameId
                || campaign.game.name.localizedCaseInsensitiveCompare(gameName) == .orderedSame
        }
        // No known blocked campaign means no basis for the softer wording.
        guard !blocked.isEmpty else { return false }
        return blocked.allSatisfy(\.isFullyComplete)
    }

    func accountLinkWarningGameKey(for gameName: String) -> String {
        let target = gameName.lowercased()
        return minerManager.campaignStore.campaigns
            .first(where: { $0.game.name.lowercased() == target })?.game.id ?? target
    }

    public func handleDiscordMinerControl(discordUserId: String, action: MinerControlAction) async -> MinerControlResponse {
        guard let miner = minerManager.miners.first(where: { $0.ownerDiscordId == discordUserId }) else {
            return MinerControlResponse(
                ok: false,
                action: action.rawValue,
                state: "not_linked",
                twitchUsername: nil,
                message: "No linked Twitch account was found for this Discord user."
            )
        }

        switch action {
        case .status:
            return MinerControlResponse(
                ok: true,
                action: action.rawValue,
                state: miner.status.rawValue,
                twitchUsername: miner.username,
                message: miner.statusLabel
            )
        case .pause:
            await minerManager.stopMiner(minerId: miner.id)
            return MinerControlResponse(
                ok: true,
                action: action.rawValue,
                state: "PAUSED",
                twitchUsername: miner.username,
                message: "Miner paused for \(miner.displayName)."
            )
        case .resume:
            do {
                let settings = Settings.shared
                try await minerManager.startMiner(
                    minerId: miner.id,
                    priorityGames: priorityGames(for: miner),
                    excludedGames: settings.excludedGames(forAccountId: miner.accountId),
                    strategy: settings.miningStrategy,
                    enableBadgesEmotes: settings.enableBadgesEmotes,
                    showClaimNotifications: settings.showClaimNotifications && settings.allowsOperatorNotifications(),
                    avoidDuplicateStreams: settings.avoidDuplicateStreams,
                    antiStallRecoveryEnabled: settings.antiStallRecoveryEnabled,
                    prioritiseFollowedStreamers: settings.prioritiseFollowedStreamers,
                    failoverStreamers: settings.gameFailoverStreamers
                )
                return MinerControlResponse(
                    ok: true,
                    action: action.rawValue,
                    state: "RESUMING",
                    twitchUsername: miner.username,
                    message: "Miner resume requested for \(miner.displayName)."
                )
            } catch {
                return MinerControlResponse(
                    ok: false,
                    action: action.rawValue,
                    state: "ERROR",
                    twitchUsername: miner.username,
                    message: error.localizedDescription
                )
            }
        case .refresh:
            await minerManager.forceRefreshMiner(minerId: miner.id)
            return MinerControlResponse(
                ok: true,
                action: action.rawValue,
                state: miner.status.rawValue,
                twitchUsername: miner.username,
                message: "Miner refresh requested for \(miner.displayName)."
            )
        }
    }

    public func handleAccountMinerControl(accountId: String, action: MinerControlAction) async -> MinerControlResponse {
        guard let miner = minerManager.miners.first(where: { $0.accountId == accountId }) else {
            return MinerControlResponse(
                ok: false,
                action: action.rawValue,
                state: "not_found",
                twitchUsername: nil,
                message: "No miner was found for this Twitch account."
            )
        }

        switch action {
        case .status:
            return MinerControlResponse(
                ok: true,
                action: action.rawValue,
                state: miner.status.rawValue,
                twitchUsername: miner.username,
                message: miner.statusLabel
            )
        case .pause:
            await minerManager.stopMiner(minerId: miner.id)
            return MinerControlResponse(
                ok: true,
                action: action.rawValue,
                state: "PAUSED",
                twitchUsername: miner.username,
                message: "Miner paused for \(miner.displayName)."
            )
        case .resume:
            do {
                let settings = Settings.shared
                try await minerManager.startMiner(
                    minerId: miner.id,
                    priorityGames: priorityGames(for: miner),
                    excludedGames: settings.excludedGames(forAccountId: miner.accountId),
                    strategy: settings.miningStrategy,
                    enableBadgesEmotes: settings.enableBadgesEmotes,
                    showClaimNotifications: settings.showClaimNotifications && settings.allowsOperatorNotifications(),
                    avoidDuplicateStreams: settings.avoidDuplicateStreams,
                    antiStallRecoveryEnabled: settings.antiStallRecoveryEnabled,
                    prioritiseFollowedStreamers: settings.prioritiseFollowedStreamers,
                    failoverStreamers: settings.gameFailoverStreamers
                )
                return MinerControlResponse(
                    ok: true,
                    action: action.rawValue,
                    state: "RESUMING",
                    twitchUsername: miner.username,
                    message: "Miner resume requested for \(miner.displayName)."
                )
            } catch {
                return MinerControlResponse(
                    ok: false,
                    action: action.rawValue,
                    state: "ERROR",
                    twitchUsername: miner.username,
                    message: error.localizedDescription
                )
            }
        case .refresh:
            await minerManager.forceRefreshMiner(minerId: miner.id)
            return MinerControlResponse(
                ok: true,
                action: action.rawValue,
                state: miner.status.rawValue,
                twitchUsername: miner.username,
                message: "Miner refresh requested for \(miner.displayName)."
            )
        }
    }

    public func priorityGames(for miner: MinerManager.ManagedMiner) -> [String] {
        Settings.shared.priorityGames(forAccountId: miner.accountId)
    }

    /// A detection DM links directly to the account's campaign page. Apply the
    /// same visibility rules as the page, while still requiring a priority match.
    static func shouldSendCampaignDetectionDM(
        for campaign: Campaign,
        priorityGames: [String],
        includesBadgeAndEmoteCampaigns: Bool
    ) -> Bool {
        guard priorityGames.contains(where: { !PriorityGameMatcher.normalized($0).isEmpty }) else { return false }
        return !webCampaignSummaries(
            from: [campaign], priorityGames: priorityGames,
            includesBadgeAndEmoteCampaigns: includesBadgeAndEmoteCampaigns
        ).isEmpty
    }

    // The dashboard resolves DM links against this account's projection. Limit
    // previews in the view so links to later campaigns can still be resolved.
    static func webCampaignSummaries(
        from campaigns: [Campaign],
        priorityGames: [String],
        includesBadgeAndEmoteCampaigns: Bool
    ) -> [WebCampaignSummary] {
        let now = Date()
        let matcher = PriorityGameMatcher(priorityGames.filter { !PriorityGameMatcher.normalized($0).isEmpty })
        return campaigns.filter { campaign in
            campaign.endDate > now && campaign.status != .disabled &&
                campaign.isAccountConnected && campaign.forDisplay.drops.contains { !$0.isClaimed } &&
                (matcher.rules.isEmpty || matcher.matches(gameId: campaign.game.id, gameName: campaign.game.name))
        }.sorted { lhs, rhs in
            if lhs.isTimeActive != rhs.isTimeActive { return lhs.isTimeActive }
            return lhs.endDate < rhs.endDate
        }.compactMap {
            webCampaignSummary(from: $0, includesBadgeAndEmoteCampaigns: includesBadgeAndEmoteCampaigns)
        }
    }

    static func webCampaignSummary(
        from campaign: Campaign,
        includesBadgeAndEmoteCampaigns: Bool
    ) -> WebCampaignSummary? {
        let display = campaign.forDisplay
        let subscriptionRequiredDrops = display.subscriptionRequiredDrops
        // Match the engine's campaign-wide preference. Keep paid rewards visible
        // in Subscription required even when this miner skips the watch rewards.
        let skipped = !includesBadgeAndEmoteCampaigns && campaign.hasOnlyBadgesOrEmotes
        guard !skipped || !subscriptionRequiredDrops.isEmpty else { return nil }
        let earnable = !skipped && campaign.canAttemptMining
            ? campaign.earnableDrops.filter { $0.requiredMinutes > 0 }
            : []
        return WebCampaignSummary(
            campaignId: campaign.id,
            campaignName: campaign.name,
            game: campaign.game.name,
            status: campaign.isTimeActive ? "available" : "upcoming",
            startsAt: campaign.startDate,
            endsAt: campaign.endDate,
            dropCount: display.drops.count,
            claimedDrops: display.drops.filter(\.isClaimed).count,
            subscriptionRequiredDropCount: subscriptionRequiredDrops.count,
            requiresSubscription: !subscriptionRequiredDrops.isEmpty && earnable.isEmpty,
            earnableDropIDs: earnable.map(\.id),
            boxArtURL: campaign.game.boxArtURL?.absoluteString,
            rewards: display.drops.map { drop in
                WebCampaignReward(
                    id: drop.id,
                    name: drop.name.isEmpty ? (drop.reward?.name ?? "") : drop.name,
                    imageURL: WebCampaignReward.artworkURL(drop.imageURL)
                        ?? WebCampaignReward.artworkURL(drop.reward?.imageURL),
                    isClaimed: drop.isClaimed,
                    isClaimable: drop.isClaimable,
                    requiresSubscription: drop.isSubscriptionRequired
                )
            }
        )
    }

    static func normalizedGameKey(_ value: String) -> String {
        PriorityGameMatcher.normalized(value)
    }

    /// Idempotent; `stopBackgroundWork()` cancels it. Holds the model only while a check runs.
    func startSwiftBotStateSync() {
        guard swiftBotStateSyncTask == nil else { return }
        swiftBotStateSyncTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 30_000_000_000) // 30 seconds
                guard !Task.isCancelled, let self else { return }
                guard Settings.shared.swiftBotEnabled else { continue }
                await self.checkSwiftBotConnection()
            }
        }
    }

    /// Start the process-wide resource diagnostic for the lifetime of the app.
    func startResourceUsageMonitoring() {
        resourceUsageMonitor.start()
    }
}

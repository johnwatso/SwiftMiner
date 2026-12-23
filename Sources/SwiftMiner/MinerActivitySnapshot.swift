import SwiftUI
import SwiftMinerCore
import AppKit

struct MinerActivitySnapshot {
    let now: MinerActivityItem
    let hostRecovery: HostSessionRenewalStatus.State?
    let upNext: MinerActivityItem?
    /// Campaign IDs in the miner's resolved scheduling order. This is the
    /// authoritative order for both the sequence summary and Campaign Queue.
    let orderedCampaignIds: [String]
    let blockedPriority: [MinerActivityItem]
    let statusText: String
    let statusColor: Color
    let statusSymbol: String
    /// The selected waiting campaign is restricted to approved channels. This is
    /// informational, not an error or a claim that an esports event is involved.
    let showsLimitedChannelsBadge: Bool

    /// True only when the snapshot represents an actual watch session. A
    /// campaign ID can also be attached to waiting or blocked status items, so
    /// it is not sufficient evidence that the miner is currently watching.
    var isActivelyWatching: Bool {
        now.id.hasPrefix("now-") || now.id.hasPrefix("override-")
    }

    var currentSectionTitle: String {
        if now.id.hasPrefix("now-") {
            return "Currently mining"
        }
        if now.id.hasPrefix("override-") {
            return "Currently watching"
        }
        return "Current status"
    }

    var sourceListActivityLabel: String {
        if isActivelyWatching {
            return "Watching \(now.title)"
        }
        if statusText == "Up to Date", let upNext {
            return "Likely next: \(upNext.title)"
        }
        return statusText
    }

    @MainActor
    static func resolve(
        for miner: MinerManager.ManagedMiner,
        priorityGames: [String],
        excludedGames: [String],
        strategy: MiningStrategy,
        includesBadgeAndEmoteCampaigns: Bool,
        ignoredAccountLinkGameIds: [String] = []
    ) -> MinerActivitySnapshot {
        let currentCampaign = currentCampaign(for: miner) ?? waitingCampaign(for: miner)

        let activePriorityGames = miner.priorityGames.isEmpty ? priorityGames : miner.priorityGames
        let recovery = MinerAttention.hostRecovery(for: miner)
        let now = recovery.map { state in
            waitingItem(
                id: "session-recovery-\(miner.id)",
                title: state.recoveryTitle,
                subtitle: state.isRenewing ? "Checking your saved sign-in." : "SwiftMiner will retry automatically.",
                symbol: state.recoverySymbol,
                accent: .blue
            )
        } ?? currentActivityItem(
            for: miner,
            campaign: currentCampaign,
            priorityGames: activePriorityGames,
            excludedGames: excludedGames,
            strategy: strategy,
            includesBadgeAndEmoteCampaigns: includesBadgeAndEmoteCampaigns
        )

        let orderedCandidates = orderedCampaignCandidates(
            for: miner,
            excludingCampaignId: currentCampaign?.id ?? miner.currentCampaignId,
            priorityGames: activePriorityGames,
            excludedGames: excludedGames,
            strategy: strategy,
            includesBadgeAndEmoteCampaigns: includesBadgeAndEmoteCampaigns
        )
        let next = likelyNextItem(
            from: orderedCandidates,
            miner: miner,
            priorityGames: activePriorityGames,
            strategy: strategy
        )

        // The candidate list is filtered against the miner's watch target, but the
        // current item can name a different campaign — the priority resolver's blocked
        // campaign, for one — so that ID can still be among the candidates. Dedupe here
        // or the Campaign Queue renders it twice under the same ForEach identity.
        var seenCampaignIds: Set<String> = []
        var orderedCampaignIds: [String] = []
        for campaignId in [now.campaignId].compactMap({ $0 }) + orderedCandidates.map(\.id)
        where seenCampaignIds.insert(campaignId).inserted {
            orderedCampaignIds.append(campaignId)
        }

        let blocked = blockedPriorityItems(
            for: miner,
            // A stale current ID for an unlinked campaign must not suppress its
            // separate Pending reminder; it is no longer current scheduling work.
            excludingCampaignId: currentCampaign?.isAccountConnected == true
                ? (currentCampaign?.id ?? miner.currentCampaignId)
                : nil,
            priorityGames: activePriorityGames,
            excludedGames: excludedGames,
            strategy: strategy,
            includesBadgeAndEmoteCampaigns: includesBadgeAndEmoteCampaigns,
            ignoredAccountLinkGameIds: ignoredAccountLinkGameIds
        )

        return MinerActivitySnapshot(
            now: now,
            hostRecovery: recovery,
            upNext: next,
            orderedCampaignIds: orderedCampaignIds,
            blockedPriority: blocked,
            statusText: recovery == nil ? statusText(for: miner, now: now) : now.title,
            statusColor: recovery == nil ? statusColor(for: miner, now: now) : now.accent,
            statusSymbol: recovery == nil ? statusSymbol(for: miner, now: now) : now.symbol,
            showsLimitedChannelsBadge: miner.status == .waitingForStream
                && (now.id.hasPrefix("stream-") || now.id.hasPrefix("blocked-stream-"))
                && currentCampaign?.hasChannelRestrictions == true
        )
    }

    @MainActor
    private static func currentCampaign(for miner: MinerManager.ManagedMiner) -> Campaign? {
        if let campaignId = miner.currentCampaignId,
           let campaign = miner.allCampaigns.first(where: { $0.id == campaignId }) {
            return campaign
        }

        guard let campaignName = miner.currentCampaign else {
            return nil
        }

        return miner.allCampaigns.first { campaign in
            campaign.name == campaignName
        }
    }

    /// A waiting miner clears its watch target before its next channel probe, so recover the
    /// campaign from that probe to explain the wait on this miner's own status card.
    @MainActor
    private static func waitingCampaign(for miner: MinerManager.ManagedMiner) -> Campaign? {
        guard miner.status == .waitingForStream,
              let campaignID = miner.gameChannelAvailability.values
                .filter({ !$0.hasEligibleChannel && $0.campaignId != nil })
                .max(by: { $0.checkedAt < $1.checkedAt })?
                .campaignId
        else {
            return nil
        }

        return miner.allCampaigns.first { $0.id == campaignID }
    }

    @MainActor
    private static func currentActivityItem(
        for miner: MinerManager.ManagedMiner,
        campaign: Campaign?,
        priorityGames: [String],
        excludedGames: [String],
        strategy: MiningStrategy,
        includesBadgeAndEmoteCampaigns: Bool
    ) -> MinerActivityItem {
        if miner.workerState.isRecovering {
            return waitingItem(
                id: "recovering-\(miner.id)",
                title: "Recovering...",
                subtitle: "Restarting this miner and rebuilding its Twitch worker pipeline.",
                symbol: "wrench.and.screwdriver.fill",
                accent: .orange
            )
        }

        if miner.isStalled {
            return waitingItem(
                id: "stalled-\(miner.id)",
                title: "Miner Unresponsive",
                subtitle: "This miner stopped receiving Twitch activity while other miners are still active.",
                symbol: "bolt.horizontal.circle.fill",
                accent: .red
            )
        }

        if miner.showsNoRecentActivityAttention {
            return waitingItem(
                id: "quiet-\(miner.id)",
                title: "No Recent Activity",
                subtitle: "Worker is running, but it has not reported recent liveness yet.",
                symbol: "clock.badge.exclamationmark",
                accent: .yellow
            )
        }

        if !miner.isRunning {
            if miner.status == .authenticating {
                return waitingItem(
                    id: "starting-\(miner.id)",
                    title: "Starting...",
                    subtitle: "Preparing this miner and connecting to Twitch.",
                    symbol: "arrow.triangle.2.circlepath",
                    accent: .orange
                )
            }
            return waitingItem(
                id: "stopped-\(miner.id)",
                title: "Stopped",
                subtitle: "Start this miner to check for and earn drops.",
                symbol: "stop.circle.fill",
                accent: .secondary
            )
        }

        // Stream override pins this miner to one streamer until they go offline.
        if let overrideLogin = miner.streamOverrideLogin, miner.isRunning {
            if let campaign, hasUnclaimedDrop(in: campaign) {
                let progress = activeDropProgress(for: campaign, miner: miner)
                let detail = progress.map { item in
                    watchedTimeDetail(for: item)
                } ?? "Watching this streamer for drops"

                return MinerActivityItem(
                    id: "override-\(miner.id)",
                    title: campaign.game.name,
                    subtitle: progress.map { progress in
                        progress.campaignName == campaign.name
                            ? "Stream override · @\(overrideLogin)"
                            : "\(progress.campaignName) · Stream override · @\(overrideLogin)"
                    } ?? "Stream override · @\(overrideLogin)",
                    detail: detail,
                    symbol: "person.fill.viewfinder",
                    accent: .indigo,
                    progressFraction: progress?.fraction,
                    campaignId: campaign.id,
                    artworkURL: progress?.artworkURL ?? campaign.game.boxArtURL
                )
            }

            return MinerActivityItem(
                id: "override-\(miner.id)",
                title: "@\(overrideLogin)",
                subtitle: "Stream override active",
                detail: "Watching until the stream goes offline.",
                symbol: "person.fill.viewfinder",
                accent: .indigo
            )
        }

        if miner.status == .watching, let campaign, hasUnclaimedDrop(in: campaign) {
            let progress = activeDropProgress(for: campaign, miner: miner)
            let detail = progress.map { item in
                watchedTimeDetail(for: item)
            } ?? "Tracking eligible stream progress"

            return MinerActivityItem(
                id: "now-\(campaign.id)",
                title: campaign.game.name,
                // A stream can grant more than one campaign for the same game. When Twitch
                // is crediting one of those parallel rewards, name that campaign rather than
                // leaving the card apparently frozen on the scheduler's primary campaign.
                subtitle: progress?.campaignName ?? campaign.name,
                detail: detail,
                symbol: "bolt.fill",
                accent: .green,
                progressFraction: progress?.fraction,
                campaignId: campaign.id,
                artworkURL: progress?.artworkURL ?? campaign.game.boxArtURL
            )
        }

        if miner.status == .claiming, let campaign {
            return MinerActivityItem(
                id: "claiming-\(campaign.id)",
                title: campaign.game.name,
                subtitle: campaign.name,
                detail: "Claiming completed reward",
                symbol: "gift.fill",
                accent: .purple,
                campaignId: campaign.id,
                artworkURL: activeDropProgress(for: campaign, miner: miner)?.artworkURL
                    ?? campaign.game.boxArtURL
            )
        }

        if miner.needsAuth {
            return MinerActivityItem(
                id: "needs-auth-\(miner.id)",
                title: "Blocked — Authentication expired",
                subtitle: "Reconnect account to resume mining.",
                detail: nil,
                symbol: "person.crop.circle.badge.exclamationmark",
                accent: .orange,
                requiresAccountLink: true
            )
        }

        // Refresh status takes precedence over cached campaign state. Otherwise a previous
        // no-drops snapshot can briefly present as "Up to Date" while launch hydration is
        // still determining the current answer.
        if miner.status == .fetchingCampaigns {
            return waitingItem(
                id: "fetch-\(miner.id)",
                title: "Updating…",
                subtitle: "Checking campaigns and drop progress.",
                symbol: "arrow.clockwise",
                accent: .blue
            )
        }

        if let resolved = miner.resolvedPrimaryState?.resolved {
            switch resolved.state {
            case .blocked:
                if resolved.reason == .notLinked {
                    return unlinkedPriorityItem(id: "unlinked-\(miner.id)-\(resolved.gameId)")
                }
                return blockedCurrentItem(for: miner, resolved: resolved, campaign: campaign)
            case .idle:
                if resolved.reason == .noDropsAvailable {
                    // The resolver only inspects prioritised games. If the engine
                    // is actively waiting for a stream on a non-prioritised but
                    // linked game, prefer that live status over the stale
                    // "no drops available" summary derived from priorities.
                    if miner.status != .waitingForStream {
                        return MinerActivityItem(
                            id: "waiting-drops-\(miner.id)-\(resolved.gameId)",
                            title: "Up to Date",
                            subtitle: "No active drops are available for this account.",
                            detail: nil,
                            symbol: "calendar.badge.checkmark",
                            accent: .green
                        )
                    }
                }
            case .watching:
                break
            }
        }

        switch miner.status {
        case .authenticating:
            return waitingItem(
                id: "auth-\(miner.id)",
                title: "Reconnecting",
                subtitle: "Reconnecting account...",
                symbol: "arrow.triangle.2.circlepath",
                accent: .orange
            )
        case .fetchingCampaigns:
            return waitingItem(
                id: "fetch-\(miner.id)",
                title: "Updating…",
                subtitle: "Checking campaigns and drop progress.",
                symbol: "arrow.clockwise",
                accent: .blue
            )
        case .waitingForStream:
            if let campaign {
                // Game over campaign, exactly as the watching and claiming items above set
                // them. A waiting miner is working the same campaign it will watch the moment
                // a channel goes live, so the card names it the same way; the state is carried
                // by the antenna symbol, the cyan accent, the absent progress bar and the
                // detail below. Leading with the state instead left the game to a one-line
                // detail that a compact card truncates, so the card could not say what it was
                // waiting for.
                return MinerActivityItem(
                    id: "stream-\(miner.id)-\(campaign.id)",
                    title: campaign.game.name,
                    subtitle: campaign.name,
                    detail: "Waiting for an eligible live stream.",
                    symbol: WaitingForStreamIcon.symbolName,
                    accent: .cyan,
                    campaignId: campaign.id,
                    artworkURL: campaign.game.boxArtURL
                )
            }

            return waitingItem(
                id: "stream-\(miner.id)",
                title: "Looking for Streams",
                subtitle: "Waiting for an eligible live stream.",
                symbol: WaitingForStreamIcon.symbolName,
                accent: .cyan
            )
        case .blockedAccountNotLinked:
            return unlinkedPriorityItem(id: "unlinked-\(miner.id)")
        case .idleNoEligibleCampaigns:
            return waitingItem(
                id: "idle-\(miner.id)",
                title: "Up to Date",
                subtitle: hasEarnedEveryPriorityCampaign(
                    miner.allCampaigns,
                    priorityGames: priorityGames,
                    includesBadgeAndEmoteCampaigns: includesBadgeAndEmoteCampaigns
                )
                    ? "Everything available for your priority games is already earned."
                    : "Nothing is available to mine for this account.",
                symbol: "calendar.badge.checkmark",
                accent: .green
            )
        case .error:
            return waitingItem(
                id: "error-\(miner.id)",
                title: "Blocked — Needs attention",
                subtitle: "Check Events for the latest issue.",
                symbol: "exclamationmark.triangle.fill",
                accent: .red
            )
        case .paused:
            return waitingItem(
                id: "paused-\(miner.id)",
                title: "Paused",
                subtitle: "Mining is paused for this account.",
                symbol: "pause.fill",
                accent: .secondary
            )
        case .idle, .watching, .claiming:
            return waitingItem(
                id: "idle-\(miner.id)",
                title: "Up to Date",
                subtitle: "Nothing is available to mine for this account.",
                symbol: "calendar.badge.checkmark",
                accent: .green
            )
        }
    }

    private static func waitingItem(
        id: String,
        title: String,
        subtitle: String,
        symbol: String,
        accent: Color
    ) -> MinerActivityItem {
        MinerActivityItem(
            id: id,
            title: title,
            subtitle: subtitle,
            detail: nil,
            symbol: symbol,
            accent: accent
        )
    }

    /// Whether this account has earned every reward it could earn by watching from the live
    /// campaigns for its priority games. An idle miner in that state is finished, not stuck,
    /// and saying so spares a look through the Activity Log. Subscription-only rewards cannot
    /// be earned by watching, so they neither count against it nor make a campaign count, and
    /// badge-only campaigns are skipped when the account is set not to mine them.
    static func hasEarnedEveryPriorityCampaign(
        _ campaigns: [Campaign],
        priorityGames: [String],
        includesBadgeAndEmoteCampaigns: Bool = true
    ) -> Bool {
        let priorityMatcher = PriorityGameMatcher(priorityGames)
        let watchable = campaigns.filter { campaign in
            campaign.isTimeActive
                && priorityMatcher.matches(gameId: campaign.game.id, gameName: campaign.gameName)
                && campaign.drops.contains { !$0.isSubscriptionRequired }
                && (includesBadgeAndEmoteCampaigns || !campaign.hasOnlyBadgesOrEmotes)
        }
        return !watchable.isEmpty && watchable.allSatisfy { campaign in
            campaign.drops.filter { !$0.isSubscriptionRequired }.allSatisfy(\.isClaimed)
        }
    }

    private static func upToDateItem(id: String, subtitle: String) -> MinerActivityItem {
        MinerActivityItem(
            id: id,
            title: "Up to Date",
            subtitle: subtitle,
            detail: nil,
            symbol: "calendar.badge.checkmark",
            accent: .green
        )
    }

    private static func unlinkedPriorityItem(id: String) -> MinerActivityItem {
        MinerActivityItem(
            id: id,
            title: "Priority game ready",
            subtitle: "SwiftMiner can still mine it while account linking is pending.",
            detail: "Link the game account on Twitch to receive its rewards.",
            symbol: "personalhotspot",
            accent: .orange,
            requiresAccountLink: true
        )
    }

    private static func blockedCurrentItem(
        for miner: MinerManager.ManagedMiner,
        resolved: MinerGameState,
        campaign: Campaign?
    ) -> MinerActivityItem {
        switch resolved.reason {
        case .notLinked:
            return unlinkedPriorityItem(id: "unlinked-\(miner.id)-\(resolved.gameId)")
        case .noLiveStreams:
            // Named the same way as the watching item, for the same reason as the waiting item
            // in `currentActivityItem`: the game belongs in the title the card actually shows,
            // not in a detail line a compact card truncates.
            return MinerActivityItem(
                id: "blocked-stream-\(miner.id)-\(resolved.gameId)",
                title: campaign?.game.name ?? resolved.gameName,
                subtitle: campaign?.name,
                detail: "Waiting for an eligible live stream.",
                symbol: WaitingForStreamIcon.symbolName,
                accent: .cyan,
                // While waiting, the resolver reports every priority game as blocked, so its
                // campaign can differ from the one this item names. Artwork and progress are
                // looked up from this ID and must describe the same campaign as the title.
                campaignId: campaign?.id ?? resolved.campaignId,
                artworkURL: campaign?.game.boxArtURL
            )
        default:
            return MinerActivityItem(
                id: "blocked-empty-\(miner.id)-\(resolved.gameId)",
                title: "Up to Date",
                subtitle: "No eligible campaign is available for \(resolved.gameName).",
                detail: nil,
                symbol: "checkmark.circle.fill",
                accent: .green,
                campaignId: resolved.campaignId
            )
        }
    }

    private static func hasUnclaimedDrop(in campaign: Campaign) -> Bool {
        campaign.drops.contains { !$0.isClaimed }
    }

    /// The drop a miner is currently working towards, with the artwork that
    /// represents it — the reward image where Twitch published one, the game's
    /// box art otherwise.
    struct ActiveDropProgress {
        let dropName: String
        /// The campaign that owns `dropName`. It can differ from the scheduler's selected
        /// campaign when one stream grants concurrent campaigns for the same game.
        let campaignName: String
        let fraction: Double
        let currentMinutes: Int
        let requiredMinutes: Int
        let artworkURL: URL?
    }

    @MainActor
    private static func activeDropProgress(
        for campaign: Campaign,
        miner: MinerManager.ManagedMiner
    ) -> ActiveDropProgress? {
        // Existing minutes on another team do not establish credit on this stream.
        if let drop = campaign.earnableDrops.first(where: {
            progressFraction(for: $0, miner: miner) > 0
        }) {
            return makeActiveDropProgress(for: drop, in: campaign, miner: miner)
        }
        // Preserve concurrent game-wide rewards when the selected drop has yet to start.
        let parallelProgress = miner.allCampaigns
            .filter { candidate in
                candidate.id != campaign.id
                    && candidate.isTimeActive
                    && !candidate.hasChannelRestrictions
                    && sameGame(candidate.game, campaign.game)
            }
            .flatMap { candidate in
                candidate.drops.compactMap { drop -> (Campaign, Drop)? in
                    guard isInProgress(drop) else { return nil }
                    return (candidate, drop)
                }
            }
            .sorted { lhs, rhs in
                let lhsFraction = progressFraction(for: lhs.1, miner: miner)
                let rhsFraction = progressFraction(for: rhs.1, miner: miner)
                if lhsFraction != rhsFraction { return lhsFraction > rhsFraction }
                return lhs.1.progress?.currentMinutes ?? 0 > rhs.1.progress?.currentMinutes ?? 0
            }
            .first

        if let parallelProgress {
            return makeActiveDropProgress(
                for: parallelProgress.1,
                in: parallelProgress.0,
                miner: miner
            )
        }

        guard let drop = campaign.dropInProgress else {
            return nil
        }

        return makeActiveDropProgress(for: drop, in: campaign, miner: miner)
    }

    @MainActor
    private static func makeActiveDropProgress(
        for drop: Drop,
        in campaign: Campaign,
        miner: MinerManager.ManagedMiner
    ) -> ActiveDropProgress {
        let dropState = miner.stateStore?.dropStates.first { $0.dropId == drop.id }
        let currentMinutes = max(dropState?.progressMinutes ?? 0, drop.progress?.currentMinutes ?? 0)
        let requiredMinutes = max(dropState?.requiredMinutes ?? 0, drop.progress?.requiredMinutes ?? drop.requiredMinutes)
        let dropName = drop.progress?.dropName.isEmpty == false ? drop.progress?.dropName ?? drop.name : drop.name
        let artworkURL = drop.imageURL ?? campaign.game.boxArtURL

        guard requiredMinutes > 0 else {
            return ActiveDropProgress(
                dropName: dropName,
                campaignName: campaign.name,
                fraction: 0,
                currentMinutes: 0,
                requiredMinutes: 0,
                artworkURL: artworkURL
            )
        }

        let fraction = min(1.0, max(0.0, Double(currentMinutes) / Double(requiredMinutes)))
        return ActiveDropProgress(
            dropName: dropName,
            campaignName: campaign.name,
            fraction: fraction,
            currentMinutes: currentMinutes,
            requiredMinutes: requiredMinutes,
            artworkURL: artworkURL
        )
    }

    @MainActor
    private static func isInProgress(_ drop: Drop) -> Bool {
        guard !drop.isClaimed, !drop.isSubscriptionRequired else { return false }
        let progress = drop.progress?.currentMinutes ?? 0
        let required = max(drop.progress?.requiredMinutes ?? 0, drop.requiredMinutes)
        return progress > 0 && required > progress
    }

    @MainActor
    private static func progressFraction(for drop: Drop, miner: MinerManager.ManagedMiner) -> Double {
        let state = miner.stateStore?.dropStates.first { $0.dropId == drop.id }
        let current = max(state?.progressMinutes ?? 0, drop.progress?.currentMinutes ?? 0)
        let required = max(state?.requiredMinutes ?? 0, drop.progress?.requiredMinutes ?? drop.requiredMinutes)
        guard required > 0 else { return 0 }
        return Double(current) / Double(required)
    }

    private static func sameGame(_ lhs: Game, _ rhs: Game) -> Bool {
        lhs.id == rhs.id || normalizedGameKey(lhs.name) == normalizedGameKey(rhs.name)
    }

    /// Uses Twitch's cumulative per-drop total, reconciled with the miner's persisted ledger.
    /// This is intentionally not tied to the current channel or watch session.
    private static func watchedTimeDetail(for progress: ActiveDropProgress) -> String {
        guard progress.requiredMinutes > 0 else {
            return "\(progress.dropName) · watching eligible stream"
        }
        let watchedMinutes = min(progress.requiredMinutes, max(0, progress.currentMinutes))
        return "\(progress.dropName) · \(watchedMinutes) / \(progress.requiredMinutes) min watched"
    }

    private static func orderedCampaignCandidates(
        for miner: MinerManager.ManagedMiner,
        excludingCampaignId activeCampaignId: String?,
        priorityGames: [String],
        excludedGames: [String],
        strategy: MiningStrategy,
        includesBadgeAndEmoteCampaigns: Bool
    ) -> [Campaign] {
        let priorityKeys = priorityGames.map(normalizedGameKey).filter { !$0.isEmpty }
        let priorityMatcher = PriorityGameMatcher(priorityGames)
        let excludedSet = Set(excludedGames.map(normalizedGameKey).filter { !$0.isEmpty })

        let candidates = miner.allCampaigns.filter { campaign in
            guard campaign.id != activeCampaignId else { return false }
            guard !isSpecialEventsCampaign(campaign) else { return false }
            guard !campaign.drops.isEmpty else { return false }
            guard campaign.isTimeActive, campaign.status != .disabled else { return false }
            guard !campaign.drops.allSatisfy(\.isClaimed) else { return false }

            let gameName = normalizedGameKey(campaign.game.name)
            let gameId = normalizedGameKey(campaign.game.id)
            let isPriority = priorityMatcher.matches(gameId: campaign.game.id, gameName: campaign.game.name)
            // Match the engine: an unlinked campaign is still schedulable when this miner
            // explicitly prioritises its game. The resulting item carries the link warning
            // rather than disappearing from "Up Next".
            guard campaign.isAccountConnected || isPriority else { return false }
            guard !excludedSet.contains(gameName), !excludedSet.contains(gameId) else { return false }
            guard strategy != .onlyPriority || isPriority else { return false }
            return true
        }

        let eligible = candidates.filter { campaign in
            // Keep this in lockstep with `MinerEngine.candidateCampaigns`: a
            // claimable-but-not-yet-claimed reward has no watch progress left,
            // so it is not actually "Up next" for mining.
            guard campaign.canAttemptMining, !campaign.earnableDrops.isEmpty else {
                return false
            }
            if !includesBadgeAndEmoteCampaigns && campaign.hasOnlyBadgesOrEmotes {
                return false
            }
            return true
        }

        return sortedCandidates(eligible, priorityKeys: priorityKeys, strategy: strategy)
    }

    private static func likelyNextItem(
        from orderedCandidates: [Campaign],
        miner: MinerManager.ManagedMiner,
        priorityGames: [String],
        strategy: MiningStrategy
    ) -> MinerActivityItem? {
        guard let campaign = orderedCandidates.first else {
            return nil
        }
        let priorityKeys = priorityGames.map(normalizedGameKey).filter { !$0.isEmpty }

        return MinerActivityItem(
            id: "next-\(campaign.id)",
            title: campaign.game.name,
            subtitle: campaign.name,
            detail: likelyNextDetail(
                for: campaign,
                among: orderedCandidates,
                priorityKeys: priorityKeys,
                strategy: strategy
            ),
            symbol: "arrow.forward.circle",
            accent: .secondary,
            campaignId: campaign.id,
            requiresAccountLink: miner.needsAccountLink(campaign)
        )
    }

    private static func likelyNextDetail(
        for campaign: Campaign,
        among candidates: [Campaign],
        priorityKeys: [String],
        strategy: MiningStrategy
    ) -> String {
        let selectedPriority = priorityIndex(for: campaign, priorityKeys: priorityKeys)

        switch strategy {
        case .mineAll:
            if selectedPriority == Int.max,
               let prioritised = sortedCandidates(
                   candidates.filter { priorityIndex(for: $0, priorityKeys: priorityKeys) != Int.max },
                   priorityKeys: priorityKeys,
                   strategy: .mineAll
               ).first {
                return "Ends before prioritised \(prioritised.game.name) · Smart strategy"
            }
            return "Earliest-ending eligible campaign · Smart strategy"
        case .prioritiseSelected, .onlyPriority:
            if selectedPriority != Int.max {
                return "Prioritised game #\(selectedPriority + 1)"
            }
            return "Next eligible campaign after prioritised games"
        }
    }

    private static func blockedPriorityItems(
        for miner: MinerManager.ManagedMiner,
        excludingCampaignId activeCampaignId: String?,
        priorityGames: [String],
        excludedGames: [String],
        strategy: MiningStrategy,
        includesBadgeAndEmoteCampaigns: Bool,
        ignoredAccountLinkGameIds: [String]
    ) -> [MinerActivityItem] {
        let priorityKeys = priorityGames.map(normalizedGameKey).filter { !$0.isEmpty }
        let priorityMatcher = PriorityGameMatcher(priorityGames)
        let excludedSet = Set(excludedGames.map(normalizedGameKey).filter { !$0.isEmpty })

        let activePriorityUnlinked = miner.allCampaigns.filter { campaign in
            guard campaign.id != activeCampaignId else { return false }
            guard !isSpecialEventsCampaign(campaign) else { return false }
            guard !campaign.drops.isEmpty else { return false }
            guard campaign.isTimeActive, campaign.status != .disabled else { return false }
            guard !campaign.drops.allSatisfy(\.isClaimed) else { return false }

            let gameName = normalizedGameKey(campaign.game.name)
            let gameId = normalizedGameKey(campaign.game.id)

            // 1. Must NOT be excluded
            guard !excludedSet.contains(gameName), !excludedSet.contains(gameId) else { return false }

            // 2. Must be prioritized
            guard priorityMatcher.matches(gameId: campaign.game.id, gameName: campaign.game.name) else { return false }

            // 3. Must be UNLINKED
            guard miner.needsAccountLink(campaign) else { return false }
            guard !isAccountLinkWarningIgnored(
                gameId: campaign.game.id,
                gameName: campaign.game.name,
                ignoredAccountLinkGameIds: ignoredAccountLinkGameIds
            ) else { return false }

            // 4. Badge/Emote preference
            if !includesBadgeAndEmoteCampaigns && campaign.hasOnlyBadgesOrEmotes {
                return false
            }

            return true
        }

        let sorted = sortedCandidates(activePriorityUnlinked, priorityKeys: priorityKeys, strategy: strategy)

        return sorted.map { campaign in
            MinerActivityItem(
                id: "blocked-\(campaign.id)",
                title: campaign.game.name,
                subtitle: campaign.name,
                detail: "Account not linked",
                symbol: SystemSymbolCompatibility.resolvedName(for: "personalhotspot.slash"),
                accent: .orange,
                campaignId: campaign.id,
                requiresAccountLink: true
            )
        }
    }

    private static func sortedCandidates(
        _ campaigns: [Campaign],
        priorityKeys: [String],
        strategy: MiningStrategy
    ) -> [Campaign] {
        campaigns.enumerated().sorted { lhs, rhs in
            let left = lhs.element
            let right = rhs.element
            let leftPriority = priorityIndex(for: left, priorityKeys: priorityKeys)
            let rightPriority = priorityIndex(for: right, priorityKeys: priorityKeys)
            let leftIsPriority = leftPriority != Int.max
            let rightIsPriority = rightPriority != Int.max

            switch strategy {
            case .mineAll:
                if left.endDate != right.endDate { return left.endDate < right.endDate }
                if leftIsPriority != rightIsPriority { return leftIsPriority }
                if leftPriority != rightPriority { return leftPriority < rightPriority }
            case .prioritiseSelected, .onlyPriority:
                if leftIsPriority != rightIsPriority { return leftIsPriority }
                if leftPriority != rightPriority { return leftPriority < rightPriority }
                if left.endDate != right.endDate { return left.endDate < right.endDate }
            }

            return lhs.offset < rhs.offset
        }
        .map(\.element)
    }

    private static func priorityIndex(for campaign: Campaign, priorityKeys: [String]) -> Int {
        PriorityGameMatcher(priorityKeys).priorityIndex(gameId: campaign.game.id, gameName: campaign.game.name)
    }

    private static func normalizedGameKey(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func isSpecialEventsCampaign(_ campaign: Campaign) -> Bool {
        let name = campaign.game.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let id = campaign.game.id.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.localizedCaseInsensitiveCompare("Just Chatting") == .orderedSame || id == "509658"
    }

    private static func isAccountLinkWarningIgnored(
        gameId: String,
        gameName: String,
        ignoredAccountLinkGameIds: [String]
    ) -> Bool {
        let ignored = Set(ignoredAccountLinkGameIds.map(normalizedGameKey).filter { !$0.isEmpty })
        return ignored.contains("all") ||
            ignored.contains(normalizedGameKey(gameId)) ||
            ignored.contains(normalizedGameKey(gameName))
    }

    @MainActor
    private static func statusText(for miner: MinerManager.ManagedMiner, now: MinerActivityItem) -> String {
        // Precedence lives in MinerPresentedState so this card and `ManagedMiner.statusLabel`
        // cannot drift apart again — they previously resolved independently and contradicted
        // each other. Only the wording is chosen here; the card keeps its own richer phrasing
        // and the few refinements below that depend on the resolved activity item.
        let state = MinerPresentedState.resolve(for: miner)

        // Item-level refinements the canonical state deliberately does not model: these describe
        // *why* there is nothing to do, which only the activity item knows.
        if !state.isOperationalFault {
            if now.id.hasPrefix("starting-") || now.id.hasPrefix("stopped-") {
                return now.title
            }
            if now.id.hasPrefix("waiting-drops-") ||
                now.id.hasPrefix("ignored-link-") ||
                now.id.hasPrefix("unlinked-") {
                return "Up to Date"
            }
        }

        switch state {
        case .recovering:
            return "Recovering..."
        case .unresponsive:
            return "Miner Unresponsive"
        case .noRecentActivity:
            return "No Recent Activity"
        case .notEarning:
            return "Watching — Not Earning"
        case .starting:
            return "Starting..."
        case .stopped:
            return "Stopped"
        case .paused:
            return "Paused"
        case .needsAttention:
            return "Blocked — Needs attention"
        case .reconnecting:
            return "Reconnecting"
        case .updating:
            return "Updating…"
        case .watchingOverride:
            return "Watching \(now.title)"
        case .watching:
            return "Watching \(now.title)"
        case .claiming:
            return "Claiming Rewards"
        case .lookingForStreams(let gameName):
            return gameName.map { "Looking for \($0) streams" } ?? "Looking for Streams"
        case .upToDate:
            return "Up to Date"
        }
    }

    @MainActor
    private static func statusSymbol(for miner: MinerManager.ManagedMiner, now: MinerActivityItem) -> String {
        if miner.workerState.isRecovering {
            return "wrench.and.screwdriver.fill"
        }
        if miner.isStalled {
            return "bolt.horizontal.circle.fill"
        }
        if miner.showsNoRecentActivityAttention {
            return SystemSymbolCompatibility.resolvedName(for: "checkmark.circle.trianglebadge.exclamationmark.fill")
        }
        if now.id.hasPrefix("starting-") || now.id.hasPrefix("stopped-") {
            return now.symbol
        }
        if now.id.hasPrefix("ignored-link-") || now.id.hasPrefix("unlinked-") {
            return "calendar.badge.checkmark"
        }
        if now.id.hasPrefix("override-") {
            return now.symbol
        }
        if now.requiresAccountLink || miner.needsAuth {
            return "exclamationmark.triangle.fill"
        }

        switch miner.status {
        case .watching:
            return "bolt.fill"
        case .claiming:
            return "gift.fill"
        case .waitingForStream:
            return WaitingForStreamIcon.symbolName
        case .fetchingCampaigns:
            return "arrow.clockwise"
        case .authenticating:
            return "arrow.triangle.2.circlepath"
        case .paused:
            return "pause.fill"
        case .error:
            return "exclamationmark.triangle.fill"
        case .idleNoEligibleCampaigns:
            return "calendar.badge.checkmark"
        case .blockedAccountNotLinked:
            return "calendar.badge.checkmark"
        case .idle:
            return "calendar.badge.checkmark"
        }
    }

    @MainActor
    private static func statusColor(for miner: MinerManager.ManagedMiner, now: MinerActivityItem) -> Color {
        if miner.workerState.isRecovering {
            return .orange
        }
        if miner.isStalled {
            return .red
        }
        if miner.showsNoRecentActivityAttention {
            return .yellow
        }
        if now.id.hasPrefix("starting-") || now.id.hasPrefix("stopped-") {
            return now.accent
        }
        if now.id.hasPrefix("ignored-link-") || now.id.hasPrefix("unlinked-") {
            return .green
        }
        if now.id.hasPrefix("override-") {
            return now.accent
        }
        switch miner.status {
        case .watching:
            return .green
        case .claiming:
            return .purple
        case .waitingForStream:
            return .cyan
        case .fetchingCampaigns:
            return .blue
        case .authenticating:
            return .orange
        case .paused:
            return .secondary
        case .error:
            return .red
        case .idleNoEligibleCampaigns:
            return .secondary
        case .blockedAccountNotLinked:
            return .green
        case .idle:
            return now.accent
        }
    }
}

struct MinerActivityItem: Identifiable {
    let id: String
    let title: String
    let subtitle: String?
    let detail: String?
    let symbol: String
    let accent: Color
    var progressFraction: Double? = nil
    var campaignId: String? = nil
    var requiresAccountLink: Bool = false
    /// Artwork for the drop this item is progressing — the reward image Twitch
    /// published for it, falling back to the game's box art. Nil where there is
    /// no drop to picture, such as a stopped or unresponsive miner.
    var artworkURL: URL? = nil

    /// `progressFraction` as a whole percent for display beside the bar.
    ///
    /// Held back from 100% until the drop is genuinely complete: 299 of 300
    /// minutes rounds to 100 and would read as finished a minute early.
    var progressPercent: Int? {
        guard let progressFraction else { return nil }
        guard progressFraction < 1 else { return 100 }
        return min(99, max(0, Int((progressFraction * 100).rounded())))
    }
}

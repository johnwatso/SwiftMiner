import Foundation

// Reconciling campaign state against inventory, and raising the two warnings a miner cannot
// resolve on its own: an unlinked game account, and a campaign that needs a paid subscription.
//
// Split out of MinerEngine.swift, which had grown past the point where one file could be read.

extension MinerEngine {
    func syncCampaigns(with snapshot: InventorySnapshot) {
        let mergedCampaigns = DropsService.mergeInventory(snapshot, into: allCampaigns)
        guard mergedCampaigns != allCampaigns else { return }

        allCampaigns = mergedCampaigns
        let updatedCandidates = candidateCampaigns(
            from: mergedCampaigns,
            priorityGames: priorityGames,
            excludedGames: excludedGames,
            strategy: miningStrategy,
            logSummary: false
        )
        onCampaignUpdate?(updatedCandidates)
    }

    func isLinkWarningMuted(for campaign: Campaign) -> Bool {
        ignoredAccountLinkWarningGames.contains("all")
            || ignoredAccountLinkWarningGames.contains(campaign.gameName.lowercased())
            || ignoredAccountLinkWarningGames.contains(campaign.game.id.lowercased())
    }

    func pendingAccountLinkWarnings(in campaigns: [Campaign]) -> [[Campaign]] {
        let priorityMatcher = PriorityGameMatcher(priorityGames)
        guard !priorityMatcher.rules.isEmpty else {
            warnedUnlinkedPriorityGames.removeAll()
            return []
        }

        let blockedCampaigns = campaigns.filter { campaign in
            // Filter only to priority games that aren't linked and have active, uncollected drops
            campaign.isTimeActive
                && !campaign.isLikelyInternalTestCampaign
                && !campaign.isAccountConnected
                // Unknown is not unlinked: a TV account learns link state from inventory.
                && !campaignsAwaitingLinkState.contains(campaign.id)
                && priorityMatcher.matches(gameId: campaign.game.id, gameName: campaign.gameName)
                && campaign.drops.contains(where: { !$0.isClaimed })
        }

        let groups = Dictionary(grouping: blockedCampaigns, by: { $0.gameName.lowercased() })
        let active = groups.filter { !$0.value.contains(where: isLinkWarningMuted) }
        warnedUnlinkedPriorityGames.formIntersection(active.keys)
        return active.keys.sorted().compactMap { key in
            warnedUnlinkedPriorityGames.contains(key) ? nil : active[key]
        }
    }

    func warnForUnlinkedPriorityCampaigns(in campaigns: [Campaign]) async {
        for campaignsForGame in pendingAccountLinkWarnings(in: campaigns) {
            guard let sample = campaignsForGame.first, !isLinkWarningMuted(for: sample) else { continue }
            warnedUnlinkedPriorityGames.insert(sample.gameName.lowercased())

            let campaignSummary = campaignsForGame
                .map(\.name)
                .prefix(2)
                .joined(separator: ", ")
            let suffix = campaignsForGame.count > 2 ? ", and more" : ""

            log("Priority game may need linking: \(sample.gameName) is prioritised. SwiftMiner will still try to mine it if Twitch allows progress, but link the game account if rewards do not appear in-game. Active campaign(s): \(campaignSummary)\(suffix).")

            if notificationService == nil {
                notificationService = NotificationService()
            }
            if let notificationService {
                await notificationService.configure(enabled: true)
                await notificationService.notifyAccountLinkRequired(
                    gameName: sample.gameName
                )
            }

            onLinkWarning?(sample.gameName)
        }
    }

    /// Reports subscription-only campaigns in the miner's own priority list.
    /// These drops are filtered from eligibleDrops, so they won't cause endless retry loops.
    /// Unrelated campaigns must stay quiet: surfacing every subscription-gated game
    /// Twitch returns made the Activity Log look like the miner was considering
    /// work outside the operator's configured priorities.
    func warnForSubscriptionRequiredCampaigns(in campaigns: [Campaign]) async {
        let priorityMatcher = PriorityGameMatcher(priorityGames)
        guard !priorityMatcher.rules.isEmpty else { return }

        let excluded = Set(excludedGames.map(normalizedGameKey).filter { !$0.isEmpty })
        let now = Date()
        subscriptionWarningKeys = subscriptionWarningKeys.filter { $0.value > now }
        for campaign in campaigns {
            guard campaign.isTimeActive, campaign.status != .disabled,
                  !campaign.isLikelyInternalTestCampaign,
                  !excluded.contains(normalizedGameKey(campaign.game.id)),
                  !excluded.contains(normalizedGameKey(campaign.gameName)),
                  enableBadgesEmotes || !campaign.forDisplay.hasOnlyBadgesOrEmotes,
                  priorityMatcher.matches(gameId: campaign.game.id, gameName: campaign.gameName) else { continue }
            let drops = campaign.forDisplay.subscriptionRequiredDrops
            guard !drops.isEmpty else { continue }
            let key = ([campaign.id] + drops.map(\.id).sorted()).joined(separator: "|")
            // A partial refresh can omit the campaign. Keep its history until the
            // end date, and report a different set of paid rewards immediately.
            let previousEnd = subscriptionWarningKeys.updateValue(campaign.endDate, forKey: key)
            guard previousEnd == nil else { continue }
            let dropNames = drops.map(\.name).joined(separator: ", ")
            log("Subscription required: \(campaign.name) has drops that require purchasing Twitch subscriptions: \(dropNames). These drops are being skipped.")
        }
    }

    static func campaignRefreshSummary(totalCampaigns: Int, candidates: [Campaign]) -> String {
        var statusCounts: [MiningCampaignStatus: Int] = [:]
        for candidate in candidates {
            statusCounts[candidate.miningStatus, default: 0] += 1
        }

        let statusSummary = [
            MiningCampaignStatus.available,
            .inProgress,
            .claimable,
            .claimed,
            .expired
        ].compactMap { status -> String? in
            guard let count = statusCounts[status], count > 0 else { return nil }
            return "\(status.rawValue)=\(count)"
        }.joined(separator: ", ")

        let suffix = statusSummary.isEmpty ? "" : " (\(statusSummary))"
        return "Campaigns: \(totalCampaigns) total, \(candidates.count) account-eligible\(suffix)"
    }

    /// How often the "Repaired N other campaign(s)" summary may repeat. Twitch omits the same
    /// fields for dozens of campaigns on nearly every refresh, so two miners wrote the line
    /// ~470 times a day saying the same thing. The per-campaign line for the campaign being
    /// worked is unaffected.
    static let otherCampaignRepairLogInterval: TimeInterval = 60 * 60

    /// A jump this large is a change worth seeing at once: Twitch answering noticeably worse.
    static let otherCampaignRepairLogJump = 10

    static func shouldLogOtherCampaignRepairs(
        count: Int,
        lastLoggedAt: Date?,
        lastLoggedCount: Int,
        now: Date
    ) -> Bool {
        guard count > 0 else { return false }
        guard let lastLoggedAt else { return true }
        return now.timeIntervalSince(lastLoggedAt) >= otherCampaignRepairLogInterval
            || count >= lastLoggedCount + otherCampaignRepairLogJump
    }

    /// Describes a campaign the miner was actively working that has just stopped being a
    /// candidate, in terms of the fields that decide candidacy.
    ///
    /// `campaignRefreshSummary` and `[CampaignSelect]` both report counts, so a campaign
    /// that quietly leaves the set is invisible: the ALGS Split 2 PL charm was lost over
    /// three consecutive match days before anything in the log said which campaign had
    /// gone or what it had lost. Returns nil when there is nothing to report — no previous
    /// campaign, still a candidate, or legitimately finished.
    static func abandonedCampaignSummary(
        previousCampaignId: String?,
        previousCampaign: Campaign? = nil,
        in allCampaigns: [Campaign],
        candidates: [Campaign]
    ) -> String? {
        guard let previousCampaignId,
              !candidates.contains(where: { $0.id == previousCampaignId }),
              let campaign = allCampaigns.first(where: { $0.id == previousCampaignId })
                ?? previousCampaign.flatMap({ $0.id == previousCampaignId ? $0 : nil })
        else { return nil }

        // A campaign whose window closed, or whose drops are all claimed, was not abandoned.
        // `isFullyComplete` is vacuously true for a campaign with no drops, and that is the
        // headline case here — a campaign that lost its drop list, not one that finished.
        guard campaign.isTimeActive,
              campaign.drops.isEmpty || !campaign.isFullyComplete
        else { return nil }

        let facts = [
            "drops=\(campaign.drops.count)",
            "eligible=\(campaign.eligibleDrops.count)",
            "earnable=\(campaign.earnableDrops.count)",
            "linked=\(campaign.isAccountConnected)",
            "status=\(campaign.status.rawValue)",
            "ends=\(campaign.endDate.formatted(.iso8601))"
        ].joined(separator: " ")

        return "Campaign \"\(campaign.name)\" (\(campaign.gameName)) left the candidate set while still active — \(facts)"
    }

    static func performanceCycleSummary(_ timing: PerformanceDiagnostics.MiningCycleTiming) -> String {
        var parts = [
            "[Perf] cycle \(timing.outcome):",
            "total=\(formatPerfDuration(timing.totalSeconds))",
            "campaigns=\(formatPerfDuration(timing.campaignFetchSeconds))",
            "claims=\(formatPerfDuration(timing.claimCheckSeconds))",
            "channels=\(formatPerfDuration(timing.channelSelectionSeconds))",
            "watchStart=\(formatPerfDuration(timing.watchStartupSeconds))",
            "candidates=\(timing.candidateCount)"
        ]
        if let campaign = timing.selectedCampaign, !campaign.isEmpty {
            parts.append("campaign=\"\(campaign)\"")
        }
        if let channel = timing.selectedChannel, !channel.isEmpty {
            parts.append("channel=\"\(channel)\"")
        }
        return parts.joined(separator: " ")
    }

    private static func formatPerfDuration(_ seconds: TimeInterval) -> String {
        let bounded = max(0, seconds)
        if bounded < 1 {
            return "\(Int((bounded * 1_000).rounded()))ms"
        }
        return String(format: "%.2fs", bounded)
    }
}

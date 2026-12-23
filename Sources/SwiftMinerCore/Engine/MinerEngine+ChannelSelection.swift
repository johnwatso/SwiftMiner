// Candidate campaign ordering, channel selection, failover, and stream overrides
// for MinerEngine. Split from MinerEngine.swift; same actor, same isolation.
import Foundation

struct MiningChannelSelection: Sendable {
    let campaign: Campaign
    let channel: Channel
    let wasVerified: Bool
}

extension MinerEngine {
    /// Preserve the page identity before asking the channel-scoped query. If that query's
    /// bundled hash has just expired, Safari needs the login—not Twitch's numeric channel
    /// ID—to open the same live channel and observe the replacement request.
    func fetchAvailableDrops(for channel: Channel) async throws -> [String] {
        let login = channel.login.trimmingCharacters(in: .whitespacesAndNewlines)
        if !login.isEmpty {
            compatibilityRecoveryChannelLoginHint = login
        }
        return try await apiClient.fetchAvailableDrops(channelId: channel.id)
    }

    /// Ranked campaigns this miner may work, with the filter tally logged for the Activity Log.
    ///
    /// `logSummary` exists because this is both the scheduler's decision point and a convenient
    /// way to refresh the UI's campaign list. Call sites of the second kind — republishing after
    /// an inventory merge — pass `false`: they re-derive the same list from a *different*
    /// snapshot moments later, so logging there emitted the summary two and three times a
    /// second, with contradictory eligible counts between neighbouring lines. Only the
    /// scheduler's own call describes the decision the miner actually made.
    func candidateCampaigns(
        from campaigns: [Campaign],
        priorityGames: [String],
        excludedGames: [String],
        strategy: MiningStrategy,
        logSummary: Bool = true
    ) -> [Campaign] {
        let priorityMatcher = PriorityGameMatcher(priorityGames)
        let excludedSet = Set(excludedGames.map { normalizedGameKey($0) }.filter { !$0.isEmpty })
        var filteredOutReasons: [String: Int] = [:]
        let linkedGameKeys = Self.linkedGameKeys(in: campaigns)

        let nowTick = runtimeClock.nowNanoseconds()
        let eligible = campaigns.filter { campaign in
            let gameName = normalizedGameKey(campaign.gameName)
            let gameId = normalizedGameKey(campaign.game.id)

            // Skip campaigns recently flagged as non-earning (repeated stalls
            // with no verified progress). They're retried after the cooldown.
            if MinerEngine.isOnStallCooldown(campaign.id, cooldowns: campaignStallCooldownUntil, now: nowTick) {
                filteredOutReasons["stalled_cooldown", default: 0] += 1
                return false
            }

            // 1. Core Eligibility
            // Mine if Twitch exposes usable drops. Missing game-account linkage
            // remains a user warning, but it should not stop a prioritised game
            // from being attempted if Twitch will still track inventory progress.
            guard campaign.isTimeActive && campaign.status != .disabled else {
                filteredOutReasons["inactive", default: 0] += 1
                return false
            }

            guard !campaign.isLikelyInternalTestCampaign else {
                filteredOutReasons["internal_test", default: 0] += 1
                return false
            }

            // SwiftMiner is game-first: a channel is only ever chosen for a game. Game-less
            // events are dropped as Twitch data arrives; this covers a cache from an older build.
            guard campaign.hasGame else {
                filteredOutReasons["no_game", default: 0] += 1
                return false
            }

            guard campaign.canAttemptMining else {
                // Named apart from "no eligible drops": a campaign this account has already
                // earned in full is finished, not broken, and a log review must be able to
                // tell the two apart without reading the account's inventory.
                let display = campaign.forDisplay
                if !display.drops.isEmpty && display.drops.allSatisfy(\.isClaimed) {
                    filteredOutReasons["already_claimed", default: 0] += 1
                } else if !display.subscriptionRequiredDrops.isEmpty && campaign.eligibleDrops.isEmpty {
                    filteredOutReasons["subscription_required", default: 0] += 1
                } else {
                    filteredOutReasons["no_eligible_drops", default: 0] += 1
                }
                return false
            }

            // Nothing left to EARN by watching: every remaining unclaimed drop is
            // already fully earned (claimable). Such a campaign must not pin the
            // miner in "Waiting for an eligible live stream" — there is no progress
            // to make. This is common for unlinked accounts, whose earned drops
            // can't be claimed through and otherwise stay claimable forever.
            // The claim step (claimReadyDrops) handles delivering these drops
            // independently of this stream-watching candidate set.
            guard !campaign.earnableDrops.isEmpty else {
                filteredOutReasons["no_earnable_drops", default: 0] += 1
                return false
            }

            // Linkage gate: a campaign whose game account is not linked may only
            // be attempted when its game is prioritised for THIS miner. Otherwise an
            // unlinked, non-prioritised campaign would leak into mining (e.g. another
            // miner's prioritised game appearing here). Linked campaigns are unaffected.
            // A campaign whose link state Twitch has not reported yet (TV accounts) is held
            // to the same rule, unless inventory already shows this account linked for the
            // game: Twitch links a game account, not a campaign.
            let linkVouchedByGame = campaignsAwaitingLinkState.contains(campaign.id)
                && (linkedGameKeys.contains(gameName) || linkedGameKeys.contains(gameId))
            if !campaign.isAccountConnected
                && !linkVouchedByGame
                && !priorityMatcher.matches(gameId: campaign.game.id, gameName: campaign.gameName) {
                filteredOutReasons["unlinked_not_prioritised", default: 0] += 1
                return false
            }

            // 2. User Preferences
            if excludedSet.contains(gameName) || excludedSet.contains(gameId) {
                filteredOutReasons["excluded_game", default: 0] += 1
                return false
            }

            if strategy == .onlyPriority && !priorityMatcher.matches(gameId: campaign.game.id, gameName: campaign.gameName) {
                filteredOutReasons["not_prioritised", default: 0] += 1
                return false
            }

            if !enableBadgesEmotes && campaign.hasOnlyBadgesOrEmotes {
                filteredOutReasons["badge_emote_only", default: 0] += 1
                return false
            }

            // Final safety check on mining status
            let status = campaign.miningStatus
            guard status == .available || status == .inProgress || status == .claimable else {
                filteredOutReasons["status_\(status.rawValue)", default: 0] += 1
                return false
            }

            return true
        }

        let sorted = sortedCandidates(eligible, priorityKeys: priorityGames, strategy: strategy)
        let filterSummary = filteredOutReasons
            .sorted(by: { $0.key < $1.key })
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: ", ")
        let bestSummary = sorted.first
            .map { ", best=\($0.name) (\($0.gameName), \($0.miningStatus.rawValue))" }
            ?? ""
        let filterSuffix = filterSummary.isEmpty ? "" : ", filtered=[\(filterSummary)]"
        if logSummary {
            log("[CampaignSelect] \(strategy.displayName): \(campaigns.count) total, \(sorted.count) eligible, excludedGames=\(excludedGames.count), priorityGames=\(priorityGames.count), badgeEmotes=\(enableBadgesEmotes)\(filterSuffix)\(bestSummary)")
        }
        return sorted
    }

    /// Resolves the appropriate session status when no candidate campaigns remain after
    /// filtering. A missing game-account link is a delivery warning, never a scheduling
    /// block for a prioritised game, so it must not be inferred from an empty result.
    internal static func resolveEmptyCandidateState(
        from _: [Campaign],
        priorityGames _: [String],
        excludedGames _: [String],
        strategy _: MiningStrategy,
        includesBadgeAndEmoteCampaigns _: Bool
    ) -> SessionStatus {
        .idleNoEligibleCampaigns
    }

    struct ApprovedChannelProbeFailure: Sendable, Equatable {
        let channel: String
        let message: String
        let category: IssueCategory
        let detail: String
        let isCompatibility: Bool
    }

    /// A completed batch of liveness checks failed.
    ///
    /// This is the query that answers "is this esports channel live right now?", and while
    /// it fails SwiftMiner is blind to exactly the campaigns whose windows are shortest —
    /// a restricted campaign's channels can go live and be missed entirely. It used to be
    /// a log line and nothing else: on 2026-08-18 it failed 266 times against
    /// `VideoPlayerStreamInfoOverlayChannel` without the app ever saying so.
    ///
    /// One failed scan is noise, so the issue is raised only after three completed batches
    /// fail without any valid live/offline response. A batch containing a successful response
    /// recovers the run regardless of how its concurrent tasks happened to finish.
    func recordApprovedChannelProbeBatch(
        failures: [ApprovedChannelProbeFailure],
        candidateCount: Int,
        verifiedProbes: Int
    ) {
        for failure in failures {
            log("[ChannelSelect]   Approved-channel liveness probe failed for \(failure.channel): \(failure.message)")
        }

        if verifiedProbes > 0 {
            recordApprovedChannelProbeSuccess()
            return
        }
        guard !failures.isEmpty else { return }

        consecutiveApprovedChannelProbeFailures += 1
        let representative = failures.first(where: \.isCompatibility) ?? failures[0]
        lastApprovedChannelProbeFailure = (detail: representative.detail, at: Date())
        let isCompatibilityBatch = failures.count == candidateCount
            && failures.allSatisfy(\.isCompatibility)
        log(
            "[ChannelSelect]   Approved-channel liveness batch failed: "
            + "\(failures.count)/\(candidateCount) checks failed "
            + "(\(consecutiveApprovedChannelProbeFailures) consecutive batch(es))"
        )

        guard consecutiveApprovedChannelProbeFailures == Self.approvedChannelProbeFailureThreshold else { return }
        let summary = "Approved-channel liveness checks failed for \(consecutiveApprovedChannelProbeFailures) consecutive batches: \(representative.detail)"
        onOperationalEvent?(.issueDetected(category: representative.category, detail: summary))
        hasReportedApprovedChannelProbeFailure = true
        onOperationalEvent?(.approvedChannelChecksFailing(
            detail: summary,
            isCompatibility: isCompatibilityBatch
        ))
    }

    /// True for a query shape Twitch no longer accepts. Unlike a network failure this does
    /// not pass on its own — it stays broken until SwiftMiner ships an updated hash.
    static func isCompatibilityFailure(_ error: Error) -> Bool {
        guard let twitchError = error as? TwitchMinerError else { return false }
        if case .twitchAPICompatibility = twitchError { return true }
        return false
    }

    /// Foundation cancellation is commonly surfaced as `URLError.cancelled` rather than
    /// Swift's `CancellationError`. Neither form is evidence that Twitch's query is broken.
    static func isCancellationFailure(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let urlError = error as? URLError, urlError.code == .cancelled { return true }
        let nsError = error as NSError
        return nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled
    }

    func recordApprovedChannelProbeSuccess() {
        let hadFailures = consecutiveApprovedChannelProbeFailures > 0
        let hadReportedFailure = hasReportedApprovedChannelProbeFailure
        consecutiveApprovedChannelProbeFailures = 0
        lastApprovedChannelProbeFailure = nil
        hasReportedApprovedChannelProbeFailure = false
        guard hadFailures else { return }
        log("[ChannelSelect]   Approved-channel liveness checks are working again")
        guard hadReportedFailure else { return }
        onOperationalEvent?(.approvedChannelChecksRecovered)
    }

    /// Record the outcome of a live-channel probe for a game so later ranking and the
    /// mid-session re-evaluation can avoid preferring games that currently have no live stream.
    func recordGameLiveProbe(
        _ gameKey: String,
        hasLiveChannel: Bool,
        campaignId: String? = nil,
        channelName: String? = nil
    ) {
        let checkedAt = Date()
        gameLiveProbes[gameKey] = (hasLiveChannel, checkedAt)
        onGameChannelAvailability?(
            GameChannelAvailability(
                gameKey: gameKey,
                hasEligibleChannel: hasLiveChannel,
                campaignId: campaignId,
                channelName: channelName,
                checkedAt: checkedAt
            )
        )
    }

    /// True when the game was probed recently and confirmed to have NO live, watch-mineable
    /// channel. Stale results (older than `gameLiveProbeFreshness`) are ignored so a game that
    /// has since come online is not demoted forever.
    func isGameFreshlyKnownEmpty(_ gameKey: String) -> Bool {
        guard let probe = gameLiveProbes[gameKey] else { return false }
        guard Date().timeIntervalSince(probe.checkedAt) <= Self.gameLiveProbeFreshness else { return false }
        return !probe.hasLiveChannel
    }

    func sortedCandidates(
        _ campaigns: [Campaign],
        priorityKeys: [String],
        strategy: MiningStrategy
    ) -> [Campaign] {
        let emptyGameKeys = Set(
            campaigns
                .map { normalizedGameKey($0.gameName) }
                .filter { isGameFreshlyKnownEmpty($0) }
        )
        return Self.rankCandidates(
            campaigns,
            priorityKeys: priorityKeys,
            strategy: strategy,
            emptyGameKeys: emptyGameKeys
        )
    }

    /// Pure ranking used by `sortedCandidates`. Campaigns whose game is freshly known to have no
    /// live channel sink below ones that do — this is the primary key so a limited-time campaign
    /// with no live stream can't out-rank (and thereby starve or thrash) an active game. End-date
    /// and priority ordering are preserved within each live/empty bucket.
    static func rankCandidates(
        _ campaigns: [Campaign],
        priorityKeys: [String],
        strategy: MiningStrategy,
        emptyGameKeys: Set<String>
    ) -> [Campaign] {
        func isEmptyGame(_ campaign: Campaign) -> Bool {
            emptyGameKeys.contains(normalizedGameSelectionKey(campaign.gameName))
        }
        return campaigns.enumerated().sorted { lhs, rhs in
            let left = lhs.element
            let right = rhs.element

            // Live games before games with no live channel, regardless of strategy.
            let leftEmpty = isEmptyGame(left)
            let rightEmpty = isEmptyGame(right)
            if leftEmpty != rightEmpty { return !leftEmpty }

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

            // Prefer finishing partially-earned drops: banked minutes are lost
            // if the campaign's streams dry up later, so a campaign whose next
            // drop is closer to completion outranks an untouched peer.
            let leftRemaining = minutesToNearestClaim(left)
            let rightRemaining = minutesToNearestClaim(right)
            if leftRemaining != rightRemaining { return leftRemaining < rightRemaining }

            return lhs.offset < rhs.offset
        }.map(\.element)
    }

    /// Minutes left on the campaign's most-advanced unclaimed drop, or
    /// `Int.max` when no drop has any recorded progress.
    static func minutesToNearestClaim(_ campaign: Campaign) -> Int {
        campaign.earnableDrops.compactMap { drop -> Int? in
            guard drop.requiredMinutes > 0,
                  let current = drop.progress?.currentMinutes,
                  current > 0 else { return nil }
            return current < drop.requiredMinutes ? drop.requiredMinutes - current : nil
        }.min() ?? Int.max
    }

    internal static func sameGameVerificationCandidates(
        primaryCandidates: [Campaign],
        allCampaigns: [Campaign],
        priorityGames: [String],
        excludedGames: [String],
        strategy: MiningStrategy,
        includesBadgeAndEmoteCampaigns: Bool,
        stallCooldowns: [String: UInt64] = [:],
        now: UInt64 = 0,
        awaitingLinkState: Set<String> = []
    ) -> [Campaign] {
        guard let primary = primaryCandidates.first else { return [] }

        let priorityMatcher = PriorityGameMatcher(priorityGames)
        let excludedSet = Set(excludedGames.map { normalizedGameSelectionKey($0) }.filter { !$0.isEmpty })

        var seen = Set(primaryCandidates.map(\.id))
        var expanded = primaryCandidates
        let linkedGameKeys = linkedGameKeys(in: allCampaigns)

        for campaign in allCampaigns {
            guard !seen.contains(campaign.id) else { continue }

            let candidateGameKey = normalizedGameSelectionKey(campaign.gameName)
            let candidateGameId = normalizedGameSelectionKey(campaign.game.id)
            guard sameGame(primary, campaign) else { continue }
            let selectedGameIsPrioritised = priorityMatcher.matches(gameId: campaign.game.id, gameName: campaign.gameName)
            guard campaign.isTimeActive && campaign.status != .disabled else { continue }
            guard !campaign.isLikelyInternalTestCampaign else { continue }
            guard campaign.canAttemptMining, !campaign.earnableDrops.isEmpty else { continue }
            // A campaign benched for repeated no-progress stalls stays benched here too;
            // re-adding it as a fallback restarted the same dead watch every couple of minutes.
            guard !isOnStallCooldown(campaign.id, cooldowns: stallCooldowns, now: now) else { continue }
            guard campaign.miningStatus == .available || campaign.miningStatus == .inProgress || campaign.miningStatus == .claimable else { continue }

            if excludedSet.contains(candidateGameKey) || excludedSet.contains(candidateGameId) { continue }
            if strategy == .onlyPriority && !selectedGameIsPrioritised { continue }
            if !includesBadgeAndEmoteCampaigns && campaign.hasOnlyBadgesOrEmotes { continue }

            // Preserve the original leakage guard: unlinked campaigns are only attemptable when
            // this miner explicitly prioritises the game.
            let linkVouchedByGame = awaitingLinkState.contains(campaign.id)
                && (linkedGameKeys.contains(candidateGameKey) || linkedGameKeys.contains(candidateGameId))
            if !campaign.isAccountConnected
                && !linkVouchedByGame
                && !selectedGameIsPrioritised { continue }

            seen.insert(campaign.id)
            expanded.append(campaign)
        }

        return expanded
    }

    internal static func sameGameCampaigns(matching primary: Campaign, in allCampaigns: [Campaign]) -> [Campaign] {
        allCampaigns.filter { sameGame(primary, $0) }
    }

    static func sameGame(_ left: Campaign, _ right: Campaign) -> Bool {
        let a = normalizedGameSelectionKey(left.game.id)
        let b = normalizedGameSelectionKey(right.game.id)
        if !a.isEmpty && !b.isEmpty { return a == b }
        let name = normalizedGameSelectionKey(left.gameName)
        return !name.isEmpty && name == normalizedGameSelectionKey(right.gameName)
    }

    /// Games this account is confirmed linked for, by name and ID.
    static func linkedGameKeys(in campaigns: [Campaign]) -> Set<String> {
        Set(
            campaigns
                .filter(\.isAccountConnected)
                .flatMap { [normalizedGameSelectionKey($0.gameName), normalizedGameSelectionKey($0.game.id)] }
                .filter { !$0.isEmpty }
        )
    }

    private static func priorityIndex(for campaign: Campaign, priorityKeys: [String]) -> Int {
        PriorityGameMatcher(priorityKeys).priorityIndex(
            gameId: campaign.game.id,
            gameName: campaign.gameName
        )
    }

    func normalizedGameKey(_ value: String) -> String {
        Self.normalizedGameSelectionKey(value)
    }

    private static func normalizedGameSelectionKey(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
    
    /// Select the best live channel across all same-game candidate campaigns.
    ///
    /// Each live channel's active-drops list is fetched once and matched against every
    /// candidate for the game. This pivots to whichever candidate a channel is actively
    /// running, so the miner isn't stuck when the "active" campaign on live streams is a
    /// lower-priority (but still eligible) candidate.
    func selectBestChannel(
        forGameCandidates candidates: [Campaign],
        knownSameGameCampaigns: [Campaign] = [],
        probeOnly: Bool = false
    ) async -> MiningChannelSelection? {
        guard let primary = candidates.first else { return nil }
        let gameName = primary.gameName
        let candidateDescription = candidates.map { "\($0.name) [\($0.id)]" }.joined(separator: ", ")
        log("[ChannelSelect] Game: \(gameName) — candidates: \(candidateDescription)")

        for candidate in candidates where candidate.hasUnresolvedChannelRestrictions {
            log("[ChannelSelect]   Warning: \(candidate.name) is restricted, but Twitch returned no usable approved-channel list; directory verification is best-effort.")
        }

        let liveChannels: [Channel]
        if Self.approvedChannelProbesCoverEveryCandidate(candidates) {
            // Every candidate is limited to a short approved list that the ACL probe below
            // checks in full on this scan. The game directory could only re-discover those
            // same channels, so downloading ~100 live streams to discard them all is skipped.
            let approvedCount = Set(candidates.flatMap { $0.channels.map(\.login) }).count
            log("[ChannelSelect]   Every candidate is limited to approved channels (\(approvedCount) in all); probing them directly instead of the game directory")
            liveChannels = []
        } else {
            do {
                var fetched = try await dropsService.findLiveChannels(forGame: primary.game)
                if fetched.isEmpty, candidates.contains(where: { $0.game.isSpecialEvents }) {
                    log("[ChannelSelect]   Special Event bypass: no directory channels for '\(gameName)', using ACL list")
                    fetched = candidates.flatMap(\.channels)
                }
                let screened = await Self.screeningKnownOfflineChannels(fetched)
                if !screened.droppedLogins.isEmpty {
                    log("[ChannelSelect]   Skipping \(screened.droppedLogins.count) directory channel(s) already seen offline: \(screened.droppedLogins.joined(separator: ", "))")
                }
                liveChannels = screened.kept
            } catch {
                log("[ChannelSelect]   Failed to fetch live channels for '\(gameName)': \(error.localizedDescription)")
                // Continue with an empty directory result. Restricted campaigns still get their
                // approved channels checked for liveness and verified below; never start watching
                // an arbitrary ACL entry that may be offline or running a different campaign.
                liveChannels = []
            }
        }

        log("[ChannelSelect]   Found \(liveChannels.count) live candidate channel(s)")
        // Even when the public game directory returns nothing, an ACL-restricted campaign may
        // have approved channels that are live but not surfaced by the directory query (common
        // for esports/official broadcasts). Only bail early when there is no directory result
        // AND nothing to probe directly; otherwise fall through to the ACL probe below.
        guard Self.shouldContinueChannelSelection(liveChannelCount: liveChannels.count, candidates: candidates) else {
            return nil
        }

        let relationshipRanks = await followedStreamerRanks(for: liveChannels)

        // Note: every channel here belongs to the same game (this function is called per game),
        // so there is no cross-game priority to break ties on — rank purely by followed-streamer
        // relationship, ACL specificity, then viewer count. Game priority is already applied by
        // the caller, which iterates games in priority order.
        let sortedChannels = liveChannels.sorted { a, b in
            let aRelationshipRank = streamerRelationshipRank(for: a, ranks: relationshipRanks)
            let bRelationshipRank = streamerRelationshipRank(for: b, ranks: relationshipRanks)
            if aRelationshipRank != bRelationshipRank { return aRelationshipRank > bRelationshipRank }
            if a.aclBased != b.aclBased { return a.aclBased && !b.aclBased }
            return (a.viewerCount ?? 0) > (b.viewerCount ?? 0)
        }
        // Known approved channels are the most precise candidates we have. Move every directory
        // ACL match ahead of the bounded general scan so a low-viewer official stream cannot land
        // below the verification cap.
        let nowTick = runtimeClock.nowNanoseconds()
        unverifiedChannelCooldownUntil = unverifiedChannelCooldownUntil.filter { $0.value > nowTick }
        stalledChannelCooldownUntil = stalledChannelCooldownUntil
            .mapValues { $0.filter { $0.value > nowTick } }
            .filter { !$0.value.isEmpty }
        let eligibleDirectoryChannels = Self.channelsEligibleForCandidates(sortedChannels, candidates: candidates)
        let skippedByACL = sortedChannels.count - eligibleDirectoryChannels.count
        if skippedByACL > 0 {
            log("[ChannelSelect]   Skipping \(skippedByACL) directory channel(s) outside every candidate's approved-channel list")
        }
        let orderedChannels = prioritizingUnstalledChannels(
            Self.prioritizingKnownApprovedChannels(eligibleDirectoryChannels, campaigns: candidates),
            candidates: candidates
        )
        let verificationLimit = Self.adaptiveChannelVerificationLimit(
            liveChannelCount: orderedChannels.count,
            candidateCount: candidates.count,
            hasRestrictedCampaign: candidates.contains { $0.hasChannelRestrictions },
            hasPriorityCampaign: candidates.contains {
                Self.priorityIndex(for: $0, priorityKeys: priorityGames) != Int.max
            },
            avoidDuplicateStreams: avoidDuplicateStreams
        )
        let directoryProbeKey = normalizedGameKey(primary.game.id.isEmpty ? primary.gameName : primary.game.id)
        let directoryBatch = Self.rotatingVerificationBatch(
            from: orderedChannels,
            limit: verificationLimit,
            offset: directoryVerificationOffsets[directoryProbeKey, default: 0]
        )
        directoryVerificationOffsets[directoryProbeKey] = directoryBatch.nextOffset
        if verificationLimit < orderedChannels.count {
            log("[ChannelSelect]   Checking \(verificationLimit) of \(orderedChannels.count) live channel(s)"
                + (probeOnly ? "; rotating the overflow across checks" : " first; the rest follow only if none match"))
        }

        // Pre-compute which candidates each channel could serve (by ACL).
        let candidateIds = Set(candidates.map(\.id))
        let subscriptionBlockedCampaigns = Dictionary(
            uniqueKeysWithValues: knownSameGameCampaigns.compactMap { campaign -> (String, Campaign)? in
                guard !candidateIds.contains(campaign.id),
                      !campaign.forDisplay.subscriptionRequiredDrops.isEmpty,
                      campaign.eligibleDrops.isEmpty else {
                    return nil
                }
                return (campaign.id, campaign)
            }
        )

        var unmatchedChannels: [Channel] = []
        var anyVerificationSucceeded = false
        var fallbackPair: (Campaign, Channel)? = nil
        var verifiedMatches: [(campaign: Campaign, channel: Channel)] = []
        var liveSubscriptionBlockedCampaignIds: Set<String> = []
        var verifiedChannelCount = 0
        var noCandidateMatchCount = 0
        var aclBlockedMatchCount = 0
        var subscriptionOnlyMatchCount = 0
        var verificationErrorCount = 0
        var aclProbeCount = 0
        var attemptedChannelIdentities: Set<String> = []
        var noCandidateMatchEvidence: [String] = []
        var approvedNoMatchEvidence: [String] = []
        var isRateLimited = false

        /// Why the search past the first batch must not send another request, if it must not.
        func reasonToStopSearching() -> String? {
            if Task.isCancelled { return "the miner is stopping" }
            if shouldRescanCampaigns { return "a new scan was requested" }
            if isRateLimited { return "Twitch is rate limiting requests" }
            return nil
        }

        func hasUsableMatch() -> Bool {
            verifiedMatches.contains { !isChannelOnStallCooldown(campaignId: $0.campaign.id, channel: $0.channel) }
        }

        // The first batch covers a fraction of a busy directory, and which fraction depends on an
        // offset that a restart resets. Going idle on that evidence missed streams the miner had
        // been watching moments earlier, so when neither it nor the approved channels match, work
        // through the rest before concluding there is nothing to watch. Requests still queue
        // behind the shared Twitch limiter, and the directory returns at most 100 streams. A probe
        // runs while a stream is already being watched, so it keeps to one rotating batch.
        var batch = directoryBatch.channels
        var unchecked: [Channel] = []
        var isFirstBatch = true
        while true {
            let answeredBefore = verifiedChannelCount
            for ch in batch {
                if !isFirstBatch, reasonToStopSearching() != nil { break }
                let eligibleForChannel = candidates.filter { candidate in
                    !candidate.hasKnownChannelRestrictions
                        || Self.channelMatchesCampaignACL(ch, campaign: candidate)
                }
                guard !eligibleForChannel.isEmpty else { continue }

                let channel = await resolveChannelIdIfNeeded(ch)
                attemptedChannelIdentities.formUnion(Self.identityKeys(for: channel))

                do {
                    let activeCampaignIds = try await fetchAvailableDrops(for: channel)
                    anyVerificationSucceeded = true
                    verifiedChannelCount += 1

                    // Record all matching candidates for this channel, then choose by campaign
                    // priority after the directory scan. This prevents restricted side campaigns
                    // from preempting a broader same-game campaign just because their channels
                    // appear earlier in the live directory.
                    let matches = eligibleForChannel.filter { activeCampaignIds.contains($0.id) }
                    if !matches.isEmpty {
                        let names = matches.map(\.name).joined(separator: ", ")
                        log("[ChannelSelect]     Verified: \(names) active on \(channel.displayName)")
                        for match in matches {
                            let alreadyRecorded = verifiedMatches.contains {
                                $0.campaign.id == match.id &&
                                    Self.normalizedChannelIdentity($0.channel.id) == Self.normalizedChannelIdentity(channel.id)
                            }
                            if !alreadyRecorded {
                                verifiedMatches.append((campaign: match, channel: channel))
                            }
                        }
                        if !avoidDuplicateStreams,
                           let best = await bestVerifiedCampaignMatch(candidates: candidates, matches: verifiedMatches, relationshipRanks: relationshipRanks, reserveChannel: !probeOnly),
                           best.campaign.id == candidates.first?.id,
                           !isChannelOnStallCooldown(campaignId: best.campaign.id, channel: best.channel) {
                            if !probeOnly { log("[ChannelSelect]   Selected \(best.campaign.name) on \(best.channel.displayName)") }
                            return MiningChannelSelection(campaign: best.campaign, channel: best.channel, wasVerified: true)
                        }
                        continue
                    }

                    unmatchedChannels.append(channel)
                    let activeKnown = activeCampaignIds.filter { candidateIds.contains($0) }
                    if activeKnown.isEmpty {
                        let subscriptionBlocked = activeCampaignIds.compactMap { subscriptionBlockedCampaigns[$0] }
                        if subscriptionBlocked.isEmpty {
                            noCandidateMatchCount += 1
                            noCandidateMatchEvidence.append(
                                "\(channel.displayName): \(Self.activeCampaignEvidence(activeCampaignIds))"
                            )
                        } else {
                            subscriptionOnlyMatchCount += 1
                            subscriptionBlocked.forEach { liveSubscriptionBlockedCampaignIds.insert($0.id) }
                        }
                    } else {
                        aclBlockedMatchCount += 1
                    }
                } catch {
                    verificationErrorCount += 1
                    if Self.classifyIssue(error).0 == .rateLimited { isRateLimited = true }
                    log("[ChannelSelect]     Warning: Verification failed for \(channel.displayName): \(error.localizedDescription)")
                    if fallbackPair == nil,
                       let best = eligibleForChannel.first(where: { candidate in
                           let key = Self.unverifiedChannelKey(campaignId: candidate.id, channel: channel)
                           return !(unverifiedChannelCooldownUntil[key].map { $0 > nowTick } ?? false)
                       }) {
                        fallbackPair = (best, channel)
                    }
                }
            }
            let batchWasAnswered = verifiedChannelCount > answeredBefore

            if isFirstBatch {
                // ACL approved-channel probe: when directory verification did not find a campaign,
                // probe its approved channels directly. This is deliberately based on what was actually
                // verified, not whether an approved channel happened to exist somewhere in the unscanned
                // directory tail.
                for candidate in candidates where candidate.hasKnownChannelRestrictions {
                    let alreadyMatched = verifiedMatches.contains {
                        $0.campaign.id == candidate.id && !isChannelOnStallCooldown(campaignId: candidate.id, channel: $0.channel)
                    }
                    if alreadyMatched && !avoidDuplicateStreams { continue }
                    let probed = await liveACLChannels(for: candidate, excludingIdentities: attemptedChannelIdentities)
                    for ch in probed {
                        let channel = await resolveChannelIdIfNeeded(ch)
                        let cooldownKey = Self.unverifiedChannelKey(campaignId: candidate.id, channel: channel)
                        let channelIdentities = Self.identityKeys(for: channel)
                        guard attemptedChannelIdentities.isDisjoint(with: channelIdentities) else { continue }
                        attemptedChannelIdentities.formUnion(channelIdentities)
                        aclProbeCount += 1
                        do {
                            let activeCampaignIds = try await fetchAvailableDrops(for: channel)
                            anyVerificationSucceeded = true
                            verifiedChannelCount += 1
                            let matches = candidates.filter { possibleMatch in
                                activeCampaignIds.contains(possibleMatch.id)
                                    && (!possibleMatch.hasKnownChannelRestrictions
                                        || Self.channelMatchesCampaignACL(channel, campaign: possibleMatch))
                            }
                            if !matches.isEmpty {
                                let names = matches.map(\.name).joined(separator: ", ")
                                log("[ChannelSelect]     Verified: \(names) active on approved channel \(channel.displayName)")
                            } else {
                                unmatchedChannels.append(channel)
                                // A live approved channel that is not running the campaign is the one
                                // case the summary could not otherwise explain.
                                approvedNoMatchEvidence.append(
                                    "\(channel.displayName): \(Self.activeCampaignEvidence(activeCampaignIds))"
                                )
                            }
                            for match in matches {
                                let alreadyRecorded = verifiedMatches.contains {
                                    $0.campaign.id == match.id &&
                                        Self.normalizedChannelIdentity($0.channel.id) == Self.normalizedChannelIdentity(channel.id)
                                }
                                if !alreadyRecorded {
                                    verifiedMatches.append((campaign: match, channel: channel))
                                }
                            }
                        } catch {
                            verificationErrorCount += 1
                            if Self.classifyIssue(error).0 == .rateLimited { isRateLimited = true }
                            log("[ChannelSelect]     Warning: Approved-channel verification failed: \(error.localizedDescription)")
                            let isCoolingDown = unverifiedChannelCooldownUntil[cooldownKey].map { $0 > nowTick } ?? false
                            if fallbackPair == nil, !isCoolingDown { fallbackPair = (candidate, channel) }
                        }
                    }
                }

                guard !probeOnly else { break }
                unchecked = Self.channelsEligibleForCandidates(
                    orderedChannels, candidates: candidates, excludingIdentities: attemptedChannelIdentities
                )
            }

            if hasUsableMatch() { break }
            let interruption = reasonToStopSearching()
                ?? (batch.isEmpty || batchWasAnswered ? nil : "Twitch is not answering channel checks")
            if let interruption {
                log("[ChannelSelect]   Search incomplete: stopped before covering all \(orderedChannels.count) live channel(s) for \(gameName) because \(interruption)")
                break
            }
            if unchecked.isEmpty {
                if !orderedChannels.isEmpty {
                    log("[ChannelSelect]   Search complete: went through all \(orderedChannels.count) live channel(s) for \(gameName)")
                }
                break
            }
            if isFirstBatch {
                log("[ChannelSelect]   No match yet; checking the remaining \(unchecked.count) live channel(s) before waiting")
            }
            isFirstBatch = false
            // Dropped by position, not identity, so an unidentifiable row cannot repeat forever.
            batch = Array(unchecked.prefix(verificationLimit))
            unchecked.removeFirst(batch.count)
        }

        let hiddenEvidenceCount = max(0, noCandidateMatchEvidence.count - Self.noMatchEvidenceLimit)
        let verificationSummary = [
            "checked=\(verifiedChannelCount)",
            noCandidateMatchCount > 0 ? "noMatch=\(noCandidateMatchCount)" : nil,
            noCandidateMatchEvidence.isEmpty
                ? nil
                : "noMatchEvidence=[\(noCandidateMatchEvidence.prefix(Self.noMatchEvidenceLimit).joined(separator: "; "))"
                    + (hiddenEvidenceCount > 0 ? "; +\(hiddenEvidenceCount) more channel(s)]" : "]"),
            aclBlockedMatchCount > 0 ? "aclBlocked=\(aclBlockedMatchCount)" : nil,
            subscriptionOnlyMatchCount > 0 ? "subscriptionOnly=\(subscriptionOnlyMatchCount)" : nil,
            aclProbeCount > 0 ? "aclProbes=\(aclProbeCount)" : nil,
            approvedNoMatchEvidence.isEmpty
                ? nil
                : "approvedNoMatchEvidence=[\(approvedNoMatchEvidence.joined(separator: "; "))]",
            verificationErrorCount > 0 ? "errors=\(verificationErrorCount)" : nil
        ].compactMap { $0 }.joined(separator: ", ")
        log("[ChannelSelect]   Verification summary: \(verificationSummary)")

        if let best = await bestVerifiedCampaignMatch(candidates: candidates, matches: verifiedMatches, relationshipRanks: relationshipRanks, reserveChannel: !probeOnly) {
            if probeOnly { return MiningChannelSelection(campaign: best.campaign, channel: best.channel, wasVerified: true) }
            log("[ChannelSelect]   Selected \(best.campaign.name) on \(best.channel.displayName)")
            // Without this, a one-channel campaign reads as "switching channel" after every
            // stall while the miner lands straight back on the stream it just deprioritised.
            if isChannelOnStallCooldown(campaignId: best.campaign.id, channel: best.channel) {
                log("[ChannelSelect]   No other eligible stream for \(best.campaign.name); staying on recently stalled \(best.channel.displayName) as a last resort.")
            }
            return MiningChannelSelection(campaign: best.campaign, channel: best.channel, wasVerified: true)
        }

        guard !probeOnly else { return nil }

        // Twitch can omit team drops from an otherwise successful channel response.
        // Check the current game independently, only after exhausting verified matches.
        let restricted = candidates.filter { $0.hasKnownChannelRestrictions && !$0.gameId.isEmpty }
        let approved = unmatchedChannels.filter { channel in
            !channel.id.isEmpty && channel.id.allSatisfy(\.isNumber)
                && restricted.contains { Self.channelMatchesCampaignACL(channel, campaign: $0) }
        }
        if !approved.isEmpty {
            do {
                let games = try await apiClient.liveGameIDs(channelIDs: approved.map(\.id))
                var trials: [(campaign: Campaign, channel: Channel)] = []
                for candidate in restricted {
                    for channel in approved {
                        let key = Self.unverifiedChannelKey(campaignId: candidate.id, channel: channel)
                        guard unverifiedChannelCooldownUntil[key] == nil,
                              !isChannelOnStallCooldown(campaignId: candidate.id, channel: channel),
                              Self.canTrial(channel, for: candidate, liveGames: games) else { continue }
                        trials.append((candidate, channel))
                    }
                }
                if let trial = await bestVerifiedCampaignMatch(
                    candidates: restricted, matches: trials, relationshipRanks: relationshipRanks
                ) {
                    log("[ChannelSelect] Trying approved \(trial.channel.displayName) for \(trial.campaign.name) pending inventory progress")
                    return MiningChannelSelection(campaign: trial.campaign, channel: trial.channel, wasVerified: false)
                }
            } catch {
                log("[ChannelSelect] Could not confirm live games for approved channels: \(error.localizedDescription)")
            }
        }

        // Preserve the emergency fallback for a complete verification outage.
        if !anyVerificationSucceeded, let fallback = fallbackPair {
            log("[ChannelSelect]   ! All verifications errored. Falling back to \(fallback.1.displayName) for \(fallback.0.name)")
            return MiningChannelSelection(campaign: fallback.0, channel: fallback.1, wasVerified: false)
        }

        if !liveSubscriptionBlockedCampaignIds.isEmpty {
            let names = liveSubscriptionBlockedCampaignIds
                .compactMap { subscriptionBlockedCampaigns[$0]?.name }
                .sorted()
                .joined(separator: ", ")
            log("[ChannelSelect]   Live \(gameName) channels are running subscription-required campaign(s), not watch-mineable drops: \(names)")
        }

        return nil
    }

    /// Channels named in one verification summary. A full search can pass through 100.
    private static let noMatchEvidenceLimit = 50

    /// Keeps exported channel-verification evidence useful without dumping an
    /// unbounded list of unrelated campaigns into every mining-cycle entry.
    private static func activeCampaignEvidence(_ campaignIDs: [String], limit: Int = 3) -> String {
        let uniqueIDs = Array(Set(campaignIDs)).sorted()
        guard !uniqueIDs.isEmpty else { return "Twitch reports no active Drops campaigns" }

        let visibleIDs = uniqueIDs.prefix(limit).joined(separator: ", ")
        let remainingCount = uniqueIDs.count - min(uniqueIDs.count, limit)
        if remainingCount > 0 {
            return "Twitch active campaign IDs=\(visibleIDs), +\(remainingCount) more"
        }
        return "Twitch active campaign IDs=\(visibleIDs)"
    }

    static func canTrial(_ channel: Channel, for campaign: Campaign, liveGames: [String: String]) -> Bool {
        campaign.isTimeActive && !campaign.gameId.isEmpty && liveGames[channel.id] == campaign.gameId
            && channelMatchesCampaignACL(channel, campaign: campaign)
            && campaign.earnableDrops.contains { !$0.isSubscriptionRequired && $0.requiredMinutes > 0 }
    }

    static func unverifiedChannelKey(campaignId: String, channel: Channel) -> String {
        let identity = normalizedChannelIdentity(channel.id.isEmpty ? channel.login : channel.id)
        return "\(campaignId)|\(identity)"
    }

    /// Removes channels the fleet has already seen go offline from a directory result.
    ///
    /// Twitch's game directory is a cache: it keeps listing a stream for a while after it ends.
    /// Nothing downstream catches that — the per-channel campaign check confirms the campaign is
    /// running there, not that anyone is broadcasting, and it answers from its own cache — so a
    /// stale row was enough to send a miner back to the channel whose stream-down it had just
    /// handled. Screening against the liveness cache closes that window using sightings the fleet
    /// already paid for, and costs no requests of its own.
    ///
    /// Only offline sightings are ever cached, and they expire inside `aclProbeInterval`, so this
    /// can delay picking up a channel that has come back but can never invent one that is dark.
    /// Dropping every row is a valid outcome: a restricted campaign still falls through to the ACL
    /// probe below, and finding nothing beats watching a stream that ended.
    static func screeningKnownOfflineChannels(
        _ channels: [Channel],
        cache: ChannelLivenessCache = .shared
    ) async -> (kept: [Channel], droppedLogins: [String]) {
        var kept: [Channel] = []
        var droppedLogins: [String] = []
        kept.reserveCapacity(channels.count)
        for channel in channels {
            let login = channel.login.trimmingCharacters(in: .whitespacesAndNewlines)
            if !login.isEmpty, await cache.isKnownOffline(login: login) {
                droppedLogins.append(channel.displayName)
            } else {
                kept.append(channel)
            }
        }
        return (kept, droppedLogins)
    }

    /// Decides whether channel selection should proceed past the directory lookup.
    ///
    /// We continue when the directory surfaced at least one live channel, OR when any candidate
    /// is ACL-restricted — restricted campaigns get their approved channels probed directly, and
    /// those channels are frequently absent from the public game directory (e.g. esports/official
    /// broadcasts). Returning `false` here means there is genuinely nothing left to try.
    /// Whether the direct approved-channel probe already covers every channel these candidates
    /// may be watched on in a single scan, which makes the game-directory query redundant.
    /// Special Events are excluded: their directory result feeds a separate bypass.
    internal static func approvedChannelProbesCoverEveryCandidate(
        _ candidates: [Campaign],
        probeLimit: Int = approvedChannelProbeLimit
    ) -> Bool {
        guard !candidates.isEmpty else { return false }
        return candidates.allSatisfy { campaign in
            campaign.hasKnownChannelRestrictions
                && !campaign.game.isSpecialEvents
                && campaign.channels.count <= probeLimit
        }
    }

    /// Approved channels `liveACLChannels` checks per scan.
    static let approvedChannelProbeLimit = 30

    internal static func shouldContinueChannelSelection(liveChannelCount: Int, candidates: [Campaign]) -> Bool {
        liveChannelCount > 0 || candidates.contains { $0.hasKnownChannelRestrictions }
    }

    internal static func adaptiveChannelVerificationLimit(
        liveChannelCount: Int,
        candidateCount: Int,
        hasRestrictedCampaign: Bool,
        hasPriorityCampaign: Bool,
        avoidDuplicateStreams: Bool
    ) -> Int {
        guard liveChannelCount > 0 else { return 0 }

        if hasRestrictedCampaign {
            return min(liveChannelCount, 50)
        }

        if liveChannelCount <= 16 {
            return liveChannelCount
        }

        if hasPriorityCampaign || candidateCount > 1 || avoidDuplicateStreams {
            return min(liveChannelCount, 30)
        }

        return min(liveChannelCount, 16)
    }

    /// Apply known restrictions before filling a bounded batch. Unrelated streams must not
    /// consume its slots; an unrestricted or unresolved candidate still permits verification.
    internal static func channelsEligibleForCandidates(
        _ channels: [Channel],
        candidates: [Campaign],
        excludingIdentities: Set<String> = []
    ) -> [Channel] {
        channels.filter { channel in
            excludingIdentities.isDisjoint(with: identityKeys(for: channel))
                && !campaignsEligible(on: channel, candidates: candidates).isEmpty
        }
    }

    internal static func campaignsEligible(on channel: Channel, candidates: [Campaign]) -> [Campaign] {
        candidates.filter {
            !$0.hasKnownChannelRestrictions || channelMatchesCampaignACL(channel, campaign: $0)
        }
    }

    /// Stable-partitions directory results so known approved channels are always considered
    /// before the bounded general stream scan, regardless of viewer count.
    internal static func prioritizingKnownApprovedChannels(
        _ channels: [Channel],
        campaigns: [Campaign]
    ) -> [Channel] {
        let restricted = campaigns.filter(\.hasKnownChannelRestrictions)
        guard !restricted.isEmpty else { return channels }

        let approved = channels.filter { channel in
            restricted.contains { channelMatchesCampaignACL(channel, campaign: $0) }
        }
        let general = channels.filter { channel in
            !restricted.contains { channelMatchesCampaignACL(channel, campaign: $0) }
        }
        return approved + general
    }

    /// Keeps the most valuable half of a bounded channel batch on every scan and rotates the
    /// remaining half through the tail. The first scan remains the normal top-N ordering, while
    /// repeated misses eventually inspect every returned channel without increasing request load.
    /// A scan that would otherwise go idle carries on past this batch; see `selectBestChannel`.
    internal static func rotatingVerificationBatch(
        from channels: [Channel],
        limit: Int,
        offset: Int
    ) -> (channels: [Channel], nextOffset: Int) {
        guard !channels.isEmpty, limit > 0 else { return ([], 0) }
        guard channels.count > limit else { return (channels, 0) }

        let headCount = min(channels.count, limit / 2)
        let head = Array(channels.prefix(headCount))
        let tail = Array(channels.dropFirst(headCount))
        let rotatingCapacity = max(1, limit - head.count)
        let normalizedOffset = ((offset % tail.count) + tail.count) % tail.count
        let rotating = (0..<min(rotatingCapacity, tail.count)).map { step in
            tail[(normalizedOffset + step) % tail.count]
        }
        let nextOffset = (normalizedOffset + rotating.count) % tail.count
        return (head + rotating, nextOffset)
    }

    internal static func noCandidateBackoffInterval(for consecutiveCycles: Int) -> UInt64 {
        guard consecutiveCycles > 1 else { return noCandidateBackoffBaseInterval }
        let multiplier = UInt64(min(consecutiveCycles, 3))
        return min(noCandidateBackoffBaseInterval * multiplier, noCandidateBackoffMaxInterval)
    }

    internal static func bestVerifiedCampaignMatch(
        candidates: [Campaign],
        matches: [(campaign: Campaign, channel: Channel)]
    ) -> (campaign: Campaign, channel: Channel)? {
        for candidate in candidates {
            if let match = matches.first(where: { $0.campaign.id == candidate.id }) {
                return match
            }
        }

        return nil
    }

    /// Spend the bounded verification scan on alternatives before recently failed streams.
    /// A stream can still be useful for another same-game campaign, so only move it back when
    /// every candidate it can serve has stalled on it.
    func prioritizingUnstalledChannels(_ channels: [Channel], candidates: [Campaign]) -> [Channel] {
        let preferred = channels.filter { channel in
            candidates.contains { candidate in
                (!candidate.hasKnownChannelRestrictions || Self.channelMatchesCampaignACL(channel, campaign: candidate))
                    && !isChannelOnStallCooldown(campaignId: candidate.id, channel: channel)
            }
        }
        let preferredIdentities = Set(preferred.map(Self.stalledChannelIdentity))
        return preferred + channels.filter { !preferredIdentities.contains(Self.stalledChannelIdentity($0)) }
    }

    func bestVerifiedCampaignMatch(
        candidates: [Campaign],
        matches: [(campaign: Campaign, channel: Channel)],
        relationshipRanks: [String: Int],
        reserveChannel: Bool = true
    ) async -> (campaign: Campaign, channel: Channel)? {
        let unstalledCampaignIds = Set(matches.compactMap { match in
            isChannelOnStallCooldown(campaignId: match.campaign.id, channel: match.channel) ? nil : match.campaign.id
        })
        // Apply recovery preference before streamer ranking and fleet reservations. Otherwise
        // the most popular free stream wins again immediately after we just stalled on it.
        let preferredMatches = matches.filter { match in
            !unstalledCampaignIds.contains(match.campaign.id)
                || !isChannelOnStallCooldown(campaignId: match.campaign.id, channel: match.channel)
        }
        let rankedMatches = preferredMatches.sorted { left, right in
            let leftRank = streamerRelationshipRank(for: left.channel, ranks: relationshipRanks)
            let rightRank = streamerRelationshipRank(for: right.channel, ranks: relationshipRanks)
            if leftRank != rightRank { return leftRank > rightRank }
            return (left.channel.viewerCount ?? 0) > (right.channel.viewerCount ?? 0)
        }

        guard reserveChannel, avoidDuplicateStreams, let reserve = channelAssignmentReservationProvider else {
            return Self.bestVerifiedCampaignMatch(candidates: candidates, matches: rankedMatches)
        }

        for candidate in candidates {
            let candidateMatches = rankedMatches.filter { $0.campaign.id == candidate.id }
            guard !candidateMatches.isEmpty else { continue }

            let uniqueChannelCount = Set(candidateMatches.map { Self.normalizedChannelIdentity($0.channel.id) }).count

            if uniqueChannelCount <= 4 {
                log("[ChannelSelect]   Stream spreading bypassed for \(candidate.name): only \(uniqueChannelCount) viable channel(s)")
                return candidateMatches[0]
            }

            let reserved = await reserve(
                candidate.id,
                candidateMatches.map(\.channel.id),
                uniqueChannelCount
            )

            guard let reserved else {
                log("[ChannelSelect]   Stream spreading: all \(uniqueChannelCount) viable channel(s) occupied for \(candidate.name); reusing best channel")
                return candidateMatches[0]
            }

            let reservedIdentity = Self.normalizedChannelIdentity(reserved)
            guard let match = candidateMatches.first(where: {
                Self.normalizedChannelIdentity($0.channel.id) == reservedIdentity
            }) else {
                return candidateMatches[0]
            }

            if Self.normalizedChannelIdentity(candidateMatches[0].channel.id) != reservedIdentity {
                log("[ChannelSelect]   Stream spreading: \(candidateMatches[0].channel.displayName) is taken for \(candidate.name); reserved \(match.channel.displayName)")
            }
            return match
        }

        return nil
    }

    func followedStreamerRanks(for channels: [Channel]) async -> [String: Int] {
        guard prioritiseFollowedStreamers, let userId = currentAccount?.id else { return [:] }
        let broadcasterIds = channels.map(\.id).filter { !$0.isEmpty }
        let relationships = await apiClient.getChannelRelationships(userId: userId, broadcasterIds: broadcasterIds)

        // An empty answer here is indistinguishable from "follows nobody", so the client
        // reports availability changes separately. Without this the setting stayed on in
        // Settings while doing nothing and said so only to `Logger.api`.
        if let notice = await apiClient.drainFollowLookupNotice(userId: userId) {
            log(notice.logMessage)
        }

        return relationships.reduce(into: [String: Int]()) { ranks, pair in
            ranks[Self.normalizedChannelIdentity(pair.key)] = pair.value.rank
        }
    }

    func streamerRelationshipRank(for channel: Channel, ranks: [String: Int]) -> Int {
        guard prioritiseFollowedStreamers, !ranks.isEmpty else { return 0 }
        return Self.identityKeys(for: channel)
            .compactMap { ranks[$0] }
            .max() ?? 0
    }

    func selectBestChannel(from campaign: Campaign) async -> Channel? {
        log("[ChannelSelect] Campaign: \(campaign.name) (game: \(campaign.gameName))")
        let aclSummary = campaign.hasUnresolvedChannelRestrictions
            ? "YES (channel list unavailable)"
            : campaign.hasKnownChannelRestrictions ? "YES (\(campaign.channels.count) channels)" : "NO"
        log("[ChannelSelect]   ACL restrictions: \(aclSummary)")
        log("[ChannelSelect]   Special Event: \(campaign.game.isSpecialEvents ? "YES" : "NO")")
        
        do {
            var liveChannels = try await dropsService.findLiveChannels(forGame: campaign.game)
            
            // SPECIAL EVENTS BYPASS: If no channels found for the specific game,
            // but it's a Special Event campaign, we try the ACL channels.
            if liveChannels.isEmpty && campaign.game.isSpecialEvents {
                log("[ChannelSelect]   Special Event bypass: no game-matched channels, trying ACL...")
                // In TDM, we check if any ACL channel is actually live.
                // For now, let's just use the ACL list from the campaign.
                liveChannels = campaign.channels
            }

            log("[ChannelSelect]   Found \(liveChannels.count) live candidate channels")
            
            guard !liveChannels.isEmpty else {
                log("[ChannelSelect]   No live channels found for '\(campaign.gameName)'")
                return nil
            }

            // STEP 1: Sort by priority, ACL, and viewer count (HIGHEST FIRST for TDM parity)
            // TDM PARITY: twitch.py line 758 uses reverse=True which sorts descending (highest first)
            let sortedChannels = liveChannels.sorted { a, b in
                // Priority games check (highest priority first)
                let matcher = PriorityGameMatcher(priorityGames)
                let aPriorityIndex = matcher.priorityIndex(gameId: a.gameId ?? "", gameName: a.gameName ?? "")
                let bPriorityIndex = matcher.priorityIndex(gameId: b.gameId ?? "", gameName: b.gameName ?? "")
                if aPriorityIndex != bPriorityIndex {
                    return aPriorityIndex < bPriorityIndex
                }

                // ACL-based check (ACL channels first)
                if a.aclBased != b.aclBased {
                    return a.aclBased && !b.aclBased
                }

                // Viewer count: HIGHEST FIRST (matching TDM's reverse=True)
                return (a.viewerCount ?? 0) > (b.viewerCount ?? 0)
            }

            var verificationCandidates = Self.verificationCandidates(from: sortedChannels, campaign: campaign)
            if campaign.hasKnownChannelRestrictions {
                log("[ChannelSelect]   ACL-matched live directory candidates: \(verificationCandidates.count)")
                if verificationCandidates.isEmpty {
                    log("[ChannelSelect]   No directory candidates matched the campaign ACL; probing approved channels directly...")
                    verificationCandidates = await liveACLChannels(for: campaign)
                    log("[ChannelSelect]   Live approved-channel fallback candidates: \(verificationCandidates.count)")
                }
            }

            guard !verificationCandidates.isEmpty else {
                log("[ChannelSelect]   No candidate channels matched campaign requirements")
                return nil
            }

            // STEP 2: Filter and Verify (GQL-based verification)
            // We iterate through the top candidates and verify they ACTUALLY have drops for this campaign.
            // This prevents "stuck" sessions on channels that only have the tag but no active campaign.
            var allVerificationsFailed = true  // true only if every attempt threw a network error
            for ch in verificationCandidates {
                let channel = await resolveChannelIdIfNeeded(ch)
                log("[ChannelSelect]   Verifying \(channel.displayName) (viewers: \(channel.viewerCount ?? 0), id: \(channel.id))...")

                // If it's not a Special Event, we can filter by campaign restrictions early
                if campaign.hasKnownChannelRestrictions && !Self.channelMatchesCampaignACL(channel, campaign: campaign) {
                    log("[ChannelSelect]     Skipping: not in campaign ACL")
                    allVerificationsFailed = false  // not an error — campaign restriction mismatch
                    continue
                }

                do {
                    // TDM PARITY: Strict drops-enabled verification via GQL
                    let activeCampaignIds = try await fetchAvailableDrops(for: channel)
                    allVerificationsFailed = false  // GQL responded — campaign simply not active here
                    if activeCampaignIds.contains(campaign.id) {
                        log("[ChannelSelect]     Verified: Campaign \(campaign.id) is active on \(channel.displayName)")
                        return channel
                    } else {
                        log("[ChannelSelect]     Campaign mismatch. Active IDs: \(activeCampaignIds.joined(separator: ", "))")
                    }
                } catch {
                    log("[ChannelSelect]     Warning: Verification failed for \(channel.displayName): \(error.localizedDescription)")
                    // allVerificationsFailed remains true for this channel — it errored
                }
            }

            // Only fall back to best-guess channel if ALL verification attempts failed due to
            // network/GQL errors (not because the campaign simply wasn't active on those channels).
            // This prevents watching unverified channels when the campaign is genuinely expired.
            if allVerificationsFailed, let best = verificationCandidates.first {
                log("[ChannelSelect]   ! All GQL verifications errored. Falling back to best candidate: \(best.displayName)")
                return best
            }

            return nil
        } catch {
            log("Failed to fetch live channels for '\(campaign.gameName)': \(error.localizedDescription)")
            // Only use ACL fallback if the whole live-channel fetch failed (network error).
            // Do not fall back when the campaign has no eligible channels.
            if let fallback = campaign.channels.first {
                return fallback
            }
            return nil
        }
    }

    func resolveChannelIdIfNeeded(_ channel: Channel) async -> Channel {
        guard channel.id == channel.login else { return channel }

        do {
            let resolved = try await apiClient.getChannel(login: channel.login)
            log("[ChannelSelect]   Resolved \(channel.login) → channel ID \(resolved.id)")
            return Channel(
                id: resolved.id,
                login: resolved.login,
                displayName: resolved.displayName,
                description: channel.description,
                profileImageUrl: channel.profileImageUrl,
                isLive: channel.isLive,
                viewerCount: channel.viewerCount,
                gameId: channel.gameId,
                gameName: channel.gameName,
                tags: channel.tags,
                hasDropsEnabled: channel.hasDropsEnabled,
                broadcasterType: channel.broadcasterType,
                aclBased: channel.aclBased
            )
        } catch {
            log("[ChannelSelect]   Could not resolve channel ID for \(channel.login): \(error.localizedDescription)")
            return channel
        }
    }

    /// Lightweight eligibility probe used while waiting for a restricted campaign.
    ///
    /// Liveness alone is not enough: an approved broadcaster can remain online for hours while
    /// Twitch reports that the candidate campaign is not active there. Treating every sighting
    /// as a new go-live event made the outer mining loop refetch campaigns and inventory every
    /// minute. Confirm the channel-scoped campaign list here and only wake for mineable work.
    func anyApprovedChannelEligible(in candidates: [Campaign]) async -> Bool {
        var checkedChannelIDs = Set<String>()

        for candidate in candidates where candidate.hasKnownChannelRestrictions {
            let liveChannels = await liveACLChannels(for: candidate)
            for liveChannel in liveChannels {
                let channel = await resolveChannelIdIfNeeded(liveChannel)
                let identity = Self.normalizedChannelIdentity(
                    channel.id.isEmpty ? channel.login : channel.id
                )
                guard checkedChannelIDs.insert(identity).inserted else { continue }

                do {
                    let activeCampaignIDs = Set(try await fetchAvailableDrops(for: channel))
                    if Self.shouldWakeForRestrictedCampaign(
                        waitingCampaignIDs: Set(Self.campaignsEligible(on: channel, candidates: candidates).map(\.id)),
                        activeCampaignIDs: activeCampaignIDs
                    ) {
                        return true
                    }
                } catch {
                    // Inconclusive is not a positive transition. The normal five-minute scan
                    // remains the fallback and retains its existing fail-open behaviour.
                    log(
                        "[ChannelSelect]   Could not confirm restricted campaign on "
                        + "\(channel.displayName) while waiting: \(error.localizedDescription)"
                    )
                }
            }
        }
        return false
    }

    static func shouldWakeForRestrictedCampaign(
        waitingCampaignIDs: Set<String>,
        activeCampaignIDs: Set<String>
    ) -> Bool {
        !waitingCampaignIDs.isDisjoint(with: activeCampaignIDs)
    }

    func liveACLChannels(
        for campaign: Campaign,
        limit: Int = approvedChannelProbeLimit,
        excludingIdentities: Set<String> = []
    ) async -> [Channel] {
        guard campaign.hasKnownChannelRestrictions else { return [] }

        // Probe approved channels concurrently — for restricted campaigns this can be up to
        // `limit` independent live-state checks, and doing them serially adds seconds of latency
        // to channel selection. Each result carries its source index so we can restore the
        // campaign's original channel ordering after the parallel fan-out.
        let batch = Self.rotatingVerificationBatch(
            from: Self.channelsEligibleForCandidates(
                campaign.channels,
                candidates: [campaign],
                excludingIdentities: excludingIdentities
            ),
            limit: limit,
            offset: approvedChannelProbeOffsets[campaign.id, default: 0]
        )
        approvedChannelProbeOffsets[campaign.id] = batch.nextOffset
        let candidates = Array(batch.channels.enumerated())
        let now = runtimeClock.nowNanoseconds()
        recentRestrictedStreamUpUntil = recentRestrictedStreamUpUntil.filter { $0.value > now }
        let pubSubConfirmedIds = Self.recentRestrictedStreamUpChannelIds(
            in: batch.channels,
            evidence: recentRestrictedStreamUpUntil,
            now: now
        )
        let pubSubConfirmedByIndex = candidates.reduce(into: [Int: Channel]()) { result, candidate in
            guard pubSubConfirmedIds.contains(candidate.element.id) else { return }
            result[candidate.offset] = Self.liveACLChannel(from: candidate.element)
        }
        let probeCandidates = candidates.filter {
            !pubSubConfirmedIds.contains($0.element.id)
                && !$0.element.login.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        if !pubSubConfirmedIds.isEmpty {
            log("[ChannelSelect]   PubSub recently confirmed \(pubSubConfirmedIds.count) approved channel(s) live.")
        }
        // Explicit begin/end rather than the closure form: wrapping a task group in a
        // non-Sendable closure trips strict concurrency.
        let probeSignpost = MiningSignpost.begin(.aclProbe)
        defer { MiningSignpost.end(.aclProbe, probeSignpost) }
        let probeResults = await withTaskGroup(
            of: (index: Int, channel: Channel?, failure: ApprovedChannelProbeFailure?, verified: Bool).self
        ) { group -> (channels: [Int: Channel], failures: [ApprovedChannelProbeFailure], verifiedProbes: Int) in
            for (index, channel) in probeCandidates {
                let login = channel.login.trimmingCharacters(in: .whitespacesAndNewlines)

                group.addTask {
                    // Shared across every miner: liveness is account-independent, and the cache
                    // window is shorter than the ACL re-probe interval so a channel coming online
                    // is still caught on the next tick. See ChannelLivenessCache.
                    if await ChannelLivenessCache.shared.isKnownOffline(login: login) {
                        return (index, nil, nil, true)
                    }
                    do {
                        guard try await self.apiClient.fetchBroadcastId(channelLogin: login) != nil else {
                            await ChannelLivenessCache.shared.recordOffline(login: login)
                            return (index, nil, nil, true)
                        }
                        // Resets any escalated backoff, so a channel that has just come back
                        // online is probed at full speed again rather than staying skipped.
                        await ChannelLivenessCache.shared.recordLive(login: login)
                        let resolved = await self.resolveChannelIdIfNeeded(channel)
                        return (index, Self.liveACLChannel(from: resolved, metadata: channel), nil, true)
                    } catch {
                        guard !Self.isCancellationFailure(error) else {
                            return (index, nil, nil, false)
                        }
                        let (category, detail) = Self.classifyIssue(error)
                        return (index, nil, ApprovedChannelProbeFailure(
                            channel: channel.displayName,
                            message: error.localizedDescription,
                            category: category,
                            detail: detail,
                            isCompatibility: Self.isCompatibilityFailure(error)
                        ), false)
                    }
                }
            }

            var collected: [Int: Channel] = [:]
            var failures: [ApprovedChannelProbeFailure] = []
            var verifiedProbes = 0
            for await result in group {
                if let channel = result.channel {
                    collected[result.index] = channel
                }
                if let failure = result.failure { failures.append(failure) }
                if result.verified { verifiedProbes += 1 }
            }
            return (collected, failures, verifiedProbes)
        }

        recordApprovedChannelProbeBatch(
            failures: probeResults.failures,
            candidateCount: probeCandidates.count,
            verifiedProbes: probeResults.verifiedProbes
        )

        let verified = candidates.compactMap {
            pubSubConfirmedByIndex[$0.offset] ?? probeResults.channels[$0.offset]
        }
        guard Self.shouldOfferUnverifiedApprovedChannels(
            verifiedCount: verified.count,
            candidateCount: probeCandidates.count,
            compatibilityFailureCount: probeResults.failures.filter(\.isCompatibility).count,
            hasReportedProbeFailure: hasReportedApprovedChannelProbeFailure
        ) else { return verified }

        // Every probe failed and the cause is the query, not the channels. Skipping them
        // here is what makes a broken liveness check indistinguishable from "nobody is
        // streaming" — the campaign goes unmined for as long as Twitch's answer is
        // unreadable. Offering them unverified is the lesser risk: an offline channel
        // fails at watch start and the loop moves on, while a live one is mined instead of
        // missed. Only reached when verification produced nothing at all, so a channel
        // confirmed live is always preferred over a guess.
        log("[ChannelSelect]   No approved channel could be verified and the liveness check itself is failing — trying them unverified.")
        return probeCandidates.map { _, channel in
            Channel(
                id: channel.id,
                login: channel.login,
                displayName: channel.displayName,
                description: channel.description,
                profileImageUrl: channel.profileImageUrl,
                isLive: true,
                viewerCount: channel.viewerCount,
                gameId: channel.gameId,
                gameName: channel.gameName,
                tags: channel.tags,
                hasDropsEnabled: true,
                broadcasterType: channel.broadcasterType,
                aclBased: true
            )
        }
    }

    static func recentRestrictedStreamUpChannelIds(
        in channels: [Channel],
        evidence: [String: UInt64],
        now: UInt64
    ) -> Set<String> {
        Set(channels.compactMap { channel in
            guard !channel.id.isEmpty, let expiresAt = evidence[channel.id], expiresAt > now else {
                return nil
            }
            return channel.id
        })
    }

    private static func liveACLChannel(from resolved: Channel, metadata: Channel? = nil) -> Channel {
        let source = metadata ?? resolved
        return Channel(
            id: resolved.id,
            login: resolved.login,
            displayName: resolved.displayName,
            description: source.description,
            profileImageUrl: source.profileImageUrl,
            isLive: true,
            viewerCount: source.viewerCount,
            gameId: source.gameId,
            gameName: source.gameName,
            tags: source.tags,
            hasDropsEnabled: true,
            broadcasterType: source.broadcasterType,
            aclBased: true
        )
    }

    /// Fail open only when this exact batch proves that the liveness query is incompatible.
    /// A remembered incident, an ordinary network outage, or channels confirmed offline must
    /// never turn into guessed live streams.
    static func shouldOfferUnverifiedApprovedChannels(
        verifiedCount: Int,
        candidateCount: Int,
        compatibilityFailureCount: Int,
        hasReportedProbeFailure: Bool
    ) -> Bool {
        hasReportedProbeFailure
            && verifiedCount == 0
            && candidateCount > 0
            && compatibilityFailureCount == candidateCount
    }

    internal static func verificationCandidates(from sortedChannels: [Channel], campaign: Campaign) -> [Channel] {
        guard campaign.hasKnownChannelRestrictions else {
            return Array(sortedChannels.prefix(50))
        }

        return sortedChannels.filter { channel in
            channelMatchesCampaignACL(channel, campaign: campaign)
        }
    }

    internal static func channelMatchesCampaignACL(_ channel: Channel, campaign: Campaign) -> Bool {
        let channelKeys = identityKeys(for: channel)
        guard !channelKeys.isEmpty else { return false }

        return campaign.channels.contains { aclChannel in
            !channelKeys.isDisjoint(with: identityKeys(for: aclChannel))
        }
    }

    private static func identityKeys(for channel: Channel) -> Set<String> {
        [channel.id, channel.login, channel.displayName].reduce(into: Set<String>()) { keys, value in
            let normalized = normalizedChannelIdentity(value)
            if !normalized.isEmpty {
                keys.insert(normalized)
            }
        }
    }

    static func normalizedChannelIdentity(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    func selectFailoverChannel(for campaign: Campaign, currentChannel: Channel) async -> Channel? {
        guard let rule = failoverRule(for: campaign) else { return nil }
        let login = rule.streamerLogin
        let key = failoverCooldownKey(campaignId: campaign.id, streamerLogin: login)
        let now = Date()

        failoverCooldowns = failoverCooldowns.filter { $0.value > now }
        if let cooldownUntil = failoverCooldowns[key], cooldownUntil > now {
            let remaining = max(1, Int(cooldownUntil.timeIntervalSince(now) / 60))
            log("[ChannelSelect] Failover @\(login) for \(campaign.gameName) is cooling down for \(remaining)m after a stalled attempt.")
            return nil
        }

        let currentKeys = [
            currentChannel.id,
            currentChannel.login,
            currentChannel.displayName
        ].map(Self.normalizedChannelIdentity)
        if currentKeys.contains(Self.normalizedChannelIdentity(login)) {
            failoverCooldowns[key] = now.addingTimeInterval(Self.failoverCooldown)
            log("[ChannelSelect] Failover @\(login) also stalled for \(campaign.gameName); cooling it down.")
            return nil
        }

        return await verifiedFailoverChannel(for: campaign, streamerLogin: login, context: "stall failover")
    }

    func failoverRule(for campaign: Campaign) -> GameFailoverStreamer? {
        Self.matchingFailoverRule(
            in: failoverStreamers,
            campaignGameId: campaign.game.id,
            campaignGameName: campaign.gameName
        )
    }

    /// The first enabled rule whose game id (preferred) or game name matches the
    /// campaign, compared case- and whitespace-insensitively. Rules with no
    /// streamer login never match.
    static func matchingFailoverRule(
        in streamers: [GameFailoverStreamer],
        campaignGameId: String,
        campaignGameName: String
    ) -> GameFailoverStreamer? {
        let gameId = normalizedGameSelectionKey(campaignGameId)
        let gameName = normalizedGameSelectionKey(campaignGameName)

        return streamers.first { rule in
            guard rule.enabled, !rule.streamerLogin.isEmpty else { return false }
            let ruleGameId = normalizedGameSelectionKey(rule.gameId)
            let ruleGameName = normalizedGameSelectionKey(rule.gameName)
            return (!ruleGameId.isEmpty && ruleGameId == gameId)
                || (!ruleGameName.isEmpty && ruleGameName == gameName)
        }
    }

    func verifiedFailoverChannel(
        for campaign: Campaign,
        streamerLogin: String,
        context: String
    ) async -> Channel? {
        let login = GameFailoverStreamer.normalizedStreamerLogin(streamerLogin) ?? streamerLogin
        guard !login.isEmpty else { return nil }

        log("[ChannelSelect] Checking \(context) @\(login) for \(campaign.name)")
        do {
            guard try await apiClient.fetchBroadcastId(channelLogin: login) != nil else {
                log("[ChannelSelect] Failover @\(login) is offline.")
                return nil
            }

            let resolved = await resolveChannelIdIfNeeded(Channel(id: login, login: login, displayName: login))
            let activeCampaignIds = try await fetchAvailableDrops(for: resolved)
            guard activeCampaignIds.contains(campaign.id) else {
                log("[ChannelSelect] Failover @\(login) is live but not running \(campaign.name).")
                return nil
            }

            return Channel(
                id: resolved.id,
                login: resolved.login,
                displayName: resolved.displayName,
                description: resolved.description,
                profileImageUrl: resolved.profileImageUrl,
                isLive: true,
                viewerCount: resolved.viewerCount,
                gameId: campaign.game.id,
                gameName: campaign.gameName,
                tags: resolved.tags,
                hasDropsEnabled: true,
                broadcasterType: resolved.broadcasterType,
                aclBased: resolved.aclBased
            )
        } catch {
            log("[ChannelSelect] Failover @\(login) check failed: \(error.localizedDescription)")
            return nil
        }
    }

    func failoverCooldownKey(campaignId: String, streamerLogin: String) -> String {
        "\(campaignId):\(Self.normalizedChannelIdentity(streamerLogin))"
    }

    enum StreamOverrideSelection {
        case selected(Campaign, Channel)
        case waiting
        case cleared
    }

    func selectStreamOverrideChannel(for candidates: [Campaign]) async -> StreamOverrideSelection {
        guard let login = streamOverrideLogin else { return .cleared }
        log("[ChannelSelect] Stream override: checking @\(login)")

        do {
            guard try await apiClient.fetchBroadcastId(channelLogin: login) != nil else {
                log("[ChannelSelect] Stream override @\(login) is offline. Clearing override.")
                clearStreamOverrideAfterOffline()
                return .cleared
            }

            let channel = await resolveChannelIdIfNeeded(Channel(id: login, login: login, displayName: login))
            let activeCampaignIds = try await fetchAvailableDrops(for: channel)
            let matches = candidates.filter { activeCampaignIds.contains($0.id) }

            // Prefer a drop campaign this miner can actually mine on the override channel.
            // If none is active, watch the streamer anyway (no drop progress) until they go offline.
            let matchedCampaign = Self.bestVerifiedCampaignMatch(
                candidates: candidates,
                matches: matches.map { (campaign: $0, channel: channel) }
            )?.campaign

            let campaign = matchedCampaign ?? Self.watchOnlyOverrideCampaign(login: login)
            streamOverrideWatchOnly = (matchedCampaign == nil)

            let overrideChannel = Channel(
                id: channel.id,
                login: channel.login,
                displayName: channel.displayName,
                description: channel.description,
                profileImageUrl: channel.profileImageUrl,
                isLive: true,
                viewerCount: channel.viewerCount,
                gameId: channel.gameId,
                gameName: matchedCampaign?.gameName ?? channel.gameName,
                tags: channel.tags,
                hasDropsEnabled: matchedCampaign != nil,
                broadcasterType: channel.broadcasterType,
                aclBased: channel.aclBased
            )

            if streamOverrideWatchOnly {
                log("[ChannelSelect] Stream override @\(login) is live with no mineable drop — watching anyway until they go offline.")
            } else {
                log("[ChannelSelect] Stream override selected \(campaign.name) on \(overrideChannel.displayName)")
            }
            return .selected(campaign, overrideChannel)
        } catch {
            log("[ChannelSelect] Stream override @\(login) check failed: \(error.localizedDescription)")
            return .waiting
        }
    }

    static func normalizedStreamOverrideLogin(_ login: String?) -> String? {
        MinerManager.ManagedMiner.normalizedStreamOverrideLogin(login)
    }

    /// Placeholder campaign used to drive a "watch only" override session when the streamer
    /// has no drop this miner can earn. Carries no game/drops, so the watch loop sends view
    /// heartbeats without trying to track or switch on drop progress.
    private static func watchOnlyOverrideCampaign(login: String) -> Campaign {
        Campaign(
            id: "stream-override:\(login)",
            name: "Watching @\(login)",
            game: Game(id: "", name: ""),
            status: .active,
            startDate: Date().addingTimeInterval(-3600),
            endDate: Date().addingTimeInterval(60 * 60 * 24 * 365),
            drops: [],
            channels: [],
            isAccountConnected: true
        )
    }

    func clearStreamOverrideAfterOffline() {
        streamOverrideLogin = nil
        streamOverrideWatchOnly = false
        onStreamOverrideChange?(nil)
    }
    
}

import Foundation

// The watch loop: the cycle that picks a channel, keeps a watch session alive, and reacts to
// what Twitch reports back. This is the single longest piece of the engine and the one most
// often read on its own, so it lives apart from the lifecycle and event plumbing.
//
// Split out of MinerEngine.swift, which had grown past the point where one file could be read.

extension MinerEngine {
    private static let campaignReevaluationInterval: TimeInterval = 300

    // Revisit the catalogue even if the override began with no campaigns. In between
    // refreshes use the current account's latest inventory and preferences.
    func overrideHasEligibleCampaign(on channel: Channel, refresh: Bool) async throws -> Bool {
        let generation = watchGeneration
        if refresh {
            let fetched = try await dropsService.fetchCampaigns()
            let awaiting = await apiClient.campaignIDsAwaitingLinkState()
            guard generation == watchGeneration, !Task.isCancelled else { return false }
            allCampaigns = fetched
            campaignsAwaitingLinkState = awaiting
            onOperationalEvent?(.successfulPoll)
            onOperationalEvent?(.campaignRefresh)
        }
        let candidates = candidateCampaigns(from: allCampaigns, priorityGames: priorityGames,
            excludedGames: excludedGames, strategy: miningStrategy, logSummary: false)
        if refresh { onCampaignUpdate?(candidates) }
        guard !candidates.isEmpty else { return false }
        let active = try await fetchAvailableDrops(for: channel)
        return candidates.contains { active.contains($0.id) }
    }

    func runMiningLoop() async {
        while isRunning && !Task.isCancelled {
            // This cycle answers every rescan requested so far; anything set from here on is new.
            shouldRescanCampaigns = false
            let browserGeneration = appliedBrowserGeneration
            do {
                let perfCycleStartedAt = Date()
                var perfCampaignFetchSeconds: TimeInterval = 0
                var perfClaimCheckSeconds: TimeInterval = 0
                var perfChannelSelectionSeconds: TimeInterval = 0
                var perfWatchStartupSeconds: TimeInterval = 0
                var perfCandidateCount = 0

                func finishPerformanceCycle(
                    outcome: String,
                    campaign: Campaign? = nil,
                    channel: Channel? = nil
                ) async {
                    let finishedAt = Date()
                    let timing = PerformanceDiagnostics.MiningCycleTiming(
                        minerId: currentAccount?.id ?? "unknown",
                        minerLabel: currentAccount?.username ?? "unknown",
                        startedAt: perfCycleStartedAt,
                        finishedAt: finishedAt,
                        outcome: outcome,
                        totalSeconds: finishedAt.timeIntervalSince(perfCycleStartedAt),
                        campaignFetchSeconds: perfCampaignFetchSeconds,
                        claimCheckSeconds: perfClaimCheckSeconds,
                        channelSelectionSeconds: perfChannelSelectionSeconds,
                        watchStartupSeconds: perfWatchStartupSeconds,
                        candidateCount: perfCandidateCount,
                        selectedCampaign: campaign?.name,
                        selectedChannel: channel?.displayName
                    )
                    await PerformanceDiagnostics.shared.recordMiningCycle(timing)
                    log(Self.performanceCycleSummary(timing))
                }

                transition(to: .fetchingCampaigns)
                log("Fetching active campaigns...")

                // What this miner was working before the refresh, so a campaign that stops
                // being a candidate can be named rather than just lowering a count.
                let previouslyMinedCampaignId = session?.currentCampaignId
                let previouslyMinedCampaign = previouslyMinedCampaignId.flatMap { id in
                    allCampaigns.first(where: { $0.id == id })
                }

                // 1. Fetch all campaigns (single call — avoids double API hit).
                var perfStartedAt = Date()
                var allEnriched = try await dropsService.fetchCampaigns()
                perfCampaignFetchSeconds += Date().timeIntervalSince(perfStartedAt)
                onOperationalEvent?(.successfulPoll)
                onOperationalEvent?(.campaignRefresh)
                
                self.allCampaigns = allEnriched
                campaignsAwaitingLinkState = await apiClient.campaignIDsAwaitingLinkState()
                var candidates = candidateCampaigns(
                    from: allEnriched,
                    priorityGames: priorityGames,
                    excludedGames: excludedGames,
                    strategy: miningStrategy
                )
                perfCandidateCount = candidates.count
                
                log(Self.campaignRefreshSummary(totalCampaigns: allEnriched.count, candidates: candidates))

                await warnForUnlinkedPriorityCampaigns(in: allEnriched)
                await warnForSubscriptionRequiredCampaigns(in: allEnriched)

                // Log expired campaigns that might be incorrectly marked as eligible.
                let expiredButEligible = allEnriched.filter { $0.miningStatus == .expired && $0.isMiningEligible }
                if !expiredButEligible.isEmpty {
                    log("Warning: \(expiredButEligible.count) expired campaigns incorrectly marked as mining-eligible:")
                    for c in expiredButEligible {
                        log("   - \(c.name) (endDate: \(c.endDate), isTimeActive: \(c.isTimeActive), isAccountConnected: \(c.isAccountConnected))")
                    }
                }
                
                onCampaignUpdate?(candidates)

                // 2. Claim any ready drops first (Claimable status handled here)
                perfStartedAt = Date()
                let didClaimDrops = await claimReadyDrops()
                perfClaimCheckSeconds += Date().timeIntervalSince(perfStartedAt)
                if didClaimDrops {
                    perfStartedAt = Date()
                    allEnriched = try await dropsService.fetchCampaigns(forceRefresh: true)
                    perfCampaignFetchSeconds += Date().timeIntervalSince(perfStartedAt)
                    onOperationalEvent?(.successfulPoll)
                    onOperationalEvent?(.campaignRefresh)
                    self.allCampaigns = allEnriched
                    campaignsAwaitingLinkState = await apiClient.campaignIDsAwaitingLinkState()
                    candidates = candidateCampaigns(
                        from: allEnriched,
                        priorityGames: priorityGames,
                        excludedGames: excludedGames,
                        strategy: miningStrategy,
                        logSummary: false
                    )
                    perfCandidateCount = candidates.count
                    onCampaignUpdate?(candidates)
                }

                // Surface repairs where the loss would have shown. A repair on the campaign
                // this miner is working is the save actually happening — it names the field
                // Twitch dropped, which is the evidence the ALGS investigation never had.
                let refreshDiagnostics = await apiClient.drainCampaignRefreshDiagnostics()
                if !refreshDiagnostics.isEmpty {
                    let repairs = refreshDiagnostics.repairs
                    if let workedId = previouslyMinedCampaignId, let gates = repairs[workedId] {
                        let name = allEnriched.first(where: { $0.id == workedId })?.name ?? workedId
                        log("Repaired \"\(name)\": Twitch omitted \(gates.map(\.rawValue).joined(separator: ", ")); restored from the last good answer.")
                    }
                    let workedRepairCount = previouslyMinedCampaignId.flatMap { repairs[$0] } == nil ? 0 : 1
                    let others = repairs.count - workedRepairCount
                    if Self.shouldLogOtherCampaignRepairs(
                        count: others,
                        lastLoggedAt: lastOtherRepairLogAt,
                        lastLoggedCount: lastLoggedOtherRepairCount,
                        now: Date()
                    ) {
                        log("Repaired \(others) other campaign(s) that came back missing fields Twitch had sent before.")
                        lastOtherRepairLogAt = Date()
                        lastLoggedOtherRepairCount = others
                    }
                    if refreshDiagnostics.rejectedShells > 0 {
                        log("Warning: ignored \(refreshDiagnostics.rejectedShells) campaign(s) Twitch listed with an unusable window.")
                    }
                }

                // Claiming forces a details refetch, and a degraded response there is how a
                // campaign we were earning in disappears mid-window. Say so out loud.
                if let abandoned = Self.abandonedCampaignSummary(
                    previousCampaignId: previouslyMinedCampaignId,
                    previousCampaign: previouslyMinedCampaign,
                    in: allEnriched,
                    candidates: candidates
                ) {
                    log("Warning: \(abandoned)")
                }

                // 3. Find the best account-eligible campaign that also has a live channel.
                // An active stream override can still watch its streamer with no eligible
                // campaign, so only short-circuit on empty candidates when no override is set.
                if candidates.isEmpty, streamOverrideLogin == nil {
                    consecutiveNoCandidateCycles += 1
                    log("No account-eligible campaigns matching strategy '\(miningStrategy.displayName)'")
                    await stopMonitoringRestrictedChannels()
                    await cleanupActiveWatchSession(clearTarget: true)
                    let emptyState = Self.resolveEmptyCandidateState(
                        from: allEnriched,
                        priorityGames: priorityGames,
                        excludedGames: excludedGames,
                        strategy: miningStrategy,
                        includesBadgeAndEmoteCampaigns: enableBadgesEmotes
                    )
                    transition(to: emptyState)
                    await finishPerformanceCycle(outcome: "no-candidates")
                    // Wait up to campaignCheckInterval in 10s ticks, breaking early on triggerRescan()
                    let waitInterval = Self.noCandidateBackoffInterval(for: consecutiveNoCandidateCycles)
                    if waitInterval > campaignCheckInterval {
                        let minutes = Int(waitInterval / 60_000_000_000)
                        log("No-candidate backoff active after \(consecutiveNoCandidateCycles) empty scans; next check in \(minutes)m.")
                    }
                    shouldRescanCampaigns = false
                    let tickNs: UInt64 = 10 * 1_000_000_000
                    let ticks = Int(waitInterval / tickNs)
                    // Publish when this miner will next look for work. Nothing else is
                    // emitted during the wait, so without it the row sits unchanged for
                    // minutes and gives the user no way to tell idle from stuck.
                    onOperationalEvent?(.idleUntil(
                        Date().addingTimeInterval(TimeInterval(waitInterval) / 1_000_000_000)
                    ))
                    for _ in 0..<ticks {
                        if Task.isCancelled || shouldRescanCampaigns { break }
                        do {
                            try await runtimeClock.sleep(nanoseconds: tickNs)
                        } catch {
                            break
                        }
                    }
                    onOperationalEvent?(.idleUntil(nil))
                    shouldRescanCampaigns = false
                    continue
                }
                consecutiveNoCandidateCycles = 0

                var selectedCampaign: Campaign?
                var selectedChannel: Channel?
                var selectedChannelWasUnverified = false

                perfStartedAt = Date()
                if streamOverrideLogin != nil {
                    switch await selectStreamOverrideChannel(for: candidates) {
                    case .selected(let campaign, let channel):
                        selectedCampaign = campaign
                        selectedChannel = channel
                    case .waiting:
                        log("Stream override is active; could not verify the override stream right now — will retry shortly.")
                    case .cleared:
                        break
                    }
                }

                if selectedCampaign == nil,
                   selectedChannel == nil,
                   streamOverrideLogin == nil,
                   let pending = pendingFailoverTarget {
                    pendingFailoverTarget = nil
                    if let campaign = candidates.first(where: { $0.id == pending.campaignId }),
                       let channel = await verifiedFailoverChannel(
                           for: campaign,
                           streamerLogin: pending.streamerLogin,
                           context: "pending failover"
                       ) {
                        selectedCampaign = campaign
                        selectedChannel = channel
                    }
                }

                if selectedCampaign == nil, selectedChannel == nil, streamOverrideLogin == nil {
                    // Group candidates by game so a single live-channel fetch and GQL probe per
                    // channel can be matched against every candidate for that game. Preserves the
                    // order established by `candidateCampaigns` so priority games are tried first.
                    var grouped = Set<String>()
                    for primary in candidates where !grouped.contains(primary.id) {
                        let gameKey = normalizedGameKey(primary.gameName)
                        let gameCandidates = candidates.filter {
                            !grouped.contains($0.id) && ($0.id == primary.id || Self.sameGame(primary, $0))
                        }
                        grouped.formUnion(gameCandidates.map(\.id))
                        let verificationCandidates = Self.sameGameVerificationCandidates(
                            primaryCandidates: gameCandidates,
                            allCampaigns: allEnriched,
                            priorityGames: priorityGames,
                            excludedGames: excludedGames,
                            strategy: miningStrategy,
                            includesBadgeAndEmoteCampaigns: enableBadgesEmotes,
                            stallCooldowns: campaignStallCooldownUntil,
                            now: runtimeClock.nowNanoseconds(),
                            awaitingLinkState: campaignsAwaitingLinkState
                        )
                        let gameName = gameCandidates[0].gameName
                        if verificationCandidates.count > gameCandidates.count {
                            let added = verificationCandidates.count - gameCandidates.count
                            log("Checking game: \(gameName) (\(gameCandidates.count) candidate campaign(s), \(added) same-game fallback campaign(s))")
                        } else {
                            log("Checking game: \(gameName) (\(gameCandidates.count) candidate campaign(s))")
                        }
                        let sameGameCampaigns = Self.sameGameCampaigns(matching: gameCandidates[0], in: allEnriched)
                        let selectionSignpost = MiningSignpost.begin(.channelSelection)
                        let selection = await selectBestChannel(
                            forGameCandidates: verificationCandidates,
                            knownSameGameCampaigns: sameGameCampaigns
                        )
                        MiningSignpost.end(.channelSelection, selectionSignpost)
                        if let selection {
                            recordGameLiveProbe(
                                gameKey,
                                hasLiveChannel: true,
                                campaignId: selection.campaign.id,
                                channelName: selection.channel.displayName
                            )
                            selectedCampaign = selection.campaign
                            selectedChannel = selection.channel
                            selectedChannelWasUnverified = !selection.wasVerified
                            break
                        }
                        // Carry the campaign we were unable to find a channel for. The watch
                        // session's target is cleared before the wait, so this is the only
                        // durable record of what the miner is actually waiting on — without it
                        // the miner describes itself from games it has already finished.
                        recordGameLiveProbe(
                            gameKey,
                            hasLiveChannel: false,
                            campaignId: gameCandidates[0].id
                        )
                        log("No eligible channels available for \(gameName); trying next game.")
                    }
                }
                perfChannelSelectionSeconds += Date().timeIntervalSince(perfStartedAt)

                guard let campaign = selectedCampaign, let channel = selectedChannel else {
                    log("No eligible channels available for \(candidates.count) account-eligible campaign(s)")
                    await cleanupActiveWatchSession(clearTarget: true)
                    transition(to: .waitingForStream)
                    await finishPerformanceCycle(outcome: "no-channel")
                    // A settings change or an approved channel going live cuts the search short,
                    // so act on it now rather than sleeping through it.
                    if shouldRescanCampaigns { continue }

                    // Restricted (ACL) campaigns — e.g. esports drops — often have approved
                    // channels that aren't surfaced by the public directory and can go live for
                    // short windows. Re-probe them on a short interval so we don't lose up to a
                    // full campaignCheckInterval before noticing one came online.
                    let restrictedWaitCandidates = candidates.filter { $0.hasKnownChannelRestrictions }
                    let waitSignpost = MiningSignpost.begin(.idleWait)
                    await waitForNextScan(restrictedCandidates: restrictedWaitCandidates)
                    MiningSignpost.end(.idleWait, waitSignpost)
                    shouldRescanCampaigns = false
                    continue
                }

                // Channel confirmed — commit campaign as active target
                let previousChannelId = session?.currentChannelId
                let previousCampaignId = session?.currentCampaignId
                try Task.checkCancellation()
                watchGeneration &+= 1
                session?.currentCampaignId = campaign.id
                log("Selected channel: \(channel.displayName)")
                session?.currentChannelId = channel.id
                currentChannelLogin = channel.login
                currentChannelName = channel.displayName
                currentChannelId = channel.id
                seedWatchProgress(campaign)
                shouldSwitchChannel = false

                // Idle monitoring survives ordinary rescans. Once a target is chosen, release
                // every other topic while keeping the selected channel subscribed for the watch
                // session that starts immediately below.
                await stopMonitoringRestrictedChannels(keeping: channel.id)

                if previousCampaignId != campaign.id {
                    recordActivityEvent(.campaignSelected, "Selected campaign \(campaign.name)")
                }
                if previousChannelId != channel.id {
                    recordActivityEvent(.channelSwitched, "Watching \(channel.displayName)")
                }

                var trial: DropTrial?
                if selectedChannelWasUnverified {
                    let inventory = await dropsService.getInventoryService()
                    let baseline = try? await inventory.fetchInventory(forceRefresh: true)
                    trial = DropTrial(campaign: campaign, baseline: baseline)
                }

                // 5. Start PubSub watching for this user+channel
                if let userId = currentAccount?.id {
                    await startDropEventsWatching(userId: userId, channelId: channel.id)
                }

                do {
                    // 6. Start watching
                    if shouldRescanCampaigns {
                        // The selected target was produced by the scan currently
                        // in flight, so consuming the queued request here avoids
                        // immediately tearing down a brand-new watch session.
                        shouldRescanCampaigns = false
                    }
                    if await watchSessionManager.currentSession != nil {
                        log("Cleaning up a residual watch session before starting the selected channel.")
                        await cleanupActiveWatchSession(clearTarget: false)
                    }
                    extraMinutesWatched = 0
                    resetProgressStallClock()
                    perfStartedAt = Date()
                    _ = try await watchSessionManager.startWatching(
                        channel: channel,
                        campaignId: campaign.id,
                        gameName: campaign.game.name,
                        gameId: campaign.game.id
                    )
                    try Task.checkCancellation()
                    beginActiveWatchActivity(for: channel)
                    perfWatchStartupSeconds += Date().timeIntervalSince(perfStartedAt)
                    transition(to: .watching)
                    await finishPerformanceCycle(outcome: "watching", campaign: campaign, channel: channel)
                } catch WatchSessionManager.WatchStartError.offline {
                    log("\(channel.displayName) went offline during startup. Selecting another channel.")
                    recentRestrictedStreamUpUntil[channel.id] = nil
                    await noteChannelOffline(login: channel.login)
                    if streamOverrideLogin == Self.normalizedStreamOverrideLogin(channel.login) { clearStreamOverrideAfterOffline() }
                    await cleanupActiveWatchSession(clearTarget: true)
                    await finishPerformanceCycle(outcome: "offline", campaign: campaign, channel: channel)
                    continue
                } catch {
                    perfWatchStartupSeconds += Date().timeIntervalSince(perfStartedAt)
                    await finishPerformanceCycle(outcome: "watch-start-failed", campaign: campaign, channel: channel)
                    await cleanupActiveWatchSession(clearTarget: true)
                    throw error
                }

                // Wait for watch session while periodically checking progress.
                // The loop wakes every `watchLoopTickInterval` (10s) and runs each
                // check on its own cadence via the timestamps below.
                let generation = watchGeneration
                var lastGqlPoll = runtimeClock.nowNanoseconds()
                var lastCampaignReevaluation = runtimeClock.nowNanoseconds()
                var lastOverrideLiveCheck = runtimeClock.nowNanoseconds()
                var lastWatchLivenessCheck = runtimeClock.nowNanoseconds()
                var lastClaimCheck = runtimeClock.nowNanoseconds()
                var emptyCurrentDropPolls = 0
                var lastPolledDrop: (dropId: String, minutes: Int)?
                var flatProgressPolls = 0
                let claimCheckSeconds = Double(claimCheckInterval) / 1_000_000_000
                while await watchSessionManager.isWatching && !shouldSwitchChannel {
                    do {
                        try await runtimeClock.sleep(nanoseconds: watchLoopTickInterval)
                    } catch {
                        break
                    }
                    if Task.isCancelled || shouldSwitchChannel || generation != watchGeneration { break }

                    if let overrideLogin = streamOverrideLogin,
                       runtimeClock.elapsedSeconds(since: lastOverrideLiveCheck) >= 60 {
                        lastOverrideLiveCheck = runtimeClock.nowNanoseconds()
                        do {
                            if try await apiClient.fetchBroadcastId(channelLogin: overrideLogin) == nil {
                                log("Stream override @\(overrideLogin) went offline. Clearing override and resuming normal mining.")
                                clearStreamOverrideAfterOffline()
                                lastSwitchReason = .channelWentOffline
                                lastSwitchAt = Date()
                                shouldSwitchChannel = true
                                break
                            } else if streamOverrideWatchOnly {
                                let refreshDue = runtimeClock.elapsedSeconds(since: lastCampaignReevaluation) >= Self.campaignReevaluationInterval
                                if refreshDue { lastCampaignReevaluation = runtimeClock.nowNanoseconds() }
                                if try await overrideHasEligibleCampaign(on: channel, refresh: refreshDue),
                                   generation == watchGeneration, streamOverrideLogin == overrideLogin {
                                    log("Stream override @\(overrideLogin) now has a mineable drop — switching to mine it.")
                                    shouldSwitchChannel = true
                                    break
                                }
                            }
                        } catch {
                            log("Could not verify stream override live state for @\(overrideLogin): \(error.localizedDescription)")
                        }
                    }

                    // An ordinary watch session learns its channel has ended from a PubSub
                    // stream-down, and nothing else. That signal is missed whenever the stream
                    // ends before the miner subscribes — including the case where selection picks
                    // a channel the directory has not caught up on yet — and Spade accepts
                    // heartbeats for a dark channel without complaint, so nothing downstream
                    // notices either. Left alone a miner sits there for hours earning nothing.
                    //
                    // Gated on the progress clock rather than run on a timer: a crediting stream
                    // reports progress roughly once a minute, so a healthy session never reaches
                    // this and never spends the request. Only a session already failing to earn
                    // pays for the check, which is exactly when the answer is worth having.
                    if streamOverrideLogin == nil,
                       !channel.login.isEmpty,
                       progressStallElapsedSeconds() >= Self.watchLivenessRecheckInterval,
                       runtimeClock.elapsedSeconds(since: lastWatchLivenessCheck) >= Self.watchLivenessRecheckInterval {
                        lastWatchLivenessCheck = runtimeClock.nowNanoseconds()
                        do {
                            if try await apiClient.fetchBroadcastId(channelLogin: channel.login) == nil {
                                let minutes = Int(progressStallElapsedSeconds() / 60)
                                log("\(Self.antiStallLogTag) \(channel.displayName) is offline after \(minutes) min without progress. Switching channel.")
                                recordActivityEvent(
                                    .stallDetected,
                                    "Watched channel went offline unnoticed: \(channel.displayName)"
                                )
                                await noteChannelOffline(login: channel.login)
                                lastSwitchReason = .channelWentOffline
                                lastSwitchAt = Date()
                                shouldSwitchChannel = true
                                break
                            }
                            onOperationalEvent?(.successfulPoll)
                            // A live sighting clears any escalated backoff the fleet had built up
                            // for this login, so it is re-probed at full speed once we leave.
                            await ChannelLivenessCache.shared.recordLive(login: channel.login)
                        } catch {
                            // Inconclusive. Leave the session alone — the stall window below is
                            // the backstop, and switching on a transport error would punish a
                            // channel that is still earning.
                            log("Could not verify live state for \(channel.displayName): \(error.localizedDescription)")
                        }
                    }

                    // TDM PARITY: GQL Fallback Poll
                    // If it's been >60s since last PubSub/Poll and we haven't hit 100%.
                    // Skipped for a watch-only override session — there is no drop to track.
                    if !streamOverrideWatchOnly,
                       runtimeClock.elapsedSeconds(since: lastGqlPoll) >= 60 {
                        lastGqlPoll = runtimeClock.nowNanoseconds()
                        do {
                            if var pending = trial {
                                // A current-session result can be stale or belong to another team.
                                let inventory = await dropsService.getInventoryService()
                                let snapshot = try await inventory.fetchInventory(forceRefresh: true)
                                guard generation == watchGeneration else { break }
                                onOperationalEvent?(.successfulPoll)
                                onOperationalEvent?(.inventoryRefresh)
                                if pending.advanced(in: snapshot) {
                                    trial = nil
                                    emptyCurrentDropPolls = 0
                                } else {
                                    trial = pending
                                    emptyCurrentDropPolls += 1
                                }
                                _ = await acknowledgeInventoryProgress(
                                    snapshot, campaignId: campaign.id, context: "approved channel trial"
                                )
                            } else if let current = try await apiClient.fetchCurrentDrop(channelId: channel.id),
                                      let owner = progressOwner(of: current.dropId), owner.id == campaign.id,
                                      owner.earnableDrops.contains(where: { $0.id == current.dropId }) {
                                guard generation == watchGeneration else { break }
                                emptyCurrentDropPolls = 0
                                let reading = (dropId: current.dropId, minutes: current.currentMinutes)
                                flatProgressPolls = Self.flatProgressPolls(
                                    previous: lastPolledDrop,
                                    current: reading,
                                    count: flatProgressPolls
                                )
                                lastPolledDrop = reading
                                onOperationalEvent?(.successfulPoll)
                                let campaignId = session?.currentCampaignId
                                let observation = DropProgressObservation(
                                    campaignId: campaignId,
                                    dropId: current.dropId,
                                    dropLabel: dropLabel(for: current.dropId, campaignId: campaignId),
                                    currentMinutes: current.currentMinutes,
                                    requiredMinutes: requiredMinutes(for: current.dropId, campaignId: campaignId),
                                    source: .gqlPoll
                                )
                                enqueueMiningEvent(.gqlProgress(observation, generation: generation))
                            } else {
                                let inventoryService = await dropsService.getInventoryService()
                                let snapshot = try await inventoryService.fetchInventory(forceRefresh: true)
                                guard generation == watchGeneration else { break }
                                onOperationalEvent?(.successfulPoll)
                                onOperationalEvent?(.inventoryRefresh)
                                let acknowledged = await acknowledgeInventoryProgress(
                                    snapshot,
                                    campaignId: campaign.id,
                                    context: "current-session fallback"
                                )

                                if acknowledged {
                                    emptyCurrentDropPolls = 0
                                } else {
                                    emptyCurrentDropPolls += 1
                                    if emptyCurrentDropPolls == 1 {
                                        log("Awaiting Twitch drop progress confirmation for \(campaign.name) on \(channel.displayName)")
                                    } else if emptyCurrentDropPolls % 5 == 0 {
                                        log("Warning: Twitch still has not reported an active drop session after \(emptyCurrentDropPolls) progress checks")
                                    }
                                }
                            }
                        } catch {
                            emptyCurrentDropPolls += 1
                            emitIssue(error)
                            log("Could not verify current drop progress: \(error.localizedDescription)")
                        }

                        if Self.shouldAbandonUnverifiedSelection(
                            isUnverified: trial != nil,
                            emptyPolls: emptyCurrentDropPolls
                        ) {
                            let key = Self.unverifiedChannelKey(campaignId: campaign.id, channel: channel)
                            unverifiedChannelCooldownUntil[key] = runtimeClock.deadline(
                                after: Self.unverifiedChannelCooldownInterval
                            )
                            let minutes = Int(Self.unverifiedChannelCooldownInterval / 60)
                            log("Unverified fallback \(channel.displayName) produced no drop confirmation after \(emptyCurrentDropPolls) checks; cooling it down for \(minutes)m and selecting another channel.")
                            recordActivityEvent(
                                .stallDetected,
                                "Unverified channel produced no drop confirmation: \(channel.displayName)"
                            )
                            shouldSwitchChannel = true
                            break
                        }
                    }

                    // Stuck detection (matches TDM logic)
                    // We calculate minutes elapsed since last verified progress (GQL/PubSub)
                    let elapsed = progressStallElapsedSeconds()
                    extraMinutesWatched = Int(elapsed / 60)

                    // While a stream override is active we deliberately stay on the chosen
                    // streamer until they go offline, so progress stalls must not switch channels.
                    if streamOverrideLogin == nil,
                       Self.isProgressStalled(stalledMinutes: extraMinutesWatched, flatProgressPolls: flatProgressPolls) {
                        if extraMinutesWatched < Self.maxExtraMinutes, let flat = lastPolledDrop {
                            log("\(Self.antiStallLogTag) Twitch reported the same \(flat.minutes) minute(s) on \(flatProgressPolls + 1) consecutive checks; treating \(channel.displayName) as stalled after \(extraMinutesWatched) mins.")
                        }
                        // One recovery per run of flat readings; the next run must re-earn it.
                        flatProgressPolls = 0
                        log("\(Self.antiStallLogTag) Progress stalled for \(extraMinutesWatched) mins. Refreshing inventory to check for external claims...")
                        recordActivityEvent(
                            .stallDetected,
                            "No verified progress for \(extraMinutesWatched) min on \(campaign.name)"
                        )

                        // ENHANCEMENT: Force inventory refresh before switching channels
                        // This catches drops claimed on other devices or via Twitch UI
                        do {
                            // Force fresh inventory snapshot fetch (includes benefitIDs)
                            let inventoryService = await dropsService.getInventoryService()
                            let inventoryResult = try await inventoryService.fetchInventoryResult(forceRefresh: true)
                            guard generation == watchGeneration else { break }
                            let freshInventory = inventoryResult.snapshot
                            onOperationalEvent?(.successfulPoll)
                            onOperationalEvent?(.inventoryRefresh)
                            
                            log("\(Self.antiStallLogTag) Inventory refreshed: \(freshInventory.benefitIDs.count) claimed benefits, \(freshInventory.progress.count) in-progress drops")
                            recordActivityEvent(
                                .inventoryRefreshed,
                                "Refreshed inventory: \(freshInventory.benefitIDs.count) claimed, \(freshInventory.progress.count) in progress"
                            )
                            
                            // Which drops the campaign considered unclaimed before the merge.
                            // An external claim — made in the Twitch UI or on another device —
                            // is a drop that leaves this set once the authoritative snapshot is
                            // merged in.
                            let unclaimedBeforeMerge = Set(
                                (allCampaigns.first { $0.id == session?.currentCampaignId }?.drops ?? [])
                                    .filter { !$0.isClaimed }
                                    .map(\.id)
                            )

                            // Merge the authoritative snapshot before making any recovery decision.
                            let progressAcknowledged = await acknowledgeInventoryProgress(
                                freshInventory,
                                campaignId: campaign.id,
                                context: "stall recovery"
                            )

                            // Deliberately a diff across the merge rather than a second reading of
                            // the raw benefit IDs. `DropsService.mergeInventory` refuses to mark a
                            // drop claimed when its benefit ID is shared across tiers of one
                            // campaign — Rainbow Six offers "Esports Pack" at 60, 180 and 360
                            // minutes on one ID — because presence in inventory proves the benefit
                            // was awarded somewhere, never that *this* tier awarded it. A raw
                            // benefit-ID test disagrees with that and reports the unclaimed 360
                            // tier as newly claimed on the strength of the claimed 60. Since the
                            // merge then (correctly) never sets `isClaimed`, the same phantom claim
                            // was rediscovered every window, resetting the stall counter forever:
                            // the recovery below could not run, and miners sat on channels that
                            // credited nothing for hours. Reading the merge's own verdict keeps the
                            // two from ever disagreeing again.
                            let newlyClaimedDrops = Self.newlyClaimedDrops(
                                in: allCampaigns.first { $0.id == session?.currentCampaignId }?.drops ?? [],
                                unclaimedBeforeMerge: unclaimedBeforeMerge
                            )

                            if !newlyClaimedDrops.isEmpty {
                                log("\(Self.antiStallLogTag) \(newlyClaimedDrops.count) drop(s) were claimed externally. Updating local state, resetting stall counter.")
                                for drop in newlyClaimedDrops {
                                    _ = progressEventTracker.markClaimed(
                                        campaignId: campaign.id,
                                        dropId: drop.id,
                                        dropLabel: drop.name
                                    )
                                }
                                extraMinutesWatched = 0 // Reset stall counter
                                resetProgressStallClock()
                                noteCampaignProgress(campaign.id)
                                // Don't switch channel - continue mining remaining drops in campaign
                            } else if progressAcknowledged {
                                log("\(Self.antiStallLogTag) Inventory confirmed new progress during stall recovery. Keeping the current channel.")
                            } else {
                                noteChannelStall(campaignId: campaign.id, channel: channel)
                                log("\(Self.antiStallLogTag) Deprioritising \(channel.displayName) for \(campaign.name) for \(Int(Self.stalledChannelCooldownInterval / 60))m; preferring another eligible stream.")
                                // Genuine stall for this campaign this window — record it so a
                                // campaign that can never earn (nothing left, unlinked, or a
                                // Twitch-side crediting outage) is eventually skipped instead of
                                // being re-selected forever.
                                let stall = Self.registerGenuineStall(
                                    consecutiveStalls: consecutiveStallsByCampaign[campaign.id, default: 0]
                                )
                                consecutiveStallsByCampaign[campaign.id] = stall.updatedCount
                                lastSwitchReason = .stallDetected(minutes: extraMinutesWatched)
                                lastSwitchAt = Date()

                                if let failoverChannel = await selectFailoverChannel(for: campaign, currentChannel: channel) {
                                    log("\(Self.antiStallLogTag) Progress genuinely stalled. Switching to failover streamer @\(failoverChannel.login) for \(campaign.gameName).")
                                    pendingFailoverTarget = PendingFailoverTarget(
                                        campaignId: campaign.id,
                                        streamerLogin: failoverChannel.login
                                    )
                                    shouldSwitchChannel = true
                                } else if stall.reachedThreshold {
                                    // No better channel and it keeps not earning: cool the
                                    // campaign down so candidateCampaigns skips it, letting the
                                    // miner pick other work or go idle instead of looping here.
                                    let minutes = Int(coolDownNonEarningCampaign(campaign.id) / 60)
                                    session?.currentCampaignId = nil
                                    log("\(Self.antiStallLogTag) Campaign \"\(campaign.name)\" stalled \(Self.nonEarningStallThreshold)× with no progress and no external claims; skipping it for \(minutes)m and looking for other work.")
                                    shouldSwitchChannel = true
                                } else {
                                    log("\(Self.antiStallLogTag) Progress genuinely stalled (no external claims detected). Switching channel.")
                                    shouldSwitchChannel = true
                                }
                            }
                        } catch {
                            emitIssue(error)
                            log("\(Self.antiStallLogTag) Warning: Inventory refresh failed: \(error.localizedDescription). Switching channel as fallback.")
                            shouldSwitchChannel = true
                        }
                    }

                    // Periodic campaign re-evaluation: detect if a better campaign becomes available
                    // mid-session (e.g. a priority campaign goes live after we started watching).
                    if streamOverrideLogin == nil,
                       runtimeClock.elapsedSeconds(since: lastCampaignReevaluation) >= Self.campaignReevaluationInterval {
                        lastCampaignReevaluation = runtimeClock.nowNanoseconds()
                        if let fetched = try? await dropsService.fetchCampaigns() {
                            onOperationalEvent?(.successfulPoll)
                            onOperationalEvent?(.campaignRefresh)
                            self.allCampaigns = fetched
                            campaignsAwaitingLinkState = await apiClient.campaignIDsAwaitingLinkState()

                            // If the current campaign no longer exists in the API response,
                            // clear it from session state and rescan immediately.
                            if !fetched.contains(where: { $0.id == campaign.id }) {
                                let warning = Self.abandonedCampaignSummary(
                                    previousCampaignId: campaign.id,
                                    previousCampaign: campaign,
                                    in: fetched,
                                    candidates: candidateCampaigns(
                                        from: fetched,
                                        priorityGames: priorityGames,
                                        excludedGames: excludedGames,
                                        strategy: miningStrategy,
                                        logSummary: false
                                    )
                                ) ?? "Campaign '\(campaign.name)' no longer returned by API — clearing and rescanning."
                                log("Warning: \(warning)")
                                session?.currentCampaignId = nil
                                shouldSwitchChannel = true
                            } else if let bestCampaign = candidateCampaigns(
                                from: fetched,
                                priorityGames: priorityGames,
                                excludedGames: excludedGames,
                                strategy: miningStrategy
                            ).first, bestCampaign.id != campaign.id {
                                // Only abandon a working session for a higher-ranked campaign we
                                // can actually mine right now. Verify reachability with a targeted
                                // probe rather than trusting the end-date ranking:
                                //  - A campaign that ranks higher only by end date but has no live
                                //    channel must not preempt us (this was the 5-minute thrash).
                                //  - A restricted esports campaign (e.g. OWCS on ow_esports) is
                                //    only mineable during its scarce live windows, so when a match
                                //    goes live mid-session we DO want to grab it — even though the
                                //    stream we're on (e.g. Reign of Talon) is broadly available.
                                let sameGameCampaigns = Self.sameGameCampaigns(matching: bestCampaign, in: fetched)
                                if await selectBestChannel(
                                    forGameCandidates: [bestCampaign],
                                    knownSameGameCampaigns: sameGameCampaigns,
                                    probeOnly: true
                                ) != nil {
                                    let eligibleIDs = fetched.first { $0.id == campaign.id }?.earnableDrops.map(\.id) ?? []
                                    let remainingOnActiveDrop = progressEventTracker.remainingMinutesToNextClaim(
                                        campaignId: campaign.id, eligibleIDs: Set(eligibleIDs)
                                    )
                                    if Self.shouldDeferPreemption(
                                        remainingMinutesOnActiveDrop: remainingOnActiveDrop,
                                        preemptorEndDate: bestCampaign.endDate
                                    ) {
                                        log("Higher-ranked campaign \(bestCampaign.name) (\(bestCampaign.gameName)) is live, but the current drop is \(remainingOnActiveDrop ?? 0) minute(s) from completing — finishing it before switching.")
                                    } else {
                                        log("Higher-ranked campaign \(bestCampaign.name) (\(bestCampaign.gameName)) is live now. Switching from \(campaign.name).")
                                        shouldSwitchChannel = true
                                    }
                                } else {
                                    let notice = "\(bestCampaign.id)|\(campaign.id)"
                                    if lastUnreachablePreemptorNotice != notice {
                                        lastUnreachablePreemptorNotice = notice
                                        log("Higher-ranked campaign \(bestCampaign.name) (\(bestCampaign.gameName)) has no live channel right now; staying on \(campaign.name). Re-checking every 5 minutes without repeating this.")
                                    }
                                }
                            }
                        }
                    }

                    // Conditional claim polling: every ~2 minutes while actively
                    // mining, or on the next tick once a drop has turned claimable.
                    // If claiming or inventory sync removes the current campaign
                    // from the mineable set, rescan now.
                    let claimNow = pendingClaimableDrop
                    if claimNow || runtimeClock.elapsedSeconds(since: lastClaimCheck) >= claimCheckSeconds {
                        pendingClaimableDrop = false
                        lastClaimCheck = runtimeClock.nowNanoseconds()
                        let campaignBeforeClaimSync = session?.currentCampaignId.flatMap { id in
                            allCampaigns.first(where: { $0.id == id })
                        }
                        _ = await claimReadyDrops(forceInventoryRefresh: claimNow)
                        if streamOverrideLogin == nil, let currentCampaignId = session?.currentCampaignId {
                            let claimSyncCandidates = candidateCampaigns(
                                from: allCampaigns,
                                priorityGames: priorityGames,
                                excludedGames: excludedGames,
                                strategy: miningStrategy,
                                logSummary: false
                            )
                            let currentStillMineable = claimSyncCandidates.contains { $0.id == currentCampaignId }

                            if !currentStillMineable {
                                if let abandoned = Self.abandonedCampaignSummary(
                                    previousCampaignId: currentCampaignId,
                                    previousCampaign: campaignBeforeClaimSync,
                                    in: allCampaigns,
                                    candidates: claimSyncCandidates
                                ) {
                                    log("Warning: \(abandoned)")
                                } else {
                                    log("Current campaign is no longer mineable after claim sync. Switching target.")
                                }
                                // Clear it like the other exits do, or the next refresh still sees
                                // it as the worked campaign and repeats the warning above.
                                session?.currentCampaignId = nil
                                shouldSwitchChannel = true
                            }
                        }
                    }
                }

                // Update session stats
                let watchTime = await watchSessionManager.totalWatchTime
                session?.totalWatchTime += watchTime
                await cleanupActiveWatchSession(clearTarget: shouldSwitchChannel)

            } catch is CancellationError {
                await cleanupActiveWatchSession(clearTarget: true)
                break
            } catch let error as TwitchMinerError {
                await cleanupActiveWatchSession(clearTarget: true)
                emitIssue(error)
                handleError(error)
                if Self.requiresManualReauthentication(error) {
                    await pauseForManualReauthentication()
                    return
                }
                if case .integrityRejected = error, browserGeneration != nil {
                    await waitForIntegrityRetry(generation: browserGeneration)
                    continue
                }
                do {
                    try await runtimeClock.sleep(nanoseconds: campaignCheckInterval)
                } catch {
                    break
                }
            } catch {
                if Task.isCancelled {
                    await cleanupActiveWatchSession(clearTarget: true)
                    break
                }
                await cleanupActiveWatchSession(clearTarget: true)
                emitIssue(error)
                handleError(.unknown(error.localizedDescription))
                do {
                    try await runtimeClock.sleep(nanoseconds: campaignCheckInterval)
                } catch {
                    break
                }
            }
        }
    }

    /// Keep the normal retry deadline if renewal fails. Cancelling just the delay
    /// lets the same worker retry immediately, while stopping cancels both.
    private func waitForIntegrityRetry(generation: Int?) async {
        // The session may already have changed during the request or watch cleanup.
        guard generation == appliedBrowserGeneration, !Task.isCancelled else { return }
        let delay = Task<Void, Never> { [runtimeClock, campaignCheckInterval] in
            try? await runtimeClock.sleep(nanoseconds: campaignCheckInterval)
        }
        integrityRetryDelay = delay
        let deadline = Date().addingTimeInterval(TimeInterval(campaignCheckInterval) / 1_000_000_000)
        onOperationalEvent?(.integrityRetryAt(deadline))
        defer {
            if integrityRetryDelay == delay {
                integrityRetryDelay = nil
                onOperationalEvent?(.integrityRetryAt(nil))
            }
        }
        await withTaskCancellationHandler {
            await delay.value
        } onCancel: {
            delay.cancel()
        }
    }
}

/// Keep the watch baseline independent of updates arriving through PubSub.
struct DropTrial {
    private let campaign: Campaign
    private var minutes: [String: Int] = [:]

    init(campaign: Campaign, baseline: InventorySnapshot?) {
        self.campaign = campaign
        // Without a fresh baseline the first reading only establishes a starting point.
        if let baseline { _ = advanced(in: baseline) }
    }

    mutating func advanced(in snapshot: InventorySnapshot) -> Bool {
        guard campaign.isTimeActive else { return false }
        let eligible = Set(campaign.earnableDrops.filter {
            !$0.isSubscriptionRequired && $0.requiredMinutes > 0
        }.map(\.id))
        let baseline = minutes
        var advanced = false
        for row in snapshot.progress where row.campaignId == campaign.id && eligible.contains(row.dropId) {
            if let previous = baseline[row.dropId], row.currentMinutes > previous { advanced = true }
            minutes[row.dropId] = max(minutes[row.dropId] ?? 0, row.currentMinutes)
        }
        return advanced
    }
}

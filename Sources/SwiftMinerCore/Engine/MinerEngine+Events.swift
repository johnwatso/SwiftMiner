import AsyncAlgorithms
import Foundation

// The ordered consumer for real-time drop events, and the periodic maintenance task.
//
// Every event flows through one consumer on purpose: each callback used to spawn its own
// unstructured task, so two events for the same drop could interleave a read-modify-write and
// double-acknowledge or apply out of order.
//
// Split out of MinerEngine.swift, which had grown past the point where one file could be read.

extension MinerEngine {
    // MARK: - Event Handlers

    func handleDropProgress(_ event: DropProgressEvent) async {
        let campaignId = session?.currentCampaignId
        let observation = DropProgressObservation(
            campaignId: campaignId,
            dropId: event.dropId,
            dropLabel: dropLabel(for: event.dropId, campaignId: campaignId),
            currentMinutes: event.currentMinutes,
            requiredMinutes: event.requiredMinutes,
            source: .pubSub
        )
        let result = observeDropProgress(observation)
        tracePubSub(
            "drop-progress drop=\(event.dropId) rawCurrent=\(event.currentMinutes) parsedCurrent=\(event.currentMinutes) " +
            "previous=\(result.previousMinutes.map(String.init) ?? "nil") transition=\(result.transition.traceDescription)"
        )

        guard result.shouldAcknowledgeServerProgress else {
            return
        }

        if let message = formatProgressTransition(result.transition) {
            log(message)
        }

        // Reset local estimation only when server progress actually advanced.
        extraMinutesWatched = 0
        resetProgressStallClock()
        noteCampaignProgress(campaignId)

        await refreshCampaignProgress(
            campaignId: campaignId,
            context: "PubSub progress"
        )
    }

    /// Applies a current-session GQL sample on the same ordered consumer as PubSub. The network
    /// request that obtained it may run concurrently with watching, but the stateful observation
    /// and campaign-wide refresh must not.
    func handleGQLProgress(_ observation: DropProgressObservation) async {
        let result = observeDropProgress(observation)
        traceGQL(
            "DropCurrentSessionContext drop=\(observation.dropId) parsedCurrent=\(observation.currentMinutes) " +
            "previous=\(result.previousMinutes.map(String.init) ?? "nil") transition=\(result.transition.traceDescription)"
        )

        guard result.shouldAcknowledgeServerProgress else { return }

        if let message = formatProgressTransition(result.transition) {
            log(message)
        }

        extraMinutesWatched = 0
        resetProgressStallClock()
        noteCampaignProgress(observation.campaignId)
        await refreshCampaignProgress(
            campaignId: observation.campaignId,
            context: "current-session progress"
        )
    }

    func handleDropClaim(_ event: DropClaimEvent) async {
        configureClaimHistory()
        let campaign = allCampaigns.first { $0.drops.contains { $0.id == event.dropId } }
        let campaignId = campaign?.id ?? session?.currentCampaignId
        log("Drop claim event received: dropInstanceId=\(event.dropInstanceId)")

        guard !isLikelyInternalTestDropEvent(dropId: event.dropId, campaignId: campaignId) else {
            log("Skipped auto-claim for internal/test drop event: \(event.dropId)")
            return
        }
        repeatClaimGuard.allowRetryAfterLinking(event.dropInstanceId, accountConnected: campaign?.isAccountConnected)
        guard repeatClaimGuard.beginClaim(event.dropInstanceId) else { return }
        defer { repeatClaimGuard.endClaim(event.dropInstanceId) }

        do {
            let response = try await apiClient.claimDrop(
                dropInstanceId: event.dropInstanceId,
                dropId: event.dropId
            )
            if ClaimService.successfulClaimStatuses.contains(response.status.uppercased()) {
                let drop = campaign?.drops.first { $0.id == event.dropId }
                let progress = Progress(
                    id: event.dropInstanceId,
                    dropId: event.dropId,
                    dropName: dropLabel(for: event.dropId, campaignId: campaignId),
                    campaignId: campaignId ?? "",
                    currentMinutes: drop?.requiredMinutes ?? 0,
                    requiredMinutes: drop?.requiredMinutes ?? 0
                )
                repeatClaimGuard.recordAcceptedClaim(
                    event.dropInstanceId, progress: progress, accountConnected: campaign?.isAccountConnected
                )
                log("Claim accepted from PubSub: \(event.dropInstanceId); awaiting inventory confirmation")
                let inventoryService = await dropsService.getInventoryService()
                let snapshot = try await inventoryService.fetchInventory(forceRefresh: true)
                syncCampaigns(with: snapshot)
                await confirmPendingClaims(in: snapshot)
            } else {
                log("Warning: Drop claim returned status: \(response.status)")
            }
        } catch {
            log("Failed to auto-claim drop: \(error.localizedDescription)")
        }
    }

    func handleStreamDown(_ channelId: String) async {
        log("Stream went down: \(channelId)")

        // Check if we're watching this channel
        if session?.currentChannelId == channelId {
            log("Current channel went offline, will switch...")
            lastSwitchReason = .channelWentOffline
            lastSwitchAt = Date()
            shouldSwitchChannel = true

            // Publish the sighting before re-selecting. The game directory lags a stream ending
            // by seconds to minutes, and the campaign-activity check that follows it reads a
            // cache, so nothing else in selection knows this channel just went dark: a miner
            // could — and did — re-pick the channel it had left four seconds earlier and then
            // heartbeat it for hours. Recording it here makes the very next selection skip it,
            // for every miner at once.
            await noteChannelOffline(login: currentChannelLogin)

            // Stop current watch session
            await cleanupActiveWatchSession(clearTarget: false)
        }
    }

    /// Records a first-hand offline sighting of `login` in the fleet-wide liveness cache.
    ///
    /// Deliberately the same store the ACL probe writes to, so one miner seeing a stream end
    /// spares the other four from selecting it. The cache only ever holds *offline* results and
    /// expires them inside `aclProbeInterval`, so a mistaken sighting costs at most one probe
    /// interval and can never strand a channel that is actually live.
    func noteChannelOffline(login: String?) async {
        guard let login, !login.isEmpty else { return }
        await ChannelLivenessCache.shared.recordOffline(login: login)
    }

    func handleWatchSessionError(_ error: TwitchMinerError) async {
        log("Watch session warning: \(error.localizedDescription)")
        let (category, detail) = Self.classifyIssue(error)
        onOperationalEvent?(.issueDetected(category: category, detail: detail))

        if case .watchSessionFailed(let message) = error,
           message.hasPrefix("Repeated heartbeat delivery failure") {
            shouldSwitchChannel = true
        }
    }

    func emitIssue(_ error: Error) {
        let (category, detail) = Self.classifyIssue(error)
        recordActivityEvent(.error, detail)
        onOperationalEvent?(.issueDetected(category: category, detail: detail))
    }

    /// Subscribes to real-time drop/stream events for the current channel.
    ///
    /// PubSub is connected at miner startup and on auth refresh, but nothing
    /// else re-establishes it: if that socket drops (or its initial connect
    /// failed) the miner would spend the rest of the session blind to real-time
    /// progress, relying on polling only. So if subscribing fails, attempt one
    /// reconnect and retry before giving up for this cycle.
    func startDropEventsWatching(userId: String, channelId: String) async {
        do {
            try await dropEventsService.startWatching(userId: userId, channelId: channelId)
            noteRealtimeEvents(connected: true)
            log("PubSub watching started for user:\(userId) channel:\(channelId)")
            return
        } catch {
            log("[Realtime] Retry: drop-event subscription interrupted: \(error.localizedDescription). Reconnecting PubSub…")
        }

        do {
            try await pubSubClient.connect()
            try await dropEventsService.startWatching(userId: userId, channelId: channelId)
            noteRealtimeEvents(connected: true)
            log("PubSub reconnected; watching started for user:\(userId) channel:\(channelId)")
        } catch {
            noteRealtimeEvents(connected: false, detail: error.localizedDescription)
            log("[Realtime] Polling: reconnect unavailable: \(error.localizedDescription). Continuing with polling-only progress detection this cycle.")
        }
    }

    func handleWatchHeartbeatSent(_ session: WatchSession) async {
        if let transport = session.lastHeartbeatTransport {
            log("Watch heartbeat sent for \(session.channelName) via \(transport)")
        } else {
            log("Watch heartbeat sent for \(session.channelName)")
        }
        onOperationalEvent?(.heartbeat)
    }

    /// Waits out the gap between scans, waking early when there is a reason to.
    ///
    /// Expressed as a timer sequence over the engine's injectable clock rather than a hand-rolled
    /// loop of sleeps and modulo arithmetic, so cancellation propagates at the await point and
    /// the cadence is stated once. `RuntimeClock` conforms to `Clock`, which keeps the reliability
    /// tests in control of time here instead of waiting in real seconds.
    ///
    /// Restricted (ACL) campaigns — esports drops, typically — have approved channels the public
    /// directory never lists, and they go live for short windows. Re-probing them every
    /// `aclProbeInterval` means a broadcast starting mid-wait is picked up promptly instead of
    /// losing up to a full `campaignCheckInterval`.
    func waitForNextScan(restrictedCandidates: [Campaign]) async {
        // Twitch pushes stream-up on these channels. Listening for the wait means a match
        // starting is known in seconds rather than on the next probe — and it still works
        // when the liveness query is failing, because nothing has to be asked.
        await startMonitoringRestrictedChannels(in: restrictedCandidates)

        let tick = Duration.seconds(10)
        let totalTicks = max(1, Int(campaignCheckInterval / (10 * 1_000_000_000)))
        let ticksPerACLProbe = max(1, Int(Self.aclProbeInterval / 10))

        var elapsedTicks = 0
        let timer = AsyncTimerSequence(interval: tick, clock: runtimeClock)

        for await _ in timer {
            if Task.isCancelled || shouldRescanCampaigns { break }

            elapsedTicks += 1
            if elapsedTicks >= totalTicks { break }

            guard !restrictedCandidates.isEmpty,
                  elapsedTicks % ticksPerACLProbe == 0 else { continue }

            if await anyApprovedChannelEligible(in: restrictedCandidates) {
                log("An approved channel is live with a restricted campaign active — re-checking immediately.")
                break
            }
        }
    }

    /// Subscribes to stream state for the approved channels of the restricted campaigns
    /// being waited on, most urgent first.
    ///
    /// The connection carries a topic budget shared with the drop and watch subscriptions,
    /// so the campaigns closest to ending are subscribed first: those are the windows that
    /// cannot be caught later.
    func startMonitoringRestrictedChannels(in candidates: [Campaign]) async {
        guard !candidates.isEmpty else {
            await stopMonitoringRestrictedChannels()
            return
        }

        var channelIds: [String] = []
        var seen = Set<String>()
        for campaign in candidates.sorted(by: { $0.endDate < $1.endDate }) {
            for channel in campaign.channels where !channel.id.isEmpty {
                guard seen.insert(channel.id).inserted else { continue }
                channelIds.append(channel.id)
            }
        }
        guard !channelIds.isEmpty else {
            await stopMonitoringRestrictedChannels()
            return
        }

        let batch = Self.rotatingRestrictedChannelMonitoringBatch(
            from: channelIds,
            limit: Self.monitoredRestrictedChannelLimit,
            offset: restrictedChannelMonitoringOffset
        )
        restrictedChannelMonitoringOffset = batch.nextOffset

        let desiredChannelIDs = Set(batch.channelIds)
        if desiredChannelIDs == monitoredRestrictedChannelIds {
            return
        }

        // Keep an unchanged monitoring set across idle scans. Repeatedly sending UNLISTEN then
        // LISTEN for the same channels churned Twitch's legacy socket and created avoidable
        // reconnects. A changed/rotated batch is replaced explicitly so the topic budget stays
        // bounded.
        if !monitoredRestrictedChannelIds.isEmpty {
            await stopMonitoringRestrictedChannels()
        }

        do {
            let monitored = try await dropEventsService.startMonitoringChannels(
                batch.channelIds,
                limit: batch.channelIds.count
            )
            noteRealtimeEvents(connected: true)
            reportRestrictedChannelMonitoring(monitored: monitored, requested: channelIds.count)
            return
        } catch {
            // A waiting miner is the one that most needs this signal and is least able to get
            // it back by itself: `startDropEventsWatching` is the only other path that
            // reconnects, and it runs when a watch session starts. A miner waiting for an
            // approved channel to go live has no watch session, so without a reconnect here a
            // dropped socket leaves it blind to stream-up push for the rest of the session.
            log(
                "[Realtime] Retry: approved-channel subscription interrupted: "
                + "\(error.localizedDescription). Reconnecting PubSub…"
            )
        }

        do {
            try await pubSubClient.connect()
            let monitored = try await dropEventsService.startMonitoringChannels(
                batch.channelIds,
                limit: batch.channelIds.count
            )
            noteRealtimeEvents(connected: true)
            reportRestrictedChannelMonitoring(monitored: monitored, requested: channelIds.count)
        } catch {
            noteRealtimeEvents(connected: false, detail: error.localizedDescription)
            // Losing the push signal costs promptness, not correctness: the 60s probe still
            // runs, so the wait carries on rather than failing.
            log(
                "[Realtime] Polling: reconnect unavailable: \(error.localizedDescription). "
                + "Falling back to polling for approved-channel stream-up this wait."
            )
        }
    }

    /// Records which approved channels ended up covered by push, and says so when the topic
    /// budget meant that was fewer than were asked for.
    private func reportRestrictedChannelMonitoring(monitored: [String], requested: Int) {
        monitoredRestrictedChannelIds.formUnion(monitored)
        guard !monitored.isEmpty else { return }
        if requested > monitored.count {
            log(
                "[ChannelSelect]   Listening for stream-up on \(monitored.count) of "
                + "\(requested) approved channel(s) this wait; overflow coverage rotates."
            )
        } else {
            log("[ChannelSelect]   Listening for stream-up on \(monitored.count) approved channel(s) while waiting.")
        }
    }

    /// Keeps the channels from the campaigns ending soonest continuously covered and rotates
    /// the remaining PubSub budget through overflow. Polling still checks every campaign, but
    /// no approved channel is permanently excluded from push detection when GQL is unhealthy.
    static func rotatingRestrictedChannelMonitoringBatch(
        from channelIds: [String],
        limit: Int,
        offset: Int
    ) -> (channelIds: [String], nextOffset: Int) {
        guard !channelIds.isEmpty, limit > 0 else { return ([], 0) }
        guard channelIds.count > limit else { return (channelIds, 0) }

        let pinnedCount = min(channelIds.count, limit / 2)
        let pinned = Array(channelIds.prefix(pinnedCount))
        let overflow = Array(channelIds.dropFirst(pinnedCount))
        let rotatingCapacity = max(1, limit - pinned.count)
        let normalizedOffset = ((offset % overflow.count) + overflow.count) % overflow.count
        let rotating = (0..<min(rotatingCapacity, overflow.count)).map { step in
            overflow[(normalizedOffset + step) % overflow.count]
        }
        let nextOffset = (normalizedOffset + rotating.count) % overflow.count
        return (pinned + rotating, nextOffset)
    }

    func stopMonitoringRestrictedChannels(keeping keptChannelId: String? = nil) async {
        monitoredRestrictedChannelIds.removeAll()
        do {
            try await dropEventsService.stopMonitoringChannels(except: keptChannelId)
        } catch {
            log("[ChannelSelect]   Could not stop listening for approved-channel stream-up: \(error.localizedDescription)")
        }
    }

    func cleanupActiveWatchSession(clearTarget: Bool) async {
        let channelId = session?.currentChannelId

        await watchSessionManager.stopWatching()
        endActiveWatchActivity()
        if let channelId, !channelId.isEmpty {
            try? await dropEventsService.stopWatchingChannel(channelId)
        }

        if clearTarget {
            session?.currentCampaignId = nil
            session?.currentChannelId = nil
            currentChannelName = nil
            currentChannelId = nil
            currentChannelLogin = nil
        }
    }

    func beginActiveWatchActivity(for channel: Channel) {
        guard activeWatchActivity == nil else { return }
        activeWatchActivity = ProcessInfo.processInfo.beginActivity(
            options: .userInitiatedAllowingIdleSystemSleep,
            reason: "Mining Twitch Drops on \(channel.displayName)"
        )
    }

    func endActiveWatchActivity() {
        guard let activeWatchActivity else { return }
        ProcessInfo.processInfo.endActivity(activeWatchActivity)
        self.activeWatchActivity = nil
    }
    
    // MARK: - Maintenance Loop

    func startMaintenanceLoop() {
        maintenanceTask?.cancel()
        let maintenanceLifetime = RuntimeLifecycleDiagnostics.shared.track(.maintenance)
        maintenanceTask = Task { [weak self] in
            defer { maintenanceLifetime.finish() }
            while !Task.isCancelled {
                // Wait for 30 minutes
                do {
                    try await RuntimeClock.continuous.sleep(nanoseconds: 30 * 60 * 1_000_000_000)
                } catch {
                    break
                }
                if Task.isCancelled { break }
                
                guard let self = self else { break }
                await self.performMaintenance()
            }
        }
    }

    private func performMaintenance() async {
        log("Running background maintenance task...")
        do {
            // 1. Validate / Refresh token
            // authService.refreshTokenIfNeeded() is safe to call even if token is valid
            let token = try await authService.refreshTokenIfNeeded()
            
            // 2. Ensure API Client is in sync
            await apiClient.updateAccessToken(token)
            
            log("Maintenance: Token validated/refreshed")
            onOperationalEvent?(.authRefreshed)
            
            // 3. Check for major campaign updates (TDM parity)
            // If we've been running for a long time, it's good to force a full inventory refresh
            // every few maintenance cycles. For now, we rely on the 5m loop in runMiningLoop.
            
        } catch {
            log("Maintenance task warning: \(error.localizedDescription)")
        }
    }
}

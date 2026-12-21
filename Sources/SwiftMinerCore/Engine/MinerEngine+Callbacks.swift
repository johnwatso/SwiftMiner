import Foundation

// Setters for the engine's callbacks. The engine reports outwards entirely through these, so
// they are collected here rather than interleaved with the logic that fires them.
//
// Split out of MinerEngine.swift, which had grown past the point where one file could be read.

extension MinerEngine {
    // MARK: - Callback Setters

    public func setStatusChangeHandler(_ handler: (@Sendable (SessionStatus) -> Void)?) {
        self.onStatusChange = handler
    }

    public func setCampaignUpdateHandler(_ handler: (@Sendable ([Campaign]) -> Void)?) {
        self.onCampaignUpdate = handler
    }

    public func setProgressUpdateHandler(_ handler: (@Sendable (OverallProgress) -> Void)?) {
        self.onProgressUpdate = handler
    }

    public func setEarnedProgressHandler(_ handler: (@Sendable (Int) -> Void)?) {
        self.onEarnedProgress = handler
    }

    public func setOperationalEventHandler(_ handler: (@Sendable (OperationalEvent) -> Void)?) {
        self.onOperationalEvent = handler
    }

    public func setLinkWarningHandler(_ handler: (@Sendable (String) -> Void)?) {
        self.onLinkWarning = handler
    }

    public func setStreamOverrideChangeHandler(_ handler: (@Sendable (String?) -> Void)?) {
        self.onStreamOverrideChange = handler
    }

    public func setGameChannelAvailabilityHandler(_ handler: (@Sendable (GameChannelAvailability) -> Void)?) {
        self.onGameChannelAvailability = handler
    }

    /// Update mining preferences (priority/excluded games)
    public func updateMiningPreferences(
        priorityGames: [String],
        excludedGames: [String],
        enableBadgesEmotes: Bool = false,
        showClaimNotifications: Bool = false,
        avoidDuplicateStreams: Bool = false,
        prioritiseFollowedStreamers: Bool = false,
        failoverStreamers: [GameFailoverStreamer] = [],
        ignoredAccountLinkWarningGames: [String] = []
    ) async {
        self.priorityGames = priorityGames
        await apiClient.setCampaignDiscoveryGames(PriorityGameMatcher(priorityGames).discoveryGames)
        self.excludedGames = excludedGames
        self.enableBadgesEmotes = enableBadgesEmotes
        self.showClaimNotifications = showClaimNotifications
        self.avoidDuplicateStreams = avoidDuplicateStreams
        self.prioritiseFollowedStreamers = prioritiseFollowedStreamers
        self.failoverStreamers = failoverStreamers
        updateAccountLinkWarningPreference(games: ignoredAccountLinkWarningGames)
        
        // Configure notification service if enabled
        if showClaimNotifications && notificationService == nil {
            self.notificationService = NotificationService()
        }
        
        // Awaited rather than detached: two preference saves in quick succession could otherwise
        // deliver their `configure` calls out of order and leave the service on the older setting.
        await notificationService?.configure(enabled: showClaimNotifications)
    }

    /// Update the prioritised games list.
    public func updatePriorityGames(_ priorityGames: [String]) {
        self.priorityGames = priorityGames
        let apiClient = self.apiClient
        Task { await apiClient.setCampaignDiscoveryGames(PriorityGameMatcher(priorityGames).discoveryGames) }
        // Waking the engine might be desired, but periodic refresh will handle it too.
    }

    /// Update followed-streamer channel ranking without restarting the engine.
    public func updateFollowedStreamerPriority(enabled: Bool) {
        self.prioritiseFollowedStreamers = enabled
        shouldRescanCampaigns = true
    }

    public func updateFailoverStreamers(_ streamers: [GameFailoverStreamer]) {
        self.failoverStreamers = streamers
        failoverCooldowns = failoverCooldowns.filter { $0.value > Date() }
        shouldRescanCampaigns = true
    }

    public func setStreamOverride(login: String?) {
        let normalized = Self.normalizedStreamOverrideLogin(login)
        guard normalized != streamOverrideLogin else { return }
        streamOverrideLogin = normalized
        streamOverrideWatchOnly = false
        onStreamOverrideChange?(normalized)
        log(normalized.map { "Stream override set to @\($0)" } ?? "Stream override cleared")
        shouldSwitchChannel = true
        shouldRescanCampaigns = true
    }

    /// Update which games should have account-link warnings suppressed for this miner.
    /// - Parameter games: Array of game names or IDs, or ["all"] for global suppression.
    public func updateAccountLinkWarningPreference(games: [String]) {
        ignoredAccountLinkWarningGames = Set(games.map { $0.lowercased() })
        // History uses names, while a pause usually arrives as a Twitch game ID.
        // Forget only the muted games so expiry can warn again during a continuous block.
        if ignoredAccountLinkWarningGames.contains("all") {
            warnedUnlinkedPriorityGames.removeAll()
        } else {
            warnedUnlinkedPriorityGames.subtract(ignoredAccountLinkWarningGames)
            for campaign in allCampaigns where isLinkWarningMuted(for: campaign) {
                warnedUnlinkedPriorityGames.remove(campaign.gameName.lowercased())
            }
        }
    }

    /// Update notification preference
    public func updateNotificationPreference(enabled: Bool) async {
        self.showClaimNotifications = enabled
        
        if enabled && notificationService == nil {
            self.notificationService = NotificationService()
        }
        
        await notificationService?.configure(enabled: enabled)
    }

    /// Update mining strategy
    public func updateMiningStrategy(_ strategy: MiningStrategy) {
        self.miningStrategy = strategy
    }

    public func setChannelAssignmentReservationProvider(
        _ provider: (
            @Sendable (_ campaignId: String, _ rankedChannelIds: [String], _ viableChannelCount: Int) async -> String?
        )?
    ) {
        channelAssignmentReservationProvider = provider
    }

    public func setDropClaimedHandler(_ handler: (@Sendable (Drop) -> Void)?) {
        self.onDropClaimed = handler
    }
    
    public func setErrorHandler(_ handler: (@Sendable (TwitchMinerError) -> Void)?) {
        self.onError = handler
    }
    
    public func setLogMessageHandler(_ handler: (@Sendable (String) -> Void)?) {
        self.onLogMessage = handler
    }

    /// Drops every outward callback, so a discarded engine stops reporting and releases whatever
    /// its handlers captured. Call after `stop()`, which still reports the worker stopping.
    func clearCallbacks() {
        onStatusChange = nil
        onCampaignUpdate = nil
        onProgressUpdate = nil
        onEarnedProgress = nil
        onDropClaimed = nil
        onError = nil
        onLogMessage = nil
        onOperationalEvent = nil
        onLinkWarning = nil
        onStreamOverrideChange = nil
        onGameChannelAvailability = nil
        channelAssignmentReservationProvider = nil
    }

    /// Enable/disable debug trace mode.
    /// When enabled, `[GraphQL]`, `[PubSub]`, `[Spade]`, `[Claim]` lines
    /// are forwarded to the same `onLogMessage` callback.
    public func setDebugTraceEnabled(_ enabled: Bool) async {
        await DebugTrace.shared.setHandler(enabled ? onLogMessage : nil)
        if enabled {
            await DebugTrace.shared.enable()
        } else {
            await DebugTrace.shared.disable()
        }
    }
}

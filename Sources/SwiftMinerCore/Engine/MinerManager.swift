import Foundation

/// Manages multiple MinerEngine instances for multi-account mining.
/// Each account gets its own isolated engine with separate state.
@MainActor
@Observable
public final class MinerManager {
    
    // MARK: - Types

    public enum AccountError: LocalizedError, Equatable {
        case duplicateAccount(username: String)
        case reauthenticationAccountMismatch(expectedUsername: String, actualUsername: String)

        public var errorDescription: String? {
            switch self {
            case .duplicateAccount(let username):
                return "\(username) is already added to SwiftMiner."
            case .reauthenticationAccountMismatch(let expectedUsername, let actualUsername):
                return "Reconnect \(expectedUsername)'s Twitch account, not \(actualUsername)'s."
            }
        }
    }
    
    #if DEBUG
    /// Synthetic campaign blockers used only by the Developer menu to exercise
    /// the user-facing badge and attention panel without changing a real account.
    public enum DebugAttention: Equatable, Sendable {
        case accountLink(gameName: String)
        case subscriptionRequired
    }
    #endif

    /// Represents a managed miner instance
    public struct ManagedMiner: Identifiable, Sendable {
        public let id: String
        public let accountId: String
        public let username: String
        public var nickname: String?
        public var ownerDiscordId: String?
        public var status: MinerStatus
        public var needsAuth: Bool
        public var currentCampaign: String?
        public var currentCampaignId: String?
        public var streamOverrideLogin: String?
        public var allCampaigns: [Campaign] = []
        /// Campaigns in `allCampaigns` whose game link Twitch hasn't reported to this sign-in.
        public var unreportedLinkCampaignIDs: Set<String> = []
        /// Latest account-specific eligible-channel checks, keyed by normalized game name.
        /// The engine checks games as it reaches them during campaign selection; absence means
        /// "not checked yet", not "no channels live".
        public var gameChannelAvailability: [String: GameChannelAvailability] = [:]
        /// True while `allCampaigns` holds disk-cached data seeded at launch rather
        /// than a live fetch. Lets the UI render immediately without treating stale
        /// campaigns as grounds for nagging the user (see `MinerAttention`). Cleared
        /// the first time the engine pushes a real fetch.
        public var campaignsAreProvisional: Bool = false
        public var dropsClaimed: Int
        public var isRunning: Bool
        public var priorityGames: [String]
        public var lastEventAt: Date?
        public var lastSuccessfulPollAt: Date?
        public var lastCampaignRefreshAt: Date?
        /// When this miner last banked verified drop progress. `nil` until it earns anything.
        public var lastDropProgressAt: Date?
        /// When an idle miner will next look for work, while it is waiting. `nil` whenever it
        /// is not in that wait. Idle with nothing eligible is the common state now, and it
        /// publishes nothing for minutes at a time, so this is what lets the UI say the miner
        /// is waiting rather than leaving a frozen row the user has to poke to trust.
        public var nextCampaignCheckAt: Date?
        /// Fallback scan while waiting for a rejected Twitch security check to renew.
        public var integrityRetryAt: Date?
        /// When the current worker started. Survives the routine status churn of mining.
        public var workerStartedAt: Date?
        /// When the miner last left a status with nothing to watch (see
        /// `MinerStatus.hasNothingToWatch`). Stamped by the manager on that transition, and one
        /// of the anchors of `earningReferenceDate`.
        public var awaitingWorkEndedAt: Date?
        public var workerState: MinerWorkerState = .idle
        public var workerTaskID: String?
        public var isHealthy: Bool = true
        public var isStalled: Bool = false
        public var isOperator: Bool = false
#if DEBUG
        public var debugAttention: DebugAttention?
#endif
        
        /// Whether Twitch has said this campaign's game isn't linked. Every link reminder asks
        /// this instead of `isAccountConnected`, where `false` can also mean "not reported".
        public func needsAccountLink(_ campaign: Campaign) -> Bool {
            !campaign.isAccountConnected && !unreportedLinkCampaignIDs.contains(campaign.id)
        }

        /// Resolved "Primary State" for the user-facing activity UI (Phase 4).
        @MainActor
        public var primaryState: PrimaryState {
            PrimaryStateResolver.resolve(for: self)
        }

        /// Per-miner, per-game state breakdown (Phase: MinerGameState refactor).
        @MainActor
        public var gameStates: [MinerGameState] {
            MinerManager.evaluateGameStates(for: self, priorityGames: priorityGames)
        }

        /// The resolved primary state from the per-game list (Phase: MinerGameState refactor).
        @MainActor
        public var resolvedPrimaryState: ResolvedPrimaryState? {
            let states = gameStates
            guard !states.isEmpty else { return nil }
            return ResolvedPrimaryState(gameStates: states)
        }

        /// True when the miner is in an active work state but supervisor liveness has gone quiet.
        /// Refreshing, idle, blocked, and auth states already communicate a clearer user-facing reason.
        public var showsNoRecentActivityAttention: Bool {
            guard isRunning,
                  !needsAuth,
                  !isHealthy,
                  !isStalled,
                  !workerState.isRecovering else {
                return false
            }

            switch status {
            case .watching, .claiming:
                return true
            case .idle,
                 .authenticating,
                 .fetchingCampaigns,
                 .waitingForStream,
                 .paused,
                 .error,
                 .idleNoEligibleCampaigns,
                 .blockedAccountNotLinked:
                return false
            }
        }

        /// How long a miner may sit in `.watching` without banking any drop progress
        /// before it is treated as not earning. Deliberately longer than the engine's own
        /// 15-minute anti-stall window so in-engine recovery (inventory refresh, channel
        /// switch, non-earning cooldown) gets a chance to fix it before the user is told.
        public static let notEarningThreshold: TimeInterval = 20 * 60

        /// The point from which time-without-earning is measured: the last banked progress,
        /// the worker start for a miner that has never earned, or the moment it last came
        /// back from having nothing to watch — whichever is latest. `nil` when none is
        /// known, in which case nothing can honestly be concluded.
        ///
        /// The last of those is what a quiet day needs. A miner that earned, then idled for
        /// fourteen hours with no eligible campaign, was "not earning for 925 minutes" one
        /// second into the next stream it found.
        public var earningReferenceDate: Date? {
            [lastDropProgressAt, workerStartedAt, awaitingWorkEndedAt].compactMap { $0 }.max()
        }

        /// True when the miner looks alive but is not banking any drop progress.
        ///
        /// This is the failure mode every liveness check misses: polls succeed, events keep
        /// flowing, the supervisor sees a healthy miner, and the account sits on a stream for
        /// hours earning nothing. Watching without progress is the only symptom.
        public func isNotEarning(now: Date = Date()) -> Bool {
            guard isRunning,
                  !needsAuth,
                  !isStalled,
                  !workerState.isRecovering,
                  status == .watching,
                  // A pinned stream is expected to sit on a channel that may not earn.
                  streamOverrideLogin == nil else {
                return false
            }

            // Deliberately NOT `statusChangedAt`: normal mining cycles through
            // watching -> refreshing -> watching every few minutes, which resets that
            // timestamp and means the threshold can never be reached.
            guard let reference = earningReferenceDate else { return false }
            return now.timeIntervalSince(reference) >= Self.notEarningThreshold
        }

        /// `isNotEarning` evaluated against the current time, for UI use.
        public var showsNotEarningAttention: Bool {
            isNotEarning()
        }

        /// A concise, deterministic status label for UI badges and list rows.
        ///
        /// Derives from `MinerPresentedState` so this and the activity card cannot disagree.
        /// This label used to resolve independently from per-game state, which covers only
        /// prioritised games — so a miner waiting on a non-prioritised campaign reported
        /// "Drops complete" while its card said "Looking for Streams".
        @MainActor
        public var statusLabel: String {
            switch MinerPresentedState.resolve(for: self) {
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
                return "Waiting — Authenticating"
            case .updating:
                return "Waiting — Refreshing campaigns"
            case .watchingOverride(let login):
                return "Watching @\(login)"
            case .watching(let gameName):
                return gameName.map { "Watching \($0)" } ?? "Watching"
            case .claiming:
                return "Claiming"
            case .lookingForStreams(let gameName):
                return gameName.map { "Waiting for an eligible live \($0) stream" }
                    ?? "Waiting for an eligible live stream"
            case .upToDate:
                return "Drops complete"
            }
        }

        /// Account-specific drop state store (Phase 2). Set asynchronously after engine is ready.
        public var stateStore: AccountStateStore?
        /// When the miner last transitioned to its current status. Used for stuck-detection in health UI.
        public var statusChangedAt: Date = Date()

        public init(
            id: String,
            accountId: String,
            username: String,
            nickname: String? = nil,
            ownerDiscordId: String? = nil,
            stateStore: AccountStateStore? = nil,
            status: MinerStatus = .idle,
            needsAuth: Bool = false,
            currentCampaign: String? = nil,
            currentCampaignId: String? = nil,
            streamOverrideLogin: String? = nil,
            allCampaigns: [Campaign] = [],
            gameChannelAvailability: [String: GameChannelAvailability] = [:],
            dropsClaimed: Int = 0,
            isRunning: Bool = false,
            priorityGames: [String] = [],
            lastEventAt: Date? = nil,
            lastSuccessfulPollAt: Date? = nil,
            lastCampaignRefreshAt: Date? = nil,
            lastDropProgressAt: Date? = nil,
            workerStartedAt: Date? = nil,
            workerState: MinerWorkerState = .idle,
            workerTaskID: String? = nil,
            isHealthy: Bool = true,
            isStalled: Bool = false,
            isOperator: Bool = false
        ) {
            self.id = id
            self.accountId = accountId
            self.username = username
            self.nickname = Account.normalizedNickname(nickname)
            self.ownerDiscordId = ownerDiscordId
            self.stateStore = stateStore
            self.status = status
            self.needsAuth = needsAuth
            self.currentCampaign = currentCampaign
            self.currentCampaignId = currentCampaignId
            self.streamOverrideLogin = Self.normalizedStreamOverrideLogin(streamOverrideLogin)
            self.allCampaigns = allCampaigns
            self.gameChannelAvailability = gameChannelAvailability
            self.dropsClaimed = dropsClaimed
            self.isRunning = isRunning
            self.priorityGames = priorityGames
            self.lastEventAt = lastEventAt
            self.lastSuccessfulPollAt = lastSuccessfulPollAt
            self.lastCampaignRefreshAt = lastCampaignRefreshAt
            self.lastDropProgressAt = lastDropProgressAt
            self.workerStartedAt = workerStartedAt
            self.workerState = workerState
            self.workerTaskID = workerTaskID
            self.isHealthy = isHealthy
            self.isStalled = isStalled
            self.isOperator = isOperator
#if DEBUG
            self.debugAttention = nil
#endif
        }

        public var displayName: String {
            nickname ?? username
        }

        /// Normalize a user-entered channel reference into a bare Twitch login.
        /// Accepts a plain username, an `@handle`, or a full/partial stream URL
        /// (e.g. `https://www.twitch.tv/Flats?foo=bar`, `twitch.tv/flats/`).
        public static func normalizedStreamOverrideLogin(_ login: String?) -> String? {
            guard let login else { return nil }
            var value = login.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { return nil }

            // If it's a Twitch URL, keep only what follows the host.
            if let hostRange = value.range(of: "twitch.tv/", options: [.caseInsensitive]) {
                value = String(value[hostRange.upperBound...])
            }

            // Keep just the first path component, dropping any /sub-path, ?query, or #fragment.
            if let stop = value.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) {
                value = String(value[..<stop])
            }

            let cleaned = value
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "@"))
                .lowercased()
            return cleaned.isEmpty ? nil : cleaned
        }
    }    
    public enum MinerStatus: String, Sendable, Equatable {
        case idle = "IDLE"
        case authenticating = "AUTHENTICATING"
        case fetchingCampaigns = "FETCHING_CAMPAIGNS"
        case watching = "WATCHING"
        case claiming = "CLAIMING"
        case waitingForStream = "WAITING_FOR_STREAM"
        case paused = "PAUSED"
        case error = "ERROR"
        /// No eligible campaigns exist for this account to mine (Task 3).
        case idleNoEligibleCampaigns = "IDLE_NO_ELIGIBLE_CAMPAIGNS"
        /// Campaigns exist but account is not linked, preventing mining (Task 4).
        case blockedAccountNotLinked = "BLOCKED_ACCOUNT_NOT_LINKED"

        /// Statuses in which the miner has no stream to watch: nothing eligible, no live
        /// channel, paused, or blocked on an account link. Time spent here is not time spent
        /// failing to earn. `fetchingCampaigns`, `claiming` and `authenticating` are excluded
        /// on purpose — they are the routine churn of a miner that is mining.
        public var hasNothingToWatch: Bool {
            switch self {
            case .idle, .idleNoEligibleCampaigns, .waitingForStream, .paused, .blockedAccountNotLinked:
                return true
            case .authenticating, .fetchingCampaigns, .watching, .claiming, .error:
                return false
            }
        }

        public var displayName: String {
            switch self {
            case .idle: return "Idle — No eligible campaigns"
            case .authenticating: return "Waiting — Authenticating"
            case .fetchingCampaigns: return "Waiting — Refreshing campaigns"
            case .watching: return "Watching"
            case .claiming: return "Claiming"
            case .waitingForStream: return "Waiting for an eligible live stream"
            case .paused: return "Paused"
            case .error: return "Blocked — Needs attention"
            case .idleNoEligibleCampaigns: return "Idle — No eligible campaigns"
            case .blockedAccountNotLinked: return "Blocked — Account not linked"
            }
        }
    }
    
    // MARK: - Activity Summary Types
    
    /// Structured summary of a miner's current activity state for UI display.
    public struct MinerActivitySummary: Sendable, Equatable {
        public let minerId: String
        public let status: MinerStatus
        
        // Current work context
        public let currentCampaignName: String?
        public let currentCampaignId: String?
        public let currentChannelName: String?
        public let currentChannelId: String?
        
        // Stall/recovery state
        public let minutesSinceLastProgress: Int
        public let isStalled: Bool
        public let stallRecoveryAction: StallRecoveryAction?
        
        // Last switch reasoning
        public let lastSwitchReason: SwitchReason?
        public let lastSwitchAt: Date?
        
        // Recent activity (last 10 structured events)
        public let recentEvents: [MinerEvent]
    }
    
    public enum StallRecoveryAction: String, Sendable {
        case refreshingInventory = "Refreshing Inventory"
        case switchingChannel = "Switching Channel"
        case waitingForProgress = "Waiting for Progress"
        case none = "None"
    }
    
    public enum SwitchReason: Sendable, Equatable {
        case stallDetected(minutes: Int)
        case higherPriorityChannel
        case externalDropClaimed
        case channelWentOffline
        case manualSelection
        
        public var summary: String {
            switch self {
            case .stallDetected(let minutes): return "Stall detected (\(minutes) min)"
            case .higherPriorityChannel: return "Higher priority channel available"
            case .externalDropClaimed: return "Drop claimed externally"
            case .channelWentOffline: return "Channel went offline"
            case .manualSelection: return "Manual selection"
            }
        }
    }
    
    public struct MinerEvent: Sendable, Equatable {
        public let timestamp: Date
        public let type: EventType
        public let summary: String
        
        public enum EventType: String, Sendable {
            case channelSwitched = "Channel Switched"
            case campaignSelected = "Campaign Selected"
            case stallDetected = "Stall Detected"
            case inventoryRefreshed = "Inventory Refreshed"
            case dropClaimed = "Drop Claimed"
            case error = "Error"
            case recoveryComplete = "Recovery Complete"
        }
    }
    
    // MARK: - Properties
    
    /// All managed miners
    public internal(set) var miners: [ManagedMiner] = []
    
    /// Global campaign store (Phase 1)
    public let campaignStore: CampaignStore
    
    /// Data coordinator for multi-miner campaign aggregation
    public let dataCoordinator: MiningDataCoordinator

    public enum AccountLoadState: Equatable, Sendable {
        case pending, loading, ready, failed
    }
    public private(set) var accountLoadState: AccountLoadState = .pending
    private var accountLoadTask: Task<Void, Never>?
    private var startBatchID = UUID()
    /// A live preference refresh supersedes the options of pending starts without cancelling them.
    private var miningPreferencesID = UUID()
    private var staggerDelay: Task<Void, Error>?

    /// Track notification preference
    public var showClaimNotifications: Bool = false
    public var avoidDuplicateStreams: Bool = true
    public var prioritiseFollowedStreamers: Bool = false
    public var antiStallRecoveryEnabled: Bool = true
    public var failoverStreamers: [GameFailoverStreamer] = []
    /// Scoped warnings: [accountId: Set<gameId>]
    var ignoredAccountLinkWarnings: [String: Set<String>] = [:]

    /// The actual engine instances (by miner ID)
    var engines: [String: MinerEngine] = [:]

    /// A channel one miner has chosen but not yet started watching, held just long enough for a
    /// sibling selecting concurrently to see it. See `reserveChannel(campaignId:for:...)`.
    struct ChannelReservation: Sendable {
        let campaignId: String
        let channelIdentity: String
        let expiresAt: Date
    }

    /// Pending channel reservations, by miner ID. At most one per miner — a new selection
    /// replaces the miner's previous reservation.
    var channelReservations: [String: ChannelReservation] = [:]

    /// How long a reservation survives without the miner committing to the channel. Long enough
    /// to cover a slow watch start, short enough that a miner which died mid-selection cannot
    /// keep a channel fenced off from everyone else.
    static let channelReservationTTL: TimeInterval = 90

    /// Tracks in-flight engine setup tasks (setAccount + callback registration).
    /// `startMiner()` awaits these before starting the engine, eliminating the
    /// race condition where status callbacks were not yet registered on autostart.
    private var engineSetupTasks: [String: Task<Void, Never>] = [:]

    /// Background recovery loop for miners that get wedged after network or progress stalls.
    var antiStallMonitorTask: Task<Void, Never>?
    let supervisor = MinerSupervisor()
    let unattendedHealthStore: UnattendedHealthStore?
    /// Tail of the non-blocking health-store queue. Recording and pruning both mutate the same
    /// persisted snapshot set, so they must execute in the order the main actor requested them.
    /// Independent fire-and-forget tasks could let an older prune run after a newer miner was
    /// recorded and erase that current miner's health snapshot.
    var healthStorageTask: Task<Void, Never>?
    public let earningLedgerStore: EarningLedgerStore?
    struct CampaignDetection {
        let endDate: Date
        let pending: Bool
    }
    /// Per miner, then campaign ID. Absence of a miner means its first snapshot is still due.
    var campaignDetections: [String: [String: CampaignDetection]] = [:]
    /// When each miner was last seen watching, so elapsed watch time can be credited to the
    /// ledger without standing up another timer.
    var lastWatchSampleAt: [String: Date] = [:]
    /// Smallest stretch credited in one go, so a burst of snapshots costs one ledger write
    /// rather than dozens. Hourly buckets do not care about sub-15s precision.
    static let minWatchSampleInterval: TimeInterval = 15
    /// Longest gap credited as watch time. Supervisor snapshots arrive every few seconds
    /// while a miner is watching, so a longer gap means the app was asleep or the miner was
    /// wedged — time we cannot honestly claim was spent watching.
    static let maxWatchSampleGap: TimeInterval = 120
    /// Miners currently flagged as watching-but-not-earning, so the health store is only
    /// written when a miner crosses the threshold rather than on every supervisor snapshot.
    var earningStalledMinerIds: Set<String> = []
    /// Last time volatile supervisor timestamps were published into the observable miner array.
    /// Bursts of log messages can otherwise invalidate every miner view many times per second.
    var lastOperationalPresentationAt: [String: Date] = [:]
    static let operationalPresentationInterval: TimeInterval = 1

    /// Last start options, used when anti-stall recovery restarts an individual miner.
    var currentExcludedGames: [String] = []
    var currentExcludedGamesByAccount: [String: [String]] = [:]
    var currentStrategy: MiningStrategy = .mineAll
    var currentEnableBadgesEmotes: Bool = false
    var currentFailoverStreamers: [GameFailoverStreamer] = []
    
    /// Client ID for Twitch API (mutable so it can be updated before first account is added)
    private var clientId: String
    private let autoClaimPointsEnabled: @Sendable () async -> Bool

    /// Persistent store for account tokens (Phase: Managed Platform)
    public let tokenStore: any TokenStore

    /// Track drop IDs claimed today (locally)
    var claimedTodayIds: Set<String> = []
    var lastClaimDate: Date = Date()
    
    /// Callbacks for aggregated events
    public var onMinerStatusChange: (@Sendable (ManagedMiner) -> Void)?
    public var onMinersChanged: (@Sendable () -> Void)?
    /// Fired only when the set of managed accounts changes.
    public var onMinerCollectionChanged: (@Sendable () -> Void)?
    /// Fired only when the stable account identity projection changes. Consumers that mirror
    /// identities to storage must not subscribe to `onMinersChanged`, which also carries frequent
    /// health, progress, and log-driven state updates.
    public var onMinerIdentitiesChanged: (@Sendable () -> Void)?
    /// Finish durable cleanup of the mirrored identity before reporting success.
    public var onAccountRemoved: (@MainActor @Sendable (String) async throws -> Void)?
    public var onAccountRemovalStarted: (@MainActor (String) -> Void)?
    public var onAccountRemovalCancelled: (@MainActor (String) -> Void)?
    private var signInsInProgress: Set<String> = []
    private var operatorUpdate: Task<Void, Never>?
    private var startingWorkers: [String: UUID] = [:]
    private var removalsInProgress: Set<String> = []
    private var pendingIdentityCleanup: Set<String> = []

    public func isRemovingAccount(minerId: String) -> Bool {
        removalsInProgress.contains(minerId) || pendingIdentityCleanup.contains(minerId)
    }
    public var onAggregateProgress: (@Sendable (AggregateProgress) -> Void)?
    public var onLogMessage: (@Sendable (String, String) -> Void)? // (minerId, message)

    // MARK: - DM Event Callbacks
    /// Fired when a drop is successfully claimed. (minerId, drop, campaignName?)
    public var onDropClaimedEvent: (@Sendable (String, Drop, String?) -> Void)?
    /// Fired when manual re-authentication is required. (minerId)
    public var onAuthRequiredEvent: (@Sendable (String) -> Void)?
    /// Fired when a campaign becomes fully completed. (minerId, campaign)
    public var onCampaignCompletedEvent: (@Sendable (String, Campaign) -> Void)?
    /// Newly discovered active campaign, independent of this account's link state.
    public var onCampaignAnnouncementEvent: (@Sendable (Campaign) -> Void)?
    /// New campaign with a confirmed account link and unclaimed rewards. (minerId, campaign)
    public var onCampaignDetectedEvent: (@Sendable (String, Campaign) -> Void)?
    /// Fired when a prioritised game is blocked due to missing account link. (minerId, gameName)
    public var onLinkWarningEvent: (@Sendable (String, String) -> Void)?
    /// Fired when a miner recovers from error to active state. (minerId)
    public var onWelcomeBackEvent: (@Sendable (String) -> Void)?
    /// Fired when a miner needs manual attention for a non-auth issue. (minerId, reason)
    public var onAccountActionRequiredEvent: (@Sendable (String, String) -> Void)?

    // MARK: - Initialization
    
    public init(
        clientId: String, 
        campaignStore: CampaignStore = CampaignStore(),
        tokenStore: any TokenStore = TokenStoreFactory.makeDefault(),
        unattendedHealthStore: UnattendedHealthStore? = nil,
        earningLedgerStore: EarningLedgerStore? = nil,
        autoClaimPointsEnabled: @escaping @Sendable () async -> Bool = { true }
    ) {
        self.autoClaimPointsEnabled = autoClaimPointsEnabled
        self.clientId = clientId
        self.campaignStore = campaignStore
        self.tokenStore = tokenStore
        self.unattendedHealthStore = unattendedHealthStore
        self.earningLedgerStore = earningLedgerStore
        self.dataCoordinator = MiningDataCoordinator(campaignStore: campaignStore)
    }
    
    /// Update notification preference for all active engines.
    public func updateNotificationPreference(enabled: Bool) async {
        self.showClaimNotifications = enabled
        for engine in engines.values {
            await engine.updateNotificationPreference(enabled: enabled)
        }
    }

    /// Broadcast followed-streamer channel ranking to all active engines.
    public func updateFollowedStreamerPriority(enabled: Bool) async {
        self.prioritiseFollowedStreamers = enabled
        for engine in engines.values {
            await engine.updateFollowedStreamerPriority(enabled: enabled)
        }
    }

    /// Broadcast current mining preferences to engines without restarting them.
    public func updateMiningPreferences(
        priorityGamesForMiner: (ManagedMiner) -> [String],
        excludedGames: [String],
        excludedGamesForMiner: ((ManagedMiner) -> [String])? = nil,
        strategy: MiningStrategy,
        enableBadgesEmotes: Bool,
        showClaimNotifications: Bool,
        avoidDuplicateStreams: Bool,
        prioritiseFollowedStreamers: Bool,
        failoverStreamers: [GameFailoverStreamer]
    ) async {
        miningPreferencesID = UUID()
        self.currentExcludedGames = excludedGames
        self.currentStrategy = strategy
        self.currentEnableBadgesEmotes = enableBadgesEmotes
        self.showClaimNotifications = showClaimNotifications
        self.avoidDuplicateStreams = avoidDuplicateStreams
        self.prioritiseFollowedStreamers = prioritiseFollowedStreamers
        self.failoverStreamers = failoverStreamers
        self.currentFailoverStreamers = failoverStreamers

        // Publish all accounts before the first suspension. A staggered start can
        // resume while we are still delivering the new settings to an earlier worker.
        for miner in miners {
            currentExcludedGamesByAccount[miner.accountId] = excludedGamesForMiner?(miner) ?? excludedGames
            updateMinerStatus(minerId: miner.id, priorityGames: priorityGamesForMiner(miner))
        }
        for miner in miners {
            guard let engine = engines[miner.id] else { continue }
            await applyCurrentPreferences(to: engine, minerId: miner.id)
            if miner.isRunning {
                await engine.forceRefresh()
            }
        }
    }

    private func applyCurrentPreferences(to engine: MinerEngine, minerId: String) async {
        // The engine itself can suspend while applying a snapshot. If a refresh
        // raced that write, finish on the latest snapshot before starting work.
        while let miner = getMiner(id: minerId), engines[minerId] === engine {
            let revision = miningPreferencesID
            await engine.updateMiningPreferences(
                priorityGames: miner.priorityGames,
                excludedGames: currentExcludedGamesByAccount[miner.accountId] ?? currentExcludedGames,
                enableBadgesEmotes: currentEnableBadgesEmotes,
                showClaimNotifications: showClaimNotifications,
                avoidDuplicateStreams: avoidDuplicateStreams,
                prioritiseFollowedStreamers: prioritiseFollowedStreamers,
                failoverStreamers: currentFailoverStreamers,
                ignoredAccountLinkWarningGames: Array(ignoredAccountLinkWarnings[miner.accountId] ?? [])
            )
            await engine.updateMiningStrategy(currentStrategy)
            if revision == miningPreferencesID { return }
        }
    }

    /// Toggle conservative miner restart recovery for persistent stalls/recoverable errors.
    public func updateAntiStallRecovery(enabled: Bool) async {
        antiStallRecoveryEnabled = enabled
        if enabled {
            startAntiStallMonitorIfNeeded()
        } else {
            antiStallMonitorTask?.cancel()
            antiStallMonitorTask = nil
        }
    }

    /// Replace the ignored-account set used to suppress account-link-required warnings.
    /// - Parameter ignoredWarnings: Scoped warnings in "accountId:gameId:type" format.
    public func updateIgnoredAccountLinkWarnings(_ ignoredWarnings: [String]) async {
        self.ignoredAccountLinkWarnings = [:]
        for warning in ignoredWarnings {
            let parts = warning.components(separatedBy: ":")
            guard parts.count >= 2 else { continue }
            let accountId = parts[0]
            let gameId = parts[1]
            // We only care about accountLink type here for now, as that's what MinerEngine handles
            if parts.count >= 3 && parts[2] != "accountLink" { continue }
            
            var games = self.ignoredAccountLinkWarnings[accountId] ?? []
            games.insert(gameId)
            self.ignoredAccountLinkWarnings[accountId] = games
        }

        for miner in miners {
            guard let engine = engines[miner.id] else { continue }
            let ignoredGames = Array(self.ignoredAccountLinkWarnings[miner.accountId] ?? [])
            await engine.updateAccountLinkWarningPreference(games: ignoredGames)
        }
        onMinersChanged?()
    }

    /// Toggle account-link warning suppression for a specific miner and game.
    public func setAccountLinkWarningIgnored(minerId: String, gameId: String = "all", ignored: Bool) async {
        guard let miner = getMiner(id: minerId) else { return }

        var games = ignoredAccountLinkWarnings[miner.accountId] ?? []
        if ignored {
            games.insert(gameId)
        } else {
            games.remove(gameId)
        }
        ignoredAccountLinkWarnings[miner.accountId] = games

        guard let engine = engines[minerId] else {
            onMinersChanged?()
            return
        }
        await engine.updateAccountLinkWarningPreference(games: Array(games))
        onMinersChanged?()
    }
    
    /// Update the client ID (call before adding the first account if the ID wasn't available at init).
    public func updateClientId(_ newId: String) {
        guard !newId.isEmpty else { return }
        clientId = newId
    }

    // MARK: - Setup

    /// Setup the miner manager — load saved accounts from keychain.
    /// Always awaited before `AppModel.setup()` so `miners` is populated when
    /// `isAuthenticated` is first evaluated.
    public func setup() async {
        guard accountLoadState != .ready else { return }
        if let accountLoadTask {
            await accountLoadTask.value
            return
        }

        accountLoadState = .loading
        let load = Task {
            defer { accountLoadTask = nil }
            do {
                let accounts = try await tokenStore.loadAllAccounts()
                Logger.engine.info("Loading \(accounts.count) saved accounts from store")
                for account in accounts {
                    do {
                        try addAccount(account)
                    } catch AccountError.duplicateAccount {
                        continue
                    }
                }
                accountLoadState = .ready
            } catch {
                accountLoadState = .failed
                Logger.engine.error("Failed to load saved accounts: \(error)")
            }
        }
        accountLoadTask = load
        await load.value
    }

    /// Setup and optionally auto-start all miners.
    /// Call from the app layer where `Settings` is available.
    public func setup(
        autoStart: Bool,
        priorityGames: [String],
        excludedGames: [String],
        strategy: MiningStrategy,
        enableBadgesEmotes: Bool,
        avoidDuplicateStreams: Bool = true,
        antiStallRecoveryEnabled: Bool = true,
        prioritiseFollowedStreamers: Bool = false,
        failoverStreamers: [GameFailoverStreamer] = [],
        ignoredWarnings: [String] = [],
        priorityGamesForMiner: ((ManagedMiner) -> [String])? = nil,
        excludedGamesForMiner: ((ManagedMiner) -> [String])? = nil
    ) async {
        let batch = autoStart ? beginStartBatch() : nil
        let revision = UUID()
        miningPreferencesID = revision
        self.currentExcludedGames = excludedGames
        self.currentStrategy = strategy
        self.currentEnableBadgesEmotes = enableBadgesEmotes
        self.avoidDuplicateStreams = avoidDuplicateStreams
        self.antiStallRecoveryEnabled = antiStallRecoveryEnabled
        self.prioritiseFollowedStreamers = prioritiseFollowedStreamers
        self.failoverStreamers = failoverStreamers
        self.currentFailoverStreamers = failoverStreamers
        startAntiStallMonitorIfNeeded()
        await updateIgnoredAccountLinkWarnings(ignoredWarnings)
        await setup()
        guard let batch, accountLoadState == .ready else { return }
        await runStartBatch(batch, staggered: false) { miner in
            try await startWorker(
                minerId: miner.id,
                preferencesID: revision,
                priorityGames: priorityGamesForMiner?(miner) ?? priorityGames,
                excludedGames: excludedGamesForMiner?(miner) ?? excludedGames
            )
        }
    }

    // MARK: - Account Management
    
    /// Add a new account to manage
    /// - Returns: The ID of the created miner
    @discardableResult
    public func addAccount(_ account: Account) throws -> String {
        guard !miners.contains(where: { $0.accountId == account.id }) else {
            throw AccountError.duplicateAccount(username: account.displayName)
        }

        let minerId = UUID().uuidString
        
        // Create engine for this account
        let engine = MinerEngine(clientId: clientId, tokenStore: tokenStore, autoClaimPointsEnabled: autoClaimPointsEnabled)
        engines[minerId] = engine
        
        let miner = ManagedMiner(
            id: minerId,
            accountId: account.id,
            username: account.username,
            nickname: account.nickname,
            ownerDiscordId: account.ownerDiscordId,
            isOperator: account.isOperator
        )
        miners.append(miner)
        recordHealth(.minerObserved(minerID: minerId, displayName: miner.displayName, at: Date()))
        pruneHealthSnapshots()
        onMinersChanged?()
        onMinerCollectionChanged?()
        onMinerIdentitiesChanged?()
        Task { [supervisor] in
            await supervisor.registerMiner(minerId)
        }

        let setupTask = Task {
            await engine.setAccount(account)
            let ignoredGames = Array(self.ignoredAccountLinkWarnings[account.id] ?? [])
            await engine.updateAccountLinkWarningPreference(games: ignoredGames)
            await setupEngineCallbacks(engine: engine, minerId: minerId)

            // Get DropsService and InventoryService from engine for data coordination
            let apiClient = await engine.getAPIClient()
            let dropsService = await engine.getDropsService()
            let inventoryService = await dropsService.getInventoryService()

            // Register with data coordinator for multi-miner aggregation
            dataCoordinator.registerMiner(
                minerId: minerId,
                accountId: account.id,
                username: account.username,
                apiClient: apiClient,
                inventoryService: inventoryService,
                engine: engine
            )
            
            // Create AccountStateStore on @MainActor (Phase 2)
            let stateStore = AccountStateStore(accountId: account.id, username: account.username, dropsService: dropsService)

            // Wire stateStore back into the miner entry
            if let idx = miners.firstIndex(where: { $0.id == minerId }) {
                miners[idx].stateStore = stateStore
            }

            await seedCampaignsFromDiskCache(
                minerId: minerId,
                accountId: account.id,
                apiClient: apiClient,
                inventoryService: inventoryService
            )
            await restoreClaimCountFromLedger(minerId: minerId, accountId: account.id)

            // Hosted unit tests create fake accounts for state assertions. Do not
            // turn those fixtures into background Twitch sessions. Production state
            // hydration is intentionally delayed so mining gets first use of the
            // process-wide Twitch request budget after launch.
            if !SwiftMinerRuntime.isRunningTests {
                let accountIndex = self.miners.firstIndex(where: { $0.id == minerId }) ?? 0
                let initialDelay = TimeInterval(60 + accountIndex * 3)
                stateStore.start(initialDelay: initialDelay)
            }
        }
        engineSetupTasks[minerId] = setupTask
        return minerId
    }

    /// Coordinate the final credential write with removal. A reconnect that finished
    /// after its original miner vanished must not silently add the account back.
    @discardableResult
    public func saveSignIn(_ account: Account, reconnectingMinerId: String? = nil) async throws -> Account {
        if let reconnectingMinerId {
            guard let miner = getMiner(id: reconnectingMinerId) else { throw TwitchMinerError.sessionNotStarted }
            guard miner.accountId == account.id else {
                throw AccountError.reauthenticationAccountMismatch(
                    expectedUsername: miner.displayName, actualUsername: account.displayName
                )
            }
        }
        guard !miners.contains(where: { $0.accountId == account.id && isRemovingAccount(minerId: $0.id) }),
              signInsInProgress.insert(account.id).inserted else { throw TwitchMinerError.sessionNotStarted }
        defer { signInsInProgress.remove(account.id) }
        try Task.checkCancellation()
        let known = miners.contains { $0.accountId == account.id }
        return try await tokenStore.persistSignIn(account, requiringExisting: known)
    }

    /// Applies freshly-authorised credentials to an existing miner without creating
    /// a duplicate account. The device flow has already persisted the account in
    /// the token store by the time this is called.
    public func replaceAuthentication(for minerId: String, with account: Account) async throws {
        guard !isRemovingAccount(minerId: minerId), let miner = getMiner(id: minerId), let engine = engines[minerId] else {
            throw TwitchMinerError.sessionNotStarted
        }
        guard miner.accountId == account.id else {
            throw AccountError.reauthenticationAccountMismatch(
                expectedUsername: miner.displayName,
                actualUsername: account.displayName
            )
        }

        // `addAccount` wires an engine asynchronously. Finish that work before
        // applying the fresh credentials so its initial account assignment cannot
        // overwrite a just-completed reauthentication.
        if let setupTask = engineSetupTasks[minerId] {
            await setupTask.value
            engineSetupTasks.removeValue(forKey: minerId)
        }

        startingWorkers[minerId] = nil
        await engine.stop()
        await supervisor.recordWorkerStop(minerId: minerId)
        await engine.setAccount(account)
        await dataCoordinator.updateAccountNeedsAuth(accountId: miner.accountId, needsAuth: false)
        updateMinerStatus(
            minerId: minerId,
            status: .idle,
            currentCampaignId: .some(nil),
            isRunning: false,
            needsAuth: false
        )
    }

    /// Paints the miner's campaign list from disk at launch so the Miners tab,
    /// the queue and the projections aren't blank while the first poll runs.
    ///
    /// Deliberately seeds only the UI-facing copy on `ManagedMiner`, never
    /// `MinerEngine.allCampaigns`. The engine's copy drives real decisions —
    /// candidate selection, claim attempts, inventory merges — and must not act
    /// on campaigns that may have expired or been claimed elsewhere since the
    /// cache was written. The engine overwrites this copy through
    /// `updateMiner(allCampaigns:)` on its first successful fetch, so the seed
    /// needs no separate invalidation.
    ///
    /// Costs no Twitch requests, which matters: state hydration is deliberately
    /// held back at launch so mining gets first call on the request budget.
    private func seedCampaignsFromDiskCache(
        minerId: String,
        accountId: String,
        apiClient: TwitchAPIClient,
        inventoryService: InventoryService
    ) async {
        // Reads the inventory disk cache when nothing is in memory, so claimed
        // and in-progress drops are reflected rather than showing everything at
        // zero. InventoryService is an actor, so this decode is already off-main.
        let snapshot = await inventoryService.currentSnapshot()

        // The campaign cache is megabytes per account and this type is
        // @MainActor, so decoding it here would swap a blank minute for a launch
        // hitch. Read, decode and merge on a background executor; only the
        // assignment comes back to the main actor.
        let seeded = await Task.detached(priority: .userInitiated) {
            // A cache old enough to be mostly expired campaigns is worse than an
            // empty list — it would paint a wall of dead work on launch.
            guard CampaignDiskCache.isValid(accountId: accountId, maxAge: Self.campaignSeedMaxAge) else {
                return [Campaign]()
            }
            let cached = CampaignDiskCache.load(accountId: accountId)
            guard !cached.isEmpty else { return [Campaign]() }
            return snapshot.map { DropsService.mergeInventory($0, into: cached) } ?? cached
        }.value

        guard !seeded.isEmpty else { return }
        let unreportedLinks = await apiClient.campaignIDsWithUnreportedLink(in: seeded)

        // The first live fetch may have landed while the decode was running.
        guard let idx = miners.firstIndex(where: { $0.id == minerId }),
              miners[idx].allCampaigns.isEmpty else { return }

        miners[idx].allCampaigns = seeded
        miners[idx].unreportedLinkCampaignIDs = unreportedLinks
        miners[idx].campaignsAreProvisional = true

        // The drop-state ledger is derived from exactly this data and has no disk
        // cache of its own, so seed it from the same merge rather than leaving
        // progress at zero until hydration runs a minute from now.
        miners[idx].stateStore?.seed(from: seeded)

        onMinersChanged?()
    }

    /// Restores today's claim count from the earning ledger.
    ///
    /// `dropsClaimed` is only ever incremented in-session, but the menu bar renders
    /// the sum of it as "drops claimed today" — so every relaunch silently reset the
    /// day's figure to zero and under-reported for the rest of the day. The ledger
    /// already records each claim, so the honest number is on disk; this just reads
    /// it back. Scoped to the start of today to match the label, not lifetime.
    private func restoreClaimCountFromLedger(minerId: String, accountId: String) async {
        guard let earningLedgerStore else { return }

        let startOfToday = Calendar.current.startOfDay(for: Date())
        let summary = await earningLedgerStore.summary(for: accountId, since: startOfToday)
        guard summary.claimedDrops > 0 else { return }

        // Never clobber claims this session already counted.
        guard let idx = miners.firstIndex(where: { $0.id == minerId }),
              miners[idx].dropsClaimed == 0 else { return }

        miners[idx].dropsClaimed = summary.claimedDrops
        onMinersChanged?()
    }

    /// How stale a campaign cache may be and still be worth showing at launch.
    /// `nonisolated` so the background seed decode can read it.
    nonisolated private static let campaignSeedMaxAge: TimeInterval = 24 * 60 * 60

    /// Whether this account's token was issued to Twitch's Android app. Twitch stopped
    /// accepting that client for new sign-ins on 2026-09-18, so such a session cannot be
    /// recreated: removing the account and adding it back yields a TV-client session that
    /// cannot read the Drops dashboard. Accounts saved before the client registry existed
    /// have no entry and were signed in with this manager's (Android) default client.
    public func usesLegacyAndroidSignIn(accountId: String) -> Bool {
        (AccountClientRegistry.shared.clientId(for: accountId) ?? clientId) == TwitchClientIDs.android
    }

    /// Keep a stopped miner available for retry until both local stores confirm removal.
    @discardableResult
    public func removeAccount(minerId: String, revocationSession: URLSession = .shared) async -> Bool {
        guard let miner = getMiner(id: minerId), !signInsInProgress.contains(miner.accountId),
              removalsInProgress.insert(minerId).inserted else { return false }
        defer { removalsInProgress.remove(minerId) }

        if let setup = engineSetupTasks.removeValue(forKey: minerId) {
            await setup.value
        }
        await stopMiner(minerId: minerId)
        do {
            let account: Account?
            if pendingIdentityCleanup.contains(minerId) {
                if let replacement = try await tokenStore.loadAccount(twitchUserId: miner.accountId) {
                    // A new login supersedes the old removal. Rebuild the stopped
                    // coordinator and state store from the new credentials.
                    pendingIdentityCleanup.remove(minerId)
                    onAccountRemovalCancelled?(miner.accountId)
                    await discardMiner(miner)
                    try addAccount(replacement)
                    return false
                }
                account = nil
            } else {
                account = try await tokenStore.loadAccount(twitchUserId: miner.accountId)
                onAccountRemovalStarted?(miner.accountId)
                do {
                    try await tokenStore.deleteAccount(twitchUserId: miner.accountId)
                } catch {
                    onAccountRemovalCancelled?(miner.accountId)
                    throw error
                }
                pendingIdentityCleanup.insert(minerId)
                getMiner(id: minerId)?.stateStore?.stop()
                dataCoordinator.unregisterMiner(minerId: minerId, accountId: miner.accountId)
            }
            // Begin durable cleanup immediately, even if the revocation request stalls.
            async let cleanup: Void? = onAccountRemoved?(miner.accountId)
            if let account {
                let auth = TwitchAuthService(clientId: clientId, tokenStore: tokenStore, urlSession: revocationSession)
                try? await auth.revokeAccess(for: account)
            }
            AccountClientRegistry.shared.remove(accountId: miner.accountId)
            _ = try await cleanup
        } catch {
            Logger.storage.error("Could not finish removing account \(miner.accountId): \(error.localizedDescription)")
            return false
        }
        pendingIdentityCleanup.remove(minerId)
        await discardMiner(miner)
        return true
    }

    private func discardMiner(_ miner: ManagedMiner) async {
        let minerId = miner.id
        // Removed from `engines` first so any callback hop still queued for this engine fails
        // its identity check, then its callbacks are dropped. The caller has already stopped
        // it, and `stop()` reports through those callbacks, so the order matters.
        let engine = engines.removeValue(forKey: minerId)
        engineSetupTasks.removeValue(forKey: minerId)?.cancel()
        campaignDetections.removeValue(forKey: minerId)
        lastWatchSampleAt.removeValue(forKey: minerId)
        channelReservations.removeValue(forKey: minerId)
        await engine?.clearCallbacks()
        let removedAccountId = miner.accountId
        currentExcludedGamesByAccount.removeValue(forKey: removedAccountId)
        lastOperationalPresentationAt.removeValue(forKey: minerId)
        miners.removeAll { $0.id == minerId }
        pruneHealthSnapshots()
        await supervisor.unregisterMiner(minerId)
        onMinersChanged?()
        onMinerCollectionChanged?()
        onMinerIdentitiesChanged?()
    }
    
    /// Get a specific miner by ID
    public func getMiner(id: String) -> ManagedMiner? {
        miners.first { $0.id == id }
    }

    /// Resolve the user-visible name for an account, preferring the miner's nickname.
    public func displayName(forAccountId accountId: String, fallback: String) -> String {
        miners.first(where: { $0.accountId == accountId })?.displayName ?? fallback
    }

    public func updateMinerNickname(minerId: String, nickname: String?) async {
        guard let index = miners.firstIndex(where: { $0.id == minerId }) else { return }
        let normalized = Account.normalizedNickname(nickname)
        let accountId = miners[index].accountId
        miners[index].nickname = normalized

        do {
            try await tokenStore.updateNickname(twitchUserId: accountId, nickname: normalized)
        } catch {
            Logger.engine.error("Failed to update nickname for \(accountId): \(error)")
        }

        onMinersChanged?()
    }

    public func setStreamOverride(minerId: String, login: String?) async {
        guard let index = miners.firstIndex(where: { $0.id == minerId }) else { return }
        let normalized = ManagedMiner.normalizedStreamOverrideLogin(login)
        miners[index].streamOverrideLogin = normalized
        if let engine = engines[minerId] {
            await engine.setStreamOverride(login: normalized)
        }
        onMinersChanged?()
    }

    public func clearStreamOverride(minerId: String) async {
        await setStreamOverride(minerId: minerId, login: nil)
    }

    public func updateMinerOperatorStatus(minerId: String, isOperator: Bool) async {
        // Serialize Host changes, including the projection back to the engines. Other
        // actions can add or remove miners at every await, so never retain an array index.
        let previous = operatorUpdate
        let task = Task {
            await previous?.value
            guard let target = getMiner(id: minerId), !isRemovingAccount(minerId: minerId) else { return }
            do {
                try await tokenStore.updateOperatorStatus(twitchUserId: target.accountId, isOperator: isOperator)
            } catch {
                Logger.storage.error("Could not save Host selection: \(error.localizedDescription)")
            }
            do {
                let accounts = try await tokenStore.loadAllAccounts()
                let roles = Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, $0.isOperator) })
                for miner in miners {
                    guard let role = roles[miner.accountId], role != miner.isOperator,
                          !isRemovingAccount(minerId: miner.id),
                          let index = miners.firstIndex(where: { $0.id == miner.id }) else { continue }
                    miners[index].isOperator = role
                    if let engine = engines[miner.id] {
                        await engine.setSharedCampaignCatalogProvider(role)
                        if role, getMiner(id: miner.id)?.isRunning == true {
                            await engine.forceRefresh()
                        }
                    }
                }
                onMinersChanged?()
                onMinerIdentitiesChanged?()
            } catch {
                Logger.storage.error("Could not reload Host selection: \(error.localizedDescription)")
            }
        }
        operatorUpdate = task
        await task.value
    }

    /// Get the engine for a specific miner
    public func getEngine(minerId: String) -> MinerEngine? {
        engines[minerId]
    }
    
    /// Resolve the Twitch profile picture for a miner's own account.
    ///
    /// Goes through the miner's engine client so the request carries that account's
    /// token — Helix `/users` with no parameters answers for whoever is authenticated.
    /// Works whether or not the miner is running, since the account is set on the
    /// client during engine setup. Best effort: any failure returns `nil` and leaves
    /// the caller with whatever picture it had cached.
    public func fetchTwitchProfileImageURL(minerId: String) async -> URL? {
        guard !SwiftMinerRuntime.isRunningTests, let engine = engines[minerId] else { return nil }

        // The account is applied to the API client inside the setup task, so a
        // lookup issued right after launch has to wait for it.
        if let setupTask = engineSetupTasks[minerId] {
            await setupTask.value
        }

        let apiClient = await engine.getAPIClient()

        // The picture is public, so look it up without the account's credentials first.
        // Helix `/users` needs a token Helix accepts for that client, which browser Operator
        // and TV-client sessions do not reliably have.
        if let accountId = miners.first(where: { $0.id == minerId })?.accountId {
            do {
                if let url = try await apiClient.getPublicProfileImageURL(userId: accountId) {
                    return url
                }
            } catch {
                Logger.engine.debug("Public Twitch profile picture lookup failed for miner \(minerId): \(error)")
            }
        }

        do {
            let user = try await apiClient.getCurrentUser()
            return user.profileImageUrl
        } catch {
            Logger.engine.debug("Twitch profile picture lookup failed for miner \(minerId): \(error)")
            return nil
        }
    }

    /// Prefer a channel an engine is already watching for Safari compatibility recovery.
    /// A Drops-enabled live channel causes Twitch's own page to issue `AvailableDrops`, the
    /// high-churn operation that cannot be observed on the Drops or directory pages.
    ///
    /// Falls back to any live channel of any campaign running right now. Waiting for the
    /// fleet to be mid-stream is not a condition a compatibility check should have: a fleet
    /// on one game is between streams most of the time, and an update that starts then was
    /// silently covering four of the five queries.
    public func compatibilityRecoveryChannelLogin() async -> String? {
        for miner in miners where miner.isRunning {
            guard let engine = engines[miner.id],
                  let login = await engine.compatibilityRecoveryChannelLogin()?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                  !login.isEmpty else {
                continue
            }
            return login
        }
        return await liveChannelFromAnyActiveCampaign()
    }

    /// How many games one compatibility check may probe for a live channel.
    ///
    /// Each probe is a directory query made while the user waits for Safari to open, and
    /// the ordering below puts the likely hits first, so a third miss means the fleet's
    /// games are genuinely quiet rather than that the search gave up early.
    private static let compatibilityChannelGameLimit = 3

    /// Any live channel of any campaign that is running — prioritised or not.
    ///
    /// `AvailableDrops` belongs to the *channel page*, not to the campaign SwiftMiner
    /// happens to care about: any live Drops channel makes Twitch's own site issue it, so
    /// the search has no reason to respect the priority list it would normally mine by.
    private func liveChannelFromAnyActiveCampaign() async -> String? {
        let games = compatibilityProbeGames()
        guard !games.isEmpty, let engine = engines.values.first else { return nil }
        let dropsService = await engine.getDropsService()

        for game in games.prefix(Self.compatibilityChannelGameLimit) {
            guard let channels = try? await dropsService.findLiveChannels(forGame: game) else {
                continue
            }
            // A Drops-enabled stream is the one Twitch reliably issues the query on; any
            // live channel in a game with a running campaign is the acceptable second best.
            let login = channels.first { $0.hasDropsEnabled && !$0.login.isEmpty }?.login
                ?? channels.first { !$0.login.isEmpty }?.login
            if let login, !login.isEmpty {
                return login
            }
        }
        return nil
    }

    /// A category page to open when the priority list yields no slug — the same idea as the
    /// channel fallback: the directory query is read from whatever category page is open,
    /// so any game with a running campaign will do. Only Twitch's own slug is used; deriving
    /// one from a display name is guesswork that belongs to the caller that already has a
    /// rule for it.
    public func compatibilityRecoveryDirectorySlug() -> String? {
        compatibilityProbeGames()
            .lazy
            .compactMap { $0.slug?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
    }

    /// Games worth probing, best first: one a miner has just seen a live channel for, then
    /// everything else currently running. Deduplicated, because every miner carries its own
    /// copy of what is largely the same campaign list.
    private func compatibilityProbeGames(now: Date = Date()) -> [Game] {
        func key(_ value: String) -> String {
            value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }

        let knownLive = Set(
            miners
                .flatMap(\.gameChannelAvailability.values)
                .filter { $0.hasEligibleChannel && $0.isFresh(at: now) }
                .map { key($0.gameKey) }
        )

        var seen = Set<String>()
        let running = miners
            .flatMap(\.allCampaigns)
            .filter { $0.status == .active && $0.startDate <= now && $0.endDate > now }
            .map(\.game)
            .filter { !key($0.name).isEmpty && seen.insert(key($0.name)).inserted }

        // Partitioned rather than sorted: Swift's sort is not stable, and the order the
        // campaigns arrived in is the only sensible tie-break among equally likely games.
        return running.filter { knownLive.contains(key($0.name)) }
            + running.filter { !knownLive.contains(key($0.name)) }
    }

    /// Get a structured activity summary for a specific miner (for UI display).
    /// This provides a clean, structured snapshot of miner state without requiring
    /// the UI to parse raw engine logs.
    public func getMinerActivitySummary(minerId: String) async -> MinerActivitySummary? {
        guard let miner = getMiner(id: minerId),
              let engine = getEngine(minerId: minerId) else {
            return nil
        }
        
        // Get stall state from engine
        let stallState = await engine.getStallState()
        
        // Build recent events from engine logs (last 10)
        let recentEvents = await engine.getRecentActivityEvents(limit: 10)
        
        return MinerActivitySummary(
            minerId: minerId,
            status: miner.status,
            currentCampaignName: miner.currentCampaign,
            currentCampaignId: miner.currentCampaignId,
            currentChannelName: stallState.currentChannelName,
            currentChannelId: stallState.currentChannelId,
            minutesSinceLastProgress: stallState.minutesSinceLastProgress,
            isStalled: stallState.isStalled,
            stallRecoveryAction: stallState.recoveryAction,
            lastSwitchReason: stallState.lastSwitchReason,
            lastSwitchAt: stallState.lastSwitchAt,
            recentEvents: recentEvents
        )
    }
    
    // MARK: - Control Operations

    /// Start a specific miner
    public func startMiner(minerId: String, priorityGames: [String], excludedGames: [String], strategy: MiningStrategy, enableBadgesEmotes: Bool = false, showClaimNotifications: Bool = false, avoidDuplicateStreams: Bool = true, antiStallRecoveryEnabled: Bool = true, prioritiseFollowedStreamers: Bool = false, failoverStreamers: [GameFailoverStreamer] = []) async throws {
        try await startWorker(
            minerId: minerId, preferencesID: miningPreferencesID,
            priorityGames: priorityGames, excludedGames: excludedGames
        ) {
            self.currentExcludedGames = excludedGames
            self.currentStrategy = strategy
            self.currentEnableBadgesEmotes = enableBadgesEmotes
            self.showClaimNotifications = showClaimNotifications
            self.avoidDuplicateStreams = avoidDuplicateStreams
            self.antiStallRecoveryEnabled = antiStallRecoveryEnabled
            self.prioritiseFollowedStreamers = prioritiseFollowedStreamers
            self.failoverStreamers = failoverStreamers
            self.currentFailoverStreamers = failoverStreamers
            startAntiStallMonitorIfNeeded()
        }
    }

    private func startWorker(
        minerId: String, preferencesID: UUID, priorityGames: [String], excludedGames: [String],
        configure: () -> Void = {}
    ) async throws {
        guard !isRemovingAccount(minerId: minerId), let engine = engines[minerId],
              let miner = getMiner(id: minerId) else {
            throw TwitchMinerError.sessionNotStarted
        }

        guard startingWorkers[minerId] == nil else { return }
        let attempt = UUID()
        startingWorkers[minerId] = attempt
        defer {
            if startingWorkers[minerId] == attempt { startingWorkers[minerId] = nil }
        }
        func checkAttempt() throws {
            guard startingWorkers[minerId] == attempt, !isRemovingAccount(minerId: minerId),
                  engines[minerId] === engine else { throw CancellationError() }
        }

        // A start for a miner that is already mining is a no-op, not a failure. The engine
        // refuses it, and treating that refusal as a failed start used to mark a healthy,
        // earning miner "Blocked — Needs attention" until its next status change.
        if await engine.isActive {
            Logger.engine.info("Start requested for \(miner.displayName), which is already running; leaving it running")
            return
        }

        try checkAttempt()
        let useStartOptions = preferencesID == miningPreferencesID
        if useStartOptions { configure() }
        // An account loaded after a refresh has no cached preferences yet.
        let needsGames = useStartOptions || currentExcludedGamesByAccount[miner.accountId] == nil
        if needsGames { currentExcludedGamesByAccount[miner.accountId] = excludedGames }

        // Surface startup immediately. Engine setup is normally brief, but the UI must
        // never describe a miner waiting here as idle or up to date.
        updateMinerStatus(
            minerId: minerId,
            status: .authenticating,
            priorityGames: needsGames ? priorityGames : nil,
            needsAuth: false
        )

        // Ensure engine callbacks are registered before starting.
        // addAccount() sets up callbacks in an unstructured Task; awaiting it here
        // eliminates the race where onStatusChange fires before the handler is set.
        if let setupTask = engineSetupTasks[minerId] {
            await setupTask.value
            engineSetupTasks.removeValue(forKey: minerId)
        }

        try checkAttempt()
        let workerTaskID = UUID().uuidString
        await supervisor.recordWorkerStart(minerId: minerId, taskID: workerTaskID)
        await applySupervisorSnapshot(for: minerId)

        try checkAttempt()
        await applyCurrentPreferences(to: engine, minerId: minerId)
        try checkAttempt()
        await engine.setStreamOverride(login: getMiner(id: minerId)?.streamOverrideLogin)

        // Update status and sync priority games
        await dataCoordinator.updateAccountNeedsAuth(accountId: miner.accountId, needsAuth: false)

        do {
            try checkAttempt()
            try await engine.start()
            try checkAttempt()
            await supervisor.recordWorkerRunning(minerId: minerId)
            await applySupervisorSnapshot(for: minerId)
            await dataCoordinator.updateAccountNeedsAuth(accountId: miner.accountId, needsAuth: false)
            try checkAttempt()
            updateMinerStatus(minerId: minerId, isRunning: true, needsAuth: false)
        } catch {
            // Stop or replacement owns the final status of a superseded start.
            try checkAttempt()
            await supervisor.recordWorkerStop(minerId: minerId, failed: true)
            await applySupervisorSnapshot(for: minerId)
            let needsAuth = Self.requiresManualReauth(for: error)
            await dataCoordinator.updateAccountNeedsAuth(accountId: miner.accountId, needsAuth: needsAuth)
            try checkAttempt()
            updateMinerStatus(minerId: minerId, status: .error, needsAuth: needsAuth)
            throw error
        }
    }
    
    /// Stop a specific miner
    public func stopMiner(minerId: String) async {
        startingWorkers[minerId] = nil
        guard let engine = engines[minerId],
              let miner = getMiner(id: minerId) else { return }
        
        await engine.stop()
        channelReservations.removeValue(forKey: minerId)
        await supervisor.recordWorkerStop(minerId: minerId)
        await applySupervisorSnapshot(for: minerId)
        await dataCoordinator.updateAccountNeedsAuth(accountId: miner.accountId, needsAuth: false)
        updateMinerStatus(minerId: minerId, status: .idle, currentCampaignId: .some(nil), isRunning: false, needsAuth: false)
    }
    
    /// Stagger manual starts. An Overview restart first stops the old workers,
    /// then starts them sequentially with the same cancellation rules as launch.
    public func startAll(
        restart: Bool = false,
        priorityGames: [String],
        excludedGames: [String],
        strategy: MiningStrategy,
        enableBadgesEmotes: Bool = false,
        showClaimNotifications: Bool = false,
        avoidDuplicateStreams: Bool = true,
        antiStallRecoveryEnabled: Bool = true,
        prioritiseFollowedStreamers: Bool = false,
        failoverStreamers: [GameFailoverStreamer] = [],
        priorityGamesForMiner: ((ManagedMiner) -> [String])? = nil,
        excludedGamesForMiner: ((ManagedMiner) -> [String])? = nil
    ) async {
        let batch = beginStartBatch()
        let revision = UUID()
        miningPreferencesID = revision
        self.currentExcludedGames = excludedGames
        self.currentStrategy = strategy
        self.currentEnableBadgesEmotes = enableBadgesEmotes
        self.showClaimNotifications = showClaimNotifications
        self.avoidDuplicateStreams = avoidDuplicateStreams
        self.antiStallRecoveryEnabled = antiStallRecoveryEnabled
        self.prioritiseFollowedStreamers = prioritiseFollowedStreamers
        self.failoverStreamers = failoverStreamers
        self.currentFailoverStreamers = failoverStreamers
        startAntiStallMonitorIfNeeded()
        if restart {
            await stopActiveWorkers()
            guard batch == startBatchID, !Task.isCancelled else { return }
        }
        await runStartBatch(batch, staggered: !restart) { miner in
            try await startWorker(
                minerId: miner.id,
                preferencesID: revision,
                priorityGames: priorityGamesForMiner?(miner) ?? priorityGames,
                excludedGames: excludedGamesForMiner?(miner) ?? excludedGames
            )
        }
    }

    /// An individual worker's attempt ID cannot cancel workers that have yet to start.
    @discardableResult
    private func beginStartBatch() -> UUID {
        staggerDelay?.cancel()
        staggerDelay = nil
        startBatchID = UUID()
        return startBatchID
    }

    private func runStartBatch(
        _ batch: UUID, staggered: Bool, start: (ManagedMiner) async throws -> Void
    ) async {
        // Give the Host the first chance to publish the campaign catalogue.
        let candidates = miners.filter { !$0.isRunning }
        let order = candidates.filter(\.isOperator) + candidates.filter { !$0.isOperator }
        for (index, candidate) in order.enumerated() {
            guard batch == startBatchID, !Task.isCancelled else { return }
            if staggered && index > 0 {
                let delay = Task { try await RuntimeClock.continuous.sleep(nanoseconds: 3_000_000_000) }
                staggerDelay = delay
                let result = await withTaskCancellationHandler {
                    await delay.result
                } onCancel: {
                    delay.cancel()
                }
                guard batch == startBatchID else { return }
                staggerDelay = nil
                guard case .success = result, !Task.isCancelled else { return }
            }
            guard let miner = getMiner(id: candidate.id), !miner.isRunning else { continue }
            let started = Date()
            do {
                try await start(miner)
                Logger.engine.info("Started \(miner.displayName) in \(MinerEngine.elapsed(since: started))")
            } catch {
                guard batch == startBatchID, !Task.isCancelled else { return }
                Logger.engine.error("Failed to start \(miner.displayName): \(error.localizedDescription)")
            }
        }
    }

    public func stopAll() async {
        beginStartBatch()
        await stopActiveWorkers()
    }

    private func stopActiveWorkers() async {
        for miner in miners where miner.isRunning || startingWorkers[miner.id] != nil {
            await stopMiner(minerId: miner.id)
        }
    }
    
    /// Claim all drops for a specific miner
    public func claimAllDrops(minerId: String) async throws {
        guard let engine = engines[minerId] else {
            throw TwitchMinerError.sessionNotStarted
        }
        
        try await engine.claimAllDrops()
    }
    
    /// Claim all drops across all miners
    public func claimAllDropsAllMiners() async {
        for miner in miners where miner.isRunning {
            try? await claimAllDrops(minerId: miner.id)
        }
    }

    /// Trigger an immediate campaign rescan for a specific miner
    public func forceRefreshMiner(minerId: String) async {
        guard let engine = engines[minerId] else { return }
        await engine.forceRefresh()
    }

    /// Trigger an immediate campaign rescan for all running miners
    public func forceRefreshAllMiners() async {
        for miner in miners where miner.isRunning {
            await forceRefreshMiner(minerId: miner.id)
        }
    }

    // MARK: - Progress Aggregation
    
    /// Get aggregated progress across all miners
    public func getAggregateProgress() async -> AggregateProgress {
        var totalCampaignsSet: Set<String> = []
        var totalDropsCount = 0
        var totalClaimedCount = 0
        var totalPendingCount = 0
        var activeMinersCount = 0
        
        resetDailyClaimsIfNeeded()
        
        for (minerId, engine) in engines {
            guard let miner = miners.first(where: { $0.id == minerId }),
                  miner.isRunning else { continue }
            
            do {
                let progress = try await engine.getCurrentProgress()
                
                // Add unique campaign IDs to the set for global count
                for campaign in progress.campaigns {
                    totalCampaignsSet.insert(campaign.campaignId)
                }
                
                // Sum drops and progress per account
                totalDropsCount += progress.totalDrops
                totalClaimedCount += progress.claimedDrops
                totalPendingCount += progress.pendingDrops
                activeMinersCount += 1
            } catch {
                // Skip miners that can't provide progress
            }
        }
        
        return AggregateProgress(
            activeMiners: activeMinersCount,
            totalCampaigns: totalCampaignsSet.count,
            totalDrops: totalDropsCount,
            claimedDrops: totalClaimedCount,
            claimedToday: claimedTodayIds.count,
            pendingDrops: totalPendingCount
        )
    }
}

// MARK: - Supporting Types

/// Aggregated progress across all miners
public struct AggregateProgress: Sendable {
    public let activeMiners: Int
    public let totalCampaigns: Int
    public let totalDrops: Int
    public let claimedDrops: Int
    public let claimedToday: Int
    public let pendingDrops: Int
    
    public var completionPercentage: Double {
        guard totalDrops > 0 else { return 0 }
        return Double(claimedDrops) / Double(totalDrops) * 100
    }
}

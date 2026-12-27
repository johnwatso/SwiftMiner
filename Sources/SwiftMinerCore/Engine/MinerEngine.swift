import Foundation
import AsyncAlgorithms

/// The latest account-specific result of checking a Twitch game for a stream that can
/// actually earn one of this miner's drops. A directory being non-empty is not enough:
/// the engine records success only after campaign verification has found a usable channel.
public struct GameChannelAvailability: Sendable, Equatable {
    public static let freshnessInterval: TimeInterval = 15 * 60

    public let gameKey: String
    public let hasEligibleChannel: Bool
    public let campaignId: String?
    public let channelName: String?
    public let checkedAt: Date

    public init(
        gameKey: String,
        hasEligibleChannel: Bool,
        campaignId: String? = nil,
        channelName: String? = nil,
        checkedAt: Date
    ) {
        self.gameKey = gameKey
        self.hasEligibleChannel = hasEligibleChannel
        self.campaignId = campaignId
        self.channelName = channelName
        self.checkedAt = checkedAt
    }

    public func isFresh(at now: Date = Date()) -> Bool {
        now.timeIntervalSince(checkedAt) <= Self.freshnessInterval
    }
}

/// Main actor that orchestrates the Twitch drops mining lifecycle
public actor MinerEngine {
    private let lifecycleToken = RuntimeLifecycleDiagnostics.shared.track(.engine)
    public enum IssueCategory: String, Sendable, Equatable {
        case networkError
        case twitchAPIFailure
        case rateLimited
        case authIssue
        case watchSessionFailure
        case unknown
    }

    public enum OperationalEvent: Sendable, Equatable {
        /// The query that answers "is this approved channel live?" is failing repeatedly.
        /// `isCompatibility` distinguishes a query Twitch no longer accepts — which stays
        /// broken until SwiftMiner ships a new hash — from a network failure that will pass.
        case approvedChannelChecksFailing(detail: String, isCompatibility: Bool)
        /// A probe succeeded after a reported run of failures, so the incident can clear.
        case approvedChannelChecksRecovered
        case workerStarted(taskID: String)
        case workerStopped
        case successfulPoll
        case campaignRefresh
        case inventoryRefresh
        case authRefreshed
        case heartbeat
        case stateUpdate
        case issueDetected(category: IssueCategory, detail: String)
        /// Real-time drop events (Twitch PubSub) have been unavailable long enough that the
        /// miner is running on the polling safety net alone. Mining continues; progress lands
        /// in batches instead of live.
        case realtimeEventsOffline(detail: String)
        /// Real-time drop events came back after a reported outage.
        case realtimeEventsRestored
        /// The miner found nothing to work and is sleeping until the given time. With no
        /// eligible campaigns nothing else publishes for minutes at a stretch, so the UI
        /// has nothing to show that the miner is still alive — it reads as frozen, and the
        /// only way to find out otherwise was to click it. `nil` when a cycle starts.
        case idleUntil(Date?)
        /// A rejected browser check is waiting for renewal or this fallback scan.
        case integrityRetryAt(Date?)
    }

    static func classifyIssue(_ error: Error) -> (IssueCategory, String) {
        let detail = error.localizedDescription
        if let twitchError = error as? TwitchMinerError {
            switch twitchError {
            case .networkError(let message):
                return (.networkError, message)
            case .apiError(let status, let message):
                if status == 429 {
                    return (.rateLimited, "HTTP 429 — \(message)")
                }
                if (500...599).contains(status) {
                    return (.twitchAPIFailure, "HTTP \(status) — \(message)")
                }
                if status == 401 || status == 403 {
                    return (.authIssue, "HTTP \(status) — \(message)")
                }
                return (.twitchAPIFailure, "HTTP \(status) — \(message)")
            case .twitchAPICompatibility(let operation, let reason):
                return (.twitchAPIFailure, "Compatibility update required for \(operation) — \(reason)")
            case .authenticationFailed(let message), .keychainError(let message):
                return (.authIssue, message)
            case .tokenExpired:
                return (.authIssue, "Twitch token expired")
            case .rateLimited(let retryAfter):
                return (.rateLimited, "Retry after \(Int(retryAfter))s")
            case .watchSessionFailed(let message):
                return (.watchSessionFailure, message)
            case .invalidResponse:
                return (.twitchAPIFailure, "Invalid response from Twitch")
            default:
                return (.unknown, detail)
            }
        }
        let lower = detail.lowercased()
        if lower.contains("offline") || lower.contains("network") || lower.contains("timed out")
            || lower.contains("could not connect") || lower.contains("internet")
            || lower.contains("hostname") || lower.contains("dns") {
            return (.networkError, detail)
        }
        return (.unknown, detail)
    }

    static func shouldReportFatalError(_ error: TwitchMinerError) -> Bool {
        switch error {
        case .networkError, .rateLimited, .integrityRejected:
            return false
        case .apiError(let statusCode, _):
            return statusCode != 408
                && statusCode != 425
                && statusCode != 429
                && !(500...599).contains(statusCode)
        default:
            return true
        }
    }

    /// Authentication failures are different from ordinary fatal request failures:
    /// retrying the same saved credentials cannot repair them.  The miner must
    /// pause until the user completes the reconnect flow.
    static func requiresManualReauthentication(_ error: TwitchMinerError) -> Bool {
        switch error {
        case .authenticationFailed, .tokenExpired:
            return true
        default:
            return false
        }
    }

    // MARK: - Properties

    private let clientId: String
    var authService: TwitchAuthService
    var apiClient: TwitchAPIClient
    var dropsService: DropsService
    var watchSessionManager: WatchSessionManager
    var claimService: ClaimService
    var pubSubClient: PubSubClient
    var dropEventsService: DropEventsService
    var notificationService: NotificationService?

    var session: MiningSession?
    // The same campaign and channel can be selected again while old events are queued.
    var watchGeneration: UInt64 = 0

    func transition(to status: SessionStatus) {
        session?.status = status
        onStatusChange?(status)
    }

    var isRunning = false
    private var startingWorkerID: String?
    private var mainTask: Task<Void, Never>?
    var maintenanceTask: Task<Void, Never>?

    // MARK: Real-time transport health
    /// When PubSub last went away, or nil while it is connected. Drives the outage grace.
    private var realtimeEventsOfflineSince: Date?
    /// Whether the current outage has already been reported, so it is reported once and
    /// withdrawn once.
    private var realtimeEventsOutageReported = false
    private var realtimeEventsOutageTask: Task<Void, Never>?
    /// Test seam: production uses `defaultRealtimeEventsOutageGrace`.
    private var realtimeEventsOutageGrace = MinerEngine.defaultRealtimeEventsOutageGrace

    /// Shortens the outage grace so tests don't wait ten minutes for the report.
    func setRealtimeEventsOutageGrace(_ seconds: TimeInterval) {
        realtimeEventsOutageGrace = seconds
    }
    /// A real watch session is user-requested work. Keep normal App Nap heuristics from
    /// deprioritising its heartbeat and recovery timers, while still allowing macOS to sleep.
    var activeWatchActivity: NSObjectProtocol?
    var currentAccount: Account?
    /// Published only after all clients have received the new session.
    private(set) var appliedBrowserGeneration: Int?
    var integrityRetryDelay: Task<Void, Never>?
    var shouldSwitchChannel = false
    /// Set to true to interrupt the idle wait and immediately re-check for eligible campaigns
    var shouldRescanCampaigns = false
    var consecutiveNoCandidateCycles = 0
    /// Last automatic inventory scan for claimable rewards. Channel and campaign events can
    /// wake the outer mining loop much more frequently than the normal claim cadence; keeping
    /// this deadline at engine scope prevents each wake from forcing the same inventory read.
    var lastClaimInventoryCheckTick: UInt64?
    /// Rotating offsets keep bounded directory and approved-channel probes from repeatedly
    /// checking the same high-ranked prefix while permanently starving lower-ranked streams.
    var directoryVerificationOffsets: [String: Int] = [:]
    var approvedChannelProbeOffsets: [String: Int] = [:]

    /// Structured activity events for the diagnostics timeline, oldest first. Bounded so a
    /// long-running engine never accumulates unbounded history.
    var recentActivityEvents: [MinerManager.MinerEvent] = []
    static let maxRecentActivityEvents = 50

    /// Counter for minutes watched without a server progress update (local estimation)
    var extraMinutesWatched: Int = 0
    /// Timestamp of the last verified progress update (GQL or PubSub)
    var lastProgressUpdateAt: Date = Date()
    /// Monotonic counterpart used for runtime stall decisions. `Date` is retained for
    /// diagnostics, while this value is immune to wall-clock corrections.
    var lastProgressUpdateTick: UInt64
    let runtimeClock: RuntimeClock
    /// Maximum extra minutes allowed before assuming mining is stalled (matches TDM)
    static let maxExtraMinutes = 15

    /// Marks every line a stall window emits — the alarm, the inventory it read, and the
    /// recovery it chose. Activity Log retention keeps the newest N entries *per category*,
    /// so an untagged window scattered across categories: the "Progress stalled" alarm
    /// filed under Warnings and survived, while the lines saying what the recovery actually
    /// decided filed under Mining and System and were evicted by routine chatter within a
    /// day. Diagnosing a stall then meant reading a log that says something went wrong and
    /// never says what was done about it. One tag files the whole window together.
    /// Stripped from display text like every other `[Tag]`.
    static let antiStallLogTag = "[AntiStall]"

    /// Consecutive genuine stall windows (no verified progress, no external
    /// claim) per campaign. Reset whenever the campaign makes real progress.
    var consecutiveStallsByCampaign: [String: Int] = [:]
    /// Campaigns temporarily skipped after repeated non-earning stalls, keyed to
    /// the time the skip expires, so the miner moves on instead of looping the
    /// same dead campaign forever.
    var campaignStallCooldownUntil: [String: UInt64] = [:]
    /// Retained across retries until this campaign earns again, so a persistent
    /// crediting outage does not preempt other work every thirty minutes.
    var campaignStallCooldownIntervals: [String: TimeInterval] = [:]

    /// Campaigns found on live channels whose account-link state Twitch has not reported yet.
    /// Only ever non-empty for an account signed in with Twitch's TV client, which cannot ask.
    /// Refreshed after every campaign fetch; see `TwitchAPIClient.campaignIDsAwaitingLinkState`.
    var campaignsAwaitingLinkState: Set<String> = []
    /// When the "Repaired N other campaign(s)" summary was last written, and the count it
    /// carried. Twitch drops the same fields on most refreshes, so the summary is throttled.
    var lastOtherRepairLogAt: Date?
    var lastLoggedOtherRepairCount = 0

    /// After this many back-to-back stall windows with no verified progress and
    /// no external claim (and no failover streamer to try), a campaign is
    /// treated as non-earning and put on cooldown.
    static let nonEarningStallThreshold = 3
    /// Initial retry delay; repeated non-earning rounds double it up to two hours.
    static let nonEarningCooldownInterval: TimeInterval = 30 * 60
    static let nonEarningMaxCooldownInterval: TimeInterval = 2 * 60 * 60

    @discardableResult
    func coolDownNonEarningCampaign(_ campaignId: String) -> TimeInterval {
        let previous = campaignStallCooldownIntervals[campaignId]
        let interval = min(
            previous.map { $0 * 2 } ?? Self.nonEarningCooldownInterval,
            Self.nonEarningMaxCooldownInterval
        )
        campaignStallCooldownIntervals[campaignId] = interval
        campaignStallCooldownUntil[campaignId] = runtimeClock.deadline(after: interval)
        consecutiveStallsByCampaign[campaignId] = 0
        return interval
    }

    /// A confirmed non-earning stream loses preference for this campaign, on this account.
    /// Keep it available as a last resort when no other verified stream can serve the campaign.
    static let stalledChannelCooldownInterval: TimeInterval = 30 * 60
    var stalledChannelCooldownUntil: [String: [String: UInt64]] = [:]

    static func stalledChannelIdentity(_ channel: Channel) -> String {
        normalizedChannelIdentity(channel.login.isEmpty ? channel.id : channel.login)
    }

    func noteChannelStall(campaignId: String, channel: Channel) {
        stalledChannelCooldownUntil[campaignId, default: [:]][Self.stalledChannelIdentity(channel)] =
            runtimeClock.deadline(after: Self.stalledChannelCooldownInterval)
    }

    func isChannelOnStallCooldown(campaignId: String, channel: Channel) -> Bool {
        guard let until = stalledChannelCooldownUntil[campaignId]?[Self.stalledChannelIdentity(channel)] else {
            return false
        }
        return until > runtimeClock.nowNanoseconds()
    }

    /// An unverified emergency fallback must prove that it can earn within a few polls.
    /// Otherwise a Twitch verification outage could strand the miner on a guessed channel
    /// for the full general stall window.
    static let unverifiedSelectionPollLimit = 3
    static let unverifiedChannelCooldownInterval: TimeInterval = 10 * 60
    var unverifiedChannelCooldownUntil: [String: UInt64] = [:]

    /// Login of the channel currently being watched, kept alongside `currentChannelId` because
    /// the liveness cache is keyed by login and a PubSub stream-down only carries the ID.
    var currentChannelLogin: String?

    /// Most recent live channel considered by the `AvailableDrops` compatibility probe.
    /// That query can fail before a channel is selected, so `currentChannelLogin` alone
    /// cannot tell Safari which channel page would issue its replacement hash.
    var compatibilityRecoveryChannelLoginHint: String?

    /// How long a watch session may go without server-verified progress before its channel's
    /// liveness is re-checked directly.
    ///
    /// A crediting stream reports progress about once a minute, so a healthy session never
    /// reaches this and never spends the request. It exists for the case PubSub cannot cover:
    /// the stream-down arriving before the miner subscribed — or not at all — leaving the miner
    /// heartbeating a dark channel that Spade accepts without complaint. One diagnostic caught
    /// 132 accepted heartbeats over 2h13m against a channel that had gone offline four seconds
    /// before it was selected.
    static let watchLivenessRecheckInterval: TimeInterval = 5 * 60

    /// Consecutive once-a-minute current-drop polls that may report the same drop at the same
    /// minute count before the watch is treated as stalled, ahead of `maxExtraMinutes`.
    ///
    /// A channel can stay live and keep accepting heartbeats while Twitch stops crediting it —
    /// on 2026-10-07 `supertf` did exactly that and the full 15-minute window was spent before
    /// recovery moved to a channel that earned on the next minute. Twitch's own session context
    /// saying "still N minutes" six times running is direct evidence, not inference, so the
    /// recovery can run then. Six polls rather than fewer: poll and credit cadences are both
    /// about a minute and drift against each other, so two equal readings in a row are normal.
    static let flatProgressPollLimit = 6

    /// Updates the run of identical current-drop readings. Any change of drop or minutes, or a
    /// first reading, restarts the run at zero.
    static func flatProgressPolls(
        previous: (dropId: String, minutes: Int)?,
        current: (dropId: String, minutes: Int),
        count: Int
    ) -> Int {
        guard let previous,
              previous.dropId == current.dropId,
              previous.minutes == current.minutes else { return 0 }
        return count + 1
    }

    /// Whether the watch has stalled: the long-standing no-progress window, or Twitch reporting
    /// flat progress for `flatProgressPollLimit` polls while nothing else has credited either.
    static func isProgressStalled(
        stalledMinutes: Int,
        flatProgressPolls: Int,
        limit: Int = maxExtraMinutes,
        flatLimit: Int = flatProgressPollLimit
    ) -> Bool {
        stalledMinutes >= limit || (flatProgressPolls >= flatLimit && stalledMinutes >= flatLimit)
    }

    static func shouldAbandonUnverifiedSelection(
        isUnverified: Bool,
        emptyPolls: Int,
        limit: Int = unverifiedSelectionPollLimit
    ) -> Bool {
        isUnverified && emptyPolls >= limit
    }

    /// Drops an inventory merge newly settled as claimed, given what was unclaimed before it.
    ///
    /// Stall recovery asks this instead of re-testing raw benefit IDs. `DropsService.mergeInventory`
    /// is the only place allowed to decide what "claimed" means, because a benefit ID shared across
    /// tiers of one campaign proves a benefit was awarded somewhere and never that a particular tier
    /// awarded it. A second, looser reading of the same IDs disagreed with that verdict and reported
    /// phantom external claims that could never clear.
    static func newlyClaimedDrops(
        in drops: [Drop],
        unclaimedBeforeMerge: Set<String>
    ) -> [Drop] {
        drops.filter { $0.isClaimed && unclaimedBeforeMerge.contains($0.id) }
    }

    func resetProgressStallClock(at date: Date = Date()) {
        lastProgressUpdateAt = date
        lastProgressUpdateTick = runtimeClock.nowNanoseconds()
    }

    func progressStallElapsedSeconds() -> TimeInterval {
        runtimeClock.elapsedSeconds(since: lastProgressUpdateTick)
    }

    /// Whether a campaign is currently on a non-earning cooldown.
    static func isOnStallCooldown(
        _ campaignId: String,
        cooldowns: [String: UInt64],
        now: UInt64
    ) -> Bool {
        guard let until = cooldowns[campaignId] else { return false }
        return until > now
    }

    /// Registers one genuine stall window for a campaign and reports whether it
    /// has now stalled enough times to be treated as non-earning.
    static func registerGenuineStall(
        consecutiveStalls: Int,
        threshold: Int = nonEarningStallThreshold
    ) -> (updatedCount: Int, reachedThreshold: Bool) {
        let updated = consecutiveStalls + 1
        return (updated, updated >= threshold)
    }

    /// Clears any stall streak and cooldown for a campaign that just made
    /// server-verified progress, so it is treated as earning again.
    func noteCampaignProgress(_ campaignId: String?) {
        guard let campaignId else { return }
        if consecutiveStallsByCampaign[campaignId] != nil {
            consecutiveStallsByCampaign[campaignId] = 0
        }
        campaignStallCooldownUntil[campaignId] = nil
        campaignStallCooldownIntervals[campaignId] = nil
        if let identity = currentChannelLogin ?? session?.currentChannelId {
            stalledChannelCooldownUntil[campaignId]?[Self.normalizedChannelIdentity(identity)] = nil
        }
    }

    /// A higher-ranked campaign normally preempts the current session, but not
    /// while the active drop is within this many minutes of completing —
    /// abandoning it would strand the banked watch time (drop progress is
    /// per-campaign and is lost on switch).
    static let preemptionHoldMinutes = 10
    /// Unless the preempting campaign itself ends within this window; a scarce
    /// closing window (e.g. an esports broadcast) is worth the strand.
    static let preemptionImminentEndWindow: TimeInterval = 60 * 60

    static func shouldDeferPreemption(
        remainingMinutesOnActiveDrop: Int?,
        preemptorEndDate: Date,
        now: Date = Date()
    ) -> Bool {
        guard let remaining = remainingMinutesOnActiveDrop,
              remaining > 0, remaining <= preemptionHoldMinutes else { return false }
        return preemptorEndDate.timeIntervalSince(now) > preemptionImminentEndWindow
    }
    /// How often approved channels for ACL-restricted campaigns are re-probed while waiting.
    /// `ChannelLivenessCache.ttl` must stay strictly below this so a cached miss has always
    /// expired by the next probe, and the cache can never delay noticing a channel go live.
    static let aclProbeInterval: TimeInterval = 60
    /// How long Twitch may stay silent while a miner is watching before the ordered event stream
    /// reconciles against inventory. Real-time events are authoritative when they arrive; this
    /// only spends a request when they stop, so a healthy miner never pays for it.
    static let progressReconcileInterval: TimeInterval = 5 * 60

    /// How long real-time drop events may be unavailable before the outage is reported.
    ///
    /// Long enough to sit out an ordinary reconnect (the client's own backoff tops out well
    /// inside this) and short enough that a transport that is never coming back — a retired
    /// endpoint, a rejected topic — is visible within one reconcile cycle rather than never.
    static let defaultRealtimeEventsOutageGrace: TimeInterval = 10 * 60
    static let failoverCooldown: TimeInterval = 10 * 60
    static let noCandidateBackoffBaseInterval: UInt64 = 300 * 1_000_000_000
    // Reliability takes precedence over idle request reduction: a newly-started short campaign
    // must never wait 10–15 minutes to be discovered just because earlier scans were empty.
    static let noCandidateBackoffMaxInterval: UInt64 = 5 * 60 * 1_000_000_000

    /// The higher-ranked-but-unreachable campaign last reported for the current session, as
    /// "preemptor|current". The re-evaluation runs every five minutes, and repeating the same
    /// "staying on X" line each time filled the log (210 lines in one 18-hour export) without
    /// saying anything new; it is reported again only when either side changes.
    var lastUnreachablePreemptorNotice: String?
    /// Whether the empty-inventory claim check has already been logged since the last time
    /// something was claimable. Logged once per quiet stretch instead of every two minutes.
    var hasLoggedNoClaimableDrops = false
    /// Stops re-claiming an instance Twitch accepts but inventory never marks claimed.
    var repeatClaimGuard = RepeatClaimGuard()
    var repeatClaimGuardAccountId: String?

    /// Cache of all campaigns fetched during the last check
    public internal(set) var allCampaigns: [Campaign] = []
    var progressEventTracker = DropProgressEventTracker()

    /// Per-game live-channel probe results recorded as a side effect of channel selection,
    /// keyed by normalized game key. Used to keep campaigns whose game currently has no live,
    /// watch-mineable channel from out-ranking ones that do. Without this, a soon-to-expire
    /// limited-time campaign with no live stream can repeatedly preempt or starve an active
    /// game (e.g. Overwatch) under the end-date-first `.mineAll` ordering.
    var gameLiveProbes: [String: (hasLiveChannel: Bool, checkedAt: Date)] = [:]
    /// Consecutive failed *batches* of the approved-channel liveness query before it is treated
    /// as broken rather than unlucky. Counting completed scans rather than concurrent channel
    /// requests prevents one 30-channel fan-out from looking like 30 consecutive outages.
    /// Approved channels subscribed for stream-up while waiting. Twitch allows 50 topics
    /// per connection and the watch session needs its own, so this stays well clear of the
    /// ceiling rather than competing with the subscriptions mining depends on.
    static let monitoredRestrictedChannelLimit = 20
    /// Offset into the lower-priority approved channels. The most urgent half remains
    /// continuously monitored while the other half rotates between idle waits.
    var restrictedChannelMonitoringOffset = 0
    /// Channels subscribed for stream-up while waiting, so an arriving event can be told
    /// apart from one for the channel already being watched.
    var monitoredRestrictedChannelIds: Set<String> = []
    /// A PubSub stream-up is independent positive evidence that an approved channel is live.
    /// Keep it briefly so the rescan triggered by that event does not have to trust a broken
    /// GQL liveness query, then expire it in case a corresponding stream-down is lost.
    static let recentRestrictedStreamUpInterval: TimeInterval = 10 * 60
    var recentRestrictedStreamUpUntil: [String: UInt64] = [:]
    /// How often a stream's viewer count is worth a line. The PubSub `viewcount` push arrives
    /// roughly every ten seconds per watched channel, which made it 17% of a 16-hour Activity
    /// Log — 3,706 lines saying nothing but "PubSub is still delivering". That evidence is worth
    /// keeping (a silently dead PubSub is exactly the failure this log is read to find), so the
    /// line is throttled rather than dropped: still positive proof of delivery, at a rate that
    /// leaves the log readable.
    static let viewerCountLogInterval: TimeInterval = 5 * 60
    var nextViewerCountLogAt: [String: UInt64] = [:]
    static let approvedChannelProbeFailureThreshold = 3
    var consecutiveApprovedChannelProbeFailures = 0
    /// Whether the current run of failures was reported, so recovery clears exactly the
    /// incidents that were raised and stays quiet otherwise.
    var hasReportedApprovedChannelProbeFailure = false
    var lastApprovedChannelProbeFailure: (detail: String, at: Date)?

    /// How long a "no live channel" probe result keeps a game demoted before it is re-probed.
    /// Generous enough to span more than one campaign-check cycle so demotion is stable, short
    /// enough that a game coming online is picked up on the next full rescan.
    static let gameLiveProbeFreshness: TimeInterval = 15 * 60

    // Configuration
    let campaignCheckInterval: UInt64 = 300 * 1_000_000_000 // 5 minutes
    let claimCheckInterval: UInt64 = 2 * 60 * 1_000_000_000 // 2 minutes (conditional polling)
    /// Set when any progress source sees a drop reach its required minutes. The watch loop
    /// claims on its next tick instead of waiting out the two-minute claim cadence, which
    /// otherwise left a finished drop sitting at 100% for up to two minutes.
    var pendingClaimableDrop = false

    static func shouldRefreshClaimInventory(
        lastCheck: UInt64?,
        now: UInt64,
        interval: UInt64,
        forced: Bool
    ) -> Bool {
        if forced { return true }
        guard let lastCheck else { return true }
        guard now >= lastCheck else { return true }
        return now - lastCheck >= interval
    }

    /// The active-watch loop wakes on this cadence and fires each check on its
    /// own interval, so a 60s check actually happens every ~60s rather than
    /// being rounded up to the sum of a long sleep plus the claim wait.
    let watchLoopTickInterval: UInt64 = 10 * 1_000_000_000 // 10 seconds

    // Mining preferences (set from AppModel/Settings)
    var priorityGames: [String] = []
    var excludedGames: [String] = []
    var enableBadgesEmotes: Bool = false
    var showClaimNotifications: Bool = false
    var ignoredAccountLinkWarningGames: Set<String> = []
    var warnedUnlinkedPriorityGames: Set<String> = []
    /// Campaign and paid reward IDs already reported, expiring when the campaign ends.
    var subscriptionWarningKeys: [String: Date] = [:]
    /// Internal/test drops already reported as skipped. Twitch leaves them claimable
    /// indefinitely, so reporting on every two-minute inventory check was pure noise.
    var reportedInternalTestDropIds: Set<String> = []
    var failoverStreamers: [GameFailoverStreamer] = []
    var failoverCooldowns: [String: Date] = [:]
    var pendingFailoverTarget: PendingFailoverTarget?
    var avoidDuplicateStreams: Bool = false
    var prioritiseFollowedStreamers: Bool = false
    var streamOverrideLogin: String?
    /// True while watching the override streamer even though none of this miner's eligible
    /// drop campaigns are active on their channel (pure "watch them anyway" session).
    var streamOverrideWatchOnly: Bool = false
    /// Asks the manager to pick — and atomically reserve — one of `rankedChannelIds` for this
    /// miner, so two engines selecting in the same instant cannot land on the same stream.
    ///
    /// This deliberately hands the *choice* to the manager rather than asking it which channels
    /// are occupied. The read-then-choose shape it replaces had a window between the two: three
    /// miners re-picking together each saw the same occupancy snapshot, each "avoided" it, and
    /// all three converged on the same top-ranked free channel. Returning nil means the manager
    /// has no opinion and the engine should use its own best match.
    var channelAssignmentReservationProvider: (
        @Sendable (_ campaignId: String, _ rankedChannelIds: [String], _ viableChannelCount: Int) async -> String?
    )?

    struct PendingFailoverTarget: Sendable {
        let campaignId: String
        let streamerLogin: String
    }

    /// Returns this engine's DropsService so callers on other actors can create an AccountStateStore.
    func getDropsService() -> DropsService { dropsService }

    /// Returns this engine's API client for coordinator registration.
    func getAPIClient() -> TwitchAPIClient { apiClient }

    // MARK: - Callbacks
    
    public var onStatusChange: (@Sendable (SessionStatus) -> Void)?
    public var onCampaignUpdate: (@Sendable ([Campaign]) -> Void)?
    public var onProgressUpdate: (@Sendable (OverallProgress) -> Void)?
    /// Fires with the minutes of verified drop progress each observation added.
    public var onEarnedProgress: (@Sendable (Int) -> Void)?
    public var onDropClaimed: (@Sendable (Drop) -> Void)?
    public var onError: (@Sendable (TwitchMinerError) -> Void)?
    public var onLogMessage: (@Sendable (String) -> Void)?
    public var onOperationalEvent: (@Sendable (OperationalEvent) -> Void)?
    public var onLinkWarning: (@Sendable (String) -> Void)?
    public var onStreamOverrideChange: (@Sendable (String?) -> Void)?
    public var onGameChannelAvailability: (@Sendable (GameChannelAvailability) -> Void)?
    
    /// Stored here rather than in MinerEngine+Callbacks.swift, where its setter lives,
    /// only because an extension cannot declare stored properties.
    var miningStrategy: MiningStrategy = .mineAll

    // MARK: - Initialization

    public init(
        clientId: String,
        tokenStore: any TokenStore = TokenStoreFactory.makeDefault(),
        runtimeClock: RuntimeClock = .continuous,
        autoClaimPointsEnabled: @escaping @Sendable () async -> Bool = { true }
    ) {
        self.clientId = clientId
        self.runtimeClock = runtimeClock
        self.lastProgressUpdateTick = runtimeClock.nowNanoseconds()
        self.authService = TwitchAuthService(clientId: clientId, tokenStore: tokenStore)
        self.apiClient = TwitchAPIClient(authService: authService, clientId: clientId)
        self.dropsService = DropsService(apiClient: apiClient)
        self.watchSessionManager = WatchSessionManager(
            apiClient: apiClient, autoClaimPointsEnabled: autoClaimPointsEnabled
        )
        self.claimService = ClaimService(apiClient: apiClient, dropsService: dropsService, runtimeClock: runtimeClock)
        self.pubSubClient = PubSubClient()
        self.dropEventsService = DropEventsService(pubSubClient: pubSubClient)

        // Handle token refresh automatically for PubSub and API Client
        Task {
            await authService.setTokenRefreshHandler { [weak self = self] newToken in
                guard let self = self else { return }
                Task {
                    await self.apiClient.updateAccessToken(newToken)
                    await self.pubSubClient.updateAccessToken(newToken)
                    await self.log("Clients access token updated after refresh")
                }
            }
        }
    }

    /// A drop event as it arrives from Twitch's real-time channel.
    ///
    /// Modelled as one type so every event flows through a single ordered consumer. Each
    /// callback previously spawned its own unstructured `Task`, so events raced one another:
    /// `handleDropProgress` reads current progress, decides whether Twitch advanced, then
    /// refreshes — a read-modify-write that two concurrent events for the same drop could
    /// interleave, double-acknowledging or applying out of order.
    enum MiningEvent: Sendable {
        case dropProgress(DropProgressEvent, generation: UInt64)
        case dropClaim(DropClaimEvent)
        case streamDown(channelId: String)
        /// Current-session GQL samples share the same consumer as PubSub observations. This
        /// prevents a fresh poll and an event-triggered inventory refresh from updating the
        /// progress ledger along independent paths.
        case gqlProgress(DropProgressObservation, generation: UInt64)
        /// Periodic nudge to reconcile against Twitch's inventory, routed through the same
        /// consumer as real-time and current-session GQL progress.
        case reconcileTick
    }

    /// Serialises every drop event through one consumer.
    private var eventConsumerTask: Task<Void, Never>?
    private var eventTickTask: Task<Void, Never>?
    private var eventContinuation: AsyncStream<MiningEvent>.Continuation?

    /// Builds the ordered event stream and starts its single consumer.
    ///
    /// Real-time events, current-session GQL samples, and reconciliation ticks all use this
    /// stream rather than separate paths that have to agree. One consumer means one ordering,
    /// and cancellation is structural.
    private func startEventConsumer() {
        stopEventConsumer()

        // Mining signals must never be discarded. A dropped claim or stream-down event can
        // leave a miner watching the wrong channel or delay claiming an earned reward. The
        // producer is ordered at the PubSub receive loop, and this lossless stream keeps that
        // order until the single consumer handles each event.
        let (stream, continuation) = AsyncStream<MiningEvent>.makeStream(bufferingPolicy: .unbounded)
        eventContinuation = continuation

        let eventConsumerLifetime = RuntimeLifecycleDiagnostics.shared.track(.eventConsumer)
        eventConsumerTask = Task { [weak self] in
            defer { eventConsumerLifetime.finish() }
            for await event in stream {
                if Task.isCancelled { return }
                guard let self else { return }
                await self.handle(event)
            }
        }

        let clock = runtimeClock
        let eventTickLifetime = RuntimeLifecycleDiagnostics.shared.track(.eventTick)
        eventTickTask = Task { [weak self] in
            defer { eventTickLifetime.finish() }
            let ticks = AsyncTimerSequence(
                interval: .seconds(Self.progressReconcileInterval),
                clock: clock
            )
            for await _ in ticks {
                guard !Task.isCancelled, let self else { return }
                await self.enqueueMiningEvent(.reconcileTick)
            }
        }
    }

    /// Adds an event from an ordered producer. This actor hop is intentionally short: the
    /// PubSub receive loop must be able to continue reading PONGs while slow network work is
    /// performed by the separate consumer task.
    private func enqueueDropProgress(_ event: DropProgressEvent) {
        enqueueMiningEvent(.dropProgress(event, generation: watchGeneration))
    }

    func enqueueMiningEvent(_ event: MiningEvent) {
        eventContinuation?.yield(event)
    }

    /// Handles one event. Called only from the single consumer, so these never overlap.
    func handle(_ event: MiningEvent) async {
        switch event {
        case .dropProgress(let progress, let generation):
            guard generation == watchGeneration else { return }
            await handleDropProgress(progress)
        case .dropClaim(let claim):
            await handleDropClaim(claim)
        case .streamDown(let channelId):
            await handleStreamDown(channelId)
        case .gqlProgress(let observation, let generation):
            guard generation == watchGeneration else { return }
            await handleGQLProgress(observation)
        case .reconcileTick:
            // A safety net, not a poll. When PubSub is healthy this costs nothing: real-time
            // progress keeps resetting the stall clock, and the guard below never fires. It only
            // spends a request when the miner is watching and Twitch has gone quiet for longer
            // than an interval — the exact signature of the silent-PubSub failure that left the
            // whole fleet earning nothing while appearing healthy.
            guard isRunning,
                  session?.status == .watching, !streamOverrideWatchOnly,
                  let campaignId = session?.currentCampaignId,
                  progressStallElapsedSeconds() >= Self.progressReconcileInterval else { return }

            log("No drop progress from Twitch for \(Int(progressStallElapsedSeconds()))s while watching — reconciling against inventory.")
            await refreshCampaignProgress(campaignId: campaignId, context: "silent-progress reconcile")
        }
    }

    /// Stream-state logging. Kept off the ordered path — see `configureDropEventsService`.
    private func logStreamState(_ event: StreamStateEvent) {
        switch event.kind {
        case .up:
            log("Stream \(event.channelId) is LIVE")
            // An approved channel for a campaign we are waiting on just started. Waking now
            // is the whole point of subscribing: these windows are short, and the next
            // scheduled probe is up to a minute away.
            if monitoredRestrictedChannelIds.contains(event.channelId) {
                recentRestrictedStreamUpUntil[event.channelId] = runtimeClock.deadline(
                    after: Self.recentRestrictedStreamUpInterval
                )
                log("An approved channel for a restricted campaign went live — re-checking immediately.")
                shouldRescanCampaigns = true
            }
        case .down:
            recentRestrictedStreamUpUntil.removeValue(forKey: event.channelId)
            nextViewerCountLogAt.removeValue(forKey: event.channelId)
            log("Stream \(event.channelId) went OFFLINE")
        case .viewcount(let count):
            let due = nextViewerCountLogAt[event.channelId]
            guard due == nil || runtimeClock.hasReached(due!) else { return }
            nextViewerCountLogAt[event.channelId] = runtimeClock.deadline(
                after: Self.viewerCountLogInterval
            )
            log("Stream \(event.channelId) viewers: \(count)")
        case .commercial(let duration):
            log("Stream \(event.channelId) commercial: \(duration)s")
        }
    }

    private func stopEventConsumer() {
        eventContinuation?.finish()
        eventContinuation = nil
        eventConsumerTask?.cancel()
        eventConsumerTask = nil
        eventTickTask?.cancel()
        eventTickTask = nil
    }

    /// Configure DropEventsService callbacks. Call this after init but before start().
    private func configureDropEventsService() async {
        // `DropEventsService` awaits these short actor hops from its ordered receive loop. This
        // maintains Twitch's delivery order without making socket reading wait for a claim or
        // inventory refresh.
        await dropEventsService.setDropProgressHandler { [weak self] event in
            await self?.enqueueDropProgress(event)
        }

        await dropEventsService.setDropClaimHandler { [weak self] event in
            await self?.enqueueMiningEvent(.dropClaim(event))
        }

        await dropEventsService.setStreamDownHandler { [weak self] channelId in
            await self?.enqueueMiningEvent(.streamDown(channelId: channelId))
        }

        // Deliberately NOT routed through the mining event stream: `viewcount` fires repeatedly
        // and must not delay claims or progress. DropEventsService still awaits this short actor
        // hop, preserving socket order now that stream-up/down update recent live evidence.
        await dropEventsService.setStreamStateHandler { [weak self] event in
            await self?.logStreamState(event)
        }

        // Real-time delivery is best-effort (see `PubSubClient`), so its state is telemetry the
        // engine reports rather than something mining depends on. Without this the transport can
        // die — including for good, if Twitch retires the endpoint — while every other signal
        // still reads healthy.
        await pubSubClient.setConnectionStateHandler { [weak self] connected in
            await self?.noteRealtimeEvents(connected: connected)
        }

        // Configure the service to receive messages
        await dropEventsService.configure()
    }

    // MARK: - Real-time transport health

    /// Records a PubSub connection transition and reports a *sustained* outage.
    ///
    /// Reconnects are routine and must not raise anything: only an outage that outlives
    /// `realtimeEventsOutageGrace` is reported, and it is withdrawn as soon as the socket is
    /// back. Mining is unaffected either way — the reconcile tick keeps progress correct — so
    /// this exists to make the degraded mode legible instead of silent.
    func noteRealtimeEvents(connected: Bool, detail: String? = nil) {
        if connected {
            realtimeEventsOutageTask?.cancel()
            realtimeEventsOutageTask = nil
            realtimeEventsOfflineSince = nil
            if realtimeEventsOutageReported {
                realtimeEventsOutageReported = false
                log("Real-time drop events are back.")
                onOperationalEvent?(.realtimeEventsRestored)
            }
            return
        }

        // Already counting down (or already reported) — don't restart the clock on every retry.
        guard realtimeEventsOfflineSince == nil else { return }
        let since = Date()
        realtimeEventsOfflineSince = since
        let reason = detail
        let grace = realtimeEventsOutageGrace
        realtimeEventsOutageTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(grace * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.reportRealtimeEventsOutage(since: since, detail: reason)
        }
    }

    private func reportRealtimeEventsOutage(since: Date, detail: String?) {
        // A reconnect between scheduling and firing clears `realtimeEventsOfflineSince`.
        guard realtimeEventsOfflineSince == since, !realtimeEventsOutageReported else { return }
        realtimeEventsOutageReported = true
        let minutes = max(1, Int(Date().timeIntervalSince(since) / 60))
        let summary = detail.map { "Real-time drop events offline for \(minutes)m: \($0)" }
            ?? "Real-time drop events offline for \(minutes)m"
        log("Warning: \(summary). Drop progress is being reconciled from Twitch periodically instead — mining continues, but figures update in batches.")
        Logger.engine.error("PubSub unavailable for \(minutes)m for \(self.currentAccount?.username ?? "unknown")")
        onOperationalEvent?(.realtimeEventsOffline(detail: summary))
    }
    
    // MARK: - Public API
    
    /// Pre-load an already-authenticated account (call before start() when account is known).
    /// This bypasses the keychain reload in start() and avoids the isTokenValid check.
    public func setAccount(_ account: Account) async {
        self.currentAccount = account
        if let clientID = account.authenticationContext?.clientID {
            AccountClientRegistry.shared.record(clientID, for: account.id)
        }
        await authService.setCurrentAccount(account)
        await authService.setAccountId(account.id)
        await apiClient.setAuthenticationContext(account.authenticationContext)
        await apiClient.setAccountId(account.id)
        await apiClient.setSharedCampaignCatalogProvider(account.isOperator)
        await dropsService.setAccountId(account.id)
        await apiClient.updateAccessToken(account.accessToken)
        await apiClient.setUserLogin(account.username)
        await pubSubClient.updateAccessToken(account.accessToken)
        await watchSessionManager.setAuthenticationContext(account.authenticationContext)
        await watchSessionManager.setUserId(account.id)

        // A renewal can finish before the manager has even seen the error. Wake only
        // this engine's rejected request, without interrupting a healthy watch.
        if case .browser(let browser) = account.authenticationContext {
            if appliedBrowserGeneration != browser.generation {
                appliedBrowserGeneration = browser.generation
                integrityRetryDelay?.cancel()
            }
        } else {
            appliedBrowserGeneration = nil
        }
    }

    /// Changes whether this account supplies the host-wide, scrubbed campaign catalogue.
    /// Authentication and all viewer-specific mining state remain owned by each miner.
    public func setSharedCampaignCatalogProvider(_ enabled: Bool) async {
        await apiClient.setSharedCampaignCatalogProvider(enabled)
    }

    /// Starts the mining engine
    public func start() async throws {
        guard !isRunning else {
            throw TwitchMinerError.watchSessionFailed("Engine already running")
        }

        // Startup timing is logged because the wait before the first watch is made of
        // several network round trips whose individual costs are otherwise invisible.
        let startedAt = Date()

        isRunning = true
        let workerTaskID = UUID().uuidString
        startingWorkerID = workerTaskID
        defer {
            if startingWorkerID == workerTaskID { startingWorkerID = nil }
        }
        watchGeneration &+= 1
        session = MiningSession()
        progressEventTracker = DropProgressEventTracker()
        lastClaimInventoryCheckTick = nil
        monitoredRestrictedChannelIds.removeAll()
        recentRestrictedStreamUpUntil.removeAll()
        resetProgressStallClock()
        warnedUnlinkedPriorityGames.removeAll()
        startEventConsumer()
        onOperationalEvent?(.workerStarted(taskID: workerTaskID))

        transition(to: .authenticating)
        log("Starting SwiftMinerCore — engine \(MinerEngineVersion.summary)")

        // Use pre-loaded account if available, otherwise try keychain.
        // Load even if the token appears expired — refreshTokenIfNeeded() will
        // transparently refresh it when getAccessToken() is called below.
        if currentAccount == nil {
            let saved: Account?
            do {
                saved = try await authService.loadSavedAccount()
            } catch {
                try checkStartup(workerTaskID)
                isRunning = false
                stopEventConsumer()
                if error is CancellationError { throw error }
                throw TwitchMinerError.keychainError("Could not read the saved account. Check access to the credential store.")
            }
            try checkStartup(workerTaskID)
            currentAccount = saved
        }

        guard let account = currentAccount else {
            log("No valid authentication found. Please authenticate first.")
            isRunning = false
            stopEventConsumer()
            throw TwitchMinerError.authenticationFailed("No valid credentials. Please call authenticate() first.")
        }
        log("Authenticated as \(account.username)")
        
        await watchSessionManager.setErrorHandler { [weak self] error in
            guard let self else { return }
            Task {
                await self.handleWatchSessionError(error)
            }
        }
        await watchSessionManager.setHeartbeatSentHandler { [weak self] session in
            guard let self else { return }
            Task {
                await self.handleWatchHeartbeatSent(session)
            }
        }

        // Configure PubSub/DropEventsService
        try checkStartup(workerTaskID)
        await configureDropEventsService()
        try checkStartup(workerTaskID)

        // Load token into apiClient (required before any GQL requests) and PubSub.
        // Token acquisition and the PubSub connection are attempted separately: a token failure
        // used to skip the connect call *and* the client updates below it, silently leaving the
        // whole fleet on polling with no real-time drop progress and nothing surfaced to the user.
        let tokenStartedAt = Date()
        do {
            let token = try await apiClient.getAccessToken()
            try checkStartup(workerTaskID)
            log("Access credentials loaded in \(Self.elapsed(since: tokenStartedAt))")
            await apiClient.updateAccessToken(token)
            await pubSubClient.updateAccessToken(token)
        } catch {
            try checkStartup(workerTaskID)
            log("Could not load access token: \(error.localizedDescription)")
            // A rejected token cannot be recovered by retrying the watch loop; it needs the user.
            if let minerError = error as? TwitchMinerError {
                if Self.requiresManualReauthentication(minerError) {
                    onError?(minerError)
                    await pauseForManualReauthentication()
                    throw minerError
                }
            }
        }

        try checkStartup(workerTaskID)
        let pubSubStartedAt = Date()
        do {
            try await pubSubClient.connect()
            log("PubSub connected in \(Self.elapsed(since: pubSubStartedAt))")
        } catch {
            try checkStartup(workerTaskID)
            log("[Realtime] Retry: initial connection unavailable (will retry during watch loop): \(error.localizedDescription)")
            // A connection that never comes up produces no state *change*, so start the
            // outage clock here as well — otherwise the one failure mode that matters most,
            // real-time events never working at all, is the one nothing reports.
            noteRealtimeEvents(connected: false, detail: error.localizedDescription)
        }

        try checkStartup(workerTaskID)
        // Pass user info to services
        if let account = currentAccount {
            await watchSessionManager.setUserId(account.id)
            await apiClient.setUserLogin(account.username)
            await apiClient.setAccountId(account.id)
            await authService.setAccountId(account.id)
            await dropsService.setAccountId(account.id)
        }

        try checkStartup(workerTaskID)
        log("Engine ready in \(Self.elapsed(since: startedAt)); handing over to the mining loop")

        // Start main mining loop
        let miningWorkerLifetime = RuntimeLifecycleDiagnostics.shared.track(.miningWorker)
        mainTask = Task { [weak self] in
            defer { miningWorkerLifetime.finish() }
            guard let self = self else { return }
            await self.runMiningLoop()
        }
        onOperationalEvent?(.stateUpdate)

        // Start maintenance loop (30 minute intervals)
        startMaintenanceLoop()
    }
    
    static func elapsed(since start: Date) -> String {
        String(format: "%.2fs", Date().timeIntervalSince(start))
    }

    private func checkStartup(_ id: String) throws {
        guard isRunning, startingWorkerID == id else { throw CancellationError() }
    }

    /// Stops the mining engine
    public func stop() async {
        startingWorkerID = nil
        log("Stopping miner...")
        isRunning = false
        watchGeneration &+= 1
        progressEventTracker = DropProgressEventTracker()
        stopEventConsumer()
        mainTask?.cancel()
        mainTask = nil
        maintenanceTask?.cancel()
        maintenanceTask = nil
        
        await stopRealtimeEvents()
        
        await watchSessionManager.stopWatching()
        endActiveWatchActivity()
        
        session?.endedAt = Date()
        
        transition(to: .stopped)
        onOperationalEvent?(.workerStopped)
    }

    /// Unsubscribing alone leaves the socket's receive, ping, and reconnect tasks alive,
    /// retaining the transport after its engine is replaced. Close it on every terminal pause.
    private func stopRealtimeEvents() async {
        try? await dropEventsService.stopWatching()
        await pubSubClient.disconnect()

        // Disconnect awaits the state callback, which can start an outage countdown. Clear
        // it afterwards so an intentional shutdown never reports a real-time outage.
        realtimeEventsOutageTask?.cancel()
        realtimeEventsOutageTask = nil
        realtimeEventsOfflineSince = nil
        realtimeEventsOutageReported = false
        monitoredRestrictedChannelIds.removeAll()
        recentRestrictedStreamUpUntil.removeAll()
    }
    
    /// Initiates device code authentication flow
    public func authenticate() async throws -> DeviceAuthInfo {
        let deviceResponse = try await authService.initiateDeviceFlow()
        
        // Start polling in background
        Task {
            do {
                let account = try await authService.pollForToken(
                    deviceCode: deviceResponse.deviceCode,
                    interval: deviceResponse.interval
                )
                currentAccount = account
                log("Successfully authenticated as \(account.username)")
            } catch {
                handleError(error as? TwitchMinerError ?? .unknown(error.localizedDescription))
            }
        }
        
        return DeviceAuthInfo(
            userCode: deviceResponse.userCode,
            verificationURL: deviceResponse.verificationURI,
            expiresIn: deviceResponse.expiresIn
        )
    }
    
    /// Triggers an immediate campaign rescan and potential channel switch.
    /// Wakes the engine from idle sleep or breaks the current watch session.
    public func forceRefresh() async {
        log("Forcing immediate campaign rescan...")
        if let integrityRetryDelay {
            integrityRetryDelay.cancel()
            return
        }
        shouldRescanCampaigns = true
        // A fresh worker already has a campaign scan in flight. Interrupting its
        // first watch setup here used to race the new session against cleanup.
        // Once a session exists, switching away is safe and makes the refresh
        // immediate; otherwise the in-flight initial scan satisfies the request.
        if await watchSessionManager.currentSession != nil {
            shouldSwitchChannel = true
        }
        onOperationalEvent?(.stateUpdate)
    }

    public func forceInventoryRefresh() async throws {
        let inventoryService = await dropsService.getInventoryService()
        let snapshot = try await inventoryService.fetchInventory(forceRefresh: true)
        syncCampaigns(with: snapshot)
        recordActivityEvent(.recoveryComplete, "Forced inventory refresh completed")
        onOperationalEvent?(.inventoryRefresh)
        if let progress = try? await dropsService.getOverallProgress() {
            onProgressUpdate?(progress)
        }
    }

    /// Refreshes the token and rebuilds the session on top of it.
    ///
    /// This is supervisor recovery stage 3, so it only runs on a miner that has already been
    /// found stalled. The PubSub reconnect below used to be `try?` followed unconditionally by
    /// "refresh completed": a failed reconnect handed the miner back to the supervisor looking
    /// recovered while real-time drop progress was dead and only GraphQL polling remained. That
    /// GraphQL-healthy/PubSub-dead pairing is the shape earning losses take, and it is exactly
    /// what the startup path at `startPubSub` already refuses to hide.
    public func refreshAuthenticationSession() async throws {
        let token = try await authService.refreshTokenIfNeeded()
        await apiClient.updateAccessToken(token)
        await pubSubClient.updateAccessToken(token)
        if let account = currentAccount {
            await apiClient.setUserLogin(account.username)
            await apiClient.setAccountId(account.id)
            await authService.setAccountId(account.id)
        }

        var pubSubReconnected = true
        do {
            try await pubSubClient.connect()
            log("PubSub reconnected after authentication refresh")
        } catch {
            // Not thrown: the token refresh above did succeed, and failing the whole recovery
            // would discard that. The watch loop reconnects PubSub on its next cycle. But the
            // miner is on polling-only progress until it does, and that has to be visible.
            pubSubReconnected = false
            log("[Realtime] Polling: reconnect unavailable after authentication refresh: \(error.localizedDescription). Real-time drop progress is unavailable until the watch loop reconnects.")
            noteRealtimeEvents(connected: false, detail: error.localizedDescription)
        }

        onOperationalEvent?(.authRefreshed)
        log(pubSubReconnected
            ? "Authentication/session refresh completed"
            : "Authentication/session refresh completed without PubSub")
    }

    /// Claims all ready drops immediately
    public func claimAllDrops() async throws {
        guard isRunning else {
            throw TwitchMinerError.sessionNotStarted
        }

        _ = await claimReadyDrops(forceInventoryRefresh: true)
    }

    /// Gets current overall progress
    public func getCurrentProgress() async throws -> OverallProgress {
        guard isRunning else {
            throw TwitchMinerError.sessionNotStarted
        }

        let rawProgress = try await dropsService.getOverallProgress()
        
        // Strict prioritisation contract: Filter progress to prioritised games only.
        let priorityMatcher = PriorityGameMatcher(priorityGames)
        let filteredCampaigns = rawProgress.campaigns.filter { cp in
            priorityMatcher.matches(gameId: "", gameName: cp.gameName)
        }
        
        // Re-calculate totals based on filtered set
        let totalDrops = filteredCampaigns.reduce(0) { $0 + $1.totalDrops }
        let claimedDrops = filteredCampaigns.reduce(0) { $0 + $1.claimedDrops }
        let totalWatchTime = filteredCampaigns.reduce(0) { total, cp in
            total + cp.dropProgress.reduce(0) { $0 + $1.currentMinutes }
        }
        
        return OverallProgress(
            totalCampaigns: filteredCampaigns.count,
            activeCampaigns: filteredCampaigns.count,
            totalDrops: totalDrops,
            claimedDrops: claimedDrops,
            pendingDrops: max(0, totalDrops - claimedDrops),
            totalWatchTimeMinutes: totalWatchTime,
            campaigns: filteredCampaigns
        )
    }
    /// Current mining session info
    public var currentSession: MiningSession? {
        get async { session }
    }
    
    /// The ID of the campaign currently being watched
    public var currentCampaignId: String? {
        get async { session?.currentCampaignId }
    }
    
    public var isActive: Bool {
        isRunning
    }

    // MARK: - Private Methods

    func handleError(_ error: TwitchMinerError) {
        log("Error: \(error.localizedDescription)")
        let isFatal = Self.shouldReportFatalError(error)
        if isFatal {
            transition(to: .error)
            onError?(error)
        }

        // Don't stop for recoverable errors
        switch error {
        case .integrityRejected:
            // The worker is still alive. Show the rejection without reporting a
            // worker failure that can outlive the successful retry.
            transition(to: .error)
        case .networkError, .rateLimited:
            log("Will retry...")
        case .apiError(let statusCode, _) where statusCode == 408
            || statusCode == 425
            || statusCode == 429
            || (500...599).contains(statusCode):
            log("Temporary Twitch failure; will retry...")
        default:
            break
        }
    }

    /// Stops background work after Twitch has rejected the saved session.  This
    /// deliberately does not discard the credentials: the reconnect sheet needs
    /// the existing account identity to replace them safely.  It does, however,
    /// prevent the five-minute campaign loop from repeatedly issuing the same
    /// rejected request while the app is waiting for the user.
    func pauseForManualReauthentication() async {
        guard isRunning else { return }

        isRunning = false
        watchGeneration &+= 1
        progressEventTracker = DropProgressEventTracker()
        stopEventConsumer()
        maintenanceTask?.cancel()
        maintenanceTask = nil
        await stopRealtimeEvents()
        await watchSessionManager.stopWatching()
        endActiveWatchActivity()
        if session?.status != .error { transition(to: .error) }
        session?.endedAt = Date()
        log("Twitch rejected the saved session. Mining is paused until this account is reconnected.")
    }

    func log(_ message: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let timestamp = formatter.string(from: Date())
        onLogMessage?("[\(timestamp)] \(message)")
    }

    func dropLabel(for dropId: String, campaignId: String?) -> String {
        findDrop(dropId: dropId, campaignId: campaignId)?.name ?? dropId
    }

    func requiredMinutes(for dropId: String, campaignId: String?) -> Int? {
        findDrop(dropId: dropId, campaignId: campaignId)?.requiredMinutes
    }

    // MARK: - Stall Tracking
    
    public struct StallState: Sendable {
        public let minutesSinceLastProgress: Int
        public let isStalled: Bool
        public let recoveryAction: MinerManager.StallRecoveryAction?
        public let lastSwitchReason: MinerManager.SwitchReason?
        public let lastSwitchAt: Date?
        public let currentChannelName: String?
        public let currentChannelId: String?
    }
    
    var lastSwitchReason: MinerManager.SwitchReason?
    var lastSwitchAt: Date?
    var currentChannelName: String?
    var currentChannelId: String?
}

// MARK: - Supporting Types

public struct DeviceAuthInfo: Sendable {
    public let userCode: String
    public let verificationURL: URL
    public let expiresIn: Int
    
    public var displayMessage: String {
        """
        Please visit: \(verificationURL.absoluteString)
        Enter code: \(userCode)
        Code expires in \(expiresIn / 60) minutes
        """
    }
}

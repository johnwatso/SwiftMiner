import Foundation
import zlib

actor SharedTwitchLookupCache {
    static let shared = SharedTwitchLookupCache()

    private struct Entry<Value: Sendable>: Sendable {
        let value: Value
        let expiresAt: Date
    }

    struct CampaignMetadataResolution: Sendable {
        let campaign: Campaign
        let loadedByCaller: Bool
    }

    struct CampaignCatalogSnapshot: Sendable {
        let campaigns: [Campaign]
        let sourceAccountID: String
        let publishedAt: Date
    }

    private struct CampaignMetadataRefresh {
        let id: UUID
        let task: Task<Campaign, Error>
    }

    private var campaignMetadataById: [String: Entry<Campaign>] = [:]
    private var campaignMetadataRefreshes: [String: CampaignMetadataRefresh] = [:]
    private var campaignCatalog: Entry<CampaignCatalogSnapshot>?
    private var liveChannelsByLookup: [String: Entry<[Channel]>] = [:]
    private var slugCandidatesByLookup: [String: Entry<[String]>] = [:]

    private let maxCampaignMetadataEntries = 600
    private let maxLiveChannelEntries = 200
    private let maxSlugCandidateEntries = 200

    func campaignMetadata(for key: String, now: Date = Date()) -> Campaign? {
        entryValue(from: campaignMetadataById, key: key, now: now)
    }

    func storeCampaignMetadata(_ campaign: Campaign, key: String, ttl: TimeInterval) {
        prune(&campaignMetadataById, maxEntries: maxCampaignMetadataEntries)
        campaignMetadataById[key] = Entry(value: campaign, expiresAt: Date().addingTimeInterval(ttl))
    }

    /// Coalesces the same safe, campaign-global detail lookup across miner accounts.
    /// The initiating account receives its full response; waiters receive only the scrubbed
    /// metadata copy so progress, claims, and account-link state never cross accounts.
    func resolveCampaignMetadata(
        for key: String,
        ttl: @escaping @Sendable (Campaign) -> TimeInterval,
        load: @escaping @Sendable () async throws -> Campaign
    ) async throws -> CampaignMetadataResolution {
        let now = Date()
        if let cached = campaignMetadata(for: key, now: now) {
            return CampaignMetadataResolution(campaign: cached, loadedByCaller: false)
        }

        if let refresh = campaignMetadataRefreshes[key] {
            let detailed = try await refresh.task.value
            return CampaignMetadataResolution(
                campaign: TwitchAPIClient.sharedCampaignMetadata(from: detailed),
                loadedByCaller: false
            )
        }

        let refreshID = UUID()
        let task = Task { try await load() }
        campaignMetadataRefreshes[key] = CampaignMetadataRefresh(id: refreshID, task: task)

        do {
            let detailed = try await task.value
            if campaignMetadataRefreshes[key]?.id == refreshID {
                storeCampaignMetadata(
                    TwitchAPIClient.sharedCampaignMetadata(from: detailed),
                    key: key,
                    ttl: ttl(detailed)
                )
                campaignMetadataRefreshes.removeValue(forKey: key)
            }
            return CampaignMetadataResolution(campaign: detailed, loadedByCaller: true)
        } catch {
            if campaignMetadataRefreshes[key]?.id == refreshID {
                campaignMetadataRefreshes.removeValue(forKey: key)
            }
            throw error
        }
    }

    /// Publishes only campaign-global facts. The scrub happens here, rather than relying on
    /// every caller to remember it, because this snapshot is deliberately read by other users'
    /// miners. OAuth, progress, claims, account linkage and per-miner priority never enter it.
    func storeCampaignCatalog(
        _ campaigns: [Campaign],
        sourceAccountID: String,
        ttl: TimeInterval,
        now: Date = Date()
    ) {
        guard !campaigns.isEmpty else { return }
        let scrubbed = CampaignMergeEngine.deduplicatedByID(
            campaigns.map(TwitchAPIClient.sharedCampaignMetadata(from:))
        )
        let snapshot = CampaignCatalogSnapshot(
            campaigns: scrubbed,
            sourceAccountID: sourceAccountID,
            publishedAt: now
        )
        campaignCatalog = Entry(value: snapshot, expiresAt: now.addingTimeInterval(ttl))
    }

    func campaignCatalogSnapshot(now: Date = Date()) -> CampaignCatalogSnapshot? {
        guard let campaignCatalog, campaignCatalog.expiresAt > now else { return nil }
        return campaignCatalog.value
    }

    func removeCampaignCatalog() {
        campaignCatalog = nil
    }

    func liveChannels(for key: String, now: Date = Date()) -> [Channel]? {
        entryValue(from: liveChannelsByLookup, key: key, now: now)
    }

    func storeLiveChannels(_ channels: [Channel], key: String, ttl: TimeInterval) {
        prune(&liveChannelsByLookup, maxEntries: maxLiveChannelEntries)
        liveChannelsByLookup[key] = Entry(value: channels, expiresAt: Date().addingTimeInterval(ttl))
    }

    func slugCandidates(for key: String, now: Date = Date()) -> [String]? {
        entryValue(from: slugCandidatesByLookup, key: key, now: now)
    }

    func storeSlugCandidates(_ slugs: [String], key: String, ttl: TimeInterval) {
        prune(&slugCandidatesByLookup, maxEntries: maxSlugCandidateEntries)
        slugCandidatesByLookup[key] = Entry(value: slugs, expiresAt: Date().addingTimeInterval(ttl))
    }

    private func entryValue<Value: Sendable>(
        from cache: [String: Entry<Value>],
        key: String,
        now: Date
    ) -> Value? {
        guard let entry = cache[key], entry.expiresAt > now else { return nil }
        return entry.value
    }

    private func prune<Value: Sendable>(_ cache: inout [String: Entry<Value>], maxEntries: Int) {
        let now = Date()
        let expired = cache.compactMap { key, entry in
            entry.expiresAt <= now ? key : nil
        }
        for key in expired {
            cache.removeValue(forKey: key)
        }

        let overflowCount = cache.count - maxEntries
        guard overflowCount > 0 else { return }

        let keysToDrop = cache
            .sorted { $0.value.expiresAt < $1.value.expiresAt }
            .prefix(overflowCount)
            .map(\.key)
        for key in keysToDrop {
            cache.removeValue(forKey: key)
        }
    }
}

/// Twitch API Client supporting both GraphQL and REST endpoints
public actor TwitchAPIClient {
    /// The client ID used before an account is attached, and for accounts added before the
    /// client registry existed.
    private let defaultClientId: String
    /// Avoid retrying a missing Helix route for each keystroke. Retry it after five minutes.
    private var categorySearchHelixUnavailableUntil: Date = .distantPast

    /// The client this account's token was issued to. Resolved per request so re-signing an
    /// account in with a different client takes effect without rebuilding its engine.
    var clientId: String {
        authenticationContext?.clientID
            ?? accountId.flatMap { AccountClientRegistry.shared.clientId(for: $0) }
            ?? defaultClientId
    }

    /// Whether this account's token can read the drops dashboard. TV-issued tokens cannot, so
    /// their campaigns are discovered from live channels instead.
    var canReadDropsDashboard: Bool {
        TwitchClientIDs.canReadDropsDashboard(clientId)
    }

    /// Origin matching the first-party client that issued this account's token.
    var clientOrigin: String {
        TwitchClientIDs.origin(for: clientId)
    }

    var accountId: String?
    /// Only the account explicitly designated as this host's operator may publish the shared
    /// catalogue. A TV-session operator simply cannot publish; its normal fallback is unchanged.
    var publishesSharedCampaignCatalog = false

    /// Prioritised games searched on live channels when this account cannot read the drops
    /// dashboard, and the last result of that search.
    var campaignDiscoveryGames: [String] = []
    var discoveredCampaigns: DiscoveredCampaignsCacheEntry?
    /// Every campaign ID discovery has returned, from either pass.
    var discoveredCampaignIDs: Set<String> = []
    var provisionalDiscoveredCampaigns: DiscoveredCampaignsCacheEntry?
    var fullDiscoveryTask: Task<Void, Never>?
    /// Invalidates late results when priorities change during an in-flight all-games pass.
    var campaignDiscoveryGeneration: UInt64 = 0

    struct DiscoveredCampaignsCacheEntry {
        let campaigns: [Campaign]
        let expiresAt: Date
    }
    private let authService: TwitchAuthService
    private var accessToken: String
    private let session: URLSession
    /// Retained by the session while it emits transport metrics. Nil for injected test sessions,
    /// whose delegate behaviour must remain entirely under the test's control.
    private let transportMetricsCollector: TwitchHTTPTransportMetricsCollector?
    private let requestCoordinator: TwitchRequestCoordinator
    private let requestCoordinatorClientID = UUID().uuidString
    private let runtimeClock: RuntimeClock
    private let retryJitterFactor: @Sendable () -> Double
    private let queryHashStore: TwitchQueryHashStore
    private var hlsPlaybackTokens: [String: (value: String, signature: String, expiresAt: Date)] = [:]

    /// Android User-Agent that matches the Android client ID. Starts as a
    /// random pick for pre-login traffic; swapped to a sticky-per-account UA
    /// from the shared pool once `setAccountId(_:)` is called.
    private var userAgent = TwitchClientFingerprint.randomAndroidUserAgent()

    /// The first-party surface that issued the current account's token. Browser sessions carry
    /// more than a client ID: protected requests must keep the browser's user agent, device
    /// identity and integrity context together or Twitch sees a synthetic mixture of clients.
    private var authenticationContext: TwitchAuthenticationContext?

    /// Switches this client's UA to the sticky allocation for `accountId` so
    /// auth/api/spade traffic for the same miner share a fingerprint and
    /// concurrent miners spread across the pool.
    public func setAccountId(_ accountId: String) {
        self.accountId = accountId
        if case .browser(let browser) = authenticationContext {
            userAgent = browser.userAgent
        } else {
            userAgent = TwitchClientFingerprint.shared.userAgent(for: accountId)
        }
    }

    /// Applies the credential's complete first-party fingerprint before any authenticated
    /// request is sent. A fresh browser context also seeds the short-lived integrity cache;
    /// once that token expires, ``getIntegrityToken()`` renews it with the scoped SDK cookie.
    public func setAuthenticationContext(_ context: TwitchAuthenticationContext?) {
        authenticationContext = context
        integrityToken = nil
        integrityTokenExpiry = .distantPast

        guard case .browser(let browser) = context else { return }
        userAgent = browser.userAgent
        if browser.expiresAt > Date() {
            integrityToken = browser.integrityToken
            integrityTokenExpiry = browser.expiresAt
        }
    }

    public func setSharedCampaignCatalogProvider(_ enabled: Bool) {
        publishesSharedCampaignCatalog = enabled
    }

    /// Cached integrity token and its expiry
    private var integrityToken: String?
    private var integrityTokenExpiry: Date = .distantPast

    /// Operations whose persisted-query hash failed on every attempt, and when.
    /// A hash Twitch has genuinely retired fails the same way every time, so retrying
    /// it would simply triple the traffic to a call that cannot succeed.
    private var exhaustedPersistedQueries: [String: Date] = [:]
    /// How long an operation stays marked before it is worth a full retry again, in
    /// case Twitch re-registers the hash.
    private static let persistedQueryRetrySuppression: TimeInterval = 1_800

    /// Authenticated user's login name — keys the per-account campaign caches, and is the
    /// `DropCampaignDetails` fallback when no numeric account ID is known.
    var userLogin: String = ""

    /// Broadcaster login -> numeric channel ID cache for stream directory results that
    /// only include a login. `AvailableDrops` and PubSub require the numeric ID.
    private var channelIdByLogin: [String: String] = [:]
    private var followedChannelIdsByUser: [String: (ids: Set<String>, expiresAt: Date)] = [:]
    private let channelRelationshipCacheTTL: TimeInterval = 10 * 60
    /// Backoff after a failed follow lookup. Follow state only reorders otherwise-equal
    /// channels, so a failure must degrade quietly instead of being retried by every
    /// selection cycle — each retry also forced a doomed token refresh.
    private var followedChannelLookupRetryAt: [String: Date] = [:]
    private let followedChannelLookupBackoff: TimeInterval = 5 * 60
    /// Users whose token Twitch will not accept for the follow endpoint at all — typically a
    /// session authenticated without Helix follow scope. Retrying that is not a backoff problem, it
    /// is permanently unanswerable, and each attempt costs a doomed token refresh. Give up for
    /// the session rather than rediscovering it every five minutes for every account.
    private var followedChannelLookupUnavailable: Set<String> = []
    /// The subset of `followedChannelLookupUnavailable` settled by the grant rather than by a
    /// refusal from Twitch, so the diagnostic report can name the right cause.
    private var followedChannelLookupMissingScope: Set<String> = []
    /// Follow-state availability changes waiting to be reported, keyed by user. Degrading
    /// quietly is right for channel ranking and wrong for the user: `prioritiseFollowedStreamers`
    /// stays switched on in Settings while doing nothing, and the only account of why went to
    /// `Logger.api`, which never reaches the Activity Log. Recorded on transitions only, so the
    /// log says it once per change rather than once per selection cycle.
    private var pendingFollowLookupNotices: [String: FollowLookupNotice] = [:]

    struct CampaignDetailsCacheEntry {
        let campaign: Campaign
        let expiresAt: Date
    }

    struct AvailableDropsCacheEntry {
        let campaignIds: [String]
        let expiresAt: Date
    }

    struct LiveChannelsCacheEntry {
        let channels: [Channel]
        let expiresAt: Date
    }

    /// What a real `DropCampaignDetails` fetch reported for this account's link state on a
    /// given campaign. Remembered so the cross-miner metadata cache can be used without
    /// discarding the account-specific answer only a real fetch can provide.
    struct CampaignLinkStateEntry {
        let isAccountConnected: Bool
        let expiresAt: Date
    }

    /// A campaign's last known campaign-global facts, kept until the campaign itself ends.
    /// These are the `.neverRegress` gates that are not already stored elsewhere.
    struct RememberedCampaignEntry {
        let drops: [Drop]
        let allowIsEnabled: Bool?
        let expiresAt: Date
    }

    private struct SlugCandidatesCacheEntry {
        let slugs: [String]
        let expiresAt: Date
    }

    struct CampaignDetailsLookup {
        let id: UUID
        let task: Task<Campaign, Error>
    }
    var campaignDetailsLookups: [String: CampaignDetailsLookup] = [:]
    var campaignDetailsByKey: [String: CampaignDetailsCacheEntry] = [:]
    var campaignLinkStateByKey: [String: CampaignLinkStateEntry] = [:]
    struct DropCampaignRefresh {
        let id: UUID
        let task: Task<[Campaign], Error>
    }
    var dropCampaignRefresh: DropCampaignRefresh?
    /// Both caches above survive a relaunch via `CampaignDetailsDiskCache`. Restoring them
    /// is what keeps the first refresh after launch from re-fetching `DropCampaignDetails`
    /// for every active campaign. See that type for why this is safe with respect to TTLs.
    ///
    /// Disabled in tests: the cache is a real file in Application Support, so leaving it on
    /// would let a suite read the developer's live campaign data and let one run's writes
    /// change the next run's request counts.
    let persistsCampaignCaches: Bool
    var hasLoadedPersistedCampaignCaches = false
    /// Set whenever a real fetch (or a shared-metadata reconstruction) adds something the
    /// persisted copy does not have yet, so an all-cache-hit cycle writes nothing.
    var campaignCachesNeedPersisting = false
    var availableDropsByChannel: [String: AvailableDropsCacheEntry] = [:]
    var liveChannelsByLookup: [String: LiveChannelsCacheEntry] = [:]
    private var slugCandidatesByLookup: [String: SlugCandidatesCacheEntry] = [:]
    /// Must stay comfortably longer than `MinerEngine.campaignCheckInterval` (5 minutes).
    /// At exactly 5 minutes every entry expired moments before the next refresh asked for
    /// it, so the cache never hit and each cycle re-fetched details for every active
    /// campaign — the bulk of SwiftMiner's Twitch traffic. Details are slow-moving
    /// (name, dates, drop definitions, channel ACL); the fast-moving per-drop claim and
    /// progress state is owned by the inventory snapshot, which is fetched separately and
    /// merged over campaigns by `syncCampaigns`, so it is unaffected by this TTL.
    ///
    /// Four hours rather than twenty minutes because this window is also what a *launch*
    /// inherits through `CampaignDetailsDiskCache`. A diagnostics export from a cold start
    /// on 2026-08-31 showed 244 `DropCampaignDetails` requests in the 26 seconds after
    /// launch — every time-active campaign on both accounts — with 420s of cumulative
    /// rate-limit wait, and a first mining cycle that spent 25.5s of its 31.3s fetching
    /// campaigns. Any relaunch more than twenty minutes after the last one paid that in
    /// full. Campaigns already known are the only thing this window covers: new ones still
    /// arrive with each `ViewerDropsDashboard` refresh, and `campaignLinkStateTTL` below
    /// keeps the mutable part on its own short leash.
    let campaignDetailsCacheTTL: TimeInterval = 4 * 60 * 60
    /// ACL-restricted campaigns this account is linked to keep the old short window (see
    /// `detailsCacheTTL(for:)` for why unlinked ones do not). `channels` is the approved-channel
    /// list, and for a scarce esports campaign that list is the difference between catching a
    /// match window and missing it — John has missed those events before. The long window
    /// above is only safe for campaigns anyone can watch anywhere, which is nearly all of
    /// them, so the launch saving survives almost intact.
    let restrictedCampaignDetailsCacheTTL: TimeInterval = 20 * 60

    /// The details window for one campaign: short when its channel list gates who can mine it
    /// *on this account*.
    ///
    /// An unlinked campaign cannot be mined here at all, so a fresh ACL for it buys nothing.
    /// Refreshing those every twenty minutes anyway was the bulk of SwiftMiner's Twitch
    /// traffic: the 1.44.2 export from 2026-10-07 (5 accounts, 42h51m) recorded 25,707
    /// `DropCampaignDetails` requests — ~120 per account-hour — with ~7.4h of cumulative
    /// rate-limit wait. Each of ~20 unlinked esports/partner campaigns per account went to
    /// the network three times an hour, uncoalesced, on every account.
    ///
    /// The moment such a campaign becomes linked, `fetchCampaignDetails` treats its
    /// unlinked-era entry as a miss, so a newly linked esports campaign still gets a fresh
    /// ACL on the next cycle rather than inheriting a four-hour-old one.
    func detailsCacheTTL(for campaign: Campaign) -> TimeInterval {
        campaign.hasChannelRestrictions && campaign.isAccountConnected
            ? restrictedCampaignDetailsCacheTTL
            : campaignDetailsCacheTTL
    }

    /// The cross-miner window for one campaign's global metadata. A restricted campaign's
    /// copy carries the ACL that linked accounts mine from, so it answers to the same short
    /// window as their per-account entries; everything else keeps the long window.
    ///
    /// Before per-account windows depended on linkage, unlinked accounts' twenty-minute
    /// refetches incidentally refreshed this copy. With those gone, a six-hour copy could
    /// otherwise serve a linked account an ACL hours out of date.
    nonisolated func sharedMetadataTTL(for campaign: Campaign) -> TimeInterval {
        campaign.hasChannelRestrictions ? restrictedCampaignDetailsCacheTTL : sharedCampaignMetadataTTL
    }
    /// Account-link state is mutable and directly decides whether a campaign can be mined,
    /// so it is deliberately kept far shorter than the details window above. Keeping this
    /// bounded means linking or unlinking a game account is picked up within twenty
    /// minutes without requiring an app restart.
    let campaignLinkStateTTL: TimeInterval = 20 * 60
    /// Shared metadata contains only campaign-global facts. It can safely outlive an
    /// account's link-state answer, which lets staggered miners reuse it without extending
    /// the lifetime of mutable account state. A real per-account refresh updates this copy.
    ///
    /// Kept above `campaignDetailsCacheTTL` so a second account arriving late can still
    /// reuse it rather than re-fetching what the first account already has — the ordering
    /// link state < details < shared metadata is asserted by CampaignMetadataSharingTests.
    let sharedCampaignMetadataTTL: TimeInterval = 6 * 60 * 60
    /// The catalogue determines which new campaigns a limited account can see, so it expires
    /// soon after two normal five-minute refresh cycles. If the operator goes away, consumers
    /// fall back to their own live-channel discovery rather than trusting stale availability.
    let sharedCampaignCatalogTTL: TimeInterval = 15 * 60
    let availableDropsCacheTTL: TimeInterval = 60
    let liveChannelsCacheTTL: TimeInterval = 60
    private let slugCandidatesCacheTTL: TimeInterval = 30 * 60
    let maxCampaignDetailsCacheEntries = 600
    let maxAvailableDropsCacheEntries = 600
    private let maxLiveChannelsCacheEntries = 200
    private let maxSlugCandidatesCacheEntries = 200

    /// Metadata for a claimed benefit from inventory.
    /// Used as a fallback to detect claimed drops when `self` is absent from DropCampaignDetails.
    public struct ClaimedBenefit: Sendable {
        public let id: String
        public let name: String
        public let lastAwardedAt: Date
    }

    /// Benefit ID → ClaimedBenefit from the most recent inventory fetch (gameEventDrops).
    /// Used as a fallback to detect claimed drops when `self` is absent from DropCampaignDetails.
    /// Matches Python's `claimed_benefits: dict[str, datetime]` pattern.
    /// The last non-empty approved-channel list seen for a campaign, keyed by campaign id.
    ///
    /// Twitch is inconsistent about returning the ACL for a restricted campaign: the same
    /// campaign comes back with its channels on one fetch and with none on the next. An
    /// empty list is not a statement that the campaign is now open to everyone — the
    /// restriction flag stays set — it just leaves SwiftMiner with nothing to probe, and
    /// the public directory does not list these channels. That is how an esports drop
    /// becomes unmineable while the campaign sits there looking active.
    ///
    /// So an ACL, once seen, is remembered and reinstated when a later fetch omits it.
    var lastKnownApprovedChannels: [String: [Channel]] = [:]
    /// When each remembered list stops mattering — the campaign's own end date.
    var lastKnownApprovedChannelExpiry: [String: Date] = [:]

    /// The last non-empty drop list seen for a campaign, keyed by campaign id.
    ///
    /// `ViewerDropsDashboard` never carries drops — `parseBasicCampaign` returns an empty
    /// list — so a campaign's drops come from `DropCampaignDetails` alone. When that
    /// response omits `timeBasedDrops`, `mergeBasicCampaign` has nothing to fall back on
    /// and the campaign ends up with no drops at all. A campaign with no drops fails
    /// `canAttemptMining`, so `candidateCampaigns` filters it as `no_eligible_drops` and
    /// the miner stops mining it — silently, because nothing names the campaign that left.
    ///
    /// That is not a hypothetical. On 2026-08-29 and 2026-08-30 the ALGS Split 2 PL
    /// campaigns dropped out of mining within one refresh of claiming their 15-minute
    /// APEX Pack, stranding the 60-minute Sushi Nessie Gun Charm at 18/60 with ~21 hours
    /// of the campaign window left. Claiming calls `invalidateCampaignDetailsAfterClaim()`,
    /// which forces a fresh `DropCampaignDetails` fetch, and whatever that fetch returns is
    /// then cached for `detailsCacheTTL` — four hours for a campaign with no ACL of its own.
    ///
    /// An empty drop list is never Twitch saying "there is nothing left here": a finished
    /// campaign returns its drops with `isClaimed` set. So drops, once seen, are remembered
    /// and reinstated. Reinstating a stale list is safe because claimed state is recomputed
    /// from inventory benefit IDs on every merge — see `DropsService.mergeInventory`.
    var lastKnownCampaignDrops: [String: RememberedCampaignEntry] = [:]

    /// Campaign repairs made since the miner last drained them, keyed by campaign id.
    ///
    /// `reconcilingCampaign` logs each repair to `Logger.api`, which does not reach the
    /// user-facing activity log and therefore never appears in a diagnostic export — the same
    /// blindness that let the ALGS charm be lost three days running. The miner drains this
    /// after each refresh so the save is visible where the loss would have been.
    private(set) var recentCampaignRepairs: [String: [CampaignMiningGate]] = [:]
    private(set) var recentRejectedShellCount = 0

    /// What the last refresh had to repair or discard, for the miner to report.
    public struct CampaignRefreshDiagnostics: Sendable {
        public let repairs: [String: [CampaignMiningGate]]
        public let rejectedShells: Int

        public var isEmpty: Bool { repairs.isEmpty && rejectedShells == 0 }
    }

    func recordCampaignRepair(campaignId: String, gates: [CampaignMiningGate]) {
        guard !gates.isEmpty else { return }
        recentCampaignRepairs[campaignId] = gates
    }

    func recordRejectedCampaignShells(_ count: Int) {
        guard count > 0 else { return }
        recentRejectedShellCount += count
    }

    /// Returns and clears what has been recorded since the last call.
    public func drainCampaignRefreshDiagnostics() -> CampaignRefreshDiagnostics {
        defer {
            recentCampaignRepairs.removeAll(keepingCapacity: true)
            recentRejectedShellCount = 0
        }
        return CampaignRefreshDiagnostics(
            repairs: recentCampaignRepairs,
            rejectedShells: recentRejectedShellCount
        )
    }

    var lastKnownClaimedBenefits: [String: ClaimedBenefit] = [:]

    /// Campaigns parsed from the most recent inventory `dropCampaignsInProgress` response.
    /// Twitch sometimes omits active campaigns from ViewerDropsDashboard (returns "EXPIRED" status)
    /// while they still appear here. Used to inject missing campaigns into the campaign list.
    var lastKnownInProgressCampaigns: [Campaign] = []

    /// Set the authenticated user's login (call after successful auth)
    public func setUserLogin(_ login: String) {
        guard login != userLogin else { return }
        // Campaign cache keys embed the login, and the persisted file is per account, so a
        // different login means a different file. Flush what this client has learned before
        // switching, then let the new login load its own on next use.
        persistCampaignCachesIfNeeded()
        campaignDetailsByKey.removeAll(keepingCapacity: true)
        lastKnownApprovedChannels.removeAll(keepingCapacity: true)
        lastKnownApprovedChannelExpiry.removeAll(keepingCapacity: true)
        lastKnownCampaignDrops.removeAll(keepingCapacity: true)
        campaignLinkStateByKey.removeAll(keepingCapacity: true)
        campaignCachesNeedPersisting = false
        self.userLogin = login
        hasLoadedPersistedCampaignCaches = false
    }

    /// Returns benefit metadata from the most recent inventory fetch.
    /// These are rewards the user has already received — used as fallback claimed detection.
    /// Matches Python's `claimed_benefits: dict[str, datetime]` pattern.
    public func getClaimedBenefits() -> [String: ClaimedBenefit] {
        lastKnownClaimedBenefits
    }

    /// Returns campaigns parsed from the most recent inventory `dropCampaignsInProgress`.
    /// These may include campaigns absent from ViewerDropsDashboard due to stale API status.
    public func inProgressCampaigns() -> [Campaign] {
        lastKnownInProgressCampaigns
    }

    /// Twitch API endpoints
    private let helixUrl = "https://api.twitch.tv/helix"
    private let gqlUrl = "https://gql.twitch.tv/gql"
    private let integrityUrl = "https://gql.twitch.tv/integrity"

    public init(
        authService: TwitchAuthService,
        clientId: String,
        session: URLSession? = nil,
        requestCoordinator: TwitchRequestCoordinator = .shared,
        runtimeClock: RuntimeClock = .continuous,
        retryJitterFactor: @escaping @Sendable () -> Double = { Double.random(in: 0.8...1.2) },
        queryHashStore: TwitchQueryHashStore = .standard,
        persistsCampaignCaches: Bool = true
    ) {
        self.authService = authService
        self.defaultClientId = clientId
        self.accessToken = "" // Will be updated from auth service
        self.requestCoordinator = requestCoordinator
        self.runtimeClock = runtimeClock
        self.retryJitterFactor = retryJitterFactor
        self.queryHashStore = queryHashStore
        self.persistsCampaignCaches = persistsCampaignCaches

        if let session = session {
            self.session = session
            self.transportMetricsCollector = nil
        } else {
            let config = URLSessionConfiguration.default
            config.timeoutIntervalForRequest = 30
            config.timeoutIntervalForResource = 60
            let collector = TwitchHTTPTransportMetricsCollector()
            self.transportMetricsCollector = collector
            self.session = URLSession(configuration: config, delegate: collector, delegateQueue: nil)
        }
    }

    deinit {
        // Injected sessions are owned by the caller; only tear down our own session.
        if transportMetricsCollector != nil {
            session.invalidateAndCancel()
        }
    }

    /// Update the access token
    public func updateAccessToken(_ token: String) {
        guard token != accessToken else { return }
        accessToken = token

        // A token rejection only describes the previous auth context. A later refresh or
        // re-authentication may carry the Helix scopes needed for followed-channel lookup,
        // so let the new token try once instead of silently disabling the preference until
        // the app is relaunched.
        followedChannelIdsByUser.removeAll(keepingCapacity: true)
        followedChannelLookupRetryAt.removeAll(keepingCapacity: true)
        followedChannelLookupUnavailable.removeAll(keepingCapacity: true)
        followedChannelLookupMissingScope.removeAll(keepingCapacity: true)
    }

    /// Get current access token from auth service (also used by MinerEngine for PubSub auth)
    public func getAccessToken() async throws -> String {
        let token = try await authService.refreshTokenIfNeeded()
        updateAccessToken(token)
        return token
    }

    // MARK: - REST API Methods

    /// Get current user information
    public func getCurrentUser() async throws -> TwitchUser {
        let url = "\(helixUrl)/users"
        let data = try await makeRESTRequest(url: url, method: "GET")
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let response = try decoder.decode(TwitchUsersResponse.self, from: data)

        guard let user = response.data.first else {
            throw TwitchMinerError.authenticationFailed("No user found")
        }

        return user
    }

    /// Resolves a user's profile picture from Twitch's public GraphQL data.
    ///
    /// A profile picture is public, so this deliberately sends no OAuth token and no
    /// integrity token. It therefore works for every sign-in surface — a browser Operator
    /// between integrity renewals, TV-client accounts Helix does not serve, and a session
    /// that has since expired — instead of depending on the account's own credentials.
    /// Returns `nil` when Twitch does not know the user.
    public func getPublicProfileImageURL(userId: String) async throws -> URL? {
        guard !userId.isEmpty, let url = URL(string: gqlUrl) else { return nil }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(clientId, forHTTPHeaderField: "Client-Id")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(clientOrigin, forHTTPHeaderField: "Origin")
        request.setValue(clientOrigin, forHTTPHeaderField: "Referer")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "query": "query($id: ID!) { user(id: $id) { id profileImageURL(width: 300) } }",
            "variables": ["id": userId],
        ])

        let data = try await performMeasuredRequest(request, operationName: "PublicProfileImage")
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let payload = json["data"] as? [String: Any],
              let user = payload["user"] as? [String: Any],
              let value = user["profileImageURL"] as? String,
              !value.isEmpty else {
            return nil
        }
        return URL(string: value)
    }

    /// Requests the current HLS media playlist and HEADs its segment URLs without
    /// downloading stream media. Twitch no longer credits the legacy minute-watched
    /// Spade event consistently, so the playlist request is the primary watch signal.
    /// Playback tokens and signed playlist URLs are intentionally never logged.
    public func sendHLSWatchHeartbeat(channelLogin: String) async throws -> Int {
        let cachedPlayback = hlsPlaybackTokens[channelLogin]
        let playback: (value: String, signature: String)
        if let cachedPlayback, cachedPlayback.expiresAt > Date() {
            playback = (cachedPlayback.value, cachedPlayback.signature)
        } else {
            playback = try await fetchPlaybackAccessToken(channelLogin: channelLogin)
            cacheHLSPlaybackToken(channelLogin: channelLogin, value: playback.value, signature: playback.signature)
        }
        guard var components = URLComponents(string: "https://usher.ttvnw.net/api/channel/hls/\(channelLogin).m3u8") else {
            throw TwitchMinerError.networkError("Could not prepare the HLS playlist request")
        }
        components.queryItems = [
            URLQueryItem(name: "allow_source", value: "true"),
            URLQueryItem(name: "allow_audio_only", value: "true"),
            URLQueryItem(name: "allow_spectre", value: "true"),
            URLQueryItem(name: "player_backend", value: "mediaplayer"),
            URLQueryItem(name: "playlist_include_framerate", value: "true"),
            URLQueryItem(name: "reassignments_supported", value: "true"),
            URLQueryItem(name: "sig", value: playback.signature),
            URLQueryItem(name: "token", value: playback.value)
        ]
        guard let playlistURL = components.url else {
            throw TwitchMinerError.networkError("Could not prepare the HLS playlist request")
        }

        func fetchPlaylist(_ url: URL) async throws -> String {
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.timeoutInterval = 15
            request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
            request.setValue(clientId, forHTTPHeaderField: "Client-Id")
            request.setValue("https://www.twitch.tv", forHTTPHeaderField: "Origin")
            request.setValue("https://www.twitch.tv/\(channelLogin)", forHTTPHeaderField: "Referer")
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                hlsPlaybackTokens.removeValue(forKey: channelLogin)
                throw TwitchMinerError.networkError("Twitch returned an unavailable HLS playlist (HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0))")
            }
            guard let text = String(data: data, encoding: .utf8), text.contains("#EXTM3U") else {
                throw TwitchMinerError.networkError("Twitch returned an unavailable HLS playlist")
            }
            return text
        }

        let master = try await fetchPlaylist(playlistURL)
        let masterLines = master.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        let mediaURL: URL
        if let firstVariant = masterLines.first(where: { !$0.isEmpty && !$0.hasPrefix("#") }),
           let resolved = URL(string: firstVariant, relativeTo: playlistURL)?.absoluteURL {
            mediaURL = resolved
        } else {
            mediaURL = playlistURL
        }

        let media = mediaURL == playlistURL ? master : try await fetchPlaylist(mediaURL)
        let segments = media.split(whereSeparator: \.isNewline).compactMap { raw -> URL? in
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, !line.hasPrefix("#"),
                  let url = URL(string: line, relativeTo: mediaURL)?.absoluteURL,
                  ["https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
            return url
        }
        guard !segments.isEmpty else {
            throw TwitchMinerError.networkError("Twitch's HLS playlist contained no media segments")
        }

        let urls = Array(segments.suffix(32))
        let agent = userAgent
        let urlSession = session
        let successfulRequests = await withTaskGroup(of: Bool.self, returning: Int.self) { group in
            for url in urls {
                group.addTask {
                    var request = URLRequest(url: url)
                    request.httpMethod = "HEAD"
                    request.timeoutInterval = 10
                    request.setValue(agent, forHTTPHeaderField: "User-Agent")
                    do {
                        let (_, response) = try await urlSession.data(for: request)
                        guard let http = response as? HTTPURLResponse else { return false }
                        return (200..<300).contains(http.statusCode)
                    } catch {
                        return false
                    }
                }
            }
            var count = 0
            for await succeeded in group where succeeded { count += 1 }
            return count
        }
        guard successfulRequests > 0 else {
            throw TwitchMinerError.networkError("Twitch did not accept any HLS segment watch requests")
        }
        return successfulRequests
    }

    func cacheHLSPlaybackToken(channelLogin: String, value: String, signature: String) {
        let now = Date()
        hlsPlaybackTokens = hlsPlaybackTokens.filter { $0.value.expiresAt > now }
        hlsPlaybackTokens[channelLogin] = (value, signature, now.addingTimeInterval(180))
    }

    /// The approved list can include offline channels and streams in other categories.
    func liveGameIDs(channelIDs: [String]) async throws -> [String: String] {
        struct Response: Decodable {
            struct Stream: Decodable {
                let user_id: String
                let game_id: String
            }
            let data: [Stream]
        }
        var games: [String: String] = [:]
        for start in stride(from: 0, to: channelIDs.count, by: 100) {
            try Task.checkCancellation()
            var url = URLComponents(string: "\(helixUrl)/streams")!
            url.queryItems = [URLQueryItem(name: "first", value: "100")]
                + channelIDs.dropFirst(start).prefix(100).map { URLQueryItem(name: "user_id", value: $0) }
            let data = try await makeRESTRequest(url: url.string!, method: "GET")
            for stream in try JSONDecoder().decode(Response.self, from: data).data {
                games[stream.user_id] = stream.game_id
            }
        }
        return games
    }

    /// Get channel information
    public func getChannels(userIds: [String]) async throws -> [Channel] {
        guard !userIds.isEmpty else { return [] }
        
        var components = URLComponents(string: "\(helixUrl)/users")!
        components.queryItems = userIds.prefix(100).map { URLQueryItem(name: "id", value: $0) }
        
        let data = try await makeRESTRequest(url: components.string!, method: "GET")
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let response = try decoder.decode(TwitchUsersResponse.self, from: data)
        
        return response.data.map { user in
            Channel(
                id: user.id,
                login: user.login,
                displayName: user.displayName
            )
        }
    }

    /// Resolve channel information by broadcaster login.
    public func getChannel(login: String) async throws -> Channel {
        let normalizedLogin = login.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalizedLogin.isEmpty else {
            throw TwitchMinerError.channelNotFound
        }

        if let cachedId = channelIdByLogin[normalizedLogin] {
            return Channel(id: cachedId, login: normalizedLogin, displayName: login)
        }

        var components = URLComponents(string: "\(helixUrl)/users")!
        components.queryItems = [URLQueryItem(name: "login", value: normalizedLogin)]

        let data = try await makeRESTRequest(url: components.string!, method: "GET")
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let response = try decoder.decode(TwitchUsersResponse.self, from: data)

        guard let user = response.data.first else {
            throw TwitchMinerError.channelNotFound
        }

        channelIdByLogin[normalizedLogin] = user.id
        return Channel(
            id: user.id,
            login: user.login,
            displayName: user.displayName
        )
    }

    /// Returns followed-channel state between the authenticated user and candidate broadcasters.
    ///
    /// A single popular game can expose dozens of channels, so use one paginated followed-channel
    /// request for the authenticated user instead of issuing a request per candidate broadcaster.
    public func getChannelRelationships(userId: String, broadcasterIds: [String]) async -> [String: ChannelRelationship] {
        let uniqueIds = Array(Set(broadcasterIds.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }))
        guard !userId.isEmpty, !uniqueIds.isEmpty else { return [:] }

        if followedChannelLookupUnavailable.contains(userId) {
            return [:]
        }
        if let retryAt = followedChannelLookupRetryAt[userId], retryAt > Date() {
            return [:]
        }

        // Asking without the scope earns a 401, which `makeRESTRequest` cannot tell from an
        // expired token: it forces a token refresh, retries, and is refused again. That
        // happens on every launch for any account signed in while the preference was off, and
        // rotating refresh tokens to answer a question the grant already settles is the kind
        // of fabricated expiry worth not repeating. The grant is knowable up front, so check it.
        if let scopes = await authService.grantedScopes(forUserId: userId),
           !scopes.contains(TwitchAuthService.followedChannelsScope) {
            followedChannelLookupUnavailable.insert(userId)
            followedChannelLookupMissingScope.insert(userId)
            pendingFollowLookupNotices[userId] = .unavailableForSession(
                reason: "this account was signed in before the setting was turned on, so Twitch "
                    + "never granted the follow permission (\(TwitchAuthService.followedChannelsScope))"
            )
            Logger.api.info("Account lacks \(TwitchAuthService.followedChannelsScope); ranking channels without follow state for this session")
            return [:]
        }

        // Non-nil here means the backoff has expired and this is a retry, so the previous
        // answer was a failure. Read it before the await, which clears it on success.
        let wasDegraded = followedChannelLookupRetryAt[userId] != nil

        let followedIds: Set<String>
        do {
            followedIds = try await getFollowedChannelIds(userId: userId)
            followedChannelLookupRetryAt[userId] = nil
            if wasDegraded {
                pendingFollowLookupNotices[userId] = .recovered
            }
        } catch {
            if Self.isPermanentFollowLookupRejection(error) {
                followedChannelLookupUnavailable.insert(userId)
                pendingFollowLookupNotices[userId] = .unavailableForSession(reason: error.localizedDescription)
                Logger.api.info("Twitch will not serve follow state for this session; ranking channels without it from now on: \(error.localizedDescription)")
            } else {
                followedChannelLookupRetryAt[userId] = Date().addingTimeInterval(followedChannelLookupBackoff)
                let backoffMinutes = Int(followedChannelLookupBackoff / 60)
                // Only on the way into the degraded state. Every later retry fails the same
                // way, and repeating it each backoff window would bury the first report.
                if !wasDegraded {
                    pendingFollowLookupNotices[userId] = .backingOff(
                        minutes: backoffMinutes,
                        reason: error.localizedDescription
                    )
                }
                Logger.api.info("Follow lookup unavailable; ranking channels without follow state for \(backoffMinutes)m: \(error.localizedDescription)")
            }
            return [:]
        }
        var relationships: [String: ChannelRelationship] = [:]

        for broadcasterId in uniqueIds {
            relationships[broadcasterId] = ChannelRelationship(
                isFollowed: followedIds.contains(broadcasterId)
            )
        }

        return relationships
    }

    /// A change in whether Twitch will answer for follow state, phrased for the Activity Log.
    ///
    /// `prioritiseFollowedStreamers` is a setting the user turned on, so it going inert is
    /// something they are entitled to know about — silently ranking without follow state is
    /// the right behaviour and the wrong secret.
    public enum FollowLookupNotice: Sendable, Equatable {
        /// Twitch refuses this session's token for the follow endpoint — typically a session
        /// authenticated without the Helix follow scope. Not retried again this run.
        case unavailableForSession(reason: String)
        /// A transport or server-side failure. Retried once the backoff expires.
        case backingOff(minutes: Int, reason: String)
        /// Follow state is being served again after a failure.
        case recovered

        /// Warning-level wording where the setting is inert, plain where it recovered.
        /// `MinerEngine.log` derives the Activity Log level from this text.
        public var logMessage: String {
            switch self {
            case .unavailableForSession(let reason):
                return "Warning: Followed-streamer prioritisation is off for this account — Twitch will not serve follow state for this session (\(reason)). Channels are ranked without it until the account is signed in again."
            case .backingOff(let minutes, let reason):
                return "Warning: Followed-streamer prioritisation paused for \(minutes)m — the follow lookup failed (\(reason)). Channels are ranked without follow state meanwhile."
            case .recovered:
                return "Followed-streamer prioritisation is working again."
            }
        }
    }

    /// Returns and clears the follow-state availability change recorded for this user, if any.
    public func drainFollowLookupNotice(userId: String) -> FollowLookupNotice? {
        pendingFollowLookupNotices.removeValue(forKey: userId)
    }

    /// Whether follow state is unavailable for this user right now, and why.
    ///
    /// `drainFollowLookupNotice` reports the *transition* and is consumed once. That is right for
    /// the Activity Log and useless to anything that asks later: a diagnostic report pulled hours
    /// after the 401 showed `prioritiseFollowedStreamers` switched on with nothing to say it had
    /// been inert the whole run. This reads the standing state instead, so the condition stays
    /// visible for as long as it lasts.
    public func followLookupDegradation(userId: String) -> FollowLookupDegradation? {
        if followedChannelLookupMissingScope.contains(userId) {
            return .missingFollowScope
        }
        if followedChannelLookupUnavailable.contains(userId) {
            return .unavailableForSession
        }
        if let retryAt = followedChannelLookupRetryAt[userId], retryAt > Date() {
            return .backingOff(until: retryAt)
        }
        return nil
    }

    /// A standing reason follow state is not being applied to channel ranking.
    public enum FollowLookupDegradation: Sendable, Equatable {
        /// The account was signed in without the follow permission, so no request is made.
        /// Needs a re-sign-in to grant it.
        case missingFollowScope
        /// Twitch refuses this session's token for the follow endpoint. Needs a re-sign-in.
        case unavailableForSession
        /// A transient failure; follow state resumes by itself once the backoff expires.
        case backingOff(until: Date)

        /// Wording for the diagnostic report, phrased so the remedy is obvious.
        public var summary: String {
            switch self {
            case .missingFollowScope:
                return "off (account was never granted \(TwitchAuthService.followedChannelsScope) — sign the account in again to grant it)"
            case .unavailableForSession:
                return "off (Twitch rejects this session's token — sign the account in again)"
            case .backingOff(let until):
                let minutes = max(1, Int(until.timeIntervalSinceNow / 60))
                return "paused (lookup failing; retries in \(minutes)m)"
            }
        }
    }

    /// A rejection no amount of retrying will change: the session's token is not accepted for
    /// this endpoint. Distinguished from transport or server-side failures, which are worth
    /// retrying later.
    static func isPermanentFollowLookupRejection(_ error: Error) -> Bool {
        guard let minerError = error as? TwitchMinerError else { return false }
        switch minerError {
        case .tokenExpired, .authenticationFailed:
            return true
        case .apiError(let statusCode, _):
            return statusCode == 401 || statusCode == 403
        default:
            return false
        }
    }

    private func getFollowedChannelIds(userId: String) async throws -> Set<String> {
        if let cached = followedChannelIdsByUser[userId], cached.expiresAt > Date() {
            return cached.ids
        }

        var followedIds = Set<String>()
        var cursor: String?
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        repeat {
            var components = URLComponents(string: "\(helixUrl)/channels/followed")!
            var queryItems = [
                URLQueryItem(name: "user_id", value: userId),
                URLQueryItem(name: "first", value: "100")
            ]
            if let cursor, !cursor.isEmpty {
                queryItems.append(URLQueryItem(name: "after", value: cursor))
            }
            components.queryItems = queryItems

            let data = try await makeRESTRequest(url: components.string!, method: "GET")
            let response = try decoder.decode(FollowedChannelsResponse.self, from: data)
            followedIds.formUnion(response.data.map(\.broadcasterId))
            cursor = response.pagination?.cursor
        } while cursor?.isEmpty == false

        followedChannelIdsByUser[userId] = (followedIds, Date().addingTimeInterval(channelRelationshipCacheTTL))
        return followedIds
    }

    /// Search Twitch categories by name, recovering through the public directory if Helix returns 404.
    /// Returns up to `limit` matching games with their Twitch IDs and box-art URLs.
    public func searchCategories(query: String, limit: Int = 10) async throws -> [Game] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        let cappedLimit = max(1, min(limit, 20))
        let primaryResults = try await fetchCategories(query: trimmed, limit: cappedLimit)
        if !primaryResults.isEmpty {
            return primaryResults
        }

        // Fallback broadening improves sequel-style searches (e.g. "battlefield 6" -> "battlefield").
        let fallbackQueries = categorySearchFallbackQueries(for: trimmed)
        if !fallbackQueries.isEmpty {
            Logger.api.debug("searchCategories: no direct matches for '\(trimmed)', trying fallbacks \(fallbackQueries)")
        }
        var collected: [Game] = []
        var seenIds = Set<String>()
        for fallbackQuery in fallbackQueries {
            let fallbackResults = try await fetchCategories(query: fallbackQuery, limit: cappedLimit)
            Logger.api.debug("searchCategories: fallback '\(fallbackQuery)' returned \(fallbackResults.count) categories")
            for game in fallbackResults where seenIds.insert(game.id).inserted {
                collected.append(game)
                if collected.count >= cappedLimit {
                    return collected
                }
            }
        }

        if collected.isEmpty {
            Logger.api.info("searchCategories: no categories found for '\(trimmed)' after all fallbacks")
        }
        return collected
    }

    private func fetchCategories(query: String, limit: Int) async throws -> [Game] {
        if categorySearchHelixUnavailableUntil > Date() {
            return try await fetchPublicDirectoryCategories(query: query, limit: limit)
        }

        var components = URLComponents(string: "\(helixUrl)/search/categories")!
        components.queryItems = [
            URLQueryItem(name: "query", value: query),
            URLQueryItem(name: "first", value: "\(min(limit, 20))")
        ]
        let data: Data
        do {
            data = try await makeRESTRequest(url: components.string!, method: "GET")
        } catch TwitchMinerError.apiError(let statusCode, _) where statusCode == 404 {
            try Task.checkCancellation()
            categorySearchHelixUnavailableUntil = Date().addingTimeInterval(300)
            Logger.api.warning("Helix category search returned HTTP 404; using public Twitch directory search for five minutes")
            return try await fetchPublicDirectoryCategories(query: query, limit: limit)
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = json["data"] as? [[String: Any]] else {
            return []
        }

        return results.compactMap { dict -> Game? in
            guard let id = dict["id"] as? String,
                  let name = dict["name"] as? String else { return nil }
            let artURL: URL? = (dict["box_art_url"] as? String).flatMap { raw in
                URL(string: TwitchBoxArt.sized(raw))
            }
            return Game(id: id, name: name, boxArtURL: artURL)
        }
    }

    /// The public catalog needs no account credentials. Keep this request anonymous, using
    /// the web client, so a working mining session is never refreshed or replaced for search.
    private func fetchPublicDirectoryCategories(query: String, limit: Int) async throws -> [Game] {
        try Task.checkCancellation()
        let operation = "SwiftMinerCategorySearch"
        var request = URLRequest(url: URL(string: gqlUrl)!)
        request.httpMethod = "POST"
        request.setValue(TwitchClientIDs.web, forHTTPHeaderField: "Client-Id")
        request.setValue(TwitchClientIDs.webOrigin, forHTTPHeaderField: "Origin")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "operationName": operation,
            "variables": ["query": query],
            "query": """
            query SwiftMinerCategorySearch($query: String!) {
              searchFor(userQuery: $query, platform: "web") {
                games { edges { item { ... on Game { id name boxArtURL(width: 285, height: 380) } } } }
              }
            }
            """
        ])
        let data = try await performMeasuredRequest(request, operationName: operation)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard (json?["errors"] as? [Any])?.isEmpty != false,
              let response = json?["data"] as? [String: Any],
              let search = response["searchFor"] as? [String: Any],
              let games = search["games"] as? [String: Any],
              let edges = games["edges"] as? [[String: Any]] else {
            throw TwitchMinerError.twitchAPICompatibility(
                operation: operation,
                reason: "Twitch returned no usable game search results."
            )
        }
        var seenIDs = Set<String>()
        let results = edges.compactMap { edge -> Game? in
            guard let item = edge["item"] as? [String: Any],
                  let id = item["id"] as? String, !id.isEmpty,
                  let name = item["name"] as? String, !name.isEmpty,
                  seenIDs.insert(id).inserted else { return nil }
            return Game(id: id, name: name, boxArtURL: (item["boxArtURL"] as? String).flatMap(URL.init(string:)))
        }
        // Twitch can rank a broad franchise above an exact title. Keep the exact game
        // available even when callers ask for a single result.
        let exact = results.filter { $0.name.caseInsensitiveCompare(query) == .orderedSame }
        let others = results.filter { $0.name.caseInsensitiveCompare(query) != .orderedSame }
        return Array((exact + others).prefix(limit))
    }

    private func categorySearchFallbackQueries(for query: String) -> [String] {
        let normalized = query
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .lowercased()

        let tokens = normalized
            .split(separator: " ")
            .map(String.init)
        guard tokens.count > 1 else { return [] }

        var candidates: [String] = []
        let sequelTokenPattern = #"^\d+$|^[ivxlcdm]+$"#

        let baseTokens = tokens.filter { token in
            token.range(of: sequelTokenPattern, options: [.regularExpression, .caseInsensitive]) == nil
        }

        if !baseTokens.isEmpty {
            candidates.append(baseTokens.joined(separator: " "))
        }

        let dropLast = tokens.dropLast().joined(separator: " ")
        if !dropLast.isEmpty {
            candidates.append(dropLast)
        }

        if let first = tokens.first {
            candidates.append(first)
        }

        var deduped: [String] = []
        var seen = Set<String>()
        for candidate in candidates where candidate.count >= 3 && candidate != normalized {
            if seen.insert(candidate).inserted {
                deduped.append(candidate)
            }
        }
        return deduped
    }

    private static func normalizedDirectoryGameName(_ value: String) -> String {
        value
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private static func sortedCategoryFallbacks(_ categories: [Game], matching game: Game) -> [Game] {
        let gameId = game.id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !gameId.isEmpty else { return categories }

        return categories.enumerated().sorted { lhs, rhs in
            let lhsMatches = lhs.element.id == gameId
            let rhsMatches = rhs.element.id == gameId
            if lhsMatches != rhsMatches { return lhsMatches }
            return lhs.offset < rhs.offset
        }.map(\.element)
    }

    private static func appendSlug(_ slug: String?, to slugs: inout [String], seen: inout Set<String>) {
        let trimmed = slug?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else { return }
        let key = trimmed.lowercased()
        guard seen.insert(key).inserted else { return }
        slugs.append(trimmed)
    }

    static func parseGame(from gameDict: [String: Any]) -> Game {
        Game(
            id: gameDict["id"] as? String ?? "",
            name: (gameDict["displayName"] as? String) ?? (gameDict["name"] as? String) ?? "",
            slug: gameDict["slug"] as? String,
            boxArtURL: (gameDict["boxArtURL"] as? String).flatMap { URL(string: TwitchBoxArt.sized($0)) }
        )
    }

    private static func directoryLookupNames(for name: String) -> [String] {
        var names: [String] = []
        var seen = Set<String>()

        func append(_ candidate: String) {
            let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            let key = normalizedDirectoryGameName(trimmed)
            guard seen.insert(key).inserted else { return }
            names.append(trimmed)
        }

        append(name)
        return names
    }

    private static func derivedGameSlug(from name: String) -> String {
        name
            .lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: " ")).inverted)
            .joined()
            .replacingOccurrences(of: "\\s+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    static func normalizedLookupKey(_ value: String?) -> String {
        (value ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }

    static func cacheKey(_ parts: String...) -> String {
        parts.map { normalizedLookupKey($0) }.joined(separator: "|")
    }

    static func pruneCache<Key: Hashable, Value>(
        _ cache: inout [Key: Value],
        now: Date = Date(),
        maxEntries: Int,
        expiresAt: (Value) -> Date
    ) {
        let expiredKeys = cache.compactMap { key, value in
            expiresAt(value) <= now ? key : nil
        }
        for key in expiredKeys {
            cache.removeValue(forKey: key)
        }

        let overflowCount = cache.count - maxEntries
        guard overflowCount > 0 else { return }

        let keysToDrop = cache
            .sorted { expiresAt($0.value) < expiresAt($1.value) }
            .prefix(overflowCount)
            .map(\.key)
        for key in keysToDrop {
            cache.removeValue(forKey: key)
        }
    }

    nonisolated static func sharedCampaignMetadata(from campaign: Campaign) -> Campaign {
        let drops = campaign.drops.map { drop in
            var copy = drop
            copy.progress = nil
            copy.isClaimed = false
            return copy
        }

        return Campaign(
            id: campaign.id,
            name: campaign.name,
            game: campaign.game,
            status: campaign.status,
            startDate: campaign.startDate,
            endDate: campaign.endDate,
            drops: drops,
            channels: campaign.channels,
            isAccountConnected: false,
            // Prioritisation is this miner's own preference, not a fact about the campaign.
            // It is always false at this layer today — the dashboard parser never sets it —
            // but copying it into a cross-account cache would silently make that a per-miner
            // answer served to every other miner the moment anything upstream starts setting it.
            allowIsEnabled: campaign.allowIsEnabled,
            isPrioritised: false
        )
    }

    /// Rebuild a full campaign from cross-miner metadata plus this account's own context.
    /// `isAccountConnected` is passed explicitly because it is the one field the shared
    /// metadata deliberately drops and the dashboard can under-report.
    nonisolated static func campaign(
        fromSharedMetadata metadata: Campaign,
        accountContext: Campaign,
        isAccountConnected: Bool
    ) -> Campaign {
        Campaign(
            id: metadata.id.isEmpty ? accountContext.id : metadata.id,
            name: metadata.name.isEmpty ? accountContext.name : metadata.name,
            game: metadata.game.name.isEmpty ? accountContext.game : metadata.game,
            status: metadata.status,
            startDate: metadata.startDate,
            endDate: metadata.endDate,
            drops: metadata.drops,
            channels: metadata.channels,
            isAccountConnected: isAccountConnected,
            allowIsEnabled: metadata.allowIsEnabled ?? accountContext.allowIsEnabled,
            isPrioritised: accountContext.isPrioritised
        )
    }

    func storeLiveChannels(_ channels: [Channel], lookupKey: String) async -> [Channel] {
        Self.pruneCache(
            &liveChannelsByLookup,
            maxEntries: maxLiveChannelsCacheEntries,
            expiresAt: { $0.expiresAt }
        )
        let expiresAt = Date().addingTimeInterval(liveChannelsCacheTTL)
        liveChannelsByLookup[lookupKey] = LiveChannelsCacheEntry(
            channels: channels,
            expiresAt: expiresAt
        )
        await SharedTwitchLookupCache.shared.storeLiveChannels(
            channels,
            key: lookupKey,
            ttl: liveChannelsCacheTTL
        )
        return channels
    }

    private func fetchGameSlugFromDirectoryRedirect(name: String) async throws -> String? {
        let request = graphQLRequest(
            for: .directoryGameRedirect,
            variables: ["name": name]
        )

        let data = try await makeGraphQLRequest(request: request)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]

        if let responseData = json?["data"] as? [String: Any],
           let redirect = responseData["game"] as? [String: Any] {
            // Current responses expose the canonical category URL as `slug`.
            // Keep the older response fields as fallbacks for existing sessions.
            if let slug = redirect["slug"] as? String, !slug.isEmpty {
                return slug
            }
            if let slug = redirect["name"] as? String, !slug.isEmpty {
                return slug
            }
            if let displayName = redirect["displayName"] as? String, !displayName.isEmpty {
                return Self.derivedGameSlug(from: displayName)
            }
        }

        if let raw = String(data: data, encoding: .utf8) {
            Logger.api.warning("getGameSlug: DirectoryGameRedirect returned no game for '\(name)'. Raw: \(raw.prefix(500))")
        }
        return nil
    }

    public func getGameSlugCandidates(
        for game: Game,
        includeCategorySearch: Bool = true
    ) async throws -> [String] {
        let trimmedName = game.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            throw TwitchMinerError.channelNotFound
        }

        let lookupKey = Self.cacheKey(
            "slug-candidates",
            trimmedName,
            game.id,
            game.slug ?? "",
            includeCategorySearch ? "expanded" : "primary"
        )
        let now = Date()
        if let cached = slugCandidatesByLookup[lookupKey], cached.expiresAt > now {
            return cached.slugs
        }
        if let shared = await SharedTwitchLookupCache.shared.slugCandidates(for: lookupKey, now: now) {
            slugCandidatesByLookup[lookupKey] = SlugCandidatesCacheEntry(
                slugs: shared,
                expiresAt: now.addingTimeInterval(slugCandidatesCacheTTL)
            )
            return shared
        }

        var slugs: [String] = []
        var seen = Set<String>()
        var cacheable = true

        Self.appendSlug(game.slug, to: &slugs, seen: &seen)

        for lookupName in Self.directoryLookupNames(for: trimmedName) {
            if let slug = try await fetchGameSlugFromDirectoryRedirect(name: lookupName) {
                Self.appendSlug(slug, to: &slugs, seen: &seen)
            }
        }

        if includeCategorySearch {
            do {
                let categories = try await searchCategories(query: trimmedName, limit: 10)
                for category in Self.sortedCategoryFallbacks(categories, matching: game) {
                    if let slug = try? await fetchGameSlugFromDirectoryRedirect(name: category.name) {
                        Self.appendSlug(slug, to: &slugs, seen: &seen)
                    }
                    Self.appendSlug(Self.derivedGameSlug(from: category.name), to: &slugs, seen: &seen)
                }
            } catch {
                cacheable = false
                Logger.api.warning("getGameSlugCandidates: category search failed for '\(trimmedName)': \(error.localizedDescription)")
            }
        }

        Self.appendSlug(Self.derivedGameSlug(from: trimmedName), to: &slugs, seen: &seen)
        if cacheable {
            Self.pruneCache(
                &slugCandidatesByLookup,
                maxEntries: maxSlugCandidatesCacheEntries,
                expiresAt: { $0.expiresAt }
            )
            slugCandidatesByLookup[lookupKey] = SlugCandidatesCacheEntry(
                slugs: slugs,
                expiresAt: Date().addingTimeInterval(slugCandidatesCacheTTL)
            )
            await SharedTwitchLookupCache.shared.storeSlugCandidates(
                slugs,
                key: lookupKey,
                ttl: slugCandidatesCacheTTL
            )
        }
        return slugs
    }

    public func getCategorySearchGameSlugCandidates(for game: Game) async throws -> [String] {
        let trimmedName = game.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            throw TwitchMinerError.channelNotFound
        }

        let lookupKey = Self.cacheKey("category-slug-candidates", trimmedName, game.id)
        let now = Date()
        if let cached = slugCandidatesByLookup[lookupKey], cached.expiresAt > now {
            return cached.slugs
        }
        if let shared = await SharedTwitchLookupCache.shared.slugCandidates(for: lookupKey, now: now) {
            slugCandidatesByLookup[lookupKey] = SlugCandidatesCacheEntry(
                slugs: shared,
                expiresAt: now.addingTimeInterval(slugCandidatesCacheTTL)
            )
            return shared
        }

        var slugs: [String] = []
        var seen = Set<String>()
        var cacheable = true

        do {
            let categories = try await searchCategories(query: trimmedName, limit: 10)
            for category in Self.sortedCategoryFallbacks(categories, matching: game) {
                if let slug = try? await fetchGameSlugFromDirectoryRedirect(name: category.name) {
                    Self.appendSlug(slug, to: &slugs, seen: &seen)
                }
                Self.appendSlug(Self.derivedGameSlug(from: category.name), to: &slugs, seen: &seen)
            }
        } catch {
            cacheable = false
            Logger.api.warning("getCategorySearchGameSlugCandidates: category search failed for '\(trimmedName)': \(error.localizedDescription)")
        }

        if cacheable {
            Self.pruneCache(
                &slugCandidatesByLookup,
                maxEntries: maxSlugCandidatesCacheEntries,
                expiresAt: { $0.expiresAt }
            )
            slugCandidatesByLookup[lookupKey] = SlugCandidatesCacheEntry(
                slugs: slugs,
                expiresAt: Date().addingTimeInterval(slugCandidatesCacheTTL)
            )
            await SharedTwitchLookupCache.shared.storeSlugCandidates(
                slugs,
                key: lookupKey,
                ttl: slugCandidatesCacheTTL
            )
        }
        return slugs
    }

    /// Get the slug for a game name
    public func getGameSlug(name: String) async throws -> String {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else {
            throw TwitchMinerError.channelNotFound
        }

        if let directSlug = try await fetchGameSlugFromDirectoryRedirect(name: trimmedName) {
            return directSlug
        }

        let candidates = try await getGameSlugCandidates(for: Game(id: "", name: trimmedName))
        guard let slug = candidates.first else {
            throw TwitchMinerError.channelNotFound
        }
        return slug
    }

    // Pre-configured ISO8601 formatters. Creating an ISO8601DateFormatter is very
    // expensive (it builds an ICU formatter and copies the locale/calendar), and
    // `parseDate` is called for every date on every campaign/drop on each refresh —
    // previously allocating up to three formatters per call. These are stored on
    // the actor (so access is serialized) and configured once.
    let iso8601Fractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    let iso8601Internet: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()
    let iso8601Basic = ISO8601DateFormatter()

    // MARK: - Private Helper Methods

    private struct RequestResult {
        let data: Data
        let retryCount: Int
        let coordinationWaitSeconds: TimeInterval
    }

    /// Force-refreshes OAuth token after a 401/tokenExpired response and syncs local caches.
    private func refreshAccessTokenAfterExpiry() async throws -> String {
        let refreshedToken = try await authService.forceRefreshToken()
        updateAccessToken(refreshedToken)
        // Integrity token is bound to auth context; force re-fetch after token rotation.
        integrityToken = nil
        integrityTokenExpiry = .distantPast
        await traceGQLDebug { "[TwitchAPIClient] OAuth token refreshed after tokenExpired; integrity cache invalidated" }
        return refreshedToken
    }

    /// Longest 429 Retry-After the client will absorb by sleeping inside the
    /// request loop; longer waits are thrown so callers can reschedule instead.
    private static let maxInlineRetryAfterSeconds: TimeInterval = 30

    /// Twitch sometimes reports an upstream timeout as an HTTP 200 GraphQL response.
    /// These messages describe temporary service conditions rather than a bad query,
    /// so they belong in the same bounded backoff loop as transient HTTP failures.
    /// Posted when Twitch refuses a request's integrity token. `userInfo["accountId"]` names
    /// the account, so the app can renew that account's browser session immediately.
    public static let integrityRejectedNotification = Notification.Name(
        "SwiftMiner.TwitchAPIClient.integrityRejected"
    )

    /// Posted when Twitch has retired a bundled persisted hash and SwiftMiner has switched
    /// to its own query document for that operation. Mining carries on, but the bundled
    /// hash in `GQLHashes` is stale and should be refreshed in a release.
    /// `userInfo["operation"]` names the operation; `userInfo["accountId"]` the account
    /// whose request found it.
    public static let ownQueryDocumentNotification = Notification.Name(
        "SwiftMiner.TwitchAPIClient.ownQueryDocument"
    )

    /// Posted each time Twitch answers a query with a server error rather than data (the
    /// `service error` replies seen during big events). `userInfo["operation"]` names the
    /// operation. Each one is transient; the app decides when they add up to an outage.
    public static let serverFailureNotification = Notification.Name(
        "SwiftMiner.TwitchAPIClient.serverFailure"
    )

    /// `query.serverFailure(in:)`, announcing a failure through `serverFailureNotification`.
    func reportedServerFailure(_ query: GQLQuery, in data: Data) -> TwitchMinerError? {
        guard let failure = query.serverFailure(in: data) else { return nil }
        NotificationCenter.default.post(
            name: Self.serverFailureNotification,
            object: nil,
            userInfo: ["operation": query.rawValue]
        )
        return failure
    }

    /// Twitch answers a refused `Client-Integrity` token with a body-level GraphQL error such
    /// as `failed integrity check`, inside an HTTP 200.
    nonisolated static func isIntegrityRejection(_ message: String) -> Bool {
        message.localizedCaseInsensitiveContains("integrity")
    }

    private func invalidateIntegrityToken() {
        integrityToken = nil
        integrityTokenExpiry = .distantPast
    }

    private static let retryableGraphQLErrorMessages: Set<String> = [
        "service timeout",
        "request cancelled",
        "service unavailable",
        "context deadline exceeded",
    ]

    static func retryAfterSeconds(from value: String?, now: Date = Date()) -> TimeInterval? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
            return nil
        }
        if let seconds = TimeInterval(value), seconds >= 0 {
            return seconds
        }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE',' dd MMM yyyy HH':'mm':'ss zzz"
        guard let date = formatter.date(from: value) else { return nil }
        return max(0, date.timeIntervalSince(now))
    }

    private func retryDelay(for attempt: Int) -> TimeInterval {
        let base = min(pow(2, Double(max(0, attempt - 1))) * 2, 30)
        return base * min(1.2, max(0.8, retryJitterFactor()))
    }

    private func sleepBeforeRetry(_ delay: TimeInterval) async throws {
        try await runtimeClock.sleep(nanoseconds: RuntimeClock.nanoseconds(delay))
    }

    /// Make a request with automatic retries for transient network errors
    private func makeRequestWithRetry(_ request: URLRequest, operationName: String, maxAttempts: Int = 3) async throws -> RequestResult {
        var lastError: Error?
        var coordinationWaitSeconds: TimeInterval = 0
        
        for attempt in 1...maxAttempts {
            do {
                coordinationWaitSeconds += try await requestCoordinator.waitForPermit(
                    clientID: requestCoordinatorClientID
                )
                let (data, response) = try await session.data(for: request)
                
                guard let httpResponse = response as? HTTPURLResponse else {
                    throw TwitchMinerError.invalidResponse
                }

                switch httpResponse.statusCode {
                case 200..<300:
                    // GQL errors arrive as HTTP 200 with a body-level error array.
                    // Detect PersistedQueryNotFound so callers get a clear signal.
                    var persistedQueryMissing = false
                    var integrityRejected = false
                    var retryableGraphQLError: String?
                    if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       let errors = json["errors"] as? [[String: Any]] {
                        // One reply can carry an error per failed field; a Twitch outage
                        // produced hundreds of identical lines a second. Log each distinct
                        // message once per reply, with its count.
                        var otherErrors: [String: Int] = [:]
                        var otherOrder: [String] = []
                        for gqlError in errors {
                            if let msg = gqlError["message"] as? String {
                                if msg.contains("PersistedQueryNotFound") {
                                    persistedQueryMissing = true
                                } else if Self.isIntegrityRejection(msg) {
                                    integrityRejected = true
                                } else if Self.retryableGraphQLErrorMessages.contains(msg) {
                                    retryableGraphQLError = msg
                                } else {
                                    if otherErrors[msg] == nil { otherOrder.append(msg) }
                                    otherErrors[msg, default: 0] += 1
                                }
                            }
                        }
                        for msg in otherOrder {
                            let count = otherErrors[msg] ?? 1
                            let suffix = count > 1 ? " ×\(count)" : ""
                            Logger.api.warning("[GQL] Error in \(operationName): \(msg)\(suffix)")
                        }
                    }

                    if integrityRejected {
                        // The request already carries the refused token, so retrying it here
                        // cannot help. Drop the cached token so the next request is issued a
                        // fresh one, and let the app renew a browser session now rather than
                        // at its scheduled time. Reported separately from a persisted-query
                        // miss: this must not retire a working hash or ask for a Safari update.
                        invalidateIntegrityToken()
                        NotificationCenter.default.post(
                            name: Self.integrityRejectedNotification,
                            object: nil,
                            userInfo: accountId.map { ["accountId": $0] }
                        )
                        Logger.api.warning("[GQL] Twitch rejected the integrity token for \(operationName)")
                        throw TwitchMinerError.integrityRejected(operation: operationName)
                    }

                    if persistedQueryMissing {
                        // Twitch registers persisted queries per edge node, so a hash the
                        // rest of the fleet accepts can miss on the one node that answered.
                        // Treating the first miss as "this app is out of date" told the user
                        // to update over an operation that succeeds thousands of times an
                        // hour, so retry before believing it.
                        let compatibility = TwitchMinerError.twitchAPICompatibility(
                            operation: operationName,
                            reason: "Twitch no longer recognises this persisted query."
                        )
                        let isKnownExhausted = exhaustedPersistedQueries[operationName].map {
                            Date().timeIntervalSince($0) < Self.persistedQueryRetrySuppression
                        } ?? false

                        guard attempt < maxAttempts, !isKnownExhausted else {
                            if !isKnownExhausted {
                                exhaustedPersistedQueries[operationName] = Date()
                            }
                            Logger.api.error("[GQL] PersistedQueryNotFound for \(operationName) after \(attempt) attempt(s)")
                            throw compatibility
                        }

                        let delay = retryDelay(for: attempt)
                        Logger.api.warning("[GQL] PersistedQueryNotFound for \(operationName) (attempt \(attempt)/\(maxAttempts)); retrying in \(String(format: "%.1f", delay))s")
                        try await sleepBeforeRetry(delay)
                        lastError = compatibility
                        continue
                    }

                    if let retryableGraphQLError {
                        let transient = TwitchMinerError.networkError(
                            "Twitch GraphQL \(operationName) returned \"\(retryableGraphQLError)\""
                        )
                        guard attempt < maxAttempts else {
                            Logger.api.error("[GQL] Transient error \"\(retryableGraphQLError)\" for \(operationName) after \(attempt) attempt(s)")
                            throw transient
                        }

                        let delay = retryDelay(for: attempt)
                        Logger.api.warning("[GQL] Transient error \"\(retryableGraphQLError)\" for \(operationName) (attempt \(attempt)/\(maxAttempts)); retrying in \(String(format: "%.1f", delay))s")
                        try await sleepBeforeRetry(delay)
                        lastError = transient
                        continue
                    }

                    exhaustedPersistedQueries[operationName] = nil
                    return RequestResult(
                        data: data,
                        retryCount: attempt - 1,
                        coordinationWaitSeconds: coordinationWaitSeconds
                    )
                case 401:
                    throw TwitchMinerError.tokenExpired
                case 403:
                    throw TwitchMinerError.authenticationFailed("Forbidden")
                case 429:
                    let retryAfterHeader = httpResponse.value(forHTTPHeaderField: "Retry-After")
                    let retryAfter = Self.retryAfterSeconds(from: retryAfterHeader) ?? 60
                    await requestCoordinator.deferRequests(for: retryAfter)
                    // Honor short Retry-After waits inline; anything longer (or an
                    // unparseable/absent header) surfaces to the caller so engine
                    // loops aren't stalled behind a long sleep.
                    if attempt < maxAttempts, retryAfter <= Self.maxInlineRetryAfterSeconds {
                        Logger.api.warning("Rate limited on \(operationName); honoring Retry-After of \(retryAfter)s (attempt \(attempt)/\(maxAttempts))")
                        continue
                    }
                    throw TwitchMinerError.rateLimited(retryAfter: retryAfter)
                case 408, 425, 500...599:
                    let errorMessage = (data.isEmpty ? nil : String(data: data, encoding: .utf8))
                        .map { TwitchMinerError.condensedErrorBody($0) } ?? "Transient Twitch failure"
                    let transient = TwitchMinerError.apiError(
                        statusCode: httpResponse.statusCode,
                        message: errorMessage
                    )
                    guard attempt < maxAttempts else { throw transient }
                    let delay = retryDelay(for: attempt)
                    Logger.api.warning("Transient HTTP \(httpResponse.statusCode) on \(operationName) (attempt \(attempt)/\(maxAttempts)); retrying in \(String(format: "%.1f", delay))s")
                    try await sleepBeforeRetry(delay)
                    lastError = transient
                    continue
                default:
                    let errorMessage = (data.isEmpty ? nil : String(data: data, encoding: .utf8))
                        .map { TwitchMinerError.condensedErrorBody($0) } ?? "Unknown error"
                    throw TwitchMinerError.apiError(statusCode: httpResponse.statusCode, message: errorMessage)
                }
            } catch let error as TwitchMinerError {
                // Don't retry auth/rate limit/stale hash errors
                throw error
            } catch {
                if error is CancellationError {
                    throw error
                }
                if let urlError = error as? URLError, urlError.code == .cancelled {
                    throw error
                }
                lastError = error
                if attempt < maxAttempts {
                    let delay = retryDelay(for: attempt)
                    Logger.api.warning("Network error on attempt \(attempt) for \(operationName): \(error.localizedDescription). Retrying in \(String(format: "%.1f", delay))s...")
                    try await sleepBeforeRetry(delay)
                    continue
                }
            }
        }
        
        throw TwitchMinerError.networkError(lastError?.localizedDescription ?? "Max retry attempts reached")
    }

    private func performMeasuredRequest(
        _ request: URLRequest,
        operationName: String,
        rateLimitWaitSeconds: TimeInterval = 0
    ) async throws -> Data {
        let startedAt = Date()
        do {
            let result = try await makeRequestWithRetry(request, operationName: operationName)
            await PerformanceDiagnostics.shared.recordRequest(
                operation: operationName,
                durationSeconds: Date().timeIntervalSince(startedAt),
                succeeded: true,
                retryCount: result.retryCount,
                rateLimitWaitSeconds: rateLimitWaitSeconds + result.coordinationWaitSeconds
            )
            return result.data
        } catch {
            await PerformanceDiagnostics.shared.recordRequest(
                operation: operationName,
                durationSeconds: Date().timeIntervalSince(startedAt),
                succeeded: false,
                rateLimitWaitSeconds: rateLimitWaitSeconds,
                error: error.localizedDescription
            )
            throw error
        }
    }

    /// Make a REST API request
    private func makeRESTRequest(
        url: String,
        method: String,
        body: Data? = nil,
        allowRefreshRetry: Bool = true
    ) async throws -> Data {
        guard let requestURL = URL(string: url) else {
            throw TwitchMinerError.networkError("Invalid URL")
        }

        var request = URLRequest(url: requestURL)
        request.httpMethod = method
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue(clientId, forHTTPHeaderField: "Client-Id")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        if let body = body {
            request.httpBody = body
        }

        let operationName = Self.restOperationName(method: method, url: url)
        do {
            return try await performMeasuredRequest(request, operationName: operationName)
        } catch TwitchMinerError.tokenExpired where allowRefreshRetry {
            await PerformanceDiagnostics.shared.recordTokenRefresh(operation: operationName)
            await traceGQLDebug { "[TwitchAPIClient] \(operationName): token expired, forcing refresh and retrying once" }
            _ = try await refreshAccessTokenAfterExpiry()
            return try await makeRESTRequest(
                url: url,
                method: method,
                body: body,
                allowRefreshRetry: false
            )
        } catch TwitchMinerError.tokenExpired {
            throw Self.rejectedSavedSessionError(operation: operationName)
        }
    }

    /// Make a GraphQL request (rate-limited to ≤5 req/s).
    /// Detects `PersistedQueryNotFound` and surfaces it as a clear error.
    func makeGraphQLRequest(
        request: GraphQLRequest,
        allowRefreshRetry: Bool = true,
        allowHashFallback: Bool = true
    ) async throws -> Data {
        let operationName = request.operationName
        let query = GQLQuery(rawValue: operationName)
        let requestHash = request.sha256Hash

        // Once the bundled hash has been found gone, go straight to SwiftMiner's own
        // document instead of spending a request (and its retries) on the dead hash every
        // time. The mark lapses after `persistedQueryRetrySuppression`, so the hash is
        // tried again periodically in case Twitch restores it.
        if let query,
           requestHash == query.bundledHash,
           query.documentFallback != nil,
           let exhaustedAt = exhaustedPersistedQueries[operationName],
           Date().timeIntervalSince(exhaustedAt) < Self.persistedQueryRetrySuppression {
            let data = try await makeDocumentRequest(
                for: query,
                variables: request.variables,
                allowRefreshRetry: allowRefreshRetry
            )
            queryHashStore.clearRecoveryNeeded(for: query)
            return data
        }
        let requestHashSource: TwitchQueryHashSource?
        if let hashSource = request.hashSource {
            requestHashSource = hashSource
        } else if let query, requestHash != query.bundledHash {
            let resolution = queryHashStore.resolution(for: query)
            // If Safari replaced the candidate between request construction and
            // dispatch, this request is an older candidate, not the active override.
            requestHashSource = resolution.hash == requestHash ? resolution.source : .candidate
        } else {
            requestHashSource = nil
        }
        await traceGQL(operationName)
        let isAuthenticated = !accessToken.isEmpty
        await traceGQLDebug {
            "[TwitchAPIClient] Request: \(operationName) authenticated=\(isAuthenticated)"
        }

        guard let requestURL = URL(string: gqlUrl) else {
            throw TwitchMinerError.networkError("Invalid URL")
        }

        var urlRequest = URLRequest(url: requestURL)
        urlRequest.httpMethod = "POST"
        // Twitch GQL requires "OAuth <token>", not "Bearer <token>"
        let authHeader = "OAuth \(accessToken)"
        urlRequest.setValue(authHeader, forHTTPHeaderField: "Authorization")
        urlRequest.setValue(clientId, forHTTPHeaderField: "Client-Id")
        urlRequest.setValue("application/json; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        urlRequest.setValue("*/*", forHTTPHeaderField: "Accept")
        urlRequest.setValue("en-US", forHTTPHeaderField: "Accept-Language")
        urlRequest.setValue(clientOrigin, forHTTPHeaderField: "Origin")
        urlRequest.setValue(clientOrigin, forHTTPHeaderField: "Referer")
        applyBrowserHeaders(to: &urlRequest)

        // Twitch requires integrity token for dropCampaigns and other protected fields
        if let integrity = try? await getIntegrityToken() {
            urlRequest.setValue(integrity, forHTTPHeaderField: "Client-Integrity")
        }

        let requestBody = request.toJSON()
        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: requestBody)

        do {
            let data = try await performMeasuredRequest(
                urlRequest,
                operationName: operationName,
                rateLimitWaitSeconds: 0
            )
            if let query {
                // Judge the body before trusting the hash. `accept` used to fire on transport
                // success alone, which cannot distinguish a usable document from a different
                // one Twitch is equally happy to serve. Throwing here routes into the same
                // catch that handles a retired persisted query: the hash is retired and the
                // bundled document retried, so a bad discovery costs one request, not a day.
                if request.sha256Hash != query.bundledHash,
                   !query.responseSatisfiesContract(data) {
                    // A reply that says Twitch's backend failed proves nothing about the
                    // hash. Retiring a working discovered hash over an outage is the same
                    // mistake as asking the user for a compatibility update over one.
                    if let failure = reportedServerFailure(query, in: data) { throw failure }
                    throw TwitchMinerError.twitchAPICompatibility(
                        operation: operationName,
                        reason: "The response did not carry the fields SwiftMiner reads for this query."
                    )
                }
                queryHashStore.accept(request.sha256Hash, for: query)
                // A working reply proves the query is not broken, whichever hash carried it.
                // The alarm is raised by a persisted-query miss that outlasted its retries,
                // which one out-of-step edge node can produce, and nothing else lowered it —
                // so a single bad node left the recovery scan reopening Safari every half
                // hour for a query that had been answering all along.
                queryHashStore.clearRecoveryNeeded(for: query)
            }
            return data
        } catch let error as TwitchMinerError
            where allowHashFallback && error.isTwitchAPICompatibilityIssue {
            guard let query else { throw error }
            // The extension may observe a newer candidate while this request is in
            // flight. Judge the hash that was actually sent; never discard the newer
            // value merely because the older one failed on Twitch.
            guard request.sha256Hash != query.bundledHash else {
                // The bundled hash itself is gone. This — and only this — is the moment a
                // Twitch rotation has actually broken SwiftMiner, so record it: the status
                // card reports it and discovery goes looking for the replacement hash.
                queryHashStore.recordRecoveryNeeded(for: query)

                // But a retired hash need not stop anything. The hash was only ever a
                // reference to a document Twitch stores; where SwiftMiner can state that
                // document itself, send it inline and carry on. This is the difference
                // between waiting days for a release and not noticing the rotation at all.
                if query.documentFallback != nil {
                    Logger.api.warning(
                        "[GQL] \(operationName) persisted query is gone; sending SwiftMiner's own query document"
                    )
                    let data = try await makeDocumentRequest(
                        for: query,
                        variables: request.variables,
                        allowRefreshRetry: allowRefreshRetry
                    )
                    // The operation works again, so stop hunting a replacement hash for it.
                    // Without this the recovery scan keeps finding this query "broken" and
                    // reopens Twitch in Safari every half hour, for a value it is no longer
                    // waiting on. The warning above still records that the bundled hash is
                    // stale; refreshing `GQLHashes` in a release is what retires the detour.
                    queryHashStore.clearRecoveryNeeded(for: query)
                    var userInfo: [String: String] = ["operation": operationName]
                    if let accountId { userInfo["accountId"] = accountId }
                    NotificationCenter.default.post(
                        name: Self.ownQueryDocumentNotification,
                        object: nil,
                        userInfo: userInfo
                    )
                    return data
                }

                throw error
            }

            queryHashStore.reject(
                request.sha256Hash,
                for: query,
                source: requestHashSource
            )
            exhaustedPersistedQueries[operationName] = nil
            Logger.api.warning(
                "[GQL] Rejected runtime hash for \(operationName); retrying bundled compatibility fallback"
            )
            let fallback = GraphQLRequest(
                operationName: request.operationName,
                sha256Hash: query.bundledHash,
                variables: request.variables
            )
            return try await makeGraphQLRequest(
                request: fallback,
                allowRefreshRetry: allowRefreshRetry,
                allowHashFallback: false
            )
        } catch TwitchMinerError.tokenExpired where allowRefreshRetry {
            await PerformanceDiagnostics.shared.recordTokenRefresh(operation: operationName)
            await traceGQLDebug { "[TwitchAPIClient] \(operationName): token expired, forcing refresh and retrying once" }
            _ = try await refreshAccessTokenAfterExpiry()
            return try await makeGraphQLRequest(
                request: request,
                allowRefreshRetry: false,
                allowHashFallback: allowHashFallback
            )
        } catch TwitchMinerError.tokenExpired {
            throw Self.rejectedSavedSessionError(operation: operationName)
        }
    }

    func graphQLRequest(
        for query: GQLQuery,
        variables: [String: Any]
    ) -> GraphQLRequest {
        GraphQLRequest(
            query: query,
            resolution: queryHashStore.resolution(for: query),
            variables: variables
        )
    }

    /// Sends SwiftMiner's own document for `query` and judges the reply as strictly as a
    /// discovered hash's: a reply missing what the operation is parsed for is an error,
    /// never data. Twitch's backend failing is reported as the transient failure it is.
    func makeDocumentRequest(
        for query: GQLQuery,
        variables: [String: Any],
        allowRefreshRetry: Bool = true
    ) async throws -> Data {
        guard let document = query.documentFallback else {
            throw TwitchMinerError.twitchAPICompatibility(
                operation: query.rawValue,
                reason: "SwiftMiner has no query document for this operation."
            )
        }
        let exhaustedAt = exhaustedPersistedQueries[query.rawValue]
        let data = try await makeRawGraphQLRequest(
            body: [
                "operationName": query.rawValue,
                "query": document,
                "variables": query.fallbackVariables(from: variables)
            ],
            operationName: query.rawValue,
            allowRefreshRetry: allowRefreshRetry
        )
        // A successful reply clears the operation's "persisted hash is gone" mark, but this
        // reply came from our document and says nothing about the hash. Keep the mark, or
        // every request pays for the dead hash's retries before reaching the document.
        if let exhaustedAt {
            exhaustedPersistedQueries[query.rawValue] = exhaustedAt
        }
        guard query.responseSatisfiesContract(data) else {
            if let failure = reportedServerFailure(query, in: data) { throw failure }
            let messages = GQLQuery.serverFailureMessages(in: data)
            throw TwitchMinerError.twitchAPICompatibility(
                operation: query.rawValue,
                reason: messages.isEmpty
                    ? "SwiftMiner's own query document was not answered in the expected shape."
                    : "Twitch rejected SwiftMiner's own query document: \(messages.joined(separator: "; "))"
            )
        }
        return data
    }

    func makeRawGraphQLRequest(
        body: [String: Any],
        operationName: String,
        allowRefreshRetry: Bool = true
    ) async throws -> Data {
        await traceGQL(operationName)

        guard let requestURL = URL(string: gqlUrl) else {
            throw TwitchMinerError.networkError("Invalid URL")
        }

        var urlRequest = URLRequest(url: requestURL)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("OAuth \(accessToken)", forHTTPHeaderField: "Authorization")
        urlRequest.setValue(clientId, forHTTPHeaderField: "Client-Id")
        urlRequest.setValue("application/json; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        urlRequest.setValue("*/*", forHTTPHeaderField: "Accept")
        urlRequest.setValue("en-US", forHTTPHeaderField: "Accept-Language")
        urlRequest.setValue(clientOrigin, forHTTPHeaderField: "Origin")
        urlRequest.setValue(clientOrigin, forHTTPHeaderField: "Referer")
        applyBrowserHeaders(to: &urlRequest)

        if let integrity = try? await getIntegrityToken() {
            urlRequest.setValue(integrity, forHTTPHeaderField: "Client-Integrity")
        }

        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: body)

        do {
            return try await performMeasuredRequest(
                urlRequest,
                operationName: operationName,
                rateLimitWaitSeconds: 0
            )
        } catch TwitchMinerError.tokenExpired where allowRefreshRetry {
            await PerformanceDiagnostics.shared.recordTokenRefresh(operation: operationName)
            await traceGQLDebug { "[TwitchAPIClient] \(operationName): token expired, forcing refresh and retrying once" }
            _ = try await refreshAccessTokenAfterExpiry()
            return try await makeRawGraphQLRequest(
                body: body,
                operationName: operationName,
                allowRefreshRetry: false
            )
        } catch TwitchMinerError.tokenExpired {
            throw Self.rejectedSavedSessionError(operation: operationName)
        }
    }

    /// Used only after the one permitted token-refresh retry has also received
    /// HTTP 401.  At that point Twitch has rejected the saved session itself,
    /// rather than a stale expiry timestamp on the device.
    static func rejectedSavedSessionError(operation: String) -> TwitchMinerError {
        TwitchMinerError.authenticationFailed(
            "Twitch rejected the saved session while \(operation) (HTTP 401), even after a refresh attempt."
        )
    }

    func gzipCompress(_ data: Data) throws -> Data {
        var stream = z_stream()
        let status = deflateInit2_(
            &stream,
            Z_DEFAULT_COMPRESSION,
            Z_DEFLATED,
            MAX_WBITS + 16,
            8,
            Z_DEFAULT_STRATEGY,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        guard status == Z_OK else {
            throw TwitchMinerError.networkError("Failed to initialize gzip compressor")
        }
        defer { deflateEnd(&stream) }

        return try data.withUnsafeBytes { inputBuffer in
            guard let inputBase = inputBuffer.bindMemory(to: Bytef.self).baseAddress else {
                return Data()
            }
            stream.next_in = UnsafeMutablePointer<Bytef>(mutating: inputBase)
            stream.avail_in = uInt(data.count)

            var output = Data()
            let chunkSize = 16 * 1024
            let buffer = UnsafeMutablePointer<Bytef>.allocate(capacity: chunkSize)
            defer { buffer.deallocate() }

            repeat {
                stream.next_out = buffer
                stream.avail_out = uInt(chunkSize)

                let result = deflate(&stream, Z_FINISH)
                guard result == Z_OK || result == Z_STREAM_END else {
                    throw TwitchMinerError.networkError("Failed to gzip watch event payload")
                }

                output.append(buffer, count: chunkSize - Int(stream.avail_out))
                if result == Z_STREAM_END { break }
            } while true

            return output
        }
    }

    // MARK: - Integrity Token

    /// Fetches (or returns a cached) Twitch integrity token.
    /// Twitch requires `Client-Integrity: <token>` on GQL queries like dropCampaigns.
    private func getIntegrityToken() async throws -> String {
        // Return cached token if still valid (with 60-second buffer)
        if let token = integrityToken, Date() < integrityTokenExpiry.addingTimeInterval(-60) {
            return token
        }

        guard let url = URL(string: integrityUrl) else {
            throw TwitchMinerError.networkError("Invalid integrity URL")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("OAuth \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue(clientId, forHTTPHeaderField: "Client-Id")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // Use same User-Agent as GQL requests for consistency
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(clientOrigin, forHTTPHeaderField: "Origin")
        request.setValue(clientOrigin, forHTTPHeaderField: "Referer")
        applyBrowserHeaders(to: &request, includeSDKCookie: true)

        let startedAt = Date()
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            await PerformanceDiagnostics.shared.recordRequest(
                operation: "IntegrityToken",
                durationSeconds: Date().timeIntervalSince(startedAt),
                succeeded: false,
                error: error.localizedDescription
            )
            throw error
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            await PerformanceDiagnostics.shared.recordRequest(
                operation: "IntegrityToken",
                durationSeconds: Date().timeIntervalSince(startedAt),
                succeeded: false,
                error: "invalid response type"
            )
            throw TwitchMinerError.networkError("Integrity token: invalid response type")
        }
        let integrityStatusCode = httpResponse.statusCode
        await traceGQLDebug { "[TwitchAPIClient] integrity endpoint status: \(integrityStatusCode)" }

        // Twitch returns 200 or 429, but BOTH include a valid token in the body.
        // 429 is a rate-limit signal, but the token is still usable — accept it.
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let token = json["token"] as? String else {
            let msg = String(data: data, encoding: .utf8) ?? "unknown"
            await traceGQLDebug { "[TwitchAPIClient] integrity token response missing token field (status \(integrityStatusCode)): \(msg.prefix(200))" }
            await PerformanceDiagnostics.shared.recordRequest(
                operation: "IntegrityToken",
                durationSeconds: Date().timeIntervalSince(startedAt),
                succeeded: false,
                error: "missing token field (status \(integrityStatusCode))"
            )
            throw TwitchMinerError.networkError("Integrity token fetch failed")
        }

        // Expiry comes as Unix ms timestamp
        let expiryMs = json["expiration"] as? Double ?? (Date().timeIntervalSince1970 + 300) * 1000
        integrityTokenExpiry = Date(timeIntervalSince1970: expiryMs / 1000)
        integrityToken = token

        let expiry = integrityTokenExpiry
        await traceGQLDebug { "[TwitchAPIClient] integrity token refreshed, expires: \(expiry)" }
        await PerformanceDiagnostics.shared.recordRequest(
            operation: "IntegrityToken",
            durationSeconds: Date().timeIntervalSince(startedAt),
            succeeded: true
        )
        return token
    }

    /// Adds only the allow-listed browser identity fields captured with this OAuth token.
    /// The SDK cookie is a renewal seed and must never ride ordinary GQL requests.
    private func applyBrowserHeaders(
        to request: inout URLRequest,
        includeSDKCookie: Bool = false
    ) {
        guard case .browser(let browser) = authenticationContext else { return }

        request.setValue(browser.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(browser.acceptLanguage ?? "en-US", forHTTPHeaderField: "Accept-Language")
        if let value = browser.xDeviceID, !value.isEmpty {
            request.setValue(value, forHTTPHeaderField: "X-Device-Id")
        }
        if let value = browser.deviceID, !value.isEmpty {
            request.setValue(value, forHTTPHeaderField: "Device-ID")
        }
        if let value = browser.clientSessionID, !value.isEmpty {
            request.setValue(value, forHTTPHeaderField: "Client-Session-Id")
        }
        if let value = browser.clientVersion, !value.isEmpty {
            request.setValue(value, forHTTPHeaderField: "Client-Version")
        }
        if includeSDKCookie {
            request.setValue(
                "\(RemoteBrowserSessionBundle.sdkCookieName)=\(browser.sdkCookieValue)",
                forHTTPHeaderField: "Cookie"
            )
        }
    }

    // MARK: - Trace helpers

    private func traceGQL(_ op: String) async {
        await DebugTrace.shared.emit(.graphQL, op)
    }

    func traceGQLDebug(_ message: @Sendable () -> String) async {
        await DebugTrace.shared.emitLazy(.graphQL, message)
    }

    func traceGQLResponse(_ label: String, data: Data, maxCharacters: Int) async {
        await DebugTrace.shared.emitLazy(.graphQL) {
            guard let raw = String(data: data, encoding: .utf8) else {
                return "\(label): <non-utf8 response>"
            }
            return "\(label): \(raw.prefix(maxCharacters))"
        }
    }

    private static func restOperationName(method: String, url: String) -> String {
        guard let components = URLComponents(string: url),
              let host = components.host else {
            return "REST \(method)"
        }

        let path = components.path.isEmpty ? "/" : components.path
        return "REST \(method) \(host)\(path)"
    }

}

// MARK: - Supporting Types

public struct GraphQLRequest {
    public let operationName: String
    public let sha256Hash: String
    public let variables: [String: Any]
    public let hashSource: TwitchQueryHashSource?

    public init(
        operationName: String,
        sha256Hash: String,
        variables: [String: Any],
        hashSource: TwitchQueryHashSource? = nil
    ) {
        self.operationName = operationName
        self.sha256Hash = sha256Hash
        self.variables = variables
        self.hashSource = hashSource
    }

    public init(
        query: GQLQuery,
        resolution: TwitchQueryHashResolution,
        variables: [String: Any]
    ) {
        self.init(
            operationName: query.rawValue,
            sha256Hash: resolution.hash,
            variables: variables,
            hashSource: resolution.source
        )
    }

    /// Convert to JSON dictionary for request body
    public func toJSON() -> [String: Any] {
        let result: [String: Any] = [
            "operationName": operationName,
            "variables": variables,
            "extensions": [
                "persistedQuery": [
                    "version": 1,
                    "sha256Hash": sha256Hash
                ]
            ]
        ]
        return result
    }
}

/// Live drops-enabled channels across Twitch, one per game, shared by every miner.
///
/// The browse is anonymous data, identical for every account, and costs dozens of requests,
/// so one scan serves all TV accounts until it expires. Which campaigns each channel offers
/// is viewer-specific and stays per account.
actor SharedDropsDirectory {
    static let shared = SharedDropsDirectory()
    static let ttl: TimeInterval = 15 * 60

    struct Entry: Sendable, Equatable {
        let gameName: String
        let channelId: String
    }

    private var cached: (entries: [Entry], expiresAt: Date)?
    private var inFlight: Task<[Entry], Error>?

    func channelsByGame(fetch: @escaping @Sendable () async throws -> [Entry]) async throws -> [Entry] {
        if let cached, cached.expiresAt > Date() { return cached.entries }
        if let inFlight { return try await inFlight.value }
        let task = Task { try await fetch() }
        inFlight = task
        defer { inFlight = nil }
        let entries = try await task.value
        cached = (entries, Date().addingTimeInterval(Self.ttl))
        return entries
    }
}

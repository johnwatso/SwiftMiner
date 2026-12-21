import Foundation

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
        var broadcaster: DropCreator? = nil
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

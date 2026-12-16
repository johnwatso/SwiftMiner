import Foundation

public struct InventorySnapshot: Codable, Sendable, Equatable {
    public let accountId: String
    public let benefitIDs: Set<String>
    /// When each claimed benefit was last awarded.
    ///
    /// Twitch reuses a benefit ID across campaigns — the same reward offered on each day of
    /// an event, or on every tier of a daily affiliate campaign — so the ID alone cannot say
    /// which campaign awarded it. The award time can: it falls inside the window of the
    /// campaign that actually granted it. Absent for a benefit Twitch dated poorly.
    public let benefitAwardedAt: [String: Date]
    public let progress: [Progress]
    public let discoveredCampaigns: [Campaign]
    public let lastUpdated: Date

    public init(
        accountId: String,
        benefitIDs: Set<String>,
        benefitAwardedAt: [String: Date] = [:],
        progress: [Progress],
        discoveredCampaigns: [Campaign] = [],
        lastUpdated: Date = Date()
    ) {
        self.accountId = accountId
        self.benefitIDs = benefitIDs
        self.benefitAwardedAt = benefitAwardedAt
        self.progress = progress
        self.discoveredCampaigns = discoveredCampaigns
        self.lastUpdated = lastUpdated
    }

    public static func empty(accountId: String) -> InventorySnapshot {
        InventorySnapshot(accountId: accountId, benefitIDs: [], progress: [], discoveredCampaigns: [], lastUpdated: .distantPast)
    }

    func isPersistenceEquivalent(to other: InventorySnapshot) -> Bool {
        accountId == other.accountId
            && benefitIDs == other.benefitIDs
            // A reused reward ID can belong to a different campaign after a new award.
            && benefitAwardedAt == other.benefitAwardedAt
            && progress.persistenceElementsEqual(other.progress)
            && discoveredCampaigns.persistenceElementsEqual(other.discoveredCampaigns)
    }
}

public enum InventorySnapshotSource: String, Sendable, Equatable {
    /// The snapshot was returned by Twitch during this call.
    case network
    /// A still-valid in-memory or on-disk cache satisfied a normal read.
    case cache
    /// Twitch failed during a normal read, so an older cache was returned for offline display.
    case staleCacheFallback
}

public struct InventoryFetchResult: Sendable, Equatable {
    public let snapshot: InventorySnapshot
    public let source: InventorySnapshotSource

    public var isAuthoritative: Bool { source == .network }

    public init(snapshot: InventorySnapshot, source: InventorySnapshotSource) {
        self.snapshot = snapshot
        self.source = source
    }
}

public actor InventoryService {
    private let apiClient: TwitchAPIClient
    private var accountId: String?
    private var snapshotCache: InventorySnapshot?
    private var lastPersistenceAt: Date?
    /// Invalidates responses started before history was cleared or the account changed.
    private var cacheGeneration = UUID()
    private let cacheDuration: TimeInterval = 60
    private let persistenceRefreshInterval: TimeInterval = 30 * 60

    public init(apiClient: TwitchAPIClient) {
        self.apiClient = apiClient
    }

    public func setAccountId(_ accountId: String) {
        if self.accountId != accountId {
            cacheGeneration = UUID()
        }
        self.accountId = accountId

        if snapshotCache?.accountId != accountId {
            snapshotCache = InventoryDiskCache.load(accountId: accountId)
            lastPersistenceAt = snapshotCache?.lastUpdated
        }
    }

    public func fetchInventory(forceRefresh: Bool = false) async throws -> InventorySnapshot {
        try await fetchInventoryResult(forceRefresh: forceRefresh).snapshot
    }

    /// Fetches inventory together with its provenance.
    ///
    /// A forced refresh is strict: if Twitch cannot supply a new snapshot, the error is
    /// propagated even when an older cache exists. This prevents mining and recovery logic
    /// from mistaking stale disk state for authoritative server state. Normal UI reads retain
    /// the existing offline-cache fallback.
    public func fetchInventoryResult(forceRefresh: Bool = false) async throws -> InventoryFetchResult {
        guard let accountId else {
            return InventoryFetchResult(snapshot: .empty(accountId: ""), source: .cache)
        }

        if !forceRefresh,
           let snapshotCache,
           Date().timeIntervalSince(snapshotCache.lastUpdated) < cacheDuration {
            return InventoryFetchResult(snapshot: snapshotCache, source: .cache)
        }
        let generation = cacheGeneration

        do {
            let result = try await apiClient.fetchInventory()
            let claimedBenefits = await apiClient.getClaimedBenefits()
            guard generation == cacheGeneration else { throw CancellationError() }
            let claimed = Self.preservingKnownBenefits(
                fresh: claimedBenefits,
                previous: snapshotCache
            )
            let snapshot = InventorySnapshot(
                accountId: accountId,
                benefitIDs: claimed.benefitIDs,
                benefitAwardedAt: claimed.awardedAt,
                progress: result.progress,
                discoveredCampaigns: result.discoveredCampaigns
            )
            let contentChanged = !(snapshotCache?.isPersistenceEquivalent(to: snapshot) ?? false)
            snapshotCache = snapshot
            let needsFreshTimestamp = lastPersistenceAt.map {
                snapshot.lastUpdated.timeIntervalSince($0) >= persistenceRefreshInterval
            } ?? true
            if contentChanged || needsFreshTimestamp {
                InventoryDiskCache.save(snapshot)
                lastPersistenceAt = snapshot.lastUpdated
            }
            return InventoryFetchResult(snapshot: snapshot, source: .network)
        } catch {
            // A response for an old generation must neither repopulate history nor fall
            // back to another account's cache after an account switch.
            guard generation == cacheGeneration else { throw CancellationError() }
            if forceRefresh {
                throw error
            }
            if let cached = await currentSnapshot() {
                return InventoryFetchResult(snapshot: cached, source: .staleCacheFallback)
            }
            throw error
        }
    }


    /// Twitch never un-awards a claimed benefit, so a snapshot that comes back with none
    /// where we previously held some describes a degraded response, not an emptied
    /// inventory. Believing it is expensive: `DropsService.mergeInventory` treats the
    /// benefit set as the sole source of truth for claimed state, so an empty one marks
    /// every earned drop unclaimed, and finished campaigns return to mining as AVAILABLE
    /// with a full slate of "earnable" drops. That is exactly how a completed THE FINALS
    /// campaign sent the fleet hunting streams for a reward it had already claimed.
    ///
    /// Only the wholesale-empty case is covered. A snapshot that still lists benefits is
    /// trusted as-is, so this can never resurrect a benefit Twitch has genuinely dropped
    /// from a non-empty list.
    static func preservingKnownBenefits(
        fresh: [String: TwitchAPIClient.ClaimedBenefit],
        previous: InventorySnapshot?
    ) -> (benefitIDs: Set<String>, awardedAt: [String: Date]) {
        let freshIDs = Set(fresh.keys)
        guard freshIDs.isEmpty,
              let previous,
              !previous.benefitIDs.isEmpty else {
            return (freshIDs, fresh.mapValues(\.lastAwardedAt))
        }

        Logger.campaigns.warning(
            "Inventory returned no claimed benefits; keeping \(previous.benefitIDs.count) already known rather than marking every drop unclaimed"
        )
        return (previous.benefitIDs, previous.benefitAwardedAt)
    }

    public func currentSnapshot() async -> InventorySnapshot? {
        if let snapshotCache {
            return snapshotCache
        }

        guard let accountId else { return nil }

        let snapshot = InventoryDiskCache.load(accountId: accountId)
        snapshotCache = snapshot
        return snapshot
    }

    /// Checks if a drop is claimed based on its benefit ID.
    /// This uses the cached benefit IDs from the most recent inventory fetch.
    public func isDropClaimed(benefitID: String) async -> Bool {
        guard let snapshot = await currentSnapshot() else { return false }
        return snapshot.benefitIDs.contains(benefitID)
    }

    public func clearCache() {
        cacheGeneration = UUID()
        snapshotCache = nil
        lastPersistenceAt = nil
        guard let accountId else {
            return
        }

        InventoryDiskCache.clear(accountId: accountId)
    }
}

enum InventoryDiskCache {
    private static let directoryName = "com.swiftminer"
    private static let folderName = "inventory-snapshots"

    private static func fileURL(accountId: String) -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let directory = appSupport
            .appendingPathComponent(directoryName, isDirectory: true)
            .appendingPathComponent(folderName, isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent(Account.cacheFileName(for: accountId))
    }

    static func save(_ snapshot: InventorySnapshot) {
        guard !snapshot.accountId.isEmpty else { return }

        do {
            let data = try JSONEncoder().encode(snapshot)
            try data.write(to: fileURL(accountId: snapshot.accountId), options: .atomic)
        } catch {
            Logger.campaigns.error("[InventoryDiskCache] Save failed: \(error.localizedDescription)")
        }
    }

    static func load(accountId: String) -> InventorySnapshot? {
        guard !accountId.isEmpty else { return nil }
        guard let data = try? Data(contentsOf: fileURL(accountId: accountId)) else {
            return nil
        }
        return try? JSONDecoder().decode(InventorySnapshot.self, from: data)
    }

    static func clear(accountId: String) {
        guard !accountId.isEmpty else { return }
        try? FileManager.default.removeItem(at: fileURL(accountId: accountId))
    }

    static func clearAll() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let directory = appSupport
            .appendingPathComponent(directoryName, isDirectory: true)
            .appendingPathComponent(folderName, isDirectory: true)
        try? FileManager.default.removeItem(at: directory)
    }
}

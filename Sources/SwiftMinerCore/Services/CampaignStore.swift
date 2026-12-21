import Foundation

/// The UI snapshot published by AggregatedCampaignDataService. Load the
/// launch snapshot eagerly, then serialize cache writes off the main actor.
@Observable
@MainActor
public final class CampaignStore {

    // MARK: - Public state

    public var campaigns: [Campaign] = []
    public var isLoading = false
    public var lastError: Error?

    // MARK: - Init

    public init() {
        // Load cached campaigns immediately so the UI has data before the first API call
        campaigns = CampaignStoreDiskCache.load()
        if !campaigns.isEmpty {
            Logger.campaigns.info("Loaded \(campaigns.count) cached campaigns from disk")
        }
    }

    // MARK: - Data Update

    /// Update the store with a new list of campaigns.
    /// This should be called by the aggregator (CampaignDataService).
    public func updateCampaigns(_ newCampaigns: [Campaign]) {
        self.campaigns = newCampaigns
        Self.writer.async { CampaignStoreDiskCache.save(newCampaigns) }
    }

    private static let writer = DispatchQueue(label: "com.swiftminer.campaign-cache", qos: .utility)

    public func flush() async {
        await withCheckedContinuation { continuation in
            Self.writer.async { continuation.resume() }
        }
    }
}

// MARK: - Campaign Disk Cache

/// Persists campaigns to disk so the UI has data immediately on relaunch
/// without waiting for a fresh API call. Campaigns are non-sensitive
/// (publicly available Twitch data), so no encryption is needed.
enum CampaignStoreDiskCache {
    private static let directoryName = "com.swiftminer"
    private static let fileName = "campaigns-cache.json"
    /// Cache expires after 1 hour — stale campaigns are discarded on load
    private static let maxAge: TimeInterval = 3600

    private struct CacheEnvelope: Codable {
        let savedAt: Date
        let campaigns: [Campaign]
    }

    private static var fileURL: URL {
        let appSupport = SwiftMinerRuntime.isRunningTests ? SwiftMinerRuntime.testSupportDirectory : FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = appSupport.appendingPathComponent(directoryName, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(fileName)
    }

    static func save(_ campaigns: [Campaign]) {
        do {
            let envelope = CacheEnvelope(savedAt: Date(), campaigns: campaigns)
            let data = try JSONEncoder().encode(envelope)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            Logger.campaigns.error("[CampaignStoreDiskCache] Save failed: \(error.localizedDescription)")
        }
    }

    static func load() -> [Campaign] {
        guard let data = try? Data(contentsOf: fileURL),
              let envelope = try? JSONDecoder().decode(CacheEnvelope.self, from: data) else {
            return []
        }
        // Discard stale cache
        guard Date().timeIntervalSince(envelope.savedAt) < maxAge else {
            Logger.campaigns.warning("[CampaignStoreDiskCache] Cache expired, ignoring")
            return []
        }
        return envelope.campaigns
    }

    static func clear() {
        try? FileManager.default.removeItem(at: fileURL)
    }
}

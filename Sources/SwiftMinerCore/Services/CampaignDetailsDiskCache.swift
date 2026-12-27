import Foundation

/// Persists `TwitchAPIClient`'s campaign-details and link-state caches across launches.
///
/// Both caches live only in actor memory, so every cold launch re-fetched
/// `DropCampaignDetails` for every time-active campaign — around a hundred requests per
/// account, metered by the process-wide 5-per-second `TwitchRequestCoordinator` gate, and
/// paid again by each additional account. That fan-out is the bulk of the wait before the
/// first mining cycle can start. Restoring the caches from disk turns a relaunch inside
/// the cache window into a single dashboard request.
///
/// Entries keep the expiry they were given in memory: nothing is resurrected past the
/// lifetime it would otherwise have had, and expired entries are dropped on load. In
/// particular the account link-state window is untouched, so linking or unlinking a game
/// account is still picked up within `campaignLinkStateTTL`. A deferred extension can
/// cause an earlier refresh after relaunch, never a later one.
///
/// Files are per account (keyed by Twitch login, which is what the cache keys embed) and
/// contain campaign/drop state plus a boolean link flag, but no credentials or OAuth
/// tokens. This matches the existing `CampaignStoreDiskCache` data boundary.
enum CampaignDetailsDiskCache {
    private static let directoryName = "com.swiftminer"
    private static let folderName = "campaign-details"
    static let maxApprovedChannelEntries = 600
    static let maxRememberedCampaignEntries = 600

    struct DetailsEntry: Codable, Equatable {
        let campaign: Campaign
        let expiresAt: Date
    }

    struct LinkStateEntry: Codable, Equatable {
        let isAccountConnected: Bool
        let expiresAt: Date
    }

    /// A restricted campaign's approved channels, kept until the campaign itself ends.
    ///
    /// Deliberately outlives the details entry it came from. Twitch omits this list on some
    /// fetches, and a launch that lands on one of those omissions has nothing to probe and
    /// nothing to subscribe to — the campaign is visible and unmineable. Remembering the
    /// list across launches is what makes it recoverable at all: within a session there may
    /// simply never have been a fetch that carried it.
    struct ApprovedChannelsEntry: Codable, Equatable {
        let channels: [Channel]
        /// The campaign's own end date: past it the list can never be useful again.
        let expiresAt: Date
    }

    /// Campaign-global fields that must survive longer than a details-cache entry. A claim
    /// deliberately invalidates account-specific details, but it must not erase the last
    /// complete drop definition or the last explicit restriction answer needed to repair
    /// the response that follows.
    struct RememberedCampaignEntry: Codable, Equatable {
        let drops: [Drop]
        let allowIsEnabled: Bool?
        let expiresAt: Date
        /// Watch tiers seen only on a channel. Inventory can supply their types later.
        var channelWatchDrops: [Drop]? = nil
    }

    struct Contents {
        let savedAt: Date
        let details: [String: DetailsEntry]
        let linkStates: [String: LinkStateEntry]
        let approvedChannels: [String: ApprovedChannelsEntry]
        let rememberedCampaigns: [String: RememberedCampaignEntry]

        var isEmpty: Bool {
            details.isEmpty
                && linkStates.isEmpty
                && approvedChannels.isEmpty
                && rememberedCampaigns.isEmpty
        }

        // Reconciliation can temporarily change a definition and then restore it in
        // the same pass. Compare the final snapshot before encoding megabytes of JSON.
        // A later deadline alone can wait for the next checkpoint. A restart in the
        // meantime merely refetches sooner. Never defer a shorter lifetime or new data.
        func canReuse(for next: Contents) -> Bool {
            guard approvedChannels == next.approvedChannels,
                  rememberedCampaigns == next.rememberedCampaigns else { return false }
            if details == next.details && linkStates == next.linkStates { return true }
            let elapsed = next.savedAt.timeIntervalSince(savedAt)
            guard (0..<(15 * 60)).contains(elapsed),
                  details.count == next.details.count,
                  linkStates.count == next.linkStates.count else { return false }
            for (key, entry) in next.details {
                guard let old = details[key], old.expiresAt <= entry.expiresAt,
                      old.campaign == entry.campaign else { return false }
            }
            for (key, entry) in next.linkStates {
                guard let old = linkStates[key], old.expiresAt <= entry.expiresAt,
                      old.isAccountConnected == entry.isAccountConnected else { return false }
            }
            return true
        }

        static let empty = Contents(
            savedAt: .distantPast,
            details: [:],
            linkStates: [:],
            approvedChannels: [:],
            rememberedCampaigns: [:]
        )
    }

    private struct Envelope: Codable {
        let savedAt: Date
        let details: [String: DetailsEntry]
        let linkStates: [String: LinkStateEntry]
        /// Absent in files written before approved channels were persisted.
        let approvedChannels: [String: ApprovedChannelsEntry]?
        /// Absent in files written before refresh reconciliation was persisted.
        let rememberedCampaigns: [String: RememberedCampaignEntry]?
    }

    // Keep one atomic file per login. Large snapshots repeat the same channel
    // lists and rewards many times. A versioned JSON wrapper lets older builds
    // treat the file as a cache miss without leaving a second stale copy behind.
    private struct CompressedEnvelope: Codable {
        let lzfseV1: Data
    }

    private static func encode(_ envelope: Envelope) throws -> Data {
        let encoder = JSONEncoder()
        let plain = try encoder.encode(envelope)
        guard plain.count >= 64 * 1024,
              let compressed = try? (plain as NSData).compressed(using: .lzfse),
              let wrapped = try? encoder.encode(CompressedEnvelope(lzfseV1: compressed as Data)),
              wrapped.count < plain.count else { return plain }
        return wrapped
    }

    private static func decode(_ data: Data) throws -> Envelope {
        let decoder = JSONDecoder()
        if let wrapped = try? decoder.decode(CompressedEnvelope.self, from: data) {
            let plain = try (wrapped.lzfseV1 as NSData).decompressed(using: .lzfse)
            return try decoder.decode(Envelope.self, from: plain as Data)
        }
        return try decoder.decode(Envelope.self, from: data)
    }

    /// Twitch logins are `[a-zA-Z0-9_]`, but the value reaches us from the API, so it is
    /// reduced to a safe basename rather than trusted as one.
    private static func sanitized(_ userLogin: String) -> String? {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-"))
        let cleaned = String(
            userLogin.lowercased().unicodeScalars.filter { allowed.contains($0) }
        )
        return cleaned.isEmpty ? nil : cleaned
    }

    private static func directoryURL() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSupport
            .appendingPathComponent(directoryName, isDirectory: true)
            .appendingPathComponent(folderName, isDirectory: true)
    }

    private static func fileURL(userLogin: String) -> URL? {
        guard let name = sanitized(userLogin) else { return nil }
        return directoryURL().appendingPathComponent("\(name).json")
    }

    @discardableResult
    static func save(
        details: [String: DetailsEntry],
        linkStates: [String: LinkStateEntry],
        approvedChannels: [String: ApprovedChannelsEntry] = [:],
        rememberedCampaigns: [String: RememberedCampaignEntry] = [:],
        userLogin: String,
        previous: Contents? = nil,
        now: Date = Date()
    ) -> Contents? {
        guard let url = fileURL(userLogin: userLogin) else { return nil }
        // Expired entries are worthless to a future launch; drop them before writing so
        // the file cannot grow without bound across cycles.
        let liveDetails = details.filter { $0.value.expiresAt > now }
        let liveLinkStates = linkStates.filter { $0.value.expiresAt > now }
        // Approved channels expire with the campaign rather than with its details window:
        // the whole point is to still have them on a launch where Twitch omits them.
        let liveApprovedChannels = Dictionary(
            uniqueKeysWithValues: approvedChannels
                .filter { $0.value.expiresAt > now }
                .sorted { $0.value.expiresAt > $1.value.expiresAt }
                .prefix(maxApprovedChannelEntries)
                .map { ($0.key, $0.value) }
        )
        let liveRememberedCampaigns = Dictionary(
            uniqueKeysWithValues: rememberedCampaigns
                .filter { $0.value.expiresAt > now }
                .sorted { $0.value.expiresAt > $1.value.expiresAt }
                .prefix(maxRememberedCampaignEntries)
                .map { ($0.key, $0.value) }
        )
        let next = Contents(
            savedAt: now, details: liveDetails, linkStates: liveLinkStates,
            approvedChannels: liveApprovedChannels, rememberedCampaigns: liveRememberedCampaigns
        )
        do {
            if next.isEmpty {
                if FileManager.default.fileExists(atPath: url.path) {
                    try FileManager.default.removeItem(at: url)
                }
                return .empty
            }
            if let previous, previous.canReuse(for: next), FileManager.default.fileExists(atPath: url.path) {
                return previous
            }
            let envelope = Envelope(
                savedAt: now,
                details: liveDetails,
                linkStates: liveLinkStates,
                approvedChannels: liveApprovedChannels,
                rememberedCampaigns: liveRememberedCampaigns
            )
            let data = try encode(envelope)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            return next
        } catch {
            Logger.campaigns.error("[CampaignDetailsDiskCache] Save failed: \(error.localizedDescription)")
            return nil
        }
    }

    static func load(userLogin: String) -> Contents {
        guard let url = fileURL(userLogin: userLogin),
              let data = try? Data(contentsOf: url),
              let envelope = try? decode(data) else {
            return .empty
        }

        let now = Date()
        // A file from before refresh reconciliation has no remembered baseline. Its details
        // entry may itself be the degraded four-hour answer this fix is intended to stop, so
        // force one fresh lookup on upgrade instead of carrying that risk forward. The
        // shorter-lived link observations and independently persisted ACLs remain useful.
        let details = envelope.rememberedCampaigns == nil
            ? [:]
            : envelope.details.filter { $0.value.expiresAt > now }
        let linkStates = envelope.linkStates.filter { $0.value.expiresAt > now }
        let approvedChannels = (envelope.approvedChannels ?? [:]).filter { $0.value.expiresAt > now }
        let rememberedCampaigns = (envelope.rememberedCampaigns ?? [:]).filter { $0.value.expiresAt > now }
        return Contents(
            savedAt: envelope.savedAt,
            details: details,
            linkStates: linkStates,
            approvedChannels: approvedChannels,
            rememberedCampaigns: rememberedCampaigns
        )
    }

    static func clear(userLogin: String) {
        guard let url = fileURL(userLogin: userLogin) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    static func clearAll() {
        try? FileManager.default.removeItem(at: directoryURL())
    }
}

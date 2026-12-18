import Foundation
import SwiftMinerCore

/// Derived state for Discord. Not a direct reflection of internal miner state.
/// Enforces 1 Discord = 1 Twitch relationship for the bot interface.
public struct DiscordUserProjection: Codable, Sendable {
    public let discordUserId: String
    public let state: ProjectionState
    public let account: Account?
    public let activeCampaign: ActiveCampaign?
    /// Web only. Keep the campaign list with the miner whose inventory it describes.
    public internal(set) var campaigns: [WebCampaignSummary]?
    public let recentCompletedCampaigns: [RecentCampaign]
    /// Drops claimed by this account within the trailing 7 days (rolling).
    public let dropsClaimedThisWeek: Int
    public let issues: [Issue]
    public let dmState: DiscordDMState
    public let priorityGames: [String]
    /// Canonical remote box-art URLs keyed by normalized game name. This avoids
    /// making web clients guess Twitch CDN URLs from user-facing game names.
    public let priorityGameArtwork: [String: String]
    /// Games prioritised specifically for this user's miner, excluding the global list.
    public let personalPriorityGames: [String]
    /// Whether the operator-level priority list is appended after personal priorities.
    public let includesGlobalPriorityGames: Bool
    /// The user-facing source selection for this miner's priority queue.
    public let prioritySource: String
    /// Franchise-wide wildcard rules appearing in either priority list, keyed by
    /// the opaque token that list carries. Absent when no wildcard is in use, so
    /// older clients see an unchanged payload.
    public let priorityFamilies: [String: PriorityFamily]?
    /// Games excluded only for this miner (global exclusions are not repeated).
    public let excludedGames: [String]
    /// Total configured miners on this SwiftMiner host. Used to hide multi-miner-only controls.
    public let configuredMinerCount: Int
    /// Who set the shared priority list this host mines from. Clients attribute
    /// the list to this person rather than to "the operator"; nil when nobody
    /// can be named, which is the cue to fall back to generic copy.
    public let sharedPriorityOwner: PriorityOwner?
    /// Live health details for browser triage. Nil when the miner is not available.
    public let diagnostics: Diagnostics?

    public init(
        discordUserId: String,
        state: ProjectionState,
        account: Account? = nil,
        activeCampaign: ActiveCampaign? = nil,
        recentCompletedCampaigns: [RecentCampaign] = [],
        dropsClaimedThisWeek: Int = 0,
        issues: [Issue] = [],
        dmState: DiscordDMState = DiscordDMState(),
        priorityGames: [String] = [],
        priorityGameArtwork: [String: String] = [:],
        personalPriorityGames: [String] = [],
        includesGlobalPriorityGames: Bool = true,
        prioritySource: String = "global",
        excludedGames: [String] = [],
        configuredMinerCount: Int = 1,
        sharedPriorityOwner: PriorityOwner? = nil,
        diagnostics: Diagnostics? = nil
    ) {
        self.discordUserId = discordUserId
        self.state = state
        self.account = account
        self.activeCampaign = activeCampaign
        self.recentCompletedCampaigns = recentCompletedCampaigns
        self.dropsClaimedThisWeek = dropsClaimedThisWeek
        self.issues = issues
        self.dmState = dmState
        self.priorityGames = priorityGames
        self.priorityFamilies = PriorityFamily.catalog(for: priorityGames + personalPriorityGames)
        self.priorityGameArtwork = priorityGameArtwork
        self.personalPriorityGames = personalPriorityGames
        self.includesGlobalPriorityGames = includesGlobalPriorityGames
        self.prioritySource = prioritySource
        self.excludedGames = excludedGames
        self.configuredMinerCount = configuredMinerCount
        self.sharedPriorityOwner = sharedPriorityOwner
        self.diagnostics = diagnostics
    }

    /// A wildcard rule as clients display and match it: the token in a priority
    /// list stands for every title the franchise runs, now and later.
    public struct PriorityFamily: Codable, Sendable, Equatable {
        public let name: String
        public let detail: String
        /// Normalised franchise name; a title matches when it equals this or
        /// starts with it followed by a space.
        public let matchPrefix: String

        static func catalog(for rules: [String]) -> [String: PriorityFamily]? {
            var families: [String: PriorityFamily] = [:]
            for rule in rules {
                guard let family = GameWildcard(priorityToken: rule) else { continue }
                families[rule] = PriorityFamily(
                    name: family.displayName,
                    detail: family.matchingDescription,
                    matchPrefix: family.matchPrefix
                )
            }
            return families.isEmpty ? nil : families
        }
    }

    /// The person whose shared priority list a miner follows, resolved to one
    /// handle a reader would recognise. Discord wins over Twitch when both are
    /// known, because a miner reached this dashboard through Discord.
    public struct PriorityOwner: Codable, Sendable, Equatable {
        public enum Source: String, Codable, Sendable {
            case discord
            case twitch
        }

        /// The handle without a leading `@`. Never an internal identifier.
        public let handle: String
        public let source: Source

        public init(handle: String, source: Source) {
            self.handle = handle
            self.source = source
        }

        /// The single place the fallback order lives: SwiftBot / Discord
        /// identity first, the Twitch login second, and nothing at all when
        /// neither is known so callers can use generic copy instead of an
        /// empty `@`.
        public static func resolve(
            discordUsername: String? = nil,
            discordDisplayName: String? = nil,
            twitchUsername: String? = nil
        ) -> PriorityOwner? {
            func clean(_ value: String?) -> String? {
                let trimmed = value?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "@"))
                return (trimmed?.isEmpty ?? true) ? nil : trimmed
            }
            if let discord = clean(discordUsername) ?? clean(discordDisplayName) {
                return PriorityOwner(handle: discord, source: .discord)
            }
            if let twitch = clean(twitchUsername) {
                return PriorityOwner(handle: twitch, source: .twitch)
            }
            return nil
        }
    }

    public enum ProjectionState: String, Codable, Sendable {
        case notConfigured = "notConfigured"
        case active = "active"
        case idle = "idle"
        case blocked = "blocked"
    }

    public struct Account: Codable, Sendable {
        public let twitchAccountId: String
        public let username: String
        /// The name this account was given in the app, when it has one. Clients
        /// lead with it and keep `username` as the Twitch identity underneath,
        /// the way the app's miner list does. Nil when the service runs
        /// standalone, since nicknames live in the app's account store.
        public let nickname: String?
        /// A custom Twitch profile picture, when one is available. The generic
        /// Twitch placeholder is deliberately omitted so clients can use their
        /// own fallback artwork.
        public let profileImageURL: URL?
        /// The linked Discord user's profile picture, including Discord's
        /// generated account avatar. Web clients honour it when Discord is the
        /// explicit preference; Twitch-first fallback still requires a custom
        /// Discord picture.
        public let discordProfileImageURL: URL?
        /// The picture service this account is set to in the app. Clients try
        /// the preferred service first and the other one as a fallback, so the
        /// dashboard shows what the app shows. False when the service runs
        /// standalone, which leaves clients on the Twitch-first order.
        public let prefersDiscordProfileImage: Bool
        /// True when the account's token was issued to Twitch's Android app. Twitch no longer
        /// accepts that client for new sign-ins, so clients warn before removing such an
        /// account. False when the service runs standalone, which has no issuing-client record.
        public let usesLegacyAndroidSignIn: Bool

        public init(
            twitchAccountId: String,
            username: String,
            nickname: String? = nil,
            profileImageURL: URL? = nil,
            discordProfileImageURL: URL? = nil,
            prefersDiscordProfileImage: Bool = false,
            usesLegacyAndroidSignIn: Bool = false
        ) {
            self.twitchAccountId = twitchAccountId
            self.username = username
            self.nickname = nickname
            self.profileImageURL = profileImageURL
            self.discordProfileImageURL = discordProfileImageURL
            self.prefersDiscordProfileImage = prefersDiscordProfileImage
            self.usesLegacyAndroidSignIn = usesLegacyAndroidSignIn
        }
    }

    public struct ActiveCampaign: Codable, Sendable {
        public let campaignId: String
        public let game: String
        public let progress: Progress
        public let endsAt: Date
        /// Twitch box art for the game, when known — lets web clients show the
        /// same artwork as the native GUI instead of guessing CDN URLs.
        public let boxArtURL: String?
        public let currentChannelName: String?
        public let currentChannelId: String?
        public let campaignName: String?
        public let nextDropName: String?
        public let nextDropImageURL: String?

        public init(
            campaignId: String,
            game: String,
            progress: Progress,
            endsAt: Date,
            boxArtURL: String? = nil,
            currentChannelName: String? = nil,
            currentChannelId: String? = nil,
            campaignName: String? = nil,
            nextDropName: String? = nil,
            nextDropImageURL: String? = nil
        ) {
            self.campaignId = campaignId
            self.game = game
            self.progress = progress
            self.endsAt = endsAt
            self.boxArtURL = boxArtURL
            self.currentChannelName = currentChannelName
            self.currentChannelId = currentChannelId
            self.campaignName = campaignName
            self.nextDropName = nextDropName
            self.nextDropImageURL = nextDropImageURL
        }
    }

    public struct Progress: Codable, Sendable {
        public let current: Int
        public let required: Int
        public let unit: String
        public let pct: Int

        public init(current: Int, required: Int, unit: String, pct: Int) {
            self.current = current
            self.required = required
            self.unit = unit
            self.pct = pct
        }
    }

    public struct RecentCampaign: Codable, Sendable, Identifiable {
        public var id: String { campaignId }
        public let campaignId: String
        public let campaignName: String
        public let game: String
        public let completedAt: Date?
        public let claimedDrops: Int
        public let totalDrops: Int
        /// When the campaign ends (or ended), so a partial one can say whether
        /// the rest can still be earned.
        public let endsAt: Date?
        /// Twitch box art for the game, when known.
        public let boxArtURL: String?
        /// Absent in historical records whose individual reward detail was not retained.
        public let rewards: [WebCampaignReward]?

        public init(
            campaignId: String,
            campaignName: String,
            game: String,
            completedAt: Date? = nil,
            claimedDrops: Int,
            totalDrops: Int,
            endsAt: Date? = nil,
            boxArtURL: String? = nil,
            rewards: [WebCampaignReward]? = nil
        ) {
            self.campaignId = campaignId
            self.campaignName = campaignName
            self.game = game
            self.completedAt = completedAt
            self.claimedDrops = claimedDrops
            self.totalDrops = totalDrops
            self.endsAt = endsAt
            self.boxArtURL = boxArtURL
            self.rewards = rewards
        }
    }

    public struct Diagnostics: Codable, Sendable {
        public let health: String
        public let statusRaw: String
        public let statusLabel: String
        public let isRunning: Bool
        public let isHealthy: Bool
        public let isStalled: Bool
        public let stallConfidencePercent: Int
        public let stallSignals: [String]
        public let lastSuccessfulPollAt: Date?
        public let lastEventAt: Date?
        public let lastCampaignRefreshAt: Date?
        public let minutesSinceLastProgress: Int?
        public let currentChannelName: String?
        public let currentChannelId: String?
        public let lastSwitchReason: String?
        public let lastSwitchAt: Date?
        public let recentEvents: [DiagnosticEvent]

        public init(
            health: String,
            statusRaw: String,
            statusLabel: String,
            isRunning: Bool,
            isHealthy: Bool,
            isStalled: Bool,
            stallConfidencePercent: Int,
            stallSignals: [String],
            lastSuccessfulPollAt: Date?,
            lastEventAt: Date?,
            lastCampaignRefreshAt: Date?,
            minutesSinceLastProgress: Int?,
            currentChannelName: String?,
            currentChannelId: String?,
            lastSwitchReason: String?,
            lastSwitchAt: Date?,
            recentEvents: [DiagnosticEvent]
        ) {
            self.health = health
            self.statusRaw = statusRaw
            self.statusLabel = statusLabel
            self.isRunning = isRunning
            self.isHealthy = isHealthy
            self.isStalled = isStalled
            self.stallConfidencePercent = stallConfidencePercent
            self.stallSignals = stallSignals
            self.lastSuccessfulPollAt = lastSuccessfulPollAt
            self.lastEventAt = lastEventAt
            self.lastCampaignRefreshAt = lastCampaignRefreshAt
            self.minutesSinceLastProgress = minutesSinceLastProgress
            self.currentChannelName = currentChannelName
            self.currentChannelId = currentChannelId
            self.lastSwitchReason = lastSwitchReason
            self.lastSwitchAt = lastSwitchAt
            self.recentEvents = recentEvents
        }
    }

    public struct DiagnosticEvent: Codable, Sendable, Identifiable {
        public var id: String { "\(timestamp.timeIntervalSince1970)-\(type)-\(summary)" }
        public let timestamp: Date
        public let type: String
        public let summary: String

        public init(timestamp: Date, type: String, summary: String) {
            self.timestamp = timestamp
            self.type = type
            self.summary = summary
        }
    }

    public struct Issue: Codable, Sendable, Identifiable {
        public var id: String { issueId }
        public let issueId: String
        public let type: String
        public let campaignId: String?
        public let game: String?
        public let message: String
        public let action: String // "link_account | ignore_campaign | ignore_game"

        public init(
            issueId: String,
            type: String,
            campaignId: String? = nil,
            game: String? = nil,
            message: String,
            action: String
        ) {
            self.issueId = issueId
            self.type = type
            self.campaignId = campaignId
            self.game = game
            self.message = message
            self.action = action
        }
    }
}

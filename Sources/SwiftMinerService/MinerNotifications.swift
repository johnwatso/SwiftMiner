import Foundation

// MARK: - Miner notifications
//
// Each miner's owner chooses which events they hear about as a Discord DM
// through SwiftBot. The preferences live in the host app; this file is the
// shared vocabulary and the contract the dashboard routes speak.

/// The events an owner can be told about.
public enum MinerNotificationEvent: String, Codable, Sendable, CaseIterable {
    case campaignClaimed
    case accountLinking
    case campaignDetected
    /// Sign-in expired or the account needs manual attention. Mining has
    /// stopped, so this one cannot be turned off.
    case signInRequired

    public var isAlwaysOn: Bool { self == .signInRequired }
}

/// One account's choices. Defaults match the behaviour before preferences
/// existed: every event on.
public struct MinerNotificationPreferences: Codable, Sendable, Equatable {
    public var campaignClaimed = true
    public var accountLinking = true
    public var campaignDetected = true

    public init() {}

    public func allows(_ event: MinerNotificationEvent) -> Bool {
        switch event {
        case .campaignClaimed: return campaignClaimed
        case .accountLinking: return accountLinking
        case .campaignDetected: return campaignDetected
        case .signInRequired: return true
        }
    }

    enum CodingKeys: String, CodingKey {
        case campaignClaimed, accountLinking, campaignDetected
    }

    /// Missing keys keep their defaults and unknown keys are ignored, so
    /// preferences saved by another build still decode.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = MinerNotificationPreferences()
        campaignClaimed = try c.decodeIfPresent(Bool.self, forKey: .campaignClaimed) ?? d.campaignClaimed
        accountLinking = try c.decodeIfPresent(Bool.self, forKey: .accountLinking) ?? d.accountLinking
        campaignDetected = try c.decodeIfPresent(Bool.self, forKey: .campaignDetected) ?? d.campaignDetected
    }
}

// MARK: - Web contract

/// `GET`/`PUT /me/miners/:accountId/notifications` response.
public struct WebNotificationSettings: Codable, Sendable, Equatable {
    public struct Events: Codable, Sendable, Equatable {
        public let campaignClaimed: Bool
        public let accountLinking: Bool
        public let campaignDetected: Bool
        /// Always true: sign-in problems stop mining.
        public let signInRequired: Bool
    }

    public let events: Events
    /// The miner has a Discord owner and SwiftBot is enabled, so DMs can be
    /// delivered at all.
    public let discordAvailable: Bool

    public init(preferences: MinerNotificationPreferences, discordAvailable: Bool) {
        events = Events(
            campaignClaimed: preferences.campaignClaimed,
            accountLinking: preferences.accountLinking,
            campaignDetected: preferences.campaignDetected,
            signInRequired: true
        )
        self.discordAvailable = discordAvailable
    }
}

/// `PUT` body. Every field is optional; omitted fields keep their value.
public struct WebNotificationSettingsUpdate: Decodable, Sendable, Equatable {
    public struct Events: Decodable, Sendable, Equatable {
        public var campaignClaimed: Bool?
        public var accountLinking: Bool?
        public var campaignDetected: Bool?
    }

    public var events: Events?
}

// MARK: - Account-link warnings

/// A prioritised game with a live campaign whose game account isn't linked on
/// Twitch, as the dashboard banner shows it.
public struct WebLinkWarning: Codable, Sendable, Equatable {
    /// Stable game identifier: Twitch's game id, or the lowercased name when
    /// the campaign carries none.
    public let gameKey: String
    public let gameName: String
    /// The campaigns behind the warning. A "dismiss for this campaign" choice
    /// covers exactly these.
    public let campaignIds: [String]
    /// Every reward is claimed; the missing link only stops delivery.
    public let awaitingDelivery: Bool

    public init(gameKey: String, gameName: String, campaignIds: [String], awaitingDelivery: Bool) {
        self.gameKey = gameKey
        self.gameName = gameName
        self.campaignIds = campaignIds
        self.awaitingDelivery = awaitingDelivery
    }
}

/// One miner's choice to stop seeing a game's link warning on the dashboard.
/// Display-only: it never touches priorities, exclusions or mining.
public struct LinkWarningSuppression: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable {
        /// Hidden until `until`.
        case remindLater
        /// Hidden while the warning covers only `campaignIds`; a new campaign
        /// for the game brings it back.
        case campaign
        /// Hidden until restored.
        case game
    }

    public let gameKey: String
    public let gameName: String
    public let kind: Kind
    public let until: Date?
    public let campaignIds: [String]
    public let createdAt: Date

    public init(gameKey: String, gameName: String, kind: Kind, until: Date? = nil, campaignIds: [String] = [], createdAt: Date) {
        self.gameKey = gameKey
        self.gameName = gameName
        self.kind = kind
        self.until = until
        self.campaignIds = campaignIds
        self.createdAt = createdAt
    }

    /// Whether this suppression hides `warning` at `now`.
    public func hides(_ warning: WebLinkWarning, now: Date) -> Bool {
        guard warning.gameKey == gameKey else { return false }
        switch kind {
        case .game:
            return true
        case .remindLater:
            return (until ?? .distantPast) > now
        case .campaign:
            return Set(warning.campaignIds).isSubset(of: Set(campaignIds))
        }
    }

    /// Whether the suppression can still hide anything. A reminder past its
    /// time, or a campaign dismissal whose game now has a newer campaign, is
    /// spent and dropped.
    public func isLive(currentWarnings: [WebLinkWarning], now: Date) -> Bool {
        switch kind {
        case .game:
            return true
        case .remindLater:
            return (until ?? .distantPast) > now
        case .campaign:
            guard let warning = currentWarnings.first(where: { $0.gameKey == gameKey }) else { return true }
            return hides(warning, now: now)
        }
    }

    public static let remindLaterInterval: TimeInterval = 24 * 60 * 60
}

/// `GET /me/miners/:accountId/link-warnings` and the response to every change.
public struct WebLinkWarnings: Codable, Sendable, Equatable {
    /// Warnings to show now.
    public let warnings: [WebLinkWarning]
    /// Live suppressions, for the Notification settings list.
    public let suppressed: [LinkWarningSuppression]

    public init(warnings: [WebLinkWarning], suppressed: [LinkWarningSuppression]) {
        self.warnings = warnings
        self.suppressed = suppressed
    }

    /// Splits `current` warnings by the live suppressions in `stored`.
    public static func resolve(current: [WebLinkWarning], stored: [LinkWarningSuppression], now: Date) -> WebLinkWarnings {
        let live = stored.filter { $0.isLive(currentWarnings: current, now: now) }
        let visible = current.filter { warning in !live.contains { $0.hides(warning, now: now) } }
        return WebLinkWarnings(
            warnings: visible.sorted { $0.gameName.localizedCaseInsensitiveCompare($1.gameName) == .orderedAscending },
            suppressed: live.sorted { $0.gameName.localizedCaseInsensitiveCompare($1.gameName) == .orderedAscending }
        )
    }
}

/// `POST .../link-warnings/suppress` body. Which campaigns a campaign dismissal
/// covers is read from the live warning on the server, not from the client.
public struct WebLinkWarningSuppressRequest: Decodable, Sendable, Equatable {
    public let gameKey: String
    public let kind: LinkWarningSuppression.Kind
}

/// `POST .../link-warnings/restore` body. Omit `gameKey` to restore every game.
public struct WebLinkWarningRestoreRequest: Decodable, Sendable, Equatable {
    public let gameKey: String?
}

public enum WebNotificationError: Error, Equatable, Sendable {
    case unavailable
    case minerNotFound
    case warningNotFound

    public var response: HTTPResponse {
        switch self {
        case .unavailable:
            return .error(code: "notifications_unavailable", message: "Notification settings aren't available on this SwiftMiner.", statusCode: 503)
        case .minerNotFound:
            return .error(code: "miner_not_found", message: "This miner is no longer connected.", statusCode: 404)
        case .warningNotFound:
            return .error(code: "warning_not_found", message: "That warning is no longer showing.", statusCode: 404)
        }
    }
}

/// Implemented by the host app, which owns the preferences and the live
/// campaign state the link warnings come from.
/// Callers must already have verified the viewer may manage `accountId`.
public protocol WebNotificationProvider: Sendable {
    func notificationSettings(accountId: String) async throws(WebNotificationError) -> WebNotificationSettings
    func updateNotificationSettings(accountId: String, _ update: WebNotificationSettingsUpdate) async throws(WebNotificationError) -> WebNotificationSettings
    func linkWarnings(accountId: String) async throws(WebNotificationError) -> WebLinkWarnings
    func suppressLinkWarning(accountId: String, _ request: WebLinkWarningSuppressRequest) async throws(WebNotificationError) -> WebLinkWarnings
    func restoreLinkWarnings(accountId: String, gameKey: String?) async throws(WebNotificationError) -> WebLinkWarnings
}

import Foundation

// MARK: - Web dashboard invitations
//
// The operator can create the same single-use, 30-minute Twitch setup link the
// native "Add Account" sheet creates, and optionally have SwiftBot DM it to a
// Discord server member. The device flow and account registration stay in the
// host app; this file is only the contract the dashboard routes speak.

/// Whether the signed-in viewer can create invitations, surfaced on `/me/session`.
public struct WebInvitationAvailability: Codable, Sendable, Equatable {
    public let available: Bool
    /// True only while SwiftBot is enabled and connected.
    public let discordDelivery: Bool
    public let reason: String?

    public init(available: Bool, discordDelivery: Bool, reason: String? = nil) {
        self.available = available
        self.discordDelivery = discordDelivery
        self.reason = reason
    }

    public static let notOperator = WebInvitationAvailability(
        available: false,
        discordDelivery: false,
        reason: "Only the operator can invite people."
    )
}

public struct WebInvitationRecipient: Codable, Sendable, Equatable {
    public let discordId: String
    public let displayName: String

    public init(discordId: String, displayName: String) {
        self.discordId = discordId
        self.displayName = displayName
    }
}

public struct WebInvitationConnectedAccount: Codable, Sendable, Equatable {
    public let accountId: String
    public let username: String
    /// Their Twitch picture once SwiftMiner has resolved it; nil until then.
    public let profileImageURL: String?

    public init(accountId: String, username: String, profileImageURL: String? = nil) {
        self.accountId = accountId
        self.username = username
        self.profileImageURL = profileImageURL
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(accountId, forKey: .accountId)
        try c.encode(username, forKey: .username)
        try c.encode(profileImageURL, forKey: .profileImageURL)
    }

    enum CodingKeys: String, CodingKey {
        case accountId, username, profileImageURL
    }
}

public struct WebInvitation: Codable, Sendable, Equatable {
    public enum Status: String, Codable, Sendable {
        case pending, connected, expired, cancelled, failed
    }

    public enum Delivery: String, Codable, Sendable {
        case link, discord
    }

    public let id: String
    /// The swiftminer.app setup link. The Twitch code lives only in its fragment.
    public let invitationURL: String
    public let expiresAt: Date
    public let status: Status
    public let delivery: Delivery
    public let recipient: WebInvitationRecipient?
    public let connectedAccount: WebInvitationConnectedAccount?

    public init(
        id: String,
        invitationURL: String,
        expiresAt: Date,
        status: Status,
        delivery: Delivery,
        recipient: WebInvitationRecipient? = nil,
        connectedAccount: WebInvitationConnectedAccount? = nil
    ) {
        self.id = id
        self.invitationURL = invitationURL
        self.expiresAt = expiresAt
        self.status = status
        self.delivery = delivery
        self.recipient = recipient
        self.connectedAccount = connectedAccount
    }

    // Explicit nulls keep the documented shape stable for the dashboard.
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(invitationURL, forKey: .invitationURL)
        try c.encode(expiresAt, forKey: .expiresAt)
        try c.encode(status, forKey: .status)
        try c.encode(delivery, forKey: .delivery)
        try c.encode(recipient, forKey: .recipient)
        try c.encode(connectedAccount, forKey: .connectedAccount)
    }

    enum CodingKeys: String, CodingKey {
        case id, invitationURL, expiresAt, status, delivery, recipient, connectedAccount
    }
}

public struct WebInvitationMember: Codable, Sendable, Equatable {
    public let discordId: String
    public let displayName: String
    public let username: String?
    public let avatarURL: String?

    public init(discordId: String, displayName: String, username: String? = nil, avatarURL: String? = nil) {
        self.discordId = discordId
        self.displayName = displayName
        self.username = username
        self.avatarURL = avatarURL
    }
}

public enum WebInvitationError: Error, Equatable, Sendable {
    case unavailable(String)
    case notFound
    case tooManyPending
    case alreadySent
    case expired
    case notPending
    case invalidRecipient
    case swiftBotUnavailable
    case deliveryFailed
    case startFailed

    var response: HTTPResponse {
        switch self {
        case .unavailable(let reason):
            return .error(code: "invitations_unavailable", message: reason, statusCode: 503)
        case .notFound:
            return .error(code: "invitation_not_found", message: "Invitation not found.", statusCode: 404)
        case .tooManyPending:
            return .error(code: "too_many_invitations", message: "Cancel or wait for an open invitation before creating another.", statusCode: 429)
        case .alreadySent:
            return .error(code: "already_sent", message: "This invitation was already sent. Create a new one for someone else.", statusCode: 409)
        case .expired:
            return .error(code: "expired", message: "This invitation has expired.", statusCode: 410)
        case .notPending:
            return .error(code: "not_pending", message: "This invitation is no longer open.", statusCode: 409)
        case .invalidRecipient:
            return .error(code: "invalid_recipient", message: "Choose a server member who can be invited.", statusCode: 400)
        case .swiftBotUnavailable:
            return .error(code: "swiftbot_unavailable", message: "SwiftBot isn't connected, so invitations can't be sent through Discord.", statusCode: 503)
        case .deliveryFailed:
            return .error(code: "delivery_failed", message: "SwiftBot could not deliver the invitation.", statusCode: 502)
        case .startFailed:
            return .error(code: "twitch_unavailable", message: "Twitch could not create an invitation right now. Try again shortly.", statusCode: 502)
        }
    }
}

/// Implemented by the host app, which owns the Twitch device flow, SwiftBot and
/// the miner fleet. Callers must already have verified the viewer is the operator.
public protocol WebInvitationProvider: Sendable {
    func availability() async -> WebInvitationAvailability
    func createInvitation() async throws(WebInvitationError) -> WebInvitation
    func invitation(id: String) async throws(WebInvitationError) -> WebInvitation
    func sendInvitation(id: String, toDiscordId discordId: String) async throws(WebInvitationError) -> WebInvitation
    func cancelInvitation(id: String) async throws(WebInvitationError)
    func invitableMembers() async throws(WebInvitationError) -> [WebInvitationMember]
}

import Foundation

// MARK: - Miner notifications
//
// Each miner's owner chooses which events they hear about and where: as a
// Discord DM through SwiftBot (as before), and optionally through ntfy. The
// preferences live in the host app; this file is the shared vocabulary, the
// ntfy client, and the contract the dashboard routes speak.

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
/// existed: every event on, delivered as a Discord DM.
public struct MinerNotificationPreferences: Codable, Sendable, Equatable {
    public var campaignClaimed = true
    public var accountLinking = true
    public var campaignDetected = true
    public var discordEnabled = true
    public var ntfyEnabled = false
    public var ntfyServer = NtfyClient.defaultServer
    public var ntfyTopic = ""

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
        case campaignClaimed, accountLinking, campaignDetected, discordEnabled, ntfyEnabled, ntfyServer, ntfyTopic
    }

    /// Missing keys keep their defaults, so preferences saved by an older
    /// build still decode when a field is added.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = MinerNotificationPreferences()
        campaignClaimed = try c.decodeIfPresent(Bool.self, forKey: .campaignClaimed) ?? d.campaignClaimed
        accountLinking = try c.decodeIfPresent(Bool.self, forKey: .accountLinking) ?? d.accountLinking
        campaignDetected = try c.decodeIfPresent(Bool.self, forKey: .campaignDetected) ?? d.campaignDetected
        discordEnabled = try c.decodeIfPresent(Bool.self, forKey: .discordEnabled) ?? d.discordEnabled
        ntfyEnabled = try c.decodeIfPresent(Bool.self, forKey: .ntfyEnabled) ?? d.ntfyEnabled
        ntfyServer = try c.decodeIfPresent(String.self, forKey: .ntfyServer) ?? d.ntfyServer
        ntfyTopic = try c.decodeIfPresent(String.self, forKey: .ntfyTopic) ?? d.ntfyTopic
    }
}

/// Where one event for one account should go.
public struct MinerNotificationRouting: Sendable, Equatable {
    public var discord: Bool
    public var ntfy: NtfyDestination?

    public init(discord: Bool, ntfy: NtfyDestination?) {
        self.discord = discord
        self.ntfy = ntfy
    }

    /// The behaviour without preferences: Discord only.
    public static let discordOnly = MinerNotificationRouting(discord: true, ntfy: nil)
    public static let none = MinerNotificationRouting(discord: false, ntfy: nil)
}

// MARK: - ntfy

public struct NtfyDestination: Sendable, Equatable {
    public let server: URL
    public let topic: String
    public let token: String?

    public init(server: URL, topic: String, token: String?) {
        self.server = server
        self.topic = topic
        self.token = token
    }
}

public struct NtfyMessage: Sendable, Equatable {
    public enum Priority: Int, Sendable {
        case low = 2, normal = 3, high = 4
    }

    public let title: String
    public let body: String
    public let priority: Priority
    public let tags: [String]
    public let click: String?

    public init(title: String, body: String, priority: Priority = .normal, tags: [String] = [], click: String? = nil) {
        self.title = title
        self.body = body
        self.priority = priority
        self.tags = tags
        self.click = click
    }
}

public enum NtfyError: Error, Equatable, Sendable {
    /// The server refused the token (401/403).
    case unauthorized
    case rejected(statusCode: Int)
    case unreachable
}

/// Publishes to an ntfy server with one HTTPS POST. Uses ntfy's JSON publishing
/// form so titles with non-ASCII game names survive, which header values would
/// not. No package is needed for this.
public struct NtfyClient: Sendable {
    public static let defaultServer = "https://ntfy.sh"

    public typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    private let transport: Transport

    public init(transport: Transport? = nil) {
        if let transport {
            self.transport = transport
        } else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 10
            configuration.timeoutIntervalForResource = 15
            let session = URLSession(configuration: configuration)
            self.transport = { request in try await session.data(for: request) }
        }
    }

    public func send(_ message: NtfyMessage, to destination: NtfyDestination) async throws(NtfyError) {
        let response: URLResponse
        do {
            (_, response) = try await transport(Self.request(for: message, to: destination))
        } catch {
            throw .unreachable
        }
        guard let http = response as? HTTPURLResponse else { throw .unreachable }
        switch http.statusCode {
        case 200..<300: return
        case 401, 403: throw .unauthorized
        default: throw .rejected(statusCode: http.statusCode)
        }
    }

    static func request(for message: NtfyMessage, to destination: NtfyDestination) -> URLRequest {
        var request = URLRequest(url: destination.server)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let token = destination.token, !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        var payload: [String: Any] = [
            "topic": destination.topic,
            "title": message.title,
            "message": message.body,
            "priority": message.priority.rawValue,
        ]
        if !message.tags.isEmpty { payload["tags"] = message.tags }
        if let click = message.click { payload["click"] = click }
        request.httpBody = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        return request
    }

    /// The server as a URL, or nil when it is not acceptable. HTTPS always;
    /// plain HTTP only for a self-hosted server on this machine or the local
    /// network, where a token would not cross the internet in the clear.
    public static func validatedServer(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased(), !host.isEmpty,
              components.query == nil, components.fragment == nil,
              components.user == nil, components.password == nil else { return nil }
        switch scheme {
        case "https":
            break
        case "http":
            guard isLocalHost(host) else { return nil }
        default:
            return nil
        }
        components.scheme = scheme
        if components.path.hasSuffix("/") { components.path.removeLast() }
        return components.url
    }

    /// ntfy topics are 1–64 letters, digits, `-` or `_`.
    public static func isValidTopic(_ topic: String) -> Bool {
        guard (1...64).contains(topic.count) else { return false }
        return topic.unicodeScalars.allSatisfy { scalar in
            scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || scalar == "-" || scalar == "_")
        }
    }

    private static func isLocalHost(_ host: String) -> Bool {
        if host == "localhost" || host.hasSuffix(".local") || host == "::1" || host == "[::1]" { return true }
        let octets = host.split(separator: ".").compactMap { Int($0) }
        guard octets.count == 4, octets.allSatisfy({ (0...255).contains($0) }) else { return false }
        switch (octets[0], octets[1]) {
        case (10, _), (127, _), (192, 168): return true
        case (172, let b) where (16...31).contains(b): return true
        default: return false
        }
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

    public struct Discord: Codable, Sendable, Equatable {
        /// The miner has a Discord owner and SwiftBot is enabled.
        public let available: Bool
        public let enabled: Bool
    }

    public struct Ntfy: Codable, Sendable, Equatable {
        public let enabled: Bool
        public let server: String
        public let topic: String
        /// Whether an access token is stored. The token itself is never returned.
        public let hasToken: Bool
    }

    public let events: Events
    public let discord: Discord
    public let ntfy: Ntfy

    public init(preferences: MinerNotificationPreferences, discordAvailable: Bool, hasToken: Bool) {
        events = Events(
            campaignClaimed: preferences.campaignClaimed,
            accountLinking: preferences.accountLinking,
            campaignDetected: preferences.campaignDetected,
            signInRequired: true
        )
        discord = Discord(available: discordAvailable, enabled: preferences.discordEnabled)
        ntfy = Ntfy(
            enabled: preferences.ntfyEnabled,
            server: preferences.ntfyServer,
            topic: preferences.ntfyTopic,
            hasToken: hasToken
        )
    }
}

/// `PUT` body. Every field is optional; omitted fields keep their value.
/// `ntfy.token`: omitted keeps the stored token, `""` clears it.
public struct WebNotificationSettingsUpdate: Decodable, Sendable, Equatable {
    public struct Events: Decodable, Sendable, Equatable {
        public var campaignClaimed: Bool?
        public var accountLinking: Bool?
        public var campaignDetected: Bool?
    }

    public struct Discord: Decodable, Sendable, Equatable {
        public var enabled: Bool?
    }

    public struct Ntfy: Decodable, Sendable, Equatable {
        public var enabled: Bool?
        public var server: String?
        public var topic: String?
        public var token: String?
    }

    public var events: Events?
    public var discord: Discord?
    public var ntfy: Ntfy?
}

public enum WebNotificationError: Error, Equatable, Sendable {
    case unavailable
    case minerNotFound
    case invalidServer
    case invalidTopic
    case ntfyNotConfigured
    case testRateLimited
    case delivery(NtfyError)

    public var response: HTTPResponse {
        switch self {
        case .unavailable:
            return .error(code: "notifications_unavailable", message: "Notification settings aren't available on this SwiftMiner.", statusCode: 503)
        case .minerNotFound:
            return .error(code: "miner_not_found", message: "This miner is no longer connected.", statusCode: 404)
        case .invalidServer:
            return .error(code: "invalid_ntfy_server", message: "Use an https:// ntfy server, or http:// only for one on your local network.", statusCode: 400)
        case .invalidTopic:
            return .error(code: "invalid_ntfy_topic", message: "Topics are 1–64 letters, numbers, hyphens or underscores.", statusCode: 400)
        case .ntfyNotConfigured:
            return .error(code: "ntfy_not_configured", message: "Turn on ntfy and save a topic before sending a test.", statusCode: 409)
        case .testRateLimited:
            return .error(code: "test_rate_limited", message: "Wait a few seconds before sending another test.", statusCode: 429)
        case .delivery(.unauthorized):
            return .error(code: "ntfy_unauthorized", message: "The ntfy server rejected the access token.", statusCode: 502)
        case .delivery(.rejected(let status)):
            return .error(code: "ntfy_delivery_failed", message: "The ntfy server refused the message (HTTP \(status)).", statusCode: 502)
        case .delivery(.unreachable):
            return .error(code: "ntfy_unreachable", message: "The ntfy server couldn't be reached.", statusCode: 502)
        }
    }
}

/// Implemented by the host app, which owns the preferences and the Keychain.
/// Callers must already have verified the viewer may manage `accountId`.
public protocol WebNotificationProvider: Sendable {
    func notificationSettings(accountId: String) async throws(WebNotificationError) -> WebNotificationSettings
    func updateNotificationSettings(accountId: String, _ update: WebNotificationSettingsUpdate) async throws(WebNotificationError) -> WebNotificationSettings
    func sendTestNotification(accountId: String) async throws(WebNotificationError)
}

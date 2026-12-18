import Foundation
import SQLite3
import SwiftMinerCore

// MARK: - Activation Session Model

struct ActivationSession: Sendable {
    let sessionId: String
    let discordUserId: String
    let userCode: String
    let deviceCode: String
    let verificationUri: String
    let expiresAt: Date
    let intervalSeconds: Int
    var status: ActivationStatus
    var linkedAccountId: String?
    var twitchUsername: String?
    var failureReason: String?

    enum ActivationStatus: String, Sendable {
        case pending
        case authorized
        case expired
        case failed
    }

    func toResponse() -> SwiftMinerActivationSessionResponse {
        SwiftMinerActivationSessionResponse(
            sessionId: sessionId,
            userCode: userCode,
            verificationUri: verificationUri,
            expiresAt: expiresAt,
            intervalSeconds: intervalSeconds
        )
    }

    func toStatusResponse() -> SwiftMinerActivationStatusResponse {
        SwiftMinerActivationStatusResponse(
            sessionId: sessionId,
            status: status.rawValue,
            linkedAccountId: linkedAccountId,
            twitchUsername: twitchUsername,
            failureReason: failureReason
        )
    }
}

// MARK: - Response Models

struct SwiftMinerActivationSessionResponse: Codable, Sendable {
    let sessionId: String
    let userCode: String
    let verificationUri: String
    let expiresAt: Date
    let intervalSeconds: Int
}

struct SwiftMinerActivationStatusResponse: Codable, Sendable {
    let sessionId: String
    let status: String
    let linkedAccountId: String?
    let twitchUsername: String?
    let failureReason: String?
}

private struct RegisterUserRequest: Codable, Sendable {
    let discordUserId: String
}

private struct UpdateDMStateRequest: Codable, Sendable {
    let hasReceivedWelcomeMessage: Bool?
    let hasCompletedInitialDMFlow: Bool?

    enum CodingKeys: String, CodingKey {
        case hasReceivedWelcomeMessage = "has_received_welcome_message"
        case hasCompletedInitialDMFlow = "has_completed_initial_dm_flow"
    }
}

private struct PauseLinkWarningRequest: Codable, Sendable {
    let days: Int
}

private struct PauseLinkWarningResponse: Codable, Sendable {
    let paused: Bool
    let game: String
    let expiresAt: Date
}

private struct UpdatePriorityRequest: Codable, Sendable {
    let gameId: String?
    let gameName: String
    let placement: String?

    enum CodingKeys: String, CodingKey {
        case gameId = "game_id"
        case gameName = "game_name"
        case placement
    }
}

private struct SetPrioritiesRequest: Codable, Sendable {
    let games: [String]
    let includeGlobalPriorities: Bool?
    let prioritySource: String?

    enum CodingKeys: String, CodingKey {
        case games
        case includeGlobalPriorities = "include_global_priorities"
        case prioritySource = "priority_source"
    }
}

private struct SetExclusionsRequest: Codable, Sendable {
    let games: [String]
}

public struct PrioritiesResponse: Codable, Sendable {
    public let accountId: String
    public let priorityGames: [String]
    public let includeGlobalPriorities: Bool

    public init(accountId: String, priorityGames: [String], includeGlobalPriorities: Bool = true) {
        self.accountId = accountId
        self.priorityGames = priorityGames
        self.includeGlobalPriorities = includeGlobalPriorities
    }

    enum CodingKeys: String, CodingKey {
        case accountId = "account_id"
        case priorityGames = "priority_games"
        case includeGlobalPriorities = "include_global_priorities"
    }
}

public struct PriorityUpdateResponse: Codable, Sendable {
    public let prioritised: Bool
    public let accountId: String
    public let gameName: String
    public let priorityGames: [String]

    public init(prioritised: Bool, accountId: String, gameName: String, priorityGames: [String]) {
        self.prioritised = prioritised
        self.accountId = accountId
        self.gameName = gameName
        self.priorityGames = priorityGames
    }

    enum CodingKeys: String, CodingKey {
        case prioritised
        case accountId = "account_id"
        case gameName = "game_name"
        case priorityGames = "priority_games"
    }
}

/// One cached timed reward. Claim flags always belong to the requested Twitch account.
public struct WebCampaignReward: Codable, Sendable {
    /// Stable Twitch timed-drop ID (also available when benefit metadata is missing).
    public let id: String
    public let name: String
    public let imageURL: String?
    public let isClaimed: Bool
    public let isClaimable: Bool
    /// Only a paid subscription to a participating channel unlocks it; watching can't.
    public let requiresSubscription: Bool

    public init(id: String, name: String, imageURL: String?, isClaimed: Bool, isClaimable: Bool, requiresSubscription: Bool = false) {
        self.id = id
        self.name = name
        self.imageURL = imageURL
        self.isClaimed = isClaimed
        self.isClaimable = !isClaimed && isClaimable
        self.requiresSubscription = requiresSubscription
    }

    enum CodingKeys: String, CodingKey {
        case id, name, imageURL, isClaimed, isClaimable, requiresSubscription
    }

    /// Records saved before the subscription flag existed decode as not gated.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try c.decode(String.self, forKey: .id),
            name: try c.decode(String.self, forKey: .name),
            imageURL: try c.decodeIfPresent(String.self, forKey: .imageURL),
            isClaimed: try c.decode(Bool.self, forKey: .isClaimed),
            isClaimable: try c.decode(Bool.self, forKey: .isClaimable),
            requiresSubscription: try c.decodeIfPresent(Bool.self, forKey: .requiresSubscription) ?? false
        )
    }

    public static func artworkURL(_ url: URL?) -> String? {
        guard let url, url.scheme?.lowercased() == "https", url.host != nil else { return nil }
        return url.absoluteString
    }
}

public struct WebCampaignSummary: Codable, Sendable {
    public let campaignId: String
    public let campaignName: String
    public let game: String
    public let status: String
    public let startsAt: Date
    public let endsAt: Date
    public let dropCount: Int
    public let claimedDrops: Int
    public let subscriptionRequiredDropCount: Int
    public let requiresSubscription: Bool
    /// Drop IDs the miner can still progress by watching, excluding pending claims.
    public let earnableDropIDs: [String]?
    public let boxArtURL: String?
    /// Nil for legacy campaign records without individual reward detail.
    public let rewards: [WebCampaignReward]?

    public init(
        campaignId: String,
        campaignName: String,
        game: String,
        status: String,
        startsAt: Date,
        endsAt: Date,
        dropCount: Int,
        claimedDrops: Int,
        subscriptionRequiredDropCount: Int = 0,
        requiresSubscription: Bool = false,
        earnableDropIDs: [String]? = nil,
        boxArtURL: String?,
        rewards: [WebCampaignReward]? = nil
    ) {
        self.campaignId = campaignId
        self.campaignName = campaignName
        self.game = game
        self.status = status
        self.startsAt = startsAt
        self.endsAt = endsAt
        self.dropCount = dropCount
        self.claimedDrops = claimedDrops
        self.subscriptionRequiredDropCount = subscriptionRequiredDropCount
        self.requiresSubscription = requiresSubscription
        self.earnableDropIDs = earnableDropIDs
        self.boxArtURL = boxArtURL
        self.rewards = rewards
    }
}

// MARK: - API Routes

public actor DiscordAPIRoutes {
    private let manager: SQLiteManager
    private let projectionBuilder: DiscordProjectionBuilder
    private let adminLinkingService: any AdminLinkingService
    private let apiKey: String
    private let authService: TwitchAuthService?
    private let saveSignIn: (@Sendable (Account) async throws -> Account)?
    /// Notified after a successful Twitch auth so the host app can register the new
    /// account with MinerManager and refresh the UI.
    public var onAccountActivated: (@Sendable (Account, String) async -> Void)?
    public var onMinerControl: (@Sendable (String, MinerControlAction) async -> MinerControlResponse)?
    /// Suppress the account-link ("needs linking") warning/DM for a game.
    /// Returns true when at least one of the user's miners was updated.
    /// Args: (discordUserId, gameName).
    public var onIgnoreLinkWarning: (@Sendable (String, String) async -> Bool)?
    /// Temporarily suppress the account-link warning/DM for a game.
    /// Args: (discordUserId, gameName, expiry).
    public var onPauseLinkWarning: (@Sendable (String, String, Date) async -> Bool)?
    /// Sets whether a Discord-owned miner follows the shared priority list. The games
    /// argument is legacy and ignored by the app.
    /// Args: (discordUserId, accountId, games, include globals, source). Returns the resulting effective list.
    public var onSetPriorities: (@Sendable (String, String, [String], Bool?, String?) async -> [String]?)?
    /// Sets whether a miner, identified by Twitch account id alone (no Discord owner
    /// needed), follows the shared priority list. Used by Twitch-authenticated web
    /// sessions. Args: (accountId, games, include globals, source). Returns the resulting effective list.
    public var onSetPrioritiesByAccount: (@Sendable (String, [String], Bool?, String?) async -> [String]?)?
    /// Replaces one miner's game exclusions. Used by the self-service WebUI.
    public var onSetExcludedGamesByAccount: (@Sendable (String, [String]) async -> [String]?)?
    /// Controls a miner, identified by Twitch account id alone (no Discord owner needed).
    /// Used by Twitch-authenticated or operator web sessions. Args: (accountId, action).
    public var onMinerControlByAccount: (@Sendable (String, MinerControlAction) async -> MinerControlResponse)?
    /// Removes a miner by its Twitch account id. The host is responsible for
    /// stopping the miner, revoking its Twitch token, and deleting local data.
    public var onRemoveMinerByAccount: (@Sendable (String) async -> Bool)?

    // In-memory activation session store (ephemeral; DB retains audit rows)
    private var activationSessions: [String: ActivationSession] = [:]
    private var activationPollTasks: [String: Task<Void, Never>] = [:]

    public init(
        manager: SQLiteManager,
        projectionBuilder: DiscordProjectionBuilder,
        apiKey: String,
        adminLinkingService: (any AdminLinkingService)? = nil,
        authService: TwitchAuthService? = nil,
        saveSignIn: (@Sendable (Account) async throws -> Account)? = nil
    ) {
        self.manager = manager
        self.projectionBuilder = projectionBuilder
        self.adminLinkingService = adminLinkingService ?? SQLiteAdminLinkingService(manager: manager)
        self.apiKey = apiKey
        self.authService = authService
        self.saveSignIn = saveSignIn
    }

    public func setOnAccountActivated(_ handler: @escaping @Sendable (Account, String) async -> Void) {
        self.onAccountActivated = handler
    }

    public func setOnMinerControl(_ handler: @escaping @Sendable (String, MinerControlAction) async -> MinerControlResponse) {
        self.onMinerControl = handler
    }

    public func setOnIgnoreLinkWarning(_ handler: @escaping @Sendable (String, String) async -> Bool) {
        self.onIgnoreLinkWarning = handler
    }

    public func setOnPauseLinkWarning(_ handler: @escaping @Sendable (String, String, Date) async -> Bool) {
        self.onPauseLinkWarning = handler
    }

    public func setOnSetPriorities(_ handler: @escaping @Sendable (String, String, [String], Bool?, String?) async -> [String]?) {
        self.onSetPriorities = handler
    }

    public func setOnSetPrioritiesByAccount(_ handler: @escaping @Sendable (String, [String], Bool?, String?) async -> [String]?) {
        self.onSetPrioritiesByAccount = handler
    }

    public func setOnSetExcludedGamesByAccount(_ handler: @escaping @Sendable (String, [String]) async -> [String]?) {
        self.onSetExcludedGamesByAccount = handler
    }

    public func setOnMinerControlByAccount(_ handler: @escaping @Sendable (String, MinerControlAction) async -> MinerControlResponse) {
        self.onMinerControlByAccount = handler
    }

    public func setOnRemoveMinerByAccount(_ handler: @escaping @Sendable (String) async -> Bool) {
        self.onRemoveMinerByAccount = handler
    }

    /// Inputs for Ruru's enhanced-monitoring status document (`/.well-known/ruru`).
    public var onRuruStatus: (@Sendable () async -> RuruMonitoringStatus.Inputs)?
    private let startedAt = ContinuousClock.now

    public func setOnRuruStatus(_ handler: @escaping @Sendable () async -> RuruMonitoringStatus.Inputs) {
        self.onRuruStatus = handler
    }

    /// The miner arrangement the user chose in the app (account ids, first
    /// first). The operator overview lists miners in this order.
    private var onMinerOrder: (@Sendable () async -> [String])?

    public func setOnMinerOrder(_ handler: @escaping @Sendable () async -> [String]) {
        self.onMinerOrder = handler
    }

    /// Account ids in the saved order, with ids the order does not mention kept
    /// in their original relative position at the end — the same rule the app
    /// uses, so the WebUI and the app list miners identically.
    static func orderedAccountIds(_ ids: [String], order: [String]) -> [String] {
        guard !order.isEmpty, ids.count > 1 else { return ids }
        var rank: [String: Int] = [:]
        for (index, id) in order.enumerated() where rank[id] == nil {
            rank[id] = index
        }
        return ids.enumerated()
            .sorted { lhs, rhs in
                let l = rank[lhs.element] ?? Int.max
                let r = rank[rhs.element] ?? Int.max
                return l == r ? lhs.offset < rhs.offset : l < r
            }
            .map(\.element)
    }

    /// Unauthenticated, like `/health`: counts and states only. It answers 404
    /// unless the user's exposure setting allows this request, and always in the
    /// standalone service, which has no miner data to report.
    public func ruruStatus(_ request: HTTPRequest) async -> HTTPResponse {
        guard let inputs = await onRuruStatus?(),
              inputs.exposure.allows(headers: request.headers, remoteAddress: request.remoteAddress) else { return .notFound }
        let uptime = startedAt.duration(to: .now).components.seconds
        return HTTPResponse.json(RuruMonitoringStatus(inputs, uptimeSeconds: Int(uptime)))
    }

    /// Known campaign game names, for the web dashboard's add-game autocomplete.
    public var onKnownGames: (@Sendable () async -> [String])?
    /// Active/upcoming campaign summaries for the web dashboard browser.
    public var onCampaignSummaries: (@Sendable (String) async -> [WebCampaignSummary])?

    public private(set) var webAccess: WebAccessRequests?

    public func setWebAccessRequests(_ requests: WebAccessRequests) {
        webAccess = requests
    }

    /// Per-miner notification preferences for the web dashboard; nil when the
    /// host app has not wired them (the standalone service).
    public private(set) var notificationProvider: (any WebNotificationProvider)?

    public func setNotificationProvider(_ provider: any WebNotificationProvider) {
        self.notificationProvider = provider
    }

    public func setOnKnownGames(_ handler: @escaping @Sendable () async -> [String]) {
        self.onKnownGames = handler
    }

    public func setOnCampaignSummaries(_ handler: @escaping @Sendable (String) async -> [WebCampaignSummary]) {
        self.onCampaignSummaries = handler
    }

    /// Searches Twitch's game directory, so SwiftBot can check a game name is
    /// real before following its Drops. Returns nil when no signed-in Twitch
    /// account can run the search.
    public var onSearchGames: (@Sendable (String) async -> [Game]?)?

    public func setOnSearchGames(_ handler: @escaping @Sendable (String) async -> [Game]?) {
        self.onSearchGames = handler
    }

    /// Game names with active campaigns — feeds the dashboard's autocomplete.
    public func webKnownGames() async -> HTTPResponse {
        struct Games: Encodable { let games: [String] }
        let games = await onKnownGames?() ?? []
        return HTTPResponse.json(Games(games: games))
    }

    /// Compact read-only campaign feed for the web dashboard.
    public func webCampaigns(accountId: String) async -> HTTPResponse {
        struct Campaigns: Encodable { let campaigns: [WebCampaignSummary] }
        let campaigns = await onCampaignSummaries?(accountId) ?? []
        return HTTPResponse.json(Campaigns(campaigns: campaigns))
    }

    public func configure(_ router: HTTPRouter) async {
        let routes = self

        // Health check (no auth)
        await router.register(HTTPRoute(method: "GET", pattern: "/health") { _, _ in
            HTTPResponse.json(["status": "ok"])
        })

        // Ruru enhanced monitoring (no auth)
        await router.register(HTTPRoute(method: "GET", pattern: RuruMonitoringStatus.path) { request, _ in
            await routes.ruruStatus(request)
        })

        // Projection endpoint
        await router.register(HTTPRoute(method: "GET", pattern: "/v1/discord/users/:discordUserId") { request, params in
            await routes.handleGetProjection(request: request, params: params)
        })

        // List registered users
        await router.register(HTTPRoute(method: "GET", pattern: "/v1/users") { request, params in
            await routes.handleGetUsers(request: request, params: params)
        })

        // Registration endpoint
        await router.register(HTTPRoute(method: "POST", pattern: "/v1/users") { request, params in
            await routes.handleRegisterUser(request: request, params: params)
        })

        await router.register(HTTPRoute(method: "PATCH", pattern: "/v1/users/:discordUserId/dm-state") { request, params in
            await routes.handleUpdateDMState(request: request, params: params)
        })

        // Activation endpoints
        await router.register(HTTPRoute(method: "POST", pattern: "/v1/users/:discordUserId/activation") { request, params in
            await routes.handleStartActivation(request: request, params: params)
        })

        await router.register(HTTPRoute(method: "GET", pattern: "/v1/users/:discordUserId/activation/:sessionId") { request, params in
            await routes.handleGetActivationStatus(request: request, params: params)
        })

        await router.register(HTTPRoute(method: "DELETE", pattern: "/v1/users/:discordUserId/activation/:sessionId") { request, params in
            await routes.handleCancelActivation(request: request, params: params)
        })

        // Campaign action endpoint
        await router.register(HTTPRoute(method: "POST", pattern: "/v1/users/:discordUserId/campaigns/:campaignId/:action") { request, params in
            await routes.handleCampaignAction(request: request, params: params)
        })

        // Dismiss the "needs linking" warning/DM for a specific game.
        await router.register(HTTPRoute(method: "POST", pattern: "/v1/users/:discordUserId/link-warnings/:game/ignore") { request, params in
            await routes.handleIgnoreLinkWarning(request: request, params: params)
        })

        await router.register(HTTPRoute(method: "POST", pattern: "/v1/users/:discordUserId/link-warnings/:game/pause") { request, params in
            await routes.handlePauseLinkWarning(request: request, params: params)
        })

        await router.register(HTTPRoute(method: "POST", pattern: "/v1/users/:discordUserId/miner/:action") { request, params in
            await routes.handleMinerControl(request: request, params: params)
        })

        await router.register(HTTPRoute(method: "POST", pattern: "/v1/users/:discordUserId/miners/:accountId/priorities") { request, params in
            await routes.handleUpdatePriorities(request: request, params: params)
        })

        await router.register(HTTPRoute(method: "PUT", pattern: "/v1/users/:discordUserId/miners/:accountId/priorities") { request, params in
            await routes.handleSetPriorities(request: request, params: params)
        })

        await router.register(HTTPRoute(method: "GET", pattern: "/v1/games/search") { request, _ in
            await routes.handleSearchGames(request: request)
        })
    }

    // MARK: - Handlers

    private func handleSearchGames(request: HTTPRequest) async -> HTTPResponse {
        struct Result: Encodable {
            let id: String
            let name: String
            let boxArtURL: String?
        }
        struct Results: Encodable { let games: [Result] }

        let query = (request.queryParams["q"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard query.count >= 2, query.count <= 100 else {
            return .error(code: "invalid_query", message: "Search for 2 to 100 characters.", statusCode: 400)
        }
        guard let games = await onSearchGames?(query) else {
            return .error(
                code: "search_unavailable",
                message: "SwiftMiner needs a signed-in Twitch account to search games.",
                statusCode: 503
            )
        }
        return HTTPResponse.json(Results(games: games.map {
            Result(id: $0.id, name: $0.name, boxArtURL: $0.boxArtURL?.absoluteString)
        }))
    }

    private func handleGetUsers(request: HTTPRequest, params: [String: String]) async -> HTTPResponse {
        let users = await adminLinkingService.getAllUsers()
        let payload = users.map {
            UserListItem(
                discordId: $0.discordId,
                status: $0.status.rawValue,
                dmState: $0.dmState
            )
        }
        return HTTPResponse.json(["users": payload])
    }

    private func handleRegisterUser(request: HTTPRequest, params: [String: String]) async -> HTTPResponse {
        guard !request.body.isEmpty,
              let body = try? JSONDecoder().decode(RegisterUserRequest.self, from: request.body) else {
            return .error(code: "invalid_payload", message: "Body must include discordUserId.", statusCode: 400)
        }

        let result = await adminLinkingService.registerUser(
            discordId: body.discordUserId,
            operatorIdentity: .bot(apiKeyId: String(apiKey.prefix(8)))
        )

        switch result {
        case .registered(let discordId):
            return HTTPResponse.json(UserRegistrationResponse(
                discordUserId: discordId,
                status: "registered",
                dmState: DiscordDMState()
            ), statusCode: 201)
        case .alreadyRegistered(let discordId):
            let dmState = await fetchDMState(discordUserId: discordId)
            return HTTPResponse.json(UserRegistrationResponse(
                discordUserId: discordId,
                status: "already_registered",
                dmState: dmState
            ), statusCode: 200)
        case .invalidDiscordId:
            return .error(code: "invalid_discord_id", message: "Discord ID must be 17-19 numeric digits.", statusCode: 400)
        case .internalError(let message):
            return .error(code: "internal_error", message: message, statusCode: 500)
        }
    }

    private func handleUpdateDMState(request: HTTPRequest, params: [String: String]) async -> HTTPResponse {
        guard let discordUserId = params["discordUserId"],
              Self.isValidDiscordId(discordUserId) else {
            return .error(code: "invalid_discord_id", message: "Discord ID must be 17-19 numeric digits.", statusCode: 400)
        }

        guard !request.body.isEmpty,
              let body = try? JSONDecoder().decode(UpdateDMStateRequest.self, from: request.body) else {
            return .error(code: "invalid_payload", message: "Body must include DM state fields.", statusCode: 400)
        }

        guard await userExists(discordUserId: discordUserId) else {
            return .error(code: "user_not_found", message: "User not found.", statusCode: 404)
        }

        do {
            try await updateDMState(discordUserId: discordUserId, update: body)
            return HTTPResponse.json(DMStateResponse(
                discordUserId: discordUserId,
                dmState: await fetchDMState(discordUserId: discordUserId)
            ))
        } catch {
            return .error(code: "internal_error", message: "Failed to update DM state: \(error.localizedDescription)", statusCode: 500)
        }
    }

    private func handleGetProjection(request: HTTPRequest, params: [String: String], forWeb: Bool = false) async -> HTTPResponse {
        guard let discordUserId = params["discordUserId"],
              discordUserId.count >= 17, discordUserId.count <= 19,
              discordUserId.allSatisfy({ $0.isNumber }) else {
            return .error(code: "invalid_discord_id", message: "Discord ID must be 17-19 numeric digits.", statusCode: 400)
        }

        guard let projection = await projectionBuilder.buildProjection(discordUserId: discordUserId) else {
            return .error(code: "user_not_found", message: "User not found.", statusCode: 404)
        }

        if forWeb { return .json(await webMiner(projection)) }
        return HTTPResponse.json(projection)
    }

    private func handleStartActivation(request: HTTPRequest, params: [String: String]) async -> HTTPResponse {
        // The embedded app requires verified Twitch identity and host approval.
        // Older SwiftBot clients must not mint a parallel shareable device grant.
        guard webAccess == nil else {
            return .error(code: "dashboard_setup_required",
                          message: "Ask your host for a one-time invitation from the Web Dashboard.", statusCode: 410)
        }
        guard let discordUserId = params["discordUserId"],
              discordUserId.count >= 17, discordUserId.count <= 19,
              discordUserId.allSatisfy({ $0.isNumber }) else {
            return .error(code: "invalid_discord_id", message: "Discord ID must be 17-19 numeric digits.", statusCode: 400)
        }

        guard let authService else {
            return .error(code: "activation_unavailable", message: "Activation flow is not configured on this SwiftMiner instance.", statusCode: 503)
        }

        // Verify user exists
        let userExists = await self.userExists(discordUserId: discordUserId)
        guard userExists else {
            return .error(code: "user_not_found", message: "User not found. Register first.", statusCode: 404)
        }

        // Check if already linked
        let alreadyLinked = await self.hasLinkedAccount(discordUserId: discordUserId)
        guard !alreadyLinked else {
            return .error(code: "account_already_linked", message: "A Twitch account is already linked to this Discord user.", statusCode: 409)
        }

        // Reuse a valid pending session for the same Discord user
        if let existing = activationSessions.values.first(where: {
            $0.discordUserId == discordUserId && $0.status == .pending && $0.expiresAt > Date()
        }) {
            return HTTPResponse.json(existing.toResponse(), statusCode: 200)
        }

        // Hit Twitch for a real device code
        let deviceResponse: DeviceCodeResponse
        do {
            deviceResponse = try await authService.initiateDeviceFlow()
        } catch {
            return .error(code: "twitch_unavailable", message: "Could not start Twitch device flow: \(error.localizedDescription)", statusCode: 502)
        }

        let sessionId = UUID().uuidString
        // Embed the user code in the verification URL so the user only has to click.
        var verificationUri = deviceResponse.verificationURI.absoluteString
        if !verificationUri.contains("device-code=") {
            let separator = verificationUri.contains("?") ? "&" : "?"
            verificationUri += "\(separator)device-code=\(deviceResponse.userCode)"
        }
        let expiresAt = Date().addingTimeInterval(TimeInterval(deviceResponse.expiresIn))

        let session = ActivationSession(
            sessionId: sessionId,
            discordUserId: discordUserId,
            userCode: deviceResponse.userCode,
            deviceCode: deviceResponse.deviceCode,
            verificationUri: verificationUri,
            expiresAt: expiresAt,
            intervalSeconds: deviceResponse.interval,
            status: .pending
        )
        activationSessions[sessionId] = session
        await self.persistActivationSession(session)

        // Kick off background polling — the user will authorize in the browser, and once
        // Twitch returns a token we link the account to the Discord user automatically.
        startPolling(sessionId: sessionId, deviceCode: deviceResponse.deviceCode, interval: deviceResponse.interval, discordUserId: discordUserId)

        return HTTPResponse.json(session.toResponse(), statusCode: 201)
    }

    private func startPolling(sessionId: String, deviceCode: String, interval: Int, discordUserId: String) {
        guard let authService else { return }
        let task = Task { [weak self, saveSignIn] in
            do {
                let account = try await authService.pollForToken(
                    deviceCode: deviceCode, interval: interval,
                    validateSignIn: { [weak self] issued, existing in
                        guard let self else { throw CancellationError() }
                        try await self.validateActivation(
                            sessionId: sessionId, discordId: discordUserId, issued: issued, existing: existing
                        )
                    },
                    saveSignIn: saveSignIn
                )
                await self?.handleActivationSuccess(sessionId: sessionId, account: account, discordUserId: discordUserId)
            } catch {
                await self?.handleActivationFailure(sessionId: sessionId, reason: error.localizedDescription)
            }
        }
        activationPollTasks[sessionId] = task
    }

    private enum ActivationError: LocalizedError {
        case unavailable
        var errorDescription: String? { "This account is unavailable for linking." }
    }

    /// Reject conflicts before replacing credentials. The assignment transaction
    /// checks ownership again in case it changed during the Keychain write.
    private func validateActivation(sessionId: String, discordId: String, issued: Account, existing: Account?) async throws {
        guard let session = activationSessions[sessionId], session.status == .pending,
              session.discordUserId == discordId, session.expiresAt > Date(),
              existing?.isOperator != true,
              existing?.ownerDiscordId == nil || existing?.ownerDiscordId == discordId else {
            throw ActivationError.unavailable
        }
        try await manager.query { db in
            var statement: OpaquePointer?
            let sql = "SELECT 1 FROM twitch_accounts WHERE twitch_id = ? AND (is_operator != 0 OR owner_discord_id != ?)"
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw ActivationError.unavailable }
            defer { sqlite3_finalize(statement) }
            sqlite3_bind_text(statement, 1, issued.id, -1, SQLITE_TRANSIENT_ROUTES)
            sqlite3_bind_text(statement, 2, discordId, -1, SQLITE_TRANSIENT_ROUTES)
            guard sqlite3_step(statement) == SQLITE_DONE else { throw ActivationError.unavailable }
        }
    }

    private func handleActivationSuccess(sessionId: String, account: Account, discordUserId: String) async {
        guard let pending = activationSessions[sessionId], pending.status == .pending,
              pending.discordUserId == discordUserId, pending.expiresAt > Date(),
              !account.isOperator, account.ownerDiscordId == nil || account.ownerDiscordId == discordUserId else {
            await handleActivationFailure(sessionId: sessionId, reason: "Activation is no longer available.")
            return
        }
        let assignment = AdminAccountAssignment(
            twitchAccountId: account.id,
            discordId: discordUserId,
            operatorIdentity: .bot(apiKeyId: String(apiKey.prefix(8))),
            activationUsername: account.username
        )
        let result = await adminLinkingService.assignAccount(assignment, policy: .rejectIfOwned)
        guard case .linked(let owner, _, _, _) = result, owner == discordUserId else {
            await handleActivationFailure(sessionId: sessionId, reason: "The Twitch account could not be linked.")
            return
        }

        await onAccountActivated?(account, discordUserId)

        if var session = activationSessions[sessionId] {
            session.status = .authorized
            session.linkedAccountId = account.id
            session.twitchUsername = account.username
            activationSessions[sessionId] = session
        }
        activationPollTasks.removeValue(forKey: sessionId)
    }

    private func handleActivationFailure(sessionId: String, reason: String) async {
        if var session = activationSessions[sessionId] {
            session.status = .failed
            session.failureReason = reason
            activationSessions[sessionId] = session
        }
        activationPollTasks.removeValue(forKey: sessionId)
    }

    private func handleGetActivationStatus(request: HTTPRequest, params: [String: String]) async -> HTTPResponse {
        guard let sessionId = params["sessionId"] else {
            return .error(code: "bad_request", message: "Missing session ID.", statusCode: 400)
        }

        guard let session = activationSessions[sessionId] else {
            return .error(code: "session_not_found", message: "Session not found.", statusCode: 404)
        }

        // Auto-expire
        var mutableSession = session
        if mutableSession.status == .pending && mutableSession.expiresAt < Date() {
            mutableSession.status = .expired
            activationSessions[sessionId] = mutableSession
        }

        return HTTPResponse.json(mutableSession.toStatusResponse())
    }

    private func handleCancelActivation(request: HTTPRequest, params: [String: String]) async -> HTTPResponse {
        guard let sessionId = params["sessionId"] else {
            return .error(code: "bad_request", message: "Missing session ID.", statusCode: 400)
        }

        guard activationSessions[sessionId] != nil else {
            return .error(code: "session_not_found", message: "Session not found.", statusCode: 404)
        }

        activationPollTasks[sessionId]?.cancel()
        activationPollTasks.removeValue(forKey: sessionId)
        activationSessions.removeValue(forKey: sessionId)
        return HTTPResponse(statusCode: 204)
    }

    private func handleIgnoreLinkWarning(request: HTTPRequest, params: [String: String]) async -> HTTPResponse {
        guard let discordUserId = params["discordUserId"],
              let rawGame = params["game"] else {
            return .error(code: "bad_request", message: "Missing path parameters.", statusCode: 400)
        }
        let gameName = rawGame.removingPercentEncoding ?? rawGame
        guard !gameName.isEmpty else {
            return .error(code: "bad_request", message: "Game name is required.", statusCode: 400)
        }

        guard let handler = onIgnoreLinkWarning else {
            return .error(code: "unavailable", message: "SwiftMiner is not available.", statusCode: 503)
        }

        let ignored = await handler(discordUserId, gameName)
        struct IgnoreLinkWarningResponse: Codable { let ignored: Bool; let game: String }
        return HTTPResponse.json(IgnoreLinkWarningResponse(ignored: ignored, game: gameName))
    }

    private func handlePauseLinkWarning(request: HTTPRequest, params: [String: String]) async -> HTTPResponse {
        guard let discordUserId = params["discordUserId"],
              Self.isValidDiscordId(discordUserId),
              let rawGame = params["game"] else {
            return .error(code: "bad_request", message: "Missing path parameters.", statusCode: 400)
        }
        let gameName = rawGame.removingPercentEncoding ?? rawGame
        guard !gameName.isEmpty else {
            return .error(code: "bad_request", message: "Game name is required.", statusCode: 400)
        }

        guard await userExists(discordUserId: discordUserId) else {
            return .error(code: "user_not_found", message: "User not found. Register first.", statusCode: 404)
        }

        let days: Int
        if request.body.isEmpty {
            days = 7
        } else if let body = try? JSONDecoder().decode(PauseLinkWarningRequest.self, from: request.body) {
            days = min(max(body.days, 1), 30)
        } else {
            return .error(code: "invalid_payload", message: "Body must include an integer days value.", statusCode: 400)
        }

        guard let handler = onPauseLinkWarning else {
            return .error(code: "unavailable", message: "SwiftMiner is not available.", statusCode: 503)
        }

        let expiresAt = Date().addingTimeInterval(TimeInterval(days * 24 * 60 * 60))
        let paused = await handler(discordUserId, gameName, expiresAt)
        return HTTPResponse.json(PauseLinkWarningResponse(paused: paused, game: gameName, expiresAt: expiresAt))
    }

    private func handleCampaignAction(request: HTTPRequest, params: [String: String]) async -> HTTPResponse {
        guard let discordUserId = params["discordUserId"],
              let campaignId = params["campaignId"],
              let action = params["action"] else {
            return .error(code: "bad_request", message: "Missing path parameters.", statusCode: 400)
        }

        // Parse body for scope
        var scope = "campaign"
        if !request.body.isEmpty,
           let json = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any] {
            if let s = json["scope"] as? String {
                scope = s
            }
        }

        let decision: String
        let decisionScope: String

        switch action {
        case "ignore":
            decision = "ignored"
            decisionScope = scope == "game" ? "permanent" : "temporary"
        case "prioritise":
            decision = "prioritised"
            decisionScope = "temporary"
        default:
            return .error(code: "invalid_action", message: "Action must be 'ignore' or 'prioritise'.", statusCode: 400)
        }

        do {
            try await persistCampaignDecision(
                discordUserId: discordUserId,
                campaignId: campaignId,
                decision: decision,
                scope: decisionScope
            )
            
            if action == "ignore" {
                struct IgnoreResponse: Codable { let ignored: Bool; let scope: String }
                return HTTPResponse.json(IgnoreResponse(ignored: true, scope: scope))
            } else {
                struct PrioritiseResponse: Codable { let prioritised: Bool }
                return HTTPResponse.json(PrioritiseResponse(prioritised: true))
            }
        } catch {
            return .error(code: "internal_error", message: "Failed to persist decision: \(error.localizedDescription)", statusCode: 500)
        }
    }

    private func handleMinerControl(request: HTTPRequest, params: [String: String]) async -> HTTPResponse {
        guard let discordUserId = params["discordUserId"],
              Self.isValidDiscordId(discordUserId),
              let actionValue = params["action"],
              let action = MinerControlAction(rawValue: actionValue) else {
            return .error(code: "invalid_action", message: "Action must be status, pause, resume, or refresh.", statusCode: 400)
        }

        guard await userExists(discordUserId: discordUserId) else {
            return .error(code: "user_not_found", message: "User not found. Register first.", statusCode: 404)
        }

        guard let onMinerControl else {
            return .error(code: "control_unavailable", message: "Miner controls are not available.", statusCode: 503)
        }

        let response = await onMinerControl(discordUserId, action)
        return HTTPResponse.json(response, statusCode: response.ok ? 200 : 409)
    }

    private func handleUpdatePriorities(request: HTTPRequest, params: [String: String]) async -> HTTPResponse {
        guard let discordUserId = params["discordUserId"],
              Self.isValidDiscordId(discordUserId),
              let rawAccountId = params["accountId"] else {
            return .error(code: "bad_request", message: "Missing path parameters.", statusCode: 400)
        }
        let accountId = rawAccountId.removingPercentEncoding ?? rawAccountId
        guard !accountId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .error(code: "bad_request", message: "Account ID is required.", statusCode: 400)
        }
        guard !request.body.isEmpty,
              let body = try? JSONDecoder().decode(UpdatePriorityRequest.self, from: request.body) else {
            return .error(code: "invalid_payload", message: "Body must include game_name.", statusCode: 400)
        }
        let gameName = body.gameName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !gameName.isEmpty else {
            return .error(code: "invalid_payload", message: "Game name is required.", statusCode: 400)
        }
        guard (body.placement ?? "top") == "top" else {
            return .error(code: "invalid_payload", message: "Only placement 'top' is supported.", statusCode: 400)
        }
        guard await userExists(discordUserId: discordUserId) else {
            return .error(code: "user_not_found", message: "User not found. Register first.", statusCode: 404)
        }
        // Per-miner game lists are retired; a miner follows the shared list or none.
        return Self.personalPrioritiesDisabled
    }

    static let personalPrioritiesDisabled = HTTPResponse.error(
        code: "personal_priorities_disabled",
        message: "Priorities follow the shared list. Ask the host to change it.",
        statusCode: 409
    )

    private func handleSetPriorities(request: HTTPRequest, params: [String: String]) async -> HTTPResponse {
        guard let discordUserId = params["discordUserId"],
              Self.isValidDiscordId(discordUserId),
              let rawAccountId = params["accountId"] else {
            return .error(code: "bad_request", message: "Missing path parameters.", statusCode: 400)
        }
        let accountId = rawAccountId.removingPercentEncoding ?? rawAccountId
        guard !accountId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .error(code: "bad_request", message: "Account ID is required.", statusCode: 400)
        }
        guard !request.body.isEmpty,
              let body = try? JSONDecoder().decode(SetPrioritiesRequest.self, from: request.body) else {
            return .error(code: "invalid_payload", message: "Body must include games.", statusCode: 400)
        }
        guard await userExists(discordUserId: discordUserId) else {
            return .error(code: "user_not_found", message: "User not found. Register first.", statusCode: 404)
        }
        guard let handler = onSetPriorities else {
            return .error(code: "unavailable", message: "Priority controls are not available.", statusCode: 503)
        }
        guard let priorities = await handler(discordUserId, accountId, body.games, body.includeGlobalPriorities, body.prioritySource) else {
            return .error(code: "account_not_found", message: "No linked miner account was found for this Discord user.", statusCode: 404)
        }
        return HTTPResponse.json(PrioritiesResponse(accountId: accountId, priorityGames: priorities, includeGlobalPriorities: body.includeGlobalPriorities ?? true))
    }

    // MARK: - Web Dashboard Delegation
    //
    // These public entry points exist solely for the self-service web dashboard.
    // Every one of them takes the Discord ID *from the caller's authenticated
    // session* (never from a request path) and reuses the exact same handler
    // logic as the Bot-key API, so authorization is centralised. Nested ids
    // (`accountId`, activation `sessionId`) are additionally verified to belong
    // to the session owner here, as defense in depth.

    /// Whether a Discord user is registered. Used by the web layer to decide
    /// between onboarding and the dashboard.
    public func webUserExists(discordId: String) async -> Bool {
        await userExists(discordUserId: discordId)
    }

    /// Idempotently register the session's own Discord user (web-first onboarding).
    public func webSelfRegister(discordId: String) async -> Bool {
        let result = await adminLinkingService.registerUser(
            discordId: discordId,
            operatorIdentity: .web(discordId: discordId)
        )
        switch result {
        case .registered, .alreadyRegistered: return true
        case .invalidDiscordId, .internalError: return false
        }
    }

#if DEBUG
    public func marketingSharedPriorities() async -> (games: [String], artwork: [String: String]) {
        await projectionBuilder.marketingSharedPriorities()
    }
#endif

    public func webProjection(discordId: String) async -> HTTPResponse {
        await handleGetProjection(request: emptyRequest(), params: ["discordUserId": discordId], forWeb: true)
    }

    private func webMiner(_ projection: DiscordUserProjection) async -> DiscordUserProjection {
        guard let accountId = projection.account?.twitchAccountId else { return projection }
        var miner = projection
        miner.campaigns = await onCampaignSummaries?(accountId) ?? []
        return miner
    }

    public func webCampaignAction(discordId: String, campaignId: String, action: String, body: Data) async -> HTTPResponse {
        await handleCampaignAction(
            request: emptyRequest(body: body),
            params: ["discordUserId": discordId, "campaignId": campaignId, "action": action]
        )
    }

    public func webSetPriorities(discordId: String, accountId: String, body: Data) async -> HTTPResponse {
        guard await ownsAccount(discordId: discordId, accountId: accountId) else {
            return .error(code: "account_not_found", message: "No linked miner account was found for this user.", statusCode: 404)
        }
        return await handleSetPriorities(
            request: emptyRequest(body: body),
            params: ["discordUserId": discordId, "accountId": accountId]
        )
    }

    public func webStartActivation(discordId: String) async -> HTTPResponse {
        await handleStartActivation(request: emptyRequest(), params: ["discordUserId": discordId])
    }

    /// Activation polling scoped to the session owner. Returns 404 for any
    /// session that is not owned by this Discord user, preventing cross-user
    /// disclosure of another person's Twitch activation/username.
    public func webActivationStatus(discordId: String, sessionId: String) async -> HTTPResponse {
        guard activationSessions[sessionId]?.discordUserId == discordId else {
            return .error(code: "session_not_found", message: "Session not found.", statusCode: 404)
        }
        return await handleGetActivationStatus(request: emptyRequest(), params: ["sessionId": sessionId])
    }

    public func webCancelActivation(discordId: String, sessionId: String) async -> HTTPResponse {
        guard activationSessions[sessionId]?.discordUserId == discordId else {
            return .error(code: "session_not_found", message: "Session not found.", statusCode: 404)
        }
        return await handleCancelActivation(request: emptyRequest(), params: ["sessionId": sessionId])
    }

    private func ownsAccount(discordId: String, accountId: String) async -> Bool {
        await manager.ownerDiscordId(forTwitchAccount: accountId) == discordId
    }

    public func webVerifiesDiscordOwnership(discordId: String, accountId: String) async -> Bool {
        await ownsAccount(discordId: discordId, accountId: accountId)
    }

    public func hasMinerControlByAccount() async -> Bool {
        onMinerControlByAccount != nil
    }

    public func executeMinerControlByAccount(accountId: String, action: MinerControlAction) async -> MinerControlResponse {
        guard let onMinerControlByAccount else {
            return MinerControlResponse(ok: false, action: action.rawValue, state: "unavailable", twitchUsername: nil, message: "Miner controls are not available.")
        }
        return await onMinerControlByAccount(accountId, action)
    }

    public func removeMinerByAccount(accountId: String) async -> Bool {
        guard let onRemoveMinerByAccount else { return false }
        guard await onRemoveMinerByAccount(accountId) else { return false }
        do {
            try await manager.revokeWebSessions(principalType: "twitch", principalId: accountId)
            return true
        } catch {
            return false
        }
    }

    // MARK: - Web Dashboard Delegation (Twitch principal)
    //
    // For Twitch-authenticated sessions the principal *is* the mined account, so
    // there is no Discord owner to resolve and no nested id to forge — the
    // account id comes straight from the verified session.

    public func webProjectionTwitch(twitchId: String) async -> HTTPResponse {
        guard let projection = await projectionBuilder.buildProjection(twitchId: twitchId) else {
            return .error(code: "miner_not_found", message: "No miner is running for this Twitch account.", statusCode: 404)
        }
        return .json(await webMiner(projection))
    }

    public func isOperatorTwitch(twitchId: String) async -> Bool {
        return await manager.isOperatorTwitchAccount(twitchId: twitchId)
    }

    public func isOperatorDiscord(discordId: String) async -> Bool {
        return await manager.isOperatorDiscordUser(discordId: discordId)
    }

    /// Operator overview: a projection per mined account. Used by a local
    /// (username/password) session, which represents the host, not one user.
    public func webOverview() async -> HTTPResponse {
        let order = await onMinerOrder?() ?? []
        let ids = Self.orderedAccountIds(await manager.allTwitchAccountIds(), order: order)
        var projections: [DiscordUserProjection] = []
        for id in ids {
            if let p = await projectionBuilder.buildProjection(twitchId: id) {
                projections.append(await webMiner(p))
            }
        }
        let totalMiners = projections.count
        let activeMiners = projections.filter { $0.state == .active }.count
        let claimsToday = await manager.fetchClaimsCountToday()

        struct Overview: Encodable {
            let miners: [DiscordUserProjection]
            let totalMiners: Int
            let activeMiners: Int
            let claimsToday: Int
        }
        return HTTPResponse.json(Overview(
            miners: projections,
            totalMiners: totalMiners,
            activeMiners: activeMiners,
            claimsToday: claimsToday
        ))
    }

    public func webSetPrioritiesTwitch(twitchId: String, body: Data) async -> HTTPResponse {
        guard !body.isEmpty,
              let decoded = try? JSONDecoder().decode(SetPrioritiesRequest.self, from: body) else {
            return .error(code: "invalid_payload", message: "Body must include games.", statusCode: 400)
        }
        guard let handler = onSetPrioritiesByAccount else {
            return .error(code: "unavailable", message: "Priority controls are not available.", statusCode: 503)
        }
        guard let priorities = await handler(twitchId, decoded.games, decoded.includeGlobalPriorities, decoded.prioritySource) else {
            return .error(code: "account_not_found", message: "No miner was found for this Twitch account.", statusCode: 404)
        }
        return HTTPResponse.json(PrioritiesResponse(accountId: twitchId, priorityGames: priorities, includeGlobalPriorities: decoded.includeGlobalPriorities ?? true))
    }

    public func webSetExcludedGamesTwitch(twitchId: String, body: Data) async -> HTTPResponse {
        guard let request = try? JSONDecoder().decode(SetExclusionsRequest.self, from: body) else {
            return .error(code: "invalid_payload", message: "Body must include a games list.", statusCode: 400)
        }
        guard let handler = onSetExcludedGamesByAccount,
              let games = await handler(twitchId, request.games) else {
            return .error(code: "update_unavailable", message: "Game exclusions are not available.", statusCode: 503)
        }
        return .json(["excluded_games": games])
    }

    private func emptyRequest(body: Data = Data()) -> HTTPRequest {
        HTTPRequest(method: "POST", path: "", headers: [:], body: body)
    }

    // MARK: - DB Helpers

    private func persistCampaignDecision(discordUserId: String, campaignId: String, decision: String, scope: String) async throws {
        try await manager.execute { db in
            let sql = """
            INSERT INTO user_campaign_decisions (discord_id, campaign_id, decision, scope)
            VALUES (?, ?, ?, ?)
            ON CONFLICT(discord_id, campaign_id) DO UPDATE SET
                decision = excluded.decision,
                scope = excluded.scope,
                created_at = CURRENT_TIMESTAMP;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                let msg = String(cString: sqlite3_errmsg(db))
                throw NSError(domain: "DiscordAPIRoutes", code: 1, userInfo: [NSLocalizedDescriptionKey: msg])
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, discordUserId, -1, SQLITE_TRANSIENT_ROUTES)
            sqlite3_bind_text(stmt, 2, campaignId, -1, SQLITE_TRANSIENT_ROUTES)
            sqlite3_bind_text(stmt, 3, decision, -1, SQLITE_TRANSIENT_ROUTES)
            sqlite3_bind_text(stmt, 4, scope, -1, SQLITE_TRANSIENT_ROUTES)
            
            if sqlite3_step(stmt) != SQLITE_DONE {
                let msg = String(cString: sqlite3_errmsg(db))
                throw NSError(domain: "DiscordAPIRoutes", code: 2, userInfo: [NSLocalizedDescriptionKey: msg])
            }
        }
    }

    /// Reports whether the Discord user has a `miner_users` row.
    ///
    /// A read failure answers "no", which is the safe direction for every caller — it makes them
    /// create the row rather than assume one exists — but it is not the same as an absent row, so
    /// it gets logged instead of being swallowed.
    private func userExists(discordUserId: String) async -> Bool {
        do {
            return try await manager.query { db in
                let sql = "SELECT 1 FROM miner_users WHERE discord_id = ?;"
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                    throw Self.sqliteError(db, code: 8)
                }
                defer { sqlite3_finalize(stmt) }
                sqlite3_bind_text(stmt, 1, discordUserId, -1, SQLITE_TRANSIENT_ROUTES)
                return sqlite3_step(stmt) == SQLITE_ROW
            }
        } catch {
            print("[SwiftMinerService] Could not check whether Discord user \(discordUserId) exists: \(error.localizedDescription). Treating them as new.")
            return false
        }
    }

    private func fetchDMState(discordUserId: String) async -> DiscordDMState {
        do {
            return try await manager.query { db in
                let sql = """
                SELECT has_received_welcome_message, has_completed_initial_dm_flow
                FROM miner_users
                WHERE discord_id = ?;
                """
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                    return DiscordDMState()
                }
                defer { sqlite3_finalize(stmt) }
                sqlite3_bind_text(stmt, 1, discordUserId, -1, SQLITE_TRANSIENT_ROUTES)
                guard sqlite3_step(stmt) == SQLITE_ROW else {
                    return DiscordDMState()
                }
                return DiscordDMState(
                    hasReceivedWelcomeMessage: sqlite3_column_int(stmt, 0) != 0,
                    hasCompletedInitialDMFlow: sqlite3_column_int(stmt, 1) != 0
                )
            }
        } catch {
            return DiscordDMState()
        }
    }

    private func updateDMState(discordUserId: String, update: UpdateDMStateRequest) async throws {
        try await manager.execute { db in
            let current = try currentDMState(discordUserId: discordUserId, db: db)
            let nextWelcome = update.hasReceivedWelcomeMessage ?? current.hasReceivedWelcomeMessage
            let nextInitialFlow = update.hasCompletedInitialDMFlow ?? current.hasCompletedInitialDMFlow
            let sql = """
            UPDATE miner_users
            SET has_received_welcome_message = ?, has_completed_initial_dm_flow = ?
            WHERE discord_id = ?;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                let msg = String(cString: sqlite3_errmsg(db))
                throw NSError(domain: "DiscordAPIRoutes", code: 3, userInfo: [NSLocalizedDescriptionKey: msg])
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int(stmt, 1, nextWelcome ? 1 : 0)
            sqlite3_bind_int(stmt, 2, nextInitialFlow ? 1 : 0)
            sqlite3_bind_text(stmt, 3, discordUserId, -1, SQLITE_TRANSIENT_ROUTES)
            guard sqlite3_step(stmt) == SQLITE_DONE else {
                let msg = String(cString: sqlite3_errmsg(db))
                throw NSError(domain: "DiscordAPIRoutes", code: 4, userInfo: [NSLocalizedDescriptionKey: msg])
            }
        }
    }

    nonisolated private func currentDMState(discordUserId: String, db: OpaquePointer?) throws -> DiscordDMState {
        let sql = """
        SELECT has_received_welcome_message, has_completed_initial_dm_flow
        FROM miner_users
        WHERE discord_id = ?;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            let msg = String(cString: sqlite3_errmsg(db))
            throw NSError(domain: "DiscordAPIRoutes", code: 5, userInfo: [NSLocalizedDescriptionKey: msg])
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, discordUserId, -1, SQLITE_TRANSIENT_ROUTES)
        guard sqlite3_step(stmt) == SQLITE_ROW else {
            return DiscordDMState()
        }
        return DiscordDMState(
            hasReceivedWelcomeMessage: sqlite3_column_int(stmt, 0) != 0,
            hasCompletedInitialDMFlow: sqlite3_column_int(stmt, 1) != 0
        )
    }

    /// Reports whether the Discord user owns at least one Twitch account.
    ///
    /// As with `userExists`, a read failure answers "no" — the direction that offers the user a
    /// link rather than hiding one — but it is logged so a broken database is not mistaken for an
    /// unlinked user.
    private func hasLinkedAccount(discordUserId: String) async -> Bool {
        do {
            return try await manager.query { db in
                let sql = "SELECT 1 FROM twitch_accounts WHERE owner_discord_id = ? LIMIT 1;"
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                    throw Self.sqliteError(db, code: 9)
                }
                defer { sqlite3_finalize(stmt) }
                sqlite3_bind_text(stmt, 1, discordUserId, -1, SQLITE_TRANSIENT_ROUTES)
                return sqlite3_step(stmt) == SQLITE_ROW
            }
        } catch {
            print("[SwiftMinerService] Could not check linked accounts for Discord user \(discordUserId): \(error.localizedDescription). Treating them as unlinked.")
            return false
        }
    }

    /// Writes the activation session to disk so an in-flight link survives a service restart.
    ///
    /// The in-memory copy in `activationSessions` is what the current process polls against, so a
    /// write failure is not fatal to this attempt and must not fail the caller's request. It does
    /// mean the link is lost if the service restarts before the user finishes authorizing, which
    /// is exactly the kind of thing the empty `catch` here used to hide.
    private func persistActivationSession(_ session: ActivationSession) async {
        do {
            try await manager.execute { db in
                let sql = """
                INSERT INTO oauth_link_sessions (id, discord_id, state_nonce, expires_at)
                VALUES (?, ?, ?, ?);
                """
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                    throw Self.sqliteError(db, code: 6)
                }
                defer { sqlite3_finalize(stmt) }
                sqlite3_bind_text(stmt, 1, session.sessionId, -1, SQLITE_TRANSIENT_ROUTES)
                sqlite3_bind_text(stmt, 2, session.discordUserId, -1, SQLITE_TRANSIENT_ROUTES)
                sqlite3_bind_text(stmt, 3, session.userCode, -1, SQLITE_TRANSIENT_ROUTES)
                let dateFormatter = ISO8601DateFormatter()
                let expiresString = dateFormatter.string(from: session.expiresAt)
                sqlite3_bind_text(stmt, 4, expiresString, -1, SQLITE_TRANSIENT_ROUTES)
                guard sqlite3_step(stmt) == SQLITE_DONE else {
                    throw Self.sqliteError(db, code: 7)
                }
            }
        } catch {
            print("[SwiftMinerService] Could not persist activation session \(session.sessionId) for Discord user \(session.discordUserId): \(error.localizedDescription). Linking continues in memory but will not survive a restart.")
        }
    }

    /// Wraps SQLite's last error message so a failed statement carries a readable reason.
    private static func sqliteError(_ db: OpaquePointer?, code: Int) -> NSError {
        let msg = db.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown SQLite error"
        return NSError(domain: "DiscordAPIRoutes", code: code, userInfo: [NSLocalizedDescriptionKey: msg])
    }

    // MARK: - Utilities

    private static func generateUserCode() -> String {
        let chars = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"
        var code = ""
        for i in 0..<8 {
            code.append(chars.randomElement()!)
            if i == 3 { code.append("-") }
        }
        return code
    }

    private static func isValidDiscordId(_ discordUserId: String) -> Bool {
        discordUserId.count >= 17 && discordUserId.count <= 19 && discordUserId.allSatisfy(\.isNumber)
    }
}

private let SQLITE_TRANSIENT_ROUTES = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

private struct UserListItem: Codable {
    let discordId: String
    let status: String
    let dmState: DiscordDMState

    enum CodingKeys: String, CodingKey {
        case discordId = "discord_id"
        case status
        case dmState = "dm_state"
    }
}

private struct UserRegistrationResponse: Codable {
    let discordUserId: String
    let status: String
    let dmState: DiscordDMState

    enum CodingKeys: String, CodingKey {
        case discordUserId = "discord_user_id"
        case status
        case dmState = "dm_state"
    }
}

private struct DMStateResponse: Codable {
    let discordUserId: String
    let dmState: DiscordDMState

    enum CodingKeys: String, CodingKey {
        case discordUserId = "discord_user_id"
        case dmState = "dm_state"
    }
}

public enum MinerControlAction: String, Codable, Sendable {
    case status
    case pause
    case resume
    case refresh
}

public struct MinerControlResponse: Codable, Sendable {
    public let ok: Bool
    public let action: String
    public let state: String
    public let twitchUsername: String?
    public let message: String

    public init(ok: Bool, action: String, state: String, twitchUsername: String?, message: String) {
        self.ok = ok
        self.action = action
        self.state = state
        self.twitchUsername = twitchUsername
        self.message = message
    }
}

// MARK: - Ruru enhanced monitoring

/// The status document Ruru's enhanced HTTP(S) monitors read from
/// `GET /.well-known/ruru` (Ruru: Documentation/ENHANCED_MONITORING.md, schema v1).
/// It is unauthenticated like `/health`, so it carries only the app version,
/// machine-coded states and counts — never account names, games, Discord IDs,
/// hostnames or error text. It is monitoring only: no pairing, token or lease.
public struct RuruMonitoringStatus: Encodable, Sendable, Equatable {
    public static let path = "/.well-known/ruru"

    public enum State: String, Encodable, Sendable { case ready, synchronizing, outdated, degraded, unknown }

    /// Who may read the document. Mirrors `RuruStatusExposure` in Ruru's RuruClient
    /// package (Ruru: Documentation/APP_STATUS.md).
    public enum Exposure: String, CaseIterable, Sendable {
        /// The route answers 404. The default.
        case off
        /// Direct requests from loopback or private addresses only; anything that
        /// came through a proxy or the Cloudflare tunnel is refused.
        case localNetwork
        /// Anyone who can reach the server, including the public dashboard domain.
        case everywhere

        static let forwardingHeaders: Set<String> = [
            "forwarded", "x-forwarded-for", "x-forwarded-host", "x-real-ip",
            "cf-connecting-ip", "cf-ray", "true-client-ip", "fly-client-ip"
        ]

        public func allows(headers: [String: String], remoteAddress: String?) -> Bool {
            switch self {
            case .off: return false
            case .everywhere: return true
            case .localNetwork:
                // The tunnel connects from loopback, so its headers decide.
                guard Set(headers.keys.map { $0.lowercased() }).isDisjoint(with: Self.forwardingHeaders) else { return false }
                guard let remoteAddress else { return false }
                return Self.isLocalAddress(remoteAddress)
            }
        }

        /// Loopback, RFC 1918, carrier-grade NAT (Tailscale), IPv6 unique-local and link-local.
        public static func isLocalAddress(_ text: String) -> Bool {
            var address = text.trimmingCharacters(in: CharacterSet(charactersIn: "[] ")).lowercased()
            if let zone = address.firstIndex(of: "%") { address = String(address[..<zone]) }
            if address.hasPrefix("::ffff:"), address.contains(".") { address = String(address.dropFirst(7)) }
            let parts = address.split(separator: ".", omittingEmptySubsequences: false)
            let octets = parts.compactMap { UInt8($0) }
            if parts.count == 4, octets.count == 4 {
                let a = octets[0], b = octets[1]
                return a == 127 || a == 10 || (a == 172 && (16...31).contains(b)) || (a == 192 && b == 168)
                    || (a == 100 && (64...127).contains(b)) || (a == 169 && b == 254)
            }
            guard address.contains(":") else { return false }
            if address == "::1" { return true }
            guard let group = address.split(separator: ":", omittingEmptySubsequences: false).first.flatMap({ UInt16($0, radix: 16) })
            else { return false }
            return (group & 0xFE00) == 0xFC00 || (group & 0xFFC0) == 0xFE80
        }
    }

    /// What the app knows, gathered on the main actor per request.
    public struct Inputs: Sendable, Equatable {
        public struct Miner: Sendable, Equatable {
            public var isMining: Bool
            public var needsSignIn: Bool
            public var hasError: Bool
            public var dropsClaimed: Int
            public init(isMining: Bool, needsSignIn: Bool, hasError: Bool, dropsClaimed: Int) {
                self.isMining = isMining; self.needsSignIn = needsSignIn; self.hasError = hasError; self.dropsClaimed = dropsClaimed
            }
        }
        public var version: String
        public var build: String?
        public var miners: [Miner]
        /// nil when the SwiftBot integration is switched off.
        public var swiftBot: SwiftBotConnectionState?
        public var exposure: Exposure
        public init(version: String, build: String?, miners: [Miner], swiftBot: SwiftBotConnectionState?, exposure: Exposure) {
            self.version = version; self.build = build; self.miners = miners; self.swiftBot = swiftBot; self.exposure = exposure
        }
    }

    public struct App: Encodable, Sendable, Equatable {
        public let id: String
        public let name: String
        public let version: String?
        public let build: String?
    }

    public struct Component: Encodable, Sendable, Equatable {
        public let id: String
        public let name: String
        public let state: State
        public let reasonCode: String?
    }

    public struct Metric: Encodable, Sendable, Equatable {
        public let id: String
        public let name: String
        public let value: Double
        public let unit: String?
    }

    public let ruru = 1
    public let app: App
    public let state: State
    public let reasonCode: String?
    public let uptimeSeconds: Int?
    public let components: [Component]
    public let metrics: [Metric]

    public init(_ inputs: Inputs, uptimeSeconds: Int?) {
        // Ruru accepts 1–32 characters of display text for version and build.
        app = App(id: "app.swiftminer", name: "SwiftMiner",
                  version: Self.bounded(inputs.version), build: inputs.build.flatMap(Self.bounded))
        self.uptimeSeconds = uptimeSeconds.map { max(0, $0) }

        let needSignIn = inputs.miners.filter(\.needsSignIn).count
        let errored = inputs.miners.filter(\.hasError).count
        var components = [Component(
            id: "miners", name: "Drop miners",
            state: needSignIn > 0 || errored > 0 ? .degraded : .ready,
            reasonCode: needSignIn > 0 ? "account_needs_sign_in" : errored > 0 ? "miner_error" : nil)]
        if let swiftBot = inputs.swiftBot, swiftBot != .notConfigured {
            components.append(Component(
                id: "swiftbot", name: "SwiftBot connection",
                state: swiftBot == .connected ? .ready : .degraded,
                reasonCode: swiftBot == .connected ? nil : swiftBot == .unpaired ? "swiftbot_unpaired" : "swiftbot_disconnected"))
        }
        self.components = components
        let firstProblem = components.first { $0.state != .ready }
        state = firstProblem == nil ? .ready : .degraded
        reasonCode = firstProblem?.reasonCode

        metrics = [
            Metric(id: "accounts", name: "Accounts", value: Double(inputs.miners.count), unit: "count"),
            Metric(id: "mining", name: "Mining now", value: Double(inputs.miners.filter(\.isMining).count), unit: "count"),
            Metric(id: "needs_sign_in", name: "Need sign-in", value: Double(needSignIn), unit: "count"),
            Metric(id: "drops_claimed", name: "Drops claimed", value: Double(inputs.miners.reduce(0) { $0 + max(0, $1.dropsClaimed) }), unit: "count")
        ]
    }

    private static func bounded(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : String(trimmed.prefix(32))
    }
}

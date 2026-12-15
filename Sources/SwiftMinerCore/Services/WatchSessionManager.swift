import Foundation

/// State of a watch session
public enum WatchSessionState: Sendable, Equatable {
    case idle
    case connecting
    case watching
    case paused
    case completed
    case error(String)

    public static func == (lhs: WatchSessionState, rhs: WatchSessionState) -> Bool {
        switch (lhs, rhs) {
        case (.idle, .idle), (.connecting, .connecting), (.watching, .watching),
             (.paused, .paused), (.completed, .completed):
            return true
        case (.error(let lhsMessage), .error(let rhsMessage)):
            return lhsMessage == rhsMessage
        default:
            return false
        }
    }
}

/// Status updates for watch session callbacks
public enum WatchSessionStatus: Sendable {
    case idle
    case connecting
    case watching(Channel, Drop, Double) // channel, drop, progress percentage
    case completed
    case error(TwitchMinerError)
}

/// Immutable-at-module-boundary snapshot of an active watch session.
///
/// Value semantics ensure callbacks and callers cannot race the manager's
/// actor-isolated mutations through a shared reference.
public struct WatchSession: Sendable {
    public let id: String
    public let channelId: String
    public let channelName: String
    public let campaignId: String
    public let gameName: String
    public let gameId: String
    /// Live stream broadcast ID — included in the Spade beacon payload.
    /// Nil when the stream ID isn't available; beacon falls back to "0".
    public internal(set) var broadcastId: String?
    public let startedAt: Date
    public internal(set) var state: WatchSessionState
    public internal(set) var totalWatchTimeSeconds: TimeInterval
    public internal(set) var lastHeartbeatAt: Date?
    public internal(set) var lastHeartbeatTransport: String?
    public internal(set) var consecutiveHeartbeatFailures: Int

    public init(
        id: String,
        channelId: String,
        channelName: String,
        campaignId: String,
        gameName: String = "",
        gameId: String = "",
        broadcastId: String? = nil,
        startedAt: Date = Date(),
        state: WatchSessionState = .connecting,
        totalWatchTimeSeconds: TimeInterval = 0,
        lastHeartbeatAt: Date? = nil,
        lastHeartbeatTransport: String? = nil,
        consecutiveHeartbeatFailures: Int = 0
    ) {
        self.id = id
        self.channelId = channelId
        self.channelName = channelName
        self.campaignId = campaignId
        self.gameName = gameName
        self.gameId = gameId
        self.broadcastId = broadcastId
        self.startedAt = startedAt
        self.state = state
        self.totalWatchTimeSeconds = totalWatchTimeSeconds
        self.lastHeartbeatAt = lastHeartbeatAt
        self.lastHeartbeatTransport = lastHeartbeatTransport
        self.consecutiveHeartbeatFailures = consecutiveHeartbeatFailures
    }
}

/// Manager for watch sessions that simulate watching streams
public actor WatchSessionManager {
private let apiClient: TwitchAPIClient
private let spadeBeacon: SpadeBeaconService
private let communityPointsService: CommunityPointsService
private var activeSession: WatchSession?
private var heartbeatTask: Task<Void, Never>?
private let heartbeatFailureThreshold: Int
private let runtimeClock: RuntimeClock

/// Twitch currently credits playlist segment requests on a roughly 20-second cadence.
public static let watchInterval: TimeInterval = 20

/// Watch interval, injectable for deterministic tests.
private let heartbeatInterval: TimeInterval

/// Session identifier generator
private var sessionCounter: UInt64 = 0
private var watchGeneration: UInt64 = 0

/// The authenticated user ID — required for the Spade beacon payload
public var userId: String = ""

/// Applies the account's complete first-party identity before the first watch request.
public func setAuthenticationContext(_ context: TwitchAuthenticationContext?) async {
    await spadeBeacon.setAuthenticationContext(context)
}

/// Set the user ID (actor-isolated setter for cross-actor use). Also
/// switches the Spade beacon to the sticky-per-account UA so this miner's
/// watch traffic shares a fingerprint with its auth/API requests.
///
/// The beacon hop is awaited rather than detached: it used to run in a loose `Task`, so a
/// re-login could hand the beacon the previous account's ID after this manager had already
/// moved on, and the next heartbeat would go out under the wrong fingerprint.
public func setUserId(_ id: String) async {
    userId = id
    await spadeBeacon.setAccountId(id)
}

/// Callbacks
public var onProgressUpdate: (@Sendable (Progress) -> Void)?
public var onStatusChange: (@Sendable (WatchSessionStatus) -> Void)?
public var onError: (@Sendable (TwitchMinerError) -> Void)?
public var onHeartbeatSent: (@Sendable (WatchSession) -> Void)?

public func setErrorHandler(_ handler: (@Sendable (TwitchMinerError) -> Void)?) {
    onError = handler
}

public func setHeartbeatSentHandler(_ handler: (@Sendable (WatchSession) -> Void)?) {
    onHeartbeatSent = handler
}

public init(
    apiClient: TwitchAPIClient,
    urlSession: URLSession = .shared,
    heartbeatInterval: TimeInterval = WatchSessionManager.watchInterval,
    autoClaimPointsEnabled: @escaping @Sendable () async -> Bool = { true }
) {
    self.spadeBeacon = SpadeBeaconService(urlSession: urlSession)
    self.apiClient = apiClient
    self.communityPointsService = CommunityPointsService(apiClient: apiClient, isEnabled: autoClaimPointsEnabled)
    self.heartbeatInterval = heartbeatInterval
    self.heartbeatFailureThreshold = 3
    self.runtimeClock = .continuous
}

/// Test seam for deterministic heartbeat timing and failure budgets.
init(
    apiClient: TwitchAPIClient,
    urlSession: URLSession,
    heartbeatInterval: TimeInterval,
    heartbeatFailureThreshold: Int,
    runtimeClock: RuntimeClock
) {
    self.spadeBeacon = SpadeBeaconService(urlSession: urlSession)
    self.apiClient = apiClient
    self.communityPointsService = CommunityPointsService(apiClient: apiClient)
    self.heartbeatInterval = heartbeatInterval
    self.heartbeatFailureThreshold = max(1, heartbeatFailureThreshold)
    self.runtimeClock = runtimeClock
}

    enum WatchStartError: Error { case offline }

    /// Start watching a channel for a specific campaign
    /// - Parameters:
    ///   - channel: The channel to watch
    ///   - campaignId: The campaign ID we're watching for
    /// - Returns: The created WatchSession
    public func startWatching(
        channel: Channel,
        campaignId: String,
        gameName: String = "",
        gameId: String = ""
    ) async throws -> WatchSession {
        let generation = await prepareForStart()
        try checkStart(generation)

        // Validate channel
        guard !channel.id.isEmpty else {
            throw TwitchMinerError.channelNotFound
        }

        // TDM PARITY: Fetch Playback Access Token to verify session stability
        // If this fails, the channel might be restricted or user ghost-banned from earning.
        let playback = try await apiClient.fetchPlaybackAccessToken(channelLogin: channel.login)
        try checkStart(generation)
        await apiClient.cacheHLSPlaybackToken(channelLogin: channel.login, value: playback.value, signature: playback.signature)
        Logger.engine.debug("Playback access token verified for \(channel.login)")

        try checkStart(generation)
        // Fetch broadcast ID for accurate Spade beacons
        let broadcastId: String?
        do {
            let result = try await apiClient.fetchBroadcastId(channelLogin: channel.login)
            try checkStart(generation)
            guard let result else { throw WatchStartError.offline }
            broadcastId = result
        } catch let error as WatchStartError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // An inconclusive overlay query must not retire a stream with valid playback.
            broadcastId = nil
        }
        try checkStart(generation)
        if broadcastId != nil {
            onStatusChange?(.connecting)
        }

        // Create session
        sessionCounter += 1
        var session = WatchSession(
            id: "session_\(sessionCounter)_\(Date().timeIntervalSince1970)",
            channelId: channel.id,
            channelName: channel.login,
            campaignId: campaignId,
            gameName: gameName,
            gameId: gameId,
            broadcastId: broadcastId ?? "0",
            state: .connecting
        )

        session.state = .watching
        activeSession = session

        // Start heartbeat loop once the session is watchable so the first beacon is sent immediately.
        startHeartbeatLoop()

        // Start community points auto-claim
        await communityPointsService.startAutoClaim(channelLogin: channel.login, channelId: channel.id)

        try checkStart(generation)
        return session
    }

    // Reserve a generation before any suspension, including replacement teardown.
    private func prepareForStart() async -> UInt64 {
        watchGeneration &+= 1
        let generation = watchGeneration
        if activeSession != nil { await clearWatch() }
        return generation
    }

    private func checkStart(_ generation: UInt64) throws {
        guard generation == watchGeneration else { throw CancellationError() }
        try Task.checkCancellation()
    }

    public func stopWatching() async {
        watchGeneration &+= 1
        await clearWatch()
    }

    private func clearWatch() async {
        let previous = heartbeatTask
        previous?.cancel()
        heartbeatTask = nil
        activeSession = nil
        onStatusChange?(.completed)
        await communityPointsService.stopAutoClaim()
        await previous?.value
    }

    /// Pause the current watch session
    public func pauseWatching() async throws {
        guard activeSession != nil else {
            throw TwitchMinerError.sessionNotStarted
        }

        heartbeatTask?.cancel()
        heartbeatTask = nil
        activeSession?.state = .paused
    }

    /// Resume a paused watch session
    public func resumeWatching() async throws {
        guard var session = activeSession, session.state == .paused else {
            throw TwitchMinerError.sessionNotStarted
        }

        session.state = .watching
        activeSession = session
        startHeartbeatLoop()
    }

    /// Get the current active session
    public var currentSession: WatchSession? {
        activeSession
    }

    /// Check if currently watching
    public var isWatching: Bool {
        activeSession?.state == .watching
    }

    /// Get total watch time in seconds
    public var totalWatchTime: TimeInterval {
        activeSession?.totalWatchTimeSeconds ?? 0
    }

    // MARK: - Public Methods for MinerEngine

    /// Start watching a channel for a specific campaign and drop
    public func startWatching(campaign: Campaign, channel: Channel, drop: Drop) async {
        let generation = await prepareForStart()
        guard generation == watchGeneration, !Task.isCancelled else { return }

        // Create session
        sessionCounter += 1
        var session = WatchSession(
            id: "session_\(sessionCounter)_\(Date().timeIntervalSince1970)",
            channelId: channel.id,
            channelName: channel.login,
            campaignId: campaign.id,
            gameName: campaign.game.name,
            gameId: campaign.game.id,
            state: .connecting
        )

        // Notify status change
        onStatusChange?(.connecting)

        session.state = .watching
        activeSession = session

        // Start heartbeat loop once the session is watchable so the first beacon is sent immediately.
        startHeartbeatLoop()

        // Start community points auto-claim
        await communityPointsService.startAutoClaim(channelLogin: channel.login, channelId: channel.id)

        guard generation == watchGeneration, !Task.isCancelled else { return }
        // Notify watching status
        onStatusChange?(.watching(channel, drop, 0.0))
    }

    // MARK: - Private Methods

    private func startHeartbeatLoop() {
        heartbeatTask?.cancel()

        heartbeatTask = Task {
            await sendHeartbeat()

            while !Task.isCancelled, activeSession?.state == .watching {
                do {
                    try await runtimeClock.sleep(nanoseconds: UInt64(heartbeatInterval * 1_000_000_000))

                    if Task.isCancelled { break }

                    await sendHeartbeat()
                } catch {
                    break
                }
            }
        }
    }

    private func sendHeartbeat() async {
        guard !Task.isCancelled, var session = activeSession, session.state == .watching else {
            return
        }

        do {
            do {
                let segmentCount = try await apiClient.sendHLSWatchHeartbeat(channelLogin: session.channelName)
                session.lastHeartbeatTransport = "HLS playlist (\(segmentCount) segments)"
            } catch {
                guard !Task.isCancelled, activeSession?.id == session.id else { return }
                // Twitch has stopped crediting Spade reliably. Keep both old transports as
                // a compatibility fallback, but name them explicitly so a 204 is not mistaken
                // for proof that HLS watch requests worked.
                Logger.engine.warning("HLS watch request failed for \(session.channelName): \(error.localizedDescription). Trying legacy Spade fallback.")
                do {
                    try await spadeBeacon.sendBeacon(
                        channelLogin: session.channelName,
                        channelId: session.channelId,
                        broadcastId: session.broadcastId ?? "0",
                        userId: userId,
                        gameName: session.gameName,
                        gameId: session.gameId
                    )
                    session.lastHeartbeatTransport = "Spade fallback"
                } catch {
                    guard !Task.isCancelled, activeSession?.id == session.id else { return }
                    try await apiClient.sendSpadeEvents(
                        channelLogin: session.channelName,
                        channelId: session.channelId,
                        broadcastId: session.broadcastId ?? "0",
                        userId: userId,
                        gameName: session.gameName,
                        gameId: session.gameId
                    )
                    session.lastHeartbeatTransport = "Twitch GQL fallback"
                }
            }

            guard !Task.isCancelled, activeSession?.id == session.id else { return }
            // Update session stats
            session.lastHeartbeatAt = Date()
            session.totalWatchTimeSeconds += heartbeatInterval
            session.consecutiveHeartbeatFailures = 0
            activeSession = session
            onHeartbeatSent?(session)

        } catch is CancellationError {
            // Expected when a refresh or shutdown cancels an in-flight beacon.
            // It must not count toward the heartbeat failure budget.
            return
        } catch {
            guard !Task.isCancelled, activeSession?.id == session.id else { return }
            session.consecutiveHeartbeatFailures += 1
            activeSession = session

            let category = Self.heartbeatFailureCategory(error)
            if session.consecutiveHeartbeatFailures >= heartbeatFailureThreshold {
                let failure = TwitchMinerError.watchSessionFailed(
                    "Repeated heartbeat delivery failure [\(category)] after \(session.consecutiveHeartbeatFailures) attempts: \(error.localizedDescription)"
                )
                session.state = .error(failure.localizedDescription)
                activeSession = session
                await communityPointsService.stopAutoClaim()
                guard !Task.isCancelled, activeSession?.id == session.id else { return }
                onStatusChange?(.error(failure))
                onError?(failure)
            } else {
                onError?(.watchSessionFailed(
                    "Beacon failed [\(category)] (\(session.consecutiveHeartbeatFailures)/\(heartbeatFailureThreshold)): \(error.localizedDescription)"
                ))
            }
        }
    }

    static func heartbeatFailureCategory(_ error: Error) -> String {
        if let twitchError = error as? TwitchMinerError {
            switch twitchError {
            case .tokenExpired, .authenticationFailed:
                return "authentication"
            case .rateLimited:
                return "rate-limit"
            case .networkError:
                return "network"
            default:
                break
            }
        }
        if error is URLError { return "network" }
        return "transport"
    }
}

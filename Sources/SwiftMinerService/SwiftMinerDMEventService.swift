import Foundation
import OSLog

private let dmEventLogger = Logger(subsystem: "com.swiftminer", category: "dm-events")

/// Lightweight event producer that emits rich typed DM requests to SwiftBot.
///
/// Responsibility: detect miner events → build typed payloads → emit.
/// Non-responsibility: notification lifecycle, suppression, UX orchestration.
/// Those remain centralized in SwiftBot.
public actor SwiftMinerDMEventService {
    private let connectionService: any SwiftBotConnectionService

    /// Deep-link builder for the operator's portal, refreshed whenever the
    /// public URL setting changes. Nil while no portal is reachable, which is
    /// how a DM ends up with no button rather than a broken one.
    private var portal: SwiftMinerPortalLink?

    /// Decides, per account and event, whether the owner wants a DM. Nil
    /// keeps the original behaviour: a DM whenever there is a Discord owner.
    /// `event` is nil for courtesy messages (welcome back) that have no user
    /// toggle.
    public typealias NotificationFilter = @Sendable (_ accountId: String?, _ event: MinerNotificationEvent?) async -> Bool
    private var filter: NotificationFilter?

    // MARK: - Dedup State (lightweight, event-side only)

    /// `recipient|campaignId` we've already notified for (session-scoped).
    /// Campaigns stay completed. Keyed per recipient, as SwiftBot dedupes on
    /// `discordUserId|eventId`, so one owner's DM never suppresses another's.
    private var notifiedCampaignIds: Set<String> = []

    /// `recipient|campaignId` already announced as newly detected (session-scoped).
    private var detectedCampaignIds: Set<String> = []

    /// Account IDs → last auth-failure notification time
    private var lastAuthFailure: [String: Date] = [:]

    /// `recipient|game name (lowercased)` → last link-warning notification time
    private var lastLinkWarning: [String: Date] = [:]

    /// Account IDs → last welcome-back notification time
    private var lastWelcomeBack: [String: Date] = [:]

    /// Account IDs → last manual-attention notification time
    private var lastAccountActionRequired: [String: Date] = [:]

    /// `recipient|alert key` → last operator alert time
    private var lastOperatorAlert: [String: Date] = [:]

    // MARK: - Dedup Windows

    private let authFailureCooldown: TimeInterval = 300   // 5 min
    private let linkWarningCooldown: TimeInterval = 3600  // 1 hour
    private let welcomeBackCooldown: TimeInterval = 3600  // 1 hour
    private let accountActionCooldown: TimeInterval = 3600 // 1 hour
    /// One DM per alert key per six hours: a Twitch problem the operator already knows
    /// about must not become a DM every refresh cycle.
    public static let operatorAlertCooldown: TimeInterval = 6 * 3600

    // MARK: - Init

    public init(connectionService: any SwiftBotConnectionService, portalBase: String? = nil) {
        self.connectionService = connectionService
        self.portal = SwiftMinerPortalLink(base: portalBase)
    }

    public func setNotificationFilter(_ filter: NotificationFilter?) {
        self.filter = filter
    }

    /// Point future DMs at a different portal origin (or none).
    public func updatePortalBase(_ base: String?) {
        portal = SwiftMinerPortalLink(base: base)
    }

    // MARK: - Event Emitters

    public func emitCampaignCompleted(
        campaignId: String,
        campaignName: String,
        gameName: String?,
        gameId: String?,
        gameArtworkURL: String?,
        accountId: String?,
        minerDisplayName: String?,
        discordUserId: String?,
        priorityGames: [String]
    ) async {
        guard let discordUserId = await recipient(accountId: accountId, event: .campaignClaimed, discordUserId: discordUserId) else { return }
        guard notifiedCampaignIds.insert("\(discordUserId)|\(campaignId)").inserted else { return }

        let request = SwiftBotDMRequest(
            messageType: .campaignCompleted,
            debug: false,
            twitchUsername: nil,
            priorityGames: priorityGames,
            affectedGame: gameName,
            campaignName: campaignName,
            gameArtworkURL: gameArtworkURL,
            accountId: accountId,
            minerDisplayName: minerDisplayName,
            affectedGameId: gameId,
            eventId: "campaign:\(campaignId)",
            portalURL: portal?.drops,
            portalDestination: portal.map { _ in SwiftBotPortalDestination.drops.rawValue },
            campaignId: campaignId
        )

        dmEventLogger.info("Emitting campaignCompleted campaign=\(campaignName)")
        _ = await connectionService.sendEventDM(to: discordUserId, request: request)
    }

    public func emitReauthRequired(
        accountId: String,
        discordUserId: String?,
        twitchUsername: String?,
        priorityGames: [String]
    ) async {
        guard let discordUserId = await recipient(accountId: accountId, event: .signInRequired, discordUserId: discordUserId) else { return }
        guard !isRecentlyNotified(key: accountId, map: &lastAuthFailure, cooldown: authFailureCooldown) else { return }

        let request = SwiftBotDMRequest(
            messageType: .reauth,
            debug: false,
            twitchUsername: twitchUsername,
            priorityGames: priorityGames,
            eventId: "reauth:\(accountId):\(bucket(for: authFailureCooldown))",
            portalURL: portal?.accountConnection,
            portalDestination: portal.map { _ in SwiftBotPortalDestination.accountConnection.rawValue },
            issueKind: SwiftBotIssueKind.connectionExpired.rawValue,
            helpURL: SwiftMinerHelpLink.url(for: .connectionExpired)
        )

        dmEventLogger.info("Emitting reauth")
        _ = await connectionService.sendEventDM(to: discordUserId, request: request)
    }

    /// `awaitingDelivery` means the blocked campaigns are fully claimed, so the
    /// missing link stops delivery rather than earning. The DM says so.
    public func emitPrioritisedGameNeedsLinking(
        gameName: String,
        gameId: String?,
        accountId: String?,
        minerDisplayName: String?,
        discordUserId: String?,
        priorityGames: [String],
        awaitingDelivery: Bool = false
    ) async {
        guard let discordUserId = await recipient(accountId: accountId, event: .accountLinking, discordUserId: discordUserId) else { return }
        let key = gameName.lowercased()
        guard !isRecentlyNotified(key: "\(discordUserId)|\(key)", map: &lastLinkWarning, cooldown: linkWarningCooldown) else { return }

        let issueKind: SwiftBotIssueKind = awaitingDelivery
            ? .accountLinkDeliveryPending
            : .accountLinkRequired

        let request = SwiftBotDMRequest(
            messageType: .prioritisedGameNeedsLinking,
            debug: false,
            twitchUsername: nil,
            priorityGames: priorityGames,
            affectedGame: gameName,
            accountId: accountId,
            minerDisplayName: minerDisplayName,
            affectedGameId: gameId,
            eventId: "linkWarning:\(key):\(bucket(for: linkWarningCooldown))",
            portalURL: portal?.campaigns,
            portalDestination: portal.map { _ in SwiftBotPortalDestination.campaigns.rawValue },
            issueKind: issueKind.rawValue,
            helpURL: SwiftMinerHelpLink.url(for: issueKind)
        )

        dmEventLogger.info("Emitting prioritisedGameNeedsLinking game=\(gameName)")
        _ = await connectionService.sendEventDM(to: discordUserId, request: request)
    }

    public func emitWelcomeBack(
        accountId: String,
        discordUserId: String?,
        twitchUsername: String?,
        priorityGames: [String]
    ) async {
        guard let discordUserId = await recipient(accountId: accountId, event: nil, discordUserId: discordUserId) else { return }
        guard !isRecentlyNotified(key: accountId, map: &lastWelcomeBack, cooldown: welcomeBackCooldown) else { return }

        let request = SwiftBotDMRequest(
            messageType: .welcomeBack,
            debug: false,
            twitchUsername: twitchUsername,
            priorityGames: priorityGames,
            eventId: "welcomeBack:\(accountId):\(bucket(for: welcomeBackCooldown))",
            portalURL: portal?.miner(accountId: accountId) ?? portal?.dashboard,
            portalDestination: portal.map { _ in SwiftBotPortalDestination.miner.rawValue }
        )

        dmEventLogger.info("Emitting welcomeBack")
        _ = await connectionService.sendEventDM(to: discordUserId, request: request)
    }

    public func emitCampaignDetected(
        campaignId: String,
        campaignName: String,
        gameName: String,
        gameId: String?,
        gameArtworkURL: String?,
        accountId: String?,
        minerDisplayName: String?,
        discordUserId: String?,
        priorityGames: [String]
    ) async {
        guard let discordUserId = await recipient(accountId: accountId, event: .campaignDetected, discordUserId: discordUserId) else { return }
        guard detectedCampaignIds.insert("\(discordUserId)|\(campaignId)").inserted else { return }

        let request = SwiftBotDMRequest(
            messageType: .campaignDetected,
            debug: false,
            twitchUsername: nil,
            priorityGames: priorityGames,
            affectedGame: gameName,
            campaignName: campaignName,
            gameArtworkURL: gameArtworkURL,
            accountId: accountId,
            minerDisplayName: minerDisplayName,
            affectedGameId: gameId,
            eventId: "campaignDetected:\(campaignId)",
            portalURL: portal?.campaign(id: campaignId) ?? portal?.campaigns,
            portalDestination: portal.map { _ in SwiftBotPortalDestination.campaign.rawValue },
            campaignId: campaignId
        )

        dmEventLogger.info("Emitting campaignDetected campaign=\(campaignName)")
        _ = await connectionService.sendEventDM(to: discordUserId, request: request)
    }

    public func emitAccountActionRequired(
        accountId: String,
        reason: String,
        discordUserId: String?,
        twitchUsername: String?,
        priorityGames: [String],
        issueKind: SwiftBotIssueKind = .unknown,
        campaignId: String? = nil
    ) async {
        guard let discordUserId = await recipient(accountId: accountId, event: .signInRequired, discordUserId: discordUserId) else { return }
        guard !isRecentlyNotified(key: accountId, map: &lastAccountActionRequired, cooldown: accountActionCooldown) else { return }

        let request = SwiftBotDMRequest(
            messageType: .accountActionRequired,
            debug: false,
            twitchUsername: twitchUsername,
            priorityGames: priorityGames,
            recoveryReason: reason,
            eventId: "accountAction:\(accountId):\(stableHash(reason)):\(bucket(for: accountActionCooldown))",
            portalURL: campaignId.flatMap { portal?.campaign(id: $0) } ?? portal?.miner(accountId: accountId) ?? portal?.dashboard,
            portalDestination: portal.map { _ in
                campaignId == nil
                    ? SwiftBotPortalDestination.miner.rawValue
                    : SwiftBotPortalDestination.campaign.rawValue
            },
            issueKind: issueKind.rawValue,
            campaignId: campaignId,
            helpURL: SwiftMinerHelpLink.url(for: issueKind)
        )

        dmEventLogger.info("Emitting accountActionRequired reason=\(reason)")
        _ = await connectionService.sendEventDM(to: discordUserId, request: request)
    }

    /// Tells the host's operator about a Twitch problem that affects SwiftMiner itself
    /// rather than one account: a query Twitch stopped answering, a retired persisted hash,
    /// or a Twitch outage that outlasts ordinary hiccups. Sent as an account-action DM,
    /// which SwiftBot already renders, with `reason` as the explanation.
    ///
    /// `key` identifies the problem (for example `compatibility:ViewerDropsDashboard`), so
    /// the same problem is DMed once per cooldown however many miners hit it.
    public func emitOperatorAlert(
        key: String,
        reason: String,
        operatorAccountId: String?,
        discordUserId: String?,
        twitchUsername: String?
    ) async {
        guard let discordUserId = await recipient(accountId: operatorAccountId, event: nil, discordUserId: discordUserId) else { return }
        guard !isRecentlyNotified(
            key: "\(discordUserId)|\(key)",
            map: &lastOperatorAlert,
            cooldown: Self.operatorAlertCooldown
        ) else { return }

        let request = SwiftBotDMRequest(
            messageType: .accountActionRequired,
            debug: false,
            twitchUsername: twitchUsername,
            priorityGames: [],
            recoveryReason: reason,
            eventId: "operatorAlert:\(stableHash(key)):\(bucket(for: Self.operatorAlertCooldown))",
            portalURL: portal?.dashboard,
            portalDestination: portal.map { _ in SwiftBotPortalDestination.miner.rawValue },
            issueKind: SwiftBotIssueKind.unknown.rawValue,
            campaignId: nil,
            helpURL: nil
        )

        dmEventLogger.info("Emitting operator alert key=\(key)")
        _ = await connectionService.sendEventDM(to: discordUserId, request: request)
    }

    // MARK: - Delivery

    /// The Discord user to DM, or nil when there is no owner or the owner
    /// turned this event off.
    private func recipient(accountId: String?, event: MinerNotificationEvent?, discordUserId: String?) async -> String? {
        guard let discordUserId else { return nil }
        if let filter, !(await filter(accountId, event)) { return nil }
        return discordUserId
    }

    // MARK: - Dedup Helpers

    private func isRecentlyNotified(key: String, map: inout [String: Date], cooldown: TimeInterval) -> Bool {
        if let last = map[key], Date().timeIntervalSince(last) < cooldown {
            return true
        }
        map[key] = Date()
        return false
    }

    /// Time bucket index for the current cooldown window. Matches across SwiftMiner
    /// restarts so SwiftBot can dedupe events that fire again within the same window.
    private func bucket(for cooldown: TimeInterval) -> Int {
        Int(Date().timeIntervalSince1970 / cooldown)
    }

    /// Stable, process-independent hash for embedding free-form strings (e.g. recovery
    /// reasons) inside an `eventId`. FNV-1a 32-bit, hex-encoded.
    private func stableHash(_ string: String) -> String {
        var hash: UInt32 = 0x811c9dc5
        for byte in string.utf8 {
            hash ^= UInt32(byte)
            hash = hash &* 0x01000193
        }
        return String(hash, radix: 16)
    }
}

/// Decides when Twitch server errors have gone on long enough to be worth a DM.
///
/// Twitch answers `service error` for a minute or two most days, and a DM for each would
/// teach the operator to ignore them. An outage counts once failures for an operation have
/// continued for `alertAfter`, where a quiet spell of `resetAfter` starts the clock again.
public struct TwitchOutageTracker: Sendable {
    public static let alertAfter: TimeInterval = 15 * 60
    public static let resetAfter: TimeInterval = 10 * 60

    private var firstFailure: [String: Date] = [:]
    private var lastFailure: [String: Date] = [:]

    public init() {}

    /// Records a server error for `operation`. Returns how long the outage has lasted
    /// once that is at least `alertAfter`, otherwise nil.
    public mutating func recordFailure(operation: String, at now: Date = Date()) -> TimeInterval? {
        if let last = lastFailure[operation], now.timeIntervalSince(last) < Self.resetAfter {
            // Still the same outage.
        } else {
            firstFailure[operation] = now
        }
        lastFailure[operation] = now
        let duration = now.timeIntervalSince(firstFailure[operation] ?? now)
        return duration >= Self.alertAfter ? duration : nil
    }
}

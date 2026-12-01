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

    /// Decides, per account and event, whether a DM and/or an ntfy push goes
    /// out. Nil keeps the original behaviour: a DM whenever there is a
    /// Discord owner. `event` is nil for courtesy messages (welcome back) that
    /// have no user toggle and are never pushed to ntfy.
    public typealias NotificationRouter = @Sendable (_ accountId: String?, _ event: MinerNotificationEvent?) async -> MinerNotificationRouting
    private var router: NotificationRouter?
    private let ntfy: NtfyClient

    // MARK: - Dedup State (lightweight, event-side only)

    /// Campaign IDs we've already notified for (session-scoped). Campaigns stay completed.
    private var notifiedCampaignIds: Set<String> = []

    /// Campaign IDs we've already announced as newly detected (session-scoped).
    private var detectedCampaignIds: Set<String> = []

    /// Account IDs → last auth-failure notification time
    private var lastAuthFailure: [String: Date] = [:]

    /// Game names (lowercased) → last link-warning notification time
    private var lastLinkWarning: [String: Date] = [:]

    /// Account IDs → last welcome-back notification time
    private var lastWelcomeBack: [String: Date] = [:]

    /// Account IDs → last manual-attention notification time
    private var lastAccountActionRequired: [String: Date] = [:]

    // MARK: - Dedup Windows

    private let authFailureCooldown: TimeInterval = 300   // 5 min
    private let linkWarningCooldown: TimeInterval = 3600  // 1 hour
    private let welcomeBackCooldown: TimeInterval = 3600  // 1 hour
    private let accountActionCooldown: TimeInterval = 3600 // 1 hour

    // MARK: - Init

    public init(connectionService: any SwiftBotConnectionService, portalBase: String? = nil, ntfy: NtfyClient = NtfyClient()) {
        self.connectionService = connectionService
        self.portal = SwiftMinerPortalLink(base: portalBase)
        self.ntfy = ntfy
    }

    public func setNotificationRouter(_ router: NotificationRouter?) {
        self.router = router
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
        let routing = await route(accountId: accountId, event: .campaignClaimed, discordUserId: discordUserId)
        guard routing != .none else { return }
        guard !notifiedCampaignIds.contains(campaignId) else { return }
        notifiedCampaignIds.insert(campaignId)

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

        let push = NtfyMessage(
            title: "\(gameName ?? "Campaign") complete",
            body: [minerDisplayName, "All rewards claimed for \(campaignName)."].compactMap { $0 }.joined(separator: ": "),
            tags: ["tada"],
            click: portal?.drops
        )
        dmEventLogger.info("Emitting campaignCompleted campaign=\(campaignName)")
        await deliver(request, push, to: discordUserId, routing: routing)
    }

    public func emitReauthRequired(
        accountId: String,
        discordUserId: String?,
        twitchUsername: String?,
        priorityGames: [String]
    ) async {
        let routing = await route(accountId: accountId, event: .signInRequired, discordUserId: discordUserId)
        guard routing != .none else { return }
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

        let push = NtfyMessage(
            title: "Sign in to Twitch again",
            body: "\(twitchUsername ?? "Your miner") stopped mining because its Twitch sign-in expired.",
            priority: .high,
            tags: ["warning"],
            click: portal?.accountConnection
        )
        dmEventLogger.info("Emitting reauth")
        await deliver(request, push, to: discordUserId, routing: routing)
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
        let routing = await route(accountId: accountId, event: .accountLinking, discordUserId: discordUserId)
        guard routing != .none else { return }
        let key = gameName.lowercased()
        guard !isRecentlyNotified(key: key, map: &lastLinkWarning, cooldown: linkWarningCooldown) else { return }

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

        let push = NtfyMessage(
            title: "Link your \(gameName) account",
            body: awaitingDelivery
                ? "Rewards for \(gameName) are claimed but can't be delivered until the game account is linked on Twitch."
                : "\(gameName) drops can't be earned until the game account is linked on Twitch.",
            priority: .high,
            tags: ["link"],
            click: portal?.campaigns
        )
        dmEventLogger.info("Emitting prioritisedGameNeedsLinking game=\(gameName)")
        await deliver(request, push, to: discordUserId, routing: routing)
    }

    public func emitWelcomeBack(
        accountId: String,
        discordUserId: String?,
        twitchUsername: String?,
        priorityGames: [String]
    ) async {
        let routing = await route(accountId: accountId, event: nil, discordUserId: discordUserId)
        guard routing != .none else { return }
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
        await deliver(request, nil, to: discordUserId, routing: routing)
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
        let routing = await route(accountId: accountId, event: .campaignDetected, discordUserId: discordUserId)
        guard routing != .none else { return }
        guard !detectedCampaignIds.contains(campaignId) else { return }
        detectedCampaignIds.insert(campaignId)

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

        let push = NtfyMessage(
            title: "New \(gameName) campaign",
            body: "\(campaignName) is live.",
            tags: ["sparkles"],
            click: portal?.campaign(id: campaignId) ?? portal?.campaigns
        )
        dmEventLogger.info("Emitting campaignDetected campaign=\(campaignName)")
        await deliver(request, push, to: discordUserId, routing: routing)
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
        let routing = await route(accountId: accountId, event: .signInRequired, discordUserId: discordUserId)
        guard routing != .none else { return }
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

        let push = NtfyMessage(
            title: "\(twitchUsername ?? "Your miner") needs attention",
            body: reason,
            priority: .high,
            tags: ["warning"],
            click: campaignId.flatMap { portal?.campaign(id: $0) } ?? portal?.miner(accountId: accountId) ?? portal?.dashboard
        )
        dmEventLogger.info("Emitting accountActionRequired reason=\(reason)")
        await deliver(request, push, to: discordUserId, routing: routing)
    }

    // MARK: - Delivery

    /// What to send, with Discord dropped when there is no owner to DM.
    private func route(accountId: String?, event: MinerNotificationEvent?, discordUserId: String?) async -> MinerNotificationRouting {
        var routing = await router?(accountId, event) ?? .discordOnly
        if discordUserId == nil { routing.discord = false }
        if event == nil { routing.ntfy = nil }
        return routing
    }

    private func deliver(
        _ request: SwiftBotDMRequest,
        _ push: NtfyMessage?,
        to discordUserId: String?,
        routing: MinerNotificationRouting
    ) async {
        if routing.discord, let discordUserId {
            _ = await connectionService.sendEventDM(to: discordUserId, request: request)
        }
        if let destination = routing.ntfy, let push {
            do {
                try await ntfy.send(push, to: destination)
            } catch {
                dmEventLogger.error("ntfy delivery failed: \(String(describing: error), privacy: .public)")
            }
        }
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

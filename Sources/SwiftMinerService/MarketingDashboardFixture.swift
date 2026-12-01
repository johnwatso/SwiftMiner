#if DEBUG
import Foundation
import SwiftMinerCore

/// Reproducible, privacy-safe data for web dashboard captures.
///
/// The app's `MarketingScreenshotFixture` substitutes the fleet inside SwiftUI
/// views and never reaches this target, so the dashboard would otherwise render
/// the operator's real accounts — the exact thing the app-side fixture exists to
/// avoid. This is the same idea one layer down: the routes, the page and the
/// client script are the shipping ones, and only the projection they render is
/// invented.
///
/// It deliberately presents the **member** view. An operator session lands on
/// the all-miners overview, which is a fleet management screen; the picture the
/// landing page wants is what a person sees about their own miner.
///
/// Enabled by the same `SWIFTMINER_MARKETING_SCREENSHOTS=1` as the app, so one
/// launch produces both sets of captures.
enum MarketingDashboardFixture {
    static var isEnabled: Bool {
        ProcessInfo.processInfo.environment["SWIFTMINER_MARKETING_SCREENSHOTS"] == "1"
    }

    /// Adds games whose accounts aren't linked on Twitch, for previewing the
    /// link-warning banner. Off for marketing captures.
    static var showsUnlinkedGame: Bool {
        ProcessInfo.processInfo.environment["SWIFTMINER_FIXTURE_UNLINKED"] == "1"
    }

    static let unlinkedWarnings = [
        WebLinkWarning(gameKey: "marketing-marvel-rivals", gameName: "Marvel Rivals", campaignIds: ["marketing-rivals-s5"], awaitingDelivery: false),
        WebLinkWarning(gameKey: "marketing-overwatch", gameName: "Overwatch 2", campaignIds: ["marketing-ow-twitch"], awaitingDelivery: true),
    ]

    /// Notification settings for the example miner, kept in memory so the
    /// dashboard's settings window works without touching real preferences.
    static let notifications = FixtureNotificationProvider()

    /// Kept in step with `MarketingScreenshotFixture` in the app target by hand.
    /// The two cannot share a constant — the app depends on this library, not
    /// the other way round — and one name is a small enough surface to duplicate
    /// rather than push a marketing detail down into SwiftMinerCore.
    static let username = "quietcomet"
    static let discordHandle = "quietcomet.drops"
    static let sharedPriorityOwnerHandle = "Pixelpanda"
    static let accountId = "marketing-account-0"
    static let discordUserId = "100000000000000001"

    /// Portrait bytes, read from the app bundle that hosts this service. The
    /// PNGs are Debug-only resources, so this is nil whenever they were stripped
    /// and the dashboard falls back to its own placeholder.
    static let avatarPNG: Data? = {
        guard let url = Bundle.main.url(forResource: "DebugAvatarAnimeGirl", withExtension: "png") else {
            return nil
        }
        return try? Data(contentsOf: url)
    }()

    static let avatarPath = "/app/debug-avatar.png"

    /// Prepended to the dashboard script only while the fixture is on. The
    /// avatar guard reads this global; where it is undeclared the guard behaves
    /// exactly as it always has.
    static var scriptPrelude: String {
        "var MARKETING_PORTRAIT = \"\(avatarPath)\";\n"
    }

    /// The game the example miner is watching. Named here because the campaign,
    /// the completed drops and the box-art lookup all have to agree on it.
    static let activeGame = "THE FINALS"
    static let activeCampaignName = "DEEP SIGNAL EVENT"

    /// A session for capture. Reaching the dashboard normally means completing
    /// a Discord or Twitch sign-in, which a screenshot pass should not have to
    /// do — and must not do against someone's real account. Presented as a
    /// Discord principal because that is the route a member arrives by, and it
    /// is what keeps the operator chrome off the page.
    static func session() -> WebSessionRecord {
        WebSessionRecord(
            id: "marketing-screenshot-session",
            principalType: "discord",
            principalId: discordUserId,
            csrfToken: "marketing-screenshot-csrf",
            expiresAt: Date().addingTimeInterval(3600).timeIntervalSince1970
        )
    }

    /// - Parameter shared: the operator's real pinned games and their artwork,
    ///   so the queue shown here matches the app on the same page. Falls back to
    ///   naming the games without art rather than inventing URLs that 404.
    static func projection(
        shared: (games: [String], artwork: [String: String]) = ([], [:])
    ) -> DiscordUserProjection {
        let now = Date()
        let artwork = shared.artwork
        func art(_ game: String) -> String? { artwork[game.lowercased()] }
        return DiscordUserProjection(
            discordUserId: discordUserId,
            state: .active,
            account: DiscordUserProjection.Account(
                twitchAccountId: accountId,
                username: username,
                nickname: nil,
                profileImageURL: URL(string: avatarPath),
                discordProfileImageURL: URL(string: avatarPath),
                prefersDiscordProfileImage: false
            ),
            activeCampaign: DiscordUserProjection.ActiveCampaign(
                campaignId: "marketing-the-finals",
                game: activeGame,
                progress: DiscordUserProjection.Progress(current: 133, required: 180, unit: "minutes", pct: 74),
                endsAt: now.addingTimeInterval(5 * 24 * 60 * 60),
                boxArtURL: art(activeGame),
                currentChannelName: nil,
                currentChannelId: nil
            ),
            recentCompletedCampaigns: [
                DiscordUserProjection.RecentCampaign(
                    campaignId: "marketing-arc-raiders",
                    campaignName: "Live Update 1.42.0",
                    game: "ARC Raiders",
                    completedAt: now.addingTimeInterval(-6 * 60 * 60),
                    claimedDrops: 2,
                    totalDrops: 2,
                    boxArtURL: art("ARC Raiders")
                ),
                DiscordUserProjection.RecentCampaign(
                    campaignId: "marketing-halo",
                    campaignName: "Forge Showcase",
                    game: "Halo Infinite",
                    completedAt: now.addingTimeInterval(-30 * 60 * 60),
                    claimedDrops: 2,
                    totalDrops: 2,
                    boxArtURL: art("Halo Infinite")
                )
            ],
            dropsClaimedThisWeek: 11,
            issues: [],
            dmState: DiscordDMState(),
            priorityGames: shared.games,
            priorityGameArtwork: artwork,
            personalPriorityGames: [],
            includesGlobalPriorityGames: true,
            prioritySource: "global",
            excludedGames: [],
            configuredMinerCount: 5,
            sharedPriorityOwner: DiscordUserProjection.PriorityOwner(
                handle: sharedPriorityOwnerHandle,
                source: .discord
            ),
            diagnostics: nil
        )
    }
}
actor FixtureNotificationProvider: WebNotificationProvider {
    private var preferences = MinerNotificationPreferences()
    private var suppressions: [LinkWarningSuppression] = []

    private func check(_ accountId: String) throws(WebNotificationError) {
        guard accountId == MarketingDashboardFixture.accountId else { throw .minerNotFound }
    }

    func notificationSettings(accountId: String) async throws(WebNotificationError) -> WebNotificationSettings {
        try check(accountId)
        return WebNotificationSettings(preferences: preferences, discordAvailable: true)
    }

    func updateNotificationSettings(accountId: String, _ update: WebNotificationSettingsUpdate) async throws(WebNotificationError) -> WebNotificationSettings {
        try check(accountId)
        if let value = update.events?.campaignClaimed { preferences.campaignClaimed = value }
        if let value = update.events?.accountLinking { preferences.accountLinking = value }
        if let value = update.events?.campaignDetected { preferences.campaignDetected = value }
        return WebNotificationSettings(preferences: preferences, discordAvailable: true)
    }

    private var current: [WebLinkWarning] {
        MarketingDashboardFixture.showsUnlinkedGame ? MarketingDashboardFixture.unlinkedWarnings : []
    }

    func linkWarnings(accountId: String) async throws(WebNotificationError) -> WebLinkWarnings {
        try check(accountId)
        return WebLinkWarnings.resolve(current: current, stored: suppressions, now: Date())
    }

    func suppressLinkWarning(accountId: String, _ request: WebLinkWarningSuppressRequest) async throws(WebNotificationError) -> WebLinkWarnings {
        try check(accountId)
        guard let warning = current.first(where: { $0.gameKey == request.gameKey }) else { throw .warningNotFound }
        let now = Date()
        suppressions.removeAll { $0.gameKey == warning.gameKey }
        suppressions.append(LinkWarningSuppression(
            gameKey: warning.gameKey,
            gameName: warning.gameName,
            kind: request.kind,
            until: request.kind == .remindLater ? now.addingTimeInterval(LinkWarningSuppression.remindLaterInterval) : nil,
            campaignIds: request.kind == .campaign ? warning.campaignIds : [],
            createdAt: now
        ))
        return WebLinkWarnings.resolve(current: current, stored: suppressions, now: now)
    }

    func restoreLinkWarnings(accountId: String, gameKey: String?) async throws(WebNotificationError) -> WebLinkWarnings {
        try check(accountId)
        if let gameKey { suppressions.removeAll { $0.gameKey == gameKey } } else { suppressions = [] }
        return WebLinkWarnings.resolve(current: current, stored: suppressions, now: Date())
    }
}
#endif

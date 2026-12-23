import Foundation
import SwiftMinerCore
import SwiftMinerService

extension HostSessionRenewalStatus.State {
    var isRenewing: Bool {
        if case .renewing = self { return true }
        return false
    }

    var recoverySymbol: String { isRenewing ? "arrow.triangle.2.circlepath" : "clock" }

    var recoveryTitle: String { isRenewing ? "Renewing Twitch session" : "Waiting to retry Twitch" }
}

/// Shared rules for "this miner has something the user should look at."
/// Used by the sidebar's Miners-tab badge, the per-miner source list dot,
/// and the miner pane's PENDING section.
@MainActor
enum MinerAttention {
    /// True when the miner has at least one non-muted pending item:
    /// blocked account/auth state, account-link reminder, or a sub-gated campaign.
    static func hasPendingAttention(
        for miner: MinerManager.ManagedMiner,
        settings: Settings
    ) -> Bool {
#if DEBUG
        if miner.debugAttention != nil { return true }
#endif

        if miner.status == .blockedAccountNotLinked || miner.needsAuth {
            return true
        }
        if miner.status == .error && hostRecovery(for: miner) == nil {
            return true
        }

        // Campaign-derived reminders wait for a live fetch. The launch-time disk
        // seed exists to fill the UI, not to nag: a day-old cache could ask the
        // user to link a game they already linked, or sub to a finished campaign.
        // Auth and blocked states above are miner state, not campaign state, so
        // they still surface immediately.
        guard !miner.campaignsAreProvisional else { return false }

        if accountLinkReminderCampaign(for: miner, settings: settings) != nil { return true }
        if subscriptionReminderCampaign(for: miner, settings: settings) != nil { return true }

        #if DEBUG
        if ProcessInfo.processInfo.environment["SWIFTMINER_FAKE_PENDING"] == "1" {
            // Mirror the fake item identifiers used by MinersOverviewView's
            // debugFakePendingItems(for:) so the badge respects mute state.
            let fakeLinkMuted = settings.isIgnoringAccountLinkWarnings(
                for: miner.accountId,
                gameId: "debug-fake-link-game"
            )
            let fakeSubMuted = settings.isIgnoringSubscriptionRequiredWarnings(
                for: miner.accountId,
                campaignId: "debug-fake-campaign"
            )
            if !fakeLinkMuted || !fakeSubMuted {
                return true
            }
        }
        #endif

        return false
    }

    /// Number of miners with at least one non-muted pending item.
    static func attentionCount(
        miners: [MinerManager.ManagedMiner],
        settings: Settings
    ) -> Int {
        miners.filter { hasPendingAttention(for: $0, settings: settings) }.count
    }

    static func hostRecovery(
        for miner: MinerManager.ManagedMiner, now: Date = Date()
    ) -> HostSessionRenewalStatus.State? {
        guard miner.status == .error, miner.integrityRetryAt != nil else { return nil }
        let state = HostSessionRenewalStatus.shared.state
        guard MinerAttentionIssue.hostRenewalIsStillWorking(state, for: miner, now: now) else { return nil }
        return state.isRenewing ? state : .idle
    }

    /// Marker written once for each failed batch by `MinerEngine.recordApprovedChannelProbeBatch`.
    static let approvedChannelProbeFailureMarker = "Approved-channel liveness batch failed"
    static let approvedChannelProbeRecoveryMarker = "Approved-channel liveness checks are working again"
    /// How many failed batches within the window count as the query being broken rather than
    /// one unlucky scan, and how far back to look. The engine probes approved channels every
    /// 60 seconds while waiting, so a genuine outage clears this quickly and a one-off does not.
    static let approvedChannelProbeFailureThreshold = 3
    static let approvedChannelProbeFailureWindow: TimeInterval = 30 * 60

    /// Describes a run of failed approved-channel liveness checks for this miner, if the
    /// recent event log holds enough of them to mean the query itself is broken.
    static func approvedChannelProbeFailure(
        for miner: MinerManager.ManagedMiner,
        events: [EventEntry],
        now: Date = Date()
    ) -> String? {
        let cutoff = now.addingTimeInterval(-approvedChannelProbeFailureWindow)
        let latestRecovery = events
            .filter { event in
                event.minerId == miner.id
                    && event.timestamp >= cutoff
                    && event.message.contains(approvedChannelProbeRecoveryMarker)
            }
            .map(\.timestamp)
            .max()
        let failures = events.filter { event in
            event.minerId == miner.id
                && event.timestamp >= cutoff
                && event.timestamp > (latestRecovery ?? .distantPast)
                && event.message.contains(approvedChannelProbeFailureMarker)
        }
        guard failures.count >= approvedChannelProbeFailureThreshold else { return nil }
        return "SwiftMiner could not check restricted channels — \(failures.count) scan batches failed in the last 30 minutes."
    }

    /// The first non-muted account-link blocker, if any. Shared with the
    /// attention panel so a badge always has a matching explanation and next step.
    ///
    /// A fully-claimed campaign still counts. Claiming on Twitch is not the same
    /// as the publisher delivering the reward in-game, and that delivery is what
    /// the missing account link blocks — so the reminder stands either way. The
    /// Pending list applies the same rule; the two must not disagree about
    /// whether a miner needs attention.
    static func accountLinkReminderCampaign(
        for miner: MinerManager.ManagedMiner,
        settings: Settings
    ) -> Campaign? {
        guard !miner.campaignsAreProvisional else { return nil }

        let priorityKeys = Set(
            settings.priorityGames(forAccountId: miner.accountId)
                .map(normalizedGameKey)
                .filter { !$0.isEmpty }
        )
        guard !priorityKeys.isEmpty else { return nil }

        let blockers = miner.allCampaigns.filter { campaign in
            // Deliberately not `activityStatus(for:) == .requiresLink`: that status
            // resolves to `.watching` for the current campaign, which suppressed the
            // badge for exactly the campaign the miner is mining right now.
            guard campaign.isTimeActive,
                  campaign.status != .disabled,
                  miner.needsAccountLink(campaign),
                  priorityKeys.contains(normalizedGameKey(campaign.game.name))
                    || priorityKeys.contains(normalizedGameKey(campaign.game.id)) else {
                return false
            }
            return !settings.isIgnoringAccountLinkWarnings(
                for: miner.accountId,
                gameId: warningGameId(for: campaign)
            )
        }

        // Rewards still to earn outrank rewards merely awaiting delivery, so a
        // miner with both gets the more urgent of the two messages.
        return blockers.first { !$0.isFullyComplete } ?? blockers.first
    }

    /// Campaigns to mention because only a paid Twitch sub can earn what's left, muted or not.
    ///
    /// Held to the engine's rule for what this miner may mine: the game is linked or prioritised,
    /// not excluded, and badge or emote campaigns count only while mining those is on. Twitch
    /// lists every paid campaign to every account, so without this the Pending list fills with
    /// games the miner has nothing to do with.
    static func subscriptionCampaigns(
        for miner: MinerManager.ManagedMiner,
        settings: Settings
    ) -> [Campaign] {
        guard !miner.campaignsAreProvisional else { return [] }

        let prioritised = PriorityGameMatcher(settings.priorityGames(forAccountId: miner.accountId))
        let excluded = PriorityGameMatcher(settings.excludedGames(forAccountId: miner.accountId))
        // Twitch links a game account, not a campaign, so one linked campaign covers its game.
        let linkedGames = Set(
            miner.allCampaigns
                .filter(\.isAccountConnected)
                .flatMap { [normalizedGameKey($0.game.id), normalizedGameKey($0.game.name)] }
                .filter { !$0.isEmpty }
        )

        return miner.allCampaigns.filter { campaign in
            let game = campaign.game
            guard campaign.isTimeActive,
                  campaign.status != .disabled,
                  linkedGames.contains(normalizedGameKey(game.id))
                    || linkedGames.contains(normalizedGameKey(game.name))
                    || prioritised.matches(gameId: game.id, gameName: game.name),
                  !excluded.matches(gameId: game.id, gameName: game.name),
                  settings.enableBadgesEmotes || !campaign.forDisplay.hasOnlyBadgesOrEmotes else {
                return false
            }
            return campaign.activityStatus(for: miner) == .requiresSubscription
        }
    }

    /// The first non-muted subscription blocker.
    static func subscriptionReminderCampaign(
        for miner: MinerManager.ManagedMiner,
        settings: Settings
    ) -> Campaign? {
        subscriptionCampaigns(for: miner, settings: settings).first { campaign in
            !settings.isIgnoringSubscriptionRequiredWarnings(
                for: miner.accountId,
                campaignId: campaign.id
            )
        }?.forDisplay
    }

    static func warningGameId(for campaign: Campaign) -> String {
        let id = campaign.game.id.trimmingCharacters(in: .whitespacesAndNewlines)
        if !id.isEmpty { return id }
        return normalizedGameKey(campaign.game.name)
    }

    private static func normalizedGameKey(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

/// A concise explanation of a miner problem, plus the one next step SwiftMiner recommends.
/// This keeps the miner tab actionable without requiring people to interpret raw event logs.
@MainActor
struct MinerAttentionIssue: Equatable {
    enum Action: Equatable {
        case reconnect
        case restart
        case openTwitchDrops

        var title: String {
            switch self {
            case .reconnect: return "Reconnect Twitch"
            case .restart: return "Restart Miner"
            case .openTwitchDrops: return "Open Twitch Drops"
            }
        }

        /// Shares the Pending list's symbols so the same act carries the same icon
        /// whether it is offered by the banner or by the row below it.
        var systemImage: String {
            switch self {
            case .reconnect: return "person.badge.key"
            case .restart: return "arrow.clockwise"
            case .openTwitchDrops: return "arrow.up.right.square"
            }
        }
    }

    /// The mute that silences this issue, for the ones the user is allowed to turn off.
    ///
    /// Only the two campaign reminders have one. A miner that needs re-authentication, has a
    /// stopped worker, or has stalled is describing something SwiftMiner cannot work around, and
    /// hiding that would hide the reason the miner is not earning — which is the whole point of
    /// the banner. These map onto the same per-account mutes the Pending list uses, so silencing
    /// an issue here and silencing it there are the same act, and it stays undoable from Pending.
    enum Dismissal: Equatable {
        case accountLink(gameId: String, gameName: String)
        case subscriptionRequired(campaignId: String)
    }

    let title: String
    let detail: String
    let recommendation: String
    let action: Action?
    var dismissal: Dismissal?
    var isAutomaticRecovery = false

    /// The blocking campaign is fully claimed, so the missing link only stops
    /// delivery. Mirrors `PrioritisedLinkIssue.awaitingDelivery`.
    var awaitingDelivery: Bool = false

    /// Which flavour of link problem this is, matching what the banner says.
    var linkIssueKind: SwiftBotIssueKind {
        awaitingDelivery ? .accountLinkDeliveryPending : .accountLinkRequired
    }

    func dmRequest(
        miner: MinerManager.ManagedMiner,
        priorityGames: [String],
        portal: SwiftMinerPortalLink? = nil
    ) -> SwiftBotDMRequest {
        if case let .accountLink(gameId, gameName) = dismissal {
            return SwiftBotDMRequest(
                messageType: .prioritisedGameNeedsLinking,
                debug: false,
                twitchUsername: miner.username,
                priorityGames: priorityGames,
                affectedGame: gameName,
                accountId: miner.accountId,
                minerDisplayName: miner.displayName,
                affectedGameId: gameId,
                portalURL: portal?.miner(accountId: miner.accountId) ?? portal?.dashboard,
                portalDestination: portal.map { _ in SwiftBotPortalDestination.miner.rawValue },
                issueKind: linkIssueKind.rawValue,
                helpURL: SwiftMinerHelpLink.url(for: linkIssueKind)
            )
        }

        if action == .reconnect {
            return SwiftBotDMRequest(
                messageType: .reauth,
                debug: false,
                twitchUsername: miner.username,
                priorityGames: priorityGames,
                accountId: miner.accountId,
                minerDisplayName: miner.displayName,
                recoveryReason: detail,
                portalURL: portal?.accountConnection,
                portalDestination: portal.map { _ in SwiftBotPortalDestination.accountConnection.rawValue },
                issueKind: SwiftBotIssueKind.connectionExpired.rawValue,
                helpURL: SwiftMinerHelpLink.url(for: .connectionExpired)
            )
        }

        return SwiftBotDMRequest(
            messageType: .accountActionRequired,
            debug: false,
            twitchUsername: miner.username,
            priorityGames: priorityGames,
            accountId: miner.accountId,
            minerDisplayName: miner.displayName,
            recoveryReason: detail,
            portalURL: portal?.miner(accountId: miner.accountId) ?? portal?.dashboard,
            portalDestination: portal.map { _ in SwiftBotPortalDestination.miner.rawValue }
        )
    }

    static func sessionRecovery(for hostRenewal: HostSessionRenewalStatus.State) -> MinerAttentionIssue {
        let renewing = hostRenewal.isRenewing
        return MinerAttentionIssue(
            title: renewing ? "Renewing Twitch's security check" : "Waiting to retry Twitch",
            detail: renewing
                ? "Campaigns will refresh as soon as the check succeeds."
                : "Twitch rejected the last security check. This miner will retry automatically.",
            recommendation: "No action needed.",
            action: nil,
            isAutomaticRecovery: true
        )
    }

    /// Give automatic recovery a bounded window, even if the browser stops responding.
    static func hostRenewalIsStillWorking(
        _ renewal: HostSessionRenewalStatus.State,
        for miner: MinerManager.ManagedMiner,
        now: Date
    ) -> Bool {
        guard miner.isOperator, miner.isRunning, !miner.needsAuth, !miner.isStalled,
              now.timeIntervalSince(miner.statusChangedAt) < hostRenewalGracePeriod else { return false }
        if let retryAt = miner.integrityRetryAt, retryAt <= now { return false }
        switch renewal {
        case .failed(let failedAt) where failedAt >= miner.statusChangedAt:
            return false
        case .renewing, .failed, .idle:
            return true
        }
    }

    /// How long the Host's card waits for the automatic renewal before offering Reconnect when
    /// no renewal has been seen: renewals after a rejection are spaced two minutes apart.
    static let hostRenewalGracePeriod: TimeInterval = 5 * 60

    /// `usesLegacyAndroidSignIn` withholds Reconnect where it would replace a working Android
    /// session, which Twitch no longer issues. A miner that Twitch has already signed out
    /// (`needsAuth`) keeps it: that session is gone either way.
    static func resolve(
        miner: MinerManager.ManagedMiner,
        events: [EventEntry],
        usesLegacyAndroidSignIn: Bool = false,
        hostRenewal: HostSessionRenewalStatus.State = .idle,
        now: Date = Date()
    ) -> MinerAttentionIssue? {
#if DEBUG
        if let attention = miner.debugAttention {
            switch attention {
            case .accountLink(let gameName):
                return MinerAttentionIssue(
                    title: "Link \(gameName) to Twitch",
                    detail: "This is a Developer-menu preview of a game account link blocker.",
                    recommendation: "Open Twitch Drops, link the game account, then return here. SwiftMiner will retry automatically.",
                    action: .openTwitchDrops,
                    dismissal: .accountLink(gameId: "debug-fake-link-game", gameName: gameName)
                )
            case .subscriptionRequired:
                return MinerAttentionIssue(
                    title: "A Twitch subscription is required",
                    detail: "This is a Developer-menu preview of a subscription-only campaign.",
                    recommendation: "Subscribe to an eligible Twitch channel for this campaign, then refresh the miner to check the drops again.",
                    action: nil,
                    dismissal: .subscriptionRequired(campaignId: "debug-fake-campaign")
                )
            }
        }
#endif

        if miner.needsAuth {
            return MinerAttentionIssue(
                title: "Twitch needs to be reconnected",
                detail: "This miner can no longer use its saved Twitch session.",
                recommendation: "Reconnect Twitch, then SwiftMiner will resume this miner automatically.",
                action: .reconnect
            )
        }

        if miner.workerState == .failed || miner.status == .error {
            let latestError = events.first { event in
                event.minerId == miner.id && event.level == .error
            }?.message
            if miner.integrityRetryAt == nil, let latestError,
               latestError.localizedCaseInsensitiveContains("Twitch compatibility update required") {
                // The Safari update is the fix the user can apply right now; a SwiftMiner
                // release carrying the new query is the one that arrives later.
                return MinerAttentionIssue(
                    title: "SwiftMiner needs a Twitch update",
                    detail: latestError,
                    recommendation: "In Settings \u{2192} Advanced, choose Update via Safari, then restart this miner. Updating SwiftMiner also fixes this once a new version is out.",
                    action: .restart
                )
            }
            if miner.integrityRetryAt != nil ||
                latestError?.localizedCaseInsensitiveContains("Twitch rejected this account's security check") == true {
                // Twitch refused the browser session's integrity proof. Restarting cannot
                // help — the same session is reused — so name what can: the automatic
                // renewal, and signing in again when that renewal cannot recover it.
                if usesLegacyAndroidSignIn {
                    return MinerAttentionIssue(
                        title: "Twitch needs to re-check this sign-in",
                        detail: "Twitch rejected a security check for this account, so SwiftMiner couldn't read the Drops campaign list this time.",
                        recommendation: "SwiftMiner retries automatically. Don't reconnect this account: it uses Twitch's Android sign-in, which Twitch no longer offers, and reconnecting would replace it with a more limited one.",
                        action: .restart
                    )
                }
                // The Host's browser session renews itself, usually within seconds. Offering
                // Reconnect meanwhile invites a sign-in the renewal was about to make pointless.
                if hostRenewalIsStillWorking(hostRenewal, for: miner, now: now) {
                    return sessionRecovery(for: hostRenewal)
                }
                return MinerAttentionIssue(
                    title: "Twitch needs to re-check this sign-in",
                    detail: "Twitch rejected this sign-in’s security check. SwiftMiner can’t read the Drops campaign list yet.",
                    recommendation: "Choose Reconnect Twitch and sign in again. Your progress is kept.",
                    action: .reconnect
                )
            }
            return MinerAttentionIssue(
                title: "The mining worker stopped",
                detail: latestError ?? "SwiftMiner stopped this worker after an unexpected mining error.",
                recommendation: "Restart this miner. If it fails again, export its diagnostics and contact support.",
                action: .restart
            )
        }

        // A miner that is happily watching one campaign can still be blind to the
        // restricted ones. The check that answers "is this esports channel live?" fails
        // silently — the worker never stops, so none of the states above catch it, and the
        // only trace is a warning in a log nobody reads. Campaigns limited to a channel
        // list are exactly the ones whose windows are too short to miss.
        if miner.isRunning,
           let failure = MinerAttention.approvedChannelProbeFailure(for: miner, events: events) {
            return MinerAttentionIssue(
                title: "Restricted campaigns can't be checked",
                detail: failure,
                recommendation: "Use Override Stream to point this miner straight at the channel, or open the stream on Twitch yourself — drops still count either way. SwiftMiner keeps watching everything else meanwhile, and resumes checking on its own once the check recovers.",
                action: .restart
            )
        }

        let settings = Settings.shared
        if let campaign = MinerAttention.accountLinkReminderCampaign(for: miner, settings: settings) {
            // Everything claimed means nothing left to earn — the link now only
            // blocks the publisher from handing the rewards over in-game.
            let awaitingDelivery = campaign.isFullyComplete
            return MinerAttentionIssue(
                title: "Link \(campaign.game.name) to Twitch",
                detail: awaitingDelivery
                    ? "\(campaign.name) is fully claimed, but the \(campaign.game.name) account is not linked, so the rewards cannot be delivered to the game."
                    : "\(campaign.name) has unclaimed drops, but the \(campaign.game.name) account is not linked.",
                recommendation: awaitingDelivery
                    ? "Open Twitch Drops and link the game account. Rewards you have already claimed are delivered once the link is in place."
                    : "Open Twitch Drops, link the game account, then return here. SwiftMiner will retry automatically.",
                action: .openTwitchDrops,
                dismissal: .accountLink(
                    gameId: MinerAttention.warningGameId(for: campaign),
                    gameName: campaign.game.name
                ),
                awaitingDelivery: awaitingDelivery
            )
        }

        // The engine can know mining is blocked before a campaign refresh tells
        // us which game needs linking. Keep this as a wording fallback, not a
        // second kind of warning alongside the game-specific version above.
        if miner.status == .blockedAccountNotLinked {
            return MinerAttentionIssue(
                title: "Link a game account to Twitch",
                detail: "Twitch cannot award this miner's pending drops until its game account is linked.",
                recommendation: "Open Twitch Drops, link the game account, then return here. SwiftMiner will retry automatically.",
                action: .openTwitchDrops
            )
        }

        if miner.isStalled {
            return MinerAttentionIssue(
                title: "The miner is no longer responding",
                detail: "Other mining activity continued, but this worker stopped reporting Twitch activity.",
                recommendation: "Restart this miner to rebuild its Twitch session.",
                action: .restart
            )
        }

        if miner.showsNoRecentActivityAttention {
            return MinerAttentionIssue(
                title: "No recent activity from this miner",
                detail: "The worker is still running, but its normal liveness signals have gone quiet.",
                recommendation: "Wait for the automatic recovery. Restart the miner if this message does not clear.",
                action: .restart
            )
        }

        if miner.showsNotEarningAttention {
            let reference = miner.earningReferenceDate ?? Date()
            let minutes = max(1, Int(Date().timeIntervalSince(reference) / 60))
            return MinerAttentionIssue(
                title: "This miner is not earning drop progress",
                detail: "It has been watching for \(minutes) minutes since the last confirmed drop progress.",
                recommendation: "SwiftMiner will keep checking Twitch. Restart the miner if progress does not resume after the next campaign check.",
                action: .restart
            )
        }

        if let campaign = MinerAttention.subscriptionReminderCampaign(for: miner, settings: settings) {
            return MinerAttentionIssue(
                title: "A Twitch subscription is required",
                detail: "\(campaign.name) has drops that cannot be earned by watching without a paid Twitch subscription.",
                recommendation: "Subscribe to an eligible Twitch channel for this campaign, then refresh the miner to check the drops again.",
                action: nil,
                dismissal: .subscriptionRequired(campaignId: campaign.id)
            )
        }

        return nil
    }
}

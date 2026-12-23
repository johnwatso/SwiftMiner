import AppKit
import XCTest
@testable import SwiftMiner
@testable import SwiftMinerCore
import SwiftMinerService

@MainActor
final class MinerAttentionTests: XCTestCase {
    func testFailedWorkerShowsLatestErrorAndRestartAction() {
        let miner = makeMiner(status: .error, workerState: .failed)
        let error = EventEntry(
            message: "Error: Watch session failed: Session already active",
            level: .error,
            minerId: miner.id
        )

        let attention = MinerAttentionIssue.resolve(miner: miner, events: [error])

        XCTAssertEqual(attention?.title, "The mining worker stopped")
        XCTAssertEqual(attention?.detail, error.message)
        XCTAssertEqual(attention?.action, .restart)
    }

    /// Twitch lists every paid campaign to every account, so Pending once named a dozen games
    /// the miner had never linked or chosen. It happens on accounts where Twitch doesn't report
    /// link state: a campaign confirmed as unlinked asks for a link instead.
    func testPaidCampaignsAreOnlyMentionedForLinkedOrPrioritisedGames() {
        let settings = Settings.shared
        let savedPreferences = settings.gamePreferencesData
        let savedBadges = settings.enableBadgesEmotes
        defer {
            settings.gamePreferencesData = savedPreferences
            settings.enableBadgesEmotes = savedBadges
        }
        settings.gamePreferencesData = "[]"
        settings.enableBadgesEmotes = true

        func paid(_ id: String, _ gameName: String, linked: Bool = false, type: RewardType = .badge) -> Campaign {
            Campaign(
                id: id, name: id, game: Game(id: "g-\(gameName)", name: gameName), status: .active,
                startDate: Date().addingTimeInterval(-3600), endDate: Date().addingTimeInterval(3600),
                drops: [Drop(
                    id: "d-\(id)", name: "Reward", requiredMinutes: 0,
                    reward: Reward(id: "r-\(id)", type: type, name: "Reward", description: ""),
                    requiredSubs: 1
                )],
                isAccountConnected: linked
            )
        }
        var miner = makeMiner()
        miner.allCampaigns = [
            paid("nioh", "Nioh 3"),
            paid("lol", "League of Legends", type: .inGame),
        ]
        func mentioned() -> [String] {
            miner.unreportedLinkCampaignIDs = Set(miner.allCampaigns.filter { !$0.isAccountConnected }.map(\.id))
            return MinerAttention.subscriptionCampaigns(for: miner, settings: settings).map(\.id)
        }

        XCTAssertEqual(mentioned(), [])
        XCTAssertEqual(miner.allCampaigns.map { $0.activityStatus(for: miner) }, [.requiresSubscription, .requiresSubscription])
        XCTAssertFalse(MinerAttention.hasPendingAttention(for: miner, settings: settings))

        // One linked campaign vouches for the game's others; a priority needs no link.
        miner.allCampaigns += [
            paid("arc-linked", "ARC Raiders", linked: true),
            paid("arc-other", "ARC Raiders"),
            paid("rust-badge", "Rust"),
            paid("rust-skin", "Rust", type: .inGame),
        ]
        settings.addGamePreference(Game(id: "g-Rust", name: "Rust"), state: .preferred)
        XCTAssertEqual(mentioned(), ["arc-linked", "arc-other", "rust-badge", "rust-skin"])
        XCTAssertTrue(MinerAttention.hasPendingAttention(for: miner, settings: settings))

        settings.enableBadgesEmotes = false
        XCTAssertEqual(mentioned(), ["rust-skin"])
        XCTAssertEqual(
            MinerAttention.subscriptionReminderCampaign(for: miner, settings: settings)?.id, "rust-skin"
        )

        settings.enableBadgesEmotes = true
        settings.gamePreferencesData = "[]"
        settings.addGamePreference(Game(id: "g-ARC Raiders", name: "ARC Raiders"), state: .excluded)
        XCTAssertEqual(mentioned(), [])
    }

    func testAuthenticationRequirementTakesPriorityOverGenericWorkerFailure() {
        let miner = makeMiner(status: .error, needsAuth: true, workerState: .failed)

        let attention = MinerAttentionIssue.resolve(miner: miner, events: [])

        XCTAssertEqual(attention?.title, "Twitch needs to be reconnected")
        XCTAssertEqual(attention?.action, .reconnect)
    }

    func testBlockedAccountLinkShowsTwitchDropsAction() {
        let miner = makeMiner(status: .blockedAccountNotLinked)

        let attention = MinerAttentionIssue.resolve(miner: miner, events: [])

        XCTAssertEqual(attention?.title, "Link a game account to Twitch")
        XCTAssertEqual(attention?.action, .openTwitchDrops)
        XCTAssertTrue(attention?.recommendation.contains("Open Twitch Drops") == true)
    }

#if DEBUG
    func testDeveloperMenuOpensRecoveryPreviewWithoutChangingHostSession() async throws {
        let before = HostSessionRenewalStatus.shared.state
        let menu = try XCTUnwrap(NSApp.mainMenu?.item(withTitle: "Developer")?.submenu)
        menu.update()
        let item = try XCTUnwrap(menu.item(withTitle: "Preview Twitch Recovery…"))
        menu.performActionForItem(at: menu.index(of: item))

        for _ in 0..<50 {
            if let window = NSApp.windows.first(where: { $0.title == "Twitch Recovery Preview" && $0.isVisible }) {
                window.close()
                XCTAssertEqual(HostSessionRenewalStatus.shared.state, before)
                return
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("The Developer menu did not open the recovery preview")
    }

    func testDebugAccountLinkPreviewShowsTheSameActionableWarning() {
        var miner = makeMiner()
        miner.debugAttention = .accountLink(gameName: "Halo")

        let attention = MinerAttentionIssue.resolve(miner: miner, events: [])

        XCTAssertEqual(attention?.title, "Link Halo to Twitch")
        XCTAssertEqual(attention?.action, .openTwitchDrops)
    }
#endif

    func testCompatibilityFailureExplainsThatSwiftMinerNeedsAnUpdate() {
        let miner = makeMiner(status: .error, workerState: .failed)
        let error = EventEntry(
            message: "Error: Twitch compatibility update required for Inventory. Choose Update via Safari in Settings → Advanced, or update SwiftMiner.",
            level: .error,
            minerId: miner.id
        )

        let attention = MinerAttentionIssue.resolve(miner: miner, events: [error])

        XCTAssertEqual(attention?.title, "SwiftMiner needs a Twitch update")
        XCTAssertEqual(attention?.action, .restart)
    }

    /// A rejected integrity token used to fall through to "The mining worker stopped —
    /// Restart this miner", which cannot help: the restart reuses the same session.
    func testRejectedSecurityCheckOffersReconnectNotRestart() {
        let miner = makeMiner(status: .error, workerState: .failed)
        let error = EventEntry(
            message: "Error: \(TwitchMinerError.integrityRejected(operation: "ViewerDropsDashboard").localizedDescription)",
            level: .error,
            minerId: miner.id
        )

        let attention = MinerAttentionIssue.resolve(miner: miner, events: [error])

        XCTAssertEqual(attention?.title, "Twitch needs to re-check this sign-in")
        XCTAssertEqual(attention?.action, .reconnect)
    }

    /// Reconnecting would replace an Android sign-in Twitch no longer issues.
    func testRejectedSecurityCheckNeverOffersReconnectForAnAndroidSignIn() {
        let miner = makeMiner(status: .error, workerState: .failed)
        let error = EventEntry(
            message: "Error: \(TwitchMinerError.integrityRejected(operation: "Inventory").localizedDescription)",
            level: .error,
            minerId: miner.id
        )

        let attention = MinerAttentionIssue.resolve(
            miner: miner,
            events: [error],
            usesLegacyAndroidSignIn: true
        )

        XCTAssertEqual(attention?.title, "Twitch needs to re-check this sign-in")
        XCTAssertNotEqual(attention?.action, .reconnect)
    }

    /// The Host renews its own browser session, usually within seconds; offering Reconnect
    /// meanwhile had people signing in again for a problem that was already being fixed.
    func testHostWaitsForItsRenewalBeforeOfferingReconnect() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let miner = makeRejectedHost(since: start)
        let error = rejectedSecurityCheck(for: miner)
        XCTAssertEqual(HostSessionRenewalStatus.State.renewing(since: start).recoverySymbol, "arrow.triangle.2.circlepath")
        XCTAssertEqual(HostSessionRenewalStatus.State.idle.recoverySymbol, "clock")

        let renewing = MinerAttentionIssue.resolve(
            miner: miner, events: [error],
            hostRenewal: .renewing(since: start.addingTimeInterval(2)),
            now: start.addingTimeInterval(10)
        )
        XCTAssertEqual(renewing?.title, "Renewing Twitch's security check")
        XCTAssertEqual(renewing?.isAutomaticRecovery, true)
        XCTAssertNil(renewing?.action)

        // No renewal seen yet: give it the grace period first.
        let early = MinerAttentionIssue.resolve(
            miner: miner, events: [error], hostRenewal: .idle, now: start.addingTimeInterval(60)
        )
        XCTAssertNil(early?.action)
        XCTAssertEqual(early?.title, "Waiting to retry Twitch")
    }

    func testHostRetryRemainsVisibleAfterClearingActivityAndEndsOnRescan() {
        let now = Date()
        var miner = makeRejectedHost(since: now)
        miner.workerState = .running
        miner.integrityRetryAt = now.addingTimeInterval(300)
        let waiting = MinerAttentionIssue.resolve(miner: miner, events: [], hostRenewal: .idle, now: now)
        XCTAssertEqual(waiting?.title, "Waiting to retry Twitch")
        XCTAssertEqual(waiting?.isAutomaticRecovery, true)
        XCTAssertNil(waiting?.action)
        XCTAssertFalse(MinerAttention.hasPendingAttention(for: miner, settings: .shared))

        let failed = MinerAttentionIssue.resolve(
            miner: miner, events: [], hostRenewal: .failed(at: now), now: now
        )
        XCTAssertEqual(failed?.action, .reconnect)
        XCTAssertEqual(failed?.isAutomaticRecovery, false)

        miner.integrityRetryAt = nil
        miner.status = .fetchingCampaigns
        XCTAssertNil(MinerAttentionIssue.resolve(miner: miner, events: [rejectedSecurityCheck(for: miner)]))
    }

    func testHostOffersReconnectOnceItsRenewalFails() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let miner = makeRejectedHost(since: start)

        let attention = MinerAttentionIssue.resolve(
            miner: miner, events: [rejectedSecurityCheck(for: miner)],
            hostRenewal: .failed(at: start.addingTimeInterval(15)),
            now: start.addingTimeInterval(20)
        )

        XCTAssertEqual(attention?.title, "Twitch needs to re-check this sign-in")
        XCTAssertEqual(attention?.action, .reconnect)
    }

    func testHostOffersReconnectWhenNoRenewalHelpedWithinTheGracePeriod() {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let miner = makeRejectedHost(since: start)
        let later = start.addingTimeInterval(MinerAttentionIssue.hostRenewalGracePeriod + 1)

        // A failure from before this rejection began says nothing about this one.
        for renewal: HostSessionRenewalStatus.State in [.idle, .failed(at: start.addingTimeInterval(-60)), .renewing(since: start)] {
            let attention = MinerAttentionIssue.resolve(
                miner: miner, events: [rejectedSecurityCheck(for: miner)], hostRenewal: renewal, now: later
            )
            XCTAssertEqual(attention?.action, .reconnect, "\(renewal)")
        }
        let stillEarly = MinerAttentionIssue.resolve(
            miner: miner, events: [rejectedSecurityCheck(for: miner)],
            hostRenewal: .failed(at: start.addingTimeInterval(-60)), now: start.addingTimeInterval(30)
        )
        XCTAssertNil(stillEarly?.action)
    }

    private func makeRejectedHost(since start: Date) -> MinerManager.ManagedMiner {
        var miner = makeMiner(status: .error, workerState: .failed)
        miner.isOperator = true
        miner.statusChangedAt = start
        return miner
    }

    private func rejectedSecurityCheck(for miner: MinerManager.ManagedMiner) -> EventEntry {
        EventEntry(
            message: "Error: \(TwitchMinerError.integrityRejected(operation: "ViewerDropsDashboard").localizedDescription)",
            level: .error,
            minerId: miner.id
        )
    }

    func testHealthyMinerHasNoAttentionPanel() {
        XCTAssertNil(MinerAttentionIssue.resolve(miner: makeMiner(), events: []))
    }

    func testNotEarningMinerExplainsMissingProgress() {
        var miner = makeMiner()
        miner.lastDropProgressAt = Date().addingTimeInterval(-25 * 60)
        miner.workerStartedAt = Date().addingTimeInterval(-2 * 60 * 60)

        let attention = MinerAttentionIssue.resolve(miner: miner, events: [])

        XCTAssertEqual(attention?.title, "This miner is not earning drop progress")
        XCTAssertEqual(attention?.action, .restart)
        XCTAssertTrue(attention?.detail.contains("25 minutes") == true)
    }

    func testAccountLinkReminderExplainsHowToResolveIt() {
        let issue = PrioritisedLinkIssue(
            minerId: "miner-1",
            accountId: "account-1",
            minerName: "tester",
            gameId: "halo",
            gameName: "Halo",
            campaignNames: ["Campaign Evolved"],
            isIgnored: false
        )
        let item = PendingItem(kind: .accountLink(issue), isMuted: false)

        XCTAssertEqual(item.title, "Link Halo to Twitch")
        XCTAssertEqual(item.resolutionTitle, "Open Twitch Drops")
        XCTAssertTrue(item.subtitle.contains("open Twitch Drops"))
        XCTAssertTrue(item.subtitle.contains("link your game account"))
    }

    func testMutedAccountLinkReminderStillOffersTheResolution() {
        let issue = PrioritisedLinkIssue(
            minerId: "miner-1",
            accountId: "account-1",
            minerName: "tester",
            gameId: "overwatch",
            gameName: "Overwatch",
            campaignNames: ["Overwatch Drops"],
            isIgnored: true
        )
        let item = PendingItem(kind: .accountLink(issue), isMuted: true)

        XCTAssertEqual(item.resolutionTitle, "Open Twitch Drops")
        XCTAssertEqual(item.actionTitle, "Remind me")
        XCTAssertEqual(PendingItem(kind: .accountLink(issue), isMuted: false).actionTitle, "Mute")
        XCTAssertTrue(item.subtitle.contains("Reminder muted"))
    }

    func testAccountLinkPendingItemBuildsTheDedicatedDiscordReminder() {
        let issue = PrioritisedLinkIssue(
            minerId: "miner-1",
            accountId: "account-1",
            minerName: "Test Miner",
            gameId: "halo",
            gameName: "Halo",
            campaignNames: ["Campaign Evolved"],
            isIgnored: false
        )
        let request = PendingItem(kind: .accountLink(issue), isMuted: false).dmRequest(
            miner: makeMiner(),
            priorityGames: ["Halo"]
        )

        XCTAssertEqual(request.messageType, .prioritisedGameNeedsLinking)
        XCTAssertEqual(request.affectedGame, "Halo")
        XCTAssertEqual(request.affectedGameId, "halo")
        XCTAssertEqual(request.campaignName, "Campaign Evolved")
        XCTAssertEqual(request.accountId, "account-1")
        XCTAssertEqual(request.priorityGames, ["Halo"])
    }

    func testSubscriptionPendingItemBuildsAnActionRequiredDM() {
        let item = PendingItem(
            kind: .subscriptionRequired(
                minerId: "miner-1",
                accountId: "account-1",
                campaignId: "campaign-1",
                gameName: "Diablo IV",
                campaignName: "Season Drops",
                dropNames: ["Helm", "Wings"]
            ),
            isMuted: false
        )
        let request = item.dmRequest(miner: makeMiner(), priorityGames: [])

        XCTAssertEqual(request.messageType, .accountActionRequired)
        XCTAssertEqual(request.affectedGame, "Diablo IV")
        XCTAssertEqual(request.campaignName, "Season Drops")
        XCTAssertTrue(request.recoveryReason?.contains("Helm, Wings") == true)
    }

    func testReauthenticationAttentionBuildsAReauthDM() throws {
        let miner = makeMiner(needsAuth: true)
        let attention = try XCTUnwrap(MinerAttentionIssue.resolve(miner: miner, events: []))
        let request = attention.dmRequest(miner: miner, priorityGames: ["Halo"])

        XCTAssertEqual(request.messageType, .reauth)
        XCTAssertEqual(request.twitchUsername, "tester")
        XCTAssertEqual(request.accountId, "account-1")
    }

    // MARK: - Dismissal

    #if DEBUG
    /// The banner offers Mute only for the two reminders the user is allowed to silence.
    /// Everything else describes a miner that cannot earn until someone acts, so a Mute there
    /// would let the reason a miner is idle be hidden — which is what the banner exists to prevent.
    func testOnlyTheCampaignRemindersCanBeDismissed() {
        var miner = makeMiner()
        miner.debugAttention = .accountLink(gameName: "Halo")
        XCTAssertEqual(
            MinerAttentionIssue.resolve(miner: miner, events: [])?.dismissal,
            .accountLink(gameId: "debug-fake-link-game", gameName: "Halo")
        )

        miner.debugAttention = .subscriptionRequired
        XCTAssertEqual(
            MinerAttentionIssue.resolve(miner: miner, events: [])?.dismissal,
            .subscriptionRequired(campaignId: "debug-fake-campaign")
        )
    }

    #endif

    func testBlockingStatesOfferNoDismissal() {
        let reAuth = MinerAttentionIssue.resolve(miner: makeMiner(needsAuth: true), events: [])
        XCTAssertEqual(reAuth?.title, "Twitch needs to be reconnected")
        XCTAssertNil(reAuth?.dismissal, "Re-authentication is not something the user may silence.")

        let stopped = MinerAttentionIssue.resolve(
            miner: makeMiner(status: .error, workerState: .failed),
            events: []
        )
        XCTAssertEqual(stopped?.title, "The mining worker stopped")
        XCTAssertNil(stopped?.dismissal)

        let blocked = MinerAttentionIssue.resolve(miner: makeMiner(status: .blockedAccountNotLinked), events: [])
        XCTAssertEqual(blocked?.title, "Link a game account to Twitch")
        XCTAssertNil(
            blocked?.dismissal,
            "This fallback has no campaign behind it, so there is no per-game mute to write."
        )
    }

    // MARK: - Approved-channel liveness checks

    /// A miner that keeps watching while the liveness query is broken shows nothing today.
    /// It is the campaigns limited to specific channels — esports windows — that go missing,
    /// so a run of failed checks has to reach the user while the miner still looks fine.
    func testRepeatedApprovedChannelProbeFailuresRaiseAttentionOnARunningMiner() {
        let miner = makeMiner()
        let events = (0..<3).map { index in
            EventEntry(
                message: "[ChannelSelect]   Approved-channel liveness batch failed: 3/3 checks failed (\(index + 1) consecutive batch(es))",
                level: .warning,
                minerId: miner.id
            )
        }

        let attention = MinerAttentionIssue.resolve(miner: miner, events: events)

        XCTAssertEqual(attention?.title, "Restricted campaigns can't be checked")
        XCTAssertEqual(attention?.action, .restart)
        XCTAssertEqual(attention?.detail, "SwiftMiner could not check restricted channels — 3 scan batches failed in the last 30 minutes.")
    }

    /// One failed probe is routine — a rescan cancels in-flight checks all the time.
    func testASingleApprovedChannelProbeFailureIsNotWorthInterrupting() {
        let miner = makeMiner()
        let event = EventEntry(
            message: "[ChannelSelect]   Approved-channel liveness batch failed: 1/1 checks failed (1 consecutive batch(es))",
            level: .warning,
            minerId: miner.id
        )

        XCTAssertNil(MinerAttentionIssue.resolve(miner: miner, events: [event]))
    }

    func testApprovedChannelProbeFailuresOutsideTheWindowAreIgnored() {
        let miner = makeMiner()
        let stale = Date().addingTimeInterval(-(MinerAttention.approvedChannelProbeFailureWindow + 60))
        let events = (0..<5).map { index in
            EventEntry(
                timestamp: stale,
                message: "[ChannelSelect]   Approved-channel liveness batch failed: 3/3 checks failed (\(index + 1) consecutive batch(es))",
                level: .warning,
                minerId: miner.id
            )
        }

        XCTAssertNil(MinerAttentionIssue.resolve(miner: miner, events: events))
    }

    /// Another miner's failures are not this miner's problem.
    func testApprovedChannelProbeFailuresFromAnotherMinerAreIgnored() {
        let miner = makeMiner()
        let events = (0..<4).map { index in
            EventEntry(
                message: "[ChannelSelect]   Approved-channel liveness batch failed: 3/3 checks failed (\(index + 1) consecutive batch(es))",
                level: .warning,
                minerId: "someone-else"
            )
        }

        XCTAssertNil(MinerAttentionIssue.resolve(miner: miner, events: events))
    }

    /// A stopped worker has its own, more urgent story; this must not displace it.
    func testAFailedWorkerStillReportsItsOwnFailureFirst() {
        let miner = makeMiner(status: .error, workerState: .failed)
        var events = (0..<4).map { index in
            EventEntry(
                message: "[ChannelSelect]   Approved-channel liveness batch failed: 3/3 checks failed (\(index + 1) consecutive batch(es))",
                level: .warning,
                minerId: miner.id
            )
        }
        events.append(EventEntry(message: "Error: worker stopped", level: .error, minerId: miner.id))

        XCTAssertEqual(MinerAttentionIssue.resolve(miner: miner, events: events)?.title, "The mining worker stopped")
    }

    func testSuccessfulBatchBreaksTheLogDerivedFailureRun() {
        let miner = makeMiner()
        let now = Date()
        var events = (0..<3).map { index in
            EventEntry(
                timestamp: now.addingTimeInterval(TimeInterval(index)),
                message: "[ChannelSelect]   Approved-channel liveness batch failed: 3/3 checks failed",
                level: .warning,
                minerId: miner.id
            )
        }
        events.append(EventEntry(
            timestamp: now.addingTimeInterval(3),
            message: "[ChannelSelect]   Approved-channel liveness checks are working again",
            level: .info,
            minerId: miner.id
        ))
        events.append(contentsOf: (4..<6).map { index in
            EventEntry(
                timestamp: now.addingTimeInterval(TimeInterval(index)),
                message: "[ChannelSelect]   Approved-channel liveness batch failed: 3/3 checks failed",
                level: .warning,
                minerId: miner.id
            )
        })

        XCTAssertNil(MinerAttentionIssue.resolve(miner: miner, events: events))
    }

    func testCompatibilityFailuresAreTheOnlyOnesTreatedAsPermanent() {
        let compatibility = TwitchMinerError.twitchAPICompatibility(
            operation: "VideoPlayerStreamInfoOverlayChannel",
            reason: "The response no longer contains the stream."
        )
        let network = TwitchMinerError.networkError("The request timed out")

        XCTAssertTrue(MinerEngine.isCompatibilityFailure(compatibility))
        XCTAssertFalse(MinerEngine.isCompatibilityFailure(network))
        XCTAssertFalse(MinerEngine.isCompatibilityFailure(CancellationError()))
    }

    // MARK: Twitch query breaks on Overview

    /// SwiftMiner never looks for a replacement query by itself, so the fleet status is
    /// the prompt — and it has to outrank the stall or error the break usually causes.
    func testABrokenQueryOutranksTheFailureItCauses() {
        let state = SwiftMinerFleet.systemState(
            miners: [makeMiner(status: .error, workerState: .failed)],
            campaigns: [],
            brokenQueries: [.viewerDropsDashboard]
        )
        XCTAssertEqual(state, .twitchQueriesNeedUpdate(queries: [.viewerDropsDashboard]))
        XCTAssertEqual(state.title, "Twitch Update Needed")
    }

    func testAnExpiredLoginStillOutranksABrokenQuery() {
        let state = SwiftMinerFleet.systemState(
            miners: [makeMiner(needsAuth: true)],
            campaigns: [],
            brokenQueries: [.inventory]
        )
        XCTAssertEqual(state, .blockedAuthenticationExpired)
    }

    func testNoBreakLeavesTheFleetStateAlone() {
        let state = SwiftMinerFleet.systemState(
            miners: [makeMiner()],
            campaigns: [],
            brokenQueries: []
        )
        XCTAssertEqual(state, .mining(activeMinerCount: 1, totalMinerCount: 1))
    }

    func testThePromptNamesTheQueryAndTheButtonThatFixesIt() {
        let one = OverviewSystemState.twitchQueriesNeedUpdate(queries: [.viewerDropsDashboard])
        XCTAssertEqual(
            one.subtitle,
            "Twitch changed the drops dashboard query. Choose Update via Safari in Settings \u{2192} Advanced."
        )

        let several = OverviewSystemState.twitchQueriesNeedUpdate(queries: [.viewerDropsDashboard, .inventory])
        XCTAssertTrue(several.subtitle.hasPrefix("Twitch changed queries for drops dashboard and drops inventory."))
    }

    #if DEBUG
    /// The Developer-menu preview is display only: it must end cleanly and must never be
    /// mistaken for a real break by anything that reads the store.
    func testThePreviewOverridesDisplayAndEndsCleanly() {
        let suite = "com.swiftminer.tests.preview.\(UUID().uuidString)"
        let store = TwitchQueryHashStore(defaults: UserDefaults(suiteName: suite)!)
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let controller = TwitchQueryUpdateController.shared
        defer { controller.previewBreak(of: nil) }

        controller.previewBreak(of: [.inventory])
        XCTAssertEqual(controller.brokenQueries(store: store), [.inventory])
        XCTAssertTrue(store.queriesNeedingRecovery().isEmpty, "a preview must not write the store")

        controller.previewBreak(of: nil)
        XCTAssertTrue(controller.brokenQueries(store: store).isEmpty)
    }
    #endif

    // MARK: Badge and notification for a Twitch query break

    private func breakStore(brokenAgo seconds: TimeInterval?) -> (TwitchQueryHashStore, String) {
        let suite = "com.swiftminer.tests.alert.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        if let seconds {
            // Written the way `recordRecoveryNeeded` writes it, but backdated.
            defaults.set(
                Date().addingTimeInterval(-seconds).timeIntervalSince1970,
                forKey: "TwitchQueryHash.recoveryNeeded.ViewerDropsDashboard"
            )
        }
        return (TwitchQueryHashStore(defaults: defaults), suite)
    }

    /// A single stale edge node can record a break that the next good reply clears, so the
    /// Dock and Notification Center wait out the grace period; the app itself does not.
    func testAFreshBreakShowsInTheAppButDoesNotYetAlert() {
        let (store, suite) = breakStore(brokenAgo: 60)
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let controller = TwitchQueryUpdateController()

        XCTAssertEqual(controller.brokenQueries(store: store), [.viewerDropsDashboard])
        XCTAssertTrue(controller.queriesWorthAlerting(store: store).isEmpty)
        XCTAssertEqual(controller.takeAlertChange(store: store), [])
    }

    func testASustainedBreakBadgesAndRaisesTheIncidentOnce() {
        let (store, suite) = breakStore(brokenAgo: TwitchQueryUpdateController.alertGracePeriod + 60)
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let controller = TwitchQueryUpdateController()

        XCTAssertEqual(controller.queriesWorthAlerting(store: store), [.viewerDropsDashboard])
        XCTAssertEqual(controller.takeAlertChange(store: store), [.viewerDropsDashboard])
        // Unchanged on the next five-minute review: nothing to re-record.
        XCTAssertNil(controller.takeAlertChange(store: store))

        store.clearRecoveryNeeded(for: .viewerDropsDashboard)
        XCTAssertEqual(controller.takeAlertChange(store: store), [], "a cleared break resolves the incident")
    }

    func testTheIncidentNotifiesAndNamesTheFix() {
        XCTAssertEqual(HealthIncident.Kind.twitchQueriesNeedUpdate.deliveryStage, .alerted)

        let now = Date()
        let request = UnattendedIncidentNotificationService.makeRequest(
            incident: HealthIncident(
                id: "test",
                minerID: TwitchQueryUpdateController.incidentID,
                kind: .twitchQueriesNeedUpdate,
                severity: .warning,
                openedAt: now,
                lastObservedAt: now,
                summary: TwitchQueryUpdateController.incidentSummary(for: [.inventory]),
                recommendedAction: TwitchQueryUpdateController.incidentAction
            ),
            displayName: "SwiftMiner"
        )
        XCTAssertEqual(request.content.title, "Twitch Update Needed")
        XCTAssertEqual(
            request.content.body,
            "SwiftMiner: Twitch changed the drops inventory query, so Drops can\u{2019}t be read until it\u{2019}s updated. In Settings \u{2192} Advanced, choose Update via Safari."
        )
    }

    #if DEBUG
    /// The Developer preview may badge the Dock — that is display — but must never raise
    /// the incident, which would send a real notification and write the health history.
    func testAPreviewBadgesButNeverRaisesTheIncident() {
        let (store, suite) = breakStore(brokenAgo: nil)
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let controller = TwitchQueryUpdateController()

        controller.previewBreak(of: [.inventory])
        XCTAssertEqual(controller.queriesWorthAlerting(store: store), [.inventory])
        XCTAssertEqual(controller.takeAlertChange(store: store), [])
    }
    #endif

    private func makeMiner(
        status: MinerManager.MinerStatus = .watching,
        needsAuth: Bool = false,
        workerState: MinerWorkerState = .running
    ) -> MinerManager.ManagedMiner {
        MinerManager.ManagedMiner(
            id: "miner-1",
            accountId: "account-1",
            username: "tester",
            status: status,
            needsAuth: needsAuth,
            isRunning: true,
            workerState: workerState,
            isHealthy: workerState != .failed
        )
    }
}

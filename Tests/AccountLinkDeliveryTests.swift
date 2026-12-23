import XCTest
@testable import SwiftMiner
@testable import SwiftMinerCore
import SwiftMinerService

/// A link-blocked campaign whose drops are all claimed still needs the game
/// account linked — claiming on Twitch is not the publisher delivering the
/// reward in-game. The Pending list always listed those; the attention banner
/// and sidebar badge used to skip them, so the two disagreed.
@MainActor
final class AccountLinkDeliveryTests: XCTestCase {

    private let gameName = "Call of Duty: Modern Warfare 4"
    private let gameId = "cod-mw4"

    override func setUp() async throws {
        try await super.setUp()
        // Both the banner and the Pending list only consider prioritised games.
        Settings.shared.gamePreferencesData = "[]"
        Settings.shared.addGamePreference(Game(id: gameId, name: gameName), state: .preferred)
    }

    override func tearDown() async throws {
        Settings.shared.gamePreferencesData = "[]"
        try await super.tearDown()
    }

    // MARK: - Banner and badge

    func testFullyClaimedBlockerStillRaisesAttention() {
        let miner = makeMiner(campaigns: [campaign(claimed: true)])

        XCTAssertNotNil(
            MinerAttention.accountLinkReminderCampaign(for: miner, settings: .shared),
            "a claimed campaign still cannot deliver its rewards while unlinked"
        )
        XCTAssertTrue(MinerAttention.hasPendingAttention(for: miner, settings: .shared))
        XCTAssertNotNil(MinerAttentionIssue.resolve(miner: miner, events: []))
    }

    func testUnclaimedBlockerStillRaisesAttention() {
        let miner = makeMiner(campaigns: [campaign(claimed: false)])

        XCTAssertNotNil(MinerAttention.accountLinkReminderCampaign(for: miner, settings: .shared))
        XCTAssertTrue(MinerAttention.hasPendingAttention(for: miner, settings: .shared))
    }

    func testClaimedBlockerSaysDeliveryNotEarning() {
        let miner = makeMiner(campaigns: [campaign(claimed: true)])

        let attention = MinerAttentionIssue.resolve(miner: miner, events: [])

        XCTAssertEqual(attention?.title, "Link \(gameName) to Twitch")
        XCTAssertTrue(attention?.detail.contains("cannot be delivered") == true, attention?.detail ?? "")
        XCTAssertFalse(attention?.detail.contains("unclaimed drops") == true)
        XCTAssertEqual(attention?.action, .openTwitchDrops)
    }

    func testUnclaimedBlockerKeepsTheEarningWording() {
        let miner = makeMiner(campaigns: [campaign(claimed: false)])

        let attention = MinerAttentionIssue.resolve(miner: miner, events: [])

        XCTAssertTrue(attention?.detail.contains("unclaimed drops") == true, attention?.detail ?? "")
        XCTAssertFalse(attention?.detail.contains("cannot be delivered") == true)
    }

    /// Rewards still to earn are the more urgent of the two, so a miner with
    /// both must not be described by the weaker one.
    func testUnclaimedBlockerIsPreferredOverAClaimedOne() {
        let miner = makeMiner(campaigns: [
            campaign(id: "claimed", name: "Beta W1", claimed: true),
            campaign(id: "unclaimed", name: "Beta W2", claimed: false)
        ])

        XCTAssertEqual(
            MinerAttention.accountLinkReminderCampaign(for: miner, settings: .shared)?.id,
            "unclaimed"
        )
    }

    func testMutingStillSilencesAClaimedBlocker() {
        let miner = makeMiner(campaigns: [campaign(claimed: true)])
        Settings.shared.setIgnoreAccountLinkWarnings(true, for: miner.accountId, gameId: gameId)
        defer { Settings.shared.setIgnoreAccountLinkWarnings(false, for: miner.accountId, gameId: gameId) }

        XCTAssertNil(MinerAttention.accountLinkReminderCampaign(for: miner, settings: .shared))
        XCTAssertFalse(MinerAttention.hasPendingAttention(for: miner, settings: .shared))
    }

    /// A linked account has nothing to fix, claimed or not.
    func testConnectedAccountRaisesNothing() {
        let miner = makeMiner(campaigns: [campaign(claimed: true, connected: true)])

        XCTAssertNil(MinerAttention.accountLinkReminderCampaign(for: miner, settings: .shared))
    }

    // MARK: - Pending copy

    func testPendingRowSaysDeliveryWhenEverythingIsClaimed() {
        let item = PendingItem(kind: .accountLink(issue(awaitingDelivery: true)), isMuted: false)

        XCTAssertTrue(item.subtitle.contains("can’t reach the game"), item.subtitle)
        XCTAssertFalse(item.subtitle.contains("To earn"))
    }

    func testPendingRowSaysEarnWhenDropsRemain() {
        let item = PendingItem(kind: .accountLink(issue(awaitingDelivery: false)), isMuted: false)

        XCTAssertTrue(item.subtitle.contains("To earn"), item.subtitle)
        XCTAssertFalse(item.subtitle.contains("can’t reach the game"))
    }

    /// Mute wording wins over both — the row explains why it is silent.
    func testMutedPendingRowKeepsTheMutedWording() {
        for awaitingDelivery in [true, false] {
            let item = PendingItem(kind: .accountLink(issue(awaitingDelivery: awaitingDelivery)), isMuted: true)
            XCTAssertTrue(item.subtitle.hasPrefix("Reminder muted."), item.subtitle)
        }
    }

    // MARK: - What the DM says

    func testPendingReminderClassifiesTheDeliveryCase() {
        let miner = makeMiner(campaigns: [campaign(claimed: true)])
        let item = PendingItem(kind: .accountLink(issue(awaitingDelivery: true)), isMuted: false)

        let portal = SwiftMinerPortalLink(base: "https://example.test")
        let request = item.dmRequest(miner: miner, priorityGames: [], portal: portal)
        XCTAssertEqual(request.portalDestination, "miner")
        XCTAssertEqual(request.portalURL, portal?.miner(accountId: miner.accountId))

        XCTAssertEqual(request.messageType, .prioritisedGameNeedsLinking)
        XCTAssertEqual(request.issueKind, SwiftBotIssueKind.accountLinkDeliveryPending.rawValue)
    }

    func testPendingReminderKeepsTheEarningClassificationWhenDropsRemain() {
        let miner = makeMiner(campaigns: [campaign(claimed: false)])
        let item = PendingItem(kind: .accountLink(issue(awaitingDelivery: false)), isMuted: false)

        XCTAssertEqual(
            item.dmRequest(miner: miner, priorityGames: []).issueKind,
            SwiftBotIssueKind.accountLinkRequired.rawValue
        )
    }

    /// The banner and the DM it sends must agree about which problem this is.
    func testAttentionBannerDMMatchesWhatTheBannerSays() {
        let claimed = makeMiner(campaigns: [campaign(claimed: true)])
        let unclaimed = makeMiner(campaigns: [campaign(claimed: false)])

        let claimedDM = MinerAttentionIssue.resolve(miner: claimed, events: [])?
            .dmRequest(miner: claimed, priorityGames: [])
        let unclaimedDM = MinerAttentionIssue.resolve(miner: unclaimed, events: [])?
            .dmRequest(miner: unclaimed, priorityGames: [])

        XCTAssertEqual(claimedDM?.issueKind, SwiftBotIssueKind.accountLinkDeliveryPending.rawValue)
        XCTAssertEqual(unclaimedDM?.issueKind, SwiftBotIssueKind.accountLinkRequired.rawValue)
    }

    // MARK: - Automatic reminders

    func testAutomaticReminderDetectsTheDeliveryCase() {
        let miner = makeMiner(campaigns: [campaign(claimed: true)])

        XCTAssertTrue(NavigationModel.linkBlockedCampaignsAreClaimed(
            miner: miner, gameName: gameName, gameId: gameId
        ))
    }

    func testAutomaticReminderKeepsEarningWordingWhenAnyDropRemains() {
        let miner = makeMiner(campaigns: [
            campaign(id: "a", claimed: true),
            campaign(id: "b", claimed: false)
        ])

        XCTAssertFalse(NavigationModel.linkBlockedCampaignsAreClaimed(
            miner: miner, gameName: gameName, gameId: gameId
        ))
    }

    /// With nothing known to be blocked there is no basis for the softer
    /// wording, so it must not be assumed.
    func testAutomaticReminderDoesNotAssumeDeliveryWithoutABlockedCampaign() {
        XCTAssertFalse(NavigationModel.linkBlockedCampaignsAreClaimed(
            miner: makeMiner(campaigns: []), gameName: gameName, gameId: gameId
        ))
        XCTAssertFalse(NavigationModel.linkBlockedCampaignsAreClaimed(
            miner: makeMiner(campaigns: [campaign(claimed: true, connected: true)]),
            gameName: gameName,
            gameId: gameId
        ))
    }

    // MARK: - Links Twitch hasn't reported

    func testNoReminderAsksToLinkAGameTwitchHasNotReported() {
        let row = campaign(claimed: false)
        var miner = makeMiner(campaigns: [row])
        func status() -> CampaignActivityStatus {
            row.activityStatus(for: miner)
        }
        func snapshot() -> MinerActivitySnapshot {
            MinerActivitySnapshot.resolve(
                for: miner, priorityGames: [gameName], excludedGames: [],
                strategy: .prioritiseSelected, includesBadgeAndEmoteCampaigns: true
            )
        }

        XCTAssertEqual(status(), .requiresLink)
        XCTAssertNotNil(MinerAttention.accountLinkReminderCampaign(for: miner, settings: .shared))
        XCTAssertEqual(WebNotificationCoordinator.linkWarnings(for: miner, settings: .shared).count, 1)
        XCTAssertEqual(snapshot().blockedPriority.count, 1)
        XCTAssertEqual(snapshot().upNext?.requiresAccountLink, true)

        miner.unreportedLinkCampaignIDs = [row.id]

        XCTAssertNotEqual(status(), .requiresLink)
        XCTAssertNil(MinerAttention.accountLinkReminderCampaign(for: miner, settings: .shared))
        XCTAssertFalse(MinerAttention.hasPendingAttention(for: miner, settings: .shared))
        XCTAssertTrue(WebNotificationCoordinator.linkWarnings(for: miner, settings: .shared).isEmpty)
        XCTAssertTrue(snapshot().blockedPriority.isEmpty)
        XCTAssertEqual(snapshot().upNext?.campaignId, row.id, "It can still be mined")
        XCTAssertEqual(snapshot().upNext?.requiresAccountLink, false)
    }

    func testDeliveryWordingIgnoresCampaignsWithAnUnreportedLink() {
        var miner = makeMiner(campaigns: [campaign(id: "a", claimed: true), campaign(id: "b", claimed: false)])
        miner.unreportedLinkCampaignIDs = ["b"]
        XCTAssertTrue(NavigationModel.linkBlockedCampaignsAreClaimed(miner: miner, gameName: gameName, gameId: gameId))
        miner.unreportedLinkCampaignIDs = ["a", "b"]
        XCTAssertFalse(NavigationModel.linkBlockedCampaignsAreClaimed(miner: miner, gameName: gameName, gameId: gameId))
    }

    // MARK: - Grouped Drops card

    func testUnfinishedCampaignStateOutranksCompletedUnlinkedStateInGroupedCard() {
        for unfinishedStatus in [AccountMiningStatus.needsAuth, .blocked, .mining, .ready] {
            XCTAssertLessThan(
                dropsCardAccountStatusPriority(unfinishedStatus),
                dropsCardAccountStatusPriority(.claimedUnlinked),
                "an older completed campaign must not hide \(unfinishedStatus.rawValue) work"
            )
        }
    }

    func testOneClaimedTierDoesNotMakeGroupedCardAwaitDelivery() {
        let partiallyClaimed = AccountState(
            accountId: "account-1",
            username: "ruffcrumble",
            initials: "RU",
            miningStatus: .blocked,
            claimedDropCount: 1,
            progressFraction: 0.60
        )

        XCTAssertFalse(isDropsCardClaimedButNotLinked(partiallyClaimed))
        XCTAssertFalse(isDropsCardCompleted(partiallyClaimed))
    }

    func testCompletedUnlinkedStateStillAwaitsDelivery() {
        let explicit = AccountState(
            accountId: "account-1",
            username: "ruffcrumble",
            initials: "RU",
            miningStatus: .claimedUnlinked,
            claimedDropCount: 1,
            progressFraction: 1
        )
        let legacy = AccountState(
            accountId: "account-2",
            username: "sorbertman",
            initials: "SO",
            miningStatus: .blocked,
            claimedDropCount: 1,
            progressFraction: 0.995
        )

        XCTAssertTrue(isDropsCardClaimedButNotLinked(explicit))
        XCTAssertTrue(isDropsCardClaimedButNotLinked(legacy))
        XCTAssertTrue(isDropsCardCompleted(explicit))
        XCTAssertTrue(isDropsCardCompleted(legacy))
    }

    private func cardAccount(_ id: String, _ status: AccountMiningStatus, progress: Double? = nil) -> AccountState {
        AccountState(accountId: id, username: id, initials: "A", miningStatus: status, progressFraction: progress)
    }

    func testCardShowsOneRowPerMinerAndKeepsUnfinishedCampaignsVisible() {
        let accounts = [
            cardAccount("a", .claimed), cardAccount("b", .claimed), cardAccount("a", .mining, progress: 0.38),
            cardAccount("a", .mining, progress: 0.72), cardAccount("c", .idle), cardAccount("c", .claimed)
        ]
        let summary = DropsMinerSummary(accounts: accounts, selectedAccountID: nil)
        XCTAssertEqual(summary.accounts.map(\.accountId), ["a", "c", "b"])
        XCTAssertEqual(summary.accounts.first?.progressFraction, 0.72)
        XCTAssertEqual(summary.completionText, "1 of 3 completed")
        XCTAssertFalse(summary.isComplete)
        XCTAssertEqual(DropsMinerSummary(accounts: accounts.reversed(), selectedAccountID: nil).accounts, summary.accounts)
    }

    func testCompletionNeedsConfirmedClaimsFromSelectedAccounts() {
        let accounts = [cardAccount("a", .claimed), cardAccount("b", .ready, progress: 1)]
        let selected = DropsMinerSummary(accounts: accounts, selectedAccountID: "a")
        XCTAssertTrue(selected.isComplete)
        XCTAssertEqual(selected.completionText, "Completed")
        XCTAssertFalse(DropsMinerSummary(accounts: accounts, selectedAccountID: nil).isComplete)
        XCTAssertFalse(DropsMinerSummary(accounts: accounts, selectedAccountID: "missing").isComplete)
        XCTAssertFalse(DropsMinerSummary(accounts: [], selectedAccountID: nil).isComplete)
        let all = DropsMinerSummary(accounts: [accounts[0], cardAccount("b", .claimed)], selectedAccountID: nil)
        XCTAssertTrue(all.isComplete)
        XCTAssertEqual(all.completionText, "All 2 completed")
    }

    func testCompletionExcludesClaimsThatStillNeedLinkingOrAuthentication() {
        for status in [AccountMiningStatus.claimedUnlinked, .blocked, .needsAuth] {
            let summary = DropsMinerSummary(
                accounts: [cardAccount("done", .claimed), cardAccount("attention", status, progress: 1)],
                selectedAccountID: nil
            )
            XCTAssertFalse(summary.isComplete)
            XCTAssertEqual(summary.completionText, "1 of 2 completed")
            XCTAssertEqual(summary.accounts.first?.accountId, "attention")
        }
    }

    func testCardKeepsEveryMinerInlineWithoutMiscountingCompletions() {
        let accounts = (1...7).map { cardAccount("miner-\($0)", .claimed) } + [cardAccount("watching", .mining)]
        let summary = DropsMinerSummary(accounts: accounts, selectedAccountID: nil)
        XCTAssertEqual(summary.accounts.first?.accountId, "watching")
        XCTAssertEqual(summary.accounts.count, 8)
        XCTAssertEqual(summary.completionText, "7 of 8 completed")
    }

    private func campaign(_ account: AccountState, claims: [String: Bool], minutes: Int = 0) -> CampaignViewData {
        func drop(_ id: String, required: Int, paid: Bool, claimed: Bool, current: Int) -> DropViewData {
            let states = claims.map { id, claimedFree in
                DropAccountState(
                    accountID: id, currentMinutes: current, progress: 0,
                    isClaimed: !paid && claimedFree, isClaimable: false, isEarnable: false
                )
            }
            return DropViewData(
                id: id, name: id, description: "", imageURL: nil, rewardType: .badge,
                requiredMinutes: required, currentMinutes: current, progress: 0,
                isClaimed: claimed, isClaimable: false, isEarnable: false,
                isSubscriptionRequired: paid, requiredSubs: paid ? 1 : 0, accountStates: states
            )
        }
        return CampaignViewData(
            id: "winter", gameName: "ARC Raiders", campaignName: "Winter", artworkURL: nil,
            progress: 0, isClaimed: false, dropsClaimed: 1, totalDrops: 2, timeRemaining: nil,
            status: "ACTIVE", startDate: .distantPast, endDate: .distantFuture,
            drops: [
                drop("logo", required: 30, paid: false, claimed: claims.values.contains(true), current: 0),
                drop("duck", required: 0, paid: true, claimed: false, current: minutes)
            ],
            accountStates: [account]
        )
    }

    func testOnlyAMinerWithItsOwnFreeRewardsClaimedIsLeftWithSubscriptions() {
        let claims = ["done": true, "behind": false]
        let done = cardAccount("done", .ready), behind = cardAccount("behind", .ready)
        XCTAssertTrue(DropsMinerNote.subscriptionOnly(done, in: campaign(done, claims: claims)))
        // Another miner's claim must not make this one look finished.
        XCTAssertFalse(DropsMinerNote.subscriptionOnly(behind, in: campaign(behind, claims: claims)))
        // It's only waiting on badges, which the engine skips while that setting is off.
        XCTAssertTrue(DropsMinerNote.isBadgeOnly(behind, in: campaign(behind, claims: claims)))
        XCTAssertFalse(DropsMinerNote.isBadgeOnly(cardAccount("behind", .mining), in: campaign(behind, claims: claims)))
        let blocked = cardAccount("done", .blocked)
        XCTAssertFalse(DropsMinerNote.subscriptionOnly(blocked, in: campaign(blocked, claims: claims)))
    }

    /// A miner that claimed everything it could watch for is finished. The credit card made it
    /// look as though something had gone wrong.
    func testClaimingEveryWatchRewardCountsAsCompletedWhenOnlyPaidOnesAreLeft() throws {
        let claims = ["done": true, "behind": false]
        let done = cardAccount("done", .ready), behind = cardAccount("behind", .ready)
        let note = try XCTUnwrap(DropsMinerNote.subscription(
            done, in: campaign(done, claims: claims), remindersMuted: false
        ))
        XCTAssertEqual(note, .watchRewardsClaimed(remindersMuted: false))
        XCTAssertNil(DropsMinerNote.subscription(behind, in: campaign(behind, claims: claims), remindersMuted: false))

        for muted in [false, true] {
            let summary = DropsMinerSummary(
                accounts: [], noted: [(done, .watchRewardsClaimed(remindersMuted: muted))], selectedAccountID: nil
            )
            XCTAssertTrue(summary.isComplete)
            XCTAssertEqual(summary.completionText, "Completed")
        }

        // Finished miners sort with the completed ones, after any still at work.
        let mixed = DropsMinerSummary(
            accounts: [cardAccount("mining", .mining), cardAccount("waiting", .ready)],
            noted: [(done, note)], selectedAccountID: nil
        )
        XCTAssertEqual(mixed.accounts.map(\.accountId), ["mining", "waiting", "done"])
        XCTAssertEqual(mixed.completionText, "1 of 3 completed")
    }

    func testMutedMinersStayListedWithoutCountingAgainstCompletion() {
        let muted = (account: cardAccount("muted", .blocked), note: DropsMinerNote.linkMuted)
        let paid = (account: cardAccount("paid", .ready), note: DropsMinerNote.subscriptionRequired)

        let open = DropsMinerSummary(accounts: [], noted: [muted, paid], selectedAccountID: nil)
        XCTAssertEqual(open.accounts.map(\.accountId), ["paid", "muted"])
        XCTAssertEqual(open.notes, ["muted": .linkMuted, "paid": .subscriptionRequired])
        XCTAssertFalse(open.isComplete)

        let finished = DropsMinerSummary(accounts: [cardAccount("done", .claimed)], noted: [muted], selectedAccountID: nil)
        XCTAssertEqual(finished.accounts.map(\.accountId), ["done", "muted"])
        XCTAssertTrue(finished.isComplete)
        XCTAssertEqual(finished.completionText, "Completed")

        let mutedOnly = DropsMinerSummary(accounts: [], noted: [muted], selectedAccountID: nil)
        XCTAssertEqual(mutedOnly.accounts.count, 1)
        XCTAssertFalse(mutedOnly.isComplete)
        XCTAssertTrue(DropsMinerSummary(accounts: [], noted: [muted], selectedAccountID: "paid").accounts.isEmpty)
    }

    func testNotesYieldToAnotherCampaignForTheSameGame() {
        let paid = (account: cardAccount("a", .ready), note: DropsMinerNote.subscriptionRequired)
        let muted = (account: cardAccount("a", .blocked), note: DropsMinerNote.linkMuted)
        let mining = DropsMinerSummary(accounts: [cardAccount("a", .mining)], noted: [paid, muted], selectedAccountID: nil)
        XCTAssertEqual(mining.accounts.map(\.miningStatus), [.mining])
        XCTAssertTrue(mining.notes.isEmpty)
        // A paid campaign still gets a mention, without undoing one the miner finished.
        let claimed = [cardAccount("a", .claimed)]
        let finished = DropsMinerSummary(accounts: claimed, noted: [paid], selectedAccountID: nil)
        XCTAssertEqual(finished.notes["a"], .watchRewardsClaimed(remindersMuted: false))
        XCTAssertTrue(finished.isComplete)
        let watched = (account: cardAccount("a", .ready), note: DropsMinerNote.watchRewardsClaimed(remindersMuted: true))
        XCTAssertTrue(DropsMinerSummary(accounts: [], noted: [paid, watched], selectedAccountID: nil).isComplete)
        XCTAssertTrue(DropsMinerSummary(accounts: claimed, noted: [muted], selectedAccountID: nil).isComplete)
    }

    func testRewardTileDurationsUseHoursAndMinutes() {
        XCTAssertEqual(BeautifulRewardCard.duration(minutes: 30), "30m")
        XCTAssertEqual(BeautifulRewardCard.duration(minutes: 60), "1h")
        XCTAssertEqual(BeautifulRewardCard.duration(minutes: 150), "2h 30m")
    }

    func testGroupedDropsMergeClaimStateFromLaterDuplicateCampaign() throws {
        let rewards = dropsCardDisplayRewards(
            from: [
                reward(id: "region-a", accountID: "miner-a", progress: 0.25),
                reward(id: "region-b", accountID: "miner-b", progress: 1, isClaimed: true)
            ],
            selectedAccountID: nil
        )

        let merged = try XCTUnwrap(rewards.first)
        XCTAssertEqual(rewards.count, 1)
        XCTAssertTrue(merged.isClaimed)
        XCTAssertEqual(merged.claimedAccountIDs, ["miner-b"])
        XCTAssertEqual(merged.accountStates?.map(\.accountID), ["miner-a", "miner-b"])
    }

    func testGroupedDropsUseSelectedMinersOwnRewardState() throws {
        let drops = [
            reward(id: "shared-a", accountID: "miner-a", progress: 1, isClaimed: true),
            reward(id: "shared-b", accountID: "miner-b", progress: 0.5)
        ]

        let forMinerA = try XCTUnwrap(
            dropsCardDisplayRewards(from: drops, selectedAccountID: "miner-a").first
        )
        let forMinerB = try XCTUnwrap(
            dropsCardDisplayRewards(from: drops, selectedAccountID: "miner-b").first
        )

        XCTAssertTrue(forMinerA.isClaimed)
        XCTAssertEqual(forMinerA.claimedAccountIDs, ["miner-a"])
        XCTAssertFalse(forMinerB.isClaimed)
        XCTAssertEqual(forMinerB.progress, 0.5)
        XCTAssertEqual(forMinerB.currentMinutes, 15)
        XCTAssertEqual(forMinerB.claimedAccountIDs, [])
    }

    // MARK: - Fixtures

    private func issue(awaitingDelivery: Bool) -> PrioritisedLinkIssue {
        PrioritisedLinkIssue(
            minerId: "miner-1",
            accountId: "account-1",
            minerName: "ruffcrumble",
            gameId: gameId,
            gameName: gameName,
            campaignNames: ["Modern Warfare 4 Beta W2"],
            isIgnored: false,
            awaitingDelivery: awaitingDelivery
        )
    }

    private func reward(
        id: String,
        accountID: String,
        progress: Double,
        isClaimed: Bool = false
    ) -> DropViewData {
        let currentMinutes = Int(progress * 30)
        let accountState = DropAccountState(
            accountID: accountID,
            currentMinutes: currentMinutes,
            progress: progress,
            isClaimed: isClaimed,
            isClaimable: !isClaimed && progress >= 1,
            isEarnable: !isClaimed && progress < 1
        )
        return DropViewData(
            id: id,
            name: "Shared Reward",
            description: nil,
            imageURL: nil,
            rewardType: .inGame,
            requiredMinutes: 30,
            currentMinutes: currentMinutes,
            progress: progress,
            isClaimed: isClaimed,
            isClaimable: accountState.isClaimable,
            isEarnable: accountState.isEarnable,
            accountStates: [accountState]
        )
    }

    private func campaign(
        id: String = "campaign-1",
        name: String = "Modern Warfare 4 Beta W2",
        claimed: Bool,
        connected: Bool = false
    ) -> Campaign {
        Campaign(
            id: id,
            name: name,
            game: Game(id: gameId, name: gameName),
            status: .active,
            startDate: Date().addingTimeInterval(-3600),
            endDate: Date().addingTimeInterval(3600),
            drops: [Drop(id: "\(id)-drop", name: "Reward", requiredMinutes: 60, isClaimed: claimed)],
            isAccountConnected: connected
        )
    }

    private func makeMiner(campaigns: [Campaign]) -> MinerManager.ManagedMiner {
        MinerManager.ManagedMiner(
            id: "miner-1",
            accountId: "account-1",
            username: "ruffcrumble",
            status: .watching,
            allCampaigns: campaigns,
            isRunning: true
        )
    }
}

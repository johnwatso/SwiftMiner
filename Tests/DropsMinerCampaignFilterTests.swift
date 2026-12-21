import SwiftUI
import XCTest
@testable import SwiftMiner
@testable import SwiftMinerCore

final class DropsMinerCampaignFilterTests: XCTestCase {
    private let now = Date()

    func testCampaignCountsIncludeOverlappingFiltersOnlyOnceInAll() {
        var counts = DropsFilterCounts()
        counts.record([.prioritised, .needsSetup])
        counts.record([.prioritised, .active])
        counts.record([.ended])
        counts.record([])

        XCTAssertEqual(counts.total, 3)
        XCTAssertEqual(counts[.prioritised], 2)
        XCTAssertEqual(counts[.active], 1)
        XCTAssertEqual(counts[.needsSetup], 1)
        XCTAssertEqual(counts[.ended], 1)
        XCTAssertEqual(counts[.upcoming], 0)
        XCTAssertEqual(counts[.completed], 0)
    }

    func testCampaignCountsMatchIndividualFiltersAcrossMinerSelections() {
        let mixed = makeCampaign(id: "mixed", gameName: "ARC Raiders", accountStates: [
            AccountState(accountId: "a", username: "A", initials: "A", miningStatus: .claimed),
            AccountState(accountId: "b", username: "B", initials: "B", miningStatus: .blocked)
        ])
        for miner in [nil, "a", "b"] {
            let filters = DropsCampaignFilterRules.filters(
                for: mixed, selectedAccountId: miner, isPrioritised: true, now: now
            )
            var counts = DropsFilterCounts()
            counts.record(filters)
            XCTAssertEqual(counts.total, 1)
            XCTAssertEqual(counts[.prioritised], 1)
            XCTAssertEqual(counts[.completed], miner == "a" ? 1 : 0)
            XCTAssertEqual(counts[.needsSetup], miner == "a" ? 0 : 1)
            for filter in DropFilter.allCases {
                let matches = DropsCampaignFilterRules.matchesSelectedFilters(
                    campaignFilters: filters, selectedFilters: [filter]
                )
                XCTAssertEqual(counts[filter], matches ? 1 : 0)
            }
        }
    }

    func testEmptyFilterSelectionMatchesNoCampaigns() {
        XCTAssertFalse(
            DropsCampaignFilterRules.matchesSelectedFilters(
                campaignFilters: [.active],
                selectedFilters: []
            )
        )
        XCTAssertFalse(
            DropsCampaignFilterRules.matchesSelectedFilters(
                campaignFilters: [.completed],
                selectedFilters: []
            )
        )
    }

    func testToggleAllSelectsEveryFilterFromPartialSelection() {
        let toggled = DropsCampaignFilterRules.togglingAllFilters(in: [.active])

        XCTAssertEqual(toggled, Set(DropFilter.allCases))
        XCTAssertTrue(DropsCampaignFilterRules.allFiltersSelected(in: toggled))
    }

    func testToggleAllClearsEveryFilterWhenAllAreSelected() {
        let toggled = DropsCampaignFilterRules.togglingAllFilters(
            in: Set(DropFilter.allCases)
        )

        XCTAssertTrue(toggled.isEmpty)
        XCTAssertFalse(DropsCampaignFilterRules.allFiltersSelected(in: toggled))
    }

    func testLegacyEmptyAllSelectionMigratesToEveryFilterOnce() {
        XCTAssertEqual(
            DropsCampaignFilterRules.migratingLegacyAllSelection(
                [],
                migrationAlreadyApplied: false
            ),
            Set(DropFilter.allCases)
        )
        XCTAssertTrue(
            DropsCampaignFilterRules.migratingLegacyAllSelection(
                [],
                migrationAlreadyApplied: true
            ).isEmpty
        )
    }

    func testSpecificFilterSelectionKeepsAdditiveMatching() {
        XCTAssertTrue(
            DropsCampaignFilterRules.matchesSelectedFilters(
                campaignFilters: [.active, .prioritised],
                selectedFilters: [.prioritised]
            )
        )
        XCTAssertFalse(
            DropsCampaignFilterRules.matchesSelectedFilters(
                campaignFilters: [.active],
                selectedFilters: [.completed, .prioritised]
            )
        )
    }

    func testPrioritisedFilterMatchesNormalizedGameName() {
        let campaign = makeCampaign(
            id: "campaign-prioritised-name",
            gameName: "Tom Clancy's Rainbow Six Siege",
            accountStates: []
        )

        XCTAssertTrue(
            DropsCampaignFilterRules.matchesPrioritised(
                campaign,
                priorityGameNames: ["tom clancys rainbow-six siege"]
            )
        )
    }

    func testPrioritisedFilterMatchesCanonicalGameID() {
        let campaign = makeCampaign(
            id: "campaign-prioritised-id",
            gameName: "Renamed Game",
            accountStates: []
        )

        XCTAssertTrue(
            DropsCampaignFilterRules.matchesPrioritised(
                campaign,
                priorityGameNames: [],
                priorityGameIDs: ["game-campaign-prioritised-id"]
            )
        )
    }

    func testPrioritisedFilterMatchesWildcardPriority() {
        let campaign = makeCampaign(
            id: "campaign-prioritised-wildcard",
            gameName: "Call of Duty: Modern Warfare 4",
            accountStates: []
        )

        XCTAssertTrue(
            DropsCampaignFilterRules.matchesPrioritised(
                campaign,
                priorityGameNames: [GameWildcard(family: .callOfDuty).priorityToken]
            )
        )
    }

    func testPrioritisedFilterRejectsUnrelatedGame() {
        let campaign = makeCampaign(
            id: "campaign-not-prioritised",
            gameName: "Other Game",
            accountStates: []
        )

        XCTAssertFalse(
            DropsCampaignFilterRules.matchesPrioritised(
                campaign,
                priorityGameNames: ["Priority Game"],
                priorityGameIDs: ["different-game-id"]
            )
        )
    }

    func testSelectedMinerFilterRejectsIdleCampaignMentionedByMergedFeed() {
        let campaign = makeCampaign(
            id: "campaign-other",
            gameName: "Other Game",
            accountStates: [
                AccountState(accountId: "selected", username: "Selected", initials: "S", miningStatus: .idle),
                AccountState(accountId: "other", username: "Other", initials: "O", miningStatus: .mining)
            ]
        )

        XCTAssertFalse(
            DropsMinerCampaignFilter.matches(
                campaign,
                selectedAccountId: "selected",
                currentCampaignId: nil,
                isPrioritised: false
            )
        )
    }

    func testSelectedMinerFilterIncludesReadyPriorityCampaign() {
        let campaign = makeCampaign(
            id: "campaign-priority",
            gameName: "Priority Game",
            accountStates: [
                AccountState(accountId: "selected", username: "Selected", initials: "S", miningStatus: .ready)
            ]
        )

        XCTAssertTrue(
            DropsMinerCampaignFilter.matches(
                campaign,
                selectedAccountId: "selected",
                currentCampaignId: nil,
                isPrioritised: DropsCampaignFilterRules.matchesPrioritised(campaign, priorityGameNames: ["priority game"])
            )
        )
    }

    func testSelectedMinerKeepsIdlePriorityMatchedByID() {
        let campaign = makeCampaign(
            id: "renamed", gameName: "Renamed Game",
            accountStates: [AccountState(accountId: "a", username: "A", initials: "A", miningStatus: .idle)]
        )
        let priority = DropsCampaignFilterRules.matchesPrioritised(
            campaign, priorityGameNames: ["Old Game"], priorityGameIDs: ["game-renamed"]
        )
        XCTAssertTrue(DropsMinerCampaignFilter.matches(
            campaign, selectedAccountId: "a", currentCampaignId: nil, isPrioritised: priority
        ))
    }

    func testSelectedMinerFilterIncludesSelectedProgressWithoutPriority() {
        let campaign = makeCampaign(
            id: "campaign-progress",
            gameName: "Progress Game",
            accountStates: [
                AccountState(
                    accountId: "selected",
                    username: "Selected",
                    initials: "S",
                    miningStatus: .idle,
                    claimedDropCount: 0,
                    progressFraction: 0.35
                )
            ]
        )

        XCTAssertTrue(
            DropsMinerCampaignFilter.matches(
                campaign,
                selectedAccountId: "selected",
                currentCampaignId: nil,
                isPrioritised: false
            )
        )
    }

    func testSelectedMinerFilterIncludesCurrentCampaignWithoutAccountState() {
        let campaign = makeCampaign(
            id: "campaign-current",
            gameName: "Current Game",
            accountStates: []
        )

        XCTAssertTrue(
            DropsMinerCampaignFilter.matches(
                campaign,
                selectedAccountId: "selected",
                currentCampaignId: "campaign-current",
                isPrioritised: false
            )
        )
    }

    func testNeedsSetupPreservesLiveUnlinkedCampaignOutsideCuratedFeed() {
        let campaign = makeCampaign(
            id: "campaign-unlinked",
            gameName: "Unlinked Game",
            isAccountConnected: false,
            relevance: .irrelevant,
            accountStates: [
                AccountState(
                    accountId: "selected",
                    username: "Selected",
                    initials: "S",
                    miningStatus: .blocked
                )
            ]
        )

        XCTAssertEqual(DropsCampaignFilterRules.filters(for: campaign, now: now), [.needsSetup])
    }

    func testNeedsSetupDoesNotPreserveEndedUnlinkedCampaign() {
        let campaign = makeCampaign(
            id: "campaign-ended-unlinked",
            gameName: "Ended Unlinked Game",
            isAccountConnected: false,
            relevance: .irrelevant,
            endDate: now.addingTimeInterval(-60),
            accountStates: [
                AccountState(
                    accountId: "selected",
                    username: "Selected",
                    initials: "S",
                    miningStatus: .blocked
                )
            ]
        )

        XCTAssertTrue(DropsCampaignFilterRules.filters(for: campaign, now: now).isEmpty)
    }

    @MainActor
    func testPrioritisedAloneKeepsARCRaidersWhenItsGameCardNeedsSetup() throws {
        let blocked = AccountState(accountId: "a", username: "A", initials: "A", miningStatus: .blocked)
        let arc = makeCampaign(
            id: "winter", gameName: "ARC Raiders", isAccountConnected: false,
            relevance: .irrelevant, accountStates: [blocked]
        )
        let other = makeCampaign(id: "other", gameName: "Other Game", accountStates: [blocked])
        let matches = [arc, other].filter { campaign in
            let priority = DropsCampaignFilterRules.matchesPrioritised(campaign, priorityGameNames: ["ARC Raiders"])
            return DropsCampaignFilterRules.matchesSelectedFilters(
                campaignFilters: DropsCampaignFilterRules.filters(for: campaign, isPrioritised: priority, now: now),
                selectedFilters: [.prioritised]
            )
        }
        let cards = DropsListView.groupedCampaigns(from: matches, now: now)
        XCTAssertEqual(cards.map(\.gameName), ["ARC Raiders"])
        XCTAssertEqual(try XCTUnwrap(cards.first).aggregateState, .actionRequired)
    }

    func testOneClaimedTierDoesNotCompleteAnUnfinishedCampaign() {
        let claimed = DropViewData(
            id: "tier-1", name: "First", description: nil, imageURL: nil, rewardType: .inGame,
            requiredMinutes: 60, currentMinutes: 60, progress: 1, isClaimed: true,
            isClaimable: false, isEarnable: false
        )
        let campaign = CampaignViewData(
            id: "creator", gameName: "Battlefield 6", campaignName: "Creator Drops", artworkURL: nil,
            progress: 0.85, isClaimed: false, dropsClaimed: 1, totalDrops: 4,
            startDate: now.addingTimeInterval(-60), endDate: now.addingTimeInterval(60),
            drops: [claimed], accountStates: [
                AccountState(accountId: "a", username: "A", initials: "A", miningStatus: .mining,
                             claimedDropCount: 1, progressFraction: 0.83),
                AccountState(accountId: "b", username: "B", initials: "B", miningStatus: .mining,
                             claimedDropCount: 1, progressFraction: 0.85)
            ]
        )
        XCTAssertEqual(campaign.combinedProgressFraction, 1)
        XCTAssertEqual(DropsCampaignFilterRules.filters(for: campaign, now: now), [.active])
    }

    func testFiltersRespectSelectedMinerAndUnlinkedClaims() {
        let campaign = makeCampaign(
            id: "mixed", gameName: "Mixed", accountStates: [
                AccountState(accountId: "a", username: "A", initials: "A", miningStatus: .claimed),
                AccountState(accountId: "b", username: "B", initials: "B", miningStatus: .ready, progressFraction: 1),
                AccountState(accountId: "c", username: "C", initials: "C", miningStatus: .claimedUnlinked)
            ]
        )
        XCTAssertEqual(DropsCampaignFilterRules.filters(for: campaign, now: now), [.active, .needsSetup])
        XCTAssertEqual(DropsCampaignFilterRules.filters(for: campaign, selectedAccountId: "a", now: now), [.completed])
        XCTAssertEqual(DropsCampaignFilterRules.filters(for: campaign, selectedAccountId: "b", now: now), [.active])
        XCTAssertEqual(DropsCampaignFilterRules.filters(for: campaign, selectedAccountId: "c", now: now), [.needsSetup])
    }

    func testUpcomingPriorityDoesNotCountAsActiveOrNeedSetupYet() {
        let campaign = makeCampaign(
            id: "future", gameName: "Future Game", isAccountConnected: false,
            accountStates: [AccountState(accountId: "a", username: "A", initials: "A", miningStatus: .blocked)]
        )
        let before = campaign.startDate.addingTimeInterval(-1)
        XCTAssertEqual(DropsCampaignFilterRules.filters(for: campaign, isPrioritised: true, now: before),
                       [.prioritised, .upcoming])
    }

    func testPriorityDoesNotBringEndedCampaignsBackIntoTheLiveList() {
        let ended = makeCampaign(id: "ended", gameName: "Past", endDate: now, accountStates: [])
        XCTAssertEqual(DropsCampaignFilterRules.filters(for: ended, isPrioritised: true, now: now), [.ended])
    }

    @MainActor
    func testCompletedDashboardHistoryExcludesUnclaimedCampaigns() {
        let pendingClaim = CampaignViewData(
            id: "ewc-2026",
            gameId: "509663",
            gameName: "Special Events",
            campaignName: "EWC 2026",
            artworkURL: nil,
            progress: 1,
            isClaimed: false,
            dropsClaimed: 0,
            totalDrops: 6,
            miningStatus: .claimable,
            isAccountConnected: true,
            startDate: now.addingTimeInterval(-3600),
            endDate: now.addingTimeInterval(3600)
        )

        XCTAssertEqual(DropsCampaignFilterRules.filters(for: pendingClaim, now: now), [.active])
        XCTAssertFalse(
            NavigationProjectionStateProvider.shouldIncludeInCompletedCampaigns(
                pendingClaim,
                excludedGames: []
            )
        )
    }

    @MainActor
    func testCompletedDashboardHistoryHonorsCategoryIDExclusions() {
        let irlClaim = CampaignViewData(
            id: "irl-claim",
            gameId: Game.specialIRLCategoryId,
            gameName: "IRL",
            campaignName: "Claimed IRL Campaign",
            artworkURL: nil,
            progress: 1,
            isClaimed: true,
            dropsClaimed: 1,
            totalDrops: 1,
            miningStatus: .claimed,
            isAccountConnected: true,
            startDate: now.addingTimeInterval(-3600),
            endDate: now.addingTimeInterval(3600)
        )

        XCTAssertFalse(
            NavigationProjectionStateProvider.shouldIncludeInCompletedCampaigns(
                irlClaim,
                excludedGames: [Game.specialIRLCategoryId]
            )
        )
    }

    @MainActor
    func testCollapsedCreatorCardMatchesActiveGameHeight() throws {
        let navigation = NavigationModel(clientId: "test", minerManager: MinerManager(clientId: "test", tokenStore: TestTokenStore()))
        func height(of view: some View) -> CGFloat {
            NSHostingView(rootView: view.frame(width: 960).fixedSize(horizontal: false, vertical: true)
                .environment(navigation)).fittingSize.height
        }
        for paid in [false, true] {
            let drops = (0..<4).map { index in
                DropViewData(
                    id: "drop-\(index)", name: "Badge \(index)", description: nil, imageURL: nil, rewardType: .badge,
                    requiredMinutes: 60, currentMinutes: 0, progress: 0, isClaimed: false, isClaimable: false,
                    isEarnable: false, isSubscriptionRequired: paid && index == 0
                )
            }
            func group(game: String) throws -> GameAggregate {
                let event = CampaignViewData(
                    id: "event", gameName: game, campaignName: "Watch Party", artworkURL: nil,
                    progress: 0, isClaimed: false, dropsClaimed: 0, totalDrops: drops.count,
                    startDate: now.addingTimeInterval(-600), endDate: now.addingTimeInterval(600), drops: drops
                )
                return try XCTUnwrap(DropsListView.groupedCampaigns(from: [event], now: now).first)
            }
            let game = GameCampaignDeckCard(group: try group(game: "Example"), selectedAccountId: nil) { _ in
                CampaignActivitySnapshot(state: .ready, activeMiners: [], claimableDropCount: 0, claimedRewardCount: 0)
            }
            let creator = CreatorDropsCard(group: try group(game: ""), selectedAccountID: nil)
            XCTAssertEqual(height(of: creator), height(of: game), accuracy: 1, "Subscription notice shown: \(paid)")
        }
    }

    @MainActor
    func testCreatorCardGroupsByChannelAcrossEventsAndKeepsUnidentifiedCreatorsSeparate() throws {
        let first = DropCreator(id: "1", login: "one", displayName: "Same")
        let second = DropCreator(id: "2", login: "two", displayName: "Same")
        let events = [
            creatorEvent("a", creator: first), creatorEvent("b", creator: first, ended: true),
            creatorEvent("c", creator: second), creatorEvent("d"), creatorEvent("e")
        ]
        let game = makeCampaign(id: "ordinary", gameName: "Other", accountStates: [])
        let groups = DropsListView.groupedCampaigns(from: events + [game], now: now)
        XCTAssertEqual(groups.count, 2)
        let group = try XCTUnwrap(groups.first { $0.id == CampaignViewData.creatorGroupID })
        XCTAssertEqual(group.gameName, "Twitch Creator Drops")
        XCTAssertEqual(group.campaigns.count, 5)
        XCTAssertEqual(group.aggregateState, .ready)
        let rows = CreatorDropsRow.rows(for: group.campaigns.map(\.campaign))
        XCTAssertEqual(rows.count, 4)
        XCTAssertEqual(rows.first { $0.creator == first }?.campaigns.count, 2)
        XCTAssertEqual(Set(rows.filter { $0.creator == nil }.map(\.title)), ["Event d", "Event e"])
    }

    func testCreatorFiltersIgnoreGameLinksButRespectTwitchSignInAndClaims() {
        let event = creatorEvent("active", states: [.blocked, .claimedUnlinked, .needsAuth])
        XCTAssertEqual(DropsCampaignFilterRules.filters(for: event, selectedAccountId: "0", now: now), [.active])
        XCTAssertEqual(DropsCampaignFilterRules.filters(for: event, selectedAccountId: "1", now: now), [.completed])
        XCTAssertEqual(DropsCampaignFilterRules.filters(for: event, selectedAccountId: "2", now: now), [.needsSetup])
        XCTAssertEqual(DropsCampaignFilterRules.filters(for: creatorEvent("end", ended: true), now: now), [.ended])
        XCTAssertFalse(creatorEvent("game", game: "Actual Game").isCreatorDrop)
        XCTAssertFalse(creatorEvent("unknown", badge: false).isCreatorDrop)
    }

    private func creatorEvent(
        _ id: String, creator: DropCreator? = nil, ended: Bool = false, game: String = "",
        badge: Bool = true, states: [AccountMiningStatus] = [.blocked]
    ) -> CampaignViewData {
        CampaignViewData(
            id: id, gameName: game, campaignName: "Event \(id)", artworkURL: nil, progress: 0,
            isClaimed: false, dropsClaimed: 0, totalDrops: 1, relevance: .irrelevant,
            startDate: now.addingTimeInterval(-600), endDate: now.addingTimeInterval(ended ? -60 : 60),
            drops: [DropViewData(
                id: "drop-\(id)", name: "", description: nil, imageURL: nil, rewardType: badge ? .badge : .inGame,
                requiredMinutes: 60, currentMinutes: 0, progress: 0, isClaimed: false, isClaimable: false, isEarnable: false
            )],
            accountStates: states.enumerated().map { index, state in
                AccountState(accountId: String(index), username: "Miner", initials: "M", miningStatus: state)
            }, creator: creator
        )
    }

    private func makeCampaign(
        id: String,
        gameName: String,
        isAccountConnected: Bool = true,
        relevance: CampaignRelevance = .active,
        endDate: Date? = nil,
        accountStates: [AccountState]
    ) -> CampaignViewData {
        CampaignViewData(
            id: id,
            gameId: "game-\(id)",
            gameName: gameName,
            campaignName: "Campaign \(id)",
            artworkURL: nil,
            progress: 0,
            isClaimed: false,
            dropsClaimed: 0,
            totalDrops: 1,
            status: "ACTIVE",
            miningStatus: .available,
            isAccountConnected: isAccountConnected,
            relevance: relevance,
            startDate: now.addingTimeInterval(-3600),
            endDate: endDate ?? now.addingTimeInterval(3600),
            drops: [
                DropViewData(
                    id: "drop-\(id)",
                    name: "Drop",
                    description: nil,
                    imageURL: nil,
                    rewardType: .inGame,
                    requiredMinutes: 60,
                    currentMinutes: 0,
                    progress: 0,
                    isClaimed: false,
                    isClaimable: false,
                    isEarnable: true
                )
            ],
            accountStates: accountStates
        )
    }
}

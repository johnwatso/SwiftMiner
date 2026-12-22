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

import XCTest
@testable import SwiftMinerCore

final class DropsServiceTests: XCTestCase {

    func testDropStateDeduplicationKeepsTheMostCompleteStateAndOriginalOrder() {
        let older = Date().addingTimeInterval(-60)
        let states = [
            DropState(
                dropId: "duplicate",
                accountId: "account",
                progressMinutes: 45,
                requiredMinutes: 60,
                isClaimed: false,
                lastUpdated: older
            ),
            DropState(
                dropId: "other",
                accountId: "account",
                progressMinutes: 10,
                requiredMinutes: 30,
                isClaimed: false
            ),
            DropState(
                dropId: "duplicate",
                accountId: "account",
                progressMinutes: 0,
                requiredMinutes: 60,
                isClaimed: true
            )
        ]

        let deduplicated = DropState.deduplicatedByDropID(states)

        XCTAssertEqual(deduplicated.map(\.dropId), ["duplicate", "other"])
        XCTAssertTrue(deduplicated[0].isClaimed)
    }

    func testMergeInventoryCoalescesDuplicateProgressRecords() {
        let drop = Drop(id: "drop", name: "Drop", requiredMinutes: 60, benefitID: "benefit")
        let campaign = Campaign(
            id: "campaign",
            name: "Campaign",
            game: Game(id: "game", name: "Game"),
            status: .active,
            startDate: Date().addingTimeInterval(-60),
            endDate: Date().addingTimeInterval(3600),
            drops: [drop]
        )
        let snapshot = InventorySnapshot(
            accountId: "account",
            benefitIDs: [],
            progress: [
                Progress(id: "first", dropId: "drop", dropName: "Drop", campaignId: "campaign", currentMinutes: 15, requiredMinutes: 60),
                Progress(id: "second", dropId: "drop", dropName: "Drop", campaignId: "campaign", currentMinutes: 45, requiredMinutes: 60)
            ]
        )

        let merged = DropsService.mergeInventory(snapshot, into: [campaign])

        XCTAssertEqual(merged[0].drops[0].progress?.currentMinutes, 45)
    }
    
    func testDuplicateProgressKeepsExplicitUnclaimedFlagAndBestMinutesInEitherOrder() {
        let start = Date(timeIntervalSince1970: 10_000)
        let drop = Drop(id: "drop", name: "Reward", requiredMinutes: 60, benefitID: "benefit")
        let campaign = Campaign(
            id: "campaign", name: "Campaign", game: Game(id: "game", name: "Game"),
            status: .active, startDate: start, endDate: start.addingTimeInterval(7_200),
            drops: [drop]
        )
        let missing = Progress(
            id: "instance", dropId: drop.id, dropName: drop.name, campaignId: campaign.id,
            currentMinutes: 60, requiredMinutes: 60, isClaimed: nil,
            lastUpdated: start.addingTimeInterval(4_000)
        )

        for minutes in [60, 45] {
            var unclaimed = missing
            unclaimed.isClaimed = false
            unclaimed.currentMinutes = minutes
            unclaimed.lastUpdated = start.addingTimeInterval(3_600)

            for records in [[unclaimed, missing], [missing, unclaimed]] {
                let snapshot = InventorySnapshot(
                    accountId: "account", benefitIDs: [drop.benefitID],
                    benefitAwardedAt: [drop.benefitID: start.addingTimeInterval(60)],
                    progress: records
                )
                let merged = DropsService.mergeInventory(snapshot, into: [campaign])[0].drops[0]
                XCTAssertFalse(merged.isClaimed)
                XCTAssertEqual(merged.progress?.currentMinutes, 60)
                XCTAssertTrue(merged.isClaimable)
            }
        }
    }

    /// A previously claimed generic lootbox can be reused by a later campaign.
    /// The catalogue may contain only the latest occurrence of its benefit ID.
    func testIncompleteUniqueBenefitRemainsUnclaimedDespiteHistoricalAward() {
        let start = Date(timeIntervalSince1970: 10_000)
        let reward = Drop(
            id: "current-epic",
            name: "RoT Epic Lootbox",
            requiredMinutes: 900,
            benefitID: "epic-lootbox"
        )
        let campaign = Campaign(
            id: "current-season",
            name: "S6: Chasing Shadows",
            game: Game(id: "overwatch", name: "Overwatch"),
            status: .active,
            startDate: start,
            endDate: start.addingTimeInterval(90_000),
            drops: [reward]
        )

        // Both partial progress and a fully earned but not yet claimed reward
        // must stay unclaimed, even if an older benefit already exists.
        for minutes in [600, 900] {
            let snapshot = InventorySnapshot(
                accountId: "account",
                benefitIDs: ["epic-lootbox"],
                benefitAwardedAt: ["epic-lootbox": start.addingTimeInterval(-100)],
                progress: [
                    Progress(
                        id: "progress",
                        dropId: reward.id,
                        dropName: reward.name,
                        campaignId: campaign.id,
                        currentMinutes: minutes,
                        requiredMinutes: 900,
                        isClaimed: false
                    )
                ]
            )
            let merged = DropsService.mergeInventory(snapshot, into: [campaign])[0]
            XCTAssertFalse(merged.drops[0].isClaimed)
            XCTAssertEqual(merged.drops[0].progress?.currentMinutes, minutes)
            XCTAssertFalse(merged.isFullyComplete)
            XCTAssertEqual(merged.drops[0].isClaimable, minutes == 900)
        }
    }

    func testMergeInventoryUsesBenefitWhenClaimFlagIsMissing() throws {
        let start = Date(timeIntervalSince1970: 10_000)
        let reward = Drop(id: "drop", name: "Reward", requiredMinutes: 60, benefitID: "benefit")
        let campaign = Campaign(
            id: "campaign",
            name: "Campaign",
            game: Game(id: "game", name: "Game"),
            status: .active,
            startDate: start,
            endDate: start.addingTimeInterval(3_600),
            drops: [reward]
        )
        var sharedCampaign = campaign
        sharedCampaign.drops.append(Drop(
            id: "earlier-drop",
            name: "Earlier reward",
            requiredMinutes: 60,
            benefitID: "benefit",
            dropEndDate: start.addingTimeInterval(30)
        ))
        let authService = TwitchAuthService(clientId: "test_client", tokenStore: TestTokenStore())
        let apiClient = TwitchAPIClient(authService: authService, clientId: "test_client", persistsCampaignCaches: false)

        for flag in [nil, false, true] as [Bool?] {
            var selfData: [String: Any] = [
                "currentMinutesWatched": 60,
                "dropInstanceID": "instance"
            ]
            if let flag { selfData["isClaimed"] = flag }
            let progress = apiClient.parseDropProgress(from: [[
                "id": campaign.id,
                "timeBasedDrops": [[
                    "id": reward.id,
                    "name": reward.name,
                    "requiredMinutesWatched": 60,
                    "self": selfData
                ]]
            ]])
            XCTAssertEqual(try XCTUnwrap(progress.first).reportedIsClaimed, flag)

            let snapshot = InventorySnapshot(
                accountId: "account",
                benefitIDs: ["benefit"],
                benefitAwardedAt: ["benefit": start.addingTimeInterval(60)],
                progress: progress
            )
            // Missing and explicit false must also stay distinct across a cache reload.
            let cached = try JSONDecoder().decode(
                InventorySnapshot.self,
                from: JSONEncoder().encode(snapshot)
            )
            XCTAssertEqual(cached, snapshot)
            for candidate in [campaign, sharedCampaign] {
                let merged = DropsService.mergeInventory(cached, into: [candidate])[0]
                XCTAssertEqual(merged.drops[0].isClaimed, flag ?? true)
                XCTAssertEqual(merged.drops[0].isClaimable, flag == false)
            }
        }
    }

    /// A missing claim flag on a part-watched tier must neither claim that tier nor
    /// make it a possible recipient of the award its sibling received.
    func testPartWatchedDropStaysUnclaimedWhenClaimFlagIsMissing() {
        let start = Date(timeIntervalSince1970: 10_000)
        let short = Drop(id: "short", name: "Pack", requiredMinutes: 60, benefitID: "pack")
        let long = Drop(id: "long", name: "Pack", requiredMinutes: 180, benefitID: "pack")
        let authService = TwitchAuthService(clientId: "test_client", tokenStore: TestTokenStore())
        let apiClient = TwitchAPIClient(authService: authService, clientId: "test_client", persistsCampaignCaches: false)

        let longRow: [String: Any] = [
            "id": long.id, "name": long.name, "requiredMinutesWatched": 180,
            "self": ["currentMinutesWatched": 63, "dropInstanceID": "long-instance"]
        ]
        let unclaimedShortRow: [String: Any] = [
            "id": short.id, "name": short.name, "requiredMinutesWatched": 60,
            "self": ["currentMinutesWatched": 60, "dropInstanceID": "short-instance", "isClaimed": false]
        ]

        func claimedDrops(_ drops: [Drop], rows: [[String: Any]]) -> Set<String> {
            let campaign = Campaign(
                id: "campaign",
                name: "Campaign",
                game: Game(id: "game", name: "Game"),
                status: .active,
                startDate: start,
                endDate: start.addingTimeInterval(90_000),
                drops: drops
            )
            let snapshot = InventorySnapshot(
                accountId: "account",
                benefitIDs: ["pack"],
                benefitAwardedAt: ["pack": start.addingTimeInterval(4_000)],
                progress: apiClient.parseDropProgress(from: [["id": campaign.id, "timeBasedDrops": rows]])
            )
            let merged = DropsService.mergeInventory(snapshot, into: [campaign])[0]
            return Set(merged.drops.filter(\.isClaimed).map(\.id))
        }

        XCTAssertEqual(claimedDrops([short, long], rows: [longRow]), ["short"])
        XCTAssertEqual(claimedDrops([short, long], rows: [unclaimedShortRow, longRow]), [])
        XCTAssertEqual(claimedDrops([long], rows: [longRow]), [])
    }

    func testMissingClaimFlagIsNotPersistenceEquivalentToExplicitFalse() {
        let unknown = Progress(dropId: "drop", campaignId: "campaign", currentMinutes: 60, requiredMinutes: 60, isClaimed: nil)
        var unclaimed = unknown
        unclaimed.isClaimed = false

        XCTAssertFalse(unknown.isPersistenceEquivalent(to: unclaimed))
    }

    func testUniqueBenefitWithoutProgressRejectsAwardBeforeDropStarts() {
        let start = Date(timeIntervalSince1970: 10_000)
        let dropStart = start.addingTimeInterval(100)
        let reward = Drop(
            id: "new-drop",
            name: "Repeat reward",
            requiredMinutes: 60,
            benefitID: "shared-benefit",
            dropStartDate: dropStart
        )
        let campaign = Campaign(
            id: "new-campaign",
            name: "New campaign",
            game: Game(id: "game", name: "Game"),
            status: .active,
            startDate: start,
            endDate: start.addingTimeInterval(3_600),
            drops: [reward]
        )
        let snapshot = InventorySnapshot(
            accountId: "account",
            benefitIDs: ["shared-benefit"],
            benefitAwardedAt: ["shared-benefit": start.addingTimeInterval(50)],
            progress: []
        )
        let merged = DropsService.mergeInventory(snapshot, into: [campaign])[0]
        XCTAssertFalse(merged.drops[0].isClaimed)
        XCTAssertNil(merged.drops[0].progress)
    }

    func testUniqueBenefitWithNoProgressPreservesCurrentLateAndUndatedAwards() {
        let start = Date(timeIntervalSince1970: 10_000)
        let end = start.addingTimeInterval(3_600)
        let reward = Drop(id: "drop", name: "Reward", requiredMinutes: 60, benefitID: "benefit")
        let campaign = Campaign(
            id: "campaign",
            name: "Campaign",
            game: Game(id: "game", name: "Game"),
            status: .active,
            startDate: start,
            endDate: end,
            drops: [reward]
        )
        for awardDate in [start.addingTimeInterval(60), end.addingTimeInterval(60), .distantPast] {
            let snapshot = InventorySnapshot(
                accountId: "account",
                benefitIDs: ["benefit"],
                benefitAwardedAt: ["benefit": awardDate],
                progress: []
            )
            let merged = DropsService.mergeInventory(snapshot, into: [campaign])[0]
            XCTAssertTrue(merged.drops[0].isClaimed)
            XCTAssertEqual(merged.drops[0].progress?.currentMinutes, 60)
        }
    }

    func testUniqueBenefitWithExplicitClaimRemainsClaimed() {
        let start = Date(timeIntervalSince1970: 10_000)
        let reward = Drop(id: "drop", name: "Reward", requiredMinutes: 60, benefitID: "benefit")
        let campaign = Campaign(
            id: "campaign",
            name: "Campaign",
            game: Game(id: "game", name: "Game"),
            status: .active,
            startDate: start,
            endDate: start.addingTimeInterval(3_600),
            drops: [reward]
        )
        let snapshot = InventorySnapshot(
            accountId: "account",
            benefitIDs: ["benefit"],
            progress: [
                Progress(
                    id: "progress",
                    dropId: reward.id,
                    dropName: reward.name,
                    campaignId: campaign.id,
                    currentMinutes: 60,
                    requiredMinutes: 60,
                    isClaimed: true
                )
            ]
        )
        XCTAssertTrue(DropsService.mergeInventory(snapshot, into: [campaign])[0].drops[0].isClaimed)
    }

    func testMergeInventoryClaimedFallback_BenefitIdMatch() async throws {
        let campaignId = "c1"
        let dropId = "d1"
        let benefitId = "b1"
        
        let game = Game(id: "g1", name: "THE FINALS")
        let drop = Drop(
            id: dropId,
            name: "Drop 1",
            requiredMinutes: 60,
            benefitID: benefitId,
            benefitIds: [benefitId]
        )
        
        let campaign = Campaign(
            id: campaignId,
            name: "THE FINALS Release Drops",
            game: game,
            status: .active,
            startDate: Date(),
            endDate: Date(),
            drops: [drop]
        )
        
        let snapshot = InventorySnapshot(
            accountId: "acc1",
            benefitIDs: [benefitId],
            progress: []
        )
        
        let enriched = DropsService.mergeInventory(snapshot, into: [campaign])
        
        // Then
        let updatedDrop = enriched[0].drops[0]
        XCTAssertNotNil(updatedDrop.progress)
        XCTAssertTrue(updatedDrop.isClaimed, "Drop should be claimed via benefitId matching")
    }
    
    func testMergeInventoryClaimedStateUsesAnyKnownBenefitID() async throws {
        let campaignId = "c1"
        let dropId = "d1"
        let primaryBenefitId = "primary_benefit"
        let secondaryBenefitId = "secondary_benefit"
        
        let game = Game(id: "g1", name: "THE FINALS")
        let reward = Reward(id: "r1", type: .inGame, name: "Free Advice", description: "")
        let drop = Drop(
            id: dropId,
            name: "Drop 1",
            requiredMinutes: 60,
            benefitID: primaryBenefitId,
            reward: reward,
            benefitIds: [primaryBenefitId, secondaryBenefitId]
        )
        
        let campaign = Campaign(
            id: campaignId,
            name: "THE FINALS Release Drops",
            game: game,
            status: .active,
            startDate: Date(),
            endDate: Date(),
            drops: [drop]
        )
        
        let snapshot = InventorySnapshot(
            accountId: "acc1",
            benefitIDs: [secondaryBenefitId],
            progress: []
        )

        let enriched = DropsService.mergeInventory(snapshot, into: [campaign])
        
        let updatedDrop = enriched[0].drops[0]
        XCTAssertTrue(updatedDrop.isClaimed, "Claimed state should match any benefit ID attached to the drop")
        XCTAssertEqual(updatedDrop.progress?.currentMinutes, 60)
    }

    func testMergeInventoryClaimedFallback_NoMatch() async throws {
        let campaignId = "c1"
        let dropId = "d1"
        let benefitId = "b1"
        
        let game = Game(id: "g1", name: "THE FINALS")
        let reward = Reward(id: "r1", type: .inGame, name: "Actual Reward Name", description: "")
        let drop = Drop(
            id: dropId,
            name: "Drop Title",
            requiredMinutes: 60,
            benefitID: benefitId,
            reward: reward,
            benefitIds: [benefitId]
        )
        
        let campaign = Campaign(
            id: campaignId,
            name: "THE FINALS Release Drops",
            game: game,
            status: .active,
            startDate: Date(),
            endDate: Date(),
            drops: [drop]
        )
        
        let snapshot = InventorySnapshot(
            accountId: "acc1",
            benefitIDs: ["b2"],
            progress: []
        )

        let enriched = DropsService.mergeInventory(snapshot, into: [campaign])
        
        // Then
        let updatedDrop = enriched[0].drops[0]
        XCTAssertNil(updatedDrop.progress)
        XCTAssertFalse(updatedDrop.isClaimed, "Drop should NOT be claimed")
    }

    /// A real external claim — made in the Twitch UI or on another device — is the merge
    /// changing its mind about a drop, and stall recovery must see it so it does not switch
    /// away from a campaign that is still earning.
    func testExternalClaimIsDetectedAsTheMergeSettlingADropClaimed() {
        let newlyClaimed = Drop(
            id: "new",
            name: "Newly claimed",
            requiredMinutes: 30,
            benefitID: "primary",
            benefitIds: ["primary", "secondary"]
        )
        var alreadyClaimed = Drop(
            id: "old",
            name: "Already claimed",
            requiredMinutes: 30,
            benefitID: "old-benefit"
        )
        alreadyClaimed.isClaimed = true
        let campaign = Campaign(
            id: "campaign",
            name: "Campaign",
            game: Game(id: "game", name: "Game"),
            status: .active,
            startDate: Date().addingTimeInterval(-60),
            endDate: Date().addingTimeInterval(3600),
            drops: [newlyClaimed, alreadyClaimed]
        )
        let snapshot = InventorySnapshot(
            accountId: "account",
            benefitIDs: ["secondary", "old-benefit"],
            progress: []
        )

        let unclaimedBefore = Set(campaign.drops.filter { !$0.isClaimed }.map(\.id))
        let merged = DropsService.mergeInventory(snapshot, into: [campaign])
        let detected = MinerEngine.newlyClaimedDrops(
            in: merged[0].drops,
            unclaimedBeforeMerge: unclaimedBefore
        )
        XCTAssertEqual(detected.map(\.id), ["new"])

        // Idempotent: a second window over the same already-merged state finds nothing new.
        let afterMerge = Set(merged[0].drops.filter { !$0.isClaimed }.map(\.id))
        let again = DropsService.mergeInventory(snapshot, into: merged)
        XCTAssertTrue(
            MinerEngine.newlyClaimedDrops(in: again[0].drops, unclaimedBeforeMerge: afterMerge).isEmpty
        )
    }

    /// Regression: Rainbow Six offers "Esports Pack" at 60, 180 and 360 minutes on one shared
    /// benefit ID. Claiming the 60 puts that ID in inventory while the 360 is still being earned.
    /// Testing the raw benefit IDs called the 360 externally claimed, and because `mergeInventory`
    /// correctly refuses to mark it claimed, the phantom recurred every 15-minute stall window and
    /// reset the counter forever — anti-stall recovery could never run, and miners logged hours of
    /// watching with nothing credited. The unclaimed tier must read as a stall, not a claim.
    func testSharedBenefitAcrossTiersIsNotReportedAsAnExternalClaim() {
        var claimedTier = Drop(
            id: "tier-60",
            name: "Esports Pack",
            requiredMinutes: 60,
            benefitID: "esports-pack",
            benefitIds: ["esports-pack"]
        )
        claimedTier.isClaimed = true
        let earningTier = Drop(
            id: "tier-360",
            name: "Esports Pack",
            requiredMinutes: 360,
            benefitID: "esports-pack",
            benefitIds: ["esports-pack"]
        )
        let campaign = Campaign(
            id: "r6s",
            name: "R6S S2 2026 1",
            game: Game(id: "rainbow6", name: "Rainbow Six Siege"),
            status: .active,
            startDate: Date().addingTimeInterval(-3600),
            endDate: Date().addingTimeInterval(3600),
            drops: [claimedTier, earningTier]
        )
        let snapshot = InventorySnapshot(
            accountId: "account",
            benefitIDs: ["esports-pack"],
            progress: [
                Progress(
                    id: "p-360",
                    dropId: "tier-360",
                    dropName: "Esports Pack",
                    campaignId: "r6s",
                    currentMinutes: 295,
                    requiredMinutes: 360,
                    isClaimed: false
                )
            ]
        )

        let unclaimedBefore = Set(campaign.drops.filter { !$0.isClaimed }.map(\.id))
        let merged = DropsService.mergeInventory(snapshot, into: [campaign])

        XCTAssertFalse(
            merged[0].drops.first { $0.id == "tier-360" }?.isClaimed ?? true,
            "an unclaimed tier sharing a benefit ID must not be marked claimed"
        )
        XCTAssertTrue(
            MinerEngine.newlyClaimedDrops(in: merged[0].drops, unclaimedBeforeMerge: unclaimedBefore).isEmpty,
            "a shared benefit ID must not read as an external claim, or stall recovery never runs"
        )
    }
}

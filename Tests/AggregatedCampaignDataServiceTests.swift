import XCTest
@testable import SwiftMinerCore

final class AggregatedCampaignDataServiceTests: XCTestCase {
    private var accountIds: [String] = []

    override func tearDown() async throws {
        for accountId in accountIds {
            CampaignDiskCache.clear(accountId: accountId)
            InventoryDiskCache.clear(accountId: accountId)
        }
        accountIds.removeAll()
        try await super.tearDown()
    }

    func testUnifiedCampaignAccountStatesRemainAccountSpecificWhenOneMinerClaimed() async throws {
        let suffix = UUID().uuidString
        let claimedAccountId = "claimed-\(suffix)"
        let readyAccountId = "ready-\(suffix)"
        accountIds = [claimedAccountId, readyAccountId]

        let benefitId = "benefit-\(suffix)"
        let campaignId = "campaign-\(suffix)"
        let campaign = Campaign(
            id: campaignId,
            name: "Shared Campaign",
            game: Game(id: "game-\(suffix)", name: "Everyminer Test"),
            startDate: Date().addingTimeInterval(-3600),
            endDate: Date().addingTimeInterval(3600),
            drops: [
                Drop(
                    id: "drop-\(suffix)",
                    name: "Shared Drop",
                    requiredMinutes: 60,
                    benefitID: benefitId
                )
            ],
            isAccountConnected: true
        )

        CampaignDiskCache.save(campaigns: [campaign], accountId: claimedAccountId)
        CampaignDiskCache.save(campaigns: [campaign], accountId: readyAccountId)
        InventoryDiskCache.save(InventorySnapshot(accountId: claimedAccountId, benefitIDs: [benefitId], progress: []))
        InventoryDiskCache.save(InventorySnapshot(accountId: readyAccountId, benefitIDs: [], progress: []))

        let service = AggregatedCampaignDataService()
        await service.registerAccount(
            accountId: claimedAccountId,
            username: "Claimed Miner",
            service: await makeCampaignDataService(accountId: claimedAccountId)
        )
        await service.registerAccount(
            accountId: readyAccountId,
            username: "Ready Miner",
            service: await makeCampaignDataService(accountId: readyAccountId)
        )

        let campaigns = await service.allCampaigns()
        let merged = try XCTUnwrap(campaigns.first { $0.id == campaignId })
        let statesByAccount = Dictionary(uniqueKeysWithValues: merged.accountStates.map { ($0.accountId, $0.miningStatus) })

        XCTAssertEqual(statesByAccount[claimedAccountId], .claimed)
        XCTAssertEqual(statesByAccount[readyAccountId], .ready)
        let mergedDrop = try XCTUnwrap(merged.drops.first)
        XCTAssertEqual(
            mergedDrop.claimedAccountIDs,
            [claimedAccountId],
            "A merged claimed reward must retain the account that supplied the inventory claim."
        )
        XCTAssertEqual(mergedDrop.accountStates?.count, 2)
        XCTAssertEqual(
            mergedDrop.accountStates?.first { $0.accountID == readyAccountId }?.isClaimed,
            false
        )
        XCTAssertFalse(merged.isClaimed, "A campaign is not fully claimed while any registered miner still has unclaimed obtainable drops.")
        XCTAssertFalse(merged.showsInClaimedTab)
        XCTAssertTrue(merged.showsInActiveTab)
    }

    func testSubscriptionCountSurvivesMergedMinerProgress() async throws {
        let first = UUID().uuidString
        let second = UUID().uuidString
        accountIds = [first, second]
        let service = AggregatedCampaignDataService()
        for account in accountIds {
            let campaign = Campaign(
                id: "event", name: "Anniversary", game: Game(id: "g-anniversary", name: "Anniversary Game"),
                startDate: Date().addingTimeInterval(-600), endDate: Date().addingTimeInterval(3600),
                drops: [
                    Drop(id: "gift", name: "Gift", requiredMinutes: 0, requiredSubs: 5),
                    Drop(id: "watch", name: "Watch", requiredMinutes: 60, benefitID: "watch-benefit")
                ]
            )
            CampaignDiskCache.save(campaigns: [campaign], accountId: account)
            InventoryDiskCache.save(InventorySnapshot(
                accountId: account, benefitIDs: account == first ? ["watch-benefit"] : [], progress: []
            ))
            await service.registerAccount(accountId: account, username: "Miner", service: await makeCampaignDataService(accountId: account))
        }
        let events = await service.allCampaigns()
        let event = try XCTUnwrap(events.first)
        let gift = try XCTUnwrap(event.drops.first { $0.id == "gift" })
        XCTAssertEqual(gift.projected(forAccountID: second).requiredSubs, 5)
        let watch = try XCTUnwrap(event.drops.first { $0.id == "watch" })
        XCTAssertTrue(watch.projected(forAccountID: first).isClaimed)
        XCTAssertFalse(watch.projected(forAccountID: second).isClaimed)
        let aggregates = await service.getAllCampaigns()
        let stored = try XCTUnwrap(aggregates.first?.storeCampaign)
        XCTAssertEqual(stored.drops.first { $0.id == "gift" }?.requiredSubs, 5)
    }

    func testStoreProjectionKeepsGameIDWhenAnotherAccountHasRicherArtwork() async throws {
        accountIds = [UUID().uuidString, UUID().uuidString]
        let service = AggregatedCampaignDataService()
        let artwork = try XCTUnwrap(URL(string: "https://example.invalid/art.png"))
        for (index, account) in accountIds.enumerated() {
            let campaign = Campaign(
                id: "event", name: "Tournament",
                game: Game(id: index == 0 ? "42" : "", name: "Game", boxArtURL: index == 0 ? nil : artwork),
                startDate: Date().addingTimeInterval(-600), endDate: Date().addingTimeInterval(3600),
                drops: [Drop(id: "one", name: "Drop", requiredMinutes: 60)]
            )
            CampaignDiskCache.save(campaigns: [campaign], accountId: account)
            await service.registerAccount(accountId: account, username: account, service: await makeCampaignDataService(accountId: account))
        }

        let aggregated = await service.getAllCampaigns()
        let stored = try XCTUnwrap(aggregated.first?.storeCampaign)
        XCTAssertEqual(stored.game.id, "42")
        XCTAssertEqual(stored.game.boxArtURL, artwork)
        let unified = await service.allCampaigns()
        XCTAssertEqual(unified.first?.gameId, "42")
    }

    func testSharedDiscoveryUsesClientDefinitionsAndRepairsInventoryOnlyCampaigns() async throws {
        let game = Game(id: "game", name: "Game")
        let now = Date()
        func campaign(_ id: String, drop: String?, linked: Bool = false) -> Campaign {
            Campaign(
                id: id, name: id, game: game, startDate: now.addingTimeInterval(-600),
                endDate: now.addingTimeInterval(3600),
                drops: drop.map { [Drop(id: $0, name: $0, requiredMinutes: 10)] } ?? [],
                isAccountConnected: linked
            )
        }
        for clientID in [TwitchClientIDs.tv, TwitchClientIDs.web] {
            let auth = TwitchAuthService(clientId: clientID, tokenStore: TestTokenStore())
            let client = TwitchAPIClient(authService: auth, clientId: clientID, session: .shared, persistsCampaignCaches: false)
            let first = await client.reconcileDiscoveredCampaigns(
                dashboard: [campaign("shared", drop: "dashboard")],
                discovered: [campaign("shared", drop: "inventory", linked: true),
                             campaign("only", drop: "remembered"), campaign("only", drop: nil)]
            )
            XCTAssertEqual(first.map(\.id), ["shared", "only"])
            XCTAssertEqual(first.first?.drops.first?.id, clientID == TwitchClientIDs.tv ? "inventory" : "dashboard")
            XCTAssertEqual(first.first?.isAccountConnected, true)

            let degraded = await client.reconcileDiscoveredCampaigns(
                dashboard: [], discovered: [campaign("only", drop: nil)]
            )
            XCTAssertEqual(degraded.first?.drops.first?.id, "remembered")
        }
    }

    func testCampaignDataServiceKeepsDecodedCampaignsInMemoryAfterFirstRead() async throws {
        let suffix = UUID().uuidString
        let accountId = "memory-cache-\(suffix)"
        accountIds = [accountId]
        let campaign = Campaign(
            id: "campaign-\(suffix)",
            name: "Memory Cache Campaign",
            game: Game(id: "game-\(suffix)", name: "Cache Test"),
            startDate: Date().addingTimeInterval(-3600),
            endDate: Date().addingTimeInterval(3600),
            drops: [],
            isAccountConnected: true
        )
        CampaignDiskCache.save(campaigns: [campaign], accountId: accountId)
        let service = await makeCampaignDataService(accountId: accountId)

        let firstRead = await service.allCampaigns().map(\.id)
        XCTAssertEqual(firstRead, [campaign.id])
        CampaignDiskCache.clear(accountId: accountId)

        let secondRead = await service.allCampaigns().map(\.id)
        XCTAssertEqual(
            secondRead,
            [campaign.id],
            "Repeated UI reads should use the decoded actor cache instead of reopening the campaign file."
        )
    }

    func testExternallyClaimedRewardRetainsMinerWhenRemainingRewardNeedsSubscription() async throws {
        let suffix = UUID().uuidString
        let accountId = "partial-\(suffix)"
        accountIds = [accountId]

        let claimedBenefitId = "claimed-benefit-\(suffix)"
        let subscriptionBenefitId = "subscription-benefit-\(suffix)"
        let campaign = Campaign(
            id: "campaign-\(suffix)",
            name: "Badge and Subscription Campaign",
            game: Game(id: "game-\(suffix)", name: "Attribution Test"),
            startDate: Date().addingTimeInterval(-3600),
            endDate: Date().addingTimeInterval(3600),
            drops: [
                Drop(
                    id: "claimed-drop-\(suffix)",
                    name: "Watch Badge",
                    requiredMinutes: 30,
                    benefitID: claimedBenefitId
                ),
                Drop(
                    id: "subscription-drop-\(suffix)",
                    name: "Subscriber Badge",
                    requiredMinutes: 0,
                    benefitID: subscriptionBenefitId,
                    requiredSubs: 1
                )
            ],
            isAccountConnected: false
        )

        CampaignDiskCache.save(campaigns: [campaign], accountId: accountId)
        InventoryDiskCache.save(
            InventorySnapshot(accountId: accountId, benefitIDs: [claimedBenefitId], progress: [])
        )

        let service = AggregatedCampaignDataService()
        await service.registerAccount(
            accountId: accountId,
            username: "External Claim Miner",
            service: await makeCampaignDataService(accountId: accountId)
        )

        let campaigns = await service.allCampaigns()
        let merged = try XCTUnwrap(campaigns.first { $0.id == campaign.id })
        let claimedDrop = try XCTUnwrap(merged.drops.first { $0.id == campaign.drops[0].id })
        let subscriptionDrop = try XCTUnwrap(merged.drops.first { $0.id == campaign.drops[1].id })

        XCTAssertTrue(claimedDrop.isClaimed)
        XCTAssertEqual(claimedDrop.claimedAccountIDs, [accountId])
        XCTAssertEqual(claimedDrop.accountStates?.first?.accountID, accountId)
        XCTAssertFalse(subscriptionDrop.isClaimed)
        XCTAssertTrue(subscriptionDrop.isSubscriptionRequired)
        XCTAssertEqual(merged.accountStates.first?.miningStatus, .blocked)
        XCTAssertFalse(merged.isClaimed)
    }

    /// A TV sign-in can't ask Twitch about links, so a stored `false` isn't an answer
    /// until inventory reports the campaign.
    func testUnreportedLinkIsNotShownAsUnlinked() async throws {
        let tv = UUID().uuidString, dashboard = UUID().uuidString
        accountIds = [tv, dashboard]
        func campaign(_ id: String) -> Campaign {
            Campaign(
                id: id, name: id, game: Game(id: "g", name: "Game"),
                startDate: Date().addingTimeInterval(-600), endDate: Date().addingTimeInterval(3600),
                drops: [Drop(id: "\(id)-drop", name: "Drop", requiredMinutes: 60, benefitID: "\(id)-benefit")],
                isAccountConnected: false
            )
        }
        let campaigns = ["claimed", "open", "reported"].map(campaign)
        let service = AggregatedCampaignDataService()
        for (account, client) in [(tv, TwitchClientIDs.tv), (dashboard, "test_client")] {
            CampaignDiskCache.save(campaigns: campaigns, accountId: account)
            InventoryDiskCache.save(InventorySnapshot(
                accountId: account, benefitIDs: ["claimed-benefit"], progress: [],
                discoveredCampaigns: [campaign("reported")]
            ))
            await service.registerAccount(
                accountId: account, username: account,
                service: await makeCampaignDataService(accountId: account, clientId: client)
            )
        }

        let all = await service.allCampaigns()
        func state(_ id: String, _ account: String) throws -> AccountState {
            let match = try XCTUnwrap(all.first { $0.id == id })
            return try XCTUnwrap(match.accountStates.first { $0.accountId == account })
        }
        XCTAssertEqual(try state("claimed", tv).miningStatus, .claimed)
        XCTAssertEqual(try state("open", tv).miningStatus, .ready)
        XCTAssertTrue(try state("open", tv).isLinkUnreported)
        XCTAssertEqual(try state("reported", tv).miningStatus, .blocked)
        XCTAssertFalse(try state("reported", tv).isLinkUnreported)
        XCTAssertEqual(try state("claimed", dashboard).miningStatus, .claimedUnlinked)
        XCTAssertEqual(try state("open", dashboard).miningStatus, .blocked)
    }

    private func makeCampaignDataService(accountId: String, clientId: String = "test_client") async -> CampaignDataService {
        let authService = TwitchAuthService(clientId: clientId, tokenStore: TestTokenStore())
        let apiClient = TwitchAPIClient(authService: authService, clientId: clientId, session: .shared, persistsCampaignCaches: false)
        let inventoryService = InventoryService(apiClient: apiClient)
        await inventoryService.setAccountId(accountId)
        return CampaignDataService(apiClient: apiClient, inventoryService: inventoryService, accountId: accountId)
    }
}

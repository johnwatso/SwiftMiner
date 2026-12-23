import XCTest
@testable import SwiftMinerCore

/// Covers the drop-aware scheduling helpers: preferring nearly-complete drops
/// and deferring preemption so banked (per-campaign) watch time isn't stranded.
final class MinerSchedulingTests: XCTestCase {

    private let now = Date()
    private let game = Game(id: "g1", name: "Test Game")

    private func drop(
        id: String,
        required: Int,
        current: Int? = nil,
        claimed: Bool = false
    ) -> Drop {
        let progress = current.map {
            Progress(
                id: "p-\(id)", dropId: id, dropName: id,
                campaignId: "c", currentMinutes: $0, requiredMinutes: required
            )
        }
        return Drop(id: id, name: id, requiredMinutes: required, progress: progress, isClaimed: claimed)
    }

    private func campaign(id: String, endsInDays days: Double, drops: [Drop]) -> Campaign {
        Campaign(
            id: id, name: id, game: game, status: .active,
            startDate: now.addingTimeInterval(-3600),
            endDate: now.addingTimeInterval(days * 86_400),
            drops: drops,
            isAccountConnected: true
        )
    }

    // MARK: - minutesToNearestClaim

    func testMinutesToNearestClaim_NoProgress_IsMax() {
        let c = campaign(id: "c", endsInDays: 5, drops: [drop(id: "d1", required: 60)])
        XCTAssertEqual(MinerEngine.minutesToNearestClaim(c), Int.max)
    }

    func testMinutesToNearestClaim_UsesMostAdvancedUnclaimedDrop() {
        let c = campaign(id: "c", endsInDays: 5, drops: [
            drop(id: "d1", required: 60, current: 20),   // 40 remaining
            drop(id: "d2", required: 120, current: 115), // 5 remaining
        ])
        XCTAssertEqual(MinerEngine.minutesToNearestClaim(c), 5)
    }

    func testMinutesToNearestClaim_IgnoresClaimedAndZeroProgressDrops() {
        let c = campaign(id: "c", endsInDays: 5, drops: [
            drop(id: "d1", required: 60, current: 59, claimed: true), // claimed, ignored
            drop(id: "d2", required: 60, current: 0),                 // no progress, ignored
            drop(id: "d3", required: 90, current: 30),                // 60 remaining
        ])
        XCTAssertEqual(MinerEngine.minutesToNearestClaim(c), 60)
    }

    // MARK: - rankCandidates progress tiebreaker

    /// With equal end date and priority, the campaign whose next drop is closer
    /// to completing should sort first — those banked minutes are otherwise at
    /// risk if the game's streams go dark later.
    func testRanking_PrefersCampaignWithNearlyCompleteDrop() {
        let untouched = campaign(id: "c-untouched", endsInDays: 3, drops: [drop(id: "d-u", required: 120)])
        let almostDone = campaign(id: "c-almost", endsInDays: 3, drops: [drop(id: "d-a", required: 120, current: 110)])

        let ranked = MinerEngine.rankCandidates(
            [untouched, almostDone],
            priorityKeys: [], strategy: .mineAll, emptyGameKeys: []
        )
        XCTAssertEqual(ranked.first?.id, "c-almost")
    }

    /// The tiebreaker must not override end date: a sooner-ending campaign still
    /// wins under `.mineAll` even if a later-ending one has more banked progress.
    func testRanking_EndDateStillBeatsProgress() {
        let soonUntouched = campaign(id: "c-soon", endsInDays: 1, drops: [drop(id: "d-s", required: 120)])
        let laterAlmostDone = campaign(id: "c-later", endsInDays: 5, drops: [drop(id: "d-l", required: 120, current: 118)])

        let ranked = MinerEngine.rankCandidates(
            [laterAlmostDone, soonUntouched],
            priorityKeys: [], strategy: .mineAll, emptyGameKeys: []
        )
        XCTAssertEqual(ranked.first?.id, "c-soon")
    }

    // MARK: - Unknown account-link state (TV-client accounts)

    private func unlinkedCampaign(id: String, gameName: String, endsInDays days: Double) -> Campaign {
        Campaign(
            id: id, name: id, game: Game(id: "g-\(gameName)", name: gameName), status: .active,
            startDate: now.addingTimeInterval(-3600),
            endDate: now.addingTimeInterval(days * 86_400),
            drops: [drop(id: "d-\(id)", required: 60)],
            isAccountConnected: false
        )
    }

    /// A campaign of unknown link state is held to the unlinked rule: an unprioritised game is
    /// not mined on the off chance (the TV account that "randomly" mined Escape from Tarkov).
    func testUnknownLinkCampaignForUnprioritisedGameIsNotMined() async {
        let engine = MinerEngine(clientId: "test", tokenStore: InMemoryTokenStore())
        let tarkov = unlinkedCampaign(id: "c-tarkov", gameName: "Escape from Tarkov: Arena", endsInDays: 1)
        await engine._testSetAwaitingLinkState(["c-tarkov"])

        let candidates = await engine.candidateCampaigns(
            from: [tarkov], priorityGames: ["WARDOGS"], excludedGames: [], strategy: .mineAll, logSummary: false
        )
        XCTAssertTrue(candidates.isEmpty)
    }

    /// Twitch links a game account, not a campaign: once inventory shows one linked campaign
    /// for a game, that game's unknown-link campaigns are mined like any linked campaign.
    func testUnknownLinkCampaignIsMinedWhenItsGameIsLinked() async {
        let engine = MinerEngine(clientId: "test", tokenStore: InMemoryTokenStore())
        let linkedGame = Game(id: "g-rust", name: "Rust")
        let started = Campaign(
            id: "c-rust-1", name: "c-rust-1", game: linkedGame, status: .active,
            startDate: now.addingTimeInterval(-3600), endDate: now.addingTimeInterval(86_400),
            drops: [drop(id: "d-r1", required: 60, current: 60, claimed: true)], isAccountConnected: true
        )
        let unknown = Campaign(
            id: "c-rust-2", name: "c-rust-2", game: linkedGame, status: .active,
            startDate: now.addingTimeInterval(-3600), endDate: now.addingTimeInterval(86_400),
            drops: [drop(id: "d-r2", required: 60)], isAccountConnected: false
        )
        await engine._testSetAwaitingLinkState(["c-rust-2"])

        let candidates = await engine.candidateCampaigns(
            from: [started, unknown], priorityGames: [], excludedGames: [], strategy: .mineAll, logSummary: false
        )
        XCTAssertEqual(candidates.map(\.id), ["c-rust-2"])
    }

    /// Creator Drops have no game, so they never choose a channel, even with badge mining
    /// on. Game badge campaigns are still candidates.
    func testCreatorDropsAreNeverMiningCandidates() async {
        let engine = MinerEngine(clientId: "test", tokenStore: InMemoryTokenStore())
        await engine.updateMiningPreferences(priorityGames: [], excludedGames: [], enableBadgesEmotes: true)
        func badgeCampaign(_ id: String, game: Game) -> Campaign {
            Campaign(
                id: id, name: id, game: game, status: .active,
                startDate: now.addingTimeInterval(-3600), endDate: now.addingTimeInterval(86_400),
                drops: [Drop(
                    id: "d-\(id)", name: "Badge", requiredMinutes: 30,
                    reward: Reward(id: "r-\(id)", type: .badge, name: "Badge", description: "")
                )],
                isAccountConnected: true
            )
        }
        let creator = badgeCampaign("c-creator", game: Game(id: "", name: ""))
        let arcRaiders = badgeCampaign("c-arc", game: Game(id: "g-arc", name: "ARC Raiders"))

        let candidates = await engine.candidateCampaigns(
            from: [creator, arcRaiders], priorityGames: [], excludedGames: [], strategy: .mineAll, logSummary: false
        )
        XCTAssertEqual(candidates.map(\.id), ["c-arc"])
    }

    /// Badge mining covers the games this miner linked or prioritised, not every badge on Twitch.
    func testBadgeMiningIsLimitedToLinkedAndPrioritisedGames() async {
        let engine = MinerEngine(clientId: "test", tokenStore: InMemoryTokenStore())
        func badgeCampaign(_ id: String, game: String, linked: Bool) -> Campaign {
            Campaign(
                id: id, name: id, game: Game(id: "g-\(id)", name: game), status: .active,
                startDate: now.addingTimeInterval(-3600), endDate: now.addingTimeInterval(86_400),
                drops: [Drop(
                    id: "d-\(id)", name: "Badge", requiredMinutes: 30,
                    reward: Reward(id: "r-\(id)", type: .badge, name: "Badge", description: "")
                )],
                isAccountConnected: linked
            )
        }
        let campaigns = [
            badgeCampaign("linked", game: "ARC Raiders", linked: true),
            badgeCampaign("prioritised", game: "Rust", linked: false),
            badgeCampaign("neither", game: "Nioh 3", linked: false),
        ]
        func candidates(badges: Bool, _ strategy: MiningStrategy) async -> Set<String> {
            await engine.updateMiningPreferences(
                priorityGames: ["Rust"], excludedGames: [], enableBadgesEmotes: badges
            )
            return Set(await engine.candidateCampaigns(
                from: campaigns, priorityGames: ["Rust"], excludedGames: [], strategy: strategy, logSummary: false
            ).map(\.id))
        }

        for strategy in [MiningStrategy.mineAll, .prioritiseSelected] {
            let mined = await candidates(badges: true, strategy)
            XCTAssertEqual(mined, ["linked", "prioritised"])
        }
        let priorityOnly = await candidates(badges: true, .onlyPriority)
        XCTAssertEqual(priorityOnly, ["prioritised"])
        let off = await candidates(badges: false, .mineAll)
        XCTAssertEqual(off, [])
    }

    /// A prioritised game is mined without a confirmed link, whether unknown or unlinked.
    func testUnknownLinkCampaignForPrioritisedGameIsMined() async {
        let engine = MinerEngine(clientId: "test", tokenStore: InMemoryTokenStore())
        let wanted = unlinkedCampaign(id: "c-wanted", gameName: "Wanted Game", endsInDays: 2)
        await engine._testSetAwaitingLinkState(["c-wanted"])

        let candidates = await engine.candidateCampaigns(
            from: [wanted], priorityGames: ["Wanted Game"], excludedGames: [], strategy: .mineAll, logSummary: false
        )
        XCTAssertEqual(candidates.map(\.id), ["c-wanted"])
    }

    func testWildcardPriorityMinesNewCallOfDutyTitleWithoutAnExactRule() async {
        let engine = MinerEngine(clientId: "test", tokenStore: InMemoryTokenStore())
        let newTitle = unlinkedCampaign(
            id: "c-cod-new",
            gameName: "Call of Duty: Black Ops 7",
            endsInDays: 2
        )

        let candidates = await engine.candidateCampaigns(
            from: [newTitle],
            priorityGames: [GameFamily.callOfDuty.priorityToken],
            excludedGames: [],
            strategy: .onlyPriority,
            logSummary: false
        )

        XCTAssertEqual(candidates.map(\.id), ["c-cod-new"])
    }

    func testGenericWildcardPriorityMinesNewAnnualTitleWithoutAnExactRule() async throws {
        let engine = MinerEngine(clientId: "test", tokenStore: InMemoryTokenStore())
        let newTitle = unlinkedCampaign(
            id: "c-nba-new",
            gameName: "NBA 2K26",
            endsInDays: 2
        )
        let wildcard = try XCTUnwrap(GameWildcard(searchQuery: "NBA"))

        let candidates = await engine.candidateCampaigns(
            from: [newTitle],
            priorityGames: [wildcard.priorityToken],
            excludedGames: [],
            strategy: .onlyPriority,
            logSummary: false
        )

        XCTAssertEqual(candidates.map(\.id), ["c-nba-new"])
    }

    /// Same-game fallbacks follow the same rule.
    func testSameGameFallbackAdmitsUnknownLinkOnlyWhenTheGameIsLinked() {
        let game = Game(id: "g-other", name: "Other Game")
        func make(_ id: String, linked: Bool) -> Campaign {
            Campaign(id: id, name: id, game: game, status: .active,
                     startDate: now.addingTimeInterval(-3600), endDate: now.addingTimeInterval(86_400),
                     drops: [drop(id: "d-\(id)", required: 60)], isAccountConnected: linked)
        }
        let primary = make("c-primary", linked: true)
        let unknown = make("c-unknown", linked: false)

        let withLinkedGame = MinerEngine.sameGameVerificationCandidates(
            primaryCandidates: [primary], allCampaigns: [primary, unknown],
            priorityGames: [], excludedGames: [], strategy: .mineAll,
            includesBadgeAndEmoteCampaigns: true, awaitingLinkState: ["c-unknown"]
        )
        XCTAssertEqual(Set(withLinkedGame.map(\.id)), ["c-primary", "c-unknown"])

        let unlinkedPrimary = make("c-primary", linked: false)
        let withoutLinkedGame = MinerEngine.sameGameVerificationCandidates(
            primaryCandidates: [unlinkedPrimary], allCampaigns: [unlinkedPrimary, unknown],
            priorityGames: [], excludedGames: [], strategy: .mineAll,
            includesBadgeAndEmoteCampaigns: true, awaitingLinkState: ["c-primary", "c-unknown"]
        )
        XCTAssertEqual(withoutLinkedGame.map(\.id), ["c-primary"])
    }

    /// Browse → Live Channels is identical for every account, so one scan serves them all.
    func testSharedDropsDirectoryScansOnceForEveryCaller() async throws {
        let directory = SharedDropsDirectory()
        let calls = ManagedCounter()
        let fetch: @Sendable () async throws -> [SharedDropsDirectory.Entry] = {
            await calls.increment()
            return [SharedDropsDirectory.Entry(gameName: "Rust", channelId: "1")]
        }

        let first = try await directory.channelsByGame(fetch: fetch)
        let second = try await directory.channelsByGame(fetch: fetch)

        XCTAssertEqual(first, second)
        let count = await calls.value
        XCTAssertEqual(count, 1)
    }

    // MARK: - Drop in progress

    /// WARDOGS lists a one-sub, 0-minute reward ahead of its 30-minute watch drop. The card
    /// must follow the watch drop, not report the subscription reward at 0%.
    func testDropInProgressSkipsASubscriptionRewardListedFirst() {
        let subscriptionReward = Drop(id: "warlord", name: "WARLORD", requiredMinutes: 0, requiredSubs: 1)
        let watchDrop = drop(id: "wardog", required: 30, current: 9)
        let c = campaign(id: "c-wardogs", endsInDays: 5, drops: [subscriptionReward, watchDrop])

        XCTAssertEqual(c.dropInProgress?.id, "wardog")
    }

    func testDropInProgressFallsBackToFirstUnclaimedWhenNothingIsEarnable() {
        let subscriptionReward = Drop(id: "warlord", name: "WARLORD", requiredMinutes: 0, requiredSubs: 1)
        let c = campaign(id: "c-sub-only", endsInDays: 5, drops: [subscriptionReward])

        XCTAssertEqual(c.dropInProgress?.id, "warlord")
    }

    // MARK: - shouldDeferPreemption

    func testDeferPreemption_WhenActiveDropNearlyComplete() {
        // 4 minutes left, preemptor ends far in the future → hold and finish.
        XCTAssertTrue(MinerEngine.shouldDeferPreemption(
            remainingMinutesOnActiveDrop: 4,
            preemptorEndDate: now.addingTimeInterval(5 * 86_400),
            now: now
        ))
    }

    func testDeferPreemption_NotWhenActiveDropFarFromDone() {
        // 40 minutes left → let the higher-ranked campaign preempt.
        XCTAssertFalse(MinerEngine.shouldDeferPreemption(
            remainingMinutesOnActiveDrop: 40,
            preemptorEndDate: now.addingTimeInterval(5 * 86_400),
            now: now
        ))
    }

    func testDeferPreemption_NotWhenPreemptorEndsImminently() {
        // Active drop is close, but the preemptor (e.g. a scarce esports window)
        // ends within the hour → take it now rather than strand it.
        XCTAssertFalse(MinerEngine.shouldDeferPreemption(
            remainingMinutesOnActiveDrop: 3,
            preemptorEndDate: now.addingTimeInterval(30 * 60),
            now: now
        ))
    }

    func testDeferPreemption_NotWhenActiveDropProgressUnknown() {
        XCTAssertFalse(MinerEngine.shouldDeferPreemption(
            remainingMinutesOnActiveDrop: nil,
            preemptorEndDate: now.addingTimeInterval(5 * 86_400),
            now: now
        ))
    }

    // MARK: - DropProgressEventTracker.remainingMinutesToNextClaim

    func testTrackerRemainingMinutes_ReflectsMostAdvancedDrop() {
        var tracker = DropProgressEventTracker()
        _ = tracker.observe(DropProgressObservation(
            campaignId: "c1", dropId: "d1", dropLabel: "d1",
            currentMinutes: 20, requiredMinutes: 60, source: .pubSub
        ))
        _ = tracker.observe(DropProgressObservation(
            campaignId: "c1", dropId: "d2", dropLabel: "d2",
            currentMinutes: 55, requiredMinutes: 60, source: .pubSub
        ))
        XCTAssertEqual(tracker.remainingMinutesToNextClaim(campaignId: "c1"), 5)
        XCTAssertNil(tracker.remainingMinutesToNextClaim(campaignId: "other"))
    }

    func testTrackerRemainingMinutes_NilWhenNoProgress() {
        let tracker = DropProgressEventTracker()
        XCTAssertNil(tracker.remainingMinutesToNextClaim(campaignId: "c1"))
    }

    // MARK: - Non-earning campaign cooldown

    func testRegisterGenuineStall_ReachesThresholdAtDefault() {
        var count = 0
        var result = MinerEngine.registerGenuineStall(consecutiveStalls: count)
        XCTAssertEqual(result.updatedCount, 1)
        XCTAssertFalse(result.reachedThreshold)

        count = result.updatedCount
        result = MinerEngine.registerGenuineStall(consecutiveStalls: count)
        XCTAssertEqual(result.updatedCount, 2)
        XCTAssertFalse(result.reachedThreshold)

        count = result.updatedCount
        result = MinerEngine.registerGenuineStall(consecutiveStalls: count)
        XCTAssertEqual(result.updatedCount, 3)
        XCTAssertTrue(result.reachedThreshold, "third consecutive stall should trip the non-earning threshold")
    }

    func testRegisterGenuineStall_RespectsCustomThreshold() {
        let result = MinerEngine.registerGenuineStall(consecutiveStalls: 1, threshold: 2)
        XCTAssertEqual(result.updatedCount, 2)
        XCTAssertTrue(result.reachedThreshold)
    }

    func testIsOnStallCooldown_TrueOnlyWhileActive() {
        let nowTick: UInt64 = 1_000_000_000
        let cooldowns = [
            "active": nowTick + 600_000_000_000,
            "expired": nowTick - 1,
        ]
        XCTAssertTrue(MinerEngine.isOnStallCooldown("active", cooldowns: cooldowns, now: nowTick))
        XCTAssertFalse(MinerEngine.isOnStallCooldown("expired", cooldowns: cooldowns, now: nowTick))
        XCTAssertFalse(MinerEngine.isOnStallCooldown("unknown", cooldowns: cooldowns, now: nowTick))
    }

    func testRepeatedNonEarningRoundsBackOffAndStillRetryAtDeadline() async {
        let clock = StalledSelectionClock()
        let engine = MinerEngine(clientId: "test", tokenStore: InMemoryTokenStore(), runtimeClock: clock.runtime)
        let target = campaign(id: "c", endsInDays: 5, drops: [drop(id: "d", required: 60)])

        for expectedMinutes in [30, 60, 120, 120] {
            let interval = await engine.coolDownNonEarningCampaign(target.id)
            XCTAssertEqual(interval, TimeInterval(expectedMinutes * 60))
            clock.advance(seconds: interval - 1)
            let beforeExpiry = await engine.candidateCampaigns(
                from: [target], priorityGames: [], excludedGames: [], strategy: .mineAll, logSummary: false
            )
            XCTAssertTrue(beforeExpiry.isEmpty)
            clock.advance(seconds: 1)
            let atExpiry = await engine.candidateCampaigns(
                from: [target], priorityGames: [], excludedGames: [], strategy: .mineAll, logSummary: false
            )
            XCTAssertEqual(atExpiry.map(\.id), [target.id])
        }
        let otherCampaignDelay = await engine.coolDownNonEarningCampaign("other")
        let otherAccount = MinerEngine(clientId: "test", tokenStore: InMemoryTokenStore())
        let otherAccountDelay = await otherAccount.coolDownNonEarningCampaign(target.id)
        XCTAssertEqual(otherCampaignDelay, 30 * 60)
        XCTAssertEqual(otherAccountDelay, 30 * 60)
    }

    func testInventoryProgressResetsStallHistoryButFlatReadingsDoNot() async {
        let engine = MinerEngine(clientId: "test", tokenStore: InMemoryTokenStore())
        let target = campaign(id: "c", endsInDays: 5, drops: [drop(id: "d", required: 60, current: 10)])
        let stalledChannel = Channel(id: "stream", login: "stream", displayName: "Stream")
        await engine.noteChannelStall(campaignId: target.id, channel: stalledChannel)
        await engine.coolDownNonEarningCampaign(target.id)
        await engine.coolDownNonEarningCampaign(target.id)
        await engine.coolDownNonEarningCampaign("other")
        await engine._testPrepareInventoryStallRecovery(target)

        func snapshot(_ minutes: Int) -> InventorySnapshot {
            InventorySnapshot(accountId: "test", benefitIDs: [], progress: [
                Progress(id: "p-d", dropId: "d", dropName: "d", campaignId: "c",
                         currentMinutes: minutes, requiredMinutes: 60)
            ])
        }
        let unchanged = await engine.acknowledgeInventoryProgress(
            snapshot(10), campaignId: target.id, context: "test", publishProgressUpdate: false
        )
        XCTAssertFalse(unchanged)
        let unchangedDelay = await engine.campaignStallCooldownIntervals[target.id]
        XCTAssertEqual(unchangedDelay, 60 * 60)

        let advanced = await engine.acknowledgeInventoryProgress(
            snapshot(11), campaignId: target.id, context: "test", publishProgressUpdate: false
        )
        XCTAssertTrue(advanced)
        let streak = await engine.consecutiveStallsByCampaign[target.id]
        let deadline = await engine.campaignStallCooldownUntil[target.id]
        let stillCooling = await engine.isChannelOnStallCooldown(campaignId: target.id, channel: stalledChannel)
        XCTAssertEqual(streak, 0)
        XCTAssertNil(deadline)
        XCTAssertFalse(stillCooling)
        let resetDelay = await engine.coolDownNonEarningCampaign(target.id)
        let otherDelay = await engine.campaignStallCooldownIntervals["other"]
        XCTAssertEqual(resetDelay, 30 * 60)
        XCTAssertEqual(otherDelay, 30 * 60)
    }

    func testTrialRequiresApprovedLiveChannelInTargetGame() {
        let approved = Channel(id: "42", login: "team", displayName: "Team")
        let other = Channel(id: "43", login: "other", displayName: "Other")
        let target = Campaign(
            id: "c", name: "Team", game: game, status: .active,
            startDate: now.addingTimeInterval(-60), endDate: now.addingTimeInterval(600),
            drops: [drop(id: "d", required: 120)], channels: [approved], isAccountConnected: true
        )
        XCTAssertFalse(MinerEngine.canTrial(approved, for: target, liveGames: [:]))
        XCTAssertFalse(MinerEngine.canTrial(approved, for: target, liveGames: ["42": "wrong"]))
        XCTAssertFalse(MinerEngine.canTrial(other, for: target, liveGames: ["43": game.id]))
        XCTAssertTrue(MinerEngine.canTrial(approved, for: target, liveGames: ["42": game.id]))
    }

    func testTrialRequiresNewMinutesOnEarnableTargetDrop() {
        let target = campaign(id: "c", endsInDays: 1, drops: [
            drop(id: "d", required: 120, current: 108),
            drop(id: "claimed", required: 120, current: 10, claimed: true),
            drop(id: "unknown", required: 120)
        ])
        func reading(_ id: String, _ minutes: Int, campaign: String = "c") -> InventorySnapshot {
            InventorySnapshot(accountId: "a", benefitIDs: [], progress: [
                Progress(dropId: id, campaignId: campaign, currentMinutes: minutes, requiredMinutes: 120)
            ])
        }
        var missing = DropTrial(campaign: target, baseline: nil)
        XCTAssertFalse(missing.advanced(in: reading("d", 110)))
        XCTAssertTrue(missing.advanced(in: reading("d", 111)))
        var trial = DropTrial(campaign: target, baseline: reading("d", 110))
        XCTAssertFalse(trial.advanced(in: reading("d", 111, campaign: "other")))
        XCTAssertFalse(trial.advanced(in: reading("unrelated", 80)))
        XCTAssertFalse(trial.advanced(in: reading("claimed", 11)))
        XCTAssertFalse(trial.advanced(in: reading("claimed", 12)))
        XCTAssertFalse(trial.advanced(in: reading("unknown", 90)))
        XCTAssertFalse(trial.advanced(in: reading("d", 109)))
        XCTAssertFalse(trial.advanced(in: reading("d", 110)))
        XCTAssertTrue(trial.advanced(in: reading("d", 111)))
    }

    func testUnverifiedSelectionAbandonsAtProbationLimitOnly() {
        XCTAssertFalse(MinerEngine.shouldAbandonUnverifiedSelection(isUnverified: false, emptyPolls: 100))
        XCTAssertFalse(MinerEngine.shouldAbandonUnverifiedSelection(isUnverified: true, emptyPolls: 2))
        XCTAssertTrue(MinerEngine.shouldAbandonUnverifiedSelection(isUnverified: true, emptyPolls: 3))
    }

    func testFlatProgressPollsCountOnlyIdenticalReadings() {
        let reading = (dropId: "d1", minutes: 412)
        XCTAssertEqual(MinerEngine.flatProgressPolls(previous: nil, current: reading, count: 4), 0)
        XCTAssertEqual(MinerEngine.flatProgressPolls(previous: reading, current: reading, count: 2), 3)
        XCTAssertEqual(
            MinerEngine.flatProgressPolls(previous: reading, current: (dropId: "d1", minutes: 413), count: 5),
            0,
            "Any credited minute restarts the run"
        )
        XCTAssertEqual(
            MinerEngine.flatProgressPolls(previous: reading, current: (dropId: "d2", minutes: 412), count: 5),
            0,
            "A different drop is a new reading, not a flat one"
        )
    }

    func testFlatProgressTriggersStallBeforeTheLongWindow() {
        // The long-standing 15-minute window still applies on its own.
        XCTAssertTrue(MinerEngine.isProgressStalled(stalledMinutes: 15, flatProgressPolls: 0))
        XCTAssertFalse(MinerEngine.isProgressStalled(stalledMinutes: 14, flatProgressPolls: 0))
        // Six flat polls with six quiet minutes is enough.
        XCTAssertTrue(MinerEngine.isProgressStalled(stalledMinutes: 6, flatProgressPolls: 6))
        XCTAssertFalse(MinerEngine.isProgressStalled(stalledMinutes: 6, flatProgressPolls: 5))
        // Flat GQL readings alone must not override real-time credit that reset the stall clock.
        XCTAssertFalse(MinerEngine.isProgressStalled(stalledMinutes: 2, flatProgressPolls: 9))
    }

    func testApprovedChannelsFailOpenOnlyForCurrentCompatibilityFailures() {
        XCTAssertTrue(MinerEngine.shouldOfferUnverifiedApprovedChannels(
            verifiedCount: 0,
            candidateCount: 3,
            compatibilityFailureCount: 3,
            hasReportedProbeFailure: true
        ))
        XCTAssertFalse(MinerEngine.shouldOfferUnverifiedApprovedChannels(
            verifiedCount: 0,
            candidateCount: 3,
            compatibilityFailureCount: 0,
            hasReportedProbeFailure: true
        ), "a stale incident must not turn confirmed-offline channels into live guesses")
        XCTAssertFalse(MinerEngine.shouldOfferUnverifiedApprovedChannels(
            verifiedCount: 0,
            candidateCount: 3,
            compatibilityFailureCount: 2,
            hasReportedProbeFailure: true
        ), "a mixed network/query failure is not proof that every candidate was unverifiable")
        XCTAssertFalse(MinerEngine.shouldOfferUnverifiedApprovedChannels(
            verifiedCount: 0,
            candidateCount: 3,
            compatibilityFailureCount: 3,
            hasReportedProbeFailure: false
        ), "the existing escalation threshold still applies")
    }

    func testApprovedChannelHealthCountsFailedBatchesRatherThanChannels() async {
        let engine = MinerEngine(clientId: "test", tokenStore: InMemoryTokenStore())
        let failure = MinerEngine.ApprovedChannelProbeFailure(
            channel: "OWCS",
            message: "Compatibility update required",
            category: .twitchAPIFailure,
            detail: "Compatibility update required for VideoPlayerStreamInfoOverlayChannel",
            isCompatibility: true
        )
        let oneThirtyChannelBatch = Array(repeating: failure, count: 30)

        await engine.recordApprovedChannelProbeBatch(
            failures: oneThirtyChannelBatch,
            candidateCount: 30,
            verifiedProbes: 0
        )
        let countAfterOneBatch = await engine.consecutiveApprovedChannelProbeFailures
        let reportedAfterOneBatch = await engine.hasReportedApprovedChannelProbeFailure
        XCTAssertEqual(countAfterOneBatch, 1)
        XCTAssertFalse(reportedAfterOneBatch)

        for _ in 0..<2 {
            await engine.recordApprovedChannelProbeBatch(
                failures: oneThirtyChannelBatch,
                candidateCount: 30,
                verifiedProbes: 0
            )
        }
        let countAfterThreeBatches = await engine.consecutiveApprovedChannelProbeFailures
        let reportedAfterThreeBatches = await engine.hasReportedApprovedChannelProbeFailure
        XCTAssertEqual(countAfterThreeBatches, 3)
        XCTAssertTrue(reportedAfterThreeBatches)

        await engine.recordApprovedChannelProbeBatch(
            failures: [failure],
            candidateCount: 2,
            verifiedProbes: 1
        )
        let recoveredCount = await engine.consecutiveApprovedChannelProbeFailures
        let recoveredReported = await engine.hasReportedApprovedChannelProbeFailure
        XCTAssertEqual(recoveredCount, 0)
        XCTAssertFalse(recoveredReported)
    }

    func testRecentPubSubStreamUpEvidenceIsBoundedAndCampaignScoped() {
        let channels = [
            Channel(id: "live", login: "ow_live", displayName: "Live"),
            Channel(id: "expired", login: "ow_old", displayName: "Old"),
            Channel(id: "unknown", login: "ow_unknown", displayName: "Unknown"),
        ]
        let confirmed = MinerEngine.recentRestrictedStreamUpChannelIds(
            in: channels,
            evidence: ["live": 200, "expired": 100, "other-campaign": 300],
            now: 100
        )

        XCTAssertEqual(confirmed, ["live"])
    }

    func testRestrictedWaitWakesOnlyForAnActiveCandidateCampaign() {
        let waiting: Set<String> = ["campaign-a", "campaign-b"]

        XCTAssertFalse(MinerEngine.shouldWakeForRestrictedCampaign(
            waitingCampaignIDs: waiting,
            activeCampaignIDs: ["different-campaign"]
        ))
        XCTAssertFalse(MinerEngine.shouldWakeForRestrictedCampaign(
            waitingCampaignIDs: waiting,
            activeCampaignIDs: []
        ))
        XCTAssertTrue(MinerEngine.shouldWakeForRestrictedCampaign(
            waitingCampaignIDs: waiting,
            activeCampaignIDs: ["different-campaign", "campaign-b"]
        ))
    }

    func testAutomaticClaimInventoryRefreshHonoursItsCadence() {
        let interval: UInt64 = 120

        XCTAssertTrue(MinerEngine.shouldRefreshClaimInventory(
            lastCheck: nil,
            now: 1_000,
            interval: interval,
            forced: false
        ))
        XCTAssertFalse(MinerEngine.shouldRefreshClaimInventory(
            lastCheck: 1_000,
            now: 1_119,
            interval: interval,
            forced: false
        ))
        XCTAssertTrue(MinerEngine.shouldRefreshClaimInventory(
            lastCheck: 1_000,
            now: 1_120,
            interval: interval,
            forced: false
        ))
        XCTAssertTrue(MinerEngine.shouldRefreshClaimInventory(
            lastCheck: 1_119,
            now: 1_120,
            interval: interval,
            forced: true
        ))
    }

    func testFoundationCancellationDoesNotCountAsAProbeFailure() {
        XCTAssertTrue(MinerEngine.isCancellationFailure(CancellationError()))
        XCTAssertTrue(MinerEngine.isCancellationFailure(URLError(.cancelled)))
        XCTAssertFalse(MinerEngine.isCancellationFailure(URLError(.timedOut)))
    }

    func testRestrictedChannelMonitoringRotatesAcrossOverflow() {
        let channelIds = (0..<47).map(String.init)
        var offset = 0
        var visited: Set<String> = []

        for _ in 0..<4 {
            let batch = MinerEngine.rotatingRestrictedChannelMonitoringBatch(
                from: channelIds,
                limit: 20,
                offset: offset
            )
            XCTAssertEqual(batch.channelIds.count, 20)
            XCTAssertEqual(Array(batch.channelIds.prefix(10)), (0..<10).map(String.init))
            visited.formUnion(batch.channelIds)
            offset = batch.nextOffset
        }

        XCTAssertEqual(visited, Set(channelIds))
    }
}

private actor ManagedCounter {
    private(set) var value = 0
    func increment() { value += 1 }
}

extension MinerEngine {
    func _testSetAwaitingLinkState(_ ids: Set<String>) { campaignsAwaitingLinkState = ids }

    func _testPrepareInventoryStallRecovery(_ campaign: Campaign) {
        allCampaigns = [campaign]
        currentChannelLogin = "stream"
        consecutiveStallsByCampaign[campaign.id] = 2
        _ = observeDropProgress(DropProgressObservation(
            campaignId: campaign.id, dropId: "d", dropLabel: "d",
            currentMinutes: 10, requiredMinutes: 60, source: .inventory
        ))
    }
}


/// Reproduces recovery repeatedly choosing the same popular stream despite verified alternatives.
@MainActor
final class StalledChannelSelectionTests: XCTestCase {
    private func campaign(_ id: String = "campaign", channels: [Channel] = []) -> Campaign {
        Campaign(
            id: id, name: id, game: Game(id: "game", name: "Game"), status: .active,
            startDate: Date().addingTimeInterval(-3600), endDate: Date().addingTimeInterval(3600),
            drops: [Drop(id: "drop-\(id)", name: "Drop", requiredMinutes: 60)],
            channels: channels, isAccountConnected: true
        )
    }

    private func channels(_ count: Int = 3) -> [Channel] {
        (0..<count).map { index in
            Channel(id: "id-\(index)", login: "stream-\(index)", displayName: "Stream \(index)",
                    isLive: true, viewerCount: 1000 - index)
        }
    }

    private func engine(clock: RuntimeClock = .continuous, spreading: Bool = false) async -> MinerEngine {
        let engine = MinerEngine(clientId: "test", tokenStore: InMemoryTokenStore(), runtimeClock: clock)
        await engine.updateMiningPreferences(
            priorityGames: [], excludedGames: [], avoidDuplicateStreams: spreading,
            prioritiseFollowedStreamers: true
        )
        return engine
    }

    func testRepeatedStallsTryDifferentStreamsWithAndWithoutSpreading() async {
        for spreading in [false, true] {
            let engine = await engine(spreading: spreading)
            let campaign = campaign()
            let streams = channels()
            for index in 0..<streams.count {
                let selected = await engine.bestVerifiedCampaignMatch(
                    candidates: [campaign], matches: streams.map { (campaign, $0) },
                    relationshipRanks: [streams[0].id: 10]
                )
                XCTAssertEqual(selected?.channel.id, streams[index].id,
                               "Stall recovery must beat viewer and followed-streamer preference")
                await engine.noteChannelStall(campaignId: campaign.id, channel: streams[index])
            }
        }
    }

    func testReservationOnlyReceivesUnstalledAlternatives() async {
        let engine = await engine(spreading: true)
        let campaign = campaign()
        let streams = channels(7)
        await engine.noteChannelStall(campaignId: campaign.id, channel: streams[0])
        await engine.setChannelAssignmentReservationProvider { id, ranked, count in
            XCTAssertEqual(id, campaign.id)
            XCTAssertEqual(ranked, Array(streams.dropFirst()).map(\.id))
            XCTAssertEqual(count, 6)
            return ranked[1]
        }
        let selected = await engine.bestVerifiedCampaignMatch(
            candidates: [campaign], matches: streams.map { (campaign, $0) }, relationshipRanks: [:]
        )
        XCTAssertEqual(selected?.channel.id, streams[2].id)
    }

    func testOccupiedAlternativesStillBeatStalledBestStream() async {
        let engine = await engine(spreading: true)
        let campaign = campaign()
        let streams = channels(6)
        await engine.noteChannelStall(campaignId: campaign.id, channel: streams[0])
        await engine.setChannelAssignmentReservationProvider { _, _, _ in nil }
        let selected = await engine.bestVerifiedCampaignMatch(
            candidates: [campaign], matches: streams.map { (campaign, $0) }, relationshipRanks: [:]
        )
        XCTAssertEqual(selected?.channel.id, streams[1].id)
    }

    func testAllStalledStreamsRemainAvailableAsLastResort() async {
        let engine = await engine()
        let campaign = campaign()
        let streams = channels()
        for stream in streams { await engine.noteChannelStall(campaignId: campaign.id, channel: stream) }
        let selected = await engine.bestVerifiedCampaignMatch(
            candidates: [campaign], matches: streams.map { (campaign, $0) }, relationshipRanks: [:]
        )
        XCTAssertEqual(selected?.channel.id, streams[0].id)
    }

    func testOnlyApprovedStreamKeepsCampaignPriority() async {
        let engine = await engine()
        let streams = channels()
        let primary = campaign("primary", channels: [streams[0]])
        let secondary = campaign("secondary")
        await engine.noteChannelStall(campaignId: primary.id, channel: streams[0])
        let selected = await engine.bestVerifiedCampaignMatch(
            candidates: [primary, secondary],
            matches: [(primary, streams[0]), (secondary, streams[1])], relationshipRanks: [:]
        )
        XCTAssertEqual(selected?.campaign.id, primary.id)
        XCTAssertEqual(selected?.channel.id, streams[0].id)
    }

    func testCooldownExpiresAtItsMonotonicDeadline() async {
        let clock = StalledSelectionClock()
        let engine = await engine(clock: clock.runtime)
        let campaign = campaign()
        let streams = channels()
        await engine.noteChannelStall(campaignId: campaign.id, channel: streams[0])
        clock.advance(seconds: MinerEngine.stalledChannelCooldownInterval - 1)
        var selected = await engine.bestVerifiedCampaignMatch(
            candidates: [campaign], matches: streams.map { (campaign, $0) }, relationshipRanks: [:]
        )
        XCTAssertEqual(selected?.channel.id, streams[1].id)
        clock.advance(seconds: 1)
        selected = await engine.bestVerifiedCampaignMatch(
            candidates: [campaign], matches: streams.map { (campaign, $0) }, relationshipRanks: [:]
        )
        XCTAssertEqual(selected?.channel.id, streams[0].id)
    }

    func testCooldownIsScopedToAccountCampaignAndStableLogin() async {
        let engine = await engine()
        let otherEngine = await self.engine()
        let primary = campaign("primary")
        let secondary = campaign("secondary")
        let streams = channels()
        let unresolved = Channel(id: "STREAM-0", login: " STREAM-0 ", displayName: "Stream 0")
        await engine.noteChannelStall(campaignId: primary.id, channel: unresolved)
        let sameAccount = await engine.bestVerifiedCampaignMatch(
            candidates: [primary], matches: streams.map { (primary, $0) }, relationshipRanks: [:]
        )
        let otherCampaign = await engine.bestVerifiedCampaignMatch(
            candidates: [secondary], matches: streams.map { (secondary, $0) }, relationshipRanks: [:]
        )
        let otherAccount = await otherEngine.bestVerifiedCampaignMatch(
            candidates: [primary], matches: streams.map { (primary, $0) }, relationshipRanks: [:]
        )
        XCTAssertEqual(sameAccount?.channel.id, streams[1].id)
        XCTAssertEqual(otherCampaign?.channel.id, streams[0].id)
        XCTAssertEqual(otherAccount?.channel.id, streams[0].id)
    }

    func testRescanKeepsStallPreferenceUntilTheCurrentStreamActuallyEarns() async {
        let engine = await engine()
        let campaign = campaign()
        let streams = channels()
        await engine.noteChannelStall(campaignId: campaign.id, channel: streams[0])
        await engine.noteChannelStall(campaignId: campaign.id, channel: streams[1])
        await engine.forceRefresh()
        var selected = await engine.bestVerifiedCampaignMatch(
            candidates: [campaign], matches: streams.map { (campaign, $0) }, relationshipRanks: [:]
        )
        XCTAssertEqual(selected?.channel.id, streams[2].id)

        await engine._testCreditCurrentChannel(campaignId: campaign.id, login: streams[0].login)
        selected = await engine.bestVerifiedCampaignMatch(
            candidates: [campaign], matches: streams.map { (campaign, $0) }, relationshipRanks: [:]
        )
        XCTAssertEqual(selected?.channel.id, streams[0].id)
        let otherStillCooling = await engine.isChannelOnStallCooldown(campaignId: campaign.id, channel: streams[1])
        XCTAssertTrue(otherStillCooling, "Credit on one stream does not prove another stream recovered")
    }

    func testVerificationBudgetStartsWithAlternativesAndRespectsApprovedChannels() async {
        let engine = await engine()
        let streams = channels(40)
        let primary = campaign("primary")
        await engine.noteChannelStall(campaignId: primary.id, channel: streams[0])
        let ordered = await engine.prioritizingUnstalledChannels(streams, candidates: [primary])
        let batch = MinerEngine.rotatingVerificationBatch(from: ordered, limit: 30, offset: 0)
        XCTAssertFalse(batch.channels.contains(streams[0]))
        XCTAssertEqual(ordered.last?.id, streams[0].id)

        let restricted = campaign("restricted", channels: [streams[1]])
        let withRestricted = await engine.prioritizingUnstalledChannels(
            streams, candidates: [primary, restricted]
        )
        XCTAssertEqual(withRestricted.last?.id, streams[0].id,
                       "An unrelated approved campaign must not promote an ineligible stalled stream")
        let shared = campaign("shared", channels: [streams[0]])
        let withShared = await engine.prioritizingUnstalledChannels(streams, candidates: [primary, shared])
        XCTAssertEqual(withShared.first?.id, streams[0].id)
    }
}

private final class StalledSelectionClock: @unchecked Sendable {
    private let lock = NSLock()
    private var tick: UInt64 = 0
    var runtime: RuntimeClock {
        RuntimeClock(nowNanoseconds: { self.lock.withLock { self.tick } }, sleepNanoseconds: { _ in })
    }
    func advance(seconds: TimeInterval) {
        lock.withLock { tick += RuntimeClock.nanoseconds(seconds) }
    }
}

extension MinerEngine {
    func _testCreditCurrentChannel(campaignId: String, login: String) {
        currentChannelLogin = login
        noteCampaignProgress(campaignId)
    }
}

extension MinerSchedulingTests {
    func testAuditSharedBenefitDoesNotCompleteMissingTier() async {
        let target = campaign(id: "c", endsInDays: 1, drops: [
            Drop(id: "early", name: "Pack", requiredMinutes: 60, benefitID: "pack"),
            Drop(id: "later", name: "Pack", requiredMinutes: 360, benefitID: "pack")
        ])
        let snapshot = InventorySnapshot(accountId: "a", benefitIDs: ["pack"],
            benefitAwardedAt: ["pack": now], progress: [
                Progress(dropId: "early", campaignId: "c", currentMinutes: 60, requiredMinutes: 60, isClaimed: true)
            ])
        let merged = DropsService.mergeInventory(snapshot, into: [target])
        XCTAssertTrue(merged[0].drops[0].isClaimed)
        let engine = MinerEngine(clientId: "test", tokenStore: InMemoryTokenStore())
        let candidates = await engine.candidateCampaigns(from: merged, priorityGames: [], excludedGames: [], strategy: .mineAll)
        XCTAssertEqual(candidates.flatMap(\.earnableDrops).map(\.id), ["later"])
    }

    func testAuditUnrelatedProgressDoesNotClearActiveStall() async {
        let target = campaign(id: "c", endsInDays: 1, drops: [drop(id: "d", required: 60)])
        let other = campaign(id: "other", endsInDays: 1, drops: [drop(id: "other-d", required: 60)])
        let clock = StalledSelectionClock()
        let engine = MinerEngine(clientId: "test", tokenStore: InMemoryTokenStore(), runtimeClock: clock.runtime)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let client = TwitchAPIClient(authService: TwitchAuthService(clientId: "test", tokenStore: InMemoryTokenStore()),
            clientId: "test", session: session, persistsCampaignCaches: false)
        await engine.auditSeed(target, other: other, client: client)
        clock.advance(seconds: 600)
        await engine.handleDropProgress(DropProgressEvent(dropId: "other-d", currentMinutes: 1, requiredMinutes: 60))
        let elapsed = await engine.progressStallElapsedSeconds()
        let streak = await engine.consecutiveStallsByCampaign["c"]
        XCTAssertEqual(elapsed, 600)
        XCTAssertEqual(streak, 2)
    }

    func testAuditFreshReadOfBankedMinutesDoesNotRestartClock() async {
        let target = campaign(id: "c", endsInDays: 1, drops: [drop(id: "d", required: 60, current: 42)])
        let clock = StalledSelectionClock()
        let engine = MinerEngine(clientId: "test", tokenStore: InMemoryTokenStore(), runtimeClock: clock.runtime)
        await engine.auditSeed(target)
        clock.advance(seconds: 900)
        let snapshot = InventorySnapshot(accountId: "a", benefitIDs: [], progress: [target.drops[0].progress!])
        let advanced = await engine.acknowledgeInventoryProgress(snapshot, campaignId: "c", context: "stall recovery",
            publishProgressUpdate: false)
        XCTAssertFalse(advanced)
        let elapsed = await engine.progressStallElapsedSeconds()
        XCTAssertEqual(elapsed, 900)
    }

    func testAuditMissingGameIDsDoNotBypassSelectedOnly() async {
        func make(_ name: String) -> Campaign {
            Campaign(id: name, name: name, game: Game(id: "", name: name),
                startDate: now.addingTimeInterval(-60), endDate: now.addingTimeInterval(3600),
                drops: [drop(id: "d-" + name, required: 60)], isAccountConnected: false)
        }
        let all = [make("Chosen"), make("Other")]
        let engine = MinerEngine(clientId: "test", tokenStore: InMemoryTokenStore())
        let selected = await engine.candidateCampaigns(from: all, priorityGames: ["Chosen"], excludedGames: [],
            strategy: .onlyPriority)
        XCTAssertEqual(selected.map(\.id), ["Chosen"])
        let expanded = MinerEngine.sameGameVerificationCandidates(primaryCandidates: selected, allCampaigns: all,
            priorityGames: ["Chosen"], excludedGames: [], strategy: .onlyPriority, includesBadgeAndEmoteCampaigns: true)
        XCTAssertEqual(expanded.map(\.id), ["Chosen"])
    }

    func testAuditClaimableTierDoesNotBlockPreemption() {
        var tracker = DropProgressEventTracker()
        for (id, current) in [("ready", 60), ("active", 20)] {
            _ = tracker.observe(DropProgressObservation(campaignId: "c", dropId: id, dropLabel: id,
                currentMinutes: current, requiredMinutes: 60, source: .inventory))
        }
        let remaining = tracker.remainingMinutesToNextClaim(campaignId: "c")
        XCTAssertEqual(remaining, 40)
        XCTAssertFalse(MinerEngine.shouldDeferPreemption(remainingMinutesOnActiveDrop: remaining,
            preemptorEndDate: now.addingTimeInterval(86400), now: now))
    }

    func testAuditExpiredDropDoesNotWinRanking() {
        var expired = drop(id: "expired", required: 60, current: 59)
        expired.dropEndDate = now.addingTimeInterval(-60)
        let far = campaign(id: "far", endsInDays: 1, drops: [expired, drop(id: "long", required: 60, current: 5)])
        let near = campaign(id: "near", endsInDays: 1, drops: [drop(id: "short", required: 60, current: 56)])
        let ranked = MinerEngine.rankCandidates([far, near], priorityKeys: [], strategy: .mineAll, emptyGameKeys: [])
        XCTAssertEqual(ranked.first?.id, "near")
    }
}

private extension MinerEngine {
    func auditSeed(_ target: Campaign, other: Campaign? = nil, client: TwitchAPIClient? = nil) {
        session = MiningSession()
        session?.currentCampaignId = target.id
        session?.currentChannelId = "42"
        allCampaigns = [target] + [other].compactMap { $0 }
        consecutiveStallsByCampaign[target.id] = 2
        if let client { dropsService = DropsService(apiClient: client) }
    }
}

extension MinerSchedulingTests {
    func testOverlappingCampaignsCannotBothReceiveASharedAward() {
        let campaigns = ["one", "two"].map { id in
            campaign(id: id, endsInDays: 1, drops: [
                Drop(id: id, name: "Pack", requiredMinutes: 60, benefitID: "shared")
            ])
        }
        let snapshot = InventorySnapshot(accountId: "a", benefitIDs: ["shared"],
            benefitAwardedAt: ["shared": now], progress: [])
        let merged = DropsService.mergeInventory(snapshot, into: campaigns)
        XCTAssertEqual(merged.flatMap(\.earnableDrops).count, 2)
    }

    func testOnlyNewTargetMinutesResetAWatchAndQueuedOldProgressIsIgnored() async {
        let clock = StalledSelectionClock()
        let target = campaign(id: "c", endsInDays: 1, drops: [drop(id: "d", required: 60, current: 42)])
        let engine = MinerEngine(clientId: "test", tokenStore: InMemoryTokenStore(), runtimeClock: clock.runtime)
        await engine.auditSeed(target)
        await engine.seedWatchProgress(target)
        clock.advance(seconds: 300)
        let old = DropProgressObservation(campaignId: "c", dropId: "d", dropLabel: "d", currentMinutes: 43,
            requiredMinutes: 60, source: .gqlPoll)
        await engine.handle(.gqlProgress(old, generation: UInt64.max))
        let elapsed = await engine.progressStallElapsedSeconds()
        XCTAssertEqual(elapsed, 300)
        let snapshot = InventorySnapshot(accountId: "a", benefitIDs: [], progress: [
            Progress(dropId: "d", campaignId: "c", currentMinutes: 43, requiredMinutes: 60)
        ])
        let advanced = await engine.acknowledgeInventoryProgress(snapshot, campaignId: "c", context: "test",
            publishProgressUpdate: false)
        XCTAssertTrue(advanced)
        let reset = await engine.progressStallElapsedSeconds()
        XCTAssertEqual(reset, 0)
    }
}

extension MinerSchedulingTests {
    func testQuietWatchReconcilesOnlyWhenDueAndRunning() async {
        let clock = StalledSelectionClock()
        let engine = MinerEngine(clientId: "test", tokenStore: InMemoryTokenStore(), runtimeClock: clock.runtime)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        let session = URLSession(configuration: config)
        let account = UUID().uuidString
        defer {
            session.invalidateAndCancel()
            MockURLProtocol.requestHandler = nil
            InventoryDiskCache.clear(accountId: account)
        }
        let reads = Counter()
        MockURLProtocol.requestHandler = { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if String(decoding: request.httpBody ?? Data(), as: UTF8.self).contains("Inventory") {
                _ = reads.next()
            }
            return (response, Data(#"{"data":{"currentUser":{"inventory":{"gameEventDrops":[],"dropCampaignsInProgress":[]},"dropCampaigns":[]}}}"#.utf8))
        }
        let client = TwitchAPIClient(authService: TwitchAuthService(clientId: "test", tokenStore: TestTokenStore()),
            clientId: "test", session: session, persistsCampaignCaches: false)
        let target = campaign(id: "c", endsInDays: 1, drops: [drop(id: "d", required: 60)])
        await engine.auditSeed(target, client: client)
        await engine.beginQuietWatch(account)
        clock.advance(seconds: 299)
        await engine.handle(.reconcileTick)
        XCTAssertEqual(reads.value, 0)
        clock.advance(seconds: 1)
        await engine.handle(.reconcileTick)
        XCTAssertEqual(reads.value, 1)
        await engine.stop()
        clock.advance(seconds: 300)
        await engine.handle(.reconcileTick)
        XCTAssertEqual(reads.value, 1)
    }
}

private extension MinerEngine {
    func beginQuietWatch(_ account: String) async {
        await dropsService.setAccountId(account)
        isRunning = true
        transition(to: .watching)
    }
}

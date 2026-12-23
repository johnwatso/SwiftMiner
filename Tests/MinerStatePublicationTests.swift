import os
import XCTest
@testable import SwiftMiner
@testable import SwiftMinerCore

private extension MinerEngine {
    func setRunningForTesting(_ running: Bool) { isRunning = running }
}

@MainActor
final class MinerStatePublicationTests: XCTestCase {
    private func makeManager() -> MinerManager {
        let manager = MinerManager(clientId: "test", tokenStore: InMemoryTokenStore())
        manager.miners = [.init(
            id: "miner", accountId: "account", username: "tester",
            status: .watching, currentCampaign: "Campaign", currentCampaignId: "campaign",
            isRunning: true, priorityGames: ["Game"]
        )]
        return manager
    }

    /// Reopening the window re-ran launch auto-start against miners that were already
    /// mining; the engine refused, and that refusal marked every miner Blocked.
    func testStartingAMinerThatIsAlreadyRunningLeavesItsStateAlone() async throws {
        let manager = makeManager()
        let engine = MinerEngine(clientId: "test")
        await engine.setRunningForTesting(true)
        manager.engines["miner"] = engine
        let statusChangedAt = manager.miners[0].statusChangedAt

        try await manager.startMiner(
            minerId: "miner", priorityGames: ["Game"], excludedGames: [], strategy: .prioritiseSelected
        )

        XCTAssertEqual(manager.miners[0].status, .watching)
        XCTAssertEqual(manager.miners[0].statusChangedAt, statusChangedAt)
        XCTAssertNotEqual(manager.miners[0].workerState, .failed)
        let stillRunning = await engine.isActive
        XCTAssertTrue(stillRunning)
    }

    func testRepeatedEngineStateDoesNotNotifyConsumersOrResetStatusAge() {
        let manager = makeManager()
        let statusChangedAt = manager.miners[0].statusChangedAt
        let notifications = PublicationCounter()
        manager.onMinersChanged = { notifications.increment() }

        for _ in 0..<100 {
            manager.updateMinerStatus(
                minerId: "miner", status: .watching, currentCampaign: "Campaign",
                currentCampaignId: .some("campaign"), allCampaigns: [],
                isRunning: true, priorityGames: ["Game"], needsAuth: false
            )
        }

        XCTAssertEqual(notifications.value, 0)
        XCTAssertEqual(manager.miners[0].statusChangedAt, statusChangedAt)
    }

    func testActualStatusAndAuthenticationChangesStillNotify() {
        let manager = makeManager()
        let notifications = PublicationCounter()
        manager.onMinersChanged = { notifications.increment() }

        manager.updateMinerStatus(minerId: "miner", status: .authenticating, needsAuth: true)
        XCTAssertEqual(notifications.value, 1)
        XCTAssertEqual(manager.miners[0].status, .authenticating)
        XCTAssertTrue(manager.miners[0].needsAuth)

        manager.updateMinerStatus(minerId: "miner", status: .watching, needsAuth: false)
        XCTAssertEqual(notifications.value, 2)
        XCTAssertFalse(manager.miners[0].needsAuth)
    }

    func testClearingCampaignPublishesOnceAndClearsItsName() {
        let manager = makeManager()
        let notifications = PublicationCounter()
        manager.onMinersChanged = { notifications.increment() }

        manager.updateMinerStatus(minerId: "miner", currentCampaignId: .some(nil))
        manager.updateMinerStatus(minerId: "miner", currentCampaignId: .some(nil))

        XCTAssertEqual(notifications.value, 1)
        XCTAssertNil(manager.miners[0].currentCampaignId)
        XCTAssertNil(manager.miners[0].currentCampaign)
    }

    func testFirstLiveSnapshotPublishesEvenWhenItMatchesProvisionalCampaigns() {
        let manager = makeManager()
        manager.miners[0].campaignsAreProvisional = true
        let notifications = PublicationCounter()
        manager.onMinersChanged = { notifications.increment() }

        manager.updateMinerStatus(minerId: "miner", allCampaigns: [])
        manager.updateMinerStatus(minerId: "miner", allCampaigns: [])

        XCTAssertEqual(notifications.value, 1)
        XCTAssertFalse(manager.miners[0].campaignsAreProvisional)
    }

    func testClaimStateChangePublishesEvenWithTheSameCampaignAndDropIDs() {
        let manager = makeManager()
        var campaign = Campaign(
            id: "campaign", name: "Campaign", game: Game(id: "game", name: "Game"),
            startDate: Date().addingTimeInterval(-3600), endDate: Date().addingTimeInterval(3600),
            drops: [Drop(id: "tier", name: "Pack", requiredMinutes: 60)]
        )
        manager.miners[0].allCampaigns = [campaign]
        let notifications = PublicationCounter()
        manager.onMinersChanged = { notifications.increment() }

        campaign.drops[0].isClaimed = true
        manager.updateMinerStatus(minerId: "miner", allCampaigns: [campaign])
        manager.updateMinerStatus(minerId: "miner", allCampaigns: [campaign])

        XCTAssertEqual(notifications.value, 1)
        XCTAssertTrue(manager.miners[0].allCampaigns[0].drops[0].isClaimed)
    }
}

private final class PublicationCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}

@MainActor
final class MinerAccountLifecycleTests: XCTestCase {
    private func account(_ id: String) -> Account {
        Account(id: id, username: "user-" + id, accessToken: "test", refreshToken: "grant",
                tokenExpiry: Date().addingTimeInterval(3600), scopes: [])
    }

    func testRemoveRetryMustNotReportSuccessWithASavedReconnection() async throws {
        let store = TestTokenStore()
        let manager = MinerManager(clientId: "test", tokenStore: store)
        func fixture(_ token: String) -> Account {
            Account(id: "review-fake", username: "fixture", accessToken: token, refreshToken: "",
                    tokenExpiry: Date().addingTimeInterval(3600), scopes: [])
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { MockURLProtocol.requestHandler = nil; MockURLProtocol.lastRequest = nil; session.invalidateAndCancel() }
        MockURLProtocol.requestHandler = { _ in throw URLError(.notConnectedToInternet) }
        let original = fixture("old")
        try await store.save(account: original)
        let id = try manager.addAccount(original)
        manager.onAccountRemoved = { _ in throw CocoaError(.fileWriteNoPermission) }
        let partial = await manager.removeAccount(minerId: id, revocationSession: session)
        XCTAssertFalse(partial)
        let left = try await store.loadAllAccounts()
        XCTAssertTrue(left.isEmpty)
        // App sign-ins must check with the manager before committing credentials.
        let updated = fixture("new")
        do {
            try await manager.saveSignIn(updated, reconnectingMinerId: id)
            XCTFail("A pending removal must reject a late sign-in before saving")
        } catch TwitchMinerError.sessionNotStarted {}
        let rejected = try await store.loadAllAccounts()
        XCTAssertTrue(rejected.isEmpty)
        // Simulate a sign-in already saved by another writer.
        try await store.save(account: updated)
        do {
            try await manager.replaceAuthentication(for: id, with: updated)
        } catch TwitchMinerError.sessionNotStarted {}
        manager.onAccountRemoved = { _ in }
        let success = await manager.removeAccount(minerId: id, revocationSession: session)
        let after = MinerManager(clientId: "test", tokenStore: store)
        await after.setup()
        XCTAssertFalse(success)
        XCTAssertEqual(manager.miners.map(\.accountId), [updated.id])
        XCTAssertEqual(after.miners.map(\.accountId), [updated.id])
        let retained = try await store.loadAccount(twitchUserId: updated.id)
        XCTAssertEqual(retained?.accessToken, updated.accessToken)
    }

    private func fixture(_ id: String, host: Bool = false, token: String = "old") -> Account {
        Account(id: id, username: id, nickname: host ? "Original" : nil,
                ownerDiscordId: host ? "former-owner" : nil, accessToken: token,
                refreshToken: "grant", tokenExpiry: .distantFuture, scopes: [],
                isOperator: host, authenticationContext: .device(clientID: "test"))
    }

    func testReconnectMustPreserveTheLatestHostNicknameAndUnlink() async throws {
        let store = KeychainAccountStore(service: "com.swiftminer.tests.reconnect.\(UUID().uuidString)")
        addTeardownBlock {
            try await store.deleteAccount(twitchUserId: "first")
            try await store.deleteAccount(twitchUserId: "second")
        }
        let manager = MinerManager(clientId: "test", tokenStore: store)
        let a = fixture("first", host: true), b = fixture("second")
        try await store.save(account: a)
        try await store.save(account: b)
        let first = try manager.addAccount(a), second = try manager.addAccount(b)
        let login = fixture("first", host: true, token: "fresh")
        // A Host transfer and local edits finish between the identity lookup and the sign-in save.
        await manager.updateMinerOperatorStatus(minerId: second, isOperator: true)
        try await store.updateNickname(twitchUserId: a.id, nickname: "Current")
        _ = try await store.updateExistingAccount(twitchUserId: a.id, change: .discordOwner(nil))
        let before = try await store.loadAllAccounts()
        XCTAssertEqual(before.filter(\.isOperator).map(\.id), [b.id])
        let committed = try await manager.saveSignIn(login, reconnectingMinerId: first)
        let rows = try await store.loadAllAccounts()
        let updated = try XCTUnwrap(rows.first { $0.id == a.id })
        XCTAssertEqual(committed, updated)
        XCTAssertEqual(updated.accessToken, "fresh")
        XCTAssertEqual(rows.filter(\.isOperator).map(\.id).sorted(), [b.id])
        XCTAssertEqual(updated.nickname, "Current")
        XCTAssertNil(updated.ownerDiscordId)
    }

    func testSetupCanRetryAfterTemporaryStoreFailure() async throws {
        let store = TestTokenStore()
        try await store.save(account: fixture("saved"))
        let manager = MinerManager(clientId: "test", tokenStore: store)
        await store.failLoads(with: CocoaError(.fileReadNoPermission))
        await manager.setup()
        XCTAssertEqual(manager.accountLoadState, .failed)
        XCTAssertTrue(manager.miners.isEmpty)
        await store.failLoads(with: nil)
        let readable = try await store.loadAllAccounts()
        XCTAssertEqual(readable.map(\.id), ["saved"])
        await manager.setup()
        XCTAssertEqual(manager.accountLoadState, .ready)
        await manager.setup()
        XCTAssertEqual(manager.miners.map(\.accountId), ["saved"])
    }

    func testConcurrentSetupJoinsTheSameAccountRead() async throws {
        let store = TestTokenStore()
        try await store.save(account: fixture("saved"))
        let manager = MinerManager(clientId: "test", tokenStore: store)
        let waiting = expectation(description: "Shared account read")
        let (stream, signal) = AsyncStream<Void>.makeStream()
        await store.onNextAccountRead {
            waiting.fulfill()
            for await _ in stream { break }
        }
        let first = Task { await manager.setup() }
        await fulfillment(of: [waiting], timeout: 3)
        let release = Task { @MainActor in signal.finish() }
        await manager.setup()
        XCTAssertEqual(manager.accountLoadState, .ready)
        XCTAssertEqual(manager.miners.map(\.accountId), ["saved"])
        await release.value
        await first.value
        let reads = await store.loadCount
        XCTAssertEqual(reads, 1)
    }

    func testAuditImportDuringOverviewRestart() async throws {
        let store = TestTokenStore()
        let manager = MinerManager(clientId: "test", tokenStore: store)
        await manager.setup()
        let ids = ["first", "second"]
        manager.miners = ids.map { .init(id: $0, accountId: $0, username: $0) }
        for id in ids { manager.engines[id] = MinerEngine(clientId: "test", tokenStore: store) }
        let settings = Settings.shared
        settings.resetToDefaults()
        let navigation = NavigationModel(clientId: "test", minerManager: manager)
        defer { navigation.stopBackgroundWork(); settings.resetToDefaults() }
        settings.antiStallRecoveryEnabled = false
        settings.showClaimNotifications = false
        settings.enableBadgesEmotes = true
        let backup = try settings.exportBackupData()
        settings.enableBadgesEmotes = false
        let waiting = expectation(description: "First worker reading empty test store")
        let (stream, signal) = AsyncStream<Void>.makeStream()
        await store.onNextAccountRead {
            waiting.fulfill()
            for await _ in stream { break }
        }
        let batch = Task {
            await manager.startAll(restart: true, priorityGames: [], excludedGames: [],
                strategy: .mineAll, enableBadgesEmotes: false, antiStallRecoveryEnabled: false)
        }
        await fulfillment(of: [waiting], timeout: 3)
        defer { signal.finish() }
        try await navigation.importSettingsBackup(backup)
        XCTAssertTrue(manager.currentEnableBadgesEmotes)
        let second = try XCTUnwrap(manager.engines["second"])
        let before = await second.enableBadgesEmotes
        XCTAssertTrue(before)
        signal.finish()
        await batch.value
        let after = await second.enableBadgesEmotes
        XCTAssertTrue(settings.enableBadgesEmotes)
        XCTAssertTrue(manager.currentEnableBadgesEmotes, "Manager reverted imported preference")
        XCTAssertTrue(after, "Second worker reverted imported preference")
        await manager.stopAll()
    }

    func testStopAllCancelsPendingStartsInTheBatch() async throws {
        try await checkStopDuringFirstStart(launch: false)
    }

    func testStopAllCancelsPendingStartsDuringLaunch() async throws {
        try await checkStopDuringFirstStart(launch: true)
    }

    func testStopAllCancelsPendingStartsDuringOverviewRestart() async throws {
        try await checkStopDuringFirstStart(launch: false, restart: true)
    }

    private func checkStopDuringFirstStart(launch: Bool, restart: Bool = false) async throws {
        let store = TestTokenStore()
        let manager = MinerManager(clientId: "test", tokenStore: store)
        await manager.setup()
        let ids = ["first", "second"]
        manager.miners = ids.map { .init(id: $0, accountId: $0, username: $0) }
        for id in ids {
            manager.engines[id] = MinerEngine(clientId: "test", tokenStore: store)
        }
        let waiting = expectation(description: "First worker is reading the empty test store")
        let (stream, signal) = AsyncStream<Void>.makeStream()
        await store.onNextAccountRead {
            waiting.fulfill()
            for await _ in stream { break }
        }
        let batch = Task {
            if launch {
                await manager.setup(autoStart: true, priorityGames: ["sentinel"], excludedGames: [],
                                    strategy: .mineAll, enableBadgesEmotes: false, antiStallRecoveryEnabled: false)
            } else {
                await manager.startAll(restart: restart, priorityGames: ["sentinel"], excludedGames: [],
                                       strategy: .mineAll, antiStallRecoveryEnabled: false)
            }
        }
        await fulfillment(of: [waiting], timeout: 3)
        await manager.stopAll()
        XCTAssertEqual(manager.getMiner(id: "second")?.status, .idle)
        signal.finish()
        await batch.value
        XCTAssertEqual(manager.getMiner(id: "second")?.status, .idle)
        XCTAssertEqual(manager.getMiner(id: "second")?.priorityGames, [])

        // A new user action after Stop All may start the remaining worker.
        manager.miners.removeFirst()
        await manager.startAll(priorityGames: ["new batch"], excludedGames: [],
                               strategy: .mineAll, antiStallRecoveryEnabled: false)
        XCTAssertEqual(manager.getMiner(id: "second")?.priorityGames, ["new batch"])
    }

    func testStopDuringAccountLoadCancelsLaunchButStillLoadsAccounts() async throws {
        let store = TestTokenStore()
        let manager = MinerManager(clientId: "test", tokenStore: store)
        let waiting = expectation(description: "Loading accounts")
        let (stream, signal) = AsyncStream<Void>.makeStream()
        await store.onNextAccountRead {
            waiting.fulfill()
            for await _ in stream { break }
        }
        let launch = Task {
            await manager.setup(autoStart: true, priorityGames: ["old"], excludedGames: [],
                                strategy: .mineAll, enableBadgesEmotes: false, antiStallRecoveryEnabled: false)
        }
        await fulfillment(of: [waiting], timeout: 3)
        XCTAssertEqual(manager.accountLoadState, .loading)
        await manager.stopAll()
        manager.miners = [.init(id: "second", accountId: "second", username: "second")]
        manager.engines["second"] = MinerEngine(clientId: "test", tokenStore: store)
        signal.finish()
        await launch.value
        XCTAssertEqual(manager.accountLoadState, .ready)
        XCTAssertEqual(manager.getMiner(id: "second")?.status, .idle)
    }

    func testReconnectCannotOverwriteAnUnreadableRecordOrRecreateAMissingOne() async throws {
        let store = TestTokenStore()
        let manager = MinerManager(clientId: "test", tokenStore: store)
        let original = fixture("saved", host: true)
        try await store.save(account: original)
        let id = try manager.addAccount(original)
        let login = fixture("saved", token: "new")
        await store.failLoads(with: CocoaError(.fileReadNoPermission))
        do {
            try await manager.saveSignIn(login, reconnectingMinerId: id)
            XCTFail("An unreadable account must not be overwritten")
        } catch let error as CocoaError {
            XCTAssertEqual(error.code, .fileReadNoPermission)
        }
        await store.failLoads(with: nil)
        let after = try await store.loadAccount(twitchUserId: original.id)
        XCTAssertEqual(original, after)
        try await store.deleteAccount(twitchUserId: original.id)
        do {
            try await manager.saveSignIn(login, reconnectingMinerId: id)
            XCTFail("A reconnect must not recreate a deleted account")
        } catch TwitchMinerError.sessionNotStarted {}
        let rows = try await store.loadAllAccounts()
        XCTAssertTrue(rows.isEmpty)
    }

    func testOperatorTransferStaysWithRequestedID() async throws {
        let store = TestTokenStore()
        let manager = MinerManager(clientId: "test", tokenStore: store)
        let accounts = ["old", "target", "bystander", "arrival"].map { name in
            Account(id: name, username: name, accessToken: "test", refreshToken: "",
                    tokenExpiry: Date().addingTimeInterval(3600), scopes: [], isOperator: name == "old")
        }
        for item in accounts.prefix(3) {
            try await store.save(account: item)
            _ = try manager.addAccount(item)
        }
        let old = try XCTUnwrap(manager.miners.first { $0.accountId == "old" }?.id)
        let target = try XCTUnwrap(manager.miners.first { $0.accountId == "target" }?.id)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { MockURLProtocol.requestHandler = nil; MockURLProtocol.lastRequest = nil; session.invalidateAndCancel() }
        MockURLProtocol.requestHandler = { _ in throw URLError(.notConnectedToInternet) }
        // Change the collection during the awaited write that clears the previous Host.
        await store.onNextOperatorWrite {
            let removed = await manager.removeAccount(minerId: old, revocationSession: session)
            XCTAssertTrue(removed)
            try await store.save(account: accounts[3])
            _ = try manager.addAccount(accounts[3])
        }
        await manager.updateMinerOperatorStatus(minerId: target, isOperator: true)
        let persisted = try await store.loadAllAccounts()
        XCTAssertEqual(persisted.filter(\.isOperator).map(\.id), ["target"])
        XCTAssertEqual(manager.miners.filter(\.isOperator).map(\.accountId), ["target"])
    }

    func testStopDuringCredentialLoadDoesNotRestartOrMarkTheWorkerFailed() async throws {
        let store = TestTokenStore()
        let manager = MinerManager(clientId: "test", tokenStore: store)
        manager.miners = [.init(id: "pending", accountId: "fixture", username: "fixture")]
        let engine = MinerEngine(clientId: "test", tokenStore: store)
        manager.engines["pending"] = engine
        let waiting = expectation(description: "Loading saved credentials")
        let (resume, signal) = AsyncStream<Void>.makeStream()
        await store.onNextAccountRead {
            waiting.fulfill()
            for await _ in resume { break }
        }
        let startup = Task {
            try await manager.startMiner(minerId: "pending", priorityGames: [], excludedGames: [],
                                         strategy: .mineAll, antiStallRecoveryEnabled: false)
        }
        await fulfillment(of: [waiting], timeout: 3)
        await manager.stopAll()
        signal.finish()
        do {
            try await startup.value
            XCTFail("A stopped worker finished startup")
        } catch is CancellationError {}
        let running = await engine.isActive
        XCTAssertFalse(running)
        XCTAssertEqual(manager.getMiner(id: "pending")?.status, .idle)
        XCTAssertNotEqual(manager.getMiner(id: "pending")?.workerState, .failed)
    }

    func testFailedHostTransferLeavesTheCurrentHostSelected() async throws {
        let store = TestTokenStore()
        let manager = MinerManager(clientId: "test", tokenStore: store)
        for name in ["existing", "requested"] {
            let saved = Account(id: name, username: name, accessToken: "fake", refreshToken: "",
                                tokenExpiry: .distantFuture, scopes: [], isOperator: name == "existing")
            try await store.save(account: saved)
            try manager.addAccount(saved)
        }
        await store.onNextOperatorWrite { throw CocoaError(.fileWriteNoPermission) }
        await manager.updateMinerOperatorStatus(minerId: manager.miners[1].id, isOperator: true)
        XCTAssertEqual(manager.miners.filter(\.isOperator).map(\.accountId), ["existing"])
    }

    func testEngineUsesManagerStore() async throws {
        let saved = account("shared-store")
        let store = InMemoryTokenStore(accounts: [saved])
        let manager = MinerManager(clientId: "test", tokenStore: store)
        let id = try manager.addAccount(saved)
        let engine = try XCTUnwrap(manager.getEngine(minerId: id))
        let accounts = try await engine.authService.loadAllAccounts()
        XCTAssertEqual(accounts.map(\.id), [saved.id])
    }

    func testFailedDeletionKeepsStoppedAccountAndOfflineRetryRemovesIt() async throws {
        let store = TestTokenStore()
        let saved = account("remove")
        try await store.save(account: saved)
        let manager = MinerManager(clientId: "test", tokenStore: store)
        let id = try manager.addAccount(saved)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        let session = URLSession(configuration: config)
        defer {
            MockURLProtocol.requestHandler = nil
            MockURLProtocol.lastRequest = nil
            session.invalidateAndCancel()
        }
        MockURLProtocol.requestHandler = { _ in
            XCTFail("Do not revoke a grant if local deletion failed")
            throw URLError(.notConnectedToInternet)
        }
        manager.onAccountRemoved = { _ in XCTFail("Identity cleanup must wait for local deletion") }
        await store.simulateFailures(deletes: true)
        let removed = await manager.removeAccount(minerId: id, revocationSession: session)
        XCTAssertFalse(removed)
        XCTAssertEqual(manager.getMiner(id: id)?.isRunning, false)
        let persisted = try await store.loadAllAccounts()
        XCTAssertEqual(persisted.map(\.id), [saved.id])

        await store.simulateFailures()
        MockURLProtocol.requestHandler = { _ in throw URLError(.notConnectedToInternet) }
        manager.onAccountRemoved = { _ in throw CocoaError(.fileWriteNoPermission) }
        let partial = await manager.removeAccount(minerId: id, revocationSession: session)
        XCTAssertFalse(partial)
        XCTAssertNotNil(manager.getMiner(id: id))
        XCTAssertEqual(MockURLProtocol.lastRequest?.url?.path, "/oauth2/revoke")
        manager.onAccountRemoved = { accountID in XCTAssertEqual(accountID, saved.id) }
        let retried = await manager.removeAccount(minerId: id, revocationSession: session)
        XCTAssertTrue(retried)
        XCTAssertTrue(manager.miners.isEmpty)
        let reloaded = MinerManager(clientId: "test", tokenStore: store)
        await reloaded.setup()
        XCTAssertTrue(reloaded.miners.isEmpty)
    }

    func testRecoveryUsesEachMinersOwnPrioritiesIncludingAnEmptyList() async throws {
        let manager = MinerManager(clientId: "test", tokenStore: InMemoryTokenStore())
        manager.miners = [
            .init(id: "shared", accountId: "1", username: "first"),
            .init(id: "off", accountId: "2", username: "second")
        ]
        // Empty stores stop startup at the credential check after applying preferences.
        for miner in manager.miners {
            manager.engines[miner.id] = MinerEngine(clientId: "test", tokenStore: InMemoryTokenStore())
        }
        await manager.updateMiningPreferences(
            priorityGamesForMiner: { $0.id == "shared" ? ["Shared Game"] : [] },
            excludedGames: [], strategy: .mineAll, enableBadgesEmotes: false,
            showClaimNotifications: false, avoidDuplicateStreams: true,
            prioritiseFollowedStreamers: false, failoverStreamers: []
        )
        for id in ["off", "shared"] {
            let engine = try XCTUnwrap(manager.engines[id])
            await manager.performRecoveryAction(.init(minerId: id, stage: .restart, reason: "test", attempt: 2))
            let priorities = await engine.priorityGames
            XCTAssertEqual(priorities, id == "off" ? [] : ["Shared Game"])
        }
        // Switch the opt-out just before recovery, then restart in the opposite order.
        manager.updatePriorityGames(resolving: { $0.id == "shared" ? [] : ["Other Game"] })
        for id in ["shared", "off"] {
            let engine = try XCTUnwrap(manager.engines[id])
            await manager.performRecoveryAction(.init(minerId: id, stage: .restart, reason: "test", attempt: 2))
            let priorities = await engine.priorityGames
            XCTAssertEqual(priorities, id == "shared" ? [] : ["Other Game"])
        }
        await manager.updateAntiStallRecovery(enabled: false)
    }

    func testBulkStartHonorsOptOut() async throws {
        let manager = MinerManager(clientId: "test", tokenStore: InMemoryTokenStore())
        manager.miners = [.init(id: "off", accountId: "2", username: "second")]
        let engine = MinerEngine(clientId: "test", tokenStore: InMemoryTokenStore())
        manager.engines["off"] = engine
        await manager.startAll(priorityGames: ["Shared Game"], excludedGames: [], strategy: .mineAll,
                               antiStallRecoveryEnabled: false, priorityGamesForMiner: { _ in [] })
        let priorities = await engine.priorityGames
        XCTAssertEqual(priorities, [])
    }
}

private extension MinerEngine {
    func seedAuditWarning() {
        allCampaigns = [Campaign(id: "c", name: "Launch", game: Game(id: "12", name: "Game"),
            startDate: Date().addingTimeInterval(-60), endDate: Date().addingTimeInterval(3600),
            drops: [Drop(id: "d", name: "Watch", requiredMinutes: 60)])]
        priorityGames = ["Game"]
        warnedUnlinkedPriorityGames = ["game"]
    }

    func setCampaignsForTesting(_ campaigns: [Campaign]) { allCampaigns = campaigns }
}

/// An engine's callbacks outlive the miner they were wired for unless the manager lets go of
/// them: they used to capture the engine strongly, so every removed account leaked its engine,
/// and a callback queued just before removal still rewrote the miner's state afterwards.
@MainActor
final class MinerEngineLifecycleTests: XCTestCase {
    private func account(_ id: String) -> Account {
        Account(id: id, username: "user-" + id, accessToken: "test", refreshToken: "grant",
                tokenExpiry: Date().addingTimeInterval(3600), scopes: [])
    }

    private func campaign(_ id: String, drops: [Drop]) -> Campaign {
        Campaign(
            id: id, name: "Campaign " + id, game: Game(id: "game", name: "Game"),
            startDate: Date().addingTimeInterval(-3600), endDate: Date().addingTimeInterval(3600),
            drops: drops
        )
    }

    private func claimedDrop(_ id: String) -> Drop {
        var drop = Drop(id: id, name: "Pack", requiredMinutes: 60)
        drop.isClaimed = true
        return drop
    }

    private func offlineSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        MockURLProtocol.requestHandler = { _ in throw URLError(.notConnectedToInternet) }
        let session = URLSession(configuration: config)
        addTeardownBlock {
            MockURLProtocol.requestHandler = nil
            MockURLProtocol.lastRequest = nil
            session.invalidateAndCancel()
        }
        return session
    }

    private func waitUntil(
        _ description: String,
        timeout: TimeInterval = 2,
        _ condition: () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return XCTFail("Timed out waiting for \(description)") }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func testUnreadableStoreDoesNotDemandReauthentication() async throws {
        let store = TestTokenStore()
        await store.failLoads(with: CocoaError(.fileReadNoPermission))
        let engine = MinerEngine(clientId: "test", tokenStore: store)
        do {
            try await engine.start()
            XCTFail("Missing storage access must abort startup")
        } catch let error as TwitchMinerError {
            guard case .keychainError = error else { return XCTFail("Unexpected failure: \(error)") }
            XCTAssertFalse(MinerEngine.requiresManualReauthentication(error))
        }
        let active = await engine.isActive
        XCTAssertFalse(active)
    }

    func testRemovingAnAccountReleasesItsEngine() async throws {
        let store = TestTokenStore()
        let manager = MinerManager(clientId: "test", tokenStore: store)
        let saved = account("released-\(UUID().uuidString)")
        try await store.save(account: saved)
        let id = try manager.addAccount(saved)
        weak var released: MinerEngine?
        do { released = try XCTUnwrap(manager.getEngine(minerId: id)) }
        manager.onAccountRemoved = { _ in }

        let removed = await manager.removeAccount(minerId: id, revocationSession: offlineSession())
        await manager.dataCoordinator.drainPendingCoordination()

        XCTAssertTrue(removed)
        XCTAssertNil(manager.getEngine(minerId: id))
        try await waitUntil("the removed engine to be released") { released == nil }
    }

    func testRemovingAnAccountClearsItsEngineCallbacks() async throws {
        let store = TestTokenStore()
        let manager = MinerManager(clientId: "test", tokenStore: store)
        let saved = account("cleared-\(UUID().uuidString)")
        try await store.save(account: saved)
        let id = try manager.addAccount(saved)
        let engine = try XCTUnwrap(manager.getEngine(minerId: id))
        manager.onAccountRemoved = { _ in }

        let removed = await manager.removeAccount(minerId: id, revocationSession: offlineSession())

        XCTAssertTrue(removed)
        let status = await engine.onStatusChange
        let campaigns = await engine.onCampaignUpdate
        let operational = await engine.onOperationalEvent
        let log = await engine.onLogMessage
        let reservation = await engine.channelAssignmentReservationProvider
        XCTAssertNil(status)
        XCTAssertNil(campaigns)
        XCTAssertNil(operational)
        XCTAssertNil(log)
        XCTAssertNil(reservation)
    }

    /// The callback fires while its engine is current, but its main-actor hop only runs
    /// after a replacement engine has taken the miner over.
    func testDelayedCallbacksFromAReplacedEngineAreDropped() async throws {
        let manager = MinerManager(clientId: "test", tokenStore: InMemoryTokenStore())
        manager.miners = [.init(id: "miner", accountId: "account", username: "tester", status: .idle)]
        let stale = MinerEngine(clientId: "test")
        let current = MinerEngine(clientId: "test")
        await stale.setCampaignsForTesting([campaign("stale", drops: [claimedDrop("stale-drop")])])
        manager.engines["miner"] = stale
        await manager.setupEngineCallbacks(engine: stale, minerId: "miner")
        let completions = CompletionRecorder()
        manager.onCampaignCompletedEvent = { _, campaign in completions.record(campaign.id) }
        let staleStatusHandler = await stale.onStatusChange
        let staleCampaignHandler = await stale.onCampaignUpdate
        let staleStatus = try XCTUnwrap(staleStatusHandler)
        let staleCampaigns = try XCTUnwrap(staleCampaignHandler)

        staleStatus(.error)
        staleCampaigns([])
        manager.engines["miner"] = current
        await manager.setupEngineCallbacks(engine: current, minerId: "miner")
        let currentStatusHandler = await current.onStatusChange
        let currentStatus = try XCTUnwrap(currentStatusHandler)
        currentStatus(.watching)

        try await waitUntil("the current engine's status") { manager.miners[0].status == .watching }
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(manager.miners[0].status, .watching)
        XCTAssertTrue(manager.miners[0].allCampaigns.isEmpty)
        XCTAssertEqual(completions.ids, [])
    }

    func testOnlyTVSignInsPublishUnreportedLinks() async throws {
        let watch = Drop(id: "watch", name: "Watch", requiredMinutes: 30)
        let rows = [campaign("unknown", drops: [watch]),
                    campaign("linked", drops: [watch]).withAccountConnected(true)]
        let expectations: [(String, Set<String>)] = [(TwitchClientIDs.tv, ["unknown"]), (TwitchClientIDs.web, [])]
        for (clientId, expected) in expectations {
            let manager = MinerManager(clientId: clientId, tokenStore: InMemoryTokenStore())
            manager.miners = [.init(id: "miner", accountId: "account", username: "tester", status: .idle)]
            let engine = MinerEngine(clientId: clientId)
            manager.engines["miner"] = engine
            await manager.setupEngineCallbacks(engine: engine, minerId: "miner")
            await engine.setCampaignsForTesting(rows)
            let callback = await engine.onCampaignUpdate
            let update = try XCTUnwrap(callback)
            update([])
            try await waitUntil("campaign snapshot") { manager.miners[0].allCampaigns == rows }
            XCTAssertEqual(manager.miners[0].unreportedLinkCampaignIDs, expected)
        }
    }

    func testAuditDetectionAfterConnectionConfirmation() async throws {
        let manager = MinerManager(clientId: "test", tokenStore: InMemoryTokenStore())
        manager.miners = [.init(id: "miner", accountId: "account", username: "tester", status: .idle)]
        let engine = MinerEngine(clientId: "test")
        manager.engines["miner"] = engine
        await manager.setupEngineCallbacks(engine: engine, minerId: "miner")
        let announcements = CompletionRecorder()
        let detections = OSAllocatedUnfairLock(initialState: [Campaign]())
        manager.onCampaignAnnouncementEvent = { announcements.record($0.id) }
        manager.onCampaignDetectedEvent = { _, row in detections.withLock { $0.append(row) } }
        let callback = await engine.onCampaignUpdate
        let update = try XCTUnwrap(callback)
        func publish(_ rows: [Campaign]) async throws {
            await engine.setCampaignsForTesting(rows)
            update([])
            try await waitUntil("campaign snapshot") { manager.miners[0].allCampaigns == rows }
        }

        let watch = Drop(id: "watch", name: "Watch", requiredMinutes: 30)
        let initial = campaign("initial", drops: [watch])
        let unknown = campaign("new", drops: [watch])
        let linked = unknown.withAccountConnected(true)
        let immediate = campaign("immediate", drops: [watch]).withAccountConnected(true)
        try await publish([initial])
        try await publish([initial.withAccountConnected(true), unknown, immediate])
        XCTAssertEqual(announcements.ids, ["new", "immediate"])
        XCTAssertEqual(detections.withLock { $0 }, [immediate])

        // Partial polls can omit a campaign entirely or confirm the link before rewards load.
        try await publish([immediate])
        try await publish([initial, linked.withDrops([]), immediate])
        XCTAssertEqual(detections.withLock { $0 }, [immediate])
        try await publish([initial, linked, immediate])
        XCTAssertEqual(detections.withLock { $0 }, [immediate, linked])

        // Neither a later change in link state nor a returning campaign is a new discovery.
        try await publish([unknown])
        try await publish([initial.withAccountConnected(true), linked, immediate])
        XCTAssertEqual(announcements.ids, ["new", "immediate"])
        let seen = detections.withLock { $0 }
        XCTAssertEqual(seen, [immediate, linked])
        let eligible = seen.filter {
            NavigationModel.shouldSendCampaignDetectionDM(
                for: $0, priorityGames: ["Game"], includesBadgeAndEmoteCampaigns: false
            )
        }
        XCTAssertEqual(eligible, [immediate, linked])
    }

    func testAuditNumericMuteRearmsPreviouslyReportedGame() async {
        let engine = MinerEngine(clientId: "test")
        await engine.seedAuditWarning()
        await engine.updateAccountLinkWarningPreference(games: ["12"])
        let campaigns = await engine.allCampaigns
        let muted = await engine.pendingAccountLinkWarnings(in: campaigns)
        XCTAssertTrue(muted.isEmpty)
        await engine.updateAccountLinkWarningPreference(games: [])
        let warned = await engine.warnedUnlinkedPriorityGames
        XCTAssertFalse(warned.contains("game"))
        let rearmed = await engine.pendingAccountLinkWarnings(in: campaigns)
        XCTAssertEqual(rearmed.first?.first?.game.id, "12")

        // A permanent name mute still applies when a numeric pause ends.
        await engine.seedAuditWarning()
        await engine.updateMiningPreferences(priorityGames: ["Game"], excludedGames: [],
                                             ignoredAccountLinkWarningGames: ["12", "Game"])
        await engine.updateAccountLinkWarningPreference(games: ["Game"])
        let permanent = await engine.pendingAccountLinkWarnings(in: campaigns)
        XCTAssertTrue(permanent.isEmpty)
    }

    func testOnlyCampaignsWithDropsCanBeComplete() {
        let empty = campaign("empty", drops: [])
        let partial = campaign("partial", drops: [claimedDrop("a"), Drop(id: "b", name: "Pack", requiredMinutes: 60)])
        let complete = campaign("complete", drops: [claimedDrop("c"), claimedDrop("d")])

        let completed = MinerManager.completedCampaigns(in: [empty, partial, complete])

        XCTAssertEqual(completed.map(\.id), ["complete"])
    }

    /// Drop-less shells read as "all claimed" and sent a completion DM on every refresh. A
    /// genuinely complete campaign still reports on the first snapshot and on later refreshes:
    /// the DM service retries failed sends and de-duplicates the successful ones itself.
    func testCampaignRefreshReportsCompletionOnlyForCampaignsWithDrops() async throws {
        let manager = MinerManager(clientId: "test", tokenStore: InMemoryTokenStore())
        manager.miners = [.init(id: "miner", accountId: "account", username: "tester", status: .idle)]
        let engine = MinerEngine(clientId: "test")
        await engine.setCampaignsForTesting([
            campaign("empty", drops: []),
            campaign("complete", drops: [claimedDrop("drop")])
        ])
        manager.engines["miner"] = engine
        await manager.setupEngineCallbacks(engine: engine, minerId: "miner")
        let completions = CompletionRecorder()
        manager.onCampaignCompletedEvent = { _, campaign in completions.record(campaign.id) }
        let updateHandler = await engine.onCampaignUpdate
        let update = try XCTUnwrap(updateHandler)

        update([])
        try await waitUntil("the first snapshot") { manager.miners[0].allCampaigns.count == 2 }
        update([])
        try await waitUntil("the second snapshot") { completions.ids.count >= 2 }
        for _ in 0..<50 { await Task.yield() }

        XCTAssertEqual(completions.ids, ["complete", "complete"])
    }
}

private final class CompletionRecorder: Sendable {
    private let recorded = OSAllocatedUnfairLock(initialState: [String]())
    var ids: [String] { recorded.withLock { $0 } }
    func record(_ id: String) { recorded.withLock { $0.append(id) } }
}

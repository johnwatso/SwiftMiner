import XCTest
@testable import SwiftMinerCore

final class SwiftMinerCoreTests: XCTestCase {

    // MARK: - Campaign time window

    func testCampaignTimeActive() {
        let now = Date()
        let game = Game(id: "g1", name: "Test Game")
        let campaign = Campaign(
            id: "c1", name: "Test Campaign", game: game, status: .active,
            startDate: now.addingTimeInterval(-3600),
            endDate: now.addingTimeInterval(3600)
        )
        XCTAssertTrue(campaign.isTimeActive)
    }

    func testCampaignNotActiveYet() {
        let now = Date()
        let game = Game(id: "g1", name: "Test Game")
        let campaign = Campaign(
            id: "c1", name: "Test Campaign", game: game, status: .upcoming,
            startDate: now.addingTimeInterval(3600),
            endDate: now.addingTimeInterval(7200)
        )
        XCTAssertFalse(campaign.isTimeActive)
    }

    // MARK: - Drop progress

    func testDropProgressViaProgress() {
        let progress = Progress(
            dropId: "d1", campaignId: "c1",
            currentMinutes: 0, requiredMinutes: 60, isClaimed: false
        )
        let drop = Drop(id: "d1", name: "Test Drop", requiredMinutes: 60, progress: progress)
        XCTAssertFalse(drop.isClaimed)
        XCTAssertFalse(drop.isClaimable)
    }

    // MARK: - Account token validity

    func testAccountTokenValidity() {
        let valid = Account(
            id: "u1", username: "user",
            accessToken: "tok", refreshToken: "ref",
            tokenExpiry: Date().addingTimeInterval(600),
            scopes: ["user:read:email"]
        )
        XCTAssertTrue(valid.isTokenValid)

        let expired = Account(
            id: "u2", username: "user2",
            accessToken: "tok", refreshToken: "ref",
            tokenExpiry: Date().addingTimeInterval(-600),
            scopes: ["user:read:email"]
        )
        XCTAssertFalse(expired.isTokenValid)
    }

    // MARK: - Channel

    func testChannelDropsEnabled() {
        let channel = Channel(
            id: "ch1", login: "testchannel", displayName: "TestChannel",
            isLive: true, hasDropsEnabled: true
        )
        XCTAssertTrue(channel.isLive)
        XCTAssertTrue(channel.hasDropsEnabled)
    }

    // MARK: - Progress calculations

    func testProgressCalculation() {
        let p = Progress(
            id: "pr1", dropId: "d1", dropName: "Drop",
            campaignId: "c1", currentMinutes: 30, requiredMinutes: 60
        )
        XCTAssertEqual(p.percentComplete, 50.0, accuracy: 0.01)
        XCTAssertEqual(p.remainingMinutes, 30)
        XCTAssertFalse(p.isComplete)

        let done = Progress(
            id: "pr2", dropId: "d2", dropName: "Done Drop",
            campaignId: "c1", currentMinutes: 60, requiredMinutes: 60
        )
        XCTAssertEqual(done.percentComplete, 100.0, accuracy: 0.01)
        XCTAssertEqual(done.remainingMinutes, 0)
        XCTAssertTrue(done.isComplete)
    }

    // MARK: - OverallProgress

    func testOverallProgress() {
        let progress = OverallProgress(
            totalCampaigns: 5, activeCampaigns: 3,
            totalDrops: 10, claimedDrops: 4, pendingDrops: 6,
            totalWatchTimeMinutes: 120, campaigns: []
        )
        XCTAssertEqual(progress.totalCampaigns, 5)
        XCTAssertEqual(progress.claimedDrops, 4)
        XCTAssertEqual(progress.pendingDrops, 6)
    }

    // MARK: - Spade beacon interval

    func testSpadeWatchInterval() {
        // The beacon must fire every 59 seconds — this is the Twitch-defined window
        XCTAssertEqual(SpadeBeaconService.watchInterval, 59)
    }

    func testDirectoryPageGameHashMatchesCurrentTwitchQuery() {
        XCTAssertEqual(
            GQLHashes.directoryPage_Game,
            "86bcceb4e8b1a51256ff8eed8bd8aae4acacf80d737efe904f84f3aeadf8cafd"
        )
    }

    func testDropsDashboardHashesMatchCurrentTwitchQueries() {
        XCTAssertEqual(
            GQLHashes.viewerDropsDashboard,
            "c16bb890cc8ce7647a96ee69cd313d423a378a3dedadf630a1017cde18975feb"
        )
        XCTAssertEqual(
            GQLHashes.inventory,
            "8337eb8541b314040b0edde0c09c5c7a2783ba1960aa9edfbf3bac16d0fec404"
        )
    }

    func testPubSubTopicsAreSplitIntoBoundedBatches() {
        let topics = (0..<45).map { "topic.\($0)" }
        let batches = PubSubClient.topicBatches(topics)

        XCTAssertEqual(batches.map(\.count), [20, 20, 5])
        XCTAssertEqual(Set(batches.flatMap { $0 }), Set(topics))
        XCTAssertTrue(batches.allSatisfy { $0.count <= PubSubClient.topicBatchSize })
    }

    func testPubSubReconnectReplaysDesiredTopicsAfterSocketStateReset() {
        let desired: Set<String> = ["drop.1", "drop.2", "video.1"]

        XCTAssertEqual(
            PubSubClient.pendingTopicSubscriptions(
                desired: desired,
                submitted: ["drop.1", "video.1"]
            ),
            ["drop.2"]
        )
        XCTAssertEqual(
            PubSubClient.pendingTopicSubscriptions(desired: desired, submitted: []),
            ["drop.1", "drop.2", "video.1"]
        )
    }

    // MARK: - Errors

    func testErrorDescriptions() {
        XCTAssertNotNil(TwitchMinerError.tokenExpired.errorDescription)
        XCTAssertNotNil(TwitchMinerError.networkError("test").errorDescription)
        XCTAssertNotNil(TwitchMinerError.rateLimited(retryAfter: 30).errorDescription)
        XCTAssertNotNil(TwitchMinerError.dropAlreadyClaimed.errorDescription)
        XCTAssertNotNil(TwitchMinerError.unknown("boom").errorDescription)
    }

    // MARK: - Token storage

    func testSQLiteTokenStoreRoundTripsOwnerAndEmptyScopes() async throws {
        let databaseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("SwiftMinerTests-\(UUID().uuidString).sqlite")
        let manager = SQLiteManager(databaseURL: databaseURL)
        try await manager.open()
        // Close before unlinking, and await the close: an early failure that skipped the
        // explicit close used to leave the file being removed while SQLite still held it.
        addTeardownBlock {
            await manager.close()
            try? FileManager.default.removeItem(at: databaseURL)
        }

        try await manager.execute("INSERT INTO miner_users (discord_id, status) VALUES ('123456789012345678', 'registered');")
        let store = SQLiteTokenStore(manager: manager)
        let account = Account(
            id: "twitch-1",
            username: "miner",
            nickname: "Drop Runner",
            ownerDiscordId: "123456789012345678",
            accessToken: "access",
            refreshToken: "refresh",
            tokenExpiry: Date().addingTimeInterval(3600),
            scopes: [],
            authenticationContext: .device(clientID: "round-trip-client")
        )

        try await store.save(account: account)

        let loadedAccount = try await store.loadAccount(twitchUserId: account.id)
        let loaded = try XCTUnwrap(loadedAccount)
        XCTAssertEqual(loaded.nickname, account.nickname)
        XCTAssertEqual(loaded.displayName, "Drop Runner")
        XCTAssertEqual(loaded.ownerDiscordId, account.ownerDiscordId)
        XCTAssertEqual(loaded.scopes, [])
        XCTAssertEqual(loaded.authenticationContext, account.authenticationContext)

        try await store.updateTokenMaterial(
            twitchUserId: account.id,
            accessToken: "new-access",
            refreshToken: nil,
            expiry: Date().addingTimeInterval(7200)
        )

        let refreshedAccount = try await store.loadAccount(twitchUserId: account.id)
        let refreshed = try XCTUnwrap(refreshedAccount)
        XCTAssertEqual(refreshed.nickname, account.nickname)
        XCTAssertEqual(refreshed.ownerDiscordId, account.ownerDiscordId)
        XCTAssertEqual(refreshed.accessToken, "new-access")
        XCTAssertEqual(refreshed.refreshToken, "refresh")
        XCTAssertEqual(refreshed.scopes, [])
        XCTAssertEqual(refreshed.authenticationContext, account.authenticationContext)

        try await store.updateNickname(twitchUserId: account.id, nickname: "Boss Miner")
        let renamedAccount = try await store.loadAccount(twitchUserId: account.id)
        let renamed = try XCTUnwrap(renamedAccount)
        XCTAssertEqual(renamed.nickname, "Boss Miner")
        XCTAssertEqual(renamed.accessToken, "new-access")
        XCTAssertEqual(renamed.authenticationContext, account.authenticationContext)
    }

    func testSQLiteTokenStoreRejectsMalformedAuthenticationContext() async throws {
        let databaseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("SwiftMinerAuthContextCorruption-\(UUID().uuidString).sqlite")
        let manager = SQLiteManager(databaseURL: databaseURL)
        try await manager.open()
        addTeardownBlock {
            await manager.close()
            try? FileManager.default.removeItem(at: databaseURL)
        }

        let store = SQLiteTokenStore(manager: manager)
        try await store.save(account: Account(
            id: "corrupt-context",
            username: "miner",
            accessToken: "access",
            refreshToken: "refresh",
            tokenExpiry: Date().addingTimeInterval(3600),
            scopes: []
        ))
        try await manager.execute("""
        UPDATE twitch_accounts
        SET auth_context_json = '{"kind":"browser","browser":{"integrityToken":"DO_NOT_LEAK"}}'
        WHERE twitch_id = 'corrupt-context';
        """)

        do {
            _ = try await store.loadAccount(twitchUserId: "corrupt-context")
            XCTFail("A malformed non-NULL authentication context must fail closed")
        } catch {
            XCTAssertEqual((error as NSError).domain, "SQLiteTokenStore")
            XCTAssertEqual((error as NSError).code, 4)
            XCTAssertFalse(error.localizedDescription.contains("DO_NOT_LEAK"))
        }
    }

    func testSQLiteBrowserReconnectReplacesLoginContextAndPreservesHostAndClearedFields() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).sqlite")
        let database = SQLiteManager(databaseURL: url)
        try await database.open()
        addTeardownBlock {
            await database.close()
            try? FileManager.default.removeItem(at: url)
        }
        let store = SQLiteTokenStore(manager: database)
        let original = Account(id: "one", username: "original", accessToken: "old", refreshToken: "grant",
                               tokenExpiry: .distantFuture, scopes: [], authenticationContext: .device(clientID: "device"))
        try await store.save(account: original)
        try await store.updateOperatorStatus(twitchUserId: "one", isOperator: true)
        let browser = TwitchAuthenticationContext.browser(.init(
            clientID: "browser", origin: "https://example.invalid", userAgent: "fixture",
            integrityToken: "test", capturedAt: Date(timeIntervalSince1970: 100), expiresAt: .distantFuture,
            sdkCookieValue: "fake", cookieExpiresAt: .distantFuture, generation: 1
        ))
        let incoming = Account(id: "one", username: "renamed", nickname: "stale", ownerDiscordId: "former",
                               accessToken: "new", refreshToken: "", tokenExpiry: .distantFuture,
                               scopes: ["new"], authenticationContext: browser)
        let saved = try await store.persistSignIn(incoming, requiringExisting: true)
        let read = try await store.loadAccount(twitchUserId: "one")
        XCTAssertEqual(read, saved)
        XCTAssertEqual(saved.username, "renamed")
        XCTAssertEqual(saved.authenticationContext, browser)
        XCTAssertTrue(saved.isOperator)
        XCTAssertNil(saved.nickname)
        XCTAssertNil(saved.ownerDiscordId)
        XCTAssertEqual(saved.refreshToken, "")
    }

    func testSQLiteTokenStoreOperatorExclusivity() async throws {
        let databaseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("SwiftMinerTests-\(UUID().uuidString).sqlite")
        let manager = SQLiteManager(databaseURL: databaseURL)
        try await manager.open()
        // Close before unlinking, and await the close: an early failure that skipped the
        // explicit close used to leave the file being removed while SQLite still held it.
        addTeardownBlock {
            await manager.close()
            try? FileManager.default.removeItem(at: databaseURL)
        }

        let store = SQLiteTokenStore(manager: manager)
        let account1 = Account(
            id: "twitch-1", username: "miner1", nickname: nil, ownerDiscordId: nil,
            accessToken: "access1", refreshToken: "refresh1", tokenExpiry: Date().addingTimeInterval(3600),
            scopes: [], isOperator: false
        )
        let account2 = Account(
            id: "twitch-2", username: "miner2", nickname: nil, ownerDiscordId: nil,
            accessToken: "access2", refreshToken: "refresh2", tokenExpiry: Date().addingTimeInterval(3600),
            scopes: [], isOperator: false
        )

        try await store.save(account: account1)
        try await store.save(account: account2)

        try await store.updateOperatorStatus(twitchUserId: "twitch-1", isOperator: true)
        
        let a1 = try await store.loadAccount(twitchUserId: "twitch-1")
        let a2 = try await store.loadAccount(twitchUserId: "twitch-2")
        let loaded1 = try XCTUnwrap(a1)
        let loaded2 = try XCTUnwrap(a2)
        XCTAssertTrue(loaded1.isOperator)
        XCTAssertFalse(loaded2.isOperator)

        try await store.updateOperatorStatus(twitchUserId: "twitch-2", isOperator: true)

        let a1After = try await store.loadAccount(twitchUserId: "twitch-1")
        let a2After = try await store.loadAccount(twitchUserId: "twitch-2")
        let loaded1After = try XCTUnwrap(a1After)
        let loaded2After = try XCTUnwrap(a2After)
        XCTAssertFalse(loaded1After.isOperator)
        XCTAssertTrue(loaded2After.isOperator)
    }
}

actor TestTokenStore: TokenStore {
    private var accounts: [String: Account] = [:]
    private(set) var loadCount = 0
    private var readHook: (@Sendable () async -> Void)?

    func onNextAccountRead(_ hook: @escaping @Sendable () async -> Void) {
        readHook = hook
    }

    private var rejectSecondSave = false
    private var rejectDeletes = false

    func simulateFailures(secondSave: Bool = false, deletes: Bool = false) {
        rejectSecondSave = secondSave
        rejectDeletes = deletes
    }

    private var saveFailure: (any Error)?
    private var loadFailure: (any Error)?

    /// Makes every subsequent `save(account:)` fail, so tests can exercise the paths that have to
    /// keep an account working — and have to say something — when persistence is unavailable.
    func failSaves(with error: any Error) {
        saveFailure = error
    }

    /// Makes every subsequent read fail, standing in for a store whose contents exist but cannot
    /// be recovered (an undecryptable legacy file, a Keychain that refuses to open).
    func failLoads(with error: (any Error)?) {
        loadFailure = error
    }

    func save(account: Account) async throws {
        if rejectSecondSave && accounts.count == 1 { throw CocoaError(.fileWriteOutOfSpace) }
        if let saveFailure { throw saveFailure }
        accounts[account.id] = account
    }

    func persistSignIn(_ login: Account, requiringExisting: Bool) async throws -> Account {
        if let loadFailure { throw loadFailure }
        let saved = try login.preservingIdentity(of: accounts[login.id], requiringExisting: requiringExisting)
        try await save(account: saved)
        return saved
    }

    func loadAllAccounts() async throws -> [Account] {
        loadCount += 1
        let hook = readHook
        readHook = nil
        await hook?()
        if let loadFailure { throw loadFailure }
        return Array(accounts.values)
    }

    func loadAccount(twitchUserId: String) async throws -> Account? {
        if let loadFailure { throw loadFailure }
        return accounts[twitchUserId]
    }

    func updateExistingAccount(twitchUserId: String, change: AccountUpdate) throws -> Account? {
        if let saveFailure { throw saveFailure }
        guard let existing = accounts[twitchUserId] else { return nil }
        let updated = change.applying(to: existing)
        accounts[twitchUserId] = updated
        return updated
    }

    func updateNickname(twitchUserId: String, nickname: String?) async throws {
        guard let existing = accounts[twitchUserId] else { return }
        accounts[twitchUserId] = Account(
            id: existing.id,
            username: existing.username,
            nickname: nickname,
            ownerDiscordId: existing.ownerDiscordId,
            accessToken: existing.accessToken,
            refreshToken: existing.refreshToken,
            tokenExpiry: existing.tokenExpiry,
            scopes: existing.scopes,
            isOperator: existing.isOperator,
            authenticationContext: existing.authenticationContext
        )
    }

    private var operatorHook: (@MainActor @Sendable () async throws -> Void)?

    func onNextOperatorWrite(_ action: @escaping @MainActor @Sendable () async throws -> Void) {
        operatorHook = action
    }

    func updateOperatorStatus(twitchUserId: String, isOperator: Bool) async throws {
        let action = operatorHook
        operatorHook = nil
        try await action?()
        guard accounts[twitchUserId] != nil else { return }
        if isOperator {
            for (id, acc) in accounts {
                if id != twitchUserId && acc.isOperator {
                    accounts[id] = Account(
                        id: acc.id,
                        username: acc.username,
                        nickname: acc.nickname,
                        ownerDiscordId: acc.ownerDiscordId,
                        accessToken: acc.accessToken,
                        refreshToken: acc.refreshToken,
                        tokenExpiry: acc.tokenExpiry,
                        scopes: acc.scopes,
                        isOperator: false,
                        authenticationContext: acc.authenticationContext
                    )
                }
            }
        }
        guard let existing = accounts[twitchUserId] else { return }
        accounts[twitchUserId] = Account(
            id: existing.id,
            username: existing.username,
            nickname: existing.nickname,
            ownerDiscordId: existing.ownerDiscordId,
            accessToken: existing.accessToken,
            refreshToken: existing.refreshToken,
            tokenExpiry: existing.tokenExpiry,
            scopes: existing.scopes,
            isOperator: isOperator,
            authenticationContext: existing.authenticationContext
        )
    }

    func deleteAccount(twitchUserId: String) async throws {
        if rejectDeletes { throw CocoaError(.fileWriteNoPermission) }
        accounts.removeValue(forKey: twitchUserId)
    }
}

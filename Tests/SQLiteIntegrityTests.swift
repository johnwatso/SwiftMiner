import Foundation
import SQLite3
import SwiftMinerCore
import SwiftMinerService
import XCTest

final class SQLiteIntegrityTests: XCTestCase {
    private func makeDatabase() async throws -> (SQLiteManager, URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = directory.appendingPathComponent("fixture.db")
        let manager = SQLiteManager(databaseURL: url)
        addTeardownBlock {
            await manager.close()
            try? FileManager.default.removeItem(at: directory)
        }
        try await manager.open()
        return (manager, url)
    }

    private func scalar(_ manager: SQLiteManager, _ sql: String) async throws -> String {
        try await manager.query { db in
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK,
                  sqlite3_step(stmt) == SQLITE_ROW,
                  let value = sqlite3_column_text(stmt, 0) else { throw CocoaError(.fileReadCorruptFile) }
            return String(cString: value)
        }
    }

    func testOpenConfiguresEachConnectionAndProtectsSidecars() async throws {
        let (manager, url) = try await makeDatabase()
        for _ in 0..<2 {
            try await manager.open()
            let fk = try await scalar(manager, "PRAGMA foreign_keys")
            let journal = try await scalar(manager, "PRAGMA journal_mode")
            let timeout = try await scalar(manager, "PRAGMA busy_timeout")
            XCTAssertEqual(fk, "1")
            XCTAssertEqual(journal, "wal")
            XCTAssertEqual(timeout, "5000")
            for suffix in ["", "-shm", "-wal"] {
                let attributes = try FileManager.default.attributesOfItem(atPath: url.path + suffix)
                XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
            }
            await manager.close()
        }
    }

    func testRemovingOwnerCascadesPreferencesButPreservesTwitchAccount() async throws {
        let (manager, _) = try await makeDatabase()
        try await manager.execute("""
        INSERT INTO miner_users(discord_id,status) VALUES('user','registered');
        INSERT INTO user_game_preferences VALUES('user','game','preferred');
        INSERT INTO twitch_accounts(twitch_id,username,owner_discord_id,access_token,token_expiry,link_state)
            VALUES('one','one','user','fixture',CURRENT_TIMESTAMP,'linked');
        DELETE FROM miner_users WHERE discord_id = 'user';
        """)
        let account = await manager.twitchAccount(twitchId: "one")
        XCTAssertEqual(account?.username, "one")
        XCTAssertNil(account?.ownerDiscordId)
        let count = try await scalar(manager, "SELECT COUNT(*) FROM user_game_preferences")
        XCTAssertEqual(count, "0")
    }

    func testLegacyOrphanSurvivesReopenAndCredentialRefreshWithoutRegisteringUsers() async throws {
        let (manager, _) = try await makeDatabase()
        try await manager.execute("""
        PRAGMA foreign_keys = OFF;
        INSERT INTO twitch_accounts(twitch_id,username,owner_discord_id,access_token,token_expiry,link_state)
            VALUES('one','one','missing','fixture',CURRENT_TIMESTAMP,'linked');
        """)
        await manager.close()
        try await manager.open()
        let store = SQLiteTokenStore(manager: manager)
        let refreshed = Account(id: "one", username: "renamed", accessToken: "new",
                                refreshToken: "", tokenExpiry: .distantFuture, scopes: [])
        let saved = try await store.persistSignIn(refreshed, requiringExisting: true)
        XCTAssertEqual(saved.ownerDiscordId, "missing")
        do {
            _ = try await store.updateExistingAccount(twitchUserId: "one", change: .discordOwner("other"))
            XCTFail("New assignments must reference an existing user")
        } catch {
            XCTAssertEqual((error as NSError).domain, "SQLiteTokenStore")
        }
        let stored = try await store.loadAccount(twitchUserId: "one")
        XCTAssertEqual(stored?.username, "renamed")
        XCTAssertEqual(stored?.ownerDiscordId, "missing")
        let users = try await scalar(manager, "SELECT COUNT(*) FROM miner_users")
        XCTAssertEqual(users, "0")
    }

    func testAccountSaveRollsBackWhenOwnerIsMissing() async throws {
        let (manager, _) = try await makeDatabase()
        let store = SQLiteTokenStore(manager: manager)
        let original = Account(id: "one", username: "original", accessToken: "fixture",
                               refreshToken: "", tokenExpiry: .distantFuture, scopes: [])
        try await store.save(account: original)
        let changed = Account(id: "one", username: "other", ownerDiscordId: "missing", accessToken: "changed",
                              refreshToken: "", tokenExpiry: .distantFuture, scopes: [])
        do {
            try await store.save(account: changed)
            XCTFail("Assigning an unregistered user must fail")
        } catch {
            XCTAssertEqual((error as NSError).domain, "SQLiteTokenStore")
        }
        let read = try await store.loadAccount(twitchUserId: "one")
        XCTAssertEqual(read, original)
    }

    func testTransactionReservesWriteBeforeFirstRead() async throws {
        let (manager, _) = try await makeDatabase()
        let state = try await manager.transaction { db in sqlite3_txn_state(db, "main") }
        XCTAssertEqual(state, SQLITE_TXN_WRITE)
    }

    func testMissingLegacyAccountIDThrowsWithoutExposingCredentials() async throws {
        let (manager, _) = try await makeDatabase()
        try await manager.execute("""
        INSERT INTO twitch_accounts(twitch_id,username,access_token,token_expiry,link_state)
            VALUES(NULL,'one','sensitive-fixture',CURRENT_TIMESTAMP,'unowned');
        """)
        do {
            _ = try await SQLiteTokenStore(manager: manager).loadAllAccounts()
            XCTFail("A row without an account ID must not decode")
        } catch {
            XCTAssertFalse(error.localizedDescription.contains("sensitive-fixture"))
        }
    }

    func testOAuthDeniesLoginWhenDeletionFailsAtCommit() async throws {
        let (manager, _) = try await makeDatabase()
        try await manager.createOAuthState("fixture", provider: "twitch", createdAt: 1, expiresAt: 10)
        // A deferred constraint fails after DELETE RETURNING produces its first row.
        try await manager.execute("""
        PRAGMA foreign_keys = ON;
        CREATE TABLE deferred_check(owner TEXT REFERENCES miner_users(discord_id) DEFERRABLE INITIALLY DEFERRED);
        CREATE TRIGGER prevent_consumption AFTER DELETE ON web_oauth_states
        BEGIN INSERT INTO deferred_check VALUES ('missing'); END;
        """)
        let rejected = await manager.consumeOAuthState("fixture", now: 2)
        XCTAssertNil(rejected)
        try await manager.execute("DROP TRIGGER prevent_consumption;")
        let accepted = await manager.consumeOAuthState("fixture", now: 3)
        XCTAssertEqual(accepted, "twitch")
    }

    func testTwoConnectionsCannotBothConsumeOAuthState() async throws {
        let (manager, url) = try await makeDatabase()
        let other = SQLiteManager(databaseURL: url)
        try await other.open()
        addTeardownBlock { await other.close() }
        for index in 0..<20 {
            let state = "fixture-\(index)"
            try await manager.createOAuthState(state, provider: "twitch", createdAt: 1, expiresAt: 10)
            async let first = manager.consumeOAuthState(state, now: 2)
            async let second = other.consumeOAuthState(state, now: 2)
            let results = await [first, second]
            XCTAssertEqual(results.compactMap { $0 }, ["twitch"])
        }
    }

    func testAdminQueriesSeparateOwnersAndAcceptLegacyMissingDates() async throws {
        let (manager, _) = try await makeDatabase()
        try await manager.execute("""
        INSERT INTO miner_users(discord_id,status,created_at) VALUES('user','registered',NULL);
        INSERT INTO twitch_accounts(twitch_id,username,owner_discord_id,access_token,token_expiry,link_state)
            VALUES('one','one','user','fixture','2026-01-01 00:00:00','linked'),
                  ('two','two',NULL,'fixture','2026-01-01 00:00:00','unowned');
        """)
        let admin = SQLiteAdminLinkingService(manager: manager)
        let users = await admin.getAllUsers()
        let owned = await admin.getAccounts(for: "user")
        let unowned = await admin.getUnownedAccounts()
        XCTAssertEqual(users.map(\.discordId), ["user"])
        XCTAssertEqual(owned.map(\.id), ["one"])
        XCTAssertEqual(unowned.map(\.id), ["two"])
        XCTAssertEqual(owned.first?.tokenExpiry, Date(timeIntervalSince1970: 1_767_225_600))
    }

    func testSessionWithInvalidPrincipalTextFailsClosed() async throws {
        let (manager, _) = try await makeDatabase()
        try await manager.execute("""
        INSERT INTO web_sessions (id,principal_type,principal_id,csrf_token,created_at,expires_at)
        VALUES ('id','local' || char(0) || 'other','name','fixture',1,10);
        """)
        let session = await manager.fetchWebSession(id: "id", now: 2)
        XCTAssertNil(session)
        try await manager.createWebSession(id: "valid", principalType: "local", principalId: "name",
                                           csrfToken: "csrf", createdAt: 1, expiresAt: 10)
        let truncated = await manager.fetchWebSession(id: "valid\0other", now: 2)
        XCTAssertNil(truncated)
    }
}

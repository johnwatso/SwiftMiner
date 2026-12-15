import Foundation
import SQLite3
import XCTest
@testable import SwiftMiner
import SwiftMinerCore

final class RewardLedgerTests: XCTestCase {

    func testDisconnectRetainsClaimHistoryEvenWhenForeignKeysAreEnabled() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let manager = SQLiteManager(databaseURL: dir.appendingPathComponent("test.sqlite"))
        try await manager.open()
        addTeardownBlock {
            await manager.close()
            try? FileManager.default.removeItem(at: dir)
        }
        try await manager.execute("""
        PRAGMA foreign_keys = ON;
        INSERT INTO twitch_accounts(twitch_id,username,access_token,token_expiry,link_state)
        VALUES('a','a','fake',CURRENT_TIMESTAMP,'unowned');
        """)
        await manager.recordClaimedReward(twitchId: "a", benefitId: "a:1", rewardName: "test")
        try await manager.execute("DELETE FROM twitch_accounts WHERE twitch_id='a';")
        let count = await manager.fetchClaimsCount(twitchId: "a")
        XCTAssertEqual(count, 1)
    }

    func testFailedUpgradeRollsBackHistoryAndCanRetry() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("history.sqlite")
        let manager = SQLiteManager(databaseURL: file)
        addTeardownBlock {
            await manager.close()
            try? FileManager.default.removeItem(at: dir)
        }
        var raw: OpaquePointer?
        XCTAssertEqual(sqlite3_open(file.path, &raw), SQLITE_OK)
        defer { sqlite3_close(raw) }
        XCTAssertEqual(sqlite3_exec(raw, """
        PRAGMA foreign_keys = OFF;
        CREATE TABLE reward_ledger (
            twitch_id TEXT, benefit_id TEXT PRIMARY KEY, reward_name TEXT,
            claimed_at DATETIME DEFAULT CURRENT_TIMESTAMP,
            FOREIGN KEY(twitch_id) REFERENCES twitch_accounts(twitch_id) ON DELETE CASCADE
        );
        INSERT INTO reward_ledger VALUES ('gone','gone:1','test','2026-01-01 00:00:00');
        CREATE TABLE _schema_migrations(version INTEGER PRIMARY KEY);
        CREATE TRIGGER reject_marker BEFORE INSERT ON _schema_migrations WHEN NEW.version = 17
        BEGIN SELECT RAISE(ABORT,'failed marker'); END;
        """, nil, nil, nil), SQLITE_OK)
        do {
            try await manager.open()
            XCTFail("The migration must report an unsuccessful version write")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("failed marker"))
        }
        // Both the old FK and the original data must still exist after rollback.
        var stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(raw, """
        SELECT COUNT(*) FROM reward_ledger, pragma_foreign_key_list('reward_ledger')
        WHERE benefit_id = 'gone:1' AND NOT EXISTS(SELECT 1 FROM _schema_migrations);
        """, -1, &stmt, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_ROW)
        XCTAssertEqual(sqlite3_column_int(stmt, 0), 1)
        sqlite3_finalize(stmt)
        XCTAssertEqual(sqlite3_exec(raw, "DROP TRIGGER reject_marker;", nil, nil, nil), SQLITE_OK)
        try await manager.open()
        let claims = await manager.fetchClaimTimes(twitchId: "gone")
        XCTAssertEqual(claims["gone:1"], Date(timeIntervalSince1970: 1_767_225_600))
        let hasForeignKey = try await manager.query { db in
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, "PRAGMA foreign_key_list(reward_ledger)", -1, &stmt, nil) == SQLITE_OK else {
                throw CocoaError(.fileReadUnknown)
            }
            return sqlite3_step(stmt) == SQLITE_ROW
        }
        XCTAssertFalse(hasForeignKey)
    }

    func testClaimTimesAreScopedToOneAccount() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("SwiftMiner-RewardLedger-\(UUID().uuidString).sqlite")
        let manager = SQLiteManager(databaseURL: url)
        try await manager.open()
        addTeardownBlock {
            await manager.close()
            try? FileManager.default.removeItem(at: url)
        }

        await manager.recordClaimedReward(twitchId: "account-a", benefitId: "account-a:benefit-1", rewardName: "First")
        await manager.recordClaimedReward(twitchId: "account-b", benefitId: "account-b:benefit-1", rewardName: "First")

        let times = await manager.fetchClaimTimes(twitchId: "account-a")
        XCTAssertEqual(Array(times.keys), ["account-a:benefit-1"])
        let claimed = try XCTUnwrap(times["account-a:benefit-1"])
        XCTAssertLessThan(abs(claimed.timeIntervalSinceNow), 120, "claimed_at is stored in UTC and read back as now")
    }

    func testClaimDatesUseTheLedgerKeyForEachDrop() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let drops = [
            Drop(id: "drop-1", name: "With benefits", requiredMinutes: 60, benefitIds: ["benefit-1"]),
            Drop(id: "drop-2", name: "Single benefit", requiredMinutes: 60, benefitID: "benefit-2"),
            Drop(id: "drop-3", name: "No benefit", requiredMinutes: 60),
            Drop(id: "drop-4", name: "Never claimed", requiredMinutes: 60, benefitID: "benefit-4")
        ]
        let dates = NavigationProjectionStateProvider.claimDates(
            accountId: "account-a",
            drops: drops,
            claimTimes: [
                "account-a:benefit-1": now,
                "account-a:benefit-2": now.addingTimeInterval(1),
                "account-a:drop-3": now.addingTimeInterval(2),
                "account-b:benefit-4": now
            ]
        )
        XCTAssertEqual(dates, [
            "drop-1": now,
            "drop-2": now.addingTimeInterval(1),
            "drop-3": now.addingTimeInterval(2)
        ])
    }
}

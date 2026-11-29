import Foundation
import XCTest
@testable import SwiftMiner
import SwiftMinerCore

final class RewardLedgerTests: XCTestCase {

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

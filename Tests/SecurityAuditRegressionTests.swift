import Foundation
import XCTest
@testable import SwiftMiner
@testable import SwiftMinerCore
@testable import SwiftMinerService

final class SecurityAuditRegressionTests: XCTestCase {

    // MARK: - AUD-14: SQLite Database 0600 Permissions

    func testSQLiteManagerCreatesDatabaseWithOwnerOnlyPermissions() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let dbURL = dir.appendingPathComponent("swiftminer.db")
        defer { try? FileManager.default.removeItem(at: dir) }

        let manager = SQLiteManager(databaseURL: dbURL)
        try await manager.open()
        await manager.close()

        let attrs = try FileManager.default.attributesOfItem(atPath: dbURL.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(perms, 0o600, "swiftminer.db must be restricted to owner read/write (0600)")
    }

    // MARK: - AUD-22j: LogRedactor Secret Coverage

    func testLogRedactorScrubsTwitchOAuthBotKeysAndSessionCookies() {
        let sample = """
        Authorization: OAuth abcdef1234567890
        Authorization: Bot my-secret-bot-api-key-1234567890
        client_secret=supersecret123&refresh_token=ref456&access_token=acc789
        Cookie: __Host-sm_session=rawsessioncookievalue123
        """
        let redacted = LogRedactor.redact(sample)
        XCTAssertFalse(redacted.contains("abcdef1234567890"))
        XCTAssertFalse(redacted.contains("my-secret-bot-api-key-1234567890"))
        XCTAssertFalse(redacted.contains("supersecret123"))
        XCTAssertFalse(redacted.contains("ref456"))
        XCTAssertFalse(redacted.contains("acc789"))
        XCTAssertFalse(redacted.contains("rawsessioncookievalue123"))
    }

    // MARK: - AUD-22k: Local Password Iteration Floor & Favicon Public Path

    func testLocalPasswordVerifierEnforcesMinimumIterationFloor() {
        let weakEncoded = "1:00112233445566778899aabbccddeeff:deadbeef"
        XCTAssertFalse(WebSecurity.verifyLocalPassword("password", encoded: weakEncoded))
        XCTAssertTrue(WebDashboardConfig.publicExactPaths.contains("/favicon.ico"))
    }
}

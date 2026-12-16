import XCTest
import SwiftMinerCore
@testable import SwiftMinerService

final class WebAccessRequestTests: XCTestCase {
    private let identity = SetupIdentity(twitchID: "42", login: "riley", discordID: "123")

    func testOnlyMatchingNewIdentityCanReachCredentialWriteAndAttachment() async throws {
        for (id, existing, allowed) in [("42", false, true), ("43", false, false), ("42", true, false)] {
            let account = Account(id: id, username: "riley", accessToken: "", refreshToken: "",
                                  tokenExpiry: Date(), scopes: [])
            let access = WebAccessRequests(available: { _ in true }, start: {
                WebAccessRequests.Device(code: "sample", lifetime: 500) { validate in
                    try await validate(account, existing ? account : nil)
                    XCTAssertTrue(allowed, "Reject conflicts before saving")
                    return account
                }
            }, attach: { result, discord in
                XCTAssertTrue(allowed)
                XCTAssertEqual(result.id, "42")
                XCTAssertEqual(discord, "123")
            })
            let made = await access.request("a", identity: identity)
            XCTAssertTrue(made)
            let pending = await access.current("a", identity: identity)
            let accepted = await access.decide(pending.id, approve: true)
            XCTAssertTrue(accepted)
            let started = await access.activate("a", id: pending.id)
            XCTAssertTrue(started)
            for _ in 0..<100 {
                if !(await access.current("a", identity: identity)).status.open { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            let result = await access.current("a", identity: identity)
            XCTAssertEqual(result.status, allowed ? .connected : .failed)
            XCTAssertNil(result.userCode)
            let replay = await access.activate("a", id: pending.id)
            XCTAssertFalse(replay)
        }
    }

    func testDeclineExpiryAndRestartClearApproval() async throws {
        func coordinator() -> WebAccessRequests {
            WebAccessRequests(available: { _ in true }, start: {
                WebAccessRequests.Device(code: "sample", lifetime: -1) { _ in throw CancellationError() }
            }, attach: { _, _ in XCTFail() })
        }
        let access = coordinator()
        _ = await access.request("guest", identity: identity)
        let item = await access.current("guest", identity: identity)
        let declined = await access.decide(item.id, approve: false)
        XCTAssertTrue(declined)
        let old = await access.decide(item.id, approve: true)
        XCTAssertFalse(old)
        _ = await access.request("guest", identity: identity)
        let second = await access.current("guest", identity: identity)
        XCTAssertNotEqual(second.id, item.id)
        _ = await access.decide(second.id, approve: true)
        let reopened = await coordinator().current("guest", identity: identity)
        XCTAssertEqual(reopened.status, .ready)
        _ = await access.activate("guest", id: second.id)
        let result = await access.current("guest", identity: identity)
        XCTAssertEqual(result.status, .expired)
        XCTAssertNil(result.userCode)
    }
}

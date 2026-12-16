import XCTest
import SwiftMinerCore
@testable import SwiftMinerService

final class WebAccessRequestTests: XCTestCase {
    private let identity = SetupIdentity(twitchID: "42", login: "riley", discordID: "123")

    private func invite(_ access: WebAccessRequests, session: String) async throws {
        let token = await access.createInvitation()
        let key = await access.validInvitation(try XCTUnwrap(token))
        let claimed = await access.claimInvitation(try XCTUnwrap(key), session: session, identity: identity)
        XCTAssertTrue(claimed)
    }

    func testConcurrentClaimsAndExpiry() async throws {
        let clock = TestClock()
        let access = WebAccessRequests(now: { clock.date }, available: { _ in true },
                                       start: { throw CancellationError() }, attach: { _, _ in XCTFail() })
        let token = await access.createInvitation()
        let code = try XCTUnwrap(token)
        let found = await access.validInvitation(code)
        let key = try XCTUnwrap(found)
        let verified = identity
        async let first = access.claimInvitation(key, session: "first", identity: verified)
        async let second = access.claimInvitation(key, session: "second", identity: verified)
        let results = await [first, second]
        XCTAssertEqual(results.filter { $0 }.count, 1)
        let replay = await access.validInvitation(code)
        XCTAssertNil(replay)
        let other = await access.createInvitation()
        let otherKey = await access.validInvitation(try XCTUnwrap(other))
        clock.advance()
        let expired = await access.claimInvitation(try XCTUnwrap(otherKey), session: "late", identity: identity)
        XCTAssertFalse(expired)
        let stale = await access.request(results[0] ? "first" : "second", identity: identity)
        XCTAssertFalse(stale)
    }

    private final class TestClock: @unchecked Sendable {
        private let lock = NSLock()
        private var time = Date()
        var date: Date { lock.withLock { time } }
        func advance() { lock.withLock { time.addTimeInterval(1801) } }
    }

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
            try await invite(access, session: "a")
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
        try await invite(access, session: "guest")
        _ = await access.request("guest", identity: identity)
        let item = await access.current("guest", identity: identity)
        let declined = await access.decide(item.id, approve: false)
        XCTAssertTrue(declined)
        let old = await access.decide(item.id, approve: true)
        XCTAssertFalse(old)
        let denied = await access.request("guest", identity: identity)
        XCTAssertFalse(denied)
        try await invite(access, session: "new")
        _ = await access.request("new", identity: identity)
        let second = await access.current("new", identity: identity)
        XCTAssertNotEqual(second.id, item.id)
        _ = await access.decide(second.id, approve: true)
        let reopened = await coordinator().current("new", identity: identity)
        XCTAssertEqual(reopened.status, .expired)
        _ = await access.activate("new", id: second.id)
        let result = await access.current("new", identity: identity)
        XCTAssertEqual(result.status, .expired)
        XCTAssertNil(result.userCode)
    }
}

import Foundation
import XCTest
@testable import SwiftMinerService
import SwiftMinerCore

final class WebAccessRoutesTests: XCTestCase {
    func testSetupIsolationApprovalAndRecovery() async throws {
        let mgr = try await openTempManager()
        let identity = SetupIdentity(twitchID: "123", login: "riley", discordID: nil)
        let encoded = String(decoding: try JSONEncoder().encode(identity), as: UTF8.self)
        try await createSession(mgr, id: "guest", principalType: "setup", principalId: encoded)
        try await createSession(mgr, id: "other", principalType: "setup", principalId: encoded)
        try await createSession(mgr, id: "host", principalType: "local", principalId: "admin")
        let access = WebAccessRequests(available: { _ in true }, start: {
            WebAccessRequests.Device(code: "TEST-ONLY", lifetime: 300) { _ in
                try await Task.sleep(for: .seconds(30))
                throw CancellationError()
            }
        }, attach: { _, _ in XCTFail("cancelled") })
        let router = try await router(manager: mgr, provider: access)
        func send(_ user: String, _ path: String, _ method: String = "POST", csrf: Bool = true) async -> HTTPResponse {
            var headers = ["cookie": cookie(user)]
            if csrf { headers["x-sm-csrf"] = "csrf" }
            return await router.handle(localRequest(method: method, path: path, headers: headers, body: Data()))
        }
        let projection = await send("guest", "/me/projection", "GET")
        XCTAssertEqual(projection.statusCode, 403)
        let games = await send("guest", "/me/games", "GET")
        XCTAssertEqual(games.statusCode, 403)
        let noCSRF = await send("guest", "/me/access", csrf: false)
        XCTAssertEqual(noCSRF.statusCode, 403)
        let created = await send("guest", "/me/access")
        XCTAssertEqual(created.statusCode, 200)
        let queue = try json(await send("host", "/me/session", "GET"))["requests"] as? [[String: Any]]
        let id = try XCTUnwrap(queue?.first?["id"] as? String)
        let path = "/me/access/" + id
        let premature = await send("guest", path + "/activate")
        XCTAssertEqual(premature.statusCode, 409)
        let selfApproved = await send("guest", path + "/approve")
        XCTAssertEqual(selfApproved.statusCode, 403)
        let approved = await send("host", path + "/approve")
        XCTAssertEqual(approved.statusCode, 200)
        let other = await send("other", path + "/activate")
        XCTAssertEqual(other.statusCode, 409)
        let started = await send("guest", path + "/activate")
        XCTAssertEqual(started.statusCode, 200)
        let replay = await send("guest", path + "/activate")
        XCTAssertEqual(replay.statusCode, 409)
        for user in ["host", "other", "guest"] {
            let info = await send(user, "/me/session", "GET")
            XCTAssertEqual(String(decoding: info.body, as: UTF8.self).contains("TEST-ONLY"), user == "guest")
        }
        let cancelled = await send("guest", path + "/cancel")
        XCTAssertEqual(cancelled.statusCode, 200)
        let old = await send("host", "/me/invitations")
        XCTAssertEqual(old.statusCode, 404)
        let legacy = await send("guest", "/me/activation")
        XCTAssertEqual(legacy.statusCode, 404)
    }

    private func openTempManager() async throws -> SQLiteManager {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("SwiftMiner-InvitationTests-\(UUID().uuidString).sqlite")
        let mgr = SQLiteManager(databaseURL: url)
        try await mgr.open()
        addTeardownBlock {
            await mgr.close()
            try? FileManager.default.removeItem(at: url)
        }
        return mgr
    }

    private func createSession(_ mgr: SQLiteManager, id: String, principalType: String, principalId: String) async throws {
        try await mgr.createWebSession(
            id: WebDashboardRoutes.sessionStorageID(for: id),
            principalType: principalType,
            principalId: principalId,
            csrfToken: "csrf",
            createdAt: Date().timeIntervalSince1970,
            expiresAt: Date().addingTimeInterval(60).timeIntervalSince1970,
            localCredentialFingerprint: principalType == "local" ? WebLocalCredentials(username: "admin", passwordHash: "test-hash").sessionFingerprint : nil
        )
    }

    private func cookie(_ sessionId: String) -> String {
        "\(WebDashboardConfig.sessionCookieName)=\(sessionId)"
    }

    private func router(manager: SQLiteManager, provider: WebAccessRequests?) async throws -> HTTPRouter {
        let apiRoutes = DiscordAPIRoutes(
            manager: manager,
            projectionBuilder: DiscordProjectionBuilder(manager: manager),
            apiKey: "test-api-key"
        )
        if let provider { await apiRoutes.setWebAccessRequests(provider) }
        let webRoutes = WebDashboardRoutes(
            config: WebDashboardConfig(
                baseURL: URL(string: "https://swiftminer.example.com")!,
                discord: nil,
                twitch: WebProviderCredentials(clientID: "id", clientSecret: "secret"),
                local: WebLocalCredentials(username: "admin", passwordHash: "test-hash")
            ),
            manager: manager,
            apiRoutes: apiRoutes
        )
        let router = HTTPRouter()
        await webRoutes.configure(router)
        return router
    }

    private func localRequest(method: String, path: String, headers: [String: String], body: Data) -> HTTPRequest {
        var headers = headers
        headers["host"] = "localhost:8080"
        return HTTPRequest(method: method, path: path, headers: headers, body: body, remoteAddress: "127.0.0.1")
    }

    private func json(_ response: HTTPResponse) throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: response.body) as? [String: Any])
    }
}

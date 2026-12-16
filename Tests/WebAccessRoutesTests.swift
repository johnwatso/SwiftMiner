import Foundation
import XCTest
@testable import SwiftMinerService
import SwiftMinerCore

final class WebAccessRoutesTests: XCTestCase {
    func testInviteIgnoresLinkDataAndRequiresConfiguredRemoteSetup() async throws {
        let manager = try await openTempManager()
        let request = HTTPRequest(method: "GET", path: "/invite", headers: ["host": "swiftminer.example.com"],
                                  body: Data(), queryParams: ["code": "UNTRUSTED", "host": "fake.example"])
        let unavailable = try await router(manager: manager, provider: nil)
        let fallback = await unavailable.handle(request)
        XCTAssertEqual(fallback.headers["Location"], "/login")
        let access = WebAccessRequests(available: { _ in true }, start: { throw CancellationError() },
                                       attach: { _, _ in XCTFail() })
        let enabled = try await router(manager: manager, provider: access)
        let invalid = await enabled.handle(request)
        XCTAssertEqual(invalid.statusCode, 410)
        let token = await access.createInvitation()
        let code = try XCTUnwrap(token)
        let link = HTTPRequest(method: "GET", path: "/invite", headers: request.headers, body: Data(),
                               queryParams: ["code": code, "host": "fake.example"])
        let preview = await enabled.handle(link)
        XCTAssertEqual(preview.statusCode, 200)
        let response = await enabled.handle(link)
        XCTAssertEqual(response.statusCode, 200)
        let page = String(decoding: response.body, as: UTF8.self)
        XCTAssertTrue(page.contains("Connect to SwiftMiner"))
        let notice = try XCTUnwrap(page.components(separatedBy: #"<aside class="invite-note">"#).dropFirst().first?
            .components(separatedBy: "</aside>").first)
        XCTAssertTrue(notice.contains("What am I approving?"))
        XCTAssertTrue(notice.contains("https://swiftminer.app/help/invited-to-swiftminer/"))
        XCTAssertTrue(page.contains(#"class="confetti" aria-hidden="true""#))
        XCTAssertTrue(page.contains("prefers-reduced-motion: reduce"))
        XCTAssertFalse(WebDashboardAssets.appHTML.contains("confetti-fall"))
        XCTAssertTrue(page.contains("href=\"/login/twitch?invite=\(code)\""))
        XCTAssertFalse(page.contains("fake.example"))
        XCTAssertFalse(page.contains("UNTRUSTED"))
        XCTAssertFalse(page.contains("twitch.tv/activate"))
        XCTAssertFalse(page.contains("<script"))
    }

    func testTwitchCallbackIssuesRestrictedSessionAndPreservesOptionalDiscordIdentity() async throws {
        let mgr = try await openTempManager()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        let oauth = URLSession(configuration: config)
        defer {
            oauth.invalidateAndCancel()
            MockURLProtocol.requestHandler = nil
            MockURLProtocol.lastRequest = nil
        }
        MockURLProtocol.requestHandler = { request in
            let url = try XCTUnwrap(request.url)
            let body: String
            switch url.path {
            case "/oauth2/token": body = #"{"access_token":"fixture"}"#
            case "/helix/users": body = #"{"data":[{"id":"42","login":"verified","display_name":"Display"}]}"#
            default: throw URLError(.badURL)
            }
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
        }
        let access = WebAccessRequests(available: { _ in true }, start: { throw CancellationError() },
                                       attach: { _, _ in XCTFail() })
        let router = try await router(manager: mgr, provider: access, oauth: oauth)
        let discordID = "123456789012345678"
        try await createSession(mgr, id: "member", principalType: "discord", principalId: discordID)
        for scenario in ["regular", "invite", "discord"] {
            let discord = scenario == "discord"
            let token = await access.createInvitation()
            let code = try XCTUnwrap(token)
            var headers = ["host":"swiftminer.example.com"]
            if discord { headers["cookie"] = cookie("member") }
            let start = await router.handle(HTTPRequest(method: "GET", path: "/login/twitch", headers: headers,
                body: Data(), queryParams: scenario == "regular" ? [:] : ["invite":code]))
            XCTAssertFalse(start.headers["Location"]?.contains(code) ?? true)
            // A second browser may already be at Twitch before the first callback.
            let competing = await router.handle(HTTPRequest(method: "GET", path: "/login/twitch",
                headers: ["host":"swiftminer.example.com"], body: Data(), queryParams: ["invite":code]))
            let competingCookie = try XCTUnwrap(competing.headers["Set-Cookie"])
            let competingState = try XCTUnwrap(WebCookie.parse(competingCookie)[WebDashboardConfig.loginCookieName])
            let login = try XCTUnwrap(start.headers["Set-Cookie"])
            let state = try XCTUnwrap(WebCookie.parse(login)[WebDashboardConfig.loginCookieName])
            headers["cookie"] = (discord ? cookie("member") + "; " : "") + WebDashboardConfig.loginCookieName + "=" + state
            let callback = await router.handle(HTTPRequest(method: "GET", path: "/oauth/callback", headers: headers,
                body: Data(), queryParams: ["code":"fixture", "state":state]))
            if scenario == "regular" {
                XCTAssertEqual(callback.statusCode, 403)
                XCTAssertNil(callback.headers["Set-Cookie"])
                continue
            }
            XCTAssertEqual(callback.statusCode, 302)
            let late = await router.handle(HTTPRequest(method: "GET", path: "/oauth/callback",
                headers: ["host":"swiftminer.example.com", "cookie":WebDashboardConfig.loginCookieName + "=" + competingState],
                body: Data(), queryParams: ["code":"second", "state":competingState]))
            XCTAssertEqual(late.statusCode, 410)
            XCTAssertNil(late.headers["Set-Cookie"])
            let replay = await router.handle(HTTPRequest(method: "GET", path: "/invite", headers: headers,
                                                        body: Data(), queryParams: ["code":code]))
            XCTAssertEqual(replay.statusCode, 410)
            let loginReplay = await router.handle(HTTPRequest(method: "GET", path: "/login/twitch", headers: headers,
                                                             body: Data(), queryParams: ["invite":code]))
            XCTAssertEqual(loginReplay.statusCode, 410)
            let session = try XCTUnwrap(callback.headers["Set-Cookie"])
            let raw = try XCTUnwrap(WebCookie.parse(session)[WebDashboardConfig.sessionCookieName])
            let result = await router.handle(localRequest(method: "GET", path: "/me/session",
                                                          headers: ["cookie":cookie(raw)], body: Data()))
            let info = try json(result)
            XCTAssertEqual(info["provider"] as? String, "setup")
            let setup = try XCTUnwrap(info["setup"] as? [String: Any])
            XCTAssertEqual(setup["status"] as? String, "ready")
            let identity = try XCTUnwrap(setup["identity"] as? [String: Any])
            XCTAssertEqual(identity["login"] as? String, "verified")
            XCTAssertEqual(identity["twitchID"] as? String, "42")
            XCTAssertEqual(identity["discordID"] as? String, discord ? discordID : nil)
            XCTAssertNil(info["requests"])
        }
    }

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
        let hostInfo = try json(await send("host", "/me/session", "GET"))
        XCTAssertNil(hostInfo["inviteURL"])
        XCTAssertEqual(hostInfo["canInvite"] as? Bool, true)
        let missingCSRF = await send("host", "/me/invites", csrf: false)
        XCTAssertEqual(missingCSRF.statusCode, 403)
        let notHost = await send("guest", "/me/invites")
        XCTAssertEqual(notHost.statusCode, 403)
        let issued = try json(await send("host", "/me/invites"))
        let url = try XCTUnwrap(issued["inviteURL"] as? String)
        XCTAssertTrue(url.hasPrefix("https://swiftminer.example.com/invite?code="))
        let second = try json(await send("host", "/me/invites"))
        XCTAssertNotEqual(second["inviteURL"] as? String, url)
        let code = try XCTUnwrap(URLComponents(string: url)?.queryItems?.first?.value)
        let key = await access.validInvitation(code)
        let claimed = await access.claimInvitation(try XCTUnwrap(key), session: WebDashboardRoutes.sessionStorageID(for: "guest"),
                                                    identity: identity)
        XCTAssertTrue(claimed)
        let guestInfo = try json(await send("guest", "/me/session", "GET"))
        XCTAssertNil(guestInfo["inviteURL"])
        let uninvited = await send("other", "/me/access")
        XCTAssertEqual(uninvited.statusCode, 409)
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

    private func router(manager: SQLiteManager, provider: WebAccessRequests?, oauth: URLSession? = nil) async throws -> HTTPRouter {
        let apiRoutes = DiscordAPIRoutes(
            manager: manager,
            projectionBuilder: DiscordProjectionBuilder(manager: manager),
            apiKey: "test-api-key"
        )
        if let provider {
            await apiRoutes.setWebAccessRequests(provider)
            let legacy = await apiRoutes.webStartActivation(discordId: "123456789012345678")
            XCTAssertEqual(legacy.statusCode, 410)
        }
        let webRoutes = WebDashboardRoutes(
            config: WebDashboardConfig(
                baseURL: URL(string: "https://swiftminer.example.com")!,
                discord: nil,
                twitch: WebProviderCredentials(clientID: "id", clientSecret: "secret"),
                local: WebLocalCredentials(username: "admin", passwordHash: "test-hash")
            ),
            manager: manager,
            apiRoutes: apiRoutes, oauthSession: oauth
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

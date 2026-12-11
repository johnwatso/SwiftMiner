import Foundation
import XCTest
@testable import SwiftMinerService
import SwiftMinerCore

final class WebNotificationRoutesTests: XCTestCase {

    func testTwitchViewerCanOnlyManageTheirOwnMiner() async throws {
        let mgr = try await openTempManager()
        try await createSession(mgr, id: "member", principalType: "twitch", principalId: "acct-own")
        let provider = StubNotificationProvider()
        let router = try await router(manager: mgr, provider: provider)
        let headers = ["cookie": cookie("member"), "x-sm-csrf": "csrf"]

        let own = await router.handle(localRequest(method: "GET", path: "/me/miners/acct-own/notifications", headers: headers, body: Data()))
        XCTAssertEqual(own.statusCode, 200)
        let events = try XCTUnwrap(try json(own)["events"] as? [String: Bool])
        XCTAssertEqual(events["signInRequired"], true)

        for (method, path) in [
            ("GET", "/me/miners/acct-other/notifications"),
            ("PUT", "/me/miners/acct-other/notifications"),
            ("GET", "/me/miners/acct-other/link-warnings"),
            ("POST", "/me/miners/acct-other/link-warnings/suppress"),
            ("POST", "/me/miners/acct-other/link-warnings/restore"),
        ] {
            let response = await router.handle(localRequest(method: method, path: path, headers: headers, body: Data("{}".utf8)))
            XCTAssertEqual(response.statusCode, 403, "\(method) \(path)")
        }
        let touched = await provider.accountsTouched
        XCTAssertEqual(touched, ["acct-own"], "The provider never sees another account")
    }

    func testWritesRequireCSRFAndMapErrors() async throws {
        let mgr = try await openTempManager()
        try await createSession(mgr, id: "member", principalType: "twitch", principalId: "acct-own")
        let provider = StubNotificationProvider()
        let router = try await router(manager: mgr, provider: provider)
        let cookieOnly = ["cookie": cookie("member")]
        let headers = ["cookie": cookie("member"), "x-sm-csrf": "csrf"]
        let body = Data(#"{"events":{"campaignDetected":false}}"#.utf8)

        let noCSRF = await router.handle(localRequest(method: "PUT", path: "/me/miners/acct-own/notifications", headers: cookieOnly, body: body))
        XCTAssertEqual(noCSRF.statusCode, 403)

        let malformed = await router.handle(localRequest(method: "PUT", path: "/me/miners/acct-own/notifications", headers: headers, body: Data("not json".utf8)))
        XCTAssertEqual(malformed.statusCode, 400)

        let saved = await router.handle(localRequest(method: "PUT", path: "/me/miners/acct-own/notifications", headers: headers, body: body))
        XCTAssertEqual(saved.statusCode, 200)
        let updates = await provider.updates
        XCTAssertEqual(updates.first?.events?.campaignDetected, false)

        await provider.setError(.minerNotFound)
        let gone = await router.handle(localRequest(method: "GET", path: "/me/miners/acct-own/notifications", headers: headers, body: Data()))
        XCTAssertEqual(gone.statusCode, 404)
        XCTAssertEqual(try json(gone)["error"] as? String, "miner_not_found")

        // The parked ntfy test endpoint is gone.
        let test = await router.handle(localRequest(method: "POST", path: "/me/miners/acct-own/notifications/test", headers: headers, body: Data()))
        XCTAssertEqual(test.statusCode, 404)
    }

    func testLinkWarningRoutesRequireCSRFAndValidBodies() async throws {
        let mgr = try await openTempManager()
        try await createSession(mgr, id: "member", principalType: "twitch", principalId: "acct-own")
        let provider = StubNotificationProvider()
        let router = try await router(manager: mgr, provider: provider)
        let cookieOnly = ["cookie": cookie("member")]
        let headers = ["cookie": cookie("member"), "x-sm-csrf": "csrf"]
        let suppress = "/me/miners/acct-own/link-warnings/suppress"
        let restore = "/me/miners/acct-own/link-warnings/restore"
        let body = Data(#"{"gameKey":"g1","kind":"campaign"}"#.utf8)

        let noCSRF = await router.handle(localRequest(method: "POST", path: suppress, headers: cookieOnly, body: body))
        XCTAssertEqual(noCSRF.statusCode, 403)
        let badKind = await router.handle(localRequest(method: "POST", path: suppress, headers: headers, body: Data(#"{"gameKey":"g1","kind":"forever"}"#.utf8)))
        XCTAssertEqual(badKind.statusCode, 400)

        let ok = await router.handle(localRequest(method: "POST", path: suppress, headers: headers, body: body))
        XCTAssertEqual(ok.statusCode, 200)
        let get = await router.handle(localRequest(method: "GET", path: "/me/miners/acct-own/link-warnings", headers: cookieOnly, body: Data()))
        XCTAssertEqual(get.statusCode, 200)
        XCTAssertNotNil(try json(get)["suppressed"] as? [Any])

        let restoreAll = await router.handle(localRequest(method: "POST", path: restore, headers: headers, body: Data()))
        XCTAssertEqual(restoreAll.statusCode, 200)
        let calls = await provider.linkCalls
        XCTAssertEqual(calls, ["suppress:g1:campaign", "get", "restore:all"])
    }

    func testOperatorCanManageAnyMiner() async throws {
        let mgr = try await openTempManager()
        try await createSession(mgr, id: "operator", principalType: "local", principalId: "admin")
        let router = try await router(manager: mgr, provider: StubNotificationProvider())
        let response = await router.handle(localRequest(
            method: "GET", path: "/me/miners/acct-any/notifications", headers: ["cookie": cookie("operator")], body: Data()
        ))
        XCTAssertEqual(response.statusCode, 200)
    }

    func testUnavailableWithoutAProviderAndUnauthenticatedIsRejected() async throws {
        let mgr = try await openTempManager()
        try await createSession(mgr, id: "member", principalType: "twitch", principalId: "acct-own")
        let router = try await router(manager: mgr, provider: nil)
        let response = await router.handle(localRequest(
            method: "GET", path: "/me/miners/acct-own/notifications", headers: ["cookie": cookie("member")], body: Data()
        ))
        XCTAssertEqual(response.statusCode, 503)
        XCTAssertEqual(try json(response)["error"] as? String, "notifications_unavailable")

        let anonymous = await router.handle(localRequest(method: "GET", path: "/me/miners/acct-own/notifications", headers: [:], body: Data()))
        XCTAssertEqual(anonymous.statusCode, 401)
    }

    // MARK: - Helpers

    private func openTempManager() async throws -> SQLiteManager {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("SwiftMiner-NotificationTests-\(UUID().uuidString).sqlite")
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

    private func router(manager: SQLiteManager, provider: StubNotificationProvider?) async throws -> HTTPRouter {
        let apiRoutes = DiscordAPIRoutes(
            manager: manager,
            projectionBuilder: DiscordProjectionBuilder(manager: manager),
            apiKey: "test-api-key"
        )
        if let provider { await apiRoutes.setNotificationProvider(provider) }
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

private actor StubNotificationProvider: WebNotificationProvider {
    private(set) var accountsTouched: Set<String> = []
    private(set) var updates: [WebNotificationSettingsUpdate] = []
    private var error: WebNotificationError?

    func setError(_ error: WebNotificationError?) { self.error = error }

    private var settings: WebNotificationSettings {
        WebNotificationSettings(preferences: MinerNotificationPreferences(), discordAvailable: false)
    }

    func notificationSettings(accountId: String) async throws(WebNotificationError) -> WebNotificationSettings {
        accountsTouched.insert(accountId)
        if let error { throw error }
        return settings
    }

    func updateNotificationSettings(accountId: String, _ update: WebNotificationSettingsUpdate) async throws(WebNotificationError) -> WebNotificationSettings {
        accountsTouched.insert(accountId)
        if let error { throw error }
        updates.append(update)
        return settings
    }

    private(set) var linkCalls: [String] = []
    private let empty = WebLinkWarnings(warnings: [], suppressed: [])

    func linkWarnings(accountId: String) async throws(WebNotificationError) -> WebLinkWarnings {
        accountsTouched.insert(accountId)
        linkCalls.append("get")
        return empty
    }

    func suppressLinkWarning(accountId: String, _ request: WebLinkWarningSuppressRequest) async throws(WebNotificationError) -> WebLinkWarnings {
        accountsTouched.insert(accountId)
        linkCalls.append("suppress:\(request.gameKey):\(request.kind.rawValue)")
        return empty
    }

    func restoreLinkWarnings(accountId: String, gameKey: String?) async throws(WebNotificationError) -> WebLinkWarnings {
        accountsTouched.insert(accountId)
        linkCalls.append("restore:\(gameKey ?? "all")")
        return empty
    }
}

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

        let own = await router.handle(HTTPRequest(method: "GET", path: "/me/miners/acct-own/notifications", headers: headers, body: Data()))
        XCTAssertEqual(own.statusCode, 200)
        let events = try XCTUnwrap(try json(own)["events"] as? [String: Bool])
        XCTAssertEqual(events["signInRequired"], true)

        for (method, path) in [
            ("GET", "/me/miners/acct-other/notifications"),
            ("PUT", "/me/miners/acct-other/notifications"),
            ("POST", "/me/miners/acct-other/notifications/test"),
        ] {
            let response = await router.handle(HTTPRequest(method: method, path: path, headers: headers, body: Data("{}".utf8)))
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
        let body = Data(#"{"ntfy":{"enabled":true,"topic":"swiftminer-abc"}}"#.utf8)

        let noCSRF = await router.handle(HTTPRequest(method: "PUT", path: "/me/miners/acct-own/notifications", headers: cookieOnly, body: body))
        XCTAssertEqual(noCSRF.statusCode, 403)
        let testNoCSRF = await router.handle(HTTPRequest(method: "POST", path: "/me/miners/acct-own/notifications/test", headers: cookieOnly, body: Data()))
        XCTAssertEqual(testNoCSRF.statusCode, 403)

        let malformed = await router.handle(HTTPRequest(method: "PUT", path: "/me/miners/acct-own/notifications", headers: headers, body: Data("not json".utf8)))
        XCTAssertEqual(malformed.statusCode, 400)

        let saved = await router.handle(HTTPRequest(method: "PUT", path: "/me/miners/acct-own/notifications", headers: headers, body: body))
        XCTAssertEqual(saved.statusCode, 200)
        let updates = await provider.updates
        XCTAssertEqual(updates.first?.ntfy?.topic, "swiftminer-abc")

        await provider.setTestError(.ntfyNotConfigured)
        let test = await router.handle(HTTPRequest(method: "POST", path: "/me/miners/acct-own/notifications/test", headers: headers, body: Data()))
        XCTAssertEqual(test.statusCode, 409)
        XCTAssertEqual(try json(test)["error"] as? String, "ntfy_not_configured")

        await provider.setTestError(nil)
        let ok = await router.handle(HTTPRequest(method: "POST", path: "/me/miners/acct-own/notifications/test", headers: headers, body: Data()))
        XCTAssertEqual(ok.statusCode, 200)
    }

    func testOperatorCanManageAnyMiner() async throws {
        let mgr = try await openTempManager()
        try await createSession(mgr, id: "operator", principalType: "local", principalId: "admin")
        let router = try await router(manager: mgr, provider: StubNotificationProvider())
        let response = await router.handle(HTTPRequest(
            method: "GET", path: "/me/miners/acct-any/notifications", headers: ["cookie": cookie("operator")], body: Data()
        ))
        XCTAssertEqual(response.statusCode, 200)
    }

    func testUnavailableWithoutAProviderAndUnauthenticatedIsRejected() async throws {
        let mgr = try await openTempManager()
        try await createSession(mgr, id: "member", principalType: "twitch", principalId: "acct-own")
        let router = try await router(manager: mgr, provider: nil)
        let response = await router.handle(HTTPRequest(
            method: "GET", path: "/me/miners/acct-own/notifications", headers: ["cookie": cookie("member")], body: Data()
        ))
        XCTAssertEqual(response.statusCode, 503)
        XCTAssertEqual(try json(response)["error"] as? String, "notifications_unavailable")

        let anonymous = await router.handle(HTTPRequest(method: "GET", path: "/me/miners/acct-own/notifications", headers: [:], body: Data()))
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
            id: id,
            principalType: principalType,
            principalId: principalId,
            csrfToken: "csrf",
            createdAt: Date().timeIntervalSince1970,
            expiresAt: Date().addingTimeInterval(60).timeIntervalSince1970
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
                twitch: WebProviderCredentials(clientID: "id", clientSecret: "secret")
            ),
            manager: manager,
            apiRoutes: apiRoutes
        )
        let router = HTTPRouter()
        await webRoutes.configure(router)
        return router
    }

    private func json(_ response: HTTPResponse) throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: response.body) as? [String: Any])
    }
}

private actor StubNotificationProvider: WebNotificationProvider {
    private(set) var accountsTouched: Set<String> = []
    private(set) var updates: [WebNotificationSettingsUpdate] = []
    private var testError: WebNotificationError?

    func setTestError(_ error: WebNotificationError?) { testError = error }

    private var settings: WebNotificationSettings {
        WebNotificationSettings(preferences: MinerNotificationPreferences(), discordAvailable: false, hasToken: false)
    }

    func notificationSettings(accountId: String) async throws(WebNotificationError) -> WebNotificationSettings {
        accountsTouched.insert(accountId)
        return settings
    }

    func updateNotificationSettings(accountId: String, _ update: WebNotificationSettingsUpdate) async throws(WebNotificationError) -> WebNotificationSettings {
        accountsTouched.insert(accountId)
        updates.append(update)
        return settings
    }

    func sendTestNotification(accountId: String) async throws(WebNotificationError) {
        accountsTouched.insert(accountId)
        if let testError { throw testError }
    }
}

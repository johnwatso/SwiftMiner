import Foundation
import XCTest
@testable import SwiftMinerService
import SwiftMinerCore

final class WebInvitationRoutesTests: XCTestCase {

    func testNonOperatorCannotSeeOrUseInvitations() async throws {
        let mgr = try await openTempManager()
        try await createSession(mgr, id: "member", principalType: "twitch", principalId: "twitch-member")
        let provider = StubInvitationProvider()
        let router = try await router(manager: mgr, provider: provider)
        let cookie = cookie("member")

        let session = await router.handle(localRequest(method: "GET", path: "/me/session", headers: ["cookie": cookie], body: Data()))
        let invitations = try XCTUnwrap(try json(session)["invitations"] as? [String: Any])
        XCTAssertEqual(invitations["available"] as? Bool, false)
        XCTAssertEqual(invitations["discordDelivery"] as? Bool, false)

        let create = await router.handle(localRequest(
            method: "POST", path: "/me/invitations", headers: ["cookie": cookie, "x-sm-csrf": "csrf"], body: Data("{}".utf8)
        ))
        XCTAssertEqual(create.statusCode, 403)
        let members = await router.handle(localRequest(method: "GET", path: "/me/invitations/members", headers: ["cookie": cookie], body: Data()))
        XCTAssertEqual(members.statusCode, 403)
        let created = await provider.createCount
        XCTAssertEqual(created, 0)
    }

    func testOperatorCreatesLinkInvitationWithCSRF() async throws {
        let mgr = try await openTempManager()
        try await createSession(mgr, id: "operator", principalType: "local", principalId: "admin")
        let provider = StubInvitationProvider()
        let router = try await router(manager: mgr, provider: provider)
        let cookie = cookie("operator")

        let session = await router.handle(localRequest(method: "GET", path: "/me/session", headers: ["cookie": cookie], body: Data()))
        let availability = try XCTUnwrap(try json(session)["invitations"] as? [String: Any])
        XCTAssertEqual(availability["available"] as? Bool, true)
        XCTAssertEqual(availability["discordDelivery"] as? Bool, true)

        let noCSRF = await router.handle(localRequest(method: "POST", path: "/me/invitations", headers: ["cookie": cookie], body: Data("{}".utf8)))
        XCTAssertEqual(noCSRF.statusCode, 403)

        let create = await router.handle(localRequest(
            method: "POST", path: "/me/invitations", headers: ["cookie": cookie, "x-sm-csrf": "csrf"], body: Data("{}".utf8)
        ))
        XCTAssertEqual(create.statusCode, 201)
        let body = try json(create)
        XCTAssertEqual(body["id"] as? String, "inv-1")
        XCTAssertEqual(body["status"] as? String, "pending")
        XCTAssertEqual(body["delivery"] as? String, "link")
        XCTAssertTrue(body["recipient"] is NSNull, "Documented shape keeps an explicit null recipient")
        XCTAssertTrue(body["connectedAccount"] is NSNull)
        XCTAssertNotNil(body["expiresAt"] as? String)
    }

    func testMembersRouteIsNotCapturedByInvitationIdRoute() async throws {
        let mgr = try await openTempManager()
        try await createSession(mgr, id: "operator", principalType: "local", principalId: "admin")
        let router = try await router(manager: mgr, provider: StubInvitationProvider())

        let response = await router.handle(localRequest(
            method: "GET", path: "/me/invitations/members", headers: ["cookie": cookie("operator")], body: Data()
        ))
        XCTAssertEqual(response.statusCode, 200)
        let members = try XCTUnwrap(try json(response)["members"] as? [[String: Any]])
        XCTAssertEqual(members.first?["discordId"] as? String, "123456789012345678")
        XCTAssertEqual(members.first?["displayName"] as? String, "Friend")
    }

    func testSendRequiresCSRFAndMapsProviderErrors() async throws {
        let mgr = try await openTempManager()
        try await createSession(mgr, id: "operator", principalType: "local", principalId: "admin")
        let provider = StubInvitationProvider()
        let router = try await router(manager: mgr, provider: provider)
        let headers = ["cookie": cookie("operator"), "x-sm-csrf": "csrf"]
        let send = Data(#"{"discordId":"123456789012345678"}"#.utf8)

        let noCSRF = await router.handle(localRequest(
            method: "POST", path: "/me/invitations/inv-1/send", headers: ["cookie": cookie("operator")], body: send
        ))
        XCTAssertEqual(noCSRF.statusCode, 403)

        let malformed = await router.handle(localRequest(method: "POST", path: "/me/invitations/inv-1/send", headers: headers, body: Data("{}".utf8)))
        XCTAssertEqual(malformed.statusCode, 400)

        let sent = await router.handle(localRequest(method: "POST", path: "/me/invitations/inv-1/send", headers: headers, body: send))
        XCTAssertEqual(sent.statusCode, 200)
        XCTAssertEqual(try json(sent)["delivery"] as? String, "discord")

        await provider.setSendError(.alreadySent)
        let again = await router.handle(localRequest(method: "POST", path: "/me/invitations/inv-1/send", headers: headers, body: send))
        XCTAssertEqual(again.statusCode, 409)
        XCTAssertEqual(try json(again)["error"] as? String, "already_sent")

        let unknown = await router.handle(localRequest(method: "GET", path: "/me/invitations/nope", headers: headers, body: Data()))
        XCTAssertEqual(unknown.statusCode, 404)

        let cancel = await router.handle(localRequest(method: "DELETE", path: "/me/invitations/inv-1", headers: headers, body: Data()))
        XCTAssertEqual(cancel.statusCode, 200)
        let cancelled = await provider.cancelledIds
        XCTAssertEqual(cancelled, ["inv-1"])
    }

    func testInvitationsReportUnavailableWithoutAProvider() async throws {
        let mgr = try await openTempManager()
        try await createSession(mgr, id: "operator", principalType: "local", principalId: "admin")
        let router = try await router(manager: mgr, provider: nil)
        let cookie = cookie("operator")

        let session = await router.handle(localRequest(method: "GET", path: "/me/session", headers: ["cookie": cookie], body: Data()))
        let availability = try XCTUnwrap(try json(session)["invitations"] as? [String: Any])
        XCTAssertEqual(availability["available"] as? Bool, false)

        let create = await router.handle(localRequest(
            method: "POST", path: "/me/invitations", headers: ["cookie": cookie, "x-sm-csrf": "csrf"], body: Data("{}".utf8)
        ))
        XCTAssertEqual(create.statusCode, 503)
    }

    // MARK: - Helpers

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

    private func router(manager: SQLiteManager, provider: StubInvitationProvider?) async throws -> HTTPRouter {
        let apiRoutes = DiscordAPIRoutes(
            manager: manager,
            projectionBuilder: DiscordProjectionBuilder(manager: manager),
            apiKey: "test-api-key"
        )
        if let provider { await apiRoutes.setInvitationProvider(provider) }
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

private actor StubInvitationProvider: WebInvitationProvider {
    private(set) var createCount = 0
    private(set) var cancelledIds: [String] = []
    private var sendError: WebInvitationError?

    func setSendError(_ error: WebInvitationError?) { sendError = error }

    private func invitation(_ id: String, delivery: WebInvitation.Delivery = .link) -> WebInvitation {
        WebInvitation(
            id: id,
            invitationURL: "https://swiftminer.app/setup/?from=operator#invitation=v1.test",
            expiresAt: Date().addingTimeInterval(1800),
            status: .pending,
            delivery: delivery,
            recipient: delivery == .discord ? WebInvitationRecipient(discordId: "123456789012345678", displayName: "Friend") : nil
        )
    }

    func availability() async -> WebInvitationAvailability {
        WebInvitationAvailability(available: true, discordDelivery: true)
    }

    func createInvitation() async throws(WebInvitationError) -> WebInvitation {
        createCount += 1
        return invitation("inv-\(createCount)")
    }

    func invitation(id: String) async throws(WebInvitationError) -> WebInvitation {
        guard id == "inv-1" else { throw .notFound }
        return invitation(id)
    }

    func sendInvitation(id: String, toDiscordId discordId: String) async throws(WebInvitationError) -> WebInvitation {
        if let sendError { throw sendError }
        return invitation(id, delivery: .discord)
    }

    func cancelInvitation(id: String) async throws(WebInvitationError) {
        cancelledIds.append(id)
    }

    func invitableMembers() async throws(WebInvitationError) -> [WebInvitationMember] {
        [WebInvitationMember(discordId: "123456789012345678", displayName: "Friend", username: "friend")]
    }
}

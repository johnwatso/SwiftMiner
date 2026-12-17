import Foundation
import XCTest
@testable import SwiftMiner
@testable import SwiftMinerService
import SwiftMinerCore

final class InvitationEmailTests: XCTestCase {
    func testMailLinkGoesThroughTheDashboardAndStillNeedsApproval() async throws {
        let address = try XCTUnwrap(URL(string: "https://dashboard.example:8443/"))
        let manager = SQLiteManager(databaseURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let api = DiscordAPIRoutes(manager: manager, projectionBuilder: DiscordProjectionBuilder(manager: manager),
                                   apiKey: "test-api-key")
        let access = WebAccessRequests(available: { _ in true }, start: {
            XCTFail("Mail must never start Twitch activation")
            throw CancellationError()
        }, attach: { _, _ in XCTFail() })
        await api.setWebAccessRequests(access)
        let routes = WebDashboardRoutes(
            config: WebDashboardConfig(baseURL: address, discord: nil,
                                       twitch: WebProviderCredentials(clientID: "id", clientSecret: "secret")),
            manager: manager, apiRoutes: api
        )
        let link = try await routes.createHostInvitation(for: address)
        let body = InvitationEmailBody(username: "alex", invitationURL: link)
        XCTAssertEqual(body.subject, "@alex invited you to SwiftMiner")
        let html = body.html
        XCTAssertTrue(link.absoluteString.hasPrefix("https://dashboard.example:8443/invite?code="))
        XCTAssertEqual(html.components(separatedBy: "href=\"\(link.absoluteString)\"").count, 3)
        XCTAssertTrue(html.contains("https://swiftminer.app/icon-192.png"))
        XCTAssertTrue(html.contains("https://swiftminer.app/help/invited-to-swiftminer/"))
        XCTAssertTrue(html.contains("30 minutes"))
        XCTAssertTrue(html.contains("request access"))
        XCTAssertFalse(html.contains("swiftminer.app/setup"))
        XCTAssertFalse(html.contains("twitch.tv/activate"))
        let token = try XCTUnwrap(URLComponents(url: link, resolvingAgainstBaseURL: false)?.queryItems?.first?.value)
        let digest = await access.validInvitation(token)
        let key = try XCTUnwrap(digest)
        let identity = SetupIdentity(twitchID: "42", login: "friend", discordID: nil)
        let claimed = await access.claimInvitation(key, session: "recipient", identity: identity)
        XCTAssertTrue(claimed)
        let reused = await access.claimInvitation(key, session: "other", identity: identity)
        XCTAssertFalse(reused)
        let requested = await access.request("recipient", identity: identity)
        XCTAssertTrue(requested)
        let pending = await access.current("recipient", identity: identity)
        XCTAssertEqual(pending.status, .pending)
        XCTAssertNil(pending.userCode)
        let premature = await access.activate("recipient", id: pending.id)
        XCTAssertFalse(premature)
        let approved = await access.decide(pending.id, approve: true)
        XCTAssertTrue(approved)
    }

    func testInactiveOrChangedDashboardCannotIssueMailLinks() async throws {
        let address = try XCTUnwrap(URL(string: "https://dashboard.example"))
        let manager = SQLiteManager(databaseURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let api = DiscordAPIRoutes(manager: manager, projectionBuilder: DiscordProjectionBuilder(manager: manager),
                                   apiKey: "test-api-key")
        await api.setWebAccessRequests(WebAccessRequests(available: { _ in true },
            start: { throw CancellationError() }, attach: { _, _ in XCTFail() }))
        let creds = WebProviderCredentials(clientID: "id", clientSecret: "secret")
        let local = try XCTUnwrap(URL(string: "http://localhost:8080"))
        for (base, expected, twitch) in [(address, address, nil), (local, local, creds), (address, local, creds)] {
            let routes = WebDashboardRoutes(config: WebDashboardConfig(baseURL: base, discord: nil, twitch: twitch),
                                            manager: manager, apiRoutes: api)
            do {
                _ = try await routes.createHostInvitation(for: expected)
                XCTFail("Cannot send an invitation for this configuration")
            } catch {
                XCTAssertEqual(error, .unavailable)
            }
        }
    }

    func testDraftScriptCompilesWithoutSendingOrAddressingMail() async throws {
        let link = try XCTUnwrap(URL(string: "https://dashboard.example/invite?code=example"))
        let body = InvitationEmailBody(username: "A & <B> \"C\" \\ D", invitationURL: link)
        XCTAssertTrue(body.html.contains("A &amp; &lt;B&gt; &quot;C&quot;"))
        let source = await MailInvitationComposer.composeSource(subject: body.subject, html: body.html)
        XCTAssertTrue(source.contains("make new outgoing message"))
        XCTAssertTrue(source.contains("html content:"))
        XCTAssertTrue(source.contains("visible:true"))
        XCTAssertFalse(source.contains("recipient"))
        XCTAssertNil(source.range(of: #"(?im)^\s*send\b"#, options: .regularExpression))
        // Check the Mail dictionary and quoting without executing Apple Events in the test host.
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).scpt")
        defer { try? FileManager.default.removeItem(at: output) }
        let compiler = Process()
        compiler.executableURL = URL(fileURLWithPath: "/usr/bin/osacompile")
        compiler.arguments = ["-o", output.path, "-e", source]
        try compiler.run()
        compiler.waitUntilExit()
        XCTAssertEqual(compiler.terminationStatus, 0)
        XCTAssertNotNil(Bundle.main.object(forInfoDictionaryKey: "NSAppleEventsUsageDescription"))
    }
}

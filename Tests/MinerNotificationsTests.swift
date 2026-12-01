import Foundation
import XCTest
@testable import SwiftMinerService

final class MinerNotificationsTests: XCTestCase {

    // MARK: - ntfy client

    func testNtfyRequestUsesJSONPublishingAndBearerToken() throws {
        let destination = NtfyDestination(server: URL(string: "https://ntfy.example.com")!, topic: "swiftminer-abc", token: "tk_secret")
        let message = NtfyMessage(title: "Pokémon complete", body: "All rewards claimed.", priority: .high, tags: ["tada"], click: "https://swiftminer.example.com/app#/drops")
        let request = NtfyClient.request(for: message, to: destination)

        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.absoluteString, "https://ntfy.example.com", "JSON publishing posts to the server root")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer tk_secret")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertNil(request.value(forHTTPHeaderField: "Title"), "Titles travel in the JSON body so non-ASCII names survive")

        let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
        XCTAssertEqual(body["topic"] as? String, "swiftminer-abc")
        XCTAssertEqual(body["title"] as? String, "Pokémon complete")
        XCTAssertEqual(body["message"] as? String, "All rewards claimed.")
        XCTAssertEqual(body["priority"] as? Int, 4)
        XCTAssertEqual(body["tags"] as? [String], ["tada"])
        XCTAssertEqual(body["click"] as? String, "https://swiftminer.example.com/app#/drops")
    }

    func testNtfyRequestOmitsAuthorizationWithoutToken() {
        let destination = NtfyDestination(server: URL(string: "https://ntfy.sh")!, topic: "t", token: nil)
        let request = NtfyClient.request(for: NtfyMessage(title: "a", body: "b"), to: destination)
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
    }

    func testNtfySendMapsStatusCodes() async {
        func client(status: Int?) -> NtfyClient {
            NtfyClient(transport: { request in
                guard let status else { throw URLError(.notConnectedToInternet) }
                return (Data(), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
            })
        }
        let destination = NtfyDestination(server: URL(string: "https://ntfy.sh")!, topic: "t", token: nil)
        let message = NtfyMessage(title: "a", body: "b")

        do { try await client(status: 200).send(message, to: destination) } catch { XCTFail("200 should succeed") }
        for (status, expected) in [(401, NtfyError.unauthorized), (403, .unauthorized), (429, .rejected(statusCode: 429))] {
            do {
                try await client(status: status).send(message, to: destination)
                XCTFail("\(status) should throw")
            } catch {
                XCTAssertEqual(error, expected)
            }
        }
        do {
            try await client(status: nil).send(message, to: destination)
            XCTFail("network failure should throw")
        } catch {
            XCTAssertEqual(error, .unreachable)
        }
    }

    func testServerValidationRequiresHTTPSExceptOnTheLocalNetwork() {
        XCTAssertEqual(NtfyClient.validatedServer("https://ntfy.sh/")?.absoluteString, "https://ntfy.sh")
        XCTAssertEqual(NtfyClient.validatedServer(" https://push.example.com:8443 ")?.absoluteString, "https://push.example.com:8443")
        XCTAssertNotNil(NtfyClient.validatedServer("http://192.168.1.20:8080"))
        XCTAssertNotNil(NtfyClient.validatedServer("http://10.0.0.5"))
        XCTAssertNotNil(NtfyClient.validatedServer("http://172.20.1.1"))
        XCTAssertNotNil(NtfyClient.validatedServer("http://localhost:2586"))
        XCTAssertNotNil(NtfyClient.validatedServer("http://ntfy.local"))

        XCTAssertNil(NtfyClient.validatedServer("http://ntfy.sh"), "A token must not cross the internet in the clear")
        XCTAssertNil(NtfyClient.validatedServer("http://172.32.0.1"))
        XCTAssertNil(NtfyClient.validatedServer("http://8.8.8.8"))
        XCTAssertNil(NtfyClient.validatedServer("ftp://ntfy.sh"))
        XCTAssertNil(NtfyClient.validatedServer("ntfy.sh"))
        XCTAssertNil(NtfyClient.validatedServer("https://user:pass@ntfy.sh"))
        XCTAssertNil(NtfyClient.validatedServer("https://ntfy.sh/?x=1"))
        XCTAssertNil(NtfyClient.validatedServer(""))
    }

    func testTopicValidation() {
        XCTAssertTrue(NtfyClient.isValidTopic("swiftminer_A-1"))
        XCTAssertTrue(NtfyClient.isValidTopic(String(repeating: "a", count: 64)))
        XCTAssertFalse(NtfyClient.isValidTopic(""))
        XCTAssertFalse(NtfyClient.isValidTopic(String(repeating: "a", count: 65)))
        XCTAssertFalse(NtfyClient.isValidTopic("has space"))
        XCTAssertFalse(NtfyClient.isValidTopic("a/b"))
        XCTAssertFalse(NtfyClient.isValidTopic("café"))
    }

    // MARK: - Preferences and contract

    func testPreferencesDefaultToPreviousBehaviourAndDecodePartialRecords() throws {
        let defaults = MinerNotificationPreferences()
        XCTAssertTrue(defaults.campaignClaimed && defaults.accountLinking && defaults.campaignDetected && defaults.discordEnabled)
        XCTAssertFalse(defaults.ntfyEnabled)
        XCTAssertTrue(defaults.allows(.signInRequired))

        let partial = try JSONDecoder().decode(MinerNotificationPreferences.self, from: Data(#"{"campaignDetected":false}"#.utf8))
        XCTAssertFalse(partial.campaignDetected)
        XCTAssertTrue(partial.campaignClaimed)
        XCTAssertEqual(partial.ntfyServer, NtfyClient.defaultServer)

        var off = MinerNotificationPreferences()
        off.campaignClaimed = false
        off.accountLinking = false
        off.campaignDetected = false
        XCTAssertTrue(off.allows(.signInRequired), "Sign-in problems stop mining, so they cannot be silenced")
    }

    func testSettingsResponseNeverCarriesTheToken() throws {
        var preferences = MinerNotificationPreferences()
        preferences.ntfyEnabled = true
        preferences.ntfyTopic = "swiftminer-abc"
        let settings = WebNotificationSettings(preferences: preferences, discordAvailable: false, hasToken: true)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as? [String: Any])

        let events = try XCTUnwrap(json["events"] as? [String: Bool])
        XCTAssertEqual(events, ["campaignClaimed": true, "accountLinking": true, "campaignDetected": true, "signInRequired": true])
        let discord = try XCTUnwrap(json["discord"] as? [String: Bool])
        XCTAssertEqual(discord, ["available": false, "enabled": true])
        let ntfy = try XCTUnwrap(json["ntfy"] as? [String: Any])
        XCTAssertEqual(ntfy["enabled"] as? Bool, true)
        XCTAssertEqual(ntfy["topic"] as? String, "swiftminer-abc")
        XCTAssertEqual(ntfy["server"] as? String, "https://ntfy.sh")
        XCTAssertEqual(ntfy["hasToken"] as? Bool, true)
        XCTAssertNil(ntfy["token"])
    }

    func testErrorCodes() throws {
        let cases: [(WebNotificationError, String, Int)] = [
            (.unavailable, "notifications_unavailable", 503),
            (.minerNotFound, "miner_not_found", 404),
            (.invalidServer, "invalid_ntfy_server", 400),
            (.invalidTopic, "invalid_ntfy_topic", 400),
            (.ntfyNotConfigured, "ntfy_not_configured", 409),
            (.testRateLimited, "test_rate_limited", 429),
            (.delivery(.unauthorized), "ntfy_unauthorized", 502),
            (.delivery(.rejected(statusCode: 500)), "ntfy_delivery_failed", 502),
            (.delivery(.unreachable), "ntfy_unreachable", 502),
        ]
        for (error, code, status) in cases {
            let response = error.response
            XCTAssertEqual(response.statusCode, status)
            let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: response.body) as? [String: Any])
            XCTAssertEqual(body["error"] as? String, code)
        }
    }
}

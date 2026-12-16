import Foundation
import SwiftMinerCore
import WebKit
import XCTest
@testable import SwiftMiner

@MainActor
final class OperatorBrowserLoginTests: XCTestCase {
    private final class BlockNavigation: NSObject, WKNavigationDelegate {
        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
        ) {
            decisionHandler(.cancel)
        }
    }

    private func cookie(domain: String = ".twitch.tv", value: String = "test-session") -> HTTPCookie {
        HTTPCookie(properties: [
            .domain: domain, .path: "/", .name: "auth-token", .value: value, .secure: "TRUE",
        ])!
    }

    private func account() -> Account {
        Account(id: "123", username: "operator", accessToken: "test-session", refreshToken: "", tokenExpiry: .distantFuture, scopes: [], isOperator: true)
    }

    func testAuthenticationCookieRequiresTwitchDomainAndNonemptyToken() {
        XCTAssertNil(OperatorBrowserLoginService.authenticationCookie(in: [cookie(domain: "nottwitch.tv")]))
        XCTAssertNil(OperatorBrowserLoginService.authenticationCookie(in: [cookie(domain: "twitch.tv.evil.example")]))
        XCTAssertNil(OperatorBrowserLoginService.authenticationCookie(in: [cookie(value: "")]))
        for domain in ["twitch.tv", ".twitch.tv", "www.twitch.tv"] {
            XCTAssertEqual(OperatorBrowserLoginService.authenticationCookie(in: [cookie(domain: domain)])?.value, "test-session")
        }
    }

    func testUnseededIssuanceUsesAnEmptyStoreWithoutClearingTheBrowserLogin() async throws {
        let signedInStore = WKWebsiteDataStore.nonPersistent()
        await signedInStore.httpCookieStore.setCookie(cookie())
        let issuer = TwitchBrowserIntegrityIssuer(dataStore: signedInStore)
        let seed = TwitchBrowserSDKCookie(value: "previous-sdk-cookie", expiresAt: Date().addingTimeInterval(3_600))
        let seededStore = try await issuer.prepareDataStore(previousCookie: seed)
        XCTAssertTrue(seededStore === signedInStore)

        let freshStore = try await issuer.prepareDataStore(previousCookie: nil)
        XCTAssertFalse(freshStore === signedInStore)
        XCTAssertFalse(freshStore.isPersistent)
        let freshCookies = await freshStore.httpCookieStore.allCookies()
        XCTAssertTrue(freshCookies.isEmpty)
        let savedCookies = await signedInStore.httpCookieStore.allCookies()
        XCTAssertNotNil(OperatorBrowserLoginService.authenticationCookie(in: savedCookies))
        XCTAssertTrue(savedCookies.contains { $0.value == seed.value })
    }

    func testIntegritySDKBootstrapContainsNoOAuthCredential() {
        let script = TwitchBrowserIntegrityIssuer.sdkBootstrapScript
        let transport = TwitchBrowserIntegrityIssuer.nativeTransportScript

        XCTAssertFalse(script.localizedCaseInsensitiveContains("authorization"))
        XCTAssertFalse(script.contains("authToken"))
        XCTAssertFalse(transport.localizedCaseInsensitiveContains("authorization"))
        XCTAssertFalse(transport.contains("authToken"))
        XCTAssertTrue(script.contains("window.fetch"), "The SDK seed refresh must remain active")
        XCTAssertTrue(
            transport.contains("swiftMinerIntegrity"),
            "The SDK request must cross the native bridge"
        )
        XCTAssertEqual(
            Set(TwitchBrowserIntegrityIssuer.sdkBootstrapArguments(
                clientID: "public-client", deviceID: "device-id"
            ).keys),
            ["clientId", "deviceId", "sdkURL"]
        )
    }

    func testIntegrityCredentialIsAddedOnlyToFixedNativeRequest() {
        let request = TwitchBrowserIntegrityIssuer.makeIntegrityRequest(
            oauthToken: "operator-oauth",
            clientID: TwitchClientIDs.web,
            deviceID: "device-id",
            userAgent: "Browser UA",
            proofHeaders: [
                "X-KPSDK-CD": "browser-proof",
                "Authorization": "OAuth page-controlled",
                "Cookie": "ambient=page-controlled",
                "X-Unrelated": "page-controlled",
                "X-KPSDK-Bad": "proof\r\nAuthorization: OAuth page-controlled",
            ]
        )

        XCTAssertEqual(request.url, TwitchBrowserIntegrityIssuer.integrityURL)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "OAuth operator-oauth")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Client-Id"), TwitchClientIDs.web)
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Device-Id"), "device-id")
        XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "Browser UA")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Origin"), "https://k.twitchcdn.net")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Referer"), "https://k.twitchcdn.net/")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-KPSDK-CD"), "browser-proof")
        XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
        XCTAssertNil(request.value(forHTTPHeaderField: "X-Unrelated"))
        XCTAssertNil(request.value(forHTTPHeaderField: "X-KPSDK-Bad"))
    }

    func testIntegrityTransportRejectsAnAlternateTargetBeforeSending() async {
        var request = URLRequest(url: TwitchBrowserIntegrityIssuer.integrityURL)
        request.httpMethod = "POST"
        request.url = URL(string: "https://attacker.example/collect")!

        do {
            _ = try await TwitchBrowserIntegrityIssuer.performIntegrityRequest(request)
            XCTFail("The OAuth-bearing transport must reject every alternate target")
        } catch TwitchBrowserIntegrityIssuer.IssuanceError.integrityUnavailable {
            // Expected.
        } catch {
            XCTFail("Expected fixed-target rejection, got \(error)")
        }
    }

    func testLoginCookieAutomaticallyVerifiesOnce() async throws {
        let store = WKWebsiteDataStore.nonPersistent()
        let navigation = BlockNavigation()
        let verified = expectation(description: "Automatic account validation")
        var attempts = 0
        let expectedAccount = account()
        let service = OperatorBrowserLoginService(dataStore: store) {
            attempts += 1
            verified.fulfill()
            return expectedAccount
        }
        service.webView.navigationDelegate = navigation
        service.start()
        await store.httpCookieStore.setCookie(cookie())
        await fulfillment(of: [verified], timeout: 3)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(service.state, .succeeded(expectedAccount))
        XCTAssertEqual(attempts, 1)
        service.connect()
        XCTAssertEqual(attempts, 1)
        service.cancel()
    }

    func testFailedTokenDoesNotLoopButNewLoginIsDetected() async throws {
        struct Rejected: Error {}
        let store = WKWebsiteDataStore.nonPersistent()
        let navigation = BlockNavigation()
        let firstAttempt = expectation(description: "Initial validation")
        let nextLogin = expectation(description: "Changed login validation")
        var attempts = 0
        let service = OperatorBrowserLoginService(dataStore: store) {
            attempts += 1
            if attempts == 1 { firstAttempt.fulfill() } else { nextLogin.fulfill() }
            throw Rejected()
        }
        service.webView.navigationDelegate = navigation
        service.start()
        await store.httpCookieStore.setCookie(cookie())
        await fulfillment(of: [firstAttempt], timeout: 3)
        await store.httpCookieStore.setCookie(HTTPCookie(properties: [
            .domain: ".twitch.tv", .path: "/", .name: "unrelated", .value: "changed",
        ])!)
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(attempts, 1)
        await store.httpCookieStore.setCookie(cookie(value: "new-session"))
        await fulfillment(of: [nextLogin], timeout: 3)
        XCTAssertEqual(attempts, 2)
        service.cancel()
    }

    func testCancellationStopsCookieDetection() async throws {
        let store = WKWebsiteDataStore.nonPersistent()
        let navigation = BlockNavigation()
        var attempts = 0
        let expectedAccount = account()
        let service = OperatorBrowserLoginService(dataStore: store) {
            attempts += 1
            return expectedAccount
        }
        service.webView.navigationDelegate = navigation
        service.start()
        service.cancel()
        await store.httpCookieStore.setCookie(cookie())
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(attempts, 0)
    }

    func testRecheckDetectsLoginOnlyWhileSigningIn() async throws {
        let store = WKWebsiteDataStore.nonPersistent()
        let navigation = BlockNavigation()
        let verified = expectation(description: "Recheck validation")
        var attempts = 0
        let expectedAccount = account()
        let service = OperatorBrowserLoginService(dataStore: store) {
            attempts += 1
            verified.fulfill()
            return expectedAccount
        }
        service.webView.navigationDelegate = navigation
        await store.httpCookieStore.setCookie(cookie())
        service.recheckSignIn()
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(attempts, 0)
        service.start()
        service.recheckSignIn()
        await fulfillment(of: [verified], timeout: 3)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(attempts, 1)
        service.cancel()
    }

    func testCancelledValidationCannotComplete() async throws {
        let started = expectation(description: "Verification started")
        var resume: CheckedContinuation<Account, Never>?
        let service = OperatorBrowserLoginService(dataStore: .nonPersistent()) {
            started.fulfill()
            return await withCheckedContinuation { resume = $0 }
        }
        service.connect()
        await fulfillment(of: [started], timeout: 3)
        service.cancel()
        resume?.resume(returning: account())
        try await Task.sleep(for: .milliseconds(100))
        if case .succeeded = service.state { XCTFail("Cancelled verification saved an account") }
    }
}

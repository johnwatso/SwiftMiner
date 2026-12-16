import AppKit
import XCTest
import SwiftMinerService
import SwiftMinerCore
@testable import SwiftMiner

@MainActor
final class AdditionalAccountSetupTests: XCTestCase {
    func testRetryAfterAccountLoadFailureRestoresAccountsWithoutRerunningLaunch() async throws {
        let store = TestTokenStore()
        try await store.save(account: Account(
            id: "recovered", username: "fixture", accessToken: "fake", refreshToken: "",
            tokenExpiry: .distantFuture, scopes: []
        ))
        let manager = MinerManager(clientId: "test", tokenStore: store)
        let navigation = NavigationModel(clientId: "test", minerManager: manager)
        await store.failLoads(with: CocoaError(.fileReadNoPermission))
        await navigation.setup()
        XCTAssertEqual(manager.accountLoadState, .failed)
        XCTAssertTrue(manager.miners.isEmpty)
        await store.failLoads(with: nil)
        await navigation.retryAccountLoad()
        await navigation.retryAccountLoad()
        XCTAssertEqual(manager.accountLoadState, .ready)
        XCTAssertEqual(manager.miners.map(\.accountId), ["recovered"])
    }

    func testFirstAccountUsesOperatorBrowserBootstrap() {
        XCTAssertTrue(AdditionalAccountSetup.requiresOperatorBrowser(
            existingAccountCount: 0,
            isReconnecting: false,
            isReconnectingInBrowser: false
        ))
        XCTAssertFalse(AdditionalAccountSetup.shouldPresentChoice(
            existingAccountCount: 0,
            isReconnecting: false
        ))
    }

    func testLocalAdditionAlwaysUsesBrowser() {
        for count in [0, 1, 5] {
            XCTAssertEqual(AdditionalAccountSetup.initialStage(
                existingAccountCount: count,
                isReconnecting: false,
                isReconnectingInBrowser: false,
                isLocalAddition: true
            ), .browserAuthentication)
        }
    }

    func testLocalBrowserAdditionPreservesOperatorRoleAndSession() {
        let context = TwitchAuthenticationContext.browser(.init(
            clientID: "test-client", origin: "https://www.twitch.tv", userAgent: "test-browser",
            integrityToken: "integrity", capturedAt: Date(timeIntervalSince1970: 100),
            expiresAt: .distantFuture, sdkCookieValue: "sdk-cookie",
            cookieExpiresAt: .distantFuture, generation: 1
        ))
        let account = Account(
            id: "123", username: "local", nickname: "Nickname", ownerDiscordId: "discord",
            accessToken: "token", refreshToken: "refresh", tokenExpiry: .distantFuture,
            scopes: ["test-scope"], isOperator: true, authenticationContext: context
        )
        XCTAssertTrue(AdditionalAccountSetup.accountForLocalAddition(account, existingAccountCount: 0).isOperator)
        for count in [1, 5] {
            let saved = AdditionalAccountSetup.accountForLocalAddition(account, existingAccountCount: count)
            XCTAssertFalse(saved.isOperator)
            XCTAssertEqual(saved.id, account.id)
            XCTAssertEqual(saved.nickname, account.nickname)
            XCTAssertEqual(saved.ownerDiscordId, account.ownerDiscordId)
            XCTAssertEqual(saved.accessToken, account.accessToken)
            XCTAssertEqual(saved.refreshToken, account.refreshToken)
            XCTAssertEqual(saved.tokenExpiry, account.tokenExpiry)
            XCTAssertEqual(saved.scopes, account.scopes)
            XCTAssertEqual(saved.authenticationContext, account.authenticationContext)
        }
    }

    func testOperatorReconnectUsesBrowserInsteadOfDeviceFlow() {
        XCTAssertTrue(AdditionalAccountSetup.requiresOperatorBrowser(
            existingAccountCount: 2,
            isReconnecting: true,
            isReconnectingInBrowser: true
        ))
    }

    func testReconnectKeepsTheAccountsExistingSignInKind() {
        // A browser-signed local account must not be downgraded to an Android TV token.
        XCTAssertTrue(AdditionalAccountSetup.reconnectUsesBrowser(
            isOperator: false,
            issuingClientId: TwitchClientIDs.web
        ))
        XCTAssertTrue(AdditionalAccountSetup.reconnectUsesBrowser(isOperator: true, issuingClientId: nil))
        XCTAssertFalse(AdditionalAccountSetup.reconnectUsesBrowser(
            isOperator: false,
            issuingClientId: TwitchClientIDs.tv
        ))
        XCTAssertFalse(AdditionalAccountSetup.reconnectUsesBrowser(isOperator: false, issuingClientId: nil))
    }

    func testOperatorReconnectStartsInBrowserStage() {
        for count in [0, 2] {
            XCTAssertEqual(AdditionalAccountSetup.initialStage(
                existingAccountCount: count,
                isReconnecting: true,
                isReconnectingInBrowser: true
            ), .browserAuthentication)
        }
    }

    func testNonOperatorReconnectStartsInDeviceStage() {
        for count in [0, 2] {
            XCTAssertEqual(AdditionalAccountSetup.initialStage(
                existingAccountCount: count,
                isReconnecting: true,
                isReconnectingInBrowser: false
            ), .authentication)
        }
    }

    func testRemoteMinerReconnectKeepsDeviceFlow() {
        XCTAssertFalse(AdditionalAccountSetup.requiresOperatorBrowser(
            existingAccountCount: 2,
            isReconnecting: true,
            isReconnectingInBrowser: false
        ))
    }

    func testStaleReconnectDoesNotMasqueradeAsFirstAccountSetup() {
        XCTAssertFalse(AdditionalAccountSetup.requiresOperatorBrowser(
            existingAccountCount: 0,
            isReconnecting: true,
            isReconnectingInBrowser: false
        ))
    }

    func testSecondAccountPresentsPurposeChoice() {
        XCTAssertTrue(AdditionalAccountSetup.shouldPresentChoice(
            existingAccountCount: 1,
            isReconnecting: false
        ))
    }

    func testReconnectingAccountNeverPresentsPurposeChoice() {
        XCTAssertFalse(AdditionalAccountSetup.shouldPresentChoice(
            existingAccountCount: 2,
            isReconnecting: true
        ))
    }

}

@MainActor
final class SwiftBotMemberTests: XCTestCase {
    func testMemberWithoutBotFlagIsTreatedAsAPerson() throws {
        let payload = Data(#"{"discord_id":"123","display_name":"Gabe","username":"gabe"}"#.utf8)

        let member = try JSONDecoder().decode(SwiftBotDiscordUser.self, from: payload)

        XCTAssertFalse(member.isBot)
    }

    func testBotFlagIsDecodedFromSwiftBotPayload() throws {
        let payload = Data(#"{"discord_id":"9","display_name":"CatBot","bot":true}"#.utf8)

        XCTAssertTrue(try JSONDecoder().decode(SwiftBotDiscordUser.self, from: payload).isBot)
    }

}

@MainActor
final class AccountRemovalCleanupTests: XCTestCase {
    func testRelaunchRetriesOnlyMissingAccountsAfterStorageRecovers() async throws {
        let suite = "com.swiftminer.tests.removal.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let unavailable = AccountRemovalCleanup(defaults: defaults) { _ in
            throw CocoaError(.fileWriteNoPermission)
        }
        for id in ["deleted", "readded"] {
            do {
                try await unavailable.finish(id)
                XCTFail("Database failure must reach the caller")
            } catch let error as CocoaError {
                XCTAssertEqual(error.code, .fileWriteNoPermission)
            }
        }

        let store = TestTokenStore()
        try await store.save(account: Account(
            id: "readded", username: "fern", accessToken: "new", refreshToken: "",
            tokenExpiry: Date().addingTimeInterval(3600), scopes: []
        ))
        var removed: [String] = []
        let relaunched = AccountRemovalCleanup(defaults: defaults) { removed.append($0) }
        await store.failLoads(with: CocoaError(.fileReadNoPermission))
        await relaunched.resume(using: store)
        XCTAssertTrue(removed.isEmpty)
        await store.failLoads(with: nil)
        await relaunched.resume(using: store)
        XCTAssertEqual(removed, ["deleted"])
        try await store.deleteAccount(twitchUserId: "readded")
        await relaunched.resume(using: store)
        XCTAssertEqual(removed, ["deleted"], "Both pending IDs should have been cleared")
    }
}

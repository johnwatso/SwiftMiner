import AppKit
import struct SwiftUI.Binding
import class SwiftUI.NSHostingController
import protocol SwiftUI.ToggleStyle
import protocol SwiftUI.View
import XCTest
@testable import SwiftMiner
@testable import SwiftMinerCore

@MainActor
final class SettingsBackupTests: XCTestCase {
    private var settings: Settings!

    override func setUp() async throws {
        try await super.setUp()
        settings = Settings.shared
        settings.resetToDefaults()
    }

    override func tearDown() async throws {
        settings.resetToDefaults()
        settings = nil
        try await super.tearDown()
    }

    func testLocalCredentialChangesRotateTheSessionVersion() {
        var version = settings.webDashboardLocalSessionVersion
        settings.webDashboardLocalUsername = "new-operator"
        XCTAssertNotEqual(settings.webDashboardLocalSessionVersion, version)
        version = settings.webDashboardLocalSessionVersion
        settings.webDashboardLocalPasswordHash = "new-hash"
        XCTAssertNotEqual(settings.webDashboardLocalSessionVersion, version)
        version = settings.webDashboardLocalSessionVersion
        settings.webDashboardLocalEnabled = false
        settings.webDashboardLocalEnabled = true
        XCTAssertNotEqual(settings.webDashboardLocalSessionVersion, version)
        version = settings.webDashboardLocalSessionVersion
        settings.webDashboardLocalEnabled = true
        XCTAssertEqual(settings.webDashboardLocalSessionVersion, version, "Writing the same setting preserves sessions")
    }

    func testSecretWriteFailureNeverSavesReplacementInPreferences() {
        for key in SecretStore.Key.allCases {
            let defaults = Settings.appStorageStore
            let original = defaults.object(forKey: key.rawValue)
            defer { defaults.set(original, forKey: key.rawValue) }
            for legacy in [nil, "legacy"] as [String?] {
                defaults.set(legacy, forKey: key.rawValue)
                XCTAssertFalse(Settings.writeSecret(key, "replacement") { _, _ in throw CocoaError(.fileWriteUnknown) })
                XCTAssertEqual(defaults.string(forKey: key.rawValue), legacy)
            }
        }
    }

    func testMissingPairingSecretsAreGenerated() {
        settings.ensureSwiftBotSecrets()

        XCTAssertEqual(settings.swiftBotHmacSecret.count, 64)
        XCTAssertEqual(settings.swiftMinerAPIKey.count, 64)
    }

    /// A pairing secret the Keychain will not hand over must survive launch: replacing it
    /// silently unpairs SwiftBot, which still holds the original.
    func testUnreadablePairingSecretsAreNotReplaced() throws {
        let hmacSecret = String(repeating: "a", count: 64)
        let apiKey = String(repeating: "b", count: 64)
        try SecretStore.write(.swiftBotHmacSecret, hmacSecret)
        try SecretStore.write(.swiftMinerAPIKey, apiKey)
        SecretStore.setUnreadableForTesting(.swiftBotHmacSecret, true)
        SecretStore.setUnreadableForTesting(.swiftMinerAPIKey, true)

        settings.ensureSwiftBotSecrets()

        SecretStore.setUnreadableForTesting(.swiftBotHmacSecret, false)
        SecretStore.setUnreadableForTesting(.swiftMinerAPIKey, false)
        XCTAssertEqual(SecretStore.read(.swiftBotHmacSecret), hmacSecret)
        XCTAssertEqual(SecretStore.read(.swiftMinerAPIKey), apiKey)
    }

    func testQuietHoursHandlesOvernightWindow() {
        settings.quietHoursEnabled = true
        settings.quietHoursStartMinute = 22 * 60
        settings.quietHoursEndMinute = 7 * 60

        XCTAssertFalse(settings.allowsOperatorNotifications(at: date(hour: 23)))
        XCTAssertFalse(settings.allowsOperatorNotifications(at: date(hour: 6)))
        XCTAssertTrue(settings.allowsOperatorNotifications(at: date(hour: 12)))
    }

    func testBackupRoundTripRestoresOperatorPreferences() throws {
        settings.appearanceStyle = .atomicPurple
        settings.quietHoursEnabled = true
        settings.quietHoursStartMinute = 21 * 60
        settings.quietHoursEndMinute = 8 * 60
        settings.swiftBotEndpoint = "http://127.0.0.1:9000"

        let data = try settings.exportBackupData()
        settings.resetToDefaults()
        try settings.importBackupData(data)

        XCTAssertEqual(settings.appearanceStyle, .atomicPurple)
        XCTAssertTrue(settings.quietHoursEnabled)
        XCTAssertEqual(settings.quietHoursStartMinute, 21 * 60)
        XCTAssertEqual(settings.quietHoursEndMinute, 8 * 60)
        XCTAssertEqual(settings.swiftBotEndpoint, "http://127.0.0.1:9000")
    }

    func testFreshLaunchRestoresLoopbackAddressesWithoutReplacingGeneratedSecrets() throws {
        settings.swiftBotEndpoint = "http://127.0.0.1:9000"
        settings.swiftMinerAPIEndpoint = "http://localhost:9080"
        let backup = try settings.exportBackupData()
        settings.resetToDefaults()
        settings.ensureSwiftBotSecrets()
        let key = settings.swiftMinerAPIKey
        let hmac = settings.swiftBotHmacSecret
        settings.ensureSwiftBotSecrets()
        let unchanged = try settings.exportBackupData()
        XCTAssertFalse(String(decoding: unchanged, as: UTF8.self).contains("unusedStartupPair"))
        try settings.importBackupData(unchanged)

        try settings.importBackupData(backup)

        XCTAssertEqual(settings.swiftBotEndpoint, "http://127.0.0.1:9000")
        XCTAssertEqual(settings.swiftMinerAPIEndpoint, "http://localhost:9080")
        XCTAssertEqual(settings.swiftMinerAPIKey, key)
        XCTAssertEqual(settings.swiftBotHmacSecret, hmac)
        XCTAssertFalse(settings.swiftBotEnabled)
    }

    func testStartupCredentialsCannotRedirectAfterLockActivationOrReplacement() throws {
        settings.swiftBotEndpoint = "http://localhost:9000"
        let backup = try settings.exportBackupData()
        settings.resetToDefaults()
        settings.ensureSwiftBotSecrets()
        SecretStore.setUnreadableForTesting(.swiftMinerAPIKey, true)
        defer { SecretStore.setUnreadableForTesting(.swiftMinerAPIKey, false) }
        try settings.importBackupData(backup)
        XCTAssertTrue(settings.swiftBotEndpoint.isEmpty)

        SecretStore.setUnreadableForTesting(.swiftMinerAPIKey, false)
        settings.swiftBotEnabled = true
        settings.swiftBotEnabled = false
        settings.ensureSwiftBotSecrets()
        try settings.importBackupData(backup)
        XCTAssertTrue(settings.swiftBotEndpoint.isEmpty)

        settings.resetToDefaults()
        settings.ensureSwiftBotSecrets()
        settings.swiftBotHmacSecret = String(repeating: "x", count: 64)
        try settings.importBackupData(backup)
        XCTAssertTrue(settings.swiftBotEndpoint.isEmpty)
    }

    func testRestoresAccountRulesWarningsAndInstallSchedule() throws {
        let expiry = Date(timeIntervalSinceReferenceDate: 5_000_000_000)
        settings.gameFailoverStreamers = [GameFailoverStreamer(gameId: "1", gameName: "Game", streamerLogin: "player")]
        settings.accountPriorityGames = ["a": ["Game"]]
        settings.accountIncludesGlobalPriorityGames = ["b": false]
        settings.accountPrioritySources = ["a": .personal]
        settings.accountExcludedGames = ["a": ["Skip"]]
        settings.notificationPreferencesData = #"{"a":{}}"#
        settings.linkWarningSuppressionsData = #"{"a":[]}"#
        settings.setTemporaryIgnoreWarning(until: expiry, accountId: "a", type: .accountLink)
        settings.autoUpdateInstallPolicy = .scheduled
        settings.autoUpdateInstallHour = 9
        settings.showLogConsole = false
        let data = try settings.exportBackupData()

        settings.resetToDefaults()
        XCTAssertTrue(settings.accountExcludedGames.isEmpty)
        XCTAssertEqual(settings.notificationPreferencesData, "{}")
        XCTAssertEqual(settings.linkWarningSuppressionsData, "{}")
        XCTAssertTrue(settings.activeIgnoredWarnings.isEmpty)
        XCTAssertEqual(settings.autoUpdateInstallPolicy, .whenIdle)
        XCTAssertEqual(settings.autoUpdateInstallHour, 3)

        try settings.importBackupData(data)
        XCTAssertEqual(settings.gameFailoverStreamers.first?.streamerLogin, "player")
        XCTAssertEqual(settings.accountPriorityGames, ["a": ["Game"]])
        XCTAssertEqual(settings.accountIncludesGlobalPriorityGames, ["b": false])
        XCTAssertEqual(settings.accountPrioritySources, ["a": .personal])
        XCTAssertEqual(settings.accountExcludedGames, ["a": ["Skip"]])
        XCTAssertEqual(settings.notificationPreferencesData, #"{"a":{}}"#)
        XCTAssertEqual(settings.linkWarningSuppressionsData, #"{"a":[]}"#)
        XCTAssertEqual(settings.temporaryWarningExpiry(accountId: "a", type: .accountLink), expiry)
        XCTAssertEqual(settings.autoUpdateInstallPolicy, .scheduled)
        XCTAssertEqual(settings.autoUpdateInstallHour, 9)
        XCTAssertFalse(settings.showLogConsole)
    }

    func testImportUpdatesExistingEngineAndRecoveryPreferencesBeforeReturning() async throws {
        let manager = MinerManager(clientId: "test", tokenStore: InMemoryTokenStore())
        let navigation = NavigationModel(clientId: "test", minerManager: manager)
        let id = try manager.addAccount(Account(
            id: "a", username: "fixture", accessToken: "fixture", refreshToken: "",
            tokenExpiry: .distantFuture, scopes: []
        ))
        let engine = try XCTUnwrap(manager.getEngine(minerId: id))
        settings.antiStallRecoveryEnabled = false
        settings.showClaimNotifications = false
        settings.accountExcludedGames = ["a": ["Skip"], "b": ["Other"]]
        settings.setIgnoreAccountLinkWarnings(true, for: "a", gameId: "1")
        settings.gameFailoverStreamers = [GameFailoverStreamer(gameId: "1", gameName: "Game", streamerLogin: "player")]
        let data = try settings.exportBackupData()
        settings.resetToDefaults()
        await manager.updateIgnoredAccountLinkWarnings(["a:old:accountLink"])

        try await navigation.importSettingsBackup(data)

        let excluded = await engine.excludedGames
        let ignored = await engine.ignoredAccountLinkWarningGames
        let failover = await engine.failoverStreamers
        XCTAssertTrue(excluded.contains("Skip"))
        XCTAssertFalse(excluded.contains("Other"))
        XCTAssertEqual(ignored, ["1"])
        XCTAssertEqual(failover.first?.streamerLogin, "player")
        XCTAssertEqual(manager.currentExcludedGamesByAccount["a"], excluded)
        XCTAssertEqual(manager.ignoredAccountLinkWarnings["a"], ignored)
        XCTAssertEqual(manager.currentFailoverStreamers.first?.streamerLogin, "player")
        XCTAssertFalse(manager.antiStallRecoveryEnabled)
    }

    func testResetClearsDashboardAndRestoresPreferencesWithoutPublishingIt() throws {
        settings.startMinimized = true
        settings.selectedEventFilters = [.scan]
        settings.webDashboardEnabled = true
        settings.webDashboardBaseURL = "https://dashboard.example.com"
        settings.webDashboardSubdomain = "dashboard"
        settings.webDashboardLocalEnabled = false
        settings.webDashboardTwitchOAuthEnabled = false
        settings.webDashboardDiscordOAuthEnabled = false
        settings.webDashboardTwitchClientID = "fixture"
        settings.webDashboardTwitchClientSecret = "fixture"
        settings.webDashboardAnnounced = true
        settings.webDashboardSwiftBotHostname = "bot.example.com"
        let data = try settings.exportBackupData()

        settings.resetToDefaults()
        XCTAssertFalse(settings.startMinimized)
        XCTAssertTrue(settings.selectedEventFilters.contains(.mining))
        XCTAssertFalse(settings.webDashboardEnabled)
        XCTAssertEqual(settings.webDashboardBaseURL, "")
        XCTAssertEqual(settings.webDashboardSubdomain, "swiftminer")
        XCTAssertEqual(settings.webDashboardTwitchClientID, "")
        XCTAssertEqual(settings.webDashboardTwitchClientSecret, "")
        XCTAssertFalse(settings.webDashboardAnnounced)
        XCTAssertEqual(settings.webDashboardSwiftBotHostname, "")

        try settings.importBackupData(data)
        XCTAssertTrue(settings.startMinimized)
        XCTAssertEqual(settings.selectedEventFilters, [.scan])
        XCTAssertFalse(settings.webDashboardEnabled)
        XCTAssertEqual(settings.webDashboardBaseURL, "https://dashboard.example.com")
        XCTAssertEqual(settings.webDashboardSubdomain, "dashboard")
        XCTAssertFalse(settings.webDashboardLocalEnabled)
        XCTAssertFalse(settings.webDashboardTwitchOAuthEnabled)
        XCTAssertFalse(settings.webDashboardDiscordOAuthEnabled)
    }

    func testOrdinaryBackupOmitsCredentialsAndSensitiveURLs() throws {
        settings.twitchClientId = "private-fixture"
        settings.swiftBotHmacSecret = "private-fixture"
        settings.swiftMinerAPIKey = "private-fixture"
        settings.swiftBotWebhookURL = "https://example.com/webhooks/private-fixture"
        settings.swiftBotEndpoint = "https://user:private-fixture@example.com"
        settings.swiftMinerAPIEndpoint = "https://example.com?token=private-fixture"
        settings.webDashboardBaseURL = "https://example.com/#private-fixture"
        settings.webDashboardLocalUsername = "private-fixture"
        settings.webDashboardLocalPasswordHash = "private-fixture"
        settings.webDashboardTwitchClientID = "private-fixture"
        settings.webDashboardTwitchClientSecret = "private-fixture"
        try settings.saveWebDashboardLocalPassword("private-fixture", username: settings.webDashboardLocalUsername)
        let data = try settings.exportBackupData()
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("private-fixture"))
    }

    func testImportCannotRedirectPairedServicesOrEnableDisabledProviders() throws {
        settings.swiftBotEndpoint = "https://other.example.com"
        settings.webDashboardBaseURL = "https://other.example.com"
        let data = try settings.exportBackupData()
        settings.swiftBotEndpoint = "https://local.example.com"
        settings.swiftBotWebhookURL = "https://local.example.com/hook"
        settings.swiftBotHmacSecret = "existing"
        settings.webDashboardBaseURL = "https://local.example.com"
        settings.webDashboardEnabled = true
        settings.webDashboardDiscordOAuthEnabled = false

        try settings.importBackupData(data)
        XCTAssertEqual(settings.swiftBotEndpoint, "https://local.example.com")
        XCTAssertEqual(settings.swiftBotWebhookURL, "https://local.example.com/hook")
        XCTAssertEqual(settings.swiftBotHmacSecret, "existing")
        XCTAssertEqual(settings.webDashboardBaseURL, "https://local.example.com")
        XCTAssertFalse(settings.webDashboardDiscordOAuthEnabled)
    }

    func testOrdinaryImportIgnoresCredentialFieldsAndExternalPairingAddresses() throws {
        settings.swiftBotEnabled = true
        settings.swiftBotEndpoint = "https://other.example.com"
        settings.swiftMinerAPIEndpoint = "https://other.example.com"
        settings.swiftBotWebhookURL = "https://other.example.com/webhook"
        settings.swiftBotHmacSecret = "private-fixture"
        settings.swiftMinerAPIKey = "private-fixture"
        settings.twitchClientId = "private-fixture"
        let data = try settings.exportBackupData(includeSecrets: true)
        settings.resetToDefaults()

        try settings.importBackupData(data)
        XCTAssertFalse(settings.swiftBotEnabled)
        XCTAssertEqual(settings.swiftBotEndpoint, "")
        XCTAssertEqual(settings.swiftMinerAPIEndpoint, "http://127.0.0.1:8080")
        XCTAssertEqual(settings.swiftBotWebhookURL, "")
        XCTAssertEqual(settings.swiftBotHmacSecret, "")
        XCTAssertEqual(settings.swiftMinerAPIKey, "")
        XCTAssertEqual(settings.twitchClientId, "")
    }

    func testLockedPairingIsNotRedirectedDuringImport() throws {
        settings.swiftBotEndpoint = "http://localhost:9000"
        let data = try settings.exportBackupData()
        settings.swiftBotEndpoint = "http://localhost:8000"
        settings.swiftBotHmacSecret = "existing"
        SecretStore.setUnreadableForTesting(.swiftBotHmacSecret, true)
        defer { SecretStore.setUnreadableForTesting(.swiftBotHmacSecret, false) }
        try settings.importBackupData(data)
        XCTAssertEqual(settings.swiftBotEndpoint, "http://localhost:8000")
    }

    func testImportDoesNotRedirectSwiftBotPortalLinksWhenDashboardIsDisabled() throws {
        settings.webDashboardBaseURL = "https://other.example.com"
        let data = try settings.exportBackupData()
        settings.webDashboardBaseURL = "https://portal.example.com"
        settings.swiftBotEnabled = true
        try settings.importBackupData(data)
        XCTAssertEqual(settings.webDashboardBaseURL, "https://portal.example.com")
    }

    func testReviewCorruptGlobalRulesCannotClearLivePreferences() async throws {
        let manager = MinerManager(clientId: "test", tokenStore: InMemoryTokenStore())
        let navigation = NavigationModel(clientId: "test", minerManager: manager)
        let id = try manager.addAccount(Account(
            id: "a", username: "fixture", accessToken: "fixture", refreshToken: "",
            tokenExpiry: .distantFuture, scopes: []
        ))
        let engine = try XCTUnwrap(manager.getEngine(minerId: id))
        settings.antiStallRecoveryEnabled = false
        settings.showClaimNotifications = false
        settings.setGamePreference(Game(id: "12", name: "Skip"), state: .excluded)
        settings.setIgnoreAccountLinkWarnings(true, for: "a", gameId: "12")
        let good = try settings.exportBackupData()
        try await navigation.importSettingsBackup(good)
        let original = try XCTUnwrap(JSONSerialization.jsonObject(with: good) as? [String: Any])
        for field in ["gamePreferencesData", "ignoredWarningsData"] {
            var payload = original
            payload[field] = "{}"
            payload["showClaimNotifications"] = true
            let corrupted = try JSONSerialization.data(withJSONObject: payload)
            do {
                try await navigation.importSettingsBackup(corrupted)
                XCTFail("Accepted invalid \(field)")
            } catch is DecodingError { }

            XCTAssertFalse(settings.showClaimNotifications)
            XCTAssertTrue(settings.excludedGames.contains("Skip"))
            XCTAssertTrue(settings.isIgnoringAccountLinkWarnings(for: "a", gameId: "12"))
            XCTAssertTrue(manager.currentExcludedGamesByAccount["a"]?.contains("Skip") == true)
            XCTAssertEqual(manager.ignoredAccountLinkWarnings["a"], ["12"])
            let excluded = await engine.excludedGames
            let ignored = await engine.ignoredAccountLinkWarningGames
            XCTAssertTrue(excluded.contains("Skip"))
            XCTAssertEqual(ignored, ["12"])
        }
    }

    func testReviewImportedPauseExpiresForMiner() async throws {
        let (navigation, engine) = try await importWarningPause(duration: 60)
        defer { navigation.stopBackgroundWork() }

        settings.pruneExpiredTemporaryIgnoredWarnings(now: Date().addingTimeInterval(61))
        XCTAssertFalse(settings.isIgnoringAccountLinkWarnings(for: "a", gameId: "12"))
        try await assertOnlyPermanentMuteRemains(navigation, engine)
    }

    func testImportedPauseExpiresWithoutReadingSettings() async throws {
        // The imported deadline must replace the one scheduled at startup.
        settings.setTemporaryIgnoreWarning(until: .distantFuture, accountId: "a", gameId: "12", type: .accountLink)
        let (navigation, engine) = try await importWarningPause(duration: 0.5)
        defer { navigation.stopBackgroundWork() }

        // Reading settings would prune the pause and conceal a missing timer.
        try await assertOnlyPermanentMuteRemains(navigation, engine)
        XCTAssertEqual(settings.temporaryIgnoredWarningsData, "{}")
    }

    private func importWarningPause(duration: TimeInterval) async throws -> (NavigationModel, MinerEngine) {
        let manager = MinerManager(clientId: "test", tokenStore: InMemoryTokenStore())
        let navigation = NavigationModel(clientId: "test", minerManager: manager)
        let id = try manager.addAccount(Account(
            id: "a", username: "fixture", accessToken: "fixture", refreshToken: "",
            tokenExpiry: .distantFuture, scopes: []
        ))
        let engine = try XCTUnwrap(manager.getEngine(minerId: id))
        settings.antiStallRecoveryEnabled = false
        settings.showClaimNotifications = false
        settings.setIgnoreAccountLinkWarnings(true, for: "a", gameId: "34")
        let expiry = Date().addingTimeInterval(duration)
        for game in ["12", "34"] {
            settings.setTemporaryIgnoreWarning(until: expiry, accountId: "a", gameId: game, type: .accountLink)
        }
        let good = try settings.exportBackupData()
        settings.resetToDefaults()
        try await navigation.importSettingsBackup(good)
        let before = await engine.ignoredAccountLinkWarningGames
        XCTAssertEqual(before, ["12", "34"])
        XCTAssertEqual(manager.ignoredAccountLinkWarnings["a"], before)
        return (navigation, engine)
    }

    private func assertOnlyPermanentMuteRemains(_ navigation: NavigationModel, _ engine: MinerEngine) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while await engine.ignoredAccountLinkWarningGames.contains("12"), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let after = await engine.ignoredAccountLinkWarningGames
        XCTAssertEqual(after, ["34"])
        XCTAssertEqual(navigation.minerManager.ignoredAccountLinkWarnings["a"], after)
    }

    func testMalformedAccountSettingsRejectImportBeforeChangingPreferences() throws {
        let data = try settings.exportBackupData()
        var payload = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        payload["accountExcludedGamesData"] = #"{"a":true}"#
        settings.accountExcludedGames = ["a": ["Skip"]]
        settings.autoClaimEnabled = false
        XCTAssertThrowsError(try settings.importBackupData(JSONSerialization.data(withJSONObject: payload)))
        XCTAssertEqual(settings.accountExcludedGames, ["a": ["Skip"]])
        XCTAssertFalse(settings.autoClaimEnabled)
    }

    func testLegacyImportLeavesOmittedAccountSettingsAlone() throws {
        let data = try settings.exportBackupData()
        var payload = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        payload.removeValue(forKey: "accountExcludedGamesData")
        payload["autoUpdateInstallHour"] = 80
        settings.accountExcludedGames = ["a": ["Skip"]]
        settings.autoUpdateInstallHour = 10
        try settings.importBackupData(JSONSerialization.data(withJSONObject: payload))
        XCTAssertEqual(settings.accountExcludedGames, ["a": ["Skip"]])
        XCTAssertEqual(settings.autoUpdateInstallHour, 10)
    }

    func testAppearanceChoicesPersistAndInvalidValuesUseDefaults() {
        settings.appearanceStyle = .atomicPurple

        XCTAssertEqual(
            Settings.appStorageStore.string(forKey: "appearanceStyle"),
            "atomicPurple"
        )

        Settings.appStorageStore.set("unknown-style", forKey: "appearanceStyle")
        XCTAssertEqual(settings.appearanceStyle, .standard)
    }

    /// Backups written while SwiftMiner still had its own light/dark switch must
    /// still import. The mode itself is gone — macOS owns it — so the only thing
    /// that has to survive the trip is the style.
    func testBackupCarryingALegacyModeStillImportsTheStyle() throws {
        settings.appearanceStyle = .standard
        let data = try settings.exportBackupData()
        var payload = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        payload["appearanceMode"] = "light"
        payload["appearanceStyle"] = AppearanceStyle.atomicPurple.rawValue
        let older = try JSONSerialization.data(withJSONObject: payload)

        try settings.importBackupData(older)

        XCTAssertEqual(settings.appearanceStyle, .atomicPurple)
    }

    func testCombinedAtomicPurpleBackupRestoresTwitchPurple() throws {
        settings.appearanceStyle = .standard
        let data = try settings.exportBackupData()
        var payload = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        XCTAssertNotNil(payload.removeValue(forKey: "appearanceStyle"))
        payload["appearanceTheme"] = "atomicPurple"
        let older = try JSONSerialization.data(withJSONObject: payload)

        try settings.importBackupData(older)

        XCTAssertEqual(settings.appearanceStyle, .atomicPurple)
        XCTAssertEqual(settings.appearanceStyle.title, "Twitch Purple")
    }

    func testBackupRoundTripRestoresTheMinerArrangement() throws {
        settings.minerOrder = ["c", "a", "b"]

        let data = try settings.exportBackupData()
        settings.resetToDefaults()
        XCTAssertEqual(settings.minerOrder, [])

        try settings.importBackupData(data)
        XCTAssertEqual(settings.minerOrder, ["c", "a", "b"])
    }

    func testABackupWrittenBeforeArrangementsExistedImportsAsNoArrangement() throws {
        settings.minerOrder = ["c", "a", "b"]
        let data = try settings.exportBackupData()

        // An older export is exactly this file without the key, so drop it
        // rather than hand-writing a payload that would drift from the type.
        var payload = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        XCTAssertNotNil(payload.removeValue(forKey: "minerOrderData"))
        let older = try JSONSerialization.data(withJSONObject: payload)

        try settings.importBackupData(older)
        XCTAssertEqual(settings.minerOrder, [])
    }

    func testWebDashboardOAuthProviderSwitchesResetToEnabled() {
        settings.webDashboardTwitchOAuthEnabled = false
        settings.webDashboardDiscordOAuthEnabled = false

        settings.resetToDefaults()

        XCTAssertTrue(settings.webDashboardTwitchOAuthEnabled)
        XCTAssertTrue(settings.webDashboardDiscordOAuthEnabled)
    }

    func testHostedPasswordResetUsesOnlyTheInMemoryStore() throws {
        XCTAssertTrue(SwiftMinerRuntime.isRunningTests)
        try settings.saveWebDashboardLocalPassword("fixture", username: "admin")
        XCTAssertEqual(Settings.testDashboardPasswords["admin"], "fixture")
        settings.resetToDefaults()
        XCTAssertNil(Settings.testDashboardPasswords["admin"])
        XCTAssertNil(settings.webDashboardLocalPassword())
    }

    func testWebDashboardLocalPasswordRoundTripsAndFollowsUsernameChanges() throws {
        defer { settings.deleteWebDashboardLocalPassword(username: "operator") }
        try settings.saveWebDashboardLocalPassword("first-password", username: "admin")
        XCTAssertEqual(settings.webDashboardLocalPassword(), "first-password")

        try settings.saveWebDashboardLocalPassword("second-password", username: "operator")
        settings.webDashboardLocalUsername = "operator"

        XCTAssertEqual(settings.webDashboardLocalPassword(), "second-password")
        settings.webDashboardLocalUsername = "admin"
        XCTAssertNil(settings.webDashboardLocalPassword())
    }

    func testWebDashboardURLRequiresHTTPSOutsideTheLocalNetwork() {
        XCTAssertEqual(
            Settings.normalizedWebDashboardURL(from: "swiftminer.example.com"),
            URL(string: "https://swiftminer.example.com")
        )
        XCTAssertNil(Settings.normalizedWebDashboardURL(from: "http://swiftminer.example.com"))

        for local in [
            "http://localhost:8080",
            "http://127.0.0.1:8080",
            "http://192.168.1.20:8080",
            "http://swiftminer.local:8080",
            "http://mac-mini:8080"
        ] {
            XCTAssertEqual(
                Settings.normalizedWebDashboardURL(from: local),
                URL(string: local),
                "\(local) should remain available for local dashboard access"
            )
        }
    }

    // Report the binding for a changed toggle without depending on how macOS
    // represents SwiftUI switches in the native view hierarchy.
    private struct CaptureToggle: ToggleStyle {
        let onChange: (Binding<Bool>) -> Void

        func makeBody(configuration: Configuration) -> some View {
            configuration.label.onChange(of: configuration.isOn) { _, _ in
                onChange(configuration.$isOn)
            }
        }
    }

    func testBadgeAndEmoteToggleUpdatesMiningPreferences() async throws {
        let manager = MinerManager(clientId: "test", tokenStore: InMemoryTokenStore())
        let navigation = NavigationModel(clientId: "test", minerManager: manager)
        var badgeToggle: Binding<Bool>?
        let root = MiningSettingsView(settings: settings)
            .environment(navigation)
            .toggleStyle(CaptureToggle { badgeToggle = $0 })
        let window = NSWindow(contentViewController: NSHostingController(rootView: root))
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 700, height: 800))
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.close() }
        window.contentView?.layoutSubtreeIfNeeded()

        // Identify the badge toggle by changing only its backing preference.
        XCTAssertFalse(settings.enableBadgesEmotes)
        settings.enableBadgesEmotes = true
        for _ in 0..<100 where badgeToggle == nil || !manager.currentEnableBadgesEmotes {
            try await Task.sleep(for: .milliseconds(10))
        }
        let toggle = try XCTUnwrap(badgeToggle)
        XCTAssertTrue(toggle.wrappedValue)
        XCTAssertTrue(manager.currentEnableBadgesEmotes)

        toggle.wrappedValue = false
        for _ in 0..<100 where manager.currentEnableBadgesEmotes {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(settings.enableBadgesEmotes)
        XCTAssertFalse(manager.currentEnableBadgesEmotes)
        XCTAssertFalse(settings.mineIRLCampaigns)
    }

    func testIRLCampaignsResetToDisabled() {
        settings.mineIRLCampaigns = true

        settings.resetToDefaults()

        XCTAssertFalse(settings.mineIRLCampaigns)
    }

    func testDisablingIRLCampaignsAlsoExcludesSpecialEvents() {
        settings.mineIRLCampaigns = false

        XCTAssertTrue(settings.excludedGames.contains(Game.specialIRLCategoryId))
        XCTAssertTrue(settings.excludedGames.contains(Game.specialEventsCategoryId))

        settings.mineIRLCampaigns = true

        XCTAssertFalse(settings.excludedGames.contains(Game.specialIRLCategoryId))
        XCTAssertFalse(settings.excludedGames.contains(Game.specialEventsCategoryId))
    }

    private func date(hour: Int) -> Date {
        Calendar.current.date(from: DateComponents(year: 2026, month: 5, day: 24, hour: hour))!
    }
}

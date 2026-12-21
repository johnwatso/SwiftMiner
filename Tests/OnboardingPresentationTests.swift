import AppKit
import class SwiftUI.NSHostingController
import XCTest
@testable import SwiftMinerCore
@testable import SwiftMiner

@MainActor
final class OnboardingPresentationTests: XCTestCase {

    var navigation: NavigationModel!
    var settings: Settings!
    var minerManager: MinerManager!

    override func setUp() async throws {
        try await super.setUp()
        settings = Settings.shared
        settings.resetToDefaults()
        
        minerManager = MinerManager(clientId: "test")
        navigation = NavigationModel(clientId: "test", minerManager: minerManager)
    }

    // MARK: - Tests

    func testDetailToolbarStaysAnchoredAcrossSidebarChanges() async throws {
        let manager = MinerManager(clientId: "test", tokenStore: TestTokenStore())
        await manager.setup()
        try manager.addAccount(Account(id: "111", username: "example", accessToken: "", refreshToken: "",
                                       tokenExpiry: .distantPast, scopes: []))
        let model = NavigationModel(clientId: "test", minerManager: manager)
        let app = AppModel(clientId: "test", minerManager: manager)
        let root = ContentView().environment(model).environment(app)
        let window = NSWindow(contentViewController: NSHostingController(rootView: root))
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 960, height: 640))
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.close() }

        // Changes between one and two actions should resize the same native
        // toolbar item from its leading edge, without removing it from the bar.
        var original: NSToolbarItem?
        var trailingEdge: CGFloat?
        for page in [NavigationModel.SidebarItem.overview, .miners, .drops, .events, .overview, .drops] {
            model.selectedItem = page
            try await Task.sleep(for: .milliseconds(100))
            window.contentView?.layoutSubtreeIfNeeded()
            let item = try XCTUnwrap(window.toolbar?.items.last)
            let view = try XCTUnwrap(item.view)
            let frame = view.convert(view.bounds, to: nil)
            XCTAssertGreaterThan(frame.width, 0)
            if let original, let trailingEdge {
                XCTAssertTrue(item === original, "Toolbar replaced on \(page.displayName)")
                XCTAssertEqual(frame.maxX, trailingEdge, accuracy: 1, page.displayName)
            } else {
                original = item
                trailingEdge = frame.maxX
            }
        }
    }

    func testRefreshLeavesStoppedMinerStoppedAndPreservesSelection() async throws {
        let account = Account(id: "1", username: "test", accessToken: "token", refreshToken: "refresh",
                              tokenExpiry: .distantFuture, scopes: [])
        let minerID = try minerManager.addAccount(account)
        navigation.selectedMinerId = minerID
        let miner = try XCTUnwrap(minerManager.getMiner(id: minerID))
        XCTAssertFalse(miner.isRunning)

        await navigation.refreshOverviewData()

        let refreshed = try XCTUnwrap(minerManager.getMiner(id: minerID))
        XCTAssertFalse(refreshed.isRunning)
        XCTAssertEqual(refreshed.workerTaskID, miner.workerTaskID)
        XCTAssertEqual(navigation.selectedMinerId, minerID)
        XCTAssertFalse(navigation.isDropsBackgroundRefreshRunning)
    }


    func test_0Accounts_OnboardingHidden() {
        // Given
        XCTAssertTrue(minerManager.miners.isEmpty)
        XCTAssertFalse(settings.hasDismissedOnboarding)
        
        // When
        navigation.refreshOnboardingPresentation()
        
        // Then
        XCTAssertFalse(navigation.showOnboarding)
        XCTAssertNil(navigation.onboardingPresentation)
    }

    func test_1PlusAccounts_NoPreferences_OnboardingHidden() {
        // Given
        let account = Account(id: "1", username: "test", accessToken: "token", refreshToken: "refresh", tokenExpiry: Date().addingTimeInterval(3600), scopes: [])
        try! minerManager.addAccount(account)
        XCTAssertFalse(minerManager.miners.isEmpty)
        XCTAssertTrue(settings.gamePreferences.isEmpty)
        
        // When
        navigation.refreshOnboardingPresentation()
        
        // Then
        XCTAssertFalse(navigation.showOnboarding)
        XCTAssertNil(navigation.onboardingPresentation)
    }

    func test_1PlusAccounts_Preferences_OnboardingHidden() {
        // Given
        let account = Account(id: "1", username: "test", accessToken: "token", refreshToken: "refresh", tokenExpiry: Date().addingTimeInterval(3600), scopes: [])
        try! minerManager.addAccount(account)
        
        let game = Game(id: "g1", name: "Test Game")
        settings.addGamePreference(game, state: .preferred)
        
        XCTAssertFalse(minerManager.miners.isEmpty)
        XCTAssertFalse(settings.gamePreferences.isEmpty)
        XCTAssertFalse(navigation.isRunningOnboardingSetup)
        
        // When
        navigation.refreshOnboardingPresentation()
        
        // Then
        XCTAssertFalse(navigation.showOnboarding)
        XCTAssertNil(navigation.onboardingPresentation)
    }

    func test_DuplicateAccount_IsRejected() {
        // Given
        let account = Account(id: "1", username: "test", accessToken: "token", refreshToken: "refresh", tokenExpiry: Date().addingTimeInterval(3600), scopes: [])
        try! minerManager.addAccount(account)

        // Then
        XCTAssertThrowsError(try minerManager.addAccount(account)) { error in
            XCTAssertEqual(error as? MinerManager.AccountError, .duplicateAccount(username: "test"))
        }
        XCTAssertEqual(minerManager.miners.count, 1)
    }

    func test_ReauthenticationRejectsADifferentTwitchAccount() async throws {
        let connectedAccount = Account(id: "1", username: "connected", accessToken: "old", refreshToken: "old", tokenExpiry: .distantPast, scopes: [])
        let otherAccount = Account(id: "2", username: "other", accessToken: "new", refreshToken: "new", tokenExpiry: Date().addingTimeInterval(3600), scopes: [])
        let minerId = try minerManager.addAccount(connectedAccount)

        do {
            try await minerManager.replaceAuthentication(for: minerId, with: otherAccount)
            XCTFail("Reauthentication must not replace a miner with a different Twitch account")
        } catch let error as MinerManager.AccountError {
            XCTAssertEqual(
                error,
                .reauthenticationAccountMismatch(expectedUsername: "connected", actualUsername: "other")
            )
        }

        XCTAssertEqual(minerManager.miners.count, 1)
        XCTAssertEqual(minerManager.miners.first?.accountId, connectedAccount.id)
    }

    func test_ReauthenticationClearsTheAuthBlockForTheSameAccount() async throws {
        let expiredAccount = Account(id: "1", username: "connected", accessToken: "old", refreshToken: "old", tokenExpiry: .distantPast, scopes: [])
        let refreshedAccount = Account(id: "1", username: "connected", accessToken: "new", refreshToken: "new", tokenExpiry: Date().addingTimeInterval(3600), scopes: [])
        let minerId = try minerManager.addAccount(expiredAccount)
        minerManager.miners[0].needsAuth = true
        minerManager.miners[0].status = .error

        try await minerManager.replaceAuthentication(for: minerId, with: refreshedAccount)

        XCTAssertFalse(minerManager.miners[0].needsAuth)
        XCTAssertFalse(minerManager.miners[0].isRunning)
        XCTAssertEqual(minerManager.miners[0].status, .idle)
    }

    func test_Dismissed_PanelHidden() {
        // Given
        settings.hasDismissedOnboarding = true
        
        // When
        navigation.refreshOnboardingPresentation()
        
        // Then
        XCTAssertFalse(navigation.showOnboarding)
        XCTAssertNil(navigation.onboardingPresentation)
    }

    func test_SettingsUseIsolatedDefaultsStoreDuringTests() {
        XCTAssertTrue(SwiftMinerRuntime.isRunningTests)
        XCTAssertFalse(
            Settings.appStorageStore === UserDefaults.standard,
            "App-hosted tests must not write Settings changes into the production app defaults domain"
        )
    }

    func test_DefaultTokenStoreStartsEmptyDuringTests() async throws {
        let store = TokenStoreFactory.makeDefault()
        let accounts = try await store.loadAllAccounts()
        XCTAssertTrue(accounts.isEmpty)
        XCTAssertTrue(store is InMemoryTokenStore)
    }

    func test_DefaultTokenStoresDoNotShareAccountsDuringTests() async throws {
        let first = TokenStoreFactory.makeDefault()
        let second = TokenStoreFactory.makeDefault()
        let account = Account(
            id: "isolated",
            username: "isolated",
            accessToken: "token",
            refreshToken: "refresh",
            tokenExpiry: Date().addingTimeInterval(3600),
            scopes: []
        )

        try await first.save(account: account)

        let firstAccounts = try await first.loadAllAccounts()
        let secondAccounts = try await second.loadAllAccounts()
        XCTAssertEqual(firstAccounts.count, 1)
        XCTAssertTrue(secondAccounts.isEmpty)
    }

    func test_SyncInProgress_OnboardingHidden() {
        // Given
        let account = Account(id: "1", username: "test", accessToken: "token", refreshToken: "refresh", tokenExpiry: Date().addingTimeInterval(3600), scopes: [])
        try! minerManager.addAccount(account)
        
        // When
        navigation.isRunningOnboardingSetup = true
        navigation.updateOnboardingSetupStage(.campaigns)
        
        // Then
        XCTAssertFalse(navigation.showOnboarding)
        XCTAssertNil(navigation.onboardingPresentation)
    }

    func test_InitialAccountHydration_DoesNotResetDismissedOnboarding() {
        // Given
        settings.hasDismissedOnboarding = true
        let account1 = Account(id: "1", username: "one", accessToken: "token", refreshToken: "refresh", tokenExpiry: Date().addingTimeInterval(3600), scopes: [])
        let account2 = Account(id: "2", username: "two", accessToken: "token", refreshToken: "refresh", tokenExpiry: Date().addingTimeInterval(3600), scopes: [])

        // Simulate startup account restoration (before configureOnboardingPresentation is called)
        try! minerManager.addAccount(account1)
        navigation.handleAccountCountChange()
        try! minerManager.addAccount(account2)
        navigation.handleAccountCountChange()

        // When
        navigation.configureOnboardingPresentation()

        // Then
        XCTAssertTrue(settings.hasDismissedOnboarding)
        XCTAssertFalse(navigation.showOnboarding)
        XCTAssertNil(navigation.onboardingPresentation)
    }
}

/// Quitting used to hand cleanup to fire-and-forget tasks from a window observer, so it was
/// cut short by process exit and skipped entirely while the main window was closed.
@MainActor
final class AppShutdownCoordinatorTests: XCTestCase {
    private func waitUntil(
        _ description: String,
        timeout: TimeInterval = 2,
        _ condition: () -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { return XCTFail("Timed out waiting for \(description)") }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    func testRunsEveryStepInOrderThenRepliesOnce() async throws {
        let log = ShutdownLog()
        let coordinator = AppShutdownCoordinator(steps: [
            { log.steps.append("health") },
            { await Task.yield(); log.steps.append("miners") },
            { log.steps.append("ledger") }
        ])

        coordinator.begin { log.replies += 1 }
        XCTAssertEqual(log.replies, 0, "AppKit must be told to wait, not answered before cleanup")
        try await waitUntil("the reply") { log.replies == 1 }
        coordinator.begin { log.replies += 1 }
        for _ in 0..<20 { await Task.yield() }

        XCTAssertEqual(log.steps, ["health", "miners", "ledger"])
        XCTAssertEqual(log.replies, 1)
        XCTAssertTrue(coordinator.hasFinished)
    }

    func testAHungStepCannotBlockQuitting() async throws {
        let log = ShutdownLog()
        let (gate, release) = AsyncStream<Void>.makeStream()
        let coordinator = AppShutdownCoordinator(timeout: .milliseconds(50), steps: [
            { for await _ in gate { break }; log.steps.append("stopped") },
            { log.steps.append("flushed") }
        ])

        coordinator.begin { log.replies += 1 }
        try await waitUntil("the timeout reply") { log.replies == 1 }
        XCTAssertEqual(log.steps, [])
        XCTAssertTrue(coordinator.hasFinished)

        release.yield()
        release.finish()
        try await waitUntil("the late steps") { log.steps.count == 2 }
        XCTAssertEqual(log.steps, ["stopped", "flushed"])
        XCTAssertEqual(log.replies, 1, "Finishing after the timeout must not reply a second time")
    }
}

@MainActor
private final class ShutdownLog {
    var steps: [String] = []
    var replies = 0
}

@MainActor
final class NavigationModelBackgroundWorkTests: XCTestCase {
    func testSwiftBotStateSyncStartsOnceAndStopsWithBackgroundWork() throws {
        let model = NavigationModel(clientId: "test", minerManager: MinerManager(clientId: "test", tokenStore: TestTokenStore()))

        model.startSwiftBotStateSync()
        let first = try XCTUnwrap(model.swiftBotStateSyncTask)
        model.startSwiftBotStateSync()
        XCTAssertEqual(model.swiftBotStateSyncTask, first)

        model.stopBackgroundWork()
        XCTAssertNil(model.swiftBotStateSyncTask)
        XCTAssertTrue(first.isCancelled)
    }

    func testSwiftBotStateSyncDoesNotKeepTheModelAlive() async throws {
        weak var released: NavigationModel?
        do {
            let model = NavigationModel(clientId: "test", minerManager: MinerManager(clientId: "test", tokenStore: TestTokenStore()))
            model.startSwiftBotStateSync()
            released = model
        }
        let deadline = Date().addingTimeInterval(2)
        while released != nil, Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertNil(released, "The 30-second sync loop must not retain its model")
    }
}

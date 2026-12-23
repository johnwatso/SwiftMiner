import AppKit
import ServiceManagement
import SwiftUI
import SwiftMinerCore
import UserNotifications
import WebKit

@main
struct MinerApp: App {

    @NSApplicationDelegateAdaptor(LaunchContextDelegate.self) private var launchContext
    @StateObject private var updater = AppUpdater()
    @StateObject private var unattendedHealth: UnattendedHealthModel
    private var settings: Settings { .shared }
    @StateObject private var presentationController = AppPresentationController()
    @State private var minerManager: MinerManager
    @State private var appModel: AppModel
    @State private var navigation: NavigationModel
    @State private var notificationDelegate = AppNotificationDelegate()
    @State private var didApplyLaunchWindowPreference = false
    @State private var didRunLaunchSetup = false
    @State private var showLegacyBackupPrompt = false
    @State private var showUncleanExitPrompt = false
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    init() {
        if !SwiftMinerRuntime.isRunningTests {
            AppMetrics.shared.start()
        }
        let clientId = ClientConfiguration.clientId
        let healthStore = SwiftMinerRuntime.isRunningTests
            ? nil
            : UnattendedHealthStore(fileURL: UnattendedHealthStore.defaultFileURL())
        let ledgerStore = SwiftMinerRuntime.isRunningTests
            ? nil
            : EarningLedgerStore(fileURL: EarningLedgerStore.defaultFileURL())
        let manager = MinerManager(
            clientId: clientId,
            unattendedHealthStore: healthStore,
            earningLedgerStore: ledgerStore,
            autoClaimPointsEnabled: { await MainActor.run { Settings.shared.autoClaimPointsEnabled } }
        )
        self._minerManager = State(initialValue: manager)
        self._unattendedHealth = StateObject(wrappedValue: UnattendedHealthModel(store: healthStore))
        self._appModel = State(initialValue: AppModel(clientId: clientId, minerManager: manager))
        self._navigation = State(initialValue: NavigationModel(clientId: clientId, minerManager: manager))
    }

    var body: some Scene {
        // Main window. A single-instance `Window` rather than a `WindowGroup`: SwiftMiner
        // has exactly one dashboard, so `openWindow(id:)` brings that window forward
        // instead of spawning a second copy, and the File menu gets no "New Window".
        Window("SwiftMiner", id: AppWindowID.main) {
            ContentView()
                .environment(appModel)
                .environment(navigation)
                .environmentObject(updater)
                .environmentObject(unattendedHealth)
                .task {
                    // `.task` runs each time the main window opens, and the window is torn
                    // down when closed, so reopening a backgrounded app would otherwise redo the
                    // whole launch: reopen the database, re-prompt, and auto-start miners
                    // that are already mining. Everything below the guard is once per launch.
                    guard !didRunLaunchSetup else {
                        presentationController.configure(mode: settings.appPresenceMode)
                        return
                    }
                    didRunLaunchSetup = true

                    let flushLedger: AppShutdownCoordinator.Step = { [minerManager] in
                        do { try await minerManager.earningLedgerStore?.flush() }
                        catch { Logger.storage.error("Could not save watch time during shutdown: \(error.localizedDescription)") }
                    }
                    launchContext.shutdown = AppShutdownCoordinator(steps: [
                        { [unattendedHealth] in unattendedHealth.stopMonitoring() },
                        { [navigation] in navigation.stopBackgroundWork() },
                        // Protect buffered earnings even if a miner cannot stop in time.
                        flushLedger,
                        { [navigation] in await navigation.stopServices() },
                        { [appModel] in await appModel.shutDown() },
                        { [minerManager] in await minerManager.waitForPendingHealthStorageOperations() },
                        { [minerManager] in await minerManager.campaignStore.flush() },
                        flushLedger
                    ])

                    if !SwiftMinerRuntime.isRunningTests {
                        ApplicationsFolderInstaller.promptToMoveIfNecessary()
                        // Migrate any legacy hardware-UUID account file into the real Keychain
                        // before loading accounts. Recheck any remaining backup on each launch.
                        let verifiedBackup = await LegacyAccountMigrator.migrateIfNeeded()
                        // Move the SwiftBot pairing secret, local API key, and dashboard client
                        // secret out of the defaults plist into the Keychain.
                        // Runs before anything reads them, and is a no-op once done.
                        SecretStore.migrateIfNeeded(defaults: Settings.appStorageStore)
                        // Reclaims the cache and defaults the removed Steam artwork feature left.
                        LegacySteamArtworkCleanup.runIfNeeded()
                        if verifiedBackup && settings.shouldPromptForLegacyBackupDeletion {
                            settings.markLegacyBackupPromptShown()
                            showLegacyBackupPrompt = true
                        }
                    }

                    // Await navigation setup first — loads accounts from keychain
                    // and optionally auto-starts miners before AppModel reads miner state.
                    navigation.onWebDashboardAvailabilityChanged = { [unattendedHealth] isAvailable, detail in
                        Task { @MainActor in
                            if isAvailable {
                                await unattendedHealth.resolveSystemIncident(
                                    id: "system:web-dashboard",
                                    kind: .webDashboardUnavailable
                                )
                            } else {
                                await unattendedHealth.recordSystemIncident(
                                    id: "system:web-dashboard",
                                    displayName: "Web Dashboard",
                                    kind: .webDashboardUnavailable,
                                    severity: .warning,
                                    summary: "The dashboard could not start\(detail.map { ": \($0)" } ?? "")",
                                    recommendedAction: "Open SwiftMiner and review the Activity Log"
                                )
                            }
                        }
                    }
                    await navigation.setup()
                    await appModel.setup()
                    unattendedHealth.startMonitoring()

                    if launchContext.previousExitWasUnclean {
                        navigation.logEvent(
                            message: "SwiftMiner didn't shut down cleanly last time (crash, force-quit, or power loss).",
                            level: .warning,
                            rawMessage: "[lifecycle] unclean previous exit detected"
                        )
                        showUncleanExitPrompt = true
                    }

                    updater.onError = { error in
                        navigation.logEvent(
                            message: "Update check failed: \(error.localizedDescription). You can download manually from https://github.com/johnwatso/SwiftMiner/releases",
                            level: .warning,
                            rawMessage: "[update] Update check failed: \(error.localizedDescription)"
                        )
                        Task { @MainActor in
                            await unattendedHealth.recordSystemIncident(
                                id: "system:automatic-updates",
                                displayName: "Automatic Updates",
                                kind: .automaticUpdateFailed,
                                severity: .warning,
                                summary: "SwiftMiner could not check for updates",
                                recommendedAction: "Check your connection or download the latest release manually"
                            )
                        }
                    }
                    updater.isSafeToInstallNow = { navigation.isSafeToInstallUpdateNow }
                    updater.onAutoInstall = { version, plan in
                        Task { @MainActor in
                            await unattendedHealth.resolveSystemIncident(
                                id: "system:automatic-updates",
                                kind: .automaticUpdateFailed
                            )
                        }
                        navigation.recordPendingUpdate(to: version)
                        navigation.logEvent(
                            message: "SwiftMiner \(version) downloaded — \(plan); the app will relaunch itself and resume mining.",
                            level: .info,
                            rawMessage: "[update] SwiftMiner \(version) downloaded — \(plan)"
                        )
                    }
                    updater.onUpToDate = {
                        Task { @MainActor in
                            await unattendedHealth.resolveSystemIncident(
                                id: "system:automatic-updates",
                                kind: .automaticUpdateFailed
                            )
                        }
                        // The background loop checks every five minutes. Say so once per run of
                        // successful checks, not 288 times a day; a failed check re-arms it.
                        guard updater.claimUpToDateAnnouncement() else { return }
                        let version = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? ""
                        navigation.logEvent(
                            message: "Already up to date\(version.isEmpty ? "" : " — SwiftMiner \(version)")",
                            level: .info,
                            rawMessage: "[update] Already up to date \(version)"
                        )
                    }
                    navigation.configureOnboardingPresentation()
                    if !SwiftMinerRuntime.isRunningTests {
                        UNUserNotificationCenter.current().delegate = notificationDelegate
                        UpdateCompletionNotification.registerCategory()
                        await requestNotificationPermission()
                        if let completedUpdate = navigation.consumeCompletedUpdateNotification() {
                            await UpdateCompletionNotification.deliver(completedUpdate)
                        }
                    }
                    presentationController.configure(mode: settings.appPresenceMode)
                    applyLaunchWindowPreferenceIfNeeded()
                }
                .onChange(of: settings.appPresenceMode) { _, newValue in
                    presentationController.configure(mode: newValue)
                }
                .onReceive(
                    NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
                ) { _ in
                    appModel.refreshNotificationBadge()
                    reviewTwitchCompatibility()
                }
                // An update the user just ran is the likeliest moment a break clears. Review
                // then, so the badge and the notification incident do not wait for the timer.
                .onChange(of: TwitchQueryUpdateController.shared.finishedAt) { _, _ in
                    reviewTwitchCompatibility()
                }
                // Also on a timer: a fleet left mining unattended is precisely the case this
                // exists for, and it would never see an activation.
                .onReceive(
                    Timer.publish(every: 300, on: .main, in: .common).autoconnect()
                ) { _ in
                    reviewTwitchCompatibility()
                }
                .onReceive(
                    NotificationCenter.default.publisher(for: .openSwiftMinerReleaseNotes)
                ) { _ in
                    presentationController.prepareToOpenWindow()
                    openWindow(id: AppWindowID.releaseNotes)
                }
                .onOpenURL { url in
                    handleDeepLink(url)
                }
                .alert("Accounts moved to Keychain", isPresented: $showLegacyBackupPrompt) {
                    Button("Delete Backup", role: .destructive) {
                        do {
                            try settings.deleteLegacyBackup()
                        } catch {
                            navigation.logEvent(
                                message: "Couldn't delete the old account backup: \(error.localizedDescription)",
                                level: .warning,
                                rawMessage: "[migration] delete legacy backup failed: \(error.localizedDescription)"
                            )
                        }
                    }
                    Button("Keep", role: .cancel) {}
                } message: {
                    Text("Your accounts are now stored securely in the macOS Keychain. The old encrypted backup file is no longer needed — delete it now, or keep it and we'll ask again next week.")
                }
                .alert("SwiftMiner quit unexpectedly", isPresented: $showUncleanExitPrompt) {
                    Button("Report Issue…") {
                        GitHubIssueReporter.openNewIssue(
                            title: "[Crash] ",
                            note: "SwiftMiner appears to have quit unexpectedly during its previous run. If macOS showed a crash report, attaching it (or the matching .ips file from Console.app → Crash Reports) helps a lot."
                        )
                    }
                    Button("Dismiss", role: .cancel) {}
                } message: {
                    Text("The previous run ended without a clean shutdown — this can be a crash, a force-quit, or a power loss. If SwiftMiner crashed, you can report it with the app and macOS versions pre-filled.")
                }
        }
        .windowStyle(.titleBar)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About SwiftMiner") {
                    AboutWindowController.shared.show(updater: updater)
                }

                Divider()

                Button("Check for Updates...") {
                    updater.checkForUpdates()
                }
                .disabled(!updater.canCheckForUpdates)

                Button("What's New") {
                    openWindow(id: AppWindowID.releaseNotes)
                }
                .disabled(updater.releaseNotesURL == nil)

                Button("SwiftMiner Website") {
                    NSWorkspace.shared.open(URL(string: "https://swiftminer.app")!)
                }
            }
            CommandGroup(after: .appSettings) {
                Button("Refresh Progress") {
                    Task {
                        await navigation.refreshOverviewData()
                        await appModel.refreshProgress()
                    }
                }
                .keyboardShortcut("r", modifiers: [.command])
            }
            CommandMenu("Navigate") {
                ForEach(Array(NavigationModel.SidebarItem.allCases.enumerated()), id: \.element) { index, item in
                    Button(item.displayName) {
                        navigation.selectedItem = item
                        openWindow(id: AppWindowID.main)
                    }
                    .keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: .command)
                }
            }
            // Replace SwiftUI's automatic Help item, which has no local Help Book
            // to open, with SwiftMiner's hosted help and support actions.
            CommandGroup(replacing: .help) {
                Button("SwiftMiner Help") {
                    NSWorkspace.shared.open(URL(string: "https://swiftminer.app/help/")!)
                }
                Button("Export Diagnostic Logs…") {
                    // The export presents from the main window, so make sure it is open.
                    presentationController.prepareToOpenWindow()
                    openWindow(id: AppWindowID.main)
                    MainWindow.bringToFront()
                    LogExporter.beginExport(navigation: navigation)
                }
                Button("Raise Issue on GitHub…") {
                    GitHubIssueReporter.openNewIssue()
                }
            }
            // The default View menu contains toolbar/sidebar toggles — we keep sidebar
            // so users can toggle it.
            CommandGroup(replacing: .toolbar) {}
            // The File menu only contains "New Window" / "Close" — neither is
            // useful for a single-window app. Strip the SwiftUI-injected items;
            // the menu itself is removed alongside View in LaunchContextDelegate.
            CommandGroup(replacing: .newItem) {}
            CommandGroup(replacing: .saveItem) {}
            #if DEBUG
            CommandMenu("Developer") {
                // Spike for the September 2026 Twitch sign-in lockdown: tests whether a
                // WKWebView session yields integrity tokens Twitch accepts.
                Button("Twitch Web Session Probe…") {
                    TwitchWebSessionProbe.shared.show()
                }

                Divider()

                Button("Preview Update Notification") {
                    Task {
                        UpdateCompletionNotification.registerCategory()
                        await requestNotificationPermission()
                        await UpdateCompletionNotification.deliverPreview()
                    }
                }

                Button("Preview Twitch Recovery…") {
                    openWindow(id: AppWindowID.twitchRecoveryPreview)
                }

                // Shows the Overview status bar and Settings → Advanced as they look when
                // Twitch has stopped accepting a query. Display only — see `previewBreak`.
                Menu("Preview Twitch Update Needed") {
                    Button("One Query") {
                        TwitchQueryUpdateController.shared.previewBreak(of: [.viewerDropsDashboard])
                        appModel.refreshNotificationBadge()
                    }
                    Button("Several Queries") {
                        TwitchQueryUpdateController.shared.previewBreak(
                            of: [.viewerDropsDashboard, .inventory, .directoryPageGame]
                        )
                        appModel.refreshNotificationBadge()
                    }
                    Divider()
                    // Sent straight to Notification Center with the real wording, rather
                    // than by recording a fake incident: a preview must leave no trace in
                    // the health history an operator reads back later.
                    Button("Send Preview Notification") {
                        Task {
                            await requestNotificationPermission()
                            let queries = TwitchQueryUpdateController.shared.previewBrokenQueries
                                ?? [.viewerDropsDashboard]
                            let now = Date()
                            let incident = HealthIncident(
                                id: "debug-preview:\(UUID().uuidString)",
                                minerID: TwitchQueryUpdateController.incidentID,
                                kind: .twitchQueriesNeedUpdate,
                                severity: .warning,
                                openedAt: now,
                                lastObservedAt: now,
                                summary: TwitchQueryUpdateController.incidentSummary(for: queries),
                                recommendedAction: TwitchQueryUpdateController.incidentAction
                            )
                            try? await UNUserNotificationCenter.current().add(
                                UnattendedIncidentNotificationService.makeRequest(
                                    incident: incident,
                                    displayName: "SwiftMiner"
                                )
                            )
                        }
                    }
                    Divider()
                    Button("End Preview") {
                        TwitchQueryUpdateController.shared.previewBreak(of: nil)
                        appModel.refreshNotificationBadge()
                    }
                    .disabled(TwitchQueryUpdateController.shared.previewBrokenQueries == nil)
                }

                Divider()

                if minerManager.miners.isEmpty {
                    Button("No miners added") {
                        // no-op
                    }
                    .disabled(true)
                } else {
                    ForEach(minerManager.miners) { miner in
                        Menu(miner.displayName) {
                            Button("Cycle State") {
                                minerManager.cycleDebugState(for: miner.id)
                            }
                            Divider()
                            ForEach(MinerManager.DebugState.allCases, id: \.self) { state in
                                Button("Set to: \(state.rawValue)") {
                                    minerManager.setDebugState(for: miner.id, state: state)
                                }
                            }
                            Divider()
                            Button("Revert to Live Data") {
                                Task {
                                    await minerManager.revertToLiveData(for: miner.id)
                                }
                            }
                        }
                    }
                    Divider()
                    Button("Revert All to Live Data") {
                        Task {
                            await minerManager.revertAllToLiveData()
                        }
                    }
                }
            }
            #endif
        }

        #if DEBUG
        Window("Twitch Recovery Preview", id: AppWindowID.twitchRecoveryPreview) {
            TwitchRecoveryPreview()
        }
        .windowResizability(.contentSize)
        #endif

        Window("What's New", id: AppWindowID.releaseNotes) {
            ReleaseNotesWindow(releaseNotesURL: updater.releaseNotesURL)
        }
        .defaultSize(width: 760, height: 680)

        MenuBarExtra(isInserted: menuBarExtraIsInserted) {
            MenuBarContent(presentationController: presentationController)
                .environment(appModel)
                .environment(navigation)
        } label: {
            MenuBarLabel()
                .environment(appModel)
        }
        .menuBarExtraStyle(.menu)

        // Settings window
        SwiftUI.Settings {
            SettingsView()
                .environment(appModel)
                .environment(navigation)
                .environmentObject(updater)
        }
    }

    private func requestNotificationPermission() async {
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
    }

    /// SwiftMiner never refreshes a Twitch query hash on its own: that is an explicit
    /// "Update via Safari…" in Settings → Advanced. This does the two things that are
    /// honestly unprompted work — it finishes validating a replacement the user's own
    /// update already brought home, and it says in the Activity Log when Twitch has stopped
    /// accepting one of SwiftMiner's queries, so an unattended fleet is not silent about it.
    private func reviewTwitchCompatibility() {
        let updates = TwitchQueryUpdateController.shared
        updates.reportBrokenQueries(navigation: navigation)

        // A break that outlasts its grace period reaches outside the app: a Dock badge,
        // and — through the unattended-health pipeline, which sends one notification per
        // incident however often it is re-observed — a notification naming the fix.
        if let alerting = updates.takeAlertChange() {
            Task { @MainActor in
                if alerting.isEmpty {
                    await unattendedHealth.resolveSystemIncident(
                        id: TwitchQueryUpdateController.incidentID,
                        kind: .twitchQueriesNeedUpdate
                    )
                } else {
                    navigation.alertOperator(
                        key: "compatibility:" + alerting.map(\.rawValue).sorted().joined(separator: ","),
                        reason: TwitchQueryUpdateController.incidentSummary(for: alerting)
                            + ". " + TwitchQueryUpdateController.incidentAction + "."
                    )
                    await unattendedHealth.recordSystemIncident(
                        id: TwitchQueryUpdateController.incidentID,
                        displayName: "SwiftMiner",
                        kind: .twitchQueriesNeedUpdate,
                        severity: .warning,
                        summary: TwitchQueryUpdateController.incidentSummary(for: alerting),
                        recommendedAction: TwitchQueryUpdateController.incidentAction
                    )
                }
            }
        }
        appModel.refreshNotificationBadge()

        // A queued candidate is only tried when something needs that query. Force the
        // routine refresh that uses it so validation actually happens, rather than leaving
        // a replacement the user asked for sitting untried for hours.
        guard TwitchCompatibilityRecovery.shouldForceRefreshToSettle() else { return }
        Task {
            await navigation.minerManager.forceRefreshAllMiners()
            _ = navigation.refreshDropsInBackground(force: true)
        }
    }

    private func handleDeepLink(_ url: URL) {
        guard url.scheme == "swiftminer" else { return }
        switch url.host {
        case "pair":
            navigation.requestSwiftBotPairing()
            presentationController.prepareToOpenWindow()
            openSettings()
        default:
            break
        }
    }

    @MainActor
    private func applyLaunchWindowPreferenceIfNeeded() {
        guard !didApplyLaunchWindowPreference else { return }
        didApplyLaunchWindowPreference = true

        guard settings.startMinimized else { return }

        // Only auto-minimise when the app was launched at login. Manual launches
        // (Dock, Finder, Spotlight) should always show the window. We require
        // BOTH signals: NSApplication.launchIsDefaultUserInfoKey AND an active
        // SMAppService registration. The userInfo key alone has been observed
        // to mis-report on manual launches, so the registration check acts as
        // a structural backstop — `Start minimised` is meaningless if the app
        // isn't actually registered as a login item.
        guard launchContext.wasLaunchedAtLogin else { return }
        guard SMAppService.mainApp.status == .enabled else { return }

        DispatchQueue.main.async {
            NSApp.windows
                .filter { $0.canBecomeMain && $0.isVisible }
                .forEach { $0.miniaturize(nil) }
        }
    }

    private var menuBarExtraIsInserted: Binding<Bool> {
        Binding {
            settings.appPresenceMode.showsMenuBarExtra
        } set: { _ in
        }
    }
}

private enum AppWindowID {
    static let main = "main"
    static let releaseNotes = "releaseNotes"
    #if DEBUG
    static let twitchRecoveryPreview = "twitchRecoveryPreview"
    #endif
}

/// Runs quit-time cleanup once, in order, and answers AppKit when it finishes or when `timeout`
/// passes, whichever comes first. The bound keeps a hung stop from blocking a quit or a
/// Sparkle relaunch; steps still running at the timeout carry on until the process exits.
@MainActor
final class AppShutdownCoordinator {
    typealias Step = @MainActor () async -> Void

    private let steps: [Step]
    private let timeout: Duration
    private var reply: (@MainActor () -> Void)?
    private var timeoutTask: Task<Void, Never>?
    private(set) var hasBegun = false
    private(set) var hasFinished = false

    init(timeout: Duration = .seconds(5), steps: [Step]) {
        self.timeout = timeout
        self.steps = steps
    }

    func begin(reply: @escaping @MainActor () -> Void) {
        guard !hasBegun else { return }
        hasBegun = true
        self.reply = reply
        let steps = steps
        Task {
            for step in steps { await step() }
            self.finish()
        }
        let timeout = timeout
        timeoutTask = Task {
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            self.finish()
        }
    }

    private func finish() {
        guard !hasFinished else { return }
        hasFinished = true
        timeoutTask?.cancel()
        timeoutTask = nil
        let reply = reply
        self.reply = nil
        reply?()
    }
}

/// Captures whether the app was launched automatically at login (vs. opened by the user).
/// The `didFinishLaunching` notification's `launchIsDefaultUserInfoKey` is `false` when the
/// system launched the app on the user's behalf — login items, reopen-on-restart, etc.
final class LaunchContextDelegate: NSObject, NSApplicationDelegate, ObservableObject {
    @Published private(set) var wasLaunchedAtLogin: Bool = false
    @Published private(set) var previousExitWasUnclean: Bool = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let isDefault = notification.userInfo?[NSApplication.launchIsDefaultUserInfoKey] as? Bool {
            wasLaunchedAtLogin = !isDefault
        }

        #if DEBUG
        MainActor.assumeIsolated { MarketingScreenshotFixture.applyAppearance() }
        #endif

        previousExitWasUnclean = MainActor.assumeIsolated { CrashSentinel.armAndCheckPreviousExit() }

        MainActor.assumeIsolated { Self.configureWindowChrome() }
    }

    /// Installed by the app once launch setup runs. Owned here rather than by a view, because
    /// in menu-bar mode the main window — and every observer attached to it — may be gone.
    @MainActor var shutdown: AppShutdownCoordinator?

    @MainActor
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let shutdown, !shutdown.hasFinished else { return .terminateNow }
        shutdown.begin { sender.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated { CrashSentinel.markCleanExit() }
    }

    /// Window and menu chrome that has to be applied to every window AppKit gives
    /// us, whoever created it.
    ///
    /// This ran from `applicationWillTerminate` — at quit, after the last window
    /// had already come and gone — so none of it took effect during a session.
    /// Full screen stayed available on the Settings, What's New and About windows,
    /// and the View menu it adds stayed in the menu bar.
    @MainActor
    private static func configureWindowChrome() {
        // SwiftMiner is single-window by design — disable macOS automatic
        // window tabbing so the Window menu doesn't expose "Show Tab Bar",
        // "Merge All Windows", etc.
        NSWindow.allowsAutomaticWindowTabbing = false

        // SwiftUI's empty `.toolbar` / `.sidebar` command groups still leave
        // an empty "View" menu in the menu bar; the same applies to the File
        // menu after stripping `.newItem` / `.saveItem`. Remove both directly
        // from the main menu, and re-strip whenever the menu is rebuilt.
        Self.removeRedundantTopLevelMenus()
        // Observed on any menu rather than on today's `NSApp.mainMenu`: at launch
        // SwiftUI may not have installed the main menu yet, and it replaces the
        // object wholesale when it rebuilds. Restripping the main menu is cheap
        // and idempotent, so every other menu in the app costs one pass over its
        // half-dozen top-level items.
        NotificationCenter.default.addObserver(
            forName: NSMenu.didAddItemNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated { Self.removeRedundantTopLevelMenus() }
        }

        // Disable fullscreen on every window. macOS auto-adds an
        // "Enter Full Screen" item to the View menu whenever any key window
        // declares `.fullScreenPrimary` — stripping that flag also removes
        // the menu item, which lets our empty View command groups collapse
        // the menu out of the menu bar entirely.
        NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: nil,
            queue: .main
        ) { note in
            guard let window = note.object as? NSWindow else { return }
            MainActor.assumeIsolated { Self.disableFullScreen(for: window) }
        }

        // Windows that already exist by the time the app finishes launching —
        // the main window among them — never post the notification above.
        for window in NSApp.windows {
            Self.disableFullScreen(for: window)
        }
    }

    @MainActor
    private static func disableFullScreen(for window: NSWindow) {
        var behavior = window.collectionBehavior
        behavior.remove(.fullScreenPrimary)
        behavior.remove(.fullScreenAuxiliary)
        behavior.insert(.fullScreenNone)
        window.collectionBehavior = behavior
        // The green button stays a zoom button; only its full-screen meaning goes.
        window.standardWindowButton(.zoomButton)?.isEnabled = true
    }

    @MainActor
    private static func removeRedundantTopLevelMenus() {
        guard let mainMenu = NSApp.mainMenu else { return }
        // SwiftUI's empty `.toolbar` / `.sidebar` / `.newItem` / `.saveItem`
        // command groups leave the View and File menus structurally empty.
        // Identify them by emptiness rather than localised title so this works
        // on any system locale. Skip the application menu (index 0).
        let removable = mainMenu.items.enumerated().compactMap { index, item -> NSMenuItem? in
            guard index > 0, let submenu = item.submenu else { return nil }
            let hasRealItem = submenu.items.contains { !$0.isSeparatorItem }
            return hasRealItem ? nil : item
        }
        for item in removable {
            mainMenu.removeItem(item)
        }
    }
}

private struct ReleaseNotesWindow: View {
    let releaseNotesURL: URL?
    let urlSession: URLSession = .shared
    @State private var content: ReleaseNotesContent = .loading

    var body: some View {
        contentView
            .navigationTitle("What's New")
            .task(id: releaseNotesURL) {
                await loadReleaseNotes()
            }
    }

    @ViewBuilder
    private var contentView: some View {
        switch content {
        case .loading:
            ProgressView("Loading release notes...")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .loaded(let html, let baseURL):
            ReleaseNotesWebView(html: html, baseURL: baseURL)
        case .failed(let message):
            ContentUnavailableView(
                "Release Notes Unavailable",
                systemImage: "doc.text.magnifyingglass",
                description: Text(message)
            )
        }
    }

    private func loadReleaseNotes() async {
        guard let releaseNotesURL else {
            content = .failed("Configure the Sparkle feed URL to show What's New.")
            return
        }

        content = .loading

        do {
            let (data, response) = try await urlSession.data(from: releaseNotesURL)
            if let httpResponse = response as? HTTPURLResponse,
               !(200..<300).contains(httpResponse.statusCode) {
                content = .failed("SwiftMiner could not load \(releaseNotesURL.absoluteString) because the server returned \(httpResponse.statusCode).")
                return
            }

            guard let html = String(data: data, encoding: .utf8) else {
                content = .failed("SwiftMiner loaded the release notes, but the page was not valid UTF-8 HTML.")
                return
            }

            content = .loaded(html: html, baseURL: releaseNotesURL)
        } catch {
            content = .failed("SwiftMiner could not load \(releaseNotesURL.absoluteString). \(error.localizedDescription)")
        }
    }
}

private enum ReleaseNotesContent: Equatable {
    case loading
    case loaded(html: String, baseURL: URL)
    case failed(String)
}

private struct ReleaseNotesWebView: NSViewRepresentable {
    let html: String
    let baseURL: URL

    final class Coordinator: NSObject, WKNavigationDelegate {
        var initialNavigation = true

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard initialNavigation, action.navigationType == .other,
                  action.targetFrame?.isMainFrame == true else { return .cancel }
            initialNavigation = false
            return .allow
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = context.coordinator
        let policy = #"<meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'">"#
        webView.loadHTMLString(policy + html, baseURL: nil)
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {}
}

@MainActor
fileprivate final class AppPresentationController: ObservableObject {
    private var mode: AppPresenceMode = .dockOnly
    private var observers: [NSObjectProtocol] = []

    isolated deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }

    init() {
        let center = NotificationCenter.default
        let notifications: [NSNotification.Name] = [
            NSWindow.didBecomeMainNotification,
            NSWindow.didBecomeKeyNotification,
            NSWindow.didMiniaturizeNotification,
            NSWindow.didDeminiaturizeNotification,
            NSWindow.willCloseNotification,
            NSWindow.didResizeNotification
        ]

        observers = notifications.map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    self?.applyCurrentMode()
                }
            }
        }

        // Decoded artwork and avatars only serve the window. Once the last one closes, a
        // background session would otherwise hold them until the OS applies memory pressure.
        observers.append(center.addObserver(
            forName: NSWindow.willCloseNotification,
            object: nil,
            queue: .main
        ) { notification in
            let closing = notification.object as? NSWindow
            Task { @MainActor in
                guard closing?.canBecomeMain == true else { return }
                let anotherWindowOpen = NSApp.windows.contains { window in
                    window !== closing && window.canBecomeMain && window.isVisible && !window.isMiniaturized
                }
                guard !anotherWindowOpen else { return }
                await CampaignArtworkCache.shared.purgeMemory()
                await AvatarImageCache.shared.purgeMemory()
            }
        })
    }

    func configure(mode: AppPresenceMode) {
        self.mode = mode
        applyCurrentMode()
    }

    func prepareToOpenWindow() {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func applyCurrentMode() {
        switch mode {
        case .dockOnly, .dockAndMenuBar:
            NSApp.setActivationPolicy(.regular)
        case .menuBarWhenClosed:
            NSApp.setActivationPolicy(hasOpenUserWindow ? .regular : .accessory)
        }
    }

    private var hasOpenUserWindow: Bool {
        NSApp.windows.contains { window in
            window.canBecomeMain && window.isVisible && !window.isMiniaturized
        }
    }
}

private final class AppNotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound, .badge]
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        guard response.notification.request.content.categoryIdentifier
                == UpdateCompletionNotification.categoryIdentifier
        else { return }

        await MainActor.run {
            NotificationCenter.default.post(name: .openSwiftMinerReleaseNotes, object: nil)
        }
    }
}

enum UpdateCompletionNotification {
    static let categoryIdentifier = "app_update_completed"
    static let viewReleaseNotesActionIdentifier = "view_release_notes"

    static func registerCategory(center: UNUserNotificationCenter = .current()) {
        let viewReleaseNotes = UNNotificationAction(
            identifier: viewReleaseNotesActionIdentifier,
            title: "What’s New",
            options: [.foreground]
        )
        let category = UNNotificationCategory(
            identifier: categoryIdentifier,
            actions: [viewReleaseNotes],
            intentIdentifiers: [],
            options: []
        )
        center.setNotificationCategories([category])
    }

    static func makeRequest(
        for update: NavigationModel.CompletedUpdate
    ) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = "SwiftMiner Updated"
        content.body = "Updated to \(update.currentVersion). Mining resumed automatically."
        content.categoryIdentifier = categoryIdentifier
        content.sound = .default
        content.userInfo = [
            "previousVersion": update.previousVersion,
            "currentVersion": update.currentVersion,
            "currentBuild": update.currentBuild
        ]

        return UNNotificationRequest(
            identifier: "swiftminer-update-\(update.currentVersion)-\(update.currentBuild)",
            content: content,
            trigger: nil
        )
    }

    static func deliver(
        _ update: NavigationModel.CompletedUpdate,
        center: UNUserNotificationCenter = .current()
    ) async {
        do {
            try await center.add(makeRequest(for: update))
        } catch {
            Logger.notifications.error("Failed to send the update completion notification: \(error.localizedDescription)")
        }
    }

    static func deliverPreview(
        bundle: Bundle = .main,
        center: UNUserNotificationCenter = .current()
    ) async {
        let currentVersion = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            ?? "1.31.1"
        let currentBuild = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String
            ?? "debug"
        let preview = NavigationModel.CompletedUpdate(
            previousVersion: "Previous version",
            currentVersion: currentVersion,
            currentBuild: currentBuild
        )
        await deliver(preview, center: center)
    }
}

private extension Notification.Name {
    static let openSwiftMinerReleaseNotes = Notification.Name("OpenSwiftMinerReleaseNotes")
}

// MARK: - Menu bar label

struct MenuBarLabel: View {
    @Environment(AppModel.self) private var appModel

    var body: some View {
        let isMining = appModel.activeMiners > 0
        Image(isMining ? .menuBarActive : .menuBarIdle)
            .accessibilityLabel(isMining ? "SwiftMiner, mining" : "SwiftMiner, idle")
    }
}

// MARK: - Menu bar content

struct MenuBarContent: View {
    @Environment(AppModel.self) private var appModel
    @Environment(NavigationModel.self) private var navigation
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    fileprivate let presentationController: AppPresentationController

    var body: some View {
        Group {
            Text("\(Image(systemName: statusIcon)) \(statusText)")
                .foregroundStyle(statusColor)

            Divider()

            HStack {
                VStack(alignment: .leading) {
                    Text("Miners Running")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("\(appModel.activeMiners) / \(appModel.totalMiners)")
                        .font(.headline)
                }

                Divider()
                    .frame(height: 30)

                VStack(alignment: .leading) {
                    Text("Drops Today")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("\(appModel.dropsClaimedToday)")
                        .font(.headline)
                }
            }
            .padding(.vertical, 4)

            Divider()

            Button("Open Dashboard") {
                openDashboard()
            }

            Button("Settings...") {
                presentationController.prepareToOpenWindow()
                openSettings()
            }

            Divider()

            Button("Quit") {
                Task {
                    await appModel.stop()
                    NSApp.terminate(nil)
                }
            }
        }
        .frame(minWidth: 200)
    }

    private var statusText: String {
        if appModel.activeMiners == 0 {
            return "No miners running"
        } else if appModel.activeMiners == appModel.totalMiners {
            return "All miners running"
        } else {
            return "\(appModel.activeMiners) miners running"
        }
    }

    /// The bolt carries mining state, so the badge says which state without changing the
    /// thing being read. Statuses that are not about mining — signing in, claiming, fetching
    /// — keep their own symbols rather than being forced into the bolt family.
    ///
    /// Every badged bolt goes through `SystemSymbolCompatibility`: on macOS 14 these
    /// resolve to the plain symbols this used before.
    private var statusIcon: String {
        if appModel.totalMiners > 0, appModel.activeMiners == appModel.totalMiners {
            return SystemSymbolCompatibility.resolvedName(
                for: appModel.hasMinerAttentionItems
                    ? "bolt.trianglebadge.exclamationmark.fill"
                    : "bolt.badge.checkmark.fill"
            )
        }

        // Some running, some not. That is only a fault when a miner actually needs the
        // user; otherwise the idle ones are up to date or between streams, so the plain
        // bolt reports mining without raising a warning over a healthy fleet.
        if appModel.activeMiners > 0, appModel.activeMiners < appModel.totalMiners {
            guard appModel.hasMinerAttentionItems else { return "bolt.fill" }
            return SystemSymbolCompatibility.resolvedName(for: "bolt.trianglebadge.exclamationmark.fill")
        }

        switch appModel.overallStatus {
        case .watching:          return "bolt.fill"
        case .authenticating:    return "key.fill"
        case .fetchingCampaigns: return "arrow.clockwise"
        case .claiming:          return "gift.fill"
        case .error:             return SystemSymbolCompatibility.resolvedName(for: "bolt.trianglebadge.exclamationmark.fill")
        // Waiting is mining that cannot start yet, not a fault: a clock badge rather than
        // a warning, so a quiet evening does not look like something went wrong.
        case .waitingForStream, .paused:
            return SystemSymbolCompatibility.resolvedName(for: "bolt.badge.clock.fill")
        // Stopped is something the user chose, so it reads as "no current", not as a fault.
        // Red carries that it is not mining without borrowing the warning triangle.
        case .stopped, .idle:    return "bolt.horizontal.circle"
        case .idleNoEligibleCampaigns: return "pause.circle"
        case .blockedAccountNotLinked: return SystemSymbolCompatibility.resolvedName(for: "personalhotspot.slash")
        }
    }

    private var statusColor: Color {
        if appModel.totalMiners > 0, appModel.activeMiners == appModel.totalMiners {
            return appModel.hasMinerAttentionItems ? .orange : .green
        }

        if appModel.activeMiners > 0, appModel.activeMiners < appModel.totalMiners {
            return appModel.hasMinerAttentionItems ? .orange : .green
        }

        switch appModel.overallStatus {
        case .stopped, .idle: return .red
        default: return .secondary
        }
    }

    private func openDashboard() {
        presentationController.prepareToOpenWindow()
        // Reopens the dashboard if it was closed; `bringToFront` covers the minimised
        // and behind-another-window cases `openWindow` leaves alone.
        openWindow(id: AppWindowID.main)
        MainWindow.bringToFront()
    }
}

enum ClientConfiguration {
    // Resolve from environment first, but treat empty/malformed values as missing.
    static var clientId: String {
        let raw = ProcessInfo.processInfo.environment["TWITCH_CLIENT_ID"] ?? ""
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return fallbackClientId }

        // Xcode scheme envs can sometimes be pasted as JSON blobs.
        if let parsed = parseWrappedValue(trimmed), !parsed.isEmpty {
            return parsed
        }

        return trimmed
    }

    private static let fallbackClientId = "kd1unb4b3q4t58fwlpcbzcbnm76a8fp"

    private static func parseWrappedValue(_ input: String) -> String? {
        guard input.hasPrefix("{") || input.hasPrefix("[") else { return nil }
        guard let valueRange = input.range(of: "\"value\""),
              let colonRange = input[valueRange.upperBound...].range(of: ":"),
              let quoteStart = input[colonRange.upperBound...].range(of: "\"") else {
            return nil
        }
        let afterQuote = input[quoteStart.upperBound...]
        guard let quoteEnd = afterQuote.range(of: "\"") else { return nil }
        return String(afterQuote[..<quoteEnd.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

import Foundation
import SwiftUI
import SwiftMinerCore
import UserNotifications
#if canImport(AppKit)
import AppKit
#endif

/// Central view-model that bridges mining state to SwiftUI's `@MainActor`.
///
/// When a `MinerManager` is provided (multi-miner mode), all mining operations
/// are delegated to it. `AppModel` only owns the engine used for the initial
/// device-code auth flow in that case.
@MainActor
@Observable
public final class AppModel {

    // MARK: - Published state

    public var campaigns: [Campaign] = []
    public var overallProgress: OverallProgress?
    public var sessionStatus: SessionStatus = .idle
    public var lastError: TwitchMinerError?
    public var logMessages: [LogEntry] = []
    public var authInfo: DeviceAuthInfo?
    public var isAuthenticated = false

    // MARK: - Multi-miner compatibility properties

    public var activeMiners: Int {
        if let manager = minerManager {
            return manager.miners.filter { $0.isRunning }.count
        }
        return isAuthenticated && sessionStatus != .stopped && sessionStatus != .idle ? 1 : 0
    }

    public var totalMiners: Int {
        if let manager = minerManager {
            return manager.miners.count
        }
        return isAuthenticated ? 1 : 0
    }

    public var dropsClaimedToday: Int {
        if let manager = minerManager {
            return manager.miners.reduce(0) { $0 + $1.dropsClaimed }
        }
        return overallProgress?.claimedDrops ?? 0
    }

    public var overallStatus: SessionStatus {
        sessionStatus
    }

    public var hasMinerAttentionItems: Bool {
        if let manager = minerManager {
            return manager.miners.contains { miner in
                miner.needsAuth
                    || miner.status == .error
                    || miner.status == .blockedAccountNotLinked
            }
        }

        return lastError != nil || sessionStatus == .error || sessionStatus == .blockedAccountNotLinked
    }

    private let maxLogEntries = 500

    // MARK: - Engine (used only for device-code auth flow)

    private let engine: MinerEngine
    private let clientId: String
    private weak var minerManager: MinerManager?
    private let operatorSessionRenewalCoordinator: OperatorSessionRenewalCoordinator?
    private var badgeRefreshTask: Task<Void, Never>?
    private var lastAppliedBadgeCount: Int?
    #if DEBUG
    private let safariQueryHashBridge: SafariQueryHashDebugBridge
    #endif

    // MARK: - Init

    public init(clientId: String, minerManager: MinerManager? = nil) {
        self.clientId = clientId
        self.engine = MinerEngine(
            clientId: clientId,
            autoClaimPointsEnabled: { await MainActor.run { Settings.shared.autoClaimPointsEnabled } }
        )
        self.minerManager = minerManager
        self.operatorSessionRenewalCoordinator = minerManager.map {
            OperatorSessionRenewalCoordinator(minerManager: $0)
        }
        #if DEBUG
        self.safariQueryHashBridge = SafariQueryHashDebugBridge()
        #endif
    }

    // MARK: - Lifecycle

    public func setup() async {
        if let manager = minerManager {
            manager.updateClientId(Settings.shared.resolvedClientId)
            // Multi-miner mode: don't start our own engine.
            // Drive isAuthenticated from MinerManager's miner list.
            reconcileManagerState(manager)
            refreshNotificationBadge()

            // Sync priority games so state evaluation uses the current preferences.
            // Resolve per-miner so personal (e.g. DM-set) priorities are preserved
            // rather than flattened to the global list.
            manager.updatePriorityGames(resolving: { Settings.shared.priorityGames(forAccountId: $0.accountId) })

            // Sync notification preference
            await manager.updateNotificationPreference(enabled: Settings.shared.showClaimNotifications && Settings.shared.allowsOperatorNotifications())
            await manager.updateAntiStallRecovery(enabled: Settings.shared.antiStallRecoveryEnabled)
            await manager.updateFailoverStreamers(Settings.shared.gameFailoverStreamers)

            // Authentication changes only when accounts are added or removed.
            let existingOnCollectionChanged = manager.onMinerCollectionChanged
            manager.onMinerCollectionChanged = { [weak self] in
                existingOnCollectionChanged?()
                Task { @MainActor [weak self] in
                    guard let self,
                          let manager = self.minerManager else { return }
                    self.reconcileManagerCollection(manager)
                    self.operatorSessionRenewalCoordinator?.accountCollectionDidChange()
                }
            }

            // Status/progress callbacks can arrive in bursts. Coalesce badge work
            // so one log burst does not repeatedly scan campaigns and touch Dock state.
            let existingOnMinersChanged = manager.onMinersChanged
            manager.onMinersChanged = { [weak self] in
                existingOnMinersChanged?()
                Task { @MainActor [weak self] in
                    self?.scheduleBadgeRefresh()
                }
            }
            operatorSessionRenewalCoordinator?.start()
            return
        }

        // Legacy single-engine mode (no MinerManager).
        await engine.updateMiningPreferences(
            priorityGames: Settings.shared.priorityGames,
            excludedGames: Settings.shared.excludedGames,
            showClaimNotifications: Settings.shared.showClaimNotifications && Settings.shared.allowsOperatorNotifications(),
            avoidDuplicateStreams: Settings.shared.avoidDuplicateStreams,
            prioritiseFollowedStreamers: Settings.shared.prioritiseFollowedStreamers,
            failoverStreamers: Settings.shared.gameFailoverStreamers
        )

        await engine.setStatusChangeHandler { [weak self] status in
            Task { @MainActor [weak self] in
                self?.sessionStatus = status
            }
        }

        await engine.setCampaignUpdateHandler { [weak self] campaigns in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.campaigns = await self.engine.allCampaigns
            }
        }

        await engine.setProgressUpdateHandler { [weak self] progress in
            Task { @MainActor [weak self] in
                self?.overallProgress = progress
            }
        }

        await engine.setDropClaimedHandler { [weak self] drop in
            Task { @MainActor [weak self] in
                self?.appendLog("Claimed drop: \(drop.name)", level: .info)
            }
        }

        await engine.setErrorHandler { [weak self] error in
            Task { @MainActor [weak self] in
                self?.lastError = error
                self?.appendLog(error.localizedDescription, level: .error)
            }
        }

        await engine.setLogMessageHandler { [weak self] message in
            Task { @MainActor [weak self] in
                self?.appendLog(message, level: .debug)
            }
        }

        do {
            try await engine.start()
            isAuthenticated = true
        } catch {
            isAuthenticated = false
        }
    }

    isolated deinit {
        badgeRefreshTask?.cancel()
        operatorSessionRenewalCoordinator?.stop()
    }

    func shutDown() async {
        badgeRefreshTask?.cancel()
        operatorSessionRenewalCoordinator?.stop()
        await stop()
    }

    public func stop() async {
        if let manager = minerManager {
            await manager.stopAll()
            return
        }
        await engine.stop()
    }

    public func startAll() async {
        if let manager = minerManager {
            let settings = Settings.shared
            await manager.startAll(
                priorityGames: settings.priorityGames,
                excludedGames: settings.excludedGames,
                strategy: settings.miningStrategy,
                enableBadgesEmotes: settings.enableBadgesEmotes,
                showClaimNotifications: settings.showClaimNotifications,
                avoidDuplicateStreams: settings.avoidDuplicateStreams,
                antiStallRecoveryEnabled: settings.antiStallRecoveryEnabled,
                prioritiseFollowedStreamers: settings.prioritiseFollowedStreamers,
                failoverStreamers: settings.gameFailoverStreamers,
                priorityGamesForMiner: { miner in
                    settings.priorityGames(forAccountId: miner.accountId)
                },
                excludedGamesForMiner: { miner in
                    settings.excludedGames(forAccountId: miner.accountId)
                }
            )
            return
        }
        try? await engine.start()
        isAuthenticated = await engine.isActive
    }

    public func stopAll() async {
        if let manager = minerManager {
            await manager.stopAll()
            return
        }
        await engine.stop()
        isAuthenticated = false
    }

    public func logout() async {
        if let manager = minerManager {
            for miner in manager.miners {
                await manager.removeAccount(minerId: miner.id)
            }
            guard manager.miners.isEmpty else {
                lastError = .unknown("Some accounts could not be removed. Please retry in Accounts.")
                isAuthenticated = true
                return
            }
            isAuthenticated = false
            authInfo = nil
            return
        }
        await engine.stop()
        let authService = TwitchAuthService(clientId: clientId, tokenStore: TokenStoreFactory.makeDefault())
        try? await authService.logout()
        isAuthenticated = false
        authInfo = nil
    }

    // MARK: - Authentication (always uses own engine for device-code flow)

    public func startAuthentication() async throws {
        authInfo = try await engine.authenticate()
    }

    public func waitForAuthentication() async {
        // In multi-miner mode, AuthRequiredSheet handles adding the account to MinerManager.
        // We just wait until at least one miner appears.
        if let manager = minerManager {
            for _ in 0..<60 {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                if !manager.miners.isEmpty {
                    isAuthenticated = true
                    authInfo = nil
                    return
                }
            }
            return
        }

        // Legacy single-engine mode.
        for _ in 0..<60 {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            if await engine.isActive {
                isAuthenticated = true
                authInfo = nil
                return
            }
            do {
                try await engine.start()
                isAuthenticated = true
                authInfo = nil
                return
            } catch {
                // Still waiting
            }
        }
    }

    // MARK: - Actions

    public func claimAllDrops() async {
        if let manager = minerManager {
            await manager.claimAllDropsAllMiners()
            return
        }
        do {
            try await engine.claimAllDrops()
        } catch {
            lastError = error as? TwitchMinerError ?? .unknown(error.localizedDescription)
        }
    }

    public func refreshProgress() async {
        if let manager = minerManager {
            let agg = await manager.getAggregateProgress()
            overallProgress = OverallProgress(
                totalCampaigns: agg.totalCampaigns,
                activeCampaigns: agg.activeMiners,
                totalDrops: agg.totalDrops,
                claimedDrops: agg.claimedDrops,
                pendingDrops: agg.pendingDrops,
                totalWatchTimeMinutes: 0,
                campaigns: []
            )
            return
        }
        do {
            overallProgress = try await engine.getCurrentProgress()
        } catch {
            lastError = error as? TwitchMinerError ?? .unknown(error.localizedDescription)
        }
    }

    // MARK: - Logging

    private func appendLog(_ message: String, level: LogEntry.Level) {
        let entry = LogEntry(message: message, level: level)
        logMessages.append(entry)
        if logMessages.count > maxLogEntries {
            logMessages.removeFirst(logMessages.count - maxLogEntries)
        }
    }

    private func reconcileManagerState(_ manager: MinerManager) {
        reconcileManagerCollection(manager)
        refreshNotificationBadge()
    }

    private func reconcileManagerCollection(_ manager: MinerManager) {
        let authenticated = !manager.miners.isEmpty
        if isAuthenticated != authenticated {
            isAuthenticated = authenticated
        }
    }

    private func scheduleBadgeRefresh() {
        badgeRefreshTask?.cancel()
        badgeRefreshTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled, let self else { return }
            self.badgeRefreshTask = nil
            self.refreshNotificationBadge()
        }
    }

    public func refreshNotificationBadge() {
        guard let manager = minerManager else {
            applyDockBadgeCountIfChanged(0)
            return
        }

        // A Twitch query that needs updating counts once, for the app rather than per
        // miner: it is one fix, pressed once, however many miners it affects.
        let twitchUpdateNeeded = TwitchQueryUpdateController.shared.queriesWorthAlerting().isEmpty ? 0 : 1
        applyDockBadgeCountIfChanged(
            MinerAttention.attentionCount(
                miners: manager.miners,
                settings: Settings.shared
            ) + twitchUpdateNeeded
        )
    }

    private func applyDockBadgeCountIfChanged(_ count: Int) {
        guard lastAppliedBadgeCount != count else { return }
        lastAppliedBadgeCount = count
        setDockBadgeCount(count)
    }

    private func setDockBadgeCount(_ count: Int) {
        guard !SwiftMinerRuntime.isRunningTests else { return }
#if canImport(AppKit)
        NSApplication.shared.dockTile.badgeLabel = count > 0 ? "\(count)" : nil
#endif
        if #available(macOS 13.0, *) {
            UNUserNotificationCenter.current().setBadgeCount(count) { error in
                guard let error else { return }
                Logger.notifications.error("Failed to update the notification badge count: \(error.localizedDescription)")
            }
        }
    }
}

// MARK: - Supporting types

public struct LogEntry: Identifiable, Sendable {
    public enum Level: Sendable { case debug, info, warning, error }
    public let id = UUID()
    public let message: String
    public let level: Level
    public let timestamp = Date()
}

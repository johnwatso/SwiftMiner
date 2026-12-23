import Foundation
import ServiceManagement
import SwiftUI
import SwiftMinerCore

// MARK: - Appearance

public enum AppearanceStyle: String, CaseIterable, Identifiable, Sendable {
    case standard
    /// Keep the original identifier for saved preferences and settings backups.
    case atomicPurple

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .standard: return "Standard"
        case .atomicPurple: return "Twitch Purple"
        }
    }
}

public struct SettingsBackup: Codable, Sendable {
    public let schemaVersion: Int
    public let exportedAt: Date
    public let autoClaimEnabled: Bool
    public let autoClaimPointsEnabled: Bool
    public let logLevel: String
    public let maxLogEntries: Int
    public let appPresenceMode: String
    /// Legacy combined theme value, retained so early Atomic Purple backups import.
    public let appearanceTheme: String?
    /// Legacy light/dark choice. SwiftMiner follows the system appearance, so the
    /// value is ignored on import; the field stays only so older backups decode.
    public let appearanceMode: String?
    public let appearanceStyle: String?
    public let autoStartOnLaunch: Bool
    public let startMinimized: Bool
    public let enableBadgesEmotes: Bool
    public let mineIRLCampaigns: Bool?
    public let avoidDuplicateStreams: Bool
    public let antiStallRecoveryEnabled: Bool
    public let prioritiseFollowedStreamers: Bool
    public let syncMinersState: Bool
    /// Optional: backups written before miner avatars were selectable have no value.
    public let minerAvatarSource: String?
    /// Optional: backups written before the picture choice became per-account have
    /// no value, and fall back to `minerAvatarSource` on import.
    public let accountAvatarSourcesData: String?
    public let runInBackground: Bool
    public let selectedDropsFiltersData: String
    public let selectedEventFiltersData: String
    public let preferredQuality: String
    public let showClaimNotifications: Bool
    public let ignoredWarningsData: String
    public let twitchClientId: String
    public let swiftBotEnabled: Bool
    public let swiftBotEndpoint: String
    public let swiftBotWebhookURL: String
    public let swiftMinerAPIEndpoint: String
    public let swiftBotHmacSecret: String
    public let swiftMinerAPIKey: String
    public let dmCampaignCompletedEnabled: Bool
    public let dmConnectionExpiredEnabled: Bool
    public let dmWelcomeBackEnabled: Bool
    public let dmLinkRequiredEnabled: Bool
    public let dmCampaignDetectedEnabled: Bool
    public let dmAccountActionRequiredEnabled: Bool
    public let quietHoursEnabled: Bool
    public let quietHoursStartMinute: Int
    public let quietHoursEndMinute: Int
    public let gamePreferencesData: String
    public let miningStrategy: String
    /// Optional: backups written before the floating status dock existed have no
    /// value, and fall back to showing it everywhere on import.
    public let statusDockVisibility: String?
    /// Optional: backups written before miners could be arranged have no value,
    /// and import as no arrangement at all.
    public let minerOrderData: String?
    /// Absent on earlier exports. Keep the installed values when restoring those files.
    public let showLogConsole: Bool?
    public let gameFailoverStreamersData: String?
    public let accountPriorityGamesData: String?
    public let accountIncludesGlobalPriorityGamesData: String?
    public let accountPrioritySourcesData: String?
    public let accountExcludedGamesData: String?
    public let notificationPreferencesData: String?
    public let linkWarningSuppressionsData: String?
    public let temporaryIgnoredWarningsData: String?
    public let autoUpdateInstallPolicy: String?
    public let autoUpdateInstallHour: Int?
    public let webDashboardBaseURL: String?
    public let webDashboardSubdomain: String?
    public let webDashboardLocalEnabled: Bool?
    public let webDashboardTwitchOAuthEnabled: Bool?
    public let webDashboardDiscordOAuthEnabled: Bool?

    public init(
        schemaVersion: Int = 1,
        exportedAt: Date,
        autoClaimEnabled: Bool,
        autoClaimPointsEnabled: Bool,
        logLevel: String,
        maxLogEntries: Int,
        appPresenceMode: String,
        appearanceTheme: String? = nil,
        appearanceMode: String? = nil,
        appearanceStyle: String? = nil,
        autoStartOnLaunch: Bool,
        startMinimized: Bool,
        enableBadgesEmotes: Bool,
        mineIRLCampaigns: Bool? = false,
        avoidDuplicateStreams: Bool,
        antiStallRecoveryEnabled: Bool,
        prioritiseFollowedStreamers: Bool,
        syncMinersState: Bool,
        minerAvatarSource: String? = nil,
        accountAvatarSourcesData: String? = nil,
        runInBackground: Bool,
        selectedDropsFiltersData: String,
        selectedEventFiltersData: String,
        preferredQuality: String,
        showClaimNotifications: Bool,
        ignoredWarningsData: String,
        twitchClientId: String,
        swiftBotEnabled: Bool,
        swiftBotEndpoint: String,
        swiftBotWebhookURL: String,
        swiftMinerAPIEndpoint: String,
        swiftBotHmacSecret: String,
        swiftMinerAPIKey: String,
        dmCampaignCompletedEnabled: Bool,
        dmConnectionExpiredEnabled: Bool,
        dmWelcomeBackEnabled: Bool,
        dmLinkRequiredEnabled: Bool,
        dmCampaignDetectedEnabled: Bool,
        dmAccountActionRequiredEnabled: Bool,
        quietHoursEnabled: Bool,
        quietHoursStartMinute: Int,
        quietHoursEndMinute: Int,
        gamePreferencesData: String,
        miningStrategy: String,
        statusDockVisibility: String? = nil,
        minerOrderData: String? = nil,
        showLogConsole: Bool? = nil,
        gameFailoverStreamersData: String? = nil,
        accountPriorityGamesData: String? = nil,
        accountIncludesGlobalPriorityGamesData: String? = nil,
        accountPrioritySourcesData: String? = nil,
        accountExcludedGamesData: String? = nil,
        notificationPreferencesData: String? = nil,
        linkWarningSuppressionsData: String? = nil,
        temporaryIgnoredWarningsData: String? = nil,
        autoUpdateInstallPolicy: String? = nil,
        autoUpdateInstallHour: Int? = nil,
        webDashboardBaseURL: String? = nil,
        webDashboardSubdomain: String? = nil,
        webDashboardLocalEnabled: Bool? = nil,
        webDashboardTwitchOAuthEnabled: Bool? = nil,
        webDashboardDiscordOAuthEnabled: Bool? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.exportedAt = exportedAt
        self.autoClaimEnabled = autoClaimEnabled
        self.autoClaimPointsEnabled = autoClaimPointsEnabled
        self.logLevel = logLevel
        self.maxLogEntries = maxLogEntries
        self.appPresenceMode = appPresenceMode
        self.appearanceTheme = appearanceTheme
        self.appearanceMode = appearanceMode
        self.appearanceStyle = appearanceStyle
        self.autoStartOnLaunch = autoStartOnLaunch
        self.startMinimized = startMinimized
        self.enableBadgesEmotes = enableBadgesEmotes
        self.mineIRLCampaigns = mineIRLCampaigns
        self.avoidDuplicateStreams = avoidDuplicateStreams
        self.antiStallRecoveryEnabled = antiStallRecoveryEnabled
        self.prioritiseFollowedStreamers = prioritiseFollowedStreamers
        self.syncMinersState = syncMinersState
        self.minerAvatarSource = minerAvatarSource
        self.accountAvatarSourcesData = accountAvatarSourcesData
        self.runInBackground = runInBackground
        self.selectedDropsFiltersData = selectedDropsFiltersData
        self.selectedEventFiltersData = selectedEventFiltersData
        self.preferredQuality = preferredQuality
        self.showClaimNotifications = showClaimNotifications
        self.ignoredWarningsData = ignoredWarningsData
        self.twitchClientId = twitchClientId
        self.swiftBotEnabled = swiftBotEnabled
        self.swiftBotEndpoint = swiftBotEndpoint
        self.swiftBotWebhookURL = swiftBotWebhookURL
        self.swiftMinerAPIEndpoint = swiftMinerAPIEndpoint
        self.swiftBotHmacSecret = swiftBotHmacSecret
        self.swiftMinerAPIKey = swiftMinerAPIKey
        self.dmCampaignCompletedEnabled = dmCampaignCompletedEnabled
        self.dmConnectionExpiredEnabled = dmConnectionExpiredEnabled
        self.dmWelcomeBackEnabled = dmWelcomeBackEnabled
        self.dmLinkRequiredEnabled = dmLinkRequiredEnabled
        self.dmCampaignDetectedEnabled = dmCampaignDetectedEnabled
        self.dmAccountActionRequiredEnabled = dmAccountActionRequiredEnabled
        self.quietHoursEnabled = quietHoursEnabled
        self.quietHoursStartMinute = quietHoursStartMinute
        self.quietHoursEndMinute = quietHoursEndMinute
        self.gamePreferencesData = gamePreferencesData
        self.miningStrategy = miningStrategy
        self.statusDockVisibility = statusDockVisibility
        self.minerOrderData = minerOrderData
        self.showLogConsole = showLogConsole
        self.gameFailoverStreamersData = gameFailoverStreamersData
        self.accountPriorityGamesData = accountPriorityGamesData
        self.accountIncludesGlobalPriorityGamesData = accountIncludesGlobalPriorityGamesData
        self.accountPrioritySourcesData = accountPrioritySourcesData
        self.accountExcludedGamesData = accountExcludedGamesData
        self.notificationPreferencesData = notificationPreferencesData
        self.linkWarningSuppressionsData = linkWarningSuppressionsData
        self.temporaryIgnoredWarningsData = temporaryIgnoredWarningsData
        self.autoUpdateInstallPolicy = autoUpdateInstallPolicy
        self.autoUpdateInstallHour = autoUpdateInstallHour
        self.webDashboardBaseURL = webDashboardBaseURL
        self.webDashboardSubdomain = webDashboardSubdomain
        self.webDashboardLocalEnabled = webDashboardLocalEnabled
        self.webDashboardTwitchOAuthEnabled = webDashboardTwitchOAuthEnabled
        self.webDashboardDiscordOAuthEnabled = webDashboardDiscordOAuthEnabled
    }
}

@Observable
@MainActor
public final class LoginItemSettings {
    public private(set) var isEnabled: Bool = false
    public private(set) var requiresApproval: Bool = false
    public private(set) var errorMessage: String?

    public private(set) var isRefreshing = true

    public init() {}

    // Reading login status makes a synchronous XPC request. Keep it out of
    // view construction, including when SwiftUI rebuilds an inactive tab.
    public func refresh() async {
        isRefreshing = true
        let status = await Task.detached { SMAppService.mainApp.status }.value
        guard !Task.isCancelled else { return }
        apply(status)
        isRefreshing = false
    }

    private func apply(_ status: SMAppService.Status) {
        isEnabled = status == .enabled
        requiresApproval = status == .requiresApproval
    }

    public func setEnabled(_ enabled: Bool) {
        errorMessage = nil

        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            errorMessage = error.localizedDescription
        }

        apply(SMAppService.mainApp.status)
    }
}

// MARK: - Extensions

public enum AppPresenceMode: String, CaseIterable, Identifiable {
    case dockOnly
    case dockAndMenuBar
    case menuBarWhenClosed

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .dockOnly:
            return "Dock only"
        case .dockAndMenuBar:
            return "Dock + menu bar icon"
        case .menuBarWhenClosed:
            return "Minimise to menu bar"
        }
    }

    public var detail: String {
        switch self {
        case .dockOnly:
            return "Default macOS app behaviour with no menu bar icon."
        case .dockAndMenuBar:
            return "Keep SwiftMiner visible in the Dock and add a menu bar icon."
        case .menuBarWhenClosed:
            return "Show the Dock icon while a window is open, then keep SwiftMiner in the menu bar when windows are closed or minimised."
        }
    }

    public var showsMenuBarExtra: Bool {
        switch self {
        case .dockOnly:
            return false
        case .dockAndMenuBar, .menuBarWhenClosed:
            return true
        }
    }
}

/// Where the floating status dock appears.
///
/// The dock answers "what is SwiftMiner doing", which is worth having underfoot
/// on every page for some people and underfoot in the wrong sense for others.
public enum StatusDockVisibility: String, CaseIterable, Identifiable, Sendable {
    case overviewOnly
    case everywhere
    case hidden

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .everywhere:
            return "Every page"
        case .overviewOnly:
            return "Overview only"
        case .hidden:
            return "Off"
        }
    }

    public var detail: String {
        switch self {
        case .everywhere:
            return "Keep mining state, average uptime, average last poll and squad health on screen wherever you are in the app."
        case .overviewOnly:
            return "Show the status dock on Overview only, and hide it on Miners, Drops and the Activity Log."
        case .hidden:
            return "Never show the status dock. The same figures stay available per miner on the Miners tab."
        }
    }

    /// Whether the dock belongs on the given page.
    public func allows(_ item: NavigationModel.SidebarItem) -> Bool {
        switch self {
        case .everywhere:
            return true
        case .overviewOnly:
            return item == .overview
        case .hidden:
            return false
        }
    }
}

extension Settings.LogLevel {
    /// Check if this log level should display messages of a given level
    func shouldDisplay(_ level: Settings.LogLevel) -> Bool {
        let order: [Settings.LogLevel] = [.debug, .info, .warning, .error]
        guard let selfIndex = order.firstIndex(of: self),
              let levelIndex = order.firstIndex(of: level) else {
            return true
        }
        return levelIndex >= selfIndex
    }
}


/// The retired global picture preference, kept only so stored preferences and
/// settings backups written before `AccountAvatarSource` still decode. Its one
/// remaining job is seeding `Settings.defaultAvatarSource` for accounts that
/// never made an explicit choice.
public enum MinerAvatarSource: String, Sendable {
    /// Use the miner's own custom Twitch picture, then a custom linked Discord
    /// picture. Provider-default images never count as a picture.
    case automatic
    /// The Discord account the miner is linked to, resolved through SwiftBot.
    case discord
    /// The miner's own Twitch account.
    case twitch
}

/// The preferred profile-picture service for one Twitch account. Either choice
/// keeps the other as its automatic fallback: a linked Discord user may have no
/// custom avatar, and a Twitch account may still be on the stock 404-user image.
public enum AccountAvatarSource: String, CaseIterable, Identifiable, Codable, Sendable {
    case twitch
    case discord

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .twitch: return "Twitch"
        case .discord: return "Discord"
        }
    }

    public var detail: String {
        switch self {
        case .twitch:
            return "Uses this Twitch account's picture, or the linked Discord one when Twitch has none."
        case .discord:
            return "Uses the linked Discord avatar, or Twitch when unavailable."
        }
    }

    /// Resolves the requested service, falling back to the other rather than
    /// displaying a provider-generated placeholder or dropping to the initial.
    public func resolve(discord: URL?, twitch: URL?) -> URL? {
        let customDiscord = MinerAvatarURL.usable(discord)
        let twitch = MinerAvatarURL.usable(twitch)
        switch self {
        case .twitch: return twitch ?? customDiscord
        case .discord: return customDiscord ?? twitch
        }
    }
}

/// When automatically downloaded updates are installed.
public enum AutoUpdateInstallPolicy: String, CaseIterable, Identifiable {
    /// Install (and relaunch) as soon as the download finishes.
    case immediate
    /// Wait until no miner is actively mining. Stalled, errored, or
    /// auth-blocked miners count as idle — an update may be the fix.
    case whenIdle
    /// Wait for a fixed hour of day.
    case scheduled

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .immediate: return "Immediately"
        case .whenIdle: return "When miners are idle"
        case .scheduled: return "At a scheduled time"
        }
    }
}

import Foundation
import SwiftMinerCore
import SwiftMinerService

// Export and import of the settings backup file.
//
// Split out of Settings.swift, which had grown past the point where one file could be read.
// `SettingsBackup` itself lives in SettingsSupportingTypes.swift; this is the mapping between
// it and the live settings, which is the part that has to be revisited whenever a setting is
// added, removed, or renamed.

extension NavigationModel {
    /// Apply the same rules to existing workers and to the manager's recovery state.
    /// Warning suppressions must be current before the preference refresh rescans campaigns.
    func importSettingsBackup(_ data: Data) async throws {
        let settings = Settings.shared
        try settings.importBackupData(data)
        await minerManager.updateIgnoredAccountLinkWarnings(settings.activeIgnoredWarnings)
        await refreshRunningMinerPreferences()
        await minerManager.updateAntiStallRecovery(enabled: settings.antiStallRecoveryEnabled)
    }
}

extension Settings {
    public func exportBackupData(includeSecrets: Bool = false) throws -> Data {
        let backup = SettingsBackup(
            exportedAt: Date(),
            autoClaimEnabled: autoClaimEnabled,
            autoClaimPointsEnabled: autoClaimPointsEnabled,
            logLevel: logLevel.rawValue,
            maxLogEntries: maxLogEntries,
            appPresenceMode: appPresenceMode.rawValue,
            appearanceStyle: appearanceStyle.rawValue,
            autoStartOnLaunch: autoStartOnLaunch,
            startMinimized: startMinimized,
            enableBadgesEmotes: enableBadgesEmotes,
            mineIRLCampaigns: mineIRLCampaigns,
            avoidDuplicateStreams: avoidDuplicateStreams,
            antiStallRecoveryEnabled: antiStallRecoveryEnabled,
            prioritiseFollowedStreamers: prioritiseFollowedStreamers,
            syncMinersState: syncMinersState,
            minerAvatarSource: minerAvatarSource.rawValue,
            accountAvatarSourcesData: accountAvatarSourcesData,
            runInBackground: runInBackground,
            selectedDropsFiltersData: selectedDropsFiltersData,
            selectedEventFiltersData: selectedEventFiltersData,
            preferredQuality: preferredQuality.rawValue,
            showClaimNotifications: showClaimNotifications,
            ignoredWarningsData: ignoredWarningsData,
            twitchClientId: includeSecrets ? twitchClientId : "",
            swiftBotEnabled: swiftBotEnabled,
            swiftBotEndpoint: includeSecrets ? swiftBotEndpoint : Self.backupOrigin(swiftBotEndpoint) ?? "",
            swiftBotWebhookURL: includeSecrets ? swiftBotWebhookURL : "",
            swiftMinerAPIEndpoint: includeSecrets ? swiftMinerAPIEndpoint : Self.backupOrigin(swiftMinerAPIEndpoint) ?? "",
            swiftBotHmacSecret: includeSecrets ? swiftBotHmacSecret : "",
            swiftMinerAPIKey: includeSecrets ? swiftMinerAPIKey : "",
            dmCampaignCompletedEnabled: dmCampaignCompletedEnabled,
            dmConnectionExpiredEnabled: dmConnectionExpiredEnabled,
            dmWelcomeBackEnabled: dmWelcomeBackEnabled,
            dmLinkRequiredEnabled: dmLinkRequiredEnabled,
            dmCampaignDetectedEnabled: dmCampaignDetectedEnabled,
            dmAccountActionRequiredEnabled: dmAccountActionRequiredEnabled,
            quietHoursEnabled: quietHoursEnabled,
            quietHoursStartMinute: quietHoursStartMinute,
            quietHoursEndMinute: quietHoursEndMinute,
            gamePreferencesData: gamePreferencesData,
            miningStrategy: miningStrategy.rawValue,
            statusDockVisibility: statusDockVisibility.rawValue,
            minerOrderData: minerOrderData,
            showLogConsole: showLogConsole,
            gameFailoverStreamersData: gameFailoverStreamersData,
            accountPriorityGamesData: accountPriorityGamesData,
            accountIncludesGlobalPriorityGamesData: accountIncludesGlobalPriorityGamesData,
            accountPrioritySourcesData: accountPrioritySourcesData,
            accountExcludedGamesData: accountExcludedGamesData,
            notificationPreferencesData: notificationPreferencesData,
            linkWarningSuppressionsData: linkWarningSuppressionsData,
            temporaryIgnoredWarningsData: temporaryIgnoredWarningsData,
            autoUpdateInstallPolicy: autoUpdateInstallPolicy.rawValue,
            autoUpdateInstallHour: autoUpdateInstallHour,
            webDashboardBaseURL: Self.backupOrigin(webDashboardBaseURL, allowBareHost: true),
            webDashboardSubdomain: Self.backupSubdomain(webDashboardSubdomain),
            webDashboardLocalEnabled: webDashboardLocalEnabled,
            webDashboardTwitchOAuthEnabled: webDashboardTwitchOAuthEnabled,
            webDashboardDiscordOAuthEnabled: webDashboardDiscordOAuthEnabled
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(backup)
    }

    /// Only a caller explicitly restoring a trusted secrets export may import
    /// credentials. The ordinary settings file picker never opts in.
    public func importBackupData(_ data: Data, includeSecrets: Bool = false) throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let backup = try decoder.decode(SettingsBackup.self, from: data)
        try validatePreferences(backup)

        autoClaimEnabled = backup.autoClaimEnabled
        autoClaimPointsEnabled = backup.autoClaimPointsEnabled
        logLevel = Settings.LogLevel(rawValue: backup.logLevel) ?? .info
        maxLogEntries = backup.maxLogEntries
        appPresenceMode = AppPresenceMode(rawValue: backup.appPresenceMode) ?? .dockOnly
        appearanceStyle = backup.appearanceStyle.flatMap(AppearanceStyle.init(rawValue:))
            ?? (backup.appearanceTheme == "atomicPurple" ? .atomicPurple : .standard)
        autoStartOnLaunch = backup.autoStartOnLaunch
        startMinimized = backup.startMinimized
        enableBadgesEmotes = backup.enableBadgesEmotes
        mineIRLCampaigns = backup.mineIRLCampaigns ?? false
        avoidDuplicateStreams = backup.avoidDuplicateStreams
        antiStallRecoveryEnabled = backup.antiStallRecoveryEnabled
        prioritiseFollowedStreamers = backup.prioritiseFollowedStreamers
        syncMinersState = backup.syncMinersState
        minerAvatarSource = backup.minerAvatarSource.flatMap(MinerAvatarSource.init(rawValue:)) ?? .automatic
        // A backup from before per-account pictures carries none; leaving the map
        // empty lets every account inherit `defaultAvatarSource`, which the
        // legacy value just above still drives.
        accountAvatarSourcesData = backup.accountAvatarSourcesData ?? "{}"
        runInBackground = backup.runInBackground
        selectedDropsFiltersData = backup.selectedDropsFiltersData
        selectedEventFiltersData = backup.selectedEventFiltersData
        preferredQuality = Settings.StreamQuality(rawValue: backup.preferredQuality) ?? .auto
        showClaimNotifications = backup.showClaimNotifications
        ignoredWarningsData = backup.ignoredWarningsData
        restoreIntegrations(backup, includeSecrets: includeSecrets)
        dmCampaignCompletedEnabled = backup.dmCampaignCompletedEnabled
        dmConnectionExpiredEnabled = backup.dmConnectionExpiredEnabled
        dmWelcomeBackEnabled = backup.dmWelcomeBackEnabled
        dmLinkRequiredEnabled = backup.dmLinkRequiredEnabled
        dmCampaignDetectedEnabled = backup.dmCampaignDetectedEnabled
        dmAccountActionRequiredEnabled = backup.dmAccountActionRequiredEnabled
        quietHoursEnabled = backup.quietHoursEnabled
        quietHoursStartMinute = normalizedMinute(backup.quietHoursStartMinute)
        quietHoursEndMinute = normalizedMinute(backup.quietHoursEndMinute)
        gamePreferencesData = backup.gamePreferencesData
        miningStrategy = MiningStrategy(rawValue: backup.miningStrategy) ?? .mineAll
        // Absent from backups written before the dock existed. Those carry no
        // preference to honour — the dock had never been on screen — so they
        // land on the same default a fresh install gets.
        statusDockVisibility = backup.statusDockVisibility
            .flatMap(StatusDockVisibility.init(rawValue:)) ?? .overviewOnly
        // Absent from backups written before miners could be arranged. The
        // arrangement is by account id, so importing one onto a machine with
        // different accounts is harmless — unknown ids never match, and every
        // miner the order does not mention keeps its place at the end.
        minerOrderData = backup.minerOrderData ?? "[]"
        if let value = backup.showLogConsole { showLogConsole = value }
        if let value = backup.gameFailoverStreamersData { gameFailoverStreamersData = value }
        if let value = backup.accountPriorityGamesData { accountPriorityGamesData = value }
        if let value = backup.accountIncludesGlobalPriorityGamesData { accountIncludesGlobalPriorityGamesData = value }
        if let value = backup.accountPrioritySourcesData { accountPrioritySourcesData = value }
        if let value = backup.accountExcludedGamesData { accountExcludedGamesData = value }
        if let value = backup.notificationPreferencesData { notificationPreferencesData = value }
        if let value = backup.linkWarningSuppressionsData { linkWarningSuppressionsData = value }
        if let value = backup.temporaryIgnoredWarningsData { temporaryIgnoredWarningsData = value }
        if let raw = backup.autoUpdateInstallPolicy, let policy = AutoUpdateInstallPolicy(rawValue: raw) {
            autoUpdateInstallPolicy = policy
        }
        if let hour = backup.autoUpdateInstallHour, (0...23).contains(hour) {
            autoUpdateInstallHour = hour
        }
    }

    // These values are nested JSON strings for compatibility with the defaults
    // store. Decode them before the first mutation so a corrupt list or map cannot
    // silently reset a miner's exclusions or notification choices.
    private func validatePreferences(_ backup: SettingsBackup) throws {
        let decoder = JSONDecoder()
        func validate<T: Decodable>(_ value: String?, as type: T.Type) throws {
            if let value { _ = try decoder.decode(type, from: Data(value.utf8)) }
        }
        try validate(backup.gamePreferencesData, as: [GamePreference].self)
        try validate(backup.ignoredWarningsData, as: [String].self)
        try validate(backup.gameFailoverStreamersData, as: [GameFailoverStreamer].self)
        try validate(backup.accountPriorityGamesData, as: [String: [String]].self)
        try validate(backup.accountIncludesGlobalPriorityGamesData, as: [String: Bool].self)
        try validate(backup.accountPrioritySourcesData, as: [String: AccountPrioritySource].self)
        try validate(backup.accountExcludedGamesData, as: [String: [String]].self)
        try validate(backup.notificationPreferencesData, as: [String: MinerNotificationPreferences].self)
        try validate(backup.temporaryIgnoredWarningsData, as: [String: Date].self)
        decoder.dateDecodingStrategy = .iso8601
        try validate(backup.linkWarningSuppressionsData, as: [String: [LinkWarningSuppression]].self)
    }

    private func restoreIntegrations(_ backup: SettingsBackup, includeSecrets: Bool) {
        // A file must not enable a public dashboard or redirect an existing
        // installation's OAuth callbacks, webhooks or signed requests. A locked
        // Keychain counts as configured. Activation remains a local decision.
        // SwiftBot uses the dashboard origin for DM links even while it is off.
        if !swiftBotEnabled, swiftBotWebhookURL.isEmpty,
           !webDashboardEnabled, webDashboardTwitchClientID.isEmpty,
           webDashboardLocalPasswordHash.isEmpty, webDashboardSwiftBotHostname.isEmpty,
           SecretStore.isMissing(.webDashboardTwitchClientSecret, legacyDefaults: Self.appStorageStore) {
            if let raw = backup.webDashboardBaseURL, let origin = Self.backupOrigin(raw, allowBareHost: true),
               origin.isEmpty || Self.normalizedWebDashboardURL(from: origin) != nil {
                webDashboardBaseURL = origin
            }
            if let raw = backup.webDashboardSubdomain, let name = Self.backupSubdomain(raw) {
                webDashboardSubdomain = name
            }
            if backup.webDashboardLocalEnabled == false { webDashboardLocalEnabled = false }
            if backup.webDashboardTwitchOAuthEnabled == false { webDashboardTwitchOAuthEnabled = false }
            if backup.webDashboardDiscordOAuthEnabled == false { webDashboardDiscordOAuthEnabled = false }
        }

        if includeSecrets {
            if !backup.twitchClientId.isEmpty { twitchClientId = backup.twitchClientId }
            if !backup.swiftBotHmacSecret.isEmpty { swiftBotHmacSecret = backup.swiftBotHmacSecret }
            if !backup.swiftMinerAPIKey.isEmpty { swiftMinerAPIKey = backup.swiftMinerAPIKey }
            if !backup.swiftBotWebhookURL.isEmpty { swiftBotWebhookURL = backup.swiftBotWebhookURL }
            swiftBotEndpoint = backup.swiftBotEndpoint
            swiftMinerAPIEndpoint = backup.swiftMinerAPIEndpoint
            swiftBotEnabled = backup.swiftBotEnabled
        } else if !swiftBotEnabled, !webDashboardEnabled, swiftBotWebhookURL.isEmpty,
                  canRestorePairingEndpoints {
            if let origin = Self.localPairingOrigin(backup.swiftBotEndpoint), origin != swiftBotEndpoint {
                swiftBotEndpoint = origin
            }
            if let origin = Self.localPairingOrigin(backup.swiftMinerAPIEndpoint), origin != swiftMinerAPIEndpoint {
                swiftMinerAPIEndpoint = origin
            }
        }
    }

    // Bearer tokens may appear in URL paths, userinfo, queries or fragments.
    // Keep only complete origin-only settings and never copy a webhook URL.
    private static func backupOrigin(_ raw: String, allowBareHost: Bool = false) -> String? {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty { return "" }
        let address = allowBareHost && !value.contains("://") ? "https://" + value : value
        guard let url = URLComponents(string: address),
              let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.path.isEmpty || url.path == "/" else { return nil }
        return value
    }

    // Mirror RestSwiftBotConnectionService's loopback requirement. In
    // particular a future pairing must not inherit a remote webhook host.
    private static func localPairingOrigin(_ raw: String) -> String? {
        guard let origin = backupOrigin(raw), let host = URL(string: origin)?.host(),
              host == "localhost" || host == "127.0.0.1" else { return nil }
        return origin
    }

    private static func backupSubdomain(_ value: String) -> String? {
        guard value.isEmpty || value.wholeMatch(of: /[A-Za-z0-9-]{1,63}/) != nil else { return nil }
        return value
    }

    func normalizedMinute(_ minute: Int) -> Int {
        min(max(minute, 0), 23 * 60 + 59)
    }

    private var canRestorePairingEndpoints: Bool {
        if unusedStartupPair {
            // A locked Keychain must still block a redirect after initial setup.
            return swiftBotEndpoint.isEmpty && swiftMinerAPIEndpoint == "http://127.0.0.1:8080"
                && !swiftBotHmacSecret.isEmpty && !swiftMinerAPIKey.isEmpty
        }
        return SecretStore.isMissing(.swiftBotHmacSecret, legacyDefaults: Self.appStorageStore)
            && SecretStore.isMissing(.swiftMinerAPIKey, legacyDefaults: Self.appStorageStore)
    }

    public func ensureSwiftBotSecrets() {
        // Anything under 32 characters is replaced, including the old
        // "dev-key-change-in-production" placeholder.
        let apiKey = swiftMinerAPIKey
        let hmac = swiftBotHmacSecret
        let generateKey = Self.shouldGenerateSecret(.swiftMinerAPIKey, current: apiKey)
        let generateHmac = Self.shouldGenerateSecret(.swiftBotHmacSecret, current: hmac)
        if generateKey { swiftMinerAPIKey = Self.generateSecret() }
        if generateHmac { swiftBotHmacSecret = Self.generateSecret() }
        if generateKey && generateHmac && apiKey.isEmpty && hmac.isEmpty,
           !swiftBotEnabled, !webDashboardEnabled, swiftBotWebhookURL.isEmpty,
           swiftBotEndpoint.isEmpty, swiftMinerAPIEndpoint == "http://127.0.0.1:8080",
           !swiftMinerAPIKey.isEmpty, !swiftBotHmacSecret.isEmpty {
            unusedStartupPair = true
        }
    }

    /// A pairing secret is replaced when it is too weak to use, or confirmed absent — never
    /// when it merely could not be read. An empty read also covers a locked Keychain or access
    /// refused after a signature change, and generating over that silently unpairs SwiftBot,
    /// which still holds the original.
    private static func shouldGenerateSecret(_ key: SecretStore.Key, current: String) -> Bool {
        let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count < 32 else { return false }
        guard trimmed.isEmpty else { return true }
        guard SecretStore.isMissing(key, legacyDefaults: appStorageStore) else {
            Logger.storage.error("\(key.rawValue) is stored but could not be read; keeping it rather than replacing the SwiftBot pairing")
            return false
        }
        return true
    }

    private static func generateSecret(byteCount: Int = 32) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status == errSecSuccess {
            return bytes.map { String(format: "%02x", $0) }.joined()
        }
        return UUID().uuidString.replacingOccurrences(of: "-", with: "") +
            UUID().uuidString.replacingOccurrences(of: "-", with: "")
    }
}

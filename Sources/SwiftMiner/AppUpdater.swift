import Foundation
import SwiftUI
#if canImport(Sparkle)
import Sparkle
#endif

@MainActor
final class AppUpdater: NSObject, ObservableObject {
    enum UpdateChannel: String, CaseIterable, Identifiable {
        case stable
        case beta

        var id: String { rawValue }

        var label: String {
            switch self {
            case .stable:
                return "Stable"
            case .beta:
                return "Beta"
            }
        }

        var symbolName: String {
            switch self {
            case .stable:
                return "checkmark.seal"
            case .beta:
                return "flask.fill"
            }
        }
    }

    private static let updateChannelDefaultsKey = "SwiftMinerAppUpdateChannel"

    @Published private(set) var isConfigured = false
    @Published private(set) var canCheckForUpdates = false
    @Published private(set) var feedURLString = ""
    @Published private(set) var hasPublicKey = false
    @Published private(set) var bundlePath = Bundle.main.bundlePath
    @Published private(set) var selectedChannel: UpdateChannel = .stable
    @Published private(set) var automaticallyChecksForUpdates = false
    @Published private(set) var automaticallyDownloadsUpdates = false

#if canImport(Sparkle)
    private var sparkleUpdater: SPUUpdater?
    /// Held because `SPUUpdater` only weakly relates to its user driver's delegate,
    /// and because this is the object that carries our tidied "up to date" copy.
    private var sparkleUserDriver: SPUStandardUserDriver?
    private var checkAvailabilityObservation: NSKeyValueObservation?
    private var automaticChecksObservation: NSKeyValueObservation?
    private var automaticDownloadsObservation: NSKeyValueObservation?
#endif
    private let stableFeedURL: String
    private let currentShortVersion: String
    private var autoCheckTask: Task<Void, Never>?
    var onError: ((Error) -> Void)?
    /// Called when an update check completes and the app is already current.
    var onUpToDate: (() -> Void)?
    /// Whether the current run of successful checks has already been reported as up to date.
    private var hasAnnouncedUpToDate = false

    /// True the first time it is asked after launch or after a failed check, false for every
    /// other "up to date" result. The background loop checks every five minutes, and logging
    /// each result put hundreds of identical lines a day into the Activity Log.
    func claimUpToDateAnnouncement() -> Bool {
        defer { hasAnnouncedUpToDate = true }
        return !hasAnnouncedUpToDate
    }
    /// Called when a downloaded update is ready. Arguments are the new version
    /// and a human-readable description of when it will install.
    var onAutoInstall: ((String, String) -> Void)?
    /// Answers whether installing (and relaunching) right now would interrupt
    /// active mining. Wired by the app; nil means "always safe".
    var isSafeToInstallNow: (() -> Bool)?

    init(bundle: Bundle = .main) {
        let persistedChannelRaw = UserDefaults.standard.string(forKey: Self.updateChannelDefaultsKey) ?? UpdateChannel.stable.rawValue
        let persistedChannel = UpdateChannel(rawValue: persistedChannelRaw) ?? .stable
        selectedChannel = persistedChannel

        let feedURL = (bundle.object(forInfoDictionaryKey: "SUFeedURL") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let publicKey = (bundle.object(forInfoDictionaryKey: "SUPublicEDKey") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let shortVersion = (bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let configured = !feedURL.isEmpty && !publicKey.isEmpty
        stableFeedURL = feedURL
        currentShortVersion = shortVersion

        super.init()

        feedURLString = Self.resolvedFeedURL(stableFeedURL: feedURL, channel: persistedChannel)
        hasPublicKey = !publicKey.isEmpty
        bundlePath = bundle.bundlePath
        isConfigured = configured

#if canImport(Sparkle)
        if configured {
            // Built by hand rather than with SPUStandardUpdaterController so the
            // user driver can be ours — see UpToDateUserDriver.
            let userDriver = UpToDateUserDriver(hostBundle: bundle, delegate: nil)
            let updater = SPUUpdater(
                hostBundle: bundle,
                applicationBundle: bundle,
                userDriver: userDriver,
                delegate: self
            )
            sparkleUserDriver = userDriver
            sparkleUpdater = updater

            do {
                try updater.start()
                observeAutomaticUpdatePreferences()
                observeCheckAvailability()
            } catch {
                // `isConfigured` stays true: the feed URL and key *are* set, and
                // flipping it would show the "set SUFeedURL and SUPublicEDKey"
                // hint for a failure that has nothing to do with them. Disabled
                // update controls are the signal instead.
                sparkleUpdater = nil
                sparkleUserDriver = nil
                canCheckForUpdates = false
            }
        } else {
            sparkleUpdater = nil
            sparkleUserDriver = nil
            canCheckForUpdates = false
            automaticallyChecksForUpdates = false
            automaticallyDownloadsUpdates = false
        }
#else
        canCheckForUpdates = false
        automaticallyChecksForUpdates = false
        automaticallyDownloadsUpdates = false
#endif
    }

    func checkForUpdates() {
#if canImport(Sparkle)
        guard let updater = sparkleUpdater, updater.canCheckForUpdates else { return }
        updater.checkForUpdates()
#endif
    }

    func checkForUpdatesInBackground() {
#if canImport(Sparkle)
        // Leave active checks, downloads, and visible update prompts alone.
        guard let updater = sparkleUpdater, !updater.sessionInProgress else { return }
        updater.checkForUpdatesInBackground()
#endif
    }

    var releaseNotesURL: URL? {
        Self.releaseNotesURL(from: feedURLString, shortVersion: currentShortVersion)
    }

    func setAutomaticallyChecksForUpdates(_ isEnabled: Bool) {
#if canImport(Sparkle)
        sparkleUpdater?.automaticallyChecksForUpdates = isEnabled
#endif
        automaticallyChecksForUpdates = isEnabled
        updateAutoCheckLoop()
    }

    func setAutomaticallyDownloadsUpdates(_ isEnabled: Bool) {
#if canImport(Sparkle)
        sparkleUpdater?.automaticallyDownloadsUpdates = isEnabled
#endif
        automaticallyDownloadsUpdates = isEnabled
    }

#if canImport(Sparkle)
    private func observeCheckAvailability() {
        guard let updater = sparkleUpdater else { return }
        canCheckForUpdates = updater.canCheckForUpdates
        // Sparkle ignores manual checks during a background download. Keep every
        // update button/menu in sync, including when an existing prompt can be
        // brought forward (which is allowed even while a session is active).
        checkAvailabilityObservation = updater.observe(
            \.canCheckForUpdates,
            options: [.new]
        ) { [weak self] updater, _ in
            Task { @MainActor [weak self] in
                self?.canCheckForUpdates = updater.canCheckForUpdates
            }
        }
    }

    private func observeAutomaticUpdatePreferences() {
        guard let updater = sparkleUpdater else { return }

        automaticChecksObservation = updater.observe(
            \.automaticallyChecksForUpdates,
            options: [.initial, .new]
        ) { [weak self] updater, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.automaticallyChecksForUpdates = updater.automaticallyChecksForUpdates
                self.updateAutoCheckLoop()
            }
        }

        automaticDownloadsObservation = updater.observe(
            \.automaticallyDownloadsUpdates,
            options: [.initial, .new]
        ) { [weak self] updater, _ in
            Task { @MainActor [weak self] in
                self?.automaticallyDownloadsUpdates = updater.automaticallyDownloadsUpdates
            }
        }
    }
#endif

    private func updateAutoCheckLoop() {
        if automaticallyChecksForUpdates {
            startAutoCheckLoop()
        } else {
            autoCheckTask?.cancel()
            autoCheckTask = nil
        }
    }

    isolated deinit { autoCheckTask?.cancel() }

    private func startAutoCheckLoop() {
        autoCheckTask?.cancel()
        autoCheckTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(300)) }
                catch { return }
                guard let self, !Task.isCancelled else { return }
                self.checkForUpdatesInBackground()
            }
        }
    }

    func setUpdateChannel(_ channel: UpdateChannel) {
        guard selectedChannel != channel else { return }
        selectedChannel = channel
        UserDefaults.standard.set(channel.rawValue, forKey: Self.updateChannelDefaultsKey)
        feedURLString = Self.resolvedFeedURL(stableFeedURL: stableFeedURL, channel: channel)
    }

    private static func resolvedFeedURL(stableFeedURL: String, channel: UpdateChannel) -> String {
        switch channel {
        case .stable:
            return stableFeedURL
        case .beta:
            return betaFeedURL(from: stableFeedURL)
        }
    }

    private static func betaFeedURL(from stableFeedURL: String) -> String {
        guard var components = URLComponents(string: stableFeedURL) else {
            return stableFeedURL
        }

        let path = components.path
        let betaPath: String
        if path.hasSuffix("/appcast.xml") {
            betaPath = String(path.dropLast("/appcast.xml".count)) + "/beta/appcast.xml"
        } else if path.hasSuffix("appcast.xml") {
            betaPath = String(path.dropLast("appcast.xml".count)) + "beta/appcast.xml"
        } else {
            betaPath = path.hasSuffix("/") ? path + "beta/appcast.xml" : path + "/beta/appcast.xml"
        }

        components.path = betaPath
        return components.url?.absoluteString ?? stableFeedURL
    }

    static func releaseNotesURL(from feedURLString: String, shortVersion: String) -> URL? {
        guard var components = URLComponents(string: feedURLString) else {
            return nil
        }

        let sanitizedVersion = shortVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        let path = components.path
        if path.hasSuffix("/beta/appcast.xml") {
            components.path = String(path.dropLast("/beta/appcast.xml".count)) + "/release-notes/"
        } else if path.hasSuffix("/appcast.xml") {
            components.path = String(path.dropLast("/appcast.xml".count)) + "/release-notes/"
        } else if path.hasSuffix("appcast.xml") {
            components.path = String(path.dropLast("appcast.xml".count)) + "release-notes/"
        } else {
            components.path = path.hasSuffix("/") ? path + "release-notes/" : path + "/release-notes/"
        }

        if !sanitizedVersion.isEmpty {
            components.path += components.path.hasSuffix("/") ? "\(sanitizedVersion).html" : "/\(sanitizedVersion).html"
        }

        return components.url
    }
}

#if canImport(Sparkle)
extension AppUpdater: SPUUpdaterDelegate {
    func updaterShouldPromptForPermissionToCheck(forUpdates updater: SPUUpdater) -> Bool {
        true
    }

    func feedURLString(for updater: SPUUpdater) -> String? {
        Self.resolvedFeedURL(stableFeedURL: stableFeedURL, channel: selectedChannel)
    }

    func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem, untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        false
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: Error) {
        let nsError = error as NSError
        if nsError.domain == "SUSparkleErrorDomain" {
            let code = nsError.code
            // Sparkle 2's SUNoUpdateError is 1001 — "no update" is success,
            // not failure. (4001/2401 kept from the old, incorrect mapping in
            // case older Sparkle builds report them.)
            if code == 1001 || code == 4001 || code == 2401 {
                onUpToDate?()
                return
            }
            // User-cancelled installs are not failures either.
            if code == 4003 || code == 2403 {
                return
            }
        }

        // The next successful check is news again.
        hasAnnouncedUpToDate = false
        onError?(error)
    }

    func updaterShouldRelaunchApplication(_ updater: SPUUpdater) -> Bool {
        true
    }

    /// Sparkle stages silently-downloaded updates to install "on quit" — but a
    /// 24/7 miner never quits, so without this hook automatic updates would
    /// never actually complete. Returning true and invoking the block installs
    /// the update now; Sparkle relaunches the app afterwards and mining
    /// auto-resumes on startup.
    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem, immediateInstallationBlock: @escaping () -> Void) -> Bool {
        let version = item.displayVersionString
        Task { @MainActor in
            let settings = Settings.shared
            switch settings.autoUpdateInstallPolicy {
            case .immediate:
                self.onAutoInstall?(version, "installing now")
                // Give the log line a moment to land before the relaunch.
                try? await Task.sleep(for: .seconds(2))

            case .whenIdle:
                if self.isSafeToInstallNow?() ?? true {
                    self.onAutoInstall?(version, "miners are idle — installing now")
                    try? await Task.sleep(for: .seconds(2))
                } else {
                    self.onAutoInstall?(version, "waiting for miners to finish (installs within 24h regardless)")
                    // Poll each minute; install at first idle moment, or after
                    // 24h so a nonstop miner can't defer updates forever.
                    let deadline = Date().addingTimeInterval(24 * 60 * 60)
                    while Date() < deadline, !(self.isSafeToInstallNow?() ?? true) {
                        try? await Task.sleep(for: .seconds(60))
                    }
                }

            case .scheduled:
                if let target = Calendar.current.nextDate(
                    after: Date(),
                    matching: DateComponents(hour: settings.autoUpdateInstallHour, minute: 0),
                    matchingPolicy: .nextTime
                ) {
                    self.onAutoInstall?(version, "installing at \(target.formatted(date: .omitted, time: .shortened))")
                    // One-minute steps so Mac sleep can't stretch a long sleep
                    // past the window.
                    while Date() < target {
                        try? await Task.sleep(for: .seconds(60))
                    }
                } else {
                    self.onAutoInstall?(version, "installing now")
                    try? await Task.sleep(for: .seconds(2))
                }
            }
            immediateInstallationBlock()
        }
        return true
    }
}
#endif

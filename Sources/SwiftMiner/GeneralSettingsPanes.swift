// General and Updates panes of the Settings window.
import SwiftUI
import SwiftMinerCore
import SwiftMinerService
import AppKit
import UniformTypeIdentifiers

// MARK: - General Settings

struct GeneralSettingsView: View {
    @Bindable var settings: Settings
    @EnvironmentObject private var updater: AppUpdater
    @Environment(NavigationModel.self) private var navigation
    @State private var loginItemSettings = LoginItemSettings()
    @State private var artworkRefreshState: ArtworkRefreshState = .idle

    private enum ArtworkRefreshState: Equatable {
        case idle
        case refreshing
        case finished
    }

    var body: some View {
        Form {
            Section {
                LabeledContent {
                    AppearanceStylePicker(selection: $settings.appearanceStyle)
                } label: {
                    SettingsLabel(
                        "Theme",
                        detail: settings.appearanceStyle == .atomicPurple
                            ? "A translucent purple treatment that follows your Mac's light or dark appearance. The window and sidebar let your desktop show through. Game artwork and status colours stay unchanged."
                            : "SwiftMiner's standard macOS appearance."
                    )
                }
            } header: {
                Text("Appearance")
            }

            Section {
                Picker(selection: $settings.appPresenceMode) {
                    ForEach(AppPresenceMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                } label: {
                    SettingsLabel("App presence", detail: settings.appPresenceMode.detail)
                }

                Toggle("Run in background when closed", isOn: $settings.runInBackground)
                Toggle("Start at login", isOn: startAtLoginBinding)
                    .disabled(loginItemSettings.isRefreshing)
                    .task { await loginItemSettings.refresh() }
                if loginItemSettings.isEnabled {
                    Toggle(isOn: $settings.startMinimized) {
                        SettingsLabel("Start minimised", detail: "Only applies when SwiftMiner starts at login. Opening it from the Dock or Finder always shows the window.")
                    }
                }

                if loginItemSettings.requiresApproval {
                    SettingsStatusLabel("Approve SwiftMiner in System Settings to finish turning on Start at login.", systemImage: "exclamationmark.triangle.fill", tint: .orange)
                }

                if let errorMessage = loginItemSettings.errorMessage {
                    SettingsStatusLabel(errorMessage, systemImage: "exclamationmark.triangle.fill", tint: .red)
                }

                Picker(selection: $settings.statusDockVisibility) {
                    ForEach(StatusDockVisibility.allCases) { visibility in
                        Text(visibility.title).tag(visibility)
                    }
                } label: {
                    SettingsLabel("Status dock", detail: settings.statusDockVisibility.detail)
                }
            } header: {
                Text("Application")
            }

            Section {
                Toggle("Show notifications when drops are claimed", isOn: $settings.showClaimNotifications)
                    .onChange(of: settings.showClaimNotifications) { _, newValue in
                        Task { await navigation.minerManager.updateNotificationPreference(enabled: newValue && settings.allowsOperatorNotifications()) }
                    }

                Toggle(isOn: $settings.quietHoursEnabled) {
                    SettingsLabel("Quiet hours", detail: "Silences claim notifications and Discord direct messages during the hours you choose.")
                }
                    .onChange(of: settings.quietHoursEnabled) { _, _ in
                        Task { await navigation.minerManager.updateNotificationPreference(enabled: settings.showClaimNotifications && settings.allowsOperatorNotifications()) }
                    }
                if settings.quietHoursEnabled {
                    HStack {
                        Picker("From", selection: quietStartBinding) {
                            ForEach(0..<24, id: \.self) { hour in
                                Text(hourLabel(hour)).tag(hour)
                            }
                        }
                        Picker("Until", selection: quietEndBinding) {
                            ForEach(0..<24, id: \.self) { hour in
                                Text(hourLabel(hour)).tag(hour)
                            }
                        }
                    }
                }
            } header: {
                Text("Notifications")
            }

            artworkSettings
        }
        .formStyle(.grouped)
    }

    private var startAtLoginBinding: Binding<Bool> {
        Binding {
            loginItemSettings.isEnabled
        } set: { isEnabled in
            loginItemSettings.setEnabled(isEnabled)
        }
    }

    private var quietStartBinding: Binding<Int> {
        Binding {
            settings.quietHoursStartMinute / 60
        } set: { hour in
            settings.quietHoursStartMinute = hour * 60
        }
    }

    private var quietEndBinding: Binding<Int> {
        Binding {
            settings.quietHoursEndMinute / 60
        } set: { hour in
            settings.quietHoursEndMinute = hour * 60
        }
    }

    private func hourLabel(_ hour: Int) -> String {
        let date = Calendar.current.date(from: DateComponents(hour: hour, minute: 0)) ?? Date()
        return date.formatted(date: .omitted, time: .shortened)
    }

    private var artworkSettings: some View {
        Section {
            LabeledContent {
                HStack(spacing: 8) {
                    Button("Clear and Redownload") {
                        Task { await refreshArtwork() }
                    }
                    .disabled(artworkRefreshState == .refreshing)

                    switch artworkRefreshState {
                    case .refreshing:
                        ProgressView()
                            .controlSize(.small)
                            .accessibilityLabel("Redownloading artwork")
                    case .finished:
                        Label("Updated", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.secondary)
                            .font(.callout)
                            .transition(.opacity)
                    case .idle:
                        EmptyView()
                    }
                }
            } label: {
                SettingsLabel("Cached artwork", detail: "Discards downloaded game images and fetches them again. Artwork you uploaded yourself is kept.")
            }
        } header: {
            Text("Artwork")
        }
    }

    private func refreshArtwork() async {
        withAnimation { artworkRefreshState = .refreshing }

        settings.clearCachedArtworkLinks()

        let coordinator = navigation.minerManager.dataCoordinator
        await CampaignArtworkCache.shared.clearCache()
        await coordinator.refreshAll()
        _ = await coordinator.allCampaigns()
        NotificationCenter.default.post(name: .dropsCampaignsDidUpdate, object: coordinator)

        withAnimation { artworkRefreshState = .finished }

        // Let the confirmation stand long enough to read, then return the row to
        // rest so it doesn't imply a permanent state.
        try? await Task.sleep(for: .seconds(3))
        withAnimation { artworkRefreshState = .idle }
    }
}

// MARK: - Updates Settings

struct UpdatesSettingsView: View {
    @EnvironmentObject private var updater: AppUpdater
    @Bindable private var settings = Settings.shared

    private var updateInstallPolicyDescription: String {
        switch settings.autoUpdateInstallPolicy {
        case .immediate:
            return "Updates install (and relaunch SwiftMiner) as soon as they finish downloading."
        case .whenIdle:
            return "Updates download silently anytime, then install the moment no miner is actively earning progress. Stalled or errored miners don't delay it — an update may be the fix. Installs within 24 hours regardless."
        case .scheduled:
            return "Updates download silently anytime, but the install and relaunch wait until \(updateHourLabel(settings.autoUpdateInstallHour))."
        }
    }

    private func updateHourLabel(_ hour: Int) -> String {
        let date = Calendar.current.date(from: DateComponents(hour: hour, minute: 0)) ?? Date()
        return date.formatted(date: .omitted, time: .shortened)
    }

    var body: some View {
        Form {
            Section {
                let currentVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"
                let currentBuild = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "unknown"

                Picker(selection: updateChannelBinding) {
                    ForEach(AppUpdater.UpdateChannel.allCases) { channel in
                        Text(channel.label).tag(channel)
                    }
                } label: {
                    SettingsLabel(
                        "Update channel",
                        detail: updater.selectedChannel == .beta
                            ? "You get beta versions, which may be less reliable."
                            : "You get finished releases only."
                    )
                }
                .pickerStyle(.segmented)

                Toggle(isOn: automaticUpdateChecksBinding) {
                    SettingsLabel("Check for updates automatically", detail: "Checks in the background and asks you when an update needs your attention.")
                }
                .disabled(!updater.canCheckForUpdates)

                Toggle(isOn: automaticUpdatesBinding) {
                    SettingsLabel("Install updates automatically", detail: "Downloads and installs updates in the background, unless macOS needs your permission.")
                }
                .disabled(!updater.canCheckForUpdates || !updater.automaticallyChecksForUpdates)

                if updater.automaticallyDownloadsUpdates {
                    Picker(selection: $settings.autoUpdateInstallPolicy) {
                        ForEach(AutoUpdateInstallPolicy.allCases) { policy in
                            Text(policy.label).tag(policy)
                        }
                    } label: {
                        SettingsLabel("Install timing", detail: updateInstallPolicyDescription)
                    }
                    if settings.autoUpdateInstallPolicy == .scheduled {
                        Picker("Install time", selection: $settings.autoUpdateInstallHour) {
                            ForEach(0..<24, id: \.self) { hour in
                                Text(updateHourLabel(hour)).tag(hour)
                            }
                        }
                    }
                }

                Button("Check for Updates\u{2026}") {
                    updater.checkForUpdates()
                }
                .buttonStyle(.bordered)
                .disabled(!updater.canCheckForUpdates)

                VStack(alignment: .leading, spacing: 4) {
                    Text("If automatic updates fail, you can download the latest version manually from:")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    
                    Link("GitHub Releases", destination: URL(string: "https://github.com/johnwatso/SwiftMiner/releases")!)
                        .font(.caption)
                        .underline()
                }
                .padding(.top, 2)

                VStack(alignment: .leading, spacing: 4) {
                    Text("Current version: \(currentVersion)")
                    Text("Build: \(currentBuild)")
                }
                .font(.caption)
                .foregroundStyle(.secondary)

                if !updater.isConfigured {
                    SettingsSecondaryText("Set SUFeedURL and SUPublicEDKey in the app target build settings to enable Sparkle updates.")
                }
            } header: {
                Text("Software Updates")
            }
        }
        .formStyle(.grouped)
    }

    private var updateChannelBinding: Binding<AppUpdater.UpdateChannel> {
        Binding {
            updater.selectedChannel
        } set: { channel in
            updater.setUpdateChannel(channel)
        }
    }

    private var automaticUpdateChecksBinding: Binding<Bool> {
        Binding {
            updater.automaticallyChecksForUpdates
        } set: { isEnabled in
            updater.setAutomaticallyChecksForUpdates(isEnabled)
        }
    }

    private var automaticUpdatesBinding: Binding<Bool> {
        Binding {
            updater.automaticallyDownloadsUpdates
        } set: { isEnabled in
            updater.setAutomaticallyDownloadsUpdates(isEnabled)
        }
    }
}

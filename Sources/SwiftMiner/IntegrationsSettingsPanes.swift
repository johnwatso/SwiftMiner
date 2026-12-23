// Web dashboard and integrations panes of the Settings window.
import SwiftUI
import SwiftMinerCore
import SwiftMinerService
import AppKit
import UniformTypeIdentifiers

// MARK: - Integrations Settings

struct WebDashboardSettingsView: View {
    @Bindable var settings: Settings
    @Environment(NavigationModel.self) private var navigation
    @Environment(\.openURL) private var openURL
    @State private var showingInternetSetup = false
    @State private var showingLocalSetup = false
    @State private var draftLocalUsername = ""
    @State private var draftLocalPassword = ""
    @State private var showLocalPassword = false
    @State private var localAccessErrorMessage: String?
    @State private var isRegisteringTunnel = false
    @State private var tunnelRegistrationMessage: String?
    @State private var tunnelRegistrationSucceeded = false
    @State private var swiftBotTunnelInfo: SwiftBotTunnelInfo?
    @State private var isFetchingTunnelInfo = false
    @State private var showingTwitchOAuthSetup = false
    @State private var draftTwitchClientID = ""
    @State private var draftTwitchClientSecret = ""

    /// The SwiftBot state these panes draw. The screenshot fixture presents it
    /// paired; everywhere else it is the live state.
    private var displayedSwiftBotState: SwiftBotConnectionState {
#if DEBUG
        return MarketingScreenshotFixture.swiftBotState(navigation.swiftBotState)
#else
        return navigation.swiftBotState
#endif
    }

    private var swiftBotIsConnected: Bool {
        settings.swiftBotEnabled && displayedSwiftBotState == .connected
    }

    private var swiftBotUnavailableReason: String {
        switch displayedSwiftBotState {
        case .connected:
            return "SwiftBot is connected"
        case .disconnected:
            return "SwiftBot is offline"
        case .unpaired:
            return "SwiftBot is reachable but not paired"
        case .notConfigured:
            return "SwiftBot has no valid endpoint"
        }
    }

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $settings.webDashboardEnabled) {
                    SettingsLabel("Enable web dashboard", detail: "A browser dashboard for managing miners. Reach it locally with a username and password (below), or set up internet access so users can sign in to manage their own miner. Changes take effect after restarting SwiftMiner.")
                }
            } header: {
                Text("Web Dashboard")
            }

            if settings.webDashboardEnabled {
                localAccessSection
                oauthSections
            }

            #if DEBUG
            // Served by the same local server whether or not the dashboard is on.
            // Release has no such section, so published captures must not show it.
            if !MarketingScreenshotFixture.isEnabled {
                ruruMonitoringSection
            }
            #endif
        }
        .formStyle(.grouped)
        .sheet(isPresented: $showingTwitchOAuthSetup) {
            twitchOAuthSetupSheet
        }
        .sheet(isPresented: $showingInternetSetup) {
            internetAccessSetupSheet
        }
        .sheet(isPresented: $showingLocalSetup) {
            localAccessSetupSheet
        }
        .task(id: settings.swiftBotEnabled) {
            guard settings.swiftBotEnabled else { return }
            await navigation.checkSwiftBotConnection()
            await loadSwiftBotTunnelInfo()
        }
    }

    private var displayedLocalUsername: String {
        #if DEBUG
        if MarketingScreenshotFixture.isEnabled { return MarketingScreenshotFixture.usernames[0] }
        #endif
        return settings.webDashboardLocalUsername
    }

    // MARK: - Ruru Monitoring

    #if DEBUG
    private var ruruMonitoringSection: some View {
        Section {
            Toggle("Share status with Ruru", isOn: Binding(
                get: { settings.ruruStatusExposure != .off },
                // Turning it on starts with the narrower choice.
                set: { settings.ruruStatusExposure = $0 ? .localNetwork : .off }
            ))

            if settings.ruruStatusExposure != .off {
                Picker("Allow from", selection: $settings.ruruStatusExposure) {
                    Text("Local network only").tag(RuruMonitoringStatus.Exposure.localNetwork)
                    Text("Everywhere").tag(RuruMonitoringStatus.Exposure.everywhere)
                }
            }

        } header: {
            Text("Ruru Monitoring")
        } footer: {
            Text(settings.ruruStatusExposure == .everywhere
                ? "Anyone who can reach SwiftMiner, including through your public dashboard address, can read its version, uptime and account counts at /.well-known/ruru. No account names or games are included."
                : settings.ruruStatusExposure == .localNetwork
                    ? "Ruru monitors on your network can read SwiftMiner's version, miner health and account counts at /.well-known/ruru. Requests through the Cloudflare tunnel are refused. No account names or games are included."
                    : "Lets a Ruru monitor show SwiftMiner's version, miner health and account counts from /.well-known/ruru. Off by default; while off, the address answers as if it did not exist.")
        }
    }
    #endif

    // MARK: - Local Access

    private var localAccessSection: some View {
        Section {
            if settings.swiftBotEnabled, let origin = webDashboardOrigin, let url = URL(string: origin) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Label("Local HTTPS via SwiftBot", systemImage: "network")
                        Spacer()
                        Button("Refresh") { Task { await loadSwiftBotTunnelInfo() } }
                            .disabled(!swiftBotIsConnected || isFetchingTunnelInfo)
                            .controlSize(.small)
                    }
                    if swiftBotIsConnected, let address = swiftBotTunnelInfo?.localAddress(for: url) {
                        SettingsSecondaryText("Point \(url.host ?? origin) to \(address) in your home DNS. Use the same secure address at home and away.")
                        Button("Open Dashboard") { openWebpage(origin) }
                            .controlSize(.small)
                    } else {
                        SettingsSecondaryText("If you use your own reverse proxy, forward this address to SwiftMiner on this Mac. Otherwise, register it on the paired SwiftBot tunnel, then turn on Local Network Access and SwiftMiner Dashboard in SwiftBot’s Web Interface settings.")
                    }
                }
            }

            Toggle(isOn: $settings.webDashboardLocalEnabled) {
                SettingsLabel("Allow local sign-in", detail: "Sign in from this Mac or your local network with a username and password. They are never accepted on your public dashboard, so they stay off the internet. The host view shows all miners.")
            }

            if settings.webDashboardLocalEnabled {
                if settings.webDashboardLocalConfigured {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            SettingsStatusLabel("Local sign-in ready", systemImage: "checkmark.circle.fill", tint: .green)
                            Text("Sign in as \(displayedLocalUsername)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Open Webpage") {
                            openWebpage(localTarget)
                        }
                        .controlSize(.small)
                        .help("Open local dashboard")
                        .accessibilityLabel("Open local dashboard")
                        Button("Change Credentials\u{2026}") {
                            openLocalSetup()
                        }
                        .controlSize(.small)
                        .help("Change the local dashboard username or password")
                        .accessibilityLabel("Change local dashboard credentials")
                    }
                } else {
                    Button {
                        openLocalSetup()
                    } label: {
                        Label("Set Username and Password\u{2026}", systemImage: "person.badge.key.fill")
                    }
                    SettingsStatusLabel("Local sign-in is not configured yet.", systemImage: "exclamationmark.triangle.fill", tint: .orange)
                }
            }
        } header: {
            Text("Local Access")
        }
    }

    private var localAccessSetupSheet: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 8) {
                Image(systemName: "person.badge.key.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.tint)
                Text(settings.webDashboardLocalConfigured ? "Change Local Sign-In" : "Set Up Local Sign-In")
                    .font(.headline)
            }

            SettingsSecondaryText("Use these details at the local dashboard sign-in page. Your password stays in Keychain and is never accepted over your public dashboard.")
            if settings.webDashboardLocalConfigured {
                SettingsSecondaryText("Leave New password blank to keep your current password.")
            }

            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Username")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("Username", text: $draftLocalUsername)
                        .textFieldStyle(.roundedBorder)
                        .textContentType(.username)
                }

                VStack(alignment: .leading, spacing: 5) {
                    Text(settings.webDashboardLocalConfigured ? "New password (optional)" : "Password")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    HStack(spacing: 8) {
                        Group {
                            if showLocalPassword {
                                TextField(localPasswordPrompt, text: $draftLocalPassword)
                            } else {
                                SecureField(localPasswordPrompt, text: $draftLocalPassword)
                            }
                        }
                        .textFieldStyle(.roundedBorder)
                        .textContentType(.password)
                        Button {
                            showLocalPassword.toggle()
                        } label: {
                            Image(systemName: showLocalPassword ? "eye.slash" : "eye")
                                .font(.system(size: 12))
                        }
                        .buttonStyle(.borderless)
                        .help(showLocalPassword ? "Hide password" : "Show password")
                        .accessibilityLabel(showLocalPassword ? "Hide password" : "Show password")
                    }
                }
            }
            .padding(14)
            .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: 12))

            if let localAccessErrorMessage {
                Label(localAccessErrorMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) {
                    showingLocalSetup = false
                }
                Button(settings.webDashboardLocalConfigured ? "Save Changes" : "Save Credentials") {
                    saveLocalAccessDetails()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!draftLocalIsValid)
            }
        }
        .padding(24)
        .frame(width: 420)
    }

    private var draftLocalIsValid: Bool {
        let usernameOK = !draftLocalUsername.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let passwordOK = settings.webDashboardLocalConfigured
            ? draftLocalPassword.isEmpty || draftLocalPassword.count >= 6
            : draftLocalPassword.count >= 6
        return usernameOK && passwordOK
    }

    private var localPasswordPrompt: String {
        settings.webDashboardLocalConfigured
            ? "New password (optional, 6+ characters)"
            : "Password (6+ characters)"
    }

    private func openLocalSetup() {
        draftLocalUsername = settings.webDashboardLocalUsername
        // Never show or require the saved password to make a small change.
        draftLocalPassword = ""
        showLocalPassword = false
        localAccessErrorMessage = nil
        showingLocalSetup = true
    }

    private func saveLocalAccessDetails() {
        let username = draftLocalUsername.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            if draftLocalPassword.isEmpty {
                if username != settings.webDashboardLocalUsername {
                    guard let savedPassword = settings.webDashboardLocalPassword(), !savedPassword.isEmpty else {
                        localAccessErrorMessage = "Enter a new password to change the username."
                        return
                    }
                    try settings.saveWebDashboardLocalPassword(savedPassword, username: username)
                }
            } else {
                try settings.saveWebDashboardLocalPassword(draftLocalPassword, username: username)
                settings.webDashboardLocalPasswordHash = WebSecurity.hashLocalPassword(draftLocalPassword)
            }
            settings.webDashboardLocalUsername = username
            draftLocalPassword = ""
            localAccessErrorMessage = nil
            showingLocalSetup = false
        } catch {
            localAccessErrorMessage = error.localizedDescription
        }
    }

    // MARK: - OAuth (internet access)

    @ViewBuilder private var oauthSections: some View {
        Section {
            if let origin = webDashboardOrigin {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        SettingsStatusLabel(
                            swiftBotIsConnected || !settings.swiftBotEnabled
                                ? "Internet access configured"
                                : "Internet access configured, but \(swiftBotUnavailableReason)",
                            systemImage: swiftBotIsConnected || !settings.swiftBotEnabled
                                ? "checkmark.circle.fill"
                                : "exclamationmark.triangle.fill",
                            tint: swiftBotIsConnected || !settings.swiftBotEnabled ? .green : .orange
                        )
                        // At-a-glance: just the domain in the UI font. The full
                        // copy-exact URL (mono) lives in the setup sheet.
                        Text(Settings.normalizedWebDashboardURL(from: settings.webDashboardBaseURL)?.host ?? origin)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer()
                    Button("Open Webpage") {
                        openWebpage(origin)
                    }
                        .controlSize(.small)
                        .help("Open web dashboard")
                        .accessibilityLabel("Open web dashboard")
                        .disabled(settings.swiftBotEnabled && !swiftBotIsConnected)
                    Button("Change\u{2026}") {
                        showingInternetSetup = true
                    }
                    .controlSize(.small)
                    .help("Change internet access settings")
                    .accessibilityLabel("Change internet access settings")
                }
            } else {
                Button {
                    showingInternetSetup = true
                } label: {
                    Label("Set Up Internet Access\u{2026}", systemImage: "globe")
                }
                SettingsStatusLabel("Internet access is not configured yet.", systemImage: "exclamationmark.triangle.fill", tint: .orange)
            }
        } header: {
            Text("Internet Access")
        } footer: {
            Text("Use SwiftBot's existing Cloudflare tunnel or configure your own tunnel for the dashboard's public address. SwiftMiner doesn't run its own tunnel.")
        }
        .task { await loadSwiftBotTunnelInfo() }
        .onChange(of: settings.webDashboardSubdomain) { _, _ in syncComposedBaseURL() }

        Section {
            Toggle(isOn: $settings.webDashboardTwitchOAuthEnabled) {
                SettingsLabel("Allow Twitch OAuth sign-in", detail: "Lets users sign in with Twitch to reach their own miner over the web. You need an application registered at dev.twitch.tv/console with your dashboard's redirect URL.")
            }

            if settings.webDashboardTwitchOAuthEnabled {
                if settings.webDashboardTwitchConfigured {
                    HStack {
                        SettingsStatusLabel("Twitch sign-in configured", systemImage: "checkmark.circle.fill", tint: .green)
                        Spacer()
                        Button("Change\u{2026}") {
                            openTwitchOAuthSetup()
                        }
                        .controlSize(.small)
                        .help("Replace Twitch OAuth details")
                        .accessibilityLabel("Replace Twitch OAuth details")
                    }
                } else {
                    Button {
                        openTwitchOAuthSetup()
                    } label: {
                        Label("Set Up Twitch OAuth\u{2026}", systemImage: "key.fill")
                    }
                    SettingsStatusLabel("Twitch sign-in is not configured yet.", systemImage: "exclamationmark.triangle.fill", tint: .orange)
                }

                if let redirect = webRedirectURL {
                    copyableValueRow(label: "Redirect URL", value: redirect)
                } else {
                    SettingsSecondaryText("Set up internet access to get your redirect URL.")
                }
            } else {
                Label("Twitch OAuth is off. Saved details will be kept.", systemImage: "pause.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } header: {
            HStack(spacing: 6) {
                TwitchLogo()
                    .frame(width: 13, height: 14)
                    .accessibilityHidden(true)
                Text("Twitch Sign-In")
            }
        }

        Section {
            Toggle(isOn: $settings.webDashboardDiscordOAuthEnabled) {
                SettingsLabel("Allow Discord OAuth sign-in", detail: "Discord OAuth is completed by your paired SwiftBot, which verifies server membership before returning to the dashboard. No Discord application credentials are stored in SwiftMiner.")
            }

            if settings.webDashboardDiscordOAuthEnabled {
                if settings.webDashboardDiscordOAuthConfigured, swiftBotIsConnected {
                    SettingsStatusLabel("Discord sign-in is available through SwiftBot", systemImage: "checkmark.circle.fill", tint: .green)
                } else if settings.webDashboardDiscordOAuthConfigured {
                    SettingsStatusLabel("Discord sign-in is unavailable — \(swiftBotUnavailableReason).", systemImage: "exclamationmark.triangle.fill", tint: .orange)
                } else {
                    SettingsStatusLabel("Pair SwiftBot and finish Internet Access setup to use Discord sign-in.", systemImage: "exclamationmark.triangle.fill", tint: .orange)
                }
            } else {
                Label("Discord OAuth is off.", systemImage: "pause.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } header: {
            HStack(spacing: 6) {
                DiscordLogo()
                    .frame(width: 15, height: 15)
                    .accessibilityHidden(true)
                Text("Discord Sign-In")
            }
        }

    }

    private var internetAccessSetupSheet: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 8) {
                Image(systemName: "globe")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.tint)
                Text(webDashboardOrigin == nil ? "Set Up Internet Access" : "Internet Access")
                    .font(.headline)
            }

            SettingsSecondaryText(settings.swiftBotEnabled
                ? "Pick the public address for your dashboard. SwiftBot carries it on its Cloudflare tunnel — one click registers the route and DNS for you."
                : "Enter the public address for your dashboard and route your tunnel to the local target below. Configure Twitch sign-in to let users access their own miner over the internet.")

            if settings.swiftBotEnabled {
                if let info = swiftBotTunnelInfo, !info.domain.isEmpty {
                    // Domain comes from SwiftBot — the user only picks a subdomain.
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Subdomain")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        HStack(spacing: 4) {
                            TextField("swiftminer", text: $settings.webDashboardSubdomain)
                                .textFieldStyle(.roundedBorder)
                                .frame(maxWidth: 160)
                            Text(".\(info.domain)")
                                .font(.system(size: 13, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        SettingsSecondaryText("Your dashboard will be at https://\(composedHostname(domain: info.domain) ?? "…").")
                    }

                    if !info.internetAccessEnabled {
                        SettingsStatusLabel("SwiftBot's Internet Access isn't set up yet — finish that in SwiftBot first.", systemImage: "exclamationmark.triangle.fill", tint: .orange)
                    }
                } else {
                    HStack(spacing: 8) {
                        if isFetchingTunnelInfo {
                            ProgressView().controlSize(.mini)
                            Text("Asking SwiftBot for your domain…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            SettingsStatusLabel("Couldn't get the domain from SwiftBot (is it running and up to date?).", systemImage: "exclamationmark.triangle.fill", tint: .orange)
                            Button("Retry") { Task { await loadSwiftBotTunnelInfo() } }
                                .controlSize(.small)
                        }
                        Spacer()
                    }
                    TextField("Public URL", text: $settings.webDashboardBaseURL, prompt: Text("https://swiftminer.example.com"))
                        .textFieldStyle(.roundedBorder)
                        .textContentType(.URL)
                }

                Button {
                    registerTunnelHostname()
                } label: {
                    if isRegisteringTunnel {
                        ProgressView().controlSize(.mini)
                    } else {
                        Label("Register on SwiftBot's tunnel", systemImage: "antenna.radiowaves.left.and.right")
                    }
                }
                .disabled(isRegisteringTunnel || webDashboardOrigin == nil)
                if let tunnelRegistrationMessage {
                    SettingsStatusLabel(
                        tunnelRegistrationMessage,
                        systemImage: tunnelRegistrationSucceeded ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
                        tint: tunnelRegistrationSucceeded ? .green : .orange
                    )
                }
            } else {
                TextField("Public URL", text: $settings.webDashboardBaseURL, prompt: Text("https://swiftminer.example.com"))
                    .textFieldStyle(.roundedBorder)
                    .textContentType(.URL)
                copyableValueRow(label: "Local target", value: localTarget)
                SettingsSecondaryText("Add the address above as a public hostname on your Cloudflare tunnel, routed to this local target — or enable the Discord integration to register it through SwiftBot automatically.")
            }

            HStack {
                Spacer()
                Button("Done") {
                    showingInternetSetup = false
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 420)
        .task { await loadSwiftBotTunnelInfo() }
    }

    private var twitchOAuthSetupSheet: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 8) {
                TwitchLogo()
                    .frame(width: 18, height: 20)
                    .accessibilityHidden(true)
                Text(settings.webDashboardTwitchConfigured ? "Replace Twitch OAuth Details" : "Set Up Twitch OAuth")
                    .font(.headline)
            }

            SettingsSecondaryText("Enter the client ID and client secret from your Twitch application. These are used only for web dashboard sign-in.")

            // Labelled fields rather than a grouped Form: a Form in a sheet
            // has no intrinsic height and collapsed to one visible row,
            // hiding the secret field and leaving Save disabled.
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Client ID")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField("Client ID", text: $draftTwitchClientID)
                        .textFieldStyle(.roundedBorder)
                        .textContentType(.username)
                }

                VStack(alignment: .leading, spacing: 5) {
                    Text("Client Secret")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    SecureField("Client Secret", text: $draftTwitchClientSecret)
                        .textFieldStyle(.roundedBorder)
                        .textContentType(.password)
                }
            }
            .padding(14)
            .background(.fill.quaternary, in: RoundedRectangle(cornerRadius: 12))

            if let redirect = webRedirectURL {
                copyableValueRow(label: "Redirect URL", value: redirect)
                SettingsSecondaryText("Register this exact URL under OAuth Redirect URLs in your Twitch application.")
            }

            HStack {
                Spacer()
                Button("Cancel", role: .cancel) {
                    showingTwitchOAuthSetup = false
                }
                Button("Save") {
                    saveTwitchOAuthDetails()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!draftTwitchOAuthIsValid)
            }
        }
        .padding(24)
        .frame(width: 420)
    }

    private var draftTwitchOAuthIsValid: Bool {
        !draftTwitchClientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !draftTwitchClientSecret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func openTwitchOAuthSetup() {
        draftTwitchClientID = settings.webDashboardTwitchClientID
        draftTwitchClientSecret = settings.webDashboardTwitchClientSecret
        showingTwitchOAuthSetup = true
    }

    private func saveTwitchOAuthDetails() {
        settings.webDashboardTwitchClientID = draftTwitchClientID.trimmingCharacters(in: .whitespacesAndNewlines)
        settings.webDashboardTwitchClientSecret = draftTwitchClientSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        draftTwitchClientID = ""
        draftTwitchClientSecret = ""
        showingTwitchOAuthSetup = false
    }

    /// Trailing-slash-normalised public origin, or nil if empty/invalid.
    /// Lenient: a bare hostname is treated as https.
    private var webDashboardOrigin: String? {
        guard let url = Settings.normalizedWebDashboardURL(from: settings.webDashboardBaseURL) else { return nil }
        var s = url.absoluteString
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }

    private var webRedirectURL: String? {
        webDashboardOrigin.map { $0 + "/oauth/callback" }
    }

    /// The local address a tunnel should route the subdomain to.
    private var localTarget: String {
        let port = URL(string: settings.swiftMinerAPIEndpoint)?.port ?? 8080
        return "http://localhost:\(port)"
    }

    private func openWebpage(_ value: String) {
        guard let url = Settings.normalizedWebDashboardURL(from: value) else { return }
        openURL(url)
    }

    /// Subdomain restricted to DNS-label characters, or nil if unusable.
    private var sanitizedSubdomain: String? {
        let cleaned = settings.webDashboardSubdomain
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .filter { $0.isLetter || $0.isNumber || $0 == "-" }
        return cleaned.isEmpty ? nil : cleaned
    }

    private func composedHostname(domain: String) -> String? {
        guard let sub = sanitizedSubdomain else { return nil }
        return "\(sub).\(domain)"
    }

    /// Writes the composed https URL into `webDashboardBaseURL`, which stays the
    /// single source of truth for the redirect URL, the server config, and the
    /// tunnel registration call.
    private func syncComposedBaseURL() {
        guard let info = swiftBotTunnelInfo, !info.domain.isEmpty,
              let hostname = composedHostname(domain: info.domain) else { return }
        settings.webDashboardBaseURL = "https://\(hostname)"
    }

    private func loadSwiftBotTunnelInfo() async {
        guard settings.swiftBotEnabled, swiftBotIsConnected, !isFetchingTunnelInfo else { return }
        isFetchingTunnelInfo = true
        swiftBotTunnelInfo = await navigation.fetchSwiftBotTunnelInfo()
        isFetchingTunnelInfo = false
        if let host = swiftBotTunnelInfo?.swiftBotHostname, !host.isEmpty {
            // Cached so Discord-via-SwiftBot sign-in works from next launch.
            settings.webDashboardSwiftBotHostname = host
        }
        syncComposedBaseURL()
    }

    private func registerTunnelHostname() {
        isRegisteringTunnel = true
        tunnelRegistrationMessage = nil
        Task {
            let result = await navigation.registerWebDashboardHostnameWithSwiftBot()
            switch result {
            case .success(let publicURL):
                tunnelRegistrationSucceeded = true
                tunnelRegistrationMessage = "Registered — dashboard reachable at \(publicURL)"
            case .failure(let message):
                tunnelRegistrationSucceeded = false
                tunnelRegistrationMessage = message
            }
            isRegisteringTunnel = false
        }
    }

    /// A monospaced, selectable value with a copy button — used for the local
    /// target and the OAuth redirect URL.
    private func copyableValueRow(label: String, value: String) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(label)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                Text(value)
                    .font(.system(size: 12, design: .monospaced))
                    .textSelection(.enabled)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 8)
            CompactIconButton(title: "Copy \(label)", systemImage: "doc.on.doc", font: .system(size: 12), style: .tint) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(value, forType: .string)
            }
        }
    }
}

/// The Twitch wordmark glyph, drawn from its 24×24 SVG path so no image asset
/// is needed. Even-odd fill cuts out the screen and leaves the two purple eyes.
struct TwitchLogo: View {
    var color = Color(red: 0.5686, green: 0.2745, blue: 1.0) // #9146FF

    var body: some View {
        TwitchGlyphShape()
            .fill(color, style: FillStyle(eoFill: true))
    }
}

/// Discord's official mark, packaged with the app as an SVG rather than
/// approximated with an SF Symbol.
struct DiscordLogo: View {
    private static let officialMark = Bundle.main
        .url(forResource: "DiscordMarkOfficial", withExtension: "svg")
        .flatMap(NSImage.init(contentsOf:))

    private let discordBlurple = Color(red: 0.345, green: 0.396, blue: 0.949)

    var body: some View {
        if let officialMark = Self.officialMark {
            Image(nsImage: officialMark)
                .resizable()
                .renderingMode(.template)
                .foregroundStyle(discordBlurple)
                .scaledToFit()
        }
    }
}

struct TwitchGlyphShape: Shape {
    func path(in rect: CGRect) -> Path {
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: rect.minX + x / 24 * rect.width,
                    y: rect.minY + y / 24 * rect.height)
        }
        let w = rect.width / 24, h = rect.height / 24
        var path = Path()
        // Body
        path.move(to: p(6, 0))
        path.addLine(to: p(1.714, 4.286))
        path.addLine(to: p(1.714, 19.714))
        path.addLine(to: p(6.857, 19.714))
        path.addLine(to: p(6.857, 24))
        path.addLine(to: p(11.143, 19.714))
        path.addLine(to: p(14.571, 19.714))
        path.addLine(to: p(22.286, 12))
        path.addLine(to: p(22.286, 0))
        path.closeSubpath()
        // Inner screen (hole)
        path.move(to: p(20.571, 11.143))
        path.addLine(to: p(17.143, 14.571))
        path.addLine(to: p(13.714, 14.571))
        path.addLine(to: p(10.714, 17.571))
        path.addLine(to: p(10.714, 14.571))
        path.addLine(to: p(6.857, 14.571))
        path.addLine(to: p(6.857, 1.714))
        path.addLine(to: p(20.571, 1.714))
        path.closeSubpath()
        // Eyes
        path.addRect(CGRect(origin: p(11.571, 4.714), size: CGSize(width: 1.715 * w, height: 5.143 * h)))
        path.addRect(CGRect(origin: p(16.286, 4.714), size: CGSize(width: 1.714 * w, height: 5.143 * h)))
        return path
    }
}

struct SwiftBotIcon: View {
    @Environment(\.colorScheme) private var colorScheme

    static func image(for scheme: ColorScheme) -> NSImage? {
        NSImage(named: scheme == .dark ? "swiftbot-icon-dark" : "swiftbot-icon-light")
    }

    var body: some View {
        Group {
            if let image = Self.image(for: colorScheme) {
                Image(nsImage: image).renderingMode(.original).resizable()
            } else {
                Image(systemName: "app.connected.to.app.below.fill").resizable()
            }
        }
        .scaledToFit()
        .accessibilityHidden(true)
    }
}

struct SwiftBotIntegrationStatus {
    let title: String
    let symbol: String
    let color: Color
    /// SwiftBot answered, or was never set up, and has yet to be paired.
    let needsPairing: Bool
    /// SwiftBot didn't answer. That says nothing about pairing, so it asks for SwiftBot to
    /// be opened; if it turns out to be unpaired, `needsPairing` follows.
    let isOffline: Bool

    init(enabled: Bool, connection: SwiftBotConnectionState) {
        needsPairing = enabled && (connection == .unpaired || connection == .notConfigured)
        isOffline = enabled && connection == .disconnected
        guard enabled else {
            (title, symbol, color) = ("Off", "minus.circle", .secondary)
            return
        }
        switch connection {
        case .connected:
            (title, symbol, color) = ("Connected", "checkmark.circle.fill", .green)
        case .notConfigured:
            (title, symbol, color) = ("Set Up", "plus.circle", .accentColor)
        case .disconnected:
            (title, symbol, color) = ("Offline", "exclamationmark.triangle.fill", .orange)
        case .unpaired:
            (title, symbol, color) = ("Pairing Required", "link", .accentColor)
        }
    }
}

struct IntegrationsSettingsView: View {
    @Bindable var settings: Settings
    @Environment(NavigationModel.self) private var navigation
    @State private var showingSwiftBotSettings = false
    @State private var isHovering = false
    @State private var isTestingConnection = false
    @State private var isReconnecting = false
    @State private var testedConnection: SwiftBotConnectionState?
    @State private var pairingActionStatus: PairingActionStatus?
    @State private var debugTargetSelection: String?
    @State private var debugDiscordUsers: [SwiftBotDiscordUser] = []
    @State private var isLoadingDebugUsers = false
    @State private var showCustomNotificationSettings = false
    @State private var forceCustomNotificationPreset = false

    private let defaultSwiftBotEndpoint = "http://localhost:38888"

    var body: some View {
        Form {
            Section {
                swiftBotRow
                // Keep the action visible when SwiftBot opens this tab via swiftminer://pair.
                if status.needsPairing {
                    pairingRow
                } else if status.isOffline {
                    offlineRow
                }
            } header: {
                Text("Companion Apps")
            } footer: {
                if !settings.swiftBotEnabled {
                    Text("Select SwiftBot to enable Discord integration and pair the apps on this Mac.")
                }
            }

            if settings.swiftBotEnabled {
                notificationPresetSection

                if showCustomNotificationSettings || dmNotificationPreset == .custom {
                    importantSection

                    activitySection
                }

#if DEBUG
                // Release has no such section, so published captures must not show it.
                if !MarketingScreenshotFixture.isEnabled {
                    dmDebugSection
                }
#endif
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $showingSwiftBotSettings) {
            swiftBotSettings
        }
        .onChange(of: settings.webDashboardBaseURL) { _, _ in
            // DM deep links are built from this URL, so they have to follow it.
            navigation.refreshDMPortalBase()
        }
    }

    private var status: SwiftBotIntegrationStatus {
        SwiftBotIntegrationStatus(enabled: settings.swiftBotEnabled, connection: displayedSwiftBotState)
    }

    private var swiftBotRow: some View {
        Button {
            testedConnection = nil
            showingSwiftBotSettings = true
        } label: {
            HStack(spacing: 14) {
                SwiftBotIcon().frame(width: 36, height: 36)
                VStack(alignment: .leading, spacing: 3) {
                    Text("SwiftBot").font(.body.weight(.medium))
                    Text("Send account and mining updates via Discord.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                statusLabel
                Image(systemName: "chevron.right")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(isHovering ? .secondary : .tertiary)
            }
            .frame(minHeight: 40)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .listRowBackground(Color.primary.opacity(isHovering ? 0.05 : 0))
        .accessibilityLabel("SwiftBot")
        .accessibilityValue(status.title)
        .accessibilityHint("Opens SwiftBot settings")
    }

    private var statusLabel: some View {
        HStack(spacing: 6) {
            Image(systemName: status.symbol)
                .font(.caption)
                .foregroundStyle(status.color)
                .accessibilityHidden(true)
            Text(status.title)
                .font(.callout)
                .foregroundStyle(status.needsPairing || status.isOffline ? .primary : .secondary)
        }
        .fixedSize()
    }

    private var swiftBotSettings: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                SwiftBotIcon().frame(width: 44, height: 44)
                VStack(alignment: .leading, spacing: 4) {
                    Text("SwiftBot")
                        .font(.title2.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                    Text("Link Discord accounts and send direct messages about account recovery, drop claims and campaigns.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(20)
            Divider()
            Form {
                Section {
                    Toggle("Enable Discord integration", isOn: $settings.swiftBotEnabled)
                    if settings.swiftBotEnabled {
                        HStack {
                            statusLabel
                            Spacer()
                            if isTestingConnection {
                                ProgressView().controlSize(.small)
                            }
                            Button("Check Connection") {
                                isTestingConnection = true
                                testedConnection = nil
                                Task {
                                    await navigation.checkSwiftBotConnection()
                                    testedConnection = navigation.swiftBotState
                                    isTestingConnection = false
                                }
                            }
                            .disabled(isTestingConnection)
                        }
                        if status.needsPairing {
                            pairingRow
                        } else if status.isOffline {
                            offlineRow
                        }
                    }
                } footer: {
                    if settings.swiftBotEnabled, let testedConnection, testedConnection == displayedSwiftBotState {
                        Text(connectionTestDescription(for: testedConnection))
                    }
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .toggleStyle(.switch)
            .onChange(of: settings.swiftBotEnabled) { _, _ in testedConnection = nil }
            Divider()
            HStack {
                Spacer()
                Button("Done") { showingSwiftBotSettings = false }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
        }
        .frame(width: 540, height: settings.swiftBotEnabled ? 360 : 240)
    }

    private var offlineRow: some View {
        HStack(spacing: 12) {
            Text(swiftBotAppURL == nil
                 ? "SwiftBot isn't responding. Open it on this Mac, then check again."
                 : "SwiftBot isn't responding. Open it on this Mac to reconnect.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if isReconnecting {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Connecting to SwiftBot")
            }
            Button(swiftBotAppURL == nil ? "Check Again" : "Open SwiftBot") {
                Task { await reconnectToSwiftBot() }
            }
            .disabled(isReconnecting)
            .fixedSize()
        }
    }

    /// Where SwiftBot is installed, found through the link type pairing already uses.
    private var swiftBotAppURL: URL? {
        URL(string: "swiftbot://").flatMap { NSWorkspace.shared.urlForApplication(toOpen: $0) }
    }

    /// Opens SwiftBot if it is installed, then checks until it answers or 15 seconds pass.
    private func reconnectToSwiftBot() async {
        isReconnecting = true
        defer { isReconnecting = false }

        guard let appURL = swiftBotAppURL else {
            await navigation.checkSwiftBotConnection()
            return
        }

        _ = try? await NSWorkspace.shared.openApplication(at: appURL, configuration: .init())
        for _ in 0..<15 {
            await navigation.checkSwiftBotConnection()
            guard navigation.swiftBotState == .disconnected else { return }
            try? await Task.sleep(for: .seconds(1))
        }
    }

    private var pairingRow: some View {
        HStack(spacing: 12) {
            Text(pairingHelperText)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button(action: pairWithSwiftBot) {
                Label(pairingButtonTitle, systemImage: pairingActionStatus == nil ? "link" : "checkmark.circle.fill")
            }
            .buttonStyle(.borderedProminent)
            .fixedSize()
        }
    }

    private enum PairingActionStatus {
        case opened
        case copied
    }

    private var pairingButtonTitle: String {
        switch pairingActionStatus {
        case .opened: return "Opened SwiftBot"
        case .copied: return "Copied Pairing Link"
        case nil: return "Pair with SwiftBot"
        }
    }

    private var pairingHelperText: String {
        switch pairingActionStatus {
        case .opened:
            return "SwiftBot should finish pairing automatically."
        case .copied:
            return "Paste the copied link in SwiftBot within 60 seconds."
        case nil:
            return "Open SwiftBot to finish pairing on this Mac."
        }
    }

    /// The SwiftBot state these panes draw. The screenshot fixture presents it
    /// paired; everywhere else it is the live state.
    private var displayedSwiftBotState: SwiftBotConnectionState {
#if DEBUG
        return MarketingScreenshotFixture.swiftBotState(navigation.swiftBotState)
#else
        return navigation.swiftBotState
#endif
    }

    // MARK: - Pairing

    private func pairWithSwiftBot() {
        settings.ensureSwiftBotSecrets()
        let swiftBotEndpoint = normalizedValue(settings.swiftBotEndpoint) ?? defaultSwiftBotEndpoint
        let swiftBotWebhookURL = normalizedValue(settings.swiftBotWebhookURL)
            ?? swiftBotEndpoint.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/webhooks/swiftminer/events"
        let swiftMinerEndpoint = normalizedValue(settings.swiftMinerAPIEndpoint) ?? "http://127.0.0.1:8080"

        if settings.swiftBotEndpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            settings.swiftBotEndpoint = swiftBotEndpoint
            Task { await navigation.updateSwiftBotEndpoint(swiftBotEndpoint) }
        }
        if settings.swiftBotWebhookURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            settings.swiftBotWebhookURL = swiftBotWebhookURL
            Task { await navigation.updateSwiftBotWebhookConfig() }
        }
        if settings.swiftMinerAPIEndpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            settings.swiftMinerAPIEndpoint = swiftMinerEndpoint
        }

        let bundle: [String: Any] = [
            "version": 1,
            "endpoint": swiftMinerEndpoint,
            "swiftMinerEndpoint": swiftMinerEndpoint,
            "swiftBotEndpoint": swiftBotEndpoint,
            "apiKey": settings.swiftMinerAPIKey,
            "hmacSecret": settings.swiftBotHmacSecret,
            "webhookHint": swiftBotWebhookURL
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: bundle, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8) else { return }
        let payload = Data(json.utf8).base64EncodedString()

        var components = URLComponents()
        components.scheme = "swiftbot"
        components.host = "swiftminer-pair"
        components.queryItems = [URLQueryItem(name: "b", value: payload)]
        guard let url = components.url else { return }

        let opened = NSWorkspace.shared.open(url)
        if !opened {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            let item = NSPasteboardItem()
            item.setString(url.absoluteString, forType: .string)
            item.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
            item.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
            pasteboard.writeObjects([item])
            let copiedString = url.absoluteString
            Task {
                try? await Task.sleep(for: .seconds(60))
                await MainActor.run {
                    if NSPasteboard.general.string(forType: .string) == copiedString {
                        NSPasteboard.general.clearContents()
                    }
                }
            }
        }
        pairingActionStatus = opened ? .opened : .copied
        Task {
            try? await Task.sleep(for: .seconds(2))
            await MainActor.run {
                pairingActionStatus = nil
            }
        }
    }

    private func normalizedValue(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    // MARK: - Connection Status

    private func connectionTestDescription(for state: SwiftBotConnectionState) -> String {
        switch state {
        case .connected:
            return "SwiftBot replied."
        case .disconnected:
            let endpoint = normalizedValue(settings.swiftBotEndpoint) ?? defaultSwiftBotEndpoint
            return "SwiftBot is not listening at \(endpoint)."
        case .notConfigured:
            return "No valid localhost endpoint is configured."
        case .unpaired:
            return "SwiftBot is running. Choose Pair with SwiftBot to connect."
        }
    }

    // MARK: - Notification Presets

    private enum DMNotificationPreset: String, CaseIterable, Identifiable {
        case essential
        case balanced
        case everything
        case custom

        var id: String { rawValue }

        var label: String {
            switch self {
            case .essential: return "Essential"
            case .balanced: return "Balanced"
            case .everything: return "Everything"
            case .custom: return "Custom"
            }
        }

        var detail: String {
            switch self {
            case .essential:
                return "Only account recovery, linking, and action-required DMs."
            case .balanced:
                return "Essential DMs, plus campaign completion and reconnection updates."
            case .everything:
                return "All available Discord DMs, including new campaign announcements."
            case .custom:
                return "Choose exactly which Discord DMs SwiftMiner sends."
            }
        }
    }

    private var notificationPresetSection: some View {
        Section {
            Picker(selection: dmNotificationPresetBinding) {
                ForEach(DMNotificationPreset.allCases) { preset in
                    Text(preset.label).tag(preset)
                }
            } label: {
                SettingsLabel("Discord notifications", detail: dmNotificationPreset.detail)
            }
        } header: {
            Text("Notifications")
        } footer: {
            Text("SwiftBot always sends welcome messages and instructions for linking or reconnecting accounts.")
        }
    }

    private var dmNotificationPresetBinding: Binding<DMNotificationPreset> {
        Binding {
            dmNotificationPreset
        } set: { preset in
            if preset == .custom {
                forceCustomNotificationPreset = true
                showCustomNotificationSettings = true
            } else {
                forceCustomNotificationPreset = false
                showCustomNotificationSettings = false
                applyNotificationPreset(preset)
            }
        }
    }

    private var dmNotificationPreset: DMNotificationPreset {
        if forceCustomNotificationPreset {
            return .custom
        }

        let importantOn = settings.dmConnectionExpiredEnabled
            && settings.dmLinkRequiredEnabled
            && settings.dmAccountActionRequiredEnabled
        let importantOnly = importantOn
            && !settings.dmCampaignCompletedEnabled
            && !settings.dmCampaignDetectedEnabled
            && !settings.dmWelcomeBackEnabled
        let balanced = importantOn
            && settings.dmCampaignCompletedEnabled
            && !settings.dmCampaignDetectedEnabled
            && settings.dmWelcomeBackEnabled
        let everything = importantOn
            && settings.dmCampaignCompletedEnabled
            && settings.dmCampaignDetectedEnabled
            && settings.dmWelcomeBackEnabled

        if everything { return .everything }
        if balanced { return .balanced }
        if importantOnly { return .essential }
        return .custom
    }

    private func applyNotificationPreset(_ preset: DMNotificationPreset) {
        settings.dmConnectionExpiredEnabled = true
        settings.dmLinkRequiredEnabled = true
        settings.dmAccountActionRequiredEnabled = true

        switch preset {
        case .essential:
            settings.dmCampaignCompletedEnabled = false
            settings.dmCampaignDetectedEnabled = false
            settings.dmWelcomeBackEnabled = false
        case .balanced:
            settings.dmCampaignCompletedEnabled = true
            settings.dmCampaignDetectedEnabled = false
            settings.dmWelcomeBackEnabled = true
        case .everything:
            settings.dmCampaignCompletedEnabled = true
            settings.dmCampaignDetectedEnabled = true
            settings.dmWelcomeBackEnabled = true
        case .custom:
            break
        }
    }

    // MARK: - Important Notifications

    private var importantSection: some View {
        Section {
            VStack(alignment: .leading, spacing: 4) {
                notificationToggleRow(
                    title: "Twitch reconnect needed",
                    description: "Sent when a Twitch login session expires and needs reconnecting.",
                    isOn: $settings.dmConnectionExpiredEnabled
                )

                Divider().padding(.vertical, 2)

                notificationToggleRow(
                    title: "Game account link needed",
                    description: "Sent when you prioritised a game but haven't linked the required account.",
                    isOn: $settings.dmLinkRequiredEnabled
                )

                Divider().padding(.vertical, 2)

                notificationToggleRow(
                    title: "Something needs attention",
                    description: "Sent when a miner encounters an issue that needs a manual look.",
                    isOn: $settings.dmAccountActionRequiredEnabled
                )
            }
        } header: {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.shield")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
                Text("Important")
                    .font(.subheadline.weight(.semibold))
            }
        } footer: {
            Text("These notifications relate to account recovery and linking. They are recommended to stay on.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Activity Notifications

    private var activitySection: some View {
        Section {
            VStack(alignment: .leading, spacing: 4) {
                notificationToggleRow(
                    title: "Campaign complete",
                    description: "Sent when all Drops in a campaign have been claimed.",
                    isOn: $settings.dmCampaignCompletedEnabled,
                    previewType: .campaignCompleted
                )

                Divider().padding(.vertical, 2)

                notificationToggleRow(
                    title: "New Drops campaign",
                    description: "Sent when a new campaign starts for a game you follow.",
                    isOn: $settings.dmCampaignDetectedEnabled,
                    previewType: .campaignDetected
                )

                Divider().padding(.vertical, 2)

                notificationToggleRow(
                    title: "Connection restored",
                    description: "Sent when SwiftMiner detects a miner has come back online.",
                    isOn: $settings.dmWelcomeBackEnabled,
                    previewType: .welcomeBack
                )
            }
        } header: {
            HStack(spacing: 6) {
                Image(systemName: "bell")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text("Activity")
                    .font(.subheadline.weight(.semibold))
            }
        } footer: {
            Text("These are informational updates about mining progress. Turn on the ones you find useful.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Notification Toggle Row

    private func notificationToggleRow(
        title: String,
        description: String,
        isOn: Binding<Bool>,
        previewType: SwiftBotDMMessageType? = nil
    ) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                Text(description)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            Spacer(minLength: 8)

#if DEBUG
            if let previewType, !MarketingScreenshotFixture.isEnabled {
                Button {
                    Task { await sendPreview(type: previewType) }
                } label: {
                    Image(systemName: "play.circle")
                        .font(.system(size: 16))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Preview this message")
                .disabled(debugTargetId == nil)
            }
#endif

            Toggle(title, isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
        }
        .padding(.vertical, 4)
    }

    // MARK: - Preview

#if DEBUG
    private func sendPreview(type: SwiftBotDMMessageType) async {
        guard let discordId = debugTargetId else { return }
        _ = await navigation.swiftBotConnectionService.sendDebugDM(to: discordId, request: debugDMRequest(for: type))
    }
#endif

    private var firstLinkedDiscordId: String? {
        navigation.minerManager.miners.compactMap(\.ownerDiscordId).first
    }

    /// Discord ID used for debug previews — picker selection takes precedence
    /// when set, otherwise we fall back to the first linked miner's Discord ID.
    private var debugTargetId: String? {
        debugTargetSelection ?? firstLinkedDiscordId
    }

    private func displayName(for discordId: String) -> String {
        debugDiscordUsers.first(where: { $0.id == discordId })?.displayName.nilIfBlank
            ?? debugDiscordUsers.first(where: { $0.id == discordId })?.username?.nilIfBlank
            ?? navigation.minerManager.miners.first(where: { $0.ownerDiscordId == discordId })?.username
            ?? "Linked Discord user"
    }

#if DEBUG
    // MARK: - DM Debug

    private var dmDebugSection: some View {
        Section {
            DisclosureGroup("Test Discord Messages") {
                debugControls
                    .task { await loadDebugDiscordUsers() }
            }
        } header: {
            Text("Debug")
        }
    }

    private var debugControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("Target")
                    .font(.callout)

                Picker("", selection: debugTargetBinding) {
                    if debugTargetCandidates.isEmpty {
                        Text("No linked Discord users").tag(String?.none)
                    } else {
                        ForEach(debugTargetCandidates, id: \.id) { user in
                            Text(user.displayName).tag(Optional(user.id))
                        }
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .disabled(debugTargetCandidates.isEmpty)

                Button {
                    Task { await loadDebugDiscordUsers() }
                } label: {
                    if isLoadingDebugUsers {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.borderless)
                .controlSize(.mini)
                .disabled(isLoadingDebugUsers)
                .help("Refresh Discord user list from SwiftBot")

                Spacer()
            }

            HStack(spacing: 10) {
                Button {
                    Task { await sendAllDebugDMs() }
                } label: {
                    Label("Send All Test DMs", systemImage: "text.bubble")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(debugTargetId == nil)

                if let id = debugTargetId {
                    SettingsSecondaryText("Sending to \(displayName(for: id))")
                } else {
                    SettingsSecondaryText("No linked Discord account found.", tint: .orange)
                }

                Spacer()
            }

            Divider().padding(.vertical, 2)

            ForEach(SwiftBotDMMessageType.debugPreviewOrder) { type in
                HStack(spacing: 10) {
                    Text(type.displayName)
                        .font(.callout)

                    Spacer()

                    Button {
                        Task { await sendOneDebugDM(type: type) }
                    } label: {
                        Label("Send", systemImage: "paperplane")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(debugTargetId == nil)
                }
            }
        }
    }

    /// Union of locally-known miner Discord IDs and SwiftBot's known users, with
    /// display names where available. Locally-known IDs fall back to the linked
    /// Twitch username so raw snowflakes stay out of the UI.
    private var debugTargetCandidates: [SwiftBotDiscordUser] {
        var seen: Set<String> = []
        var result: [SwiftBotDiscordUser] = []

        for user in debugDiscordUsers where seen.insert(user.id).inserted {
            result.append(user)
        }
        for miner in navigation.minerManager.miners {
            guard let id = miner.ownerDiscordId, seen.insert(id).inserted else { continue }
            result.append(SwiftBotDiscordUser(id: id, displayName: miner.displayName, username: miner.username))
        }
        return result
    }

    private var debugTargetBinding: Binding<String?> {
        Binding(
            get: { debugTargetId },
            set: { debugTargetSelection = $0 }
        )
    }

    private func loadDebugDiscordUsers() async {
        isLoadingDebugUsers = true
        defer { isLoadingDebugUsers = false }
        let users = await navigation.swiftBotConnectionService.fetchDiscordUsers()
        debugDiscordUsers = users
    }

    /// A real campaign to make game-related test DMs realistic. Prefers a
    /// fully mined campaign, then one with box art, then any loaded campaign.
    private var debugSampleCampaign: Campaign? {
        let campaigns = navigation.minerManager.campaignStore.campaigns
        return campaigns.first(where: { $0.isFullyComplete && $0.gameImageUrl != nil })
            ?? campaigns.first(where: { $0.gameImageUrl != nil })
            ?? campaigns.first
    }

    /// A real game whose account isn't linked yet — so the needs-linking preview
    /// reflects an actual unlinked game. Prefers the same live "requires link"
    /// state used by the miner UI/notifications, then falls back to cached
    /// unconnected campaign data.
    private var debugUnlinkedGameName: String? {
        if let liveCampaign = debugNeedsLinkingCampaign {
            return liveCampaign.game.name
        }

        let campaigns = navigation.minerManager.campaignStore.campaigns
        let priority = debugPriorityGameKeys
        return campaigns.first(where: { campaign in
            !campaign.isAccountConnected &&
                debugPriorityMatches(campaign: campaign, priority: priority)
        })?.game.name
            ?? campaigns.first(where: { !$0.isAccountConnected })?.game.name
            ?? campaigns.first?.game.name
    }

    private var debugNeedsLinkingCampaign: Campaign? {
        let priority = debugPriorityGameKeys
        guard !priority.isEmpty else { return nil }

        for miner in navigation.minerManager.miners {
            if let campaign = miner.allCampaigns.first(where: { campaign in
                debugIsNeedsLinkingCampaign(campaign, miner: miner, priority: priority)
            }) {
                return campaign
            }
        }
        return nil
    }

    private var debugPriorityGameKeys: Set<String> {
        Set(Settings.shared.priorityGames.map(debugNormalizedGameKey).filter { !$0.isEmpty })
    }

    private func debugIsNeedsLinkingCampaign(
        _ campaign: Campaign,
        miner: MinerManager.ManagedMiner,
        priority: Set<String>
    ) -> Bool {
        campaign.isTimeActive &&
            campaign.status != .disabled &&
            campaign.activityStatus(for: miner) == .requiresLink &&
            campaign.drops.contains(where: { !$0.isClaimed }) &&
            debugPriorityMatches(campaign: campaign, priority: priority)
    }

    private func debugPriorityMatches(campaign: Campaign, priority: Set<String>) -> Bool {
        priority.contains(debugNormalizedGameKey(campaign.game.name)) ||
            priority.contains(debugNormalizedGameKey(campaign.game.id))
    }

    private func debugNormalizedGameKey(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// Builds a fully-populated debug request for a message type, filling only
    /// the fields each type actually renders so every DM looks realistic.
    /// Campaign-completed pulls a real (ideally mined) campaign when available;
    /// needs-linking follows a real unlinked game. Falls back to static values.
    private func debugDMRequest(for type: SwiftBotDMMessageType) -> SwiftBotDMRequest {
        let sample = debugSampleCampaign
        let targetMiner = debugTargetId.flatMap { id in
            navigation.minerManager.miners.first(where: { $0.ownerDiscordId == id })
        } ?? navigation.minerManager.miners.first

        // Game-oriented DMs lead with the game name, so feed a real one:
        // campaign-completed/new-campaign use the sample campaign's game;
        // needs-linking uses a real unlinked game.
        let affectedGame: String
        switch type {
        case .campaignCompleted, .campaignDetected:
            affectedGame = sample?.gameName ?? "The Finals"
        case .prioritisedGameNeedsLinking:
            affectedGame = debugUnlinkedGameName ?? "The Finals"
        default:
            affectedGame = sample?.gameName ?? "Test Game"
        }

        // Previews have to carry the same deep links production does, or this
        // section shows a DM that renders differently from the real thing.
        let portal = SwiftMinerPortalLink(base: NavigationModel.portalBase())
        let destination = Self.debugPortalDestination(for: type)
        let issueKind = Self.debugIssueKind(for: type)
        let campaignId = sample?.id
        let portalURL: String? = {
            switch destination {
            case .campaign: return campaignId.flatMap { portal?.campaign(id: $0) } ?? portal?.campaigns
            case .miner: return targetMiner.flatMap { portal?.miner(accountId: $0.accountId) } ?? portal?.dashboard
            default: return portal?.url(for: destination)
            }
        }()

        return SwiftBotDMRequest(
            messageType: type,
            debug: true,
            twitchUsername: targetMiner?.username ?? "test_user",
            priorityGames: Settings.shared.priorityGames,
            activationCode: type == .setup ? "ABCD-EFGH" : nil,
            activationExpiresInMinutes: type == .setup ? 29 : nil,
            activationURL: type == .setup ? "https://www.twitch.tv/activate?device-code=ABCD-EFGH" : nil,
            affectedGame: affectedGame,
            campaignName: sample?.name ?? "Test Campaign",
            milestoneTitle: "50% Complete",
            gameArtworkURL: (type == .campaignCompleted || type == .campaignDetected)
                ? (sample?.gameImageUrl?.absoluteString ?? "https://static-cdn.jtvnw.net/ttv-boxart/1234_IGDB-285x380.jpg")
                : nil,
            recoveryReason: "Twitch token expired during mining.",
            portalURL: portalURL,
            portalDestination: portal.map { _ in destination.rawValue },
            issueKind: issueKind?.rawValue,
            campaignId: destination == .campaign ? campaignId : nil,
            helpURL: issueKind.flatMap(SwiftMinerHelpLink.url(for:))
        )
    }

    /// Where each message type's portal button points, mirroring the
    /// production send sites so a preview is not misleading.
    static func debugPortalDestination(for type: SwiftBotDMMessageType) -> SwiftBotPortalDestination {
        switch type {
        case .reauth: return .accountConnection
        case .prioritisedGameNeedsLinking: return .miner
        case .accountActionRequired, .campaignDetected: return .campaign
        case .campaignCompleted, .dropClaimed: return .drops
        case .welcomeBack: return .miner
        case .welcome, .discordLinked, .setup, .linked, .webDashboardAvailable: return .dashboard
        }
    }

    static func debugIssueKind(for type: SwiftBotDMMessageType) -> SwiftBotIssueKind? {
        switch type {
        case .reauth: return .connectionExpired
        case .prioritisedGameNeedsLinking: return .accountLinkRequired
        // The Pending section's subscription-gated case is the common one, and
        // it exercises the classified-title path.
        case .accountActionRequired: return .subscriptionRequired
        default: return nil
        }
    }

    private func sendOneDebugDM(type: SwiftBotDMMessageType) async {
        guard let discordId = debugTargetId else { return }
        _ = await navigation.swiftBotConnectionService.sendDebugDM(to: discordId, request: debugDMRequest(for: type))
    }

    private func sendAllDebugDMs() async {
        guard let discordId = debugTargetId else { return }
        for type in SwiftBotDMMessageType.debugPreviewOrder {
            _ = await navigation.swiftBotConnectionService.sendDebugDM(to: discordId, request: debugDMRequest(for: type))
            try? await Task.sleep(for: .milliseconds(650))
        }
    }
#endif
}

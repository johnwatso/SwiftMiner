import SwiftUI
import SwiftMinerCore
import AppKit
import UniformTypeIdentifiers

/// Root view — 2-column NavigationSplitView (Sidebar | Detail)
struct ContentView: View {
    @Environment(NavigationModel.self) var navigation
    private var settings: Settings { .shared }
    @State private var confirmsRestart = false
    @State private var confirmsClear = false
    @State private var isRestarting = false
    @State private var refreshingMinerID: String?

    private var page: NavigationModel.SidebarItem { navigation.selectedItem ?? .overview }

    var body: some View {
        @Bindable var nav = navigation
        Group {
            switch navigation.minerManager.accountLoadState {
            case .pending, .loading:
                ProgressView("Loading saved accounts…")
            case .failed:
                ContentUnavailableView {
                    Label("Couldn’t load saved accounts", systemImage: "person.crop.circle.badge.exclamationmark")
                } description: {
                    Text("Check that your login keychain is unlocked, then try again. Your saved accounts haven’t been removed.")
                } actions: {
                    Button("Retry") { Task { await navigation.retryAccountLoad() } }
                        .keyboardShortcut(.defaultAction)
                }
            case .ready:
                NavigationSplitView(columnVisibility: $nav.columnVisibility) {
                    SidebarView()
                        .navigationSplitViewColumnWidth(min: 180, ideal: 180, max: 180)
                } detail: {
                    detailContainer
                }
            }
        }
        .background(WindowZoomConfigurator())
        .frame(minWidth: 800, minHeight: 600)
        .diagnosticExportPresenter()
        .swiftMinerAppearance(style: settings.appearanceStyle)
        .sheet(isPresented: $nav.showAddAccountSheet, onDismiss: {
            navigation.reconnectingMinerId = nil
        }) {
            AuthRequiredSheet(
                isPresented: $nav.showAddAccountSheet,
                reconnectingMinerId: nav.reconnectingMinerId,
                reconnectingIsOperator: nav.reconnectingMinerId.flatMap {
                    navigation.minerManager.getMiner(id: $0)?.isOperator
                } ?? false,
                reconnectingUsesBrowser: nav.reconnectingMinerId.flatMap {
                    navigation.minerManager.getMiner(id: $0)
                }.map {
                    AdditionalAccountSetup.reconnectUsesBrowser(
                        isOperator: $0.isOperator,
                        issuingClientId: AccountClientRegistry.shared.clientId(for: $0.accountId)
                    )
                } ?? false,
                existingAccountCount: navigation.minerManager.miners.count
            )
                .id(nav.reconnectingMinerId)
                .environment(navigation)
        }
        .onAppear {
            navigation.columnVisibility = .all
            navigation.preloadDropsTab()
        }
        .onChange(of: navigation.minerManager.miners.count) { _, _ in
            navigation.handleAccountCountChange()
            navigation.preloadDropsTab(force: true)
        }
    }

    // MARK: - Detail View

    private var detailContainer: some View {
        ZStack {
            LiquidGlassBackdrop()

            detailView
                .id(page)
        }
        .tahoeSoftTopScrollEdge()
        // Applied to the container rather than to `detailView`, so the bar is
        // not torn down and rebuilt by that view's `.id` on every tab change.
        // The safe-area inset leaves room to scroll the last content above the
        // bar. Its transparent gutter lets the glass float over the detail
        // surface, while keeping the sidebar clear.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if showsGlobalStatusBar {
                GlobalStatusBar()
            }
        }
        // The native toolbar item must outlive the detail page. Inserting a new
        // item with each tab makes AppKit slide the actions into the title bar.
        .navigationTitle(page == .overview ? "" : page.displayName)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                toolbarActions
            }
        }
        .animation(nil, value: page)
        .sheet(isPresented: $confirmsRestart) {
            MinerActionConfirmation(
                title: "Restart all miners?",
                message: "This interrupts active streams and starts all miners, including stopped miners.",
                actionTitle: "Restart All Miners"
            ) {
                isRestarting = true
                Task {
                    defer { isRestarting = false }
                    await navigation.restartMinersAndRefreshOverviewData()
                    NotificationCenter.default.post(name: .dropsCampaignsDidUpdate, object: navigation.minerManager.dataCoordinator)
                }
            }
        }
        .sheet(isPresented: $confirmsClear) {
            MinerActionConfirmation(
                title: "Clear all activity?",
                message: "This permanently deletes activity for every miner, including archived logs and entries hidden by filters.",
                actionTitle: "Clear All Activity",
                destructive: true,
                confirm: navigation.clearEvents
            )
        }
    }

    private var toolbarActions: some View {
        HStack(spacing: 8) {
            if page == .events {
                Button {
                    LogExporter.beginExport(navigation: navigation)
                } label: {
                    Label("Export Logs", systemImage: "square.and.arrow.up")
                }
                .help("Export logs for a GitHub issue")

                Button {
                    confirmsClear = true
                } label: {
                    Label("Clear All Activity…", systemImage: "trash")
                }
                .help("Clear all activity, including archived logs…")
                .disabled(navigation.events.isEmpty)
            } else {
                let busy = isRestarting || navigation.isDropsBackgroundRefreshRunning
                let hasAccounts = !navigation.minerManager.miners.isEmpty
                if page == .overview && hasAccounts {
                    Menu {
                        Button("Restart All Miners…") { confirmsRestart = true }
                    } label: {
                        Label("Miner Actions", systemImage: "ellipsis.circle")
                    }
                    .disabled(busy)
                    .help("Miner actions")
                }

                // Keep Refresh on the trailing edge even when Miner Actions is visible.
                let miner = page == .miners ? navigation.selectedWorkspaceMiner : nil
                let single = page == .miners
                Button {
                    if single {
                        if let miner { refreshMiner(miner) }
                    } else {
                        navigation.refreshDropsInBackground(force: true)
                    }
                } label: {
                    CampaignRefreshLabel(
                        title: single ? "Refresh Miner" : "Refresh Campaigns",
                        isRefreshing: single ? refreshingMinerID != nil && refreshingMinerID == miner?.id : busy
                    )
                }
                .help(single
                    ? (miner?.isRunning == true
                        ? "Refresh this miner's Twitch campaigns and inventory"
                        : "Start this miner before refreshing its Twitch campaigns and inventory")
                    : "Refresh campaigns and inventory without restarting miners")
                .disabled(single ? miner?.isRunning != true || refreshingMinerID != nil : !hasAccounts || busy)
            }
        }
        .labelStyle(.iconOnly)
        .fixedSize()
        .transaction(value: page) { $0.disablesAnimations = true }
    }

    private func refreshMiner(_ miner: MinerManager.ManagedMiner) {
        guard miner.isRunning, refreshingMinerID == nil else { return }
        refreshingMinerID = miner.id
        Task {
            defer { refreshingMinerID = nil }
            await navigation.minerManager.forceRefreshMiner(minerId: miner.id)
            await navigation.minerManager.dataCoordinator.refreshMiner(minerId: miner.id)
        }
    }

    /// Whether the bottom status bar belongs on screen right now.
    ///
    /// The user's preference decides first; after that the bar reports on
    /// miners, so it stays out of the way until there is at least one.
    private var showsGlobalStatusBar: Bool {
        guard settings.statusDockVisibility.allows(navigation.selectedItem ?? .overview) else {
            return false
        }
        return !SwiftMinerFleet.displayedMiners(from: navigation.minerManager.miners).isEmpty
    }

    @ViewBuilder
    private var detailView: some View {
        switch navigation.selectedItem {
        case .overview, .none:
            OverviewView()

        case .miners:
            MinersOverviewView(refreshingMinerID: refreshingMinerID)

        case .drops:
            DropsListView()

        case .events:
            EventLogView()
        }
    }
}

/// Use the safe action for Return and Escape. Giving the cancel button in
/// a SwiftUI alert the default shortcut replaces its Escape binding on macOS.
struct MinerActionConfirmation: View {
    @Environment(\.dismiss) private var dismiss
    let title: String
    let message: String
    let actionTitle: String
    var destructive = false
    let confirm: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            Text(message)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.defaultAction)
                Button(actionTitle, role: destructive ? .destructive : nil) {
                    dismiss()
                    confirm()
                }
            }
            .padding(.top, 8)
        }
        .padding(24)
        .frame(width: 400)
        .onExitCommand { dismiss() }
    }
}

// MARK: - Overview View

enum OverviewArtworkResolver {
    /// Saved category art is a fallback, never an override of current Twitch data.
    static func resolvedArtworkURL(for preference: GamePreference, liveArtworkURL: URL?) -> URL? {
        preference.customArtworkURL ?? usable(liveArtworkURL) ?? preference.resolvedBoxArtURL
    }

    static func artworkURL(
        for preference: GamePreference,
        campaigns: [CampaignViewData]
    ) -> URL? {
        campaigns.sorted { $0.startDate > $1.startDate }.lazy.compactMap { campaign in
            guard matches(
                gameId: campaign.gameId,
                gameName: campaign.gameName,
                preference: preference
            ) else { return nil }
            return usable(campaign.artworkURL)
        }.first
    }

    static func artworkURL(
        for preference: GamePreference,
        campaigns: [Campaign]
    ) -> URL? {
        campaigns.sorted { $0.startDate > $1.startDate }.lazy.compactMap { campaign in
            guard matches(
                gameId: campaign.game.id,
                gameName: campaign.game.name,
                preference: preference
            ) else { return nil }
            return usable(campaign.game.boxArtURL)
        }.first
    }

    static func matches(
        gameId: String?,
        gameName: String,
        preference: GamePreference
    ) -> Bool {
        let idMatches = gameId.map { !$0.isEmpty && $0 == preference.gameId } ?? false
        let nameMatches = gameName.localizedCaseInsensitiveCompare(preference.gameName) == .orderedSame
            || comparableName(gameName) == comparableName(preference.gameName)
        return idMatches || nameMatches
    }

    /// Artwork for preferred games that have no eligible campaign of their own, indexed
    /// under the same match keys the feed uses.
    ///
    /// Resolving this per preference rescanned every campaign — and re-flattened every
    /// miner's campaign list — once for each preferred game still waiting for a campaign.
    /// Built at most once per feed derivation, and only when some game actually needs it.
    struct ArtworkIndex {
        /// The first campaign, in the order the sources were given, whose usable artwork
        /// matched a key. Keeping the position preserves the "first match wins, primary
        /// source before fallback" order the linear scan produced.
        private var byKey: [String: (position: Int, url: URL)] = [:]

        /// Campaigns survive across seasons and accounts. Their input order is
        /// not freshness order; older artwork must not win just by arriving first.
        init(campaigns: [CampaignViewData], fallbackCampaigns: [Campaign] = []) {
            let candidates = campaigns.map { ($0.gameId, $0.gameName, $0.artworkURL, $0.startDate) }
                + fallbackCampaigns.map { (Optional($0.game.id), $0.game.name, $0.game.boxArtURL, $0.startDate) }
            let ordered = candidates.enumerated().sorted {
                if $0.element.3 != $1.element.3 { return $0.element.3 > $1.element.3 }
                return $0.offset < $1.offset
            }
            self.init(sources: [ordered.map { ($0.element.0, $0.element.1, $0.element.2) }])
        }

        init(sources: [[(gameId: String?, gameName: String, artworkURL: URL?)]]) {
            var position = 0
            for source in sources {
                for campaign in source {
                    defer { position += 1 }
                    let keys = GameMatchIndex.keys(
                        gameId: campaign.gameId,
                        gameName: campaign.gameName
                    ).filter { byKey[$0] == nil }
                    guard !keys.isEmpty, let url = usable(campaign.artworkURL) else { continue }
                    for key in keys {
                        byKey[key] = (position, url)
                    }
                }
            }
        }

        func artworkURL(for preference: GamePreference) -> URL? {
            GameMatchIndex.keys(gameId: preference.gameId, gameName: preference.gameName)
                .compactMap { byKey[$0] }
                .min(by: { $0.position < $1.position })?
                .url
        }
    }

    private static func usable(_ url: URL?) -> URL? {
        guard let url else { return nil }
        guard url.isFileURL else { return url }
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    private static func comparableName(_ value: String) -> String {
        value
            .lowercased()
            .unicodeScalars
            .filter { CharacterSet.alphanumerics.contains($0) }
            .map(String.init)
            .joined()
    }
}

struct OverviewView: View {
    @Environment(NavigationModel.self) var navigation
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    var settings: Settings { .shared }
    @State var overviewCampaigns: [CampaignViewData] = []
    /// `overviewCampaigns` with excluded games removed. Held rather than derived because
    /// the feed, the activity section, and artwork resolution all read it, and each read
    /// used to re-run a locale comparison against every exclusion.
    @State var visibleCampaigns: [CampaignViewData] = []
    @State var isShowingGameManagement = false
    @State var customArtworkImportGame: Game?
    @State var isShowingArtworkImporter = false
    @State var isMinerStatusLegendPresented = false
    /// Whether the priority queue is in reorder mode. Drag state itself belongs to
    /// `PriorityQueueRail`; only the mode is shared with the section's header button.
    @State var isReorderingPriorityQueue = false
    /// Whether the miner grid is in reorder mode, and which card is currently
    /// being carried across it.
    @State var isReorderingMiners = false
    @State var draggingMinerId: String?

    var campaigns: [CampaignViewData] { visibleCampaigns }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                pageHeader
                if displayedMiners.isEmpty {
                    EmptyMinersStateView()
                } else {
                    minerActivitySection
                    campaignFeedSection
                }
            }
            .animation(
                reduceMotion ? nil : .smooth(duration: 0.3),
                value: displayedMiners.map(\.id)
            )
            .padding(.horizontal, 24)
            .padding(.top, 12)
            .padding(.bottom, 24)
        }
        .onReceive(NotificationCenter.default.publisher(for: .dropsCampaignsDidUpdate)) { _ in
            // Miner registration makes the per-account disk caches available after
            // Overview's first task may already have returned empty. Drops listens to
            // this same event; keep Overview on the same source-of-truth timeline.
            Task { @MainActor in
                applyOverviewCampaigns(await navigation.minerManager.dataCoordinator.allCampaigns())
            }
        }
        .task { await refreshSummary() }
        .onChange(of: settings.excludedGames) { _, excluded in
            visibleCampaigns = Self.campaignsExcludingHiddenGames(in: overviewCampaigns, excludedGames: excluded)
        }
        .sheet(isPresented: $isShowingGameManagement) {
            GamePreferenceManagementView(
                settings: settings,
                minerManager: navigation.minerManager
            )
            .environment(navigation)
        }
        .fileImporter(
            isPresented: $isShowingArtworkImporter,
            allowedContentTypes: [.image],
            allowsMultipleSelection: false
        ) { result in
            guard let game = customArtworkImportGame else { return }
            defer { customArtworkImportGame = nil }

            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                do {
                    try settings.setCustomArtwork(from: url, for: game)
                } catch {
                    Logger.artwork.error("Custom artwork import failed: \(error.localizedDescription)")
                }
            case .failure(let error):
                Logger.artwork.error("Custom artwork selection failed: \(error.localizedDescription)")
            }
        }
    }





// MARK: - Miner Status Legend Popover

struct MinerStatusLegendPopover: View {
    var settings: Settings { .shared }

    private struct StatusEntry {
        let symbol: String
        let paletteColors: (Color, Color)?
        let monoColor: Color
        let title: String
        let description: String
    }

    /// Statuses grouped by what they ask of the reader. Every entry here is a state
    /// `currentActivityItem` can actually produce — states the engine cannot reach
    /// do not belong in a legend, and near-identical states are described once.
    private struct StatusGroup {
        let title: String
        let entries: [StatusEntry]
    }

    private var groups: [StatusGroup] {
        [
            StatusGroup(
                title: "Mining",
                entries: [
                    StatusEntry(
                        symbol: "bolt.fill",
                        paletteColors: nil,
                        monoColor: .green,
                        title: "Watching",
                        description: "Actively watching a live stream and earning drops."
                    ),
                    StatusEntry(
                        symbol: "person.fill.viewfinder",
                        paletteColors: nil,
                        monoColor: .indigo,
                        title: "Stream Override",
                        description: "Pinned to one streamer you chose, until that stream goes offline."
                    )
                ]
            ),
            StatusGroup(
                title: "Working on it",
                entries: [
                    StatusEntry(
                        symbol: "arrow.clockwise",
                        paletteColors: nil,
                        monoColor: .blue,
                        title: "Updating",
                        description: "Refreshing campaigns and verified drop progress from Twitch."
                    ),
                    StatusEntry(
                        symbol: WaitingForStreamIcon.symbolName,
                        paletteColors: nil,
                        monoColor: .cyan,
                        title: "Looking for Streams",
                        description: "Eligible campaigns found — waiting for a live channel to become available."
                    ),
                    StatusEntry(
                        symbol: "arrow.triangle.2.circlepath",
                        paletteColors: nil,
                        monoColor: .orange,
                        title: "Reconnecting",
                        description: "Starting up, refreshing the Twitch session, or rebuilding the worker after a stall. Nothing to do."
                    )
                ]
            ),
            StatusGroup(
                title: "Standby",
                entries: [
                    StatusEntry(
                        symbol: "calendar.badge.checkmark",
                        paletteColors: (.green, .red),
                        monoColor: .green,
                        title: "Up to Date",
                        description: "No drops left to earn right now. The miner is standing by."
                    ),
                    StatusEntry(
                        symbol: "stop.circle.fill",
                        paletteColors: nil,
                        monoColor: .secondary,
                        title: "Stopped",
                        description: "This miner is not running. Start it to check for and earn drops."
                    )
                ]
            ),
            StatusGroup(
                title: "Needs you",
                entries: [
                    StatusEntry(
                        symbol: SystemSymbolCompatibility.resolvedName(for: "personalhotspot.slash"),
                        paletteColors: nil,
                        monoColor: .orange,
                        title: "Account Not Linked",
                        description: "The game account must be connected on Twitch before drops can be earned."
                    ),
                    StatusEntry(
                        symbol: "person.crop.circle.badge.exclamationmark",
                        paletteColors: nil,
                        monoColor: .orange,
                        title: "Authentication Expired",
                        description: "Twitch credentials have expired. Re-link the account to resume."
                    ),
                    StatusEntry(
                        symbol: "exclamationmark.triangle.fill",
                        paletteColors: nil,
                        monoColor: .red,
                        title: "Needs Attention",
                        description: "An error, a miner that stopped receiving Twitch activity, or one that has not reported in. Check the Activity Log."
                    )
                ]
            )
        ]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Miner Card Statuses")
                .font(.headline)

            ForEach(Array(groups.enumerated()), id: \.offset) { _, group in
                VStack(alignment: .leading, spacing: 11) {
                    Text(group.title.uppercased())
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.tertiary)

                    ForEach(Array(group.entries.enumerated()), id: \.offset) { _, entry in
                        HStack(alignment: .top, spacing: 10) {
                            Group {
                                if let (primary, secondary) = entry.paletteColors {
                                    Image(systemName: entry.symbol)
                                        .symbolRenderingMode(.palette)
                                        .foregroundStyle(primary, secondary)
                                } else {
                                    StatusSymbolImage(entry.symbol)
                                        .foregroundStyle(entry.monoColor)
                                }
                            }
                            .font(.system(size: 14, weight: .semibold))
                            .frame(width: 20, alignment: .center)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.title)
                                    .font(.system(size: 13, weight: .semibold))

                                Text(entry.description)
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                                    .lineSpacing(1.5)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
            }
        }
        .padding(16)
        .frame(width: 360, alignment: .leading)
    }
}

    var pageHeader: some View {
        Text("Overview")
            .font(.system(size: 30, weight: .bold))
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder
    func sectionHeading(_ title: String) -> some View {
        Text(title)
            .font(.title3.weight(.medium))
            .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder
    func sectionHeading(_ title: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.title3.weight(.medium))
            Text(subtitle)
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .accessibilityAddTraits(.isHeader)
    }
}

// MARK: - Supporting Types

enum OverviewSystemState: Equatable {
    case idleNoEligibleCampaigns
    case idleAllCampaignsCompleted
    case waitingForLiveStream
    case waitingRefreshingCampaigns
    case waitingAuthenticating
    case minerUnresponsive
    case recovering
    case hostRecovery(HostSessionRenewalStatus.State)
    case noRecentActivity
    case blockedAccountNotLinked(minerName: String?, blockedCount: Int)
    case blockedAuthenticationExpired
    case blockedNeedsAttention
    /// Twitch has stopped accepting one of SwiftMiner's queries. SwiftMiner never goes
    /// looking for the replacement on its own, so this is the prompt to ask it to.
    case twitchQueriesNeedUpdate(queries: [GQLQuery])
    case mining(activeMinerCount: Int, totalMinerCount: Int)

    var title: String {
        switch self {
        case .idleNoEligibleCampaigns, .idleAllCampaignsCompleted:
            return "Up to Date"
        case .waitingForLiveStream:
            return "Looking for Streams"
        case .waitingRefreshingCampaigns:
            return "Updating…"
        case .waitingAuthenticating:
            return "Reconnecting"
        case .hostRecovery(let state):
            return state.isRenewing ? "Recovering" : "Waiting"
        case .recovering:
            return "Waiting"
        case .minerUnresponsive, .noRecentActivity:
            return "Attention"
        case .blockedAccountNotLinked(let minerName, let blockedCount):
            if let minerName {
                return "\(minerName) is blocked"
            }
            return "\(blockedCount) miners blocked"
        case .blockedAuthenticationExpired, .blockedNeedsAttention:
            return "Blocked"
        case .twitchQueriesNeedUpdate:
            return "Twitch Update Needed"
        case .mining:
            return "Mining Active"
        }
    }

    var subtitle: String {
        switch self {
        case .idleNoEligibleCampaigns:
            return "No active campaigns are available right now."
        case .idleAllCampaignsCompleted:
            return "All campaigns have been earned and completed."
        case .waitingForLiveStream:
            return "Checking channels for active streams."
        case .waitingRefreshingCampaigns:
            return "Checking campaigns and drop progress."
        case .waitingAuthenticating:
            return "Reconnecting and restoring Twitch subscriptions."
        case .minerUnresponsive:
            return "One or more miners stopped receiving Twitch activity while other miners are still active."
        case .hostRecovery(let state):
            return state.isRenewing ? "Renewing Twitch’s security check." : "SwiftMiner will retry Twitch automatically."
        case .recovering:
            return "A miner is being restarted and refreshed automatically."
        case .noRecentActivity:
            return "A miner is running but has not reported recent activity yet."
        case .blockedAccountNotLinked(let minerName, let blockedCount):
            if let minerName {
                return "Account not linked. Link \(minerName)'s account to start mining drops."
            }
            return "\(blockedCount) miners need account linking before they can mine drops."
        case .blockedAuthenticationExpired:
            return "Account authentication expired. Please re-connect."
        case .blockedNeedsAttention:
            return "Check Activity Log for the latest issue before mining can continue."
        case .twitchQueriesNeedUpdate(let queries):
            // The bar is deliberately not clickable, so the subtitle names the one place
            // that fixes this rather than a vague "check settings".
            let what = queries.count == 1
                ? "the \(TwitchQueryUpdateController.listed(queries)) query"
                : "queries for \(TwitchQueryUpdateController.listed(queries))"
            return "Twitch changed \(what). Choose Update via Safari in Settings \u{2192} Advanced."
        case .mining(let activeMinerCount, let totalMinerCount):
            if totalMinerCount <= 1 {
                return "Miner is currently active."
            }
            if activeMinerCount == totalMinerCount {
                return "All miners are currently active."
            }
            return "\(activeMinerCount) of \(totalMinerCount) miners are currently active."
        }
    }

    var symbol: String {
        switch self {
        case .idleNoEligibleCampaigns:
            return "calendar.badge.checkmark"
        case .idleAllCampaignsCompleted:
            return "calendar.badge.checkmark"
        case .waitingForLiveStream:
            // Mining that cannot start yet, not a fault.
            return SystemSymbolCompatibility.resolvedName(for: "bolt.badge.clock.fill")
        case .waitingRefreshingCampaigns:
            return "arrow.clockwise"
        case .waitingAuthenticating:
            return "arrow.triangle.2.circlepath"
        case .minerUnresponsive:
            return SystemSymbolCompatibility.resolvedName(for: "bolt.trianglebadge.exclamationmark.fill")
        case .hostRecovery(let state):
            return state.recoverySymbol
        case .recovering:
            return "wrench.and.screwdriver.fill"
        case .noRecentActivity:
            // Running, but banking nothing — a mining problem, so a badged bolt like the rest.
            return SystemSymbolCompatibility.resolvedName(for: "bolt.trianglebadge.exclamationmark.fill")
        case .blockedAccountNotLinked:
            return SystemSymbolCompatibility.resolvedName(for: "personalhotspot.slash")
        case .blockedAuthenticationExpired, .blockedNeedsAttention, .twitchQueriesNeedUpdate:
            return "exclamationmark.triangle.fill"
        case .mining(let activeMinerCount, let totalMinerCount):
            // The bolt is what mining looks like everywhere else in the app, so the banner
            // uses it too. Every fault state is checked before `.mining` is reached, so a
            // miner that is not watching here is idle for a benign reason — up to date, or
            // between streams. A warning badge would call that a problem; the checkmark
            // badge is reserved for the whole squad being up, and the plain pulsing bolt
            // covers the rest without claiming anything is wrong.
            guard activeMinerCount < totalMinerCount else {
                return SystemSymbolCompatibility.resolvedName(for: "bolt.badge.checkmark.fill")
            }
            return "bolt.fill"
        }
    }

    var color: Color {
        switch self {
        case .idleNoEligibleCampaigns, .idleAllCampaignsCompleted:
            return .green
        case .waitingForLiveStream:
            return .cyan
        case .waitingRefreshingCampaigns, .hostRecovery:
            return .blue
        case .waitingAuthenticating:
            return .orange
        case .minerUnresponsive:
            return .red
        case .recovering:
            return .orange
        case .noRecentActivity:
            return .yellow
        case .blockedAccountNotLinked, .blockedAuthenticationExpired, .blockedNeedsAttention,
             .twitchQueriesNeedUpdate:
            return .orange
        case .mining:
            return .green
        }
    }

}

// MARK: - Campaign Summary Row



// MARK: - Window Configuration

private struct WindowZoomConfigurator: NSViewRepresentable {
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            guard let window = view.window else { return }
            configure(window, coordinator: context.coordinator)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        guard let window = nsView.window else { return }
        configure(window, coordinator: context.coordinator)
    }

    private func configure(_ window: NSWindow, coordinator: Coordinator) {
        MainWindow.current = window
        if !coordinator.didConfigure {
            coordinator.didConfigure = true
            window.styleMask.insert(.resizable)
        }

        // Re-applied on every update rather than once: SwiftUI restores its own
        // collection behaviour when it reconfigures the window, and a window that
        // regains `.fullScreenPrimary` also puts "Enter Full Screen" back in the
        // menu bar.
        window.collectionBehavior.remove([
            .fullScreenPrimary,
            .fullScreenAuxiliary,
            .fullScreenAllowsTiling
        ])
        window.collectionBehavior.insert([
            .fullScreenNone,
            .fullScreenDisallowsTiling
        ])
    }

    final class Coordinator: NSObject {
        var didConfigure = false
    }
}

/// The dashboard's AppKit window, recorded by `WindowZoomConfigurator` because that
/// view only ever lives in it.
///
/// `openWindow(id:)` reopens a closed dashboard but will not un-minimise one or order it
/// in front of the app's other windows, so reopening goes through `bringToFront()`.
@MainActor
enum MainWindow {
    fileprivate(set) static weak var current: NSWindow?

    static func bringToFront() {
        // A closed window is neither visible nor minimised; SwiftUI replaces it on
        // reopen, and the new one registers itself when it appears.
        guard let window = current, window.isVisible || window.isMiniaturized else { return }
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        window.makeKeyAndOrderFront(nil)
    }
}

// MARK: - Preview

#Preview {
    ContentView()
        .environment(NavigationModel(clientId: "preview"))
        .environment(AppModel(clientId: "preview"))
}

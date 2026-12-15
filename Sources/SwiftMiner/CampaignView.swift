import SwiftUI
import SwiftMinerCore
import CoreImage

struct CampaignRefreshLabel: View {
    let title: LocalizedStringKey
    let isRefreshing: Bool

    var body: some View {
        Label {
            Text(isRefreshing ? "Refreshing campaigns" : title)
        } icon: {
            if isRefreshing {
                AnimatedStatusIcon(symbol: "arrow.clockwise", color: .blue, size: 14)
            } else {
                Image(systemName: "arrow.clockwise")
            }
        }
    }
}

// MARK: - Drops List View

struct DropsListView: View {
    @Environment(NavigationModel.self) private var navigation
    @State private var campaigns: [CampaignViewData] = []
    @State private var isRefreshing = false
    @State private var hasLoadedInitialCampaignFeed = false
    @State private var searchText: String = ""
    @State private var selectedMinerFilterId: String = DropsListView.allMinersFilterId
    @State private var visibleGroupLimit = 24
    @State private var stackMinerDetails = false
    @Bindable private var settings = Settings.shared

    fileprivate static let allMinersFilterId = "__all_miners__"

    private var miners: [MinerManager.ManagedMiner] { navigation.minerManager.miners }

    private var hasAccounts: Bool { !miners.isEmpty }
    private var selectedMinerAccountId: String? {
        selectedMinerFilterId == Self.allMinersFilterId ? nil : selectedMinerFilterId
    }
    private var availableCampaigns: [CampaignViewData] {
        let available = campaigns.isEmpty
            ? navigation.minerManager.dataCoordinator.lastKnownAllCampaigns
            : campaigns
#if DEBUG
        if MarketingScreenshotFixture.isEnabled {
            return MarketingScreenshotFixture.dropsFeed(from: available)
        }
#endif
        return available
    }
    private var accountSignature: String {
        miners
            .map { "\($0.id):\($0.accountId)" }
            .sorted()
            .joined(separator: "|")
    }

    var body: some View {
        let context = makeRenderContext()

        Group {
            if !hasAccounts {
                EmptyMinersStateView()
            } else if availableCampaigns.isEmpty && (!hasLoadedInitialCampaignFeed || isRefreshing) {
                loadingSplashState
            } else if availableCampaigns.isEmpty {
                contextualStandbyState(
                    title: "No campaigns yet",
                    message: "No campaigns yet",
                    description: "SwiftMiner will show campaigns here once your miners sync their latest Twitch drops data."
                )
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        searchAndMinerControls
                        DropsFilterBar(selection: $settings.selectedDropsFilters, counts: context.filterCounts)

                        if context.groupedCampaigns.isEmpty {
                            fallbackBanner(emptyFilterMessage)
                        } else {
                            ForEach(context.visibleGroupedCampaigns) { group in
                                GameCampaignDeckCard(
                                    group: group,
                                    selectedAccountId: selectedMinerAccountId,
                                    stackMinerDetails: stackMinerDetails,
                                    activityProvider: { campaign in
                                        context.activityByCampaignId[campaign.id] ?? activity(for: campaign)
                                    }
                                )
                                .transition(.opacity.combined(with: .scale(scale: 0.985)))
                            }

                            if context.groupedCampaigns.count > visibleGroupLimit {
                                Color.clear
                                    .frame(height: 1)
                                    .onAppear {
                                        visibleGroupLimit += 24
                                    }
                            }
                        }
                    }
                    .padding(24)
                }
                // Measure the available width once for the feed, not for every scrolling card.
                .onGeometryChange(for: Bool.self) { proxy in
                    proxy.size.width < 880
                } action: { stackMinerDetails = $0 }
                .animation(.easeInOut(duration: 0.28), value: context.renderSignature)
            }
        }
        .navigationTitle("Drops")
        .task(id: accountSignature) {
            guard hasAccounts else { return }
            await TwitchAvatarStore.shared.refreshIfNeeded(miners: miners, manager: navigation.minerManager)
        }
        .task(id: accountSignature) {
            applyRequestedDropsFilter()
            if campaigns.isEmpty {
                campaigns = navigation.minerManager.dataCoordinator.lastKnownAllCampaigns
            }
            hasLoadedInitialCampaignFeed = !availableCampaigns.isEmpty
            await loadCampaignFeed()
            hasLoadedInitialCampaignFeed = true
            isRefreshing = navigation.refreshDropsInBackground()
        }
        .onReceive(NotificationCenter.default.publisher(for: .dropsCampaignsDidUpdate)) { _ in
            Task { @MainActor in
                await loadCampaignFeed(recomposeCachedFeed: true)
                isRefreshing = navigation.isDropsBackgroundRefreshRunning
            }
        }
        .onChange(of: navigation.isDropsBackgroundRefreshRunning) { _, running in
            isRefreshing = running
        }
        .onChange(of: navigation.requestedDropsFilter) { _, _ in
            applyRequestedDropsFilter()
        }
        .onChange(of: miners.map(\.accountId)) { _, accountIds in
            guard selectedMinerFilterId != Self.allMinersFilterId,
                  !accountIds.contains(selectedMinerFilterId)
            else { return }
            selectedMinerFilterId = Self.allMinersFilterId
        }
        .onChange(of: settings.selectedDropsFilters) { _, _ in resetVisibleGroups() }
        .onChange(of: selectedMinerFilterId) { _, _ in resetVisibleGroups() }
        .onChange(of: searchText) { _, _ in resetVisibleGroups() }
    }

    private var searchAndMinerControls: some View {
        HStack(spacing: 10) {
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.tertiary)

                TextField("Search drops", text: $searchText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))

                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                    .help("Clear search")
                }
            }
            .frame(maxWidth: 320)
            .padding(.horizontal, 9)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 7)
                    .fill(Color.secondary.opacity(0.08))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7)
                    .stroke(Color.secondary.opacity(0.14), lineWidth: 1)
            )

            if miners.count > 1 {
                Picker("Miner", selection: $selectedMinerFilterId) {
                    Text("All miners").tag(Self.allMinersFilterId)
                    ForEach(miners) { miner in
                        Text(miner.displayName).tag(miner.accountId)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .frame(width: 180)
                .help("Show campaigns for a specific miner")
            }

            Spacer(minLength: 0)

            if isRefreshing {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) {
                        refreshIcon
                        Text("Refreshing campaigns")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                    .fixedSize()
                    refreshIcon
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Refreshing campaigns")
                .help("Refreshing campaigns")
            }
        }
    }

    private var refreshIcon: some View {
        AnimatedStatusIcon(symbol: "arrow.clockwise", color: .blue, size: 13)
            .frame(width: 18, height: 18)
    }

    // MARK: - States

    private func applyRequestedDropsFilter() {
        guard let intent = navigation.consumeDropsFilterIntent() else { return }

        switch intent {
        case .upcoming:
            settings.selectedDropsFilters = [.upcoming]
        }
    }

    private var loadingSplashState: some View {
        DropsLoadingSplash()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }

    private func contextualStandbyState(title: String = "Campaigns are syncing", message: String, description: String) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            fallbackBanner(message)

            Color.clear
                .overlay(alignment: .bottomLeading) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(title)
                            .font(.headline.weight(.semibold))

                        Text(description)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .padding(24)
                }
                .frame(height: 220)
                .glassCard()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(24)
    }

    @ViewBuilder
    private func fallbackBanner(_ message: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "sparkles.tv")
                .foregroundStyle(.secondary)

            Text(message)
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial.opacity(0.75), in: RoundedRectangle(cornerRadius: GlassRadius.medium, style: .continuous))
    }

    // MARK: - Data

    private func makeRenderContext() -> DropsListRenderContext {
        let now = Date()
        let activeMinerCandidates = miners.filter { $0.status == .watching || $0.status == .claiming }
        // Resolved once for the whole list: custom artwork and the exclusion test used to
        // rescan every preference and every excluded game for each campaign.
        let games = GameMatchIndex(
            gamePreferences: settings.gamePreferences,
            priorityGames: [],
            excludedGames: Settings.shared.excludedGames,
            matchesFoldedNames: false
        )
        let customizedCampaigns = availableCampaigns.map { applyingCustomArtwork(to: $0, games: games) }
        let activityByCampaignId = activitySnapshots(
            for: customizedCampaigns,
            activeMinerCandidates: activeMinerCandidates,
            now: now
        )

        let selection = settings.selectedDropsFilters
        var filterCounts = DropsFilterCounts()
        let priorityNames = effectivePriorityGameNames
        let priorityIDs = effectivePriorityGameIDs(for: priorityNames)
        let renderedCampaigns = customizedCampaigns.filter { campaign in
            guard !games.isExcluded(gameName: campaign.gameName, gameId: campaign.gameId),
                  matchesSearch(campaign) else { return false }

            let isPrioritised = DropsCampaignFilterRules.matchesPrioritised(
                campaign, priorityGameNames: priorityNames, priorityGameIDs: priorityIDs
            )
            guard matchesSelectedMiner(campaign, isPrioritised: isPrioritised) else { return false }
            let filters = DropsCampaignFilterRules.filters(
                for: campaign,
                selectedAccountId: selectedMinerAccountId,
                isPrioritised: isPrioritised,
                now: now
            )
            // Counts follow search, exclusions and miner scope, independent of chip selection.
            filterCounts.record(filters)
            return DropsCampaignFilterRules.matchesSelectedFilters(
                campaignFilters: filters, selectedFilters: selection
            )
        }.sorted {
            campaignSort(lhs: $0, rhs: $1, activityByCampaignId: activityByCampaignId)
        }

        let groupedCampaigns = Self.groupedCampaigns(from: renderedCampaigns, now: now)
        let visibleGroupedCampaigns = Array(groupedCampaigns.prefix(visibleGroupLimit))
        let renderSignature = renderedCampaigns.map { campaign in
            let snapshot = activityByCampaignId[campaign.id]
            return "\(campaign.id)-\(snapshot?.state.rawValue ?? "unknown")-\(snapshot?.claimableDropCount ?? 0)-\(snapshot?.claimedRewardCount ?? 0)"
        }

        return DropsListRenderContext(
            filterCounts: filterCounts,
            groupedCampaigns: groupedCampaigns,
            visibleGroupedCampaigns: visibleGroupedCampaigns,
            activityByCampaignId: activityByCampaignId,
            renderSignature: renderSignature
        )
    }

    private var effectivePriorityGameNames: [String] {
        if let selectedMinerAccountId,
           let miner = miners.first(where: { $0.accountId == selectedMinerAccountId }) {
            return navigation.priorityGames(for: miner)
        }

        return settings.priorityGames + miners.flatMap { navigation.priorityGames(for: $0) }
    }

    private func effectivePriorityGameIDs(for names: [String]) -> Set<String> {
        let effectiveNames = Set(names.map(comparableGameName))
        return Set(settings.gamePreferences.compactMap { preference in
            guard preference.state == .preferred,
                  effectiveNames.contains(comparableGameName(preference.gameName)),
                  !preference.gameId.isEmpty else {
                return nil
            }
            return preference.gameId
        })
    }

    private func comparableGameName(_ value: String) -> String {
        value
            .lowercased()
            .unicodeScalars
            .filter { CharacterSet.alphanumerics.contains($0) }
            .map(String.init)
            .joined()
    }

    private func activitySnapshots(
        for campaigns: [CampaignViewData],
        activeMinerCandidates: [MinerManager.ManagedMiner],
        now: Date
    ) -> [String: CampaignActivitySnapshot] {
        var snapshots: [String: CampaignActivitySnapshot] = [:]
        snapshots.reserveCapacity(campaigns.count)

        for campaign in campaigns {
            snapshots[campaign.id] = activity(
                for: campaign,
                activeMinerCandidates: activeMinerCandidates,
                now: now
            )
        }

        return snapshots
    }

    private func matchesSelectedMiner(_ campaign: CampaignViewData, isPrioritised: Bool) -> Bool {
        guard let selectedMinerAccountId else { return true }
        guard let miner = miners.first(where: { $0.accountId == selectedMinerAccountId }) else {
            return false
        }

        return DropsMinerCampaignFilter.matches(
            campaign,
            selectedAccountId: selectedMinerAccountId,
            currentCampaignId: miner.currentCampaignId,
            isPrioritised: isPrioritised
        )
    }

    private func matchesSearch(_ campaign: CampaignViewData) -> Bool {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return true }
        let haystack = ([campaign.gameName, campaign.campaignName] + campaign.drops.map(\.name))
            .joined(separator: " ")
        return haystack.localizedCaseInsensitiveContains(query)
    }

    // Group only the campaigns that passed the filters. A group's display
    // state (such as Needs Setup) must never veto a Prioritised match.
    static func groupedCampaigns(from renderedCampaigns: [CampaignViewData], now: Date) -> [GameAggregate] {
        let activeCampaigns = renderedCampaigns.filter { !$0.isExpired(now: now) }
        let endedCampaigns = renderedCampaigns.filter { $0.isExpired(now: now) }

        let activeGroups = GameAggregateBuilder.buildDrops(from: activeCampaigns, now: now)
        let endedGroups = endedCampaigns.map { endedCampaignGroup(for: $0, now: now) }

        return (activeGroups + endedGroups)
            .sorted { lhs, rhs in
                if lhs.aggregateState.priority != rhs.aggregateState.priority {
                    return lhs.aggregateState.priority < rhs.aggregateState.priority
                }
                return lhs.gameName.localizedCaseInsensitiveCompare(rhs.gameName) == .orderedAscending
            }
    }

    private func resetVisibleGroups() {
        visibleGroupLimit = 24
    }

    private static func endedCampaignGroup(for campaign: CampaignViewData, now: Date) -> GameAggregate {
        GameAggregate(
            id: "\(campaign.aggregateGameGroupKey):ended:\(campaign.id)",
            gameName: campaign.gameName,
            artworkURL: campaign.artworkURL,
            totalDrops: campaign.totalDrops,
            earnedDrops: campaign.drops.filter { $0.isClaimed || $0.isClaimable || $0.progress >= 0.995 }.count,
            claimedDrops: campaign.overviewClaimedRewardCount,
            claimableDrops: campaign.drops.filter { $0.isClaimable && !$0.isClaimed }.count,
            campaigns: [
                GameAggregateCampaign(
                    campaign: campaign,
                    state: campaign.gameAggregateState(now: now)
                )
            ],
            aggregateState: campaign.gameAggregateState(now: now)
        )
    }

    private func applyingCustomArtwork(
        to campaign: CampaignViewData,
        games: GameMatchIndex
    ) -> CampaignViewData {
        let preference = games.bestPreference(
            gameId: campaign.gameId ?? "",
            gameName: campaign.gameName
        )
        guard let customArtworkURL = preference?.customArtworkURL else {
            return campaign
        }
        return campaign.withArtworkURL(customArtworkURL)
    }

    private var emptyFilterMessage: String {
        if !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "No campaigns match your search."
        }

        if selectedMinerFilterId != Self.allMinersFilterId,
           let miner = miners.first(where: { $0.accountId == selectedMinerFilterId }) {
            return "No campaigns for \(miner.displayName) match the selected filters."
        }

        let selectedFilters = settings.selectedDropsFilters
        if selectedFilters.isEmpty {
            return "No campaign filters are selected."
        }

        if selectedFilters == [.active] {
            return "No campaigns are currently mining or in progress."
        }

        if selectedFilters == [.prioritised] {
            return "No campaigns match your current priorities."
        }

        if selectedFilters == [.needsSetup] {
            return "No campaigns need setup right now."
        }

        if selectedFilters == [.upcoming] {
            return "No upcoming campaigns are in your current feed."
        }

        if selectedFilters == [.completed] {
            return "No completed campaigns yet."
        }

        if selectedFilters == [.ended] {
            return "No ended campaigns yet."
        }

        return "No campaigns match the selected filters."
    }

    @MainActor
    private func loadCampaignFeed(recomposeCachedFeed: Bool = false) async {
        guard hasAccounts else {
            campaigns = []
            isRefreshing = false
            resetVisibleGroups()
            return
        }

        // Seed from last-known cache immediately (synchronous) so the view
        // shows artwork-complete campaigns while any async refresh runs.
        let lastKnown = navigation.minerManager.dataCoordinator.lastKnownAllCampaigns
        if campaigns.isEmpty && !lastKnown.isEmpty {
            campaigns = lastKnown
        }

        guard recomposeCachedFeed || campaigns.isEmpty else {
            return
        }

        // Load ALL campaigns (not filtered) for the "All" tab
        let cached = await navigation.minerManager.dataCoordinator.allCampaigns()
        if !cached.isEmpty {
            withAnimation(.easeInOut(duration: 0.2)) {
                campaigns = cached
                resetVisibleGroups()
            }
        }
    }

    private func activeMiners(
        for campaign: CampaignViewData,
        in activeMinerCandidates: [MinerManager.ManagedMiner]? = nil
    ) -> [MinerManager.ManagedMiner] {
        let candidates = activeMinerCandidates ?? miners.filter { $0.status == .watching || $0.status == .claiming }
        return candidates.filter { miner in
            if let id = miner.currentCampaignId {
                return id == campaign.id
            }

            return miner.currentCampaign == campaign.campaignName
        }
    }

    private func campaignSort(
        lhs: CampaignViewData,
        rhs: CampaignViewData,
        activityByCampaignId: [String: CampaignActivitySnapshot]
    ) -> Bool {
        let lhsActivity = activityByCampaignId[lhs.id] ?? activity(for: lhs)
        let rhsActivity = activityByCampaignId[rhs.id] ?? activity(for: rhs)

        if lhsActivity.state.priority != rhsActivity.state.priority {
            return lhsActivity.state.priority < rhsActivity.state.priority
        }

        if lhsActivity.activeMiners.count != rhsActivity.activeMiners.count {
            return lhsActivity.activeMiners.count > rhsActivity.activeMiners.count
        }

        if lhsActivity.claimableDropCount != rhsActivity.claimableDropCount {
            return lhsActivity.claimableDropCount > rhsActivity.claimableDropCount
        }

        if lhsActivity.claimedRewardCount != rhsActivity.claimedRewardCount {
            return lhsActivity.claimedRewardCount > rhsActivity.claimedRewardCount
        }

        return lhs.gameName < rhs.gameName
    }

    private func activity(
        for campaign: CampaignViewData,
        activeMinerCandidates: [MinerManager.ManagedMiner]? = nil,
        now: Date = Date()
    ) -> CampaignActivitySnapshot {
        let activeMiners = activeMiners(for: campaign, in: activeMinerCandidates)
        let claimedAccounts = campaign.accountStates.filter { $0.miningStatus == .claimed }
        let needsAuthAccounts = campaign.accountStates.filter { $0.miningStatus == .needsAuth }
        let blockedAccounts = campaign.accountStates.filter { $0.miningStatus == .blocked }
        let hasBlockedAccount = !needsAuthAccounts.isEmpty || !blockedAccounts.isEmpty
        let claimableDropCount = campaign.drops.filter { $0.isClaimable && !$0.isClaimed }.count
        let claimedRewardCount = max(
            campaign.dropsClaimed,
            campaign.drops.filter(\.isClaimed).count
        )
        let remainingRewardCount = max(campaign.totalDrops - claimedRewardCount, 0)
        let isExpired = campaign.isExpired(now: now)
        let combinedProgress = campaign.combinedProgressFraction

        let state: CampaignCardState

        if isExpired {
            state = .expired
        } else if campaign.startDate > now {
            state = .ready
        } else if campaign.isCompleted {
            state = .claimed
        } else if hasBlockedAccount && campaign.hasObtainableRewards {
            state = .blocked
        } else if !activeMiners.isEmpty {
            state = .active
        } else if combinedProgress > 0 {
            state = .inProgress
        } else {
            state = .ready
        }

        return CampaignActivitySnapshot(
            state: state,
            activeMiners: activeMiners,
            claimedAccounts: claimedAccounts,
            needsAuthAccounts: needsAuthAccounts,
            blockedAccounts: blockedAccounts,
            claimableDropCount: claimableDropCount,
            claimedRewardCount: claimedRewardCount,
            remainingRewardCount: remainingRewardCount
        )
    }
}




struct CampaignActivitySnapshot {
    let state: CampaignCardState
    let activeMiners: [MinerManager.ManagedMiner]
    let claimedAccounts: [AccountState]
    let needsAuthAccounts: [AccountState]
    let blockedAccounts: [AccountState]
    let claimableDropCount: Int
    let claimedRewardCount: Int
    let remainingRewardCount: Int
}

struct DropsListRenderContext {
    let filterCounts: DropsFilterCounts
    let groupedCampaigns: [GameAggregate]
    let visibleGroupedCampaigns: [GameAggregate]
    let activityByCampaignId: [String: CampaignActivitySnapshot]
    let renderSignature: [String]
}

private extension DropFilter {
    var tint: Color {
        switch self {
        case .active: .green
        case .prioritised: .purple
        case .needsSetup: .orange
        case .upcoming: .blue
        case .completed: .teal
        case .ended: .gray
        }
    }
}

struct DropsFilterBar: View {
    @Binding var selection: Set<DropFilter>
    let counts: DropsFilterCounts

    var body: some View {
        let allSelected = DropsCampaignFilterRules.allFiltersSelected(in: selection)
        FlowLayout(spacing: 8) {
            chip(
                title: "All", symbol: allSelected ? "checklist.checked" : "checklist",
                tint: .accentColor, count: counts.total, selected: allSelected
            ) {
                selection = DropsCampaignFilterRules.togglingAllFilters(in: selection)
            }
            .help(allSelected ? "Turn all filters off" : "Turn all filters on")
            .accessibilityLabel("All campaign filters")

            Rectangle().fill(.separator).frame(width: 1, height: 20).padding(.vertical, 4)
                .accessibilityHidden(true)

            ForEach(DropFilter.allCases) { option in
                chip(
                    title: option.title, symbol: option.symbol, tint: option.tint,
                    count: counts[option], selected: selection.contains(option)
                ) {
                    selection = selection.symmetricDifference([option])
                }
                .help("Toggle \(option.title) campaigns")
            }
        }
        .padding(.horizontal, 1)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Campaign filters")
    }

    private func chip(
        title: String, symbol: String, tint: Color, count: Int, selected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.85), action)
        } label: {
            HStack(spacing: 5) {
                Image(systemName: symbol)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(selected ? tint : Color.secondary)
                Text(title)
                    .font(.subheadline.weight(.semibold))
                Text(count, format: .number)
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .padding(.horizontal, 5)
                    .frame(minWidth: 18, minHeight: 18)
                    .background((selected ? tint : Color.secondary).opacity(selected ? 0.19 : 0.09), in: Capsule())
            }
            .foregroundStyle(selected ? Color.primary : Color.secondary)
            .padding(.leading, 10)
            .padding(.trailing, 6)
            .padding(.vertical, 5)
            .background(tint.opacity(selected ? 0.13 : 0), in: Capsule())
            .overlay {
                Capsule().strokeBorder(selected ? tint.opacity(0.62) : Color.secondary.opacity(0.22), lineWidth: 1)
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue("\(selected ? "Selected" : "Not selected"), \(count) \(count == 1 ? "campaign" : "campaigns")")
    }
}

struct DropsLoadingSplash: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.controlActiveState) private var controlActiveState

    var body: some View {
        VStack(spacing: 18) {
            ZStack {
                Circle()
                    .fill(Color.green.opacity(0.10))
                    .frame(width: 84, height: 84)

                Circle()
                    .strokeBorder(Color.green.opacity(0.18), lineWidth: 1)
                    .frame(width: 84, height: 84)

                if reduceMotion || controlActiveState == .inactive {
                    loadingSymbol
                } else {
                    loadingSymbol
                        .symbolEffect(.variableColor.cumulative, options: .repeating.speed(0.45))
                        .symbolEffect(.pulse, options: .repeating.speed(0.7))
                }
            }

            VStack(spacing: 6) {
                Text("Loading drops")
                    .font(.headline.weight(.semibold))

                Text("Syncing Twitch campaign data.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 34)
        .padding(.vertical, 30)
        .frame(maxWidth: 420)
        .glassCard()
    }

    private var loadingSymbol: some View {
        Image(systemName: "sparkles.tv")
            .font(.system(size: 34, weight: .semibold))
            .symbolRenderingMode(.hierarchical)
            .foregroundStyle(.green)
            .accessibilityHidden(true)
    }
}


// MARK: - Preview

#Preview("Drops List") {
    DropsListView()
        .environment(NavigationModel(clientId: "preview"))
        .frame(width: 700, height: 680)
}

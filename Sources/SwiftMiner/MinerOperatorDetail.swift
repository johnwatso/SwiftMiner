import SwiftUI
import SwiftMinerCore

struct MinerCampaignProgress: Equatable {
    let currentMinutes: Int
    let requiredMinutes: Int

    var fraction: Double {
        guard requiredMinutes > 0 else { return 0 }
        return min(1, max(0, Double(currentMinutes) / Double(requiredMinutes)))
    }

    var percent: Int {
        Int((fraction * 100).rounded())
    }
}

struct MinerCampaignQueueEntry: Identifiable {
    let campaign: Campaign
    let position: Int
    let status: CampaignActivityStatus
    let progress: MinerCampaignProgress?
    let channelAvailability: GameChannelAvailability?
    /// Advisory only. A missing game-account link never stops the miner from
    /// watching and claiming — `Campaign.canAttemptMining` deliberately leaves
    /// linkage out — it only risks in-game delivery. The queue flags it without
    /// overriding the campaign's real scheduling status.
    let requiresAccountLink: Bool

    var id: String { campaign.id }
}

struct MinerOperatorPresentation {
    let snapshot: MinerActivitySnapshot
    let queue: [MinerCampaignQueueEntry]

    var currentCampaign: Campaign? {
        guard let campaignId = snapshot.now.campaignId else { return nil }
        return queue.first(where: { $0.campaign.id == campaignId })?.campaign
    }

    /// Only a real watch session gets the green bar; a waiting item names the same
    /// campaign but must read as waiting, so it shows its detail line instead.
    var currentProgress: MinerCampaignProgress? {
        guard snapshot.isActivelyWatching, let campaignId = snapshot.now.campaignId else { return nil }
        return queue.first(where: { $0.campaign.id == campaignId })?.progress
    }

    var nextCampaign: Campaign? {
        guard let campaignId = snapshot.upNext?.campaignId else { return nil }
        return queue.first(where: { $0.campaign.id == campaignId })?.campaign
    }

    var thenCampaigns: [Campaign] {
        let excludedIds = Set([snapshot.now.campaignId, snapshot.upNext?.campaignId].compactMap { $0 })
        return queue.lazy
            .map(\.campaign)
            .filter { !excludedIds.contains($0.id) }
            .prefix(2)
            .map { $0 }
    }

    @MainActor
    static func resolve(
        for miner: MinerManager.ManagedMiner,
        priorityGames: [String],
        excludedGames: [String],
        strategy: MiningStrategy,
        includesBadgeAndEmoteCampaigns: Bool,
        ignoredAccountLinkGameIds: [String] = [],
        now: Date = Date()
    ) -> MinerOperatorPresentation {
        // Retained for call-site compatibility. Eligibility is derived from each
        // campaign's own `isTimeActive` state, not a grace period after it ends.
        _ = now
        let snapshot = MinerActivitySnapshot.resolve(
            for: miner,
            priorityGames: priorityGames,
            excludedGames: excludedGames,
            strategy: strategy,
            includesBadgeAndEmoteCampaigns: includesBadgeAndEmoteCampaigns,
            ignoredAccountLinkGameIds: ignoredAccountLinkGameIds
        )

        // Campaign IDs come off the Twitch dashboard fetch merged with inventory,
        // and nothing upstream guarantees the dashboard list is unique. Keeping the
        // first entry is enough here; trapping on a duplicate would take down the app.
        let campaignsById = Dictionary(
            miner.allCampaigns.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let campaigns = snapshot.orderedCampaignIds.compactMap { campaignsById[$0] }

        let queue = campaigns.enumerated().map { index, campaign in
            let gameAvailability = miner.gameChannelAvailability[normalizedKey(campaign.game.name)]
            let campaignAvailability: GameChannelAvailability? = gameAvailability.flatMap { availability in
                guard !availability.hasEligibleChannel
                    || availability.campaignId == nil
                    || availability.campaignId == campaign.id else {
                    return nil
                }
                return availability
            }
            return MinerCampaignQueueEntry(
                campaign: campaign,
                position: index + 1,
                // Queue status describes scheduling, while account-link and
                // subscription warnings remain in Pending. Every resolved future
                // candidate is waiting for its turn, even when delivery setup is pending.
                status: campaign.id == snapshot.now.campaignId && snapshot.isActivelyWatching
                    ? .watching
                    : .waitingForStream,
                progress: aggregateProgress(for: campaign, miner: miner),
                channelAvailability: campaignAvailability,
                requiresAccountLink: miner.needsAccountLink(campaign)
            )
        }

        return MinerOperatorPresentation(
            snapshot: snapshot,
            queue: queue
        )
    }

    @MainActor
    static func aggregateProgress(
        for campaign: Campaign,
        miner: MinerManager.ManagedMiner
    ) -> MinerCampaignProgress? {
        let timedDrops = campaign.drops.filter { $0.requiredMinutes > 0 }
        guard !timedDrops.isEmpty else { return nil }

        let states = Dictionary(
            (miner.stateStore?.dropStates ?? []).map { ($0.dropId, $0) },
            uniquingKeysWith: DropState.preferred
        )

        var current = 0
        var required = 0
        for drop in timedDrops {
            let state = states[drop.id]
            let requiredMinutes = max(
                drop.requiredMinutes,
                max(state?.requiredMinutes ?? 0, drop.progress?.requiredMinutes ?? 0)
            )
            let observedMinutes = max(state?.progressMinutes ?? 0, drop.progress?.currentMinutes ?? 0)
            required += requiredMinutes
            current += drop.isClaimed ? requiredMinutes : min(requiredMinutes, max(0, observedMinutes))
        }

        return MinerCampaignProgress(currentMinutes: current, requiredMinutes: required)
    }

    private static func normalizedKey(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

}

struct MinerOperatorHeader: View {
    @Environment(\.swiftMinerAppearance) private var appearance
    let miner: MinerManager.ManagedMiner
    let health: MinerHealthSnapshot
    let recoveringSession: Bool
    private var displayedHealth: MinerHealthSnapshot.Health {
        recoveringSession ? .recovering : health.health
    }
    /// Profile picture for this miner, resolved from its account-specific source.
    /// Falls back to the initial when neither service has one — an unlinked miner
    /// whose Twitch picture hasn't been fetched yet, say.
    var avatarURL: URL?
    let priorityTitle: String
    let prioritySymbol: String
    let followsSharedPriorities: Bool
    let onSetFollowsSharedPriorities: (Bool) -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 18) {
                identity
                Spacer(minLength: 0)
                statusCluster
            }
            VStack(alignment: .leading, spacing: 12) {
                identity
                statusCluster
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 18)
        .padding(.vertical, 16)
        .tahoeRaisedSurface(cornerRadius: TahoeMetrics.card)
        .accessibilityElement(children: .contain)
    }

    private var identity: some View {
        HStack(spacing: 14) {
            CachedAvatarImage(url: avatarURL) {
                initialAvatar
            }
            .frame(width: 46, height: 46)
            .clipShape(Circle())
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                Text(miner.displayName)
                    .font(.title2.weight(.semibold))
                    .lineLimit(1)

                Label(connectionLabel, systemImage: connectionSymbol)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(connectionTint)
            }
        }
    }

    private var initialAvatar: some View {
        Circle()
            .fill(appearance.prominentFill)
            .overlay {
                Text(initial)
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(.white)
            }
    }

    private var initial: String {
        String(miner.displayName.trimmingCharacters(in: .whitespacesAndNewlines).first ?? "?").uppercased()
    }

    private var statusCluster: some View {
        MinerStatusCluster(
            uptimeStart: miner.isRunning ? miner.workerStartedAt : nil,
            lastPollAt: health.lastSuccessfulPollAt,
            healthTitle: healthTitle,
            healthSymbol: healthSymbol,
            healthTint: healthTint,
            priorityTitle: priorityTitle,
            prioritySymbol: prioritySymbol,
            followsSharedPriorities: followsSharedPriorities,
            onSetFollowsSharedPriorities: onSetFollowsSharedPriorities
        )
    }

    /// The miner's actual health verdict — deliberately *not* `statusLabel`,
    /// which describes current mining activity ("Watching <game>") and belongs
    /// to the sequence card, not here.
    private var healthTitle: String {
        switch displayedHealth {
        case .mining: return "Healthy"
        case .idle: return "Idle"
        case .recovering: return "Recovering"
        case .attention: return "Attention"
        case .stalled: return "Unresponsive"
        case .needsAuth: return "Auth needed"
        case .blocked: return "Blocked"
        }
    }

    private var healthSymbol: String {
        switch displayedHealth {
        case .mining: return "checkmark.circle.fill"
        case .idle: return "pause.circle.fill"
        case .recovering: return "arrow.triangle.2.circlepath.circle.fill"
        case .attention: return "exclamationmark.circle.fill"
        case .stalled: return "exclamationmark.triangle.fill"
        case .needsAuth: return "person.crop.circle.badge.exclamationmark.fill"
        case .blocked: return "xmark.circle.fill"
        }
    }

    private var connectionLabel: String {
        if !miner.isRunning { return "Stopped" }
        if miner.needsAuth { return "Needs authentication" }
        if miner.isStalled { return "Unresponsive" }
        switch displayedHealth {
        case .attention:
            if miner.showsNotEarningAttention { return "Not earning drops" }
            if miner.showsNoRecentActivityAttention { return "No recent activity" }
            return "Checking miner"
        case .recovering:
            return "Recovering"
        case .blocked:
            return "Blocked"
        case .needsAuth:
            return "Needs authentication"
        case .mining, .idle, .stalled:
            return "Online"
        }
    }

    private var connectionSymbol: String {
        switch displayedHealth {
        case .mining, .idle:
            return "checkmark.circle.fill"
        case .recovering:
            return "arrow.triangle.2.circlepath.circle.fill"
        case .attention, .stalled, .needsAuth, .blocked:
            return "exclamationmark.circle.fill"
        }
    }

    private var connectionTint: Color {
        switch displayedHealth {
        case .mining, .idle:
            return .green
        case .recovering:
            return .blue
        case .attention, .stalled, .needsAuth, .blocked:
            return .orange
        }
    }

    private var healthTint: Color {
        switch displayedHealth {
        case .mining: return .green
        case .recovering: return .blue
        case .attention: return .orange
        case .stalled, .needsAuth, .blocked: return .red
        case .idle: return .secondary
        }
    }
}

/// Uptime / Last Poll / Health / Priorities as one grouped cluster of equal-width cells.
///
/// Shared between a single miner's header and the Overview's fleet banner, so
/// the two read identically — the Overview simply passes aggregated values.
/// Both time cells take a `Date` rather than preformatted text so they keep
/// updating on their own; the Overview derives an equivalent date from its
/// average (`now - average`) instead of duplicating the formatting.
struct MinerStatusCluster: View {
    @Environment(\.swiftMinerAppearance) private var appearance
    var uptimeStart: Date?
    var lastPollAt: Date?
    var healthTitle: String
    var healthSymbol: String
    var healthTint: Color
    var priorityTitle: String? = nil
    var prioritySymbol: String = "target"
    var followsSharedPriorities = true
    /// When set, the priority cell becomes a menu with the shared-priorities switch.
    var onSetFollowsSharedPriorities: ((Bool) -> Void)? = nil
    var uptimeLabel: String = "Uptime"
    var lastPollLabel: String = "Last Poll"
    var healthLabel: String = "Health"
    var showsLabels: Bool = true
    /// Widen when the labels are longer than the per-miner defaults.
    var cellWidth: CGFloat = 118

    var body: some View {
        HStack(spacing: 0) {
            MinerStatusCell(
                label: uptimeLabel,
                systemImage: "clock",
                showsLabel: showsLabels,
                width: cellWidth
            ) {
                if let uptimeStart {
                    RelativeDurationText(startDate: uptimeStart)
                } else {
                    Text("—")
                }
            }

            cellDivider

            MinerStatusCell(
                label: lastPollLabel,
                systemImage: "clock.arrow.circlepath",
                showsLabel: showsLabels,
                width: cellWidth
            ) {
                if let lastPollAt {
                    MinerRelativeTimeText(date: lastPollAt)
                } else {
                    Text("Not yet")
                }
            }

            cellDivider

            MinerStatusCell(
                label: healthLabel,
                systemImage: healthSymbol,
                iconTint: healthTint,
                showsLabel: showsLabels,
                width: cellWidth
            ) {
                Text(healthTitle)
                    .foregroundStyle(healthTint)
            }

            if let priorityTitle {
                cellDivider

                if let onSetFollowsSharedPriorities {
                    MinerPrioritySwitchMenu(
                        title: priorityTitle,
                        symbol: prioritySymbol,
                        showsLabel: showsLabels,
                        width: cellWidth,
                        followsSharedPriorities: followsSharedPriorities,
                        onSetFollowsSharedPriorities: onSetFollowsSharedPriorities
                    )
                } else {
                    MinerStatusCell(
                        label: "Priorities",
                        systemImage: prioritySymbol,
                        showsLabel: showsLabels,
                        width: cellWidth
                    ) {
                        Text(priorityTitle)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .frame(height: showsLabels ? 44 : 34)
        .background {
            let shape = RoundedRectangle(cornerRadius: TahoeMetrics.nested, style: .continuous)
            if appearance.usesTintedSurfaces {
                shape.fill(appearance.surface(.secondary, opaque: true))
            } else {
                shape.fill(.background.secondary)
            }
        }
        .overlay {
            RoundedRectangle(cornerRadius: TahoeMetrics.nested, style: .continuous)
                .strokeBorder(.separator.opacity(0.22), lineWidth: 1)
                .allowsHitTesting(false)
        }
        .accessibilityElement(children: .contain)
    }

    private var cellDivider: some View {
        Divider().frame(height: 22)
    }
}

/// Priorities are a switch: follow the shared list, or mine any available
/// campaign without a priority order.
private struct MinerPrioritySwitchMenu: View {
    let title: String
    let symbol: String
    let showsLabel: Bool
    let width: CGFloat
    let followsSharedPriorities: Bool
    let onSetFollowsSharedPriorities: (Bool) -> Void

    var body: some View {
        MinerStatusCell(
            label: "Priorities",
            systemImage: symbol,
            showsLabel: showsLabel,
            width: width,
            containsMenu: true
        ) {
            Menu(title) {
                Toggle("Follow Shared Priorities", isOn: Binding(
                    get: { followsSharedPriorities },
                    set: { onSetFollowsSharedPriorities($0) }
                ))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .accessibilityLabel("Priorities: \(title)")
            .accessibilityHint("Choose whether this miner follows the shared priority list")
        }
    }
}

/// Fleet-wide rollup of the per-miner status values, for the Overview banner.
///
/// Uptime and last poll are averaged across the miners the figure can apply to
/// — only running miners have an uptime, only polled miners have a last poll —
/// and expressed as an equivalent date so the cluster's live formatting works
/// unchanged. Health is not averaged: an average of health states would be
/// meaningless, so it reports how many miners are fine and takes its colour
/// from the worst one, which is the miner worth acting on.
struct MinerFleetStatus {
    var uptimeStart: Date?
    var lastPollAt: Date?
    var healthTitle: String
    var healthSymbol: String
    var healthTint: Color

    @MainActor
    static func make(miners: [MinerManager.ManagedMiner], now: Date = Date()) -> MinerFleetStatus {
        guard !miners.isEmpty else {
            return MinerFleetStatus(
                uptimeStart: nil,
                lastPollAt: nil,
                healthTitle: "No Miners",
                healthSymbol: "person.slash",
                healthTint: .secondary
            )
        }

        let uptimes = miners.compactMap { miner -> TimeInterval? in
            guard miner.isRunning, let started = miner.workerStartedAt else { return nil }
            return max(0, now.timeIntervalSince(started))
        }
        let snapshots = miners.map { MinerHealthSnapshot.make(miner: $0, now: now) }
        let pollAges = snapshots.compactMap { snapshot -> TimeInterval? in
            guard let polled = snapshot.lastSuccessfulPollAt else { return nil }
            return max(0, now.timeIntervalSince(polled))
        }

        // Fleet health describes operational condition, independently of whether
        // miners currently have drops to earn. Surface the most severe condition.
        let conditions = zip(miners, snapshots).map { miner, snapshot in
            MinerAttention.hostRecovery(for: miner, now: now) == nil ? snapshot.health : .recovering
        }
        let representative = conditions.min { severity(of: $0) < severity(of: $1) } ?? .idle

        return MinerFleetStatus(
            uptimeStart: uptimes.isEmpty ? nil : now.addingTimeInterval(-average(uptimes)),
            lastPollAt: pollAges.isEmpty ? nil : now.addingTimeInterval(-average(pollAges)),
            healthTitle: title(for: representative),
            healthSymbol: symbol(for: representative),
            healthTint: tint(for: representative)
        )
    }

    static func title(for health: MinerHealthSnapshot.Health) -> String {
        switch health {
        case .mining, .idle: return "Healthy"
        case .recovering: return "Recovering"
        case .attention: return "Warning"
        case .stalled, .needsAuth, .blocked: return "Error"
        }
    }

    private static func average(_ values: [TimeInterval]) -> TimeInterval {
        guard !values.isEmpty else { return 0 }
        return values.reduce(0, +) / Double(values.count)
    }

    /// Lower is more severe, so `min` selects the state worth surfacing.
    private static func severity(of health: MinerHealthSnapshot.Health) -> Int {
        switch health {
        case .stalled, .needsAuth, .blocked: return 0
        case .attention: return 1
        case .recovering: return 2
        case .idle: return 3
        case .mining: return 4
        }
    }

    private static func symbol(for health: MinerHealthSnapshot.Health) -> String {
        switch health {
        case .mining, .idle: return "checkmark.circle.fill"
        case .recovering: return "arrow.triangle.2.circlepath.circle.fill"
        case .attention: return "exclamationmark.circle.fill"
        case .stalled: return "exclamationmark.triangle.fill"
        case .needsAuth: return "person.crop.circle.badge.exclamationmark.fill"
        case .blocked: return "xmark.circle.fill"
        }
    }

    private static func tint(for health: MinerHealthSnapshot.Health) -> Color {
        switch health {
        case .mining, .idle: return .green
        case .recovering: return .blue
        case .attention: return .orange
        case .stalled, .needsAuth, .blocked: return .red
        }
    }
}

/// One cell of the header status cluster: a leading symbol, a small uppercase
/// label, and the value beneath it. Fixed width so the three cells stay equal
/// regardless of how long any single value renders.
private struct MinerStatusCell<Content: View>: View {
    let label: String
    let systemImage: String
    var iconTint: Color = .secondary
    var showsLabel: Bool = true
    var width: CGFloat = 118
    let containsMenu: Bool
    @ViewBuilder let content: Content

    init(
        label: String,
        systemImage: String,
        iconTint: Color = .secondary,
        showsLabel: Bool = true,
        width: CGFloat = 118,
        containsMenu: Bool = false,
        @ViewBuilder content: () -> Content
    ) {
        self.label = label
        self.systemImage = systemImage
        self.iconTint = iconTint
        self.showsLabel = showsLabel
        self.width = width
        self.containsMenu = containsMenu
        self.content = content()
    }

    var body: some View {
        HStack(spacing: showsLabel ? 7 : 4) {
            Image(systemName: systemImage)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(iconTint)
                .frame(width: 15)

            VStack(alignment: .leading, spacing: 1) {
                if showsLabel {
                    Text(label.uppercased())
                        .font(.system(size: 9, weight: .semibold))
                        .kerning(0.5)
                        .foregroundStyle(.secondary)
                        // A wrapped label pushes its value down and breaks the
                        // cluster's shared baseline.
                        .lineLimit(1)
                }

                content
                    .font(.subheadline.weight(.semibold))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, showsLabel ? 11 : 7)
        .frame(width: showsLabel ? width : 96)
        .accessibilityElement(children: containsMenu ? .contain : .combine)
        .accessibilityLabel(label)
    }
}

/// Relative status times share the Overview's foreground clock policy.
struct MinerRelativeTimeText: View {
    let date: Date
    var countsDown = false

    var body: some View {
        OverviewTimerClock { now, showsSeconds in
            let interval = countsDown ? date.timeIntervalSince(now) : now.timeIntervalSince(date)
            return Text(MinerLiveActivityTimerView.formatElapsed(max(0, interval), showsSeconds: showsSeconds))
        }
    }
}

private struct RelativeDurationText: View {
    let startDate: Date

    var body: some View {
        OverviewTimerClock { now, showsSeconds in
            Text(MinerLiveActivityTimerView.formatElapsed(
                max(0, now.timeIntervalSince(startDate)), showsSeconds: showsSeconds
            ))
        }
    }
}

struct MinerMiningSequenceView: View {
    @Environment(\.swiftMinerAppearance) private var appearance
    let miner: MinerManager.ManagedMiner
    let presentation: MinerOperatorPresentation
    let channelName: String?

    /// Width of the lead artwork; all campaign covers use the same portrait ratio.
    private static let leadArtworkWidth: CGFloat = 76

    var body: some View {
        ViewThatFits(in: .horizontal) {
            // Keep the peer columns aligned while the covers retain their portrait ratio.
            HStack(alignment: .top, spacing: 0) {
                nowColumn.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                separator
                nextColumn.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                separator
                thenColumn.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 16) {
                nowColumn
                Divider()
                nextColumn
                Divider()
                thenColumn
            }
        }
        .padding(18)
        .tahoeCard(tint: appearance.accent.opacity(0.05))
        .accessibilityElement(children: .contain)
    }

    private var separator: some View {
        Divider().padding(.horizontal, 18)
    }

    private var nowColumn: some View {
        SequenceColumn(title: presentation.snapshot.currentSectionTitle) {
            HStack(alignment: .center, spacing: 12) {
                CampaignArtworkThumbnail(
                    url: presentation.currentCampaign?.game.boxArtURL,
                    symbol: presentation.snapshot.now.symbol,
                    size: Self.leadArtworkWidth,
                    tint: presentation.snapshot.now.accent
                )
                VStack(alignment: .leading, spacing: 5) {
                    Text(presentation.snapshot.now.title)
                        .font(.headline)
                        .lineLimit(2)
                    if let subtitle = presentation.snapshot.now.subtitle {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    if let progress = presentation.currentProgress {
                        AnimatedLinearProgressView(value: progress.fraction, tint: .green)
                        HStack {
                            Text("\(progress.currentMinutes) / \(progress.requiredMinutes) minutes watched")
                            Spacer(minLength: 8)
                            Text("\(progress.percent)%")
                                .foregroundStyle(appearance.usesTintedSurfaces ? appearance.accent : Color.primary)
                                .fontWeight(.semibold)
                        }
                        .font(.caption)
                        .monospacedDigit()
                    } else if let detail = presentation.snapshot.now.detail {
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    channelLine
                }
            }
        }
    }

    @ViewBuilder private var channelLine: some View {
        if let channelName, !channelName.isEmpty, miner.status == .watching {
            Label("Watching \(channelName)", systemImage: "play.tv.fill")
                .font(.caption.weight(.medium))
                .foregroundStyle(.green)
                .lineLimit(1)
        }
    }

    private var nextColumn: some View {
        SequenceColumn(title: "Up next") {
            if let item = presentation.snapshot.upNext {
                HStack(alignment: .center, spacing: 12) {
                    CampaignArtworkThumbnail(
                        url: presentation.nextCampaign?.game.boxArtURL,
                        symbol: item.symbol,
                        size: Self.leadArtworkWidth,
                        tint: item.accent
                    )
                    VStack(alignment: .leading, spacing: 4) {
                        // Matches "Currently mining" — the two are peer columns
                        // with equal artwork, so equal type weight too.
                        Text(item.title).font(.headline).lineLimit(1)
                        if let subtitle = item.subtitle {
                            Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                        if let detail = item.detail {
                            Label { Text(detail) } icon: { StatusSymbolImage(item.symbol) }
                                .font(.caption)
                                .foregroundStyle(item.accent)
                                .lineLimit(2)
                        }
                    }
                }
            } else {
                Label("Nothing queued", systemImage: "checkmark.circle")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var thenColumn: some View {
        SequenceColumn(title: "Then") {
            if presentation.thenCampaigns.isEmpty {
                Text("No further campaigns")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(presentation.thenCampaigns) { campaign in
                        HStack(spacing: 9) {
                            CampaignArtworkThumbnail(url: campaign.game.boxArtURL, symbol: "gamecontroller.fill", size: 36)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(campaign.game.name).font(.caption.weight(.semibold)).lineLimit(1)
                                Text(campaign.name).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                    }
                }
            }
        }
    }
}

private struct SequenceColumn<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    init(title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
            // Align the content at the top when another column is taller.
            content
                .frame(maxHeight: .infinity, alignment: .top)
        }
    }
}

struct CampaignArtworkThumbnail: View {
    let url: URL?
    let symbol: String
    let size: CGFloat
    /// Uses the same resolved state tint as the Overview presentation whenever
    /// no campaign artwork is available.
    var tint: Color = .secondary

    private var cornerRadius: CGFloat {
        min(14, size * 0.24)
    }

    var body: some View {
        CampaignCardArtwork(url: url)
            .frame(width: size, height: size * 4 / 3)
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay {
                if url == nil {
                    AnimatedStatusIcon(
                        symbol: symbol,
                        color: tint,
                        size: size * 0.3,
                        weight: .semibold
                    )
                }
            }
    }
}

struct MinerCampaignQueueRow: View {
    @Environment(\.swiftMinerAppearance) private var appearance
    let entry: MinerCampaignQueueEntry
    let compact: Bool

    var body: some View {
        HStack(spacing: 10) {
            Text("\(entry.position)")
                .font(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 24)
                .background(.quaternary, in: Circle())

            Group {
                if entry.status == .watching {
                    AnimatedStatusIcon(
                        symbol: statusSymbol,
                        color: statusTint,
                        size: 12,
                        weight: .semibold
                    )
                } else {
                    StatusSymbolImage(statusSymbol)
                        .font(.system(size: 12, weight: .semibold))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(statusTint)
                }
            }
            .frame(width: 18)

            CampaignArtworkThumbnail(url: entry.campaign.game.boxArtURL, symbol: "gamecontroller.fill", size: 36)

            if compact {
                VStack(alignment: .leading, spacing: 5) {
                    campaignTitle
                    statusView
                    infoView
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                campaignTitle
                statusView
                    .frame(width: 150, alignment: .leading)

                infoView
                    .frame(width: 250, alignment: .leading)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .accessibilityElement(children: .combine)
    }

    private var campaignTitle: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 5) {
                Text(entry.campaign.game.name)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(compact ? 2 : 1)

                if entry.requiresAccountLink {
                    Image(systemName: "link.badge.plus")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.orange)
                        .help(Self.accountLinkAdvisory)
                        .accessibilityLabel(Self.accountLinkAdvisory)
                }
            }
            Text(entry.campaign.name)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(compact ? 2 : 1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var statusView: some View {
        Text(statusLabel)
            .font(.subheadline.weight(.medium))
            .foregroundStyle(statusTint)
            .lineLimit(1)
    }

    /// Only `.watching` and `.waitingForStream` can reach the queue: the candidate
    /// filter already requires `canAttemptMining`, `isTimeActive` and a non-empty
    /// `earnableDrops`, which rules out the upcoming, expired, completed and
    /// subscription-gated statuses.
    @ViewBuilder private var infoView: some View {
        VStack(alignment: .leading, spacing: 3) {
            if entry.status == .watching {
                progressView
            } else {
                Text(channelAvailabilityDetail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if entry.requiresAccountLink {
                Text(Self.accountLinkAdvisory)
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .lineLimit(2)
            }
        }
    }

    @ViewBuilder private var progressView: some View {
        if let progress = entry.progress {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("\(progress.currentMinutes) / \(progress.requiredMinutes) min")
                    Spacer(minLength: 8)
                    Text("\(progress.percent)%")
                        .foregroundStyle(appearance.usesTintedSurfaces ? appearance.accent : Color.secondary)
                }
                .font(.caption.monospacedDigit())
                AnimatedLinearProgressView(value: progress.fraction, tint: .green)
            }
        } else {
            Text("Watching eligible stream")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var statusLabel: String {
        if entry.status == .waitingForStream,
           let availability = entry.channelAvailability {
            guard availability.isFresh() else { return "Pending check" }
            return availability.hasEligibleChannel ? "Ready" : "Waiting"
        }

        return entry.status == .watching ? "Watching" : "Waiting"
    }

    /// Deliberately advisory wording. The miner still watches and claims here; only
    /// in-game delivery depends on the link, and Needs attention owns the mute
    /// control so the queue does not repeat it once per campaign.
    static let accountLinkAdvisory = "Link the game account for in-game delivery"

    private var channelAvailabilityDetail: String {
        guard let availability = entry.channelAvailability else {
            return "Not checked yet — checked when reached"
        }

        let relative = Self.relativeTime(from: availability.checkedAt)
        if availability.isFresh() {
            if availability.hasEligibleChannel {
                return availability.channelName.map { "Eligible: \($0) · verified \(relative)" }
                    ?? "Eligible stream verified \(relative)"
            }
            return "Checked \(relative) — none eligible"
        }
        if availability.hasEligibleChannel {
            return availability.channelName.map { "Last eligible stream: \($0) · \(relative)" }
                ?? "Last check found an eligible stream \(relative)"
        }
        return "Last checked \(relative) — recheck pending"
    }

    private static func relativeTime(from date: Date, now: Date = Date()) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter.localizedString(for: date, relativeTo: now)
    }

    private var statusSymbol: String {
        entry.status == .watching ? "bolt.fill" : WaitingForStreamIcon.symbolName
    }

    private var statusTint: Color {
        if entry.status == .waitingForStream,
           let availability = entry.channelAvailability {
            guard availability.isFresh() else { return .secondary }
            return availability.hasEligibleChannel ? .green : .cyan
        }

        return entry.status == .watching ? .green : .cyan
    }
}

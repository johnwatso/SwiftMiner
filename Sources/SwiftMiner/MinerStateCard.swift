import SwiftUI
import SwiftMinerCore
import AppKit

/// A unified hero card that represents the resolved PrimaryState of a miner.
/// Replaces legacy status badges and scattered state labels with a single story.
struct MinerStateCard: View {
    let miner: MinerManager.ManagedMiner
    var activityCampaigns: [Campaign] = []
    var onAction: (() -> Void)? = nil
    var onDismiss: ((String) -> Void)? = nil

    @Environment(\.swiftMinerAppearance) private var appearance

    private var state: PrimaryState { miner.primaryState }
    private var resolved: ResolvedPrimaryState? { miner.resolvedPrimaryState }
    private var firstActivityCampaign: Campaign? { activityCampaigns.first }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            headerSection

            if case .mining(let progress) = state {
                miningProgressSection(progress)
            } else if case .overriding(_, .some(let progress)) = state {
                miningProgressSection(progress)
            } else if case .blocked(let reasons) = state, reasons.contains(.accountNotLinked) {
                let gameId = resolved?.resolved?.gameId ?? "all"
                actionSection(
                    title: "Action required",
                    subtitle: "Connect your game account to resume earning drops.",
                    buttonTitle: "Link Account",
                    secondaryButtonTitle: "Dismiss",
                    onSecondaryAction: {
                        onDismiss?(gameId)
                    }
                )
            }
        }
        .padding(22)
        .glassCard()
        .shadow(color: .black.opacity(0.07), radius: 6, y: 2)
    }

    private var headerSection: some View {
        HStack(alignment: .center, spacing: 16) {
            AnimatedStatusIcon(symbol: config.icon, color: config.color, size: 44, weight: .bold)

            VStack(alignment: .leading, spacing: 4) {
                Text(config.headline)
                    .font(.title3.weight(.bold))

                if let subtitle = config.subtitle {
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Spacer()
        }
    }

    private func miningProgressSection(_ progress: MiningProgress) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(progress.dropName)
                    .font(.subheadline.weight(.semibold))

                Spacer()

                Text("\(Int(progress.progressFraction * 100))%")
                    .font(.subheadline.weight(.bold))
                    .monospacedDigit()
                    .foregroundStyle(appearance.activityAccent(.green))
            }

            AnimatedLinearProgressView(
                value: progress.progressFraction,
                tint: .green
            )

            HStack {
                Text("\(progress.campaignName)")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Spacer()

                if progress.minutesRemaining > 0 {
                    Text("\(progress.minutesRemaining) min remaining")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Ready to claim!")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.green)
                }
            }
        }
        .padding(14)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: GlassRadius.small, style: .continuous))
    }

    private func actionSection(
        title: String,
        subtitle: String,
        buttonTitle: String,
        secondaryButtonTitle: String? = nil,
        onSecondaryAction: (() -> Void)? = nil
    ) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if let secondaryTitle = secondaryButtonTitle {
                Button {
                    onSecondaryAction?()
                } label: {
                    Text(secondaryTitle)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            Button {
                onAction?()
            } label: {
                Text(buttonTitle)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .tint(.orange)
        }
        .padding(14)
        .background(.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: GlassRadius.small, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: GlassRadius.small, style: .continuous)
                .strokeBorder(.orange.opacity(0.2), lineWidth: 1)
        }
    }

    // MARK: - View Config

    private var config: StateConfig {
        let gameName = resolved?.resolved?.gameName
        if miner.workerState.isRecovering {
            return StateConfig(
                headline: "Recovering...",
                subtitle: "Restarting this miner and restoring Twitch subscriptions.",
                icon: "wrench.and.screwdriver.fill",
                color: .orange
            )
        }

        if miner.isStalled {
            return StateConfig(
                headline: "Miner Unresponsive",
                subtitle: "This miner is not receiving Twitch activity while other miners continue polling.",
                icon: "bolt.horizontal.circle.fill",
                color: .red
            )
        }

        if miner.showsNoRecentActivityAttention {
            return StateConfig(
                headline: "No Recent Activity",
                subtitle: "The worker is running, but liveness signals have gone quiet.",
                icon: "clock.badge.exclamationmark",
                color: .yellow
            )
        }

        if !miner.isRunning {
            if miner.status == .authenticating {
                return StateConfig(
                    headline: "Starting...",
                    subtitle: "Preparing this miner and connecting to Twitch.",
                    icon: "arrow.triangle.2.circlepath",
                    color: .orange
                )
            }
            return StateConfig(
                headline: "Stopped",
                subtitle: "Start this miner to check for and earn drops.",
                icon: "stop.circle.fill",
                color: .secondary
            )
        }

        if miner.status == .fetchingCampaigns {
            return StateConfig(
                headline: "Updating…",
                subtitle: "Checking campaigns and drop progress.",
                icon: "arrow.clockwise",
                color: .blue
            )
        }

        switch state {
        case .blocked(let reasons):
            if reasons.contains(.accountNotLinked) {
                return StateConfig(
                    headline: "Blocked — Account not linked",
                    subtitle: gameName ?? "Link your account to earn drops.",
                    icon: SystemSymbolCompatibility.resolvedName(for: "personalhotspot.slash"),
                    color: .orange
                )
            } else if reasons.contains(.noEligibleCampaign) {
                if let campaign = firstActivityCampaign {
                    return StateConfig(
                        headline: campaign.game.name,
                        subtitle: campaign.activityStatus(for: miner).label,
                        icon: "calendar.badge.checkmark",
                        color: .green
                    )
                }

                return StateConfig(
                    headline: "Up to Date",
                    subtitle: "No drops available for prioritised games.",
                    icon: "calendar.badge.checkmark",
                    color: .green
                )
            } else {
                return StateConfig(
                    headline: gameName.map { "Looking for \($0) streams" } ?? "Looking for Streams",
                    subtitle: "No participating channels are live right now.",
                    icon: WaitingForStreamIcon.symbolName,
                    color: .cyan
                )
            }

        case .ready:
            if let campaign = firstActivityCampaign {
                return StateConfig(
                    headline: "Looking for \(campaign.game.name) streams",
                    subtitle: "Waiting for an eligible live stream.",
                    icon: WaitingForStreamIcon.symbolName,
                    color: .cyan
                )
            }

            return StateConfig(
                headline: "Up to Date",
                subtitle: "No drops available for prioritised games",
                icon: "calendar.badge.checkmark",
                color: .green
            )

        case .mining(let progress):
            return StateConfig(
                headline: "Watching \(progress.gameName)",
                subtitle: nil,
                icon: "bolt.fill",
                color: .green
            )

        case .completed:
            if let campaign = firstActivityCampaign {
                return StateConfig(
                    headline: "All Rewards Completed",
                    subtitle: campaign.game.name,
                    icon: "calendar.badge.checkmark",
                    color: .green
                )
            }

            return StateConfig(
                headline: "All Rewards Completed",
                subtitle: "All currently available drops are completed.",
                icon: "calendar.badge.checkmark",
                color: .green
            )

        case .overriding(let login, let progress):
            if let progress {
                return StateConfig(
                    headline: "Watching \(progress.gameName)",
                    subtitle: "Stream override · @\(login)",
                    icon: "person.fill.viewfinder",
                    color: .indigo
                )
            }

            return StateConfig(
                headline: "Watching @\(login)",
                subtitle: "Stream override active — until they go offline.",
                icon: "person.fill.viewfinder",
                color: .indigo
            )
        }
    }

    private struct StateConfig {
        let headline: String
        let subtitle: String?
        let icon: String
        let color: Color
    }
}

// MARK: - Per-Miner Activity Card

enum MinerActivityCardProminence {
    case compact
    case expanded
}

struct MinerActivityCard: View {
    let miner: MinerManager.ManagedMiner
    var prominence: MinerActivityCardProminence = .compact
    var onSelect: (() -> Void)? = nil
    var onEditNickname: (() -> Void)? = nil
    var onClearNickname: (() -> Void)? = nil
    var onOverrideStream: (() -> Void)? = nil
    var onClearStreamOverride: (() -> Void)? = nil

    @Environment(NavigationModel.self) private var navigation
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.swiftMinerAppearance) private var appearance
    private var settings: Settings { .shared }
    @State private var activityRefreshPulse = Date()
    @State private var streamOverrideEditor: MinerStreamOverridePresentation?
    @State private var nicknameEditor: MinerNicknameEditorPresentation?

    private var snapshot: MinerActivitySnapshot {
        _ = activityRefreshPulse
        return MinerActivitySnapshot.resolve(
            for: miner,
            priorityGames: settings.priorityGames,
            excludedGames: settings.excludedGames,
            strategy: settings.miningStrategy,
            includesBadgeAndEmoteCampaigns: settings.enableBadgesEmotes,
            ignoredAccountLinkGameIds: settings.activeIgnoredWarnings
                .filter { $0.hasPrefix("\(miner.accountId):") && $0.hasSuffix(":accountLink") }
                .compactMap { $0.components(separatedBy: ":").dropFirst().first }
        )
    }

    private var isExpanded: Bool {
        prominence == .expanded
    }

    private func effectiveAccent(_ color: Color) -> Color {
        appearance.activityAccent(color)
    }

    var body: some View {
        // Resolve the activity snapshot once per render. `MinerActivitySnapshot.resolve`
        // is expensive and was previously recomputed on every access (~10+ times per
        // render, multiplied by every miner card on screen).
        let snap = snapshot
        return VStack(alignment: .leading, spacing: isExpanded ? 14 : 10) {
            header(snap: snap)

            if isExpanded {
                VStack(alignment: .leading, spacing: 7) {
                    ActivityLabel("Current Status", color: .secondary)
                    currentActivity(snap: snap)
                }
            } else {
                // No "Current Status" heading on a compact card: the status is the
                // largest line on it, and the heading cost a line to say so.
                currentActivity(snap: snap)
            }

            if isExpanded {
                Divider()
                    .opacity(0.45)

                VStack(alignment: .leading, spacing: 6) {
                    ActivityLabel("Up Next", color: .secondary)

                    if let next = snap.upNext {
                        nextActivity(next)
                    } else {
                        emptyNextActivity
                    }
                }
                .opacity(0.82)
            } else {
                compactUpNext(snap.upNext)
                    .opacity(0.82)
            }

            if prominence == .expanded, !snap.blockedPriority.isEmpty {
                Divider()
                    .opacity(0.6)

                blockedPriorityList(snap: snap)
            }
        }
        .padding(isExpanded ? 18 : 14)
        // Compact cards reserve every slot they can ever fill — progress bar,
        // detail, live indicator, up next — so a miner changing state redraws
        // inside its own card instead of resizing the grid row and moving the
        // rest of the page. Expanded cards own the whole detail pane, where
        // nothing below them has to hold still, and fit their content.
        .frame(
            maxWidth: .infinity,
            maxHeight: prominence == .compact ? .infinity : nil,
            alignment: .topLeading
        )
        .glassCard()
        // Overview updates content in place. Only expanded details animate their
        // changing structure; a polling update must not animate the whole grid.
        .animation(
            reduceMotion || !isExpanded ? nil : .smooth(duration: 0.34),
            value: MinerActivityCardLayout(snap)
        )
        .contentShape(RoundedRectangle(cornerRadius: GlassRadius.medium, style: .continuous))
        .onTapGesture {
            onSelect?()
        }
        .contextMenu {
            minerContextMenu
        }
        .task(id: miner.id) {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15 * 1_000_000_000)
                activityRefreshPulse = Date()
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(miner.displayName), \(snap.currentSectionTitle), \(snap.now.title)")
        .sheet(item: $streamOverrideEditor) { presentation in
            MinerStreamOverrideSheet(miner: presentation.miner, navigation: navigation)
        }
        .sheet(item: $nicknameEditor) { presentation in
            MinerNicknameEditorSheet(miner: presentation.miner, navigation: navigation)
        }
    }

    private func header(snap: MinerActivitySnapshot) -> some View {
        // On Overview the account is what the reader is looking for first, and the
        // status symbol is how they find the one card that needs them — so both
        // carry more weight than the status text below. Miner details keeps the
        // lighter pairing: there the account is already named by the page.
        HStack(alignment: .center, spacing: isExpanded ? 8 : 9) {
            AnimatedStatusIcon(
                symbol: snap.now.symbol,
                color: snap.now.accent,
                size: isExpanded ? 17 : 21,
                weight: isExpanded ? .medium : .bold
            )

            Text(miner.displayName)
                .font(isExpanded ? .title3.weight(.semibold) : .title2.weight(.bold))
                .lineLimit(1)

            Spacer(minLength: 8)
        }
    }

    @ViewBuilder
    private var minerContextMenu: some View {
        Button(action: handleOverrideStream) {
            Label("Override Stream...", systemImage: "person.fill.viewfinder")
        }

        if miner.streamOverrideLogin != nil {
            Button(action: handleClearStreamOverride) {
                Label("Stop Stream Override", systemImage: "xmark.circle")
            }
        }

        Button(action: handleEditNickname) {
            Label(miner.nickname == nil ? "Add Nickname" : "Edit Nickname", systemImage: "pencil")
        }

        if miner.nickname != nil {
            Button(action: handleClearNickname) {
                Label("Clear Nickname", systemImage: "xmark.circle")
            }
        }
    }

    private func handleOverrideStream() {
        if let onOverrideStream {
            onOverrideStream()
        } else {
            streamOverrideEditor = MinerStreamOverridePresentation(miner: miner)
        }
    }

    private func handleClearStreamOverride() {
        if let onClearStreamOverride {
            onClearStreamOverride()
        } else {
            Task { await navigation.minerManager.clearStreamOverride(minerId: miner.id) }
        }
    }

    private func handleEditNickname() {
        if let onEditNickname {
            onEditNickname()
        } else {
            nicknameEditor = MinerNicknameEditorPresentation(miner: miner)
        }
    }

    private func handleClearNickname() {
        if let onClearNickname {
            onClearNickname()
        } else {
            Task { await navigation.minerManager.updateMinerNickname(minerId: miner.id, nickname: nil) }
        }
    }

    private func currentActivity(snap: MinerActivitySnapshot) -> some View {
        VStack(alignment: .leading, spacing: isExpanded ? 4 : 6) {
            // Game and campaign lead; the drop's own artwork sits opposite them
            // so the card keeps one identity per side and the progress bar below
            // still spans the full width.
            HStack(alignment: isExpanded ? .top : .center, spacing: 10) {
                VStack(alignment: .leading, spacing: isExpanded ? 4 : 2) {
                    // Game over campaign, set tight like a track's album over its
                    // artist. Compact used to reserve a second title line to hold
                    // every card level, but the 46pt artwork opposite already
                    // floors the row — so the reserved line only ever showed as a
                    // gap under a one-line game name.
                    Text(snap.now.title)
                        .contentTransition(.opacity)
                        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: snap.now.title)
                        .font(.title3.weight(.semibold))
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)

                    if isExpanded {
                        if let subtitle = snap.now.subtitle {
                            Text(subtitle)
                                .contentTransition(.opacity)
                                .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: subtitle)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    } else {
                        // One line, reserved. Two lines held the card's shape just
                        // as well but spent height on a campaign name most cards
                        // fit anyway; the full text is on hover.
                        HStack(spacing: 6) {
                            Text(snap.now.subtitle ?? "")
                                .contentTransition(.opacity)
                                .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: snap.now.subtitle)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .lineLimit(1, reservesSpace: true)
                                .help(snap.now.subtitle ?? "")

                            if snap.showsLimitedChannelsBadge {
                                Text("Limited")
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(.quaternary, in: Capsule())
                                    .fixedSize()
                                    .help("Only approved channels count for this campaign.")
                                    .accessibilityLabel("Limited to approved channels")
                            }
                        }
                    }
                }

                Spacer(minLength: 0)

                // Miner details still shows the drop's artwork. The compact card
                // does not: it repeated what the game name already says, and at
                // 46pt it set the row's height.
                //
                // Dropping it is also what keeps the grid level. The title no
                // longer reserves a second line, so a card is only taller than
                // its neighbours if the title wraps — and giving the text the
                // card's full width is what stops that. At the narrowest column
                // the grid allows (300 minus 14pt padding either side = 272pt),
                // the longest status the app can show, "Blocked — Authentication
                // expired", measures 239.9pt. Anything wordier than roughly that
                // wraps and stands its card taller than its neighbours.
                if isExpanded, let artworkURL = snap.now.artworkURL {
                    MinerActivityArtwork(url: artworkURL, size: 54)
                }
            }

            if let progress = snap.now.progressFraction {
                progressRow(progress: progress, percent: snap.now.progressPercent, accent: snap.now.accent)
            }

            if let detail = snap.now.detail {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(isExpanded ? "" : detail)
            }

            // A known drop already shows cumulative watched time across every source.
            // Keep the session-only stopwatch for pure watch overrides, where no drop total exists.
            // Miner details can afford both lines; a compact card has room for one,
            // and the countdown is the one that answers "is this thing still alive".
            if let recovery = snap.hostRecovery {
                MinerSessionRecoveryTimer(renewal: recovery, retryAt: miner.integrityRetryAt)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if isExpanded {
                if let deadline = nextCheckDeadline {
                    MinerNextCheckView(deadline: deadline, lastCheckedAt: miner.lastCampaignRefreshAt)
                }

                if snap.now.progressFraction == nil, let anchor = liveActivityAnchor {
                    MinerLiveActivityTimerView(
                        anchor: anchor,
                        accent: effectiveAccent(snap.now.accent)
                    )
                }
            } else if let deadline = nextCheckDeadline {
                MinerNextCheckView(deadline: deadline, lastCheckedAt: miner.lastCampaignRefreshAt)
                    .padding(.top, 2)
            } else if snap.now.progressFraction == nil, let anchor = liveActivityAnchor {
                MinerLiveActivityTimerView(
                    anchor: anchor,
                    accent: effectiveAccent(snap.now.accent)
                )
            }

            if !isExpanded {
                compactBallast(snap: snap)
            }
        }
    }

    /// Hidden copies of the compact rows this miner has nothing to put in,
    /// parked at the foot of the block.
    ///
    /// Reserving each row where it belongs kept the card one height, but an idle
    /// miner then showed the gap in the middle of its own card, between what it
    /// was saying and the line below — it read as something failing to load. The
    /// rows are the same rows, so the height is identical to the pixel; they are
    /// simply all collected under the content, where the slack reads as the
    /// card's own bottom margin and every card's footer still lines up.
    @ViewBuilder
    private func compactBallast(snap: MinerActivitySnapshot) -> some View {
        if snap.now.progressFraction == nil {
            progressRow(progress: 0, percent: 0, accent: snap.now.accent)
                .hidden()
        }

        if snap.now.detail == nil {
            Text(" ")
                .font(.caption)
                .lineLimit(1)
                .hidden()
        }

        if snap.hostRecovery == nil, nextCheckDeadline == nil, snap.now.progressFraction != nil || liveActivityAnchor == nil {
            Text(" ")
                .font(.caption.monospacedDigit())
                .lineLimit(1)
                .padding(.top, 2)
                .hidden()
        }
    }

    /// The progress bar and its percentage, factored out so the compact card can
    /// draw the identical row hidden when there is no progress to report. Anything
    /// that reserves height by guessing at a constant drifts the moment the row's
    /// own type or spacing changes; this cannot.
    private func progressRow(progress: Double, percent: Int?, accent: Color) -> some View {
        HStack(spacing: 8) {
            AnimatedLinearProgressView(value: progress, tint: accent)

            // Reads as the bar's own value rather than metadata below
            // it, and comes off the same fraction the bar is drawn
            // from, so the two can never disagree. The fixed width
            // keeps every card's bar ending on the same line.
            if let percent {
                Text("\(percent)%")
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(effectiveAccent(accent))
                    .frame(width: 32, alignment: .trailing)
                    // Rolls to the new figure alongside the bar's own
                    // sweep rather than snapping while the bar glides.
                    .contentTransition(.numericText())
                    .animation(
                        reduceMotion ? nil : .smooth(duration: 0.4),
                        value: percent
                    )
            }
        }
        .padding(.top, isExpanded ? 0 : 2)
    }

    /// When the miner is actively watching a stream, the timestamp the live timer counts from.
    /// `statusChangedAt` only moves on a real status transition, so it tracks the current watch
    /// session. Returns nil unless the miner is genuinely watching — searching for a stream,
    /// fetching campaigns, idle, blocked, paused, or unresponsive all hide the timer.
    private var liveActivityAnchor: Date? {
        guard miner.isRunning, !miner.needsAuth, !miner.isStalled, miner.isHealthy else { return nil }
        guard miner.status == .watching else { return nil }
        return miner.statusChangedAt
    }

    /// When an idle miner will next look for work, if it is waiting and the wait has not
    /// already elapsed. Anything the user should act on — unresponsive, recovering, needing
    /// auth — has its own wording and must not be softened into "waiting, all fine".
    private var nextCheckDeadline: Date? {
        guard miner.isRunning, !miner.needsAuth, !miner.isStalled, !miner.workerState.isRecovering else { return nil }
        guard let deadline = miner.nextCampaignCheckAt, deadline > Date() else { return nil }
        return deadline
    }

    private func nextActivity(_ item: MinerActivityItem) -> some View {
        HStack(alignment: .center, spacing: 9) {
            AnimatedStatusIcon(symbol: item.symbol, color: item.accent, size: 12, weight: .semibold)
                .frame(width: 16, height: 16)

            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)

                if let subtitle = item.subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                if let detail = item.detail {
                    Text(detail)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 6)
        }
    }

    private var emptyNextActivity: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "clock")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
                .frame(width: 18, height: 18)

            Text("No likely follow-up yet")
                .font(.subheadline)
                .foregroundStyle(.secondary)

            Spacer(minLength: 6)
        }
    }

    /// Up Next on one line, heading and item together. As a section it cost a
    /// divider, a heading and two more lines to name a single game — roughly a
    /// quarter of a compact card. The line is always drawn, so a queue that
    /// empties still cannot change the card's height.
    private func compactUpNext(_ item: MinerActivityItem?) -> some View {
        HStack(spacing: 6) {
            ActivityLabel("Up Next", color: .secondary)

            if let item {
                AnimatedStatusIcon(symbol: item.symbol, color: item.accent, size: 9, weight: .semibold)
                    .frame(width: 14, height: 14)

                Text(item.title)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                    .help(item.subtitle ?? item.title)
            } else {
                Text("Nothing queued")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 0)
        }
    }

    private func blockedPriorityList(snap: MinerActivitySnapshot) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ActivityLabel("Needs Linking", color: .orange)

            ForEach(snap.blockedPriority) { item in
                HStack(alignment: .center, spacing: 10) {
                    StatusSymbolImage(item.symbol)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(effectiveAccent(item.accent))
                        .frame(width: 18, height: 18)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.title)
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1)

                        Text(item.subtitle ?? "Account not linked")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 6)
                }
            }
        }
    }

}

/// Everything about a snapshot that changes a miner card's shape.
///
/// Deliberately not the whole snapshot, and deliberately not the progress
/// fraction: the bar and the percentage animate themselves, and keying the whole
/// card off a value that ticks constantly would leave it permanently in motion.
/// What belongs here is structure — which sections exist, and what the lines of
/// text say — because those are what change the card's height and shove
/// everything below it.
private struct MinerActivityCardLayout: Equatable {
    let nowID: String
    let title: String
    let subtitle: String?
    let detail: String?
    let showsLimitedChannelsBadge: Bool
    let hasProgress: Bool
    let hasArtwork: Bool
    let upNextID: String?
    let upNextTitle: String?
    let blockedCount: Int

    init(_ snapshot: MinerActivitySnapshot) {
        nowID = snapshot.now.id
        title = snapshot.now.title
        subtitle = snapshot.now.subtitle
        detail = snapshot.now.detail
        showsLimitedChannelsBadge = snapshot.showsLimitedChannelsBadge
        hasProgress = snapshot.now.progressFraction != nil
        hasArtwork = snapshot.now.artworkURL != nil
        upNextID = snapshot.upNext?.id
        upNextTitle = snapshot.upNext?.title
        blockedCount = snapshot.blockedPriority.count
    }
}

/// The artwork for the drop a miner is currently progressing.
///
/// Loads through the shared campaign artwork cache — the same memory/disk store
/// the Drops feed reads — so a card costs no extra fetch. Nothing is drawn until
/// an image is actually available: a drop Twitch published no art for simply has
/// no thumbnail rather than a broken frame.
struct MinerActivityArtwork: View {
    let url: URL?
    var size: CGFloat = 46

    @State private var loadedArtwork: LoadedCampaignArtwork?

    private var resolvedURL: URL? { url?.highResolutionArtworkURL }

    private var displayedImage: NSImage? {
        guard loadedArtwork?.url == resolvedURL else { return nil }
        return loadedArtwork?.image
    }

    var body: some View {
        Group {
            if let displayedImage {
                Image(nsImage: displayedImage)
                    .resizable()
                    .interpolation(.high)
                    // Reward art is square, box art is portrait; fitting keeps
                    // either one honest rather than cropping it to a badge.
                    .aspectRatio(contentMode: .fit)
            } else {
                // Holds the slot while the image loads so the card does not
                // reflow underneath the user.
                Color.clear
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: GlassRadius.artwork, style: .continuous))
        .task(id: resolvedURL) {
            guard let resolvedURL else {
                loadedArtwork = nil
                return
            }

            let image = await CampaignArtworkCache.shared.image(for: resolvedURL)
            guard !Task.isCancelled else { return }
            loadedArtwork = image.map { LoadedCampaignArtwork(url: resolvedURL, image: $0) }
        }
        .accessibilityHidden(true)
    }
}

private struct ActivityLabel: View {
    let text: String
    let color: Color

    init(_ text: String, color: Color) {
        self.text = text
        self.color = color
    }

    var body: some View {
        Text(text.uppercased())
            .font(.caption2.weight(.bold))
            .foregroundStyle(color)
    }
}

/// The system linear bar loses its tint when the window is inactive.
private struct AtomicProgressStyle: ProgressViewStyle {
    let appearance: SwiftMinerAppearance

    func makeBody(configuration: Configuration) -> some View {
        Capsule()
            .fill(appearance.accent.opacity(0.15))
            .frame(height: 8)
            .overlay(alignment: .leading) {
                GeometryReader { proxy in
                    Capsule()
                        .fill(appearance.progressFill)
                        .frame(width: proxy.size.width * (configuration.fractionCompleted ?? 0))
                }
            }
    }
}

struct AnimatedLinearProgressView: View {
    @Environment(\.swiftMinerAppearance) private var appearance
    let value: Double
    let tint: Color
    var duration: Double = 0.65

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(value: Double, tint: Color, duration: Double = 0.65) {
        self.value = value
        self.tint = tint
        self.duration = duration
    }

    private var clampedValue: Double {
        min(1, max(0, value))
    }

    var body: some View {
        // Drawn straight from `value` rather than a mirrored @State copy. The
        // copy only moved when onChange fired, and a change it missed left the
        // bar frozen near empty while the percent beside it read 100%.
        let progress = ProgressView(value: clampedValue)
        Group {
            if appearance.usesTintedSurfaces && tint == .green {
                progress.progressViewStyle(AtomicProgressStyle(appearance: appearance))
                    .frame(height: 15) // Match the native linear control’s layout height.
            } else {
                progress.progressViewStyle(.linear).tint(tint)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: duration), value: clampedValue)
    }
}

/// "Next check in 3 minutes" for a miner idle with nothing eligible to mine.
///
/// That is the ordinary state now, not the exception, and the engine publishes nothing at
/// all while it waits — so the row sat perfectly still for minutes and read as stuck. The
/// reported symptom was exactly that: clicking a miner to find out whether it was alive,
/// which forced an off-cadence refresh and made the click look like the cure.
///
/// A bounded clock refreshes only this label every 15 seconds while foregrounded.
struct MinerNextCheckView: View {
    let deadline: Date
    let lastCheckedAt: Date?

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "clock")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.tertiary)

            HStack(spacing: 0) {
                Text("Next check in ")
                MinerRelativeTimeText(date: deadline, countsDown: true)
            }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .help(helpText)
    }

    private var helpText: String {
        guard let lastCheckedAt else {
            return "This miner has nothing eligible to mine and is waiting for the next campaign check."
        }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        let checked = formatter.localizedString(for: lastCheckedAt, relativeTo: Date())
        return "Nothing eligible to mine. Campaigns were last checked \(checked)."
    }
}

/// A shared live-session clock used anywhere miner activity is presented.
/// Drop progress remains Twitch's cumulative verified total; this clock only
/// describes how long the current uninterrupted watch session has been active.
struct MinerLiveActivityTimerView: View {
    let anchor: Date
    let accent: Color
    var label: String? = nil

    var body: some View {
        OverviewTimerClock { now, showsSeconds in
            timerContent(at: now, showsSeconds: showsSeconds)
        }
    }

    private func timerContent(at date: Date, showsSeconds: Bool) -> some View {
        let elapsed = max(0, date.timeIntervalSince(anchor))
        return HStack(spacing: 5) {
            PulsingActivityDot(color: accent)

            Image(systemName: "timer")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.tertiary)

            if let label {
                Text(label)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Text(Self.formatElapsed(elapsed, showsSeconds: showsSeconds))
                .font(.caption.weight(.medium).monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .padding(.top, 2)
        .accessibilityLabel("\(label ?? "Active") for \(Self.formatElapsed(elapsed, showsSeconds: showsSeconds))")
    }

    static func formatElapsed(_ interval: TimeInterval, showsSeconds: Bool = true) -> String {
        let total = Int(interval)
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let seconds = total % 60
        if !showsSeconds {
            return hours > 0 ? String(format: "%d:%02d", hours, minutes) : "\(minutes) min"
        }
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%02d:%02d", minutes, seconds)
    }
}

/// Update seconds while the view is open, then switch to minute precision.
struct OverviewTimerClock<Content: View>: View {
    @State private var showsSeconds = true
    let content: (Date, Bool) -> Content

    var body: some View {
        TimelineView(.periodic(from: .now, by: showsSeconds ? 1 : 60)) { context in
            content(context.date, showsSeconds)
        }
        .task {
            showsSeconds = true
            do {
                try await Task.sleep(for: .seconds(600))
                showsSeconds = false
            } catch {
                // SwiftUI cancels the task when the view disappears.
            }
        }
    }
}

/// A small dot that gently pulses to signal the miner is alive and working.
private struct PulsingActivityDot: View {
    let color: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.controlActiveState) private var controlActiveState

    var body: some View {
        if reduceMotion || controlActiveState == .inactive {
            dot
        } else {
            dot.phaseAnimator([false, true]) { content, pulsing in
                content
                    .opacity(pulsing ? 0.3 : 1.0)
                    .scaleEffect(pulsing ? 0.82 : 1.0)
            } animation: { _ in
                .easeInOut(duration: 0.9)
            }
        }
    }

    private var dot: some View {
        Circle()
            .fill(color)
            .frame(width: 7, height: 7)
    }
}

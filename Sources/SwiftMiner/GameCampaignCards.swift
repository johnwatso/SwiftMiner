// Grouped game deck cards, reward cards, and hover popovers for the Drops list.
import SwiftUI
import SwiftMinerCore

/// A grouped game card can contain an unfinished campaign and an older campaign whose
/// reward is already claimed but still inside its advertised window. The unfinished state
/// must win; otherwise the whole game card falsely reads "claimed · not linked".
func dropsCardAccountStatusPriority(_ status: AccountMiningStatus) -> Int {
    switch status {
    case .needsAuth: return 0
    case .blocked: return 1
    case .mining: return 2
    case .ready: return 3
    case .claimedUnlinked: return 4
    case .idle: return 5
    case .claimed: return 6
    }
}

/// `claimedDropCount > 0` means a campaign has started paying out, not that it is finished.
/// Keep the near-complete fallback for older snapshots that predate `claimedUnlinked`, but do
/// not let one claimed tier turn a partially complete campaign into a delivery-only state.
func isDropsCardClaimedButNotLinked(_ account: AccountState) -> Bool {
    account.miningStatus == .claimedUnlinked
        || (account.miningStatus == .blocked && (account.progressFraction ?? 0) >= 0.995)
}

/// Completion is a campaign-level state. A non-zero claimed count only proves that one
/// reward tier completed, which is not enough for a grouped card to say the miner is done.
func isDropsCardCompleted(_ account: AccountState) -> Bool {
    account.miningStatus == .claimed
        || isDropsCardClaimedButNotLinked(account)
}

/// Collapse duplicate/region campaign rewards without discarding a later account's
/// claim or progress, then apply the selected-miner projection when one is active.
func dropsCardDisplayRewards(
    from drops: [DropViewData],
    selectedAccountID: String?
) -> [DropViewData] {
    var indexByIdentity: [String: Int] = [:]
    var merged: [DropViewData] = []

    for drop in drops {
        let identity = drop.name.isEmpty
            ? drop.id
            : "\(drop.name.lowercased())|\(drop.requiredMinutes)"

        if let index = indexByIdentity[identity] {
            merged[index] = merged[index].merging(with: drop)
        } else {
            indexByIdentity[identity] = merged.count
            merged.append(drop)
        }
    }

    guard let selectedAccountID else { return merged }
    return merged.map { $0.projected(forAccountID: selectedAccountID) }
}

/// A single list feeds the completion count, the visible rows and the inspector.
/// Finishing one tier (or reaching the watch time before a claim) isn't delivery.
struct DropsMinerSummary {
    let accounts: [AccountState]
    let completed: Int

    static let inlineLimit = 6
    var isComplete: Bool { !accounts.isEmpty && completed == accounts.count }
    var visibleAccounts: ArraySlice<AccountState> { accounts.prefix(Self.inlineLimit) }
    var hiddenCount: Int { accounts.count - visibleAccounts.count }
    var completionText: String {
        if isComplete { return accounts.count == 1 ? "Completed" : "All \(completed) completed" }
        return "\(completed) of \(accounts.count) completed"
    }

    init(accounts: [AccountState], selectedAccountID: String?) {
        let scoped = accounts.filter { selectedAccountID == nil || $0.accountId == selectedAccountID }
        let merged = Dictionary(scoped.map { ($0.accountId, $0) }, uniquingKeysWith: Self.preferred)
        self.accounts = merged.values.sorted {
            let lhs = dropsCardAccountStatusPriority($0.miningStatus)
            let rhs = dropsCardAccountStatusPriority($1.miningStatus)
            if lhs != rhs { return lhs < rhs }
            return $0.username.localizedCaseInsensitiveCompare($1.username) == .orderedAscending
        }
        // A claim awaiting a game link still needs a visible row.
        completed = self.accounts.filter { $0.miningStatus == .claimed }.count
    }

    private static func preferred(_ lhs: AccountState, _ rhs: AccountState) -> AccountState {
        let lhsOrder = dropsCardAccountStatusPriority(lhs.miningStatus)
        let rhsOrder = dropsCardAccountStatusPriority(rhs.miningStatus)
        if lhsOrder != rhsOrder { return lhsOrder < rhsOrder ? lhs : rhs }
        if (lhs.progressFraction ?? 0) != (rhs.progressFraction ?? 0) {
            return (lhs.progressFraction ?? 0) > (rhs.progressFraction ?? 0) ? lhs : rhs
        }
        return lhs.claimedDropCount >= rhs.claimedDropCount ? lhs : rhs
    }
}

// MARK: - Grouped Game Card

struct GameCampaignDeckCard: View {
    let group: GameAggregate
    let selectedAccountId: String?
    var stackMinerDetails = false
    let activityProvider: (CampaignViewData) -> CampaignActivitySnapshot

    @State private var isHovered = false
    @State private var showingInspectorPopover = false
    @Environment(\.swiftMinerAppearance) private var appearance
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var campaignGame: Game {
        Game(id: group.campaigns.first?.campaign.gameId ?? "", name: group.gameName, boxArtURL: group.artworkURL)
    }

    private var minerSummary: DropsMinerSummary {
        var accounts: [AccountState] = []
        for entry in group.campaigns {
            let campaign = entry.campaign
            let active = activityProvider(campaign).activeMiners
            let subOnly = campaign.hasOnlySubscriptionRequiredRewards
            for account in campaign.accountStates {
                // Keep the same muted warnings out of the roster. A claimed but
                // undeliverable reward always needs to remain visible.
                if !isDropsCardCompleted(account) {
                    let settings = Settings.shared
                    if account.miningStatus == .blocked,
                       settings.isIgnoringAccountLinkWarnings(for: account.accountId, gameId: campaign.gameId ?? "") ||
                       settings.isIgnoringAccountLinkWarnings(for: account.accountId, gameId: "all") { continue }
                    if subOnly,
                       settings.isIgnoringSubscriptionRequiredWarnings(for: account.accountId, campaignId: campaign.id) { continue }
                }
                accounts.append(account)
            }

            // The live worker may start watching before the cached feed catches up.
            for miner in active where !campaign.isExpired() {
                let account = campaign.accountStates.first { $0.accountId == miner.accountId }
                guard account == nil || account?.miningStatus == .ready || account?.miningStatus == .idle else { continue }
                accounts.append(AccountState(
                    accountId: miner.accountId, username: miner.username, initials: String(miner.username.prefix(1)),
                    miningStatus: .mining, claimedDropCount: account?.claimedDropCount ?? 0,
                    progressFraction: account?.progressFraction
                ))
            }
        }
        return DropsMinerSummary(accounts: accounts, selectedAccountID: selectedAccountId)
    }

    private var campaignExpiryText: String {
        guard let campaign = group.campaigns.first?.campaign else { return "" }
        if campaign.isExpired() { return "Ended" }
        if campaign.startDate > Date() {
            return "Starts \(campaign.startDate.formatted(date: .abbreviated, time: .omitted))"
        }
        return campaign.endDate.timeIntervalSinceNow.formattedRemaining
    }

    var body: some View {
        let miners = minerSummary
        let drops = dropsCardDisplayRewards(
            from: group.campaigns.flatMap(\.campaign.drops), selectedAccountID: selectedAccountId
        )
        let layout = stackMinerDetails ? AnyLayout(VStackLayout(spacing: 14)) : AnyLayout(HStackLayout(spacing: 16))

        Group {
            if miners.isComplete {
                completedCard(miners, drops: drops)
            } else {
                layout {
                    campaignDetails(drops, accounts: miners.accounts)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if miners.accounts.isEmpty {
                        fallbackStatus
                    } else {
                        if stackMinerDetails {
                            Divider()
                        } else {
                            Divider().frame(height: miners.accounts.count > 4 ? 125 : 108)
                        }
                        minerPanel(miners)
                            .frame(width: stackMinerDetails ? nil : 330)
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, miners.isComplete ? 12 : 15)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            if appearance.usesTintedSurfaces {
                AppearanceRoundedSurface(role: .secondary, cornerRadius: TahoeMetrics.card)
            } else {
                RoundedRectangle(cornerRadius: TahoeMetrics.card, style: .continuous).fill(.thinMaterial)
            }
        }
        .overlay {
            if isHovered || !appearance.usesTintedSurfaces {
                RoundedRectangle(cornerRadius: TahoeMetrics.card, style: .continuous)
                    .strokeBorder(.primary.opacity(isHovered ? 0.18 : 0.09), lineWidth: 0.8)
                    .allowsHitTesting(false)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: isHovered)
        .onHover { isHovered = $0 }
        .contextMenu {
            Button {
                Settings.shared.setGamePreference(campaignGame, state: .preferred)
            } label: {
                Label("Prioritise Game", systemImage: "star")
            }
            Button {
                Settings.shared.setGamePreference(campaignGame, state: .excluded)
            } label: {
                Label("Exclude Game", systemImage: "minus.circle")
            }
        }
    }

    @ViewBuilder private var fallbackStatus: some View {
        // Older cached feeds can arrive before any account snapshots.
        switch group.aggregateState {
        case .completed: Label("Completed", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        case .actionRequired: Label("Needs setup", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        case .inProgress: Label("In progress", systemImage: "clock").foregroundStyle(.secondary)
        case .ready, .unavailable: EmptyView()
        }
    }

    private func titleBlock(count: Int, compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(group.gameName)
                .font(.system(size: compact ? 15 : 16, weight: .semibold))
                .help(group.gameName)
            HStack(spacing: 7) {
                if let first = group.campaigns.first?.campaign {
                    let more = group.campaigns.count - 1
                    Text(more > 0 ? "\(first.campaignName) + \(more) more" : first.campaignName)
                        .help(first.campaignName)
                    Text("·")
                }
                Text(count == 1 ? "1 reward" : "\(count) rewards")
                Text("·")
                Text(campaignExpiryText).layoutPriority(1)
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.secondary)
        }
        .lineLimit(1)
    }

    private func campaignDetails(_ drops: [DropViewData], accounts: [AccountState]) -> some View {
        DropsCampaignHeader(
            hasSubscriptionRewards: group.campaigns.contains { $0.campaign.hasSubscriptionRequiredRewards }
        ) {
            CampaignCardArtwork(url: group.artworkURL)
        } title: {
            titleBlock(count: drops.count, compact: false)
        } rewards: {
            if drops.isEmpty {
                Text("No rewards available").font(.caption).foregroundStyle(.secondary)
            } else {
                rewardShelf(drops, accounts: accounts, style: drops.count <= 2 ? .named : .standard)
            }
        }
    }

    private func completedCard(_ miners: DropsMinerSummary, drops: [DropViewData]) -> some View {
        HStack(spacing: 16) {
            CampaignCardArtwork(url: group.artworkURL).dropsArtworkFrame(width: 48)
            VStack(alignment: .leading, spacing: 7) {
                titleBlock(count: drops.count, compact: true)
                if stackMinerDetails && !drops.isEmpty {
                    rewardShelf(drops, accounts: miners.accounts, style: .thumbnail)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if !stackMinerDetails && !drops.isEmpty {
                rewardShelf(drops, accounts: miners.accounts, style: .thumbnail)
                    .frame(maxWidth: min(360, CGFloat(drops.count * 42)))
                Spacer(minLength: 8)
            }
            inspectorButton(miners)
                .fixedSize()
        }
    }

    private func rewardShelf(
        _ drops: [DropViewData], accounts: [AccountState], style: BeautifulRewardCard.Style
    ) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(spacing: style == .named ? 20 : style == .thumbnail ? 6 : 8) {
                ForEach(drops) { drop in
                    BeautifulRewardCard(drop: drop, accountStates: accounts, style: style, compactSpacing: stackMinerDetails)
                }
            }
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
    }

    private func minerPanel(_ miners: DropsMinerSummary) -> some View {
        let singleColumn = miners.accounts.count == 1 || (miners.accounts.count == 2 && !stackMinerDetails)
        return VStack(alignment: .leading, spacing: 12) {
            inspectorButton(miners)
            LazyVGrid(
                columns: Array(repeating: GridItem(.flexible(), spacing: 15), count: singleColumn ? 1 : 2),
                alignment: .leading, spacing: 10
            ) {
                ForEach(miners.visibleAccounts) { account in
                    DropsMinerRow(account: account, singleColumn: singleColumn, ended: group.aggregateState == .unavailable)
                }
            }
        }
    }

    private func inspectorButton(_ miners: DropsMinerSummary) -> some View {
        Button {
            showingInspectorPopover = true
        } label: {
            HStack(spacing: 7) {
                if miners.isComplete {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                } else {
                    Text(miners.hiddenCount > 0 ? "Miners (+\(miners.hiddenCount) more)" : "Miners")
                        .font(.headline)
                    Spacer(minLength: 4)
                }
                Text(miners.completionText)
                    .font(miners.isComplete ? .headline : .subheadline.weight(.medium))
                    .foregroundStyle(miners.isComplete ? .primary : .secondary)
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Show all miners for \(group.gameName)")
        .accessibilityLabel("Show miners for \(group.gameName), \(miners.completionText)")
        .popover(isPresented: $showingInspectorPopover, arrowEdge: .bottom) {
            CampaignMinerInspectorPopover(gameName: group.gameName, miners: miners.accounts)
        }
    }
}

private struct DropsMinerRow: View {
    let account: AccountState
    let singleColumn: Bool
    let ended: Bool
    @Environment(NavigationModel.self) private var navigation
    @Environment(\.swiftMinerAppearance) private var appearance
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.controlActiveState) private var controlActiveState

    private var avatarURL: URL? {
        #if DEBUG
        if let preview = MarketingScreenshotFixture.avatarURL(forAccountId: account.accountId) { return preview }
        #endif
        let discordID = navigation.minerManager.miners.first { $0.accountId == account.accountId }?.ownerDiscordId
        return Settings.shared.avatarSource(forAccountId: account.accountId).resolve(
            discord: discordID.flatMap { navigation.discordUsersById[$0]?.avatarURL },
            twitch: TwitchAvatarStore.shared.url(forAccountId: account.accountId)
        )
    }

    private var status: (name: String, symbol: String, tint: Color) {
        if isDropsCardClaimedButNotLinked(account) {
            return ("Claimed · Link game", "exclamationmark.circle.fill", .orange)
        }
        switch account.miningStatus {
        case .claimed: return ("Completed", "checkmark.circle.fill", .green)
        case .needsAuth: return ("Reconnect Twitch", "exclamationmark.circle.fill", .red)
        case .blocked, .claimedUnlinked: return ("Link game", "exclamationmark.circle.fill", .orange)
        case .mining where !ended: return ("Mining", "bolt.circle.fill", .blue)
        case .mining, .ready, .idle:
            return (ended ? "Ended" : "Waiting", "clock.fill", .secondary)
        }
    }

    private var progress: Double? {
        guard !ended, let value = account.progressFraction, value.isFinite, value > 0,
              account.miningStatus == .mining || account.miningStatus == .ready || account.miningStatus == .idle
        else { return nil }
        return min(value, 1)
    }

    var body: some View {
        let name = navigation.minerManager.displayName(forAccountId: account.accountId, fallback: account.username)
        let size: CGFloat = singleColumn ? 26 : 24
        let detail = progress.map { "\(status.name), \(Int($0 * 100))%" } ?? status.name
        HStack(spacing: 10) {
            CachedAvatarImage(url: avatarURL) {
                let swatch = AvatarColorPalette.swatch(for: account.accountId, username: name)
                Text(String(name.prefix(1)).uppercased())
                    .font(.caption.bold())
                    .foregroundStyle(swatch.text)
                    .frame(width: size, height: size)
                    .background(swatch.gradient)
            }
            .frame(width: size, height: size)
            .clipShape(Circle())
            .overlay(alignment: .bottomTrailing) {
                Image(systemName: status.symbol)
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(status.tint)
                    .symbolEffect(
                        .pulse, options: .repeating.speed(0.7),
                        isActive: !reduceMotion && controlActiveState != .inactive && !ended && account.miningStatus == .mining
                    )
                    .symbolEffect(.bounce, value: !reduceMotion && account.miningStatus == .claimed)
                    .padding(1)
                    .background(Color(nsColor: .windowBackgroundColor), in: Circle())
                    .offset(x: 4, y: 3)
            }
            if singleColumn {
                Text(name).font(.subheadline.weight(.medium))
                Spacer(minLength: 4)
                value
            } else {
                VStack(alignment: .leading, spacing: 1) {
                    Text(name).font(.subheadline.weight(.medium))
                    value
                }
            }
        }
        .font(.caption)
        .lineLimit(1)
        .help("\(name) — \(detail)")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(name), \(detail)")
    }

    @ViewBuilder private var value: some View {
        if let progress {
            let active = appearance.usesTintedSurfaces && account.miningStatus == .mining
            Text("\(status.name) · \(Int(progress * 100))%")
                .monospacedDigit()
                .fontWeight(.medium)
                .foregroundStyle(active ? appearance.accent : status.tint)
                .fixedSize(horizontal: true, vertical: false)
        } else {
            Text(status.name)
                .foregroundStyle(account.miningStatus == .claimed ? Color.secondary : status.tint)
        }
    }
}

/// Active games and creator events share the same artwork, title and reward geometry.
struct DropsCampaignHeader<Artwork: View, Title: View, Rewards: View>: View {
    let hasSubscriptionRewards: Bool
    @ViewBuilder let artwork: Artwork
    @ViewBuilder let title: Title
    @ViewBuilder let rewards: Rewards

    var body: some View {
        HStack(spacing: 16) {
            artwork.dropsArtworkFrame(width: 92)
            VStack(alignment: .leading, spacing: 10) {
                title
                if hasSubscriptionRewards {
                    Label("Paid subscription required for marked rewards", systemImage: "creditcard.fill")
                        .font(.caption)
                        .foregroundStyle(.pink)
                }
                rewards
            }
        }
    }
}

private extension View {
    func dropsArtworkFrame(width: CGFloat) -> some View {
        self
            .frame(width: width, height: width * 4 / 3)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(.white.opacity(0.10), lineWidth: 1)
            }
            .accessibilityHidden(true)
    }
}

struct BeautifulRewardCard: View {
    let drop: DropViewData
    let accountStates: [AccountState]
    @Environment(NavigationModel.self) private var navigation
    @State private var isHovered = false
    @State private var loadedArtwork: LoadedCampaignArtwork?

    enum Style {
        case named, standard, creator, thumbnail
    }

    let style: Style
    let compactSpacing: Bool

    private var wellSize: CGFloat {
        switch style {
        case .named: return 60
        case .standard, .creator: return compactSpacing ? 52 : 56
        case .thumbnail: return 36
        }
    }
    private var wellRadius: CGFloat { style == .thumbnail ? 6 : 8 }

    private var resolvedURL: URL? {
        drop.imageURL?.highResolutionArtworkURL
    }

    private var artworkImage: NSImage? {
        guard loadedArtwork?.url == resolvedURL else { return nil }
        return loadedArtwork?.image
    }

    /// Square reward art carries its own background, so fitting it inside the well's
    /// padding drew a box inside a box. Let it fill instead — at equal sides there is
    /// nothing to crop. The tolerance keeps any near-square art within a few percent of
    /// a side, so nothing meaningfully off-square is ever cropped to fit.
    private var artworkFillsWell: Bool {
        guard let size = artworkImage?.size, size.width > 0, size.height > 0 else { return false }
        return abs((size.width / size.height) - 1) <= 0.06
    }

    var body: some View {
        Group {
            switch style {
            case .named:
                HStack(spacing: 10) {
                    rewardWell
                    VStack(alignment: .leading, spacing: 4) {
                        Text(drop.name)
                            .font(.subheadline.weight(.medium))
                            .lineLimit(2)
                            .frame(maxWidth: 120, alignment: .leading)
                        durationLabel
                    }
                }
            case .standard, .creator:
                VStack(spacing: 4) {
                    rewardWell
                    durationLabel
                }
                .frame(width: wellSize)
            case .thumbnail:
                rewardWell
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(helpText)
        .onHover { hovering in
            isHovered = hovering
        }
        .help(helpText)
        .task(id: resolvedURL) {
            guard let resolvedURL else {
                loadedArtwork = nil
                return
            }
            let image = await CampaignArtworkCache.shared.image(for: resolvedURL)
            guard !Task.isCancelled else { return }
            loadedArtwork = image.map { LoadedCampaignArtwork(url: resolvedURL, image: $0) }
        }
    }

    /// Hovering brightens the well in place. It used to scale the whole tile, which moved
    /// the artwork under the pointer for what is only a tooltip target.
    ///
    /// Twitch reward art arrives at assorted aspect ratios with transparent bounds, so a
    /// bare thumbnail leaves the row looking ragged. Each reward is fitted — never
    /// cropped — inside a shared well, and it is the well, not the artwork, that aligns
    /// the row. The fill sits just above the card behind it; any heavier and the shelf
    /// reads as a row of nested cards.
    private var rewardWell: some View {
        ZStack {
            RoundedRectangle(cornerRadius: wellRadius, style: .continuous)
                .fill(.white.opacity(isHovered ? 0.10 : 0.06))

            artwork
        }
        .frame(width: wellSize, height: wellSize)
        .clipShape(RoundedRectangle(cornerRadius: wellRadius, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: wellRadius, style: .continuous)
                .strokeBorder(.white.opacity(isHovered ? 0.16 : 0.08), lineWidth: 1)
        }
        .overlay(alignment: .topTrailing) {
            if style != .thumbnail { statusBadge.padding(3) }
        }
    }

    /// Loaded through the shared campaign artwork cache rather than `AsyncImage`, both to
    /// reuse the memory and disk cache the rest of the app fills and because the decoded
    /// image is what tells us whether this reward is square.
    @ViewBuilder
    private var artwork: some View {
        if let artworkImage {
            Image(nsImage: artworkImage)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: artworkFillsWell ? .fill : .fit)
                .padding(artworkFillsWell ? 0 : wellSize * 0.11)
        } else {
            placeholderArtwork.padding(5)
        }
    }

    @ViewBuilder
    private var statusBadge: some View {
        if drop.isClaimed {
            badge("checkmark", color: .green, glyphSize: 9)
        } else if drop.isSubscriptionRequired && style != .creator {
            badge("creditcard.fill", color: .pink, glyphSize: 8)
        } else if drop.isClaimable {
            badge("sparkles", color: .orange, glyphSize: 9)
        }
    }

    /// A solid disc reads clearly on its own. The frosted ring this used to sit in only
    /// drew a second edge around the glyph.
    private func badge(_ symbol: String, color: Color, glyphSize: CGFloat) -> some View {
        Image(systemName: symbol)
            .font(.system(size: glyphSize, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: 16, height: 16)
            .background(Circle().fill(color))
            .shadow(color: .black.opacity(0.25), radius: 2)
    }

    /// Sits under the well rather than over the art, so nothing covers a reward.
    private var durationLabel: some View {
        let needsSubscription = drop.isSubscriptionRequired && !drop.isClaimed
        let subscriptions = drop.requiredSubs ?? 0
        let subLabel = subscriptions > 1 ? "\(subscriptions) subs" : "Sub"
        return HStack(spacing: 4) {
            if needsSubscription || style == .named {
                Image(systemName: drop.isSubscriptionRequired ? "creditcard.fill" : "timer")
            }
            Text(drop.isSubscriptionRequired ? subLabel : Self.duration(minutes: drop.requiredMinutes))
        }
        .font(.system(size: 10.5, weight: .medium, design: .rounded))
        .foregroundStyle(needsSubscription ? (style == .creator ? Color.primary : Color.pink) : .secondary)
        .lineLimit(1)
        .minimumScaleFactor(0.85)
    }

    static func duration(minutes: Int) -> String {
        guard minutes >= 60 else { return "\(minutes)m" }
        let remainder = minutes % 60
        return remainder == 0 ? "\(minutes / 60)h" : "\(minutes / 60)h \(remainder)m"
    }

    /// The card already shows the artwork, the claim state and the required minutes.
    /// Only the reward's name and description are worth surfacing on hover, so this is
    /// a tooltip rather than a popover covering the cards around it.
    private var helpText: String {
        var lines = [drop.name.isEmpty ? statusTitle : "\(drop.name) — \(statusTitle)"]
        if !claimantNames.isEmpty {
            lines.append(claimantHelpText)
        }
        if let description = drop.description, !description.isEmpty {
            lines.append(description)
        }
        if drop.requiredMinutes > 0 {
            lines.append("Requires \(drop.requiredMinutes) min")
        }
        return lines.joined(separator: "\n")
    }

    private var claimantNames: [String] {
        guard drop.isClaimed else { return [] }
        let accountsByID = Dictionary(
            accountStates.map { ($0.accountId, $0) },
            uniquingKeysWith: { existing, _ in existing }
        )
        return (drop.claimedAccountIDs ?? []).map { accountID in
            let account = accountsByID[accountID]
            return navigation.minerManager.displayName(
                forAccountId: accountID,
                fallback: account?.username ?? accountID
            )
        }
    }

    private var claimantHelpText: String {
        "Claimed by \(claimantNames.joined(separator: ", "))"
    }

    private var statusTitle: String {
        if drop.isClaimed { return "Claimed" }
        if drop.isClaimable { return "Ready to Claim" }
        if drop.isSubscriptionRequired { return "Needs Paid Sub" }
        if drop.progress > 0 { return "Mining (\(Int(drop.progress * 100))%)" }
        return "Locked"
    }

    /// The well already supplies the surface, so the placeholder is just the glyph.
    private var placeholderArtwork: some View {
        Image(systemName: rewardIcon)
            .font(.system(size: wellSize * 0.4, weight: .medium))
            .foregroundStyle(.secondary)
    }

    private var rewardIcon: String {
        switch drop.rewardType {
        case .badge: return SystemSymbolCompatibility.resolvedName(for: "person.badge.shield.check.fill")
        case .emote: return "face.smiling.fill"
        case .inGame: return "gift.fill"
        }
    }
}

private extension TimeInterval {
    var formattedRemaining: String {
        let totalSeconds = max(self, 0)
        let totalDays = Int(totalSeconds / 86400)
        
        if totalDays == 0 {
            let hours = Int(totalSeconds / 3600)
            let minutes = Int((totalSeconds.truncatingRemainder(dividingBy: 3600)) / 60)
            if hours > 0 {
                return minutes > 0 ? "\(hours)h \(minutes)m left" : "\(hours)h left"
            }
            return "\(max(minutes, 1))m left"
        }
        
        let weeks = totalDays / 7
        let days = totalDays % 7
        
        if weeks > 0 {
            if days > 0 {
                return "\(weeks) \(weeks == 1 ? "week" : "weeks") and \(days) \(days == 1 ? "day" : "days") left"
            } else {
                return "\(weeks) \(weeks == 1 ? "week" : "weeks") left"
            }
        } else {
            return "\(days) \(days == 1 ? "day" : "days") left"
        }
    }
}

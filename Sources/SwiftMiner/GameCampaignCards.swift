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

/// Why a listed miner isn't earning anything, when its campaign status alone would mislead.
enum DropsMinerNote: Equatable {
    /// Link or subscription warnings are muted. List the miner without asking for anything.
    case linkMuted, subscriptionMuted
    /// Every reward needs a paid subscription, so there was never anything to earn by watching.
    case subscriptionRequired
    /// Everything this miner could earn by watching is claimed. It's finished, and the paid
    /// reward it leaves behind is only a side note.
    case watchRewardsClaimed(remindersMuted: Bool)
    /// The campaign only offers badges or emotes, and mining those is turned off.
    case badgesOff

    var isMuted: Bool { self == .linkMuted || self == .subscriptionMuted }

    /// The miner has nothing left to do, so it reads and counts as completed.
    var isFinished: Bool {
        if case .watchRewardsClaimed = self { return true }
        return false
    }

    /// Which note speaks for a miner with several campaigns for the same game.
    fileprivate var rank: Int {
        switch self {
        case .badgesOff: return 0
        case .watchRewardsClaimed(let remindersMuted): return remindersMuted ? 2 : 1
        case .subscriptionRequired: return 3
        case .linkMuted, .subscriptionMuted: return 4
        }
    }

    /// The note for a miner whose unclaimed rewards all need a subscription, or nil if it
    /// still has something to earn by watching.
    static func subscription(
        _ account: AccountState, in campaign: CampaignViewData, remindersMuted: Bool
    ) -> DropsMinerNote? {
        guard subscriptionOnly(account, in: campaign) else { return nil }
        if campaign.drops.contains(where: { !$0.isSubscriptionRequired }) {
            return .watchRewardsClaimed(remindersMuted: remindersMuted)
        }
        return remindersMuted ? .subscriptionMuted : .subscriptionRequired
    }

    /// The engine skips these campaigns while badge mining is off, even for a priority game.
    static func isBadgeOnly(_ account: AccountState, in campaign: CampaignViewData) -> Bool {
        (account.miningStatus == .ready || account.miningStatus == .idle)
            && !campaign.drops.isEmpty
            && campaign.drops.allSatisfy { $0.rewardType == .badge || $0.rewardType == .emote }
    }

    /// Uses this miner's own claims. The merged campaign counts a reward as claimed once
    /// any miner has it.
    static func subscriptionOnly(_ account: AccountState, in campaign: CampaignViewData) -> Bool {
        guard account.miningStatus == .ready || account.miningStatus == .idle else { return false }
        let remaining = campaign.drops
            .map { $0.projected(forAccountID: account.accountId) }
            .filter { !$0.isClaimed }
        return !remaining.isEmpty && remaining.allSatisfy { $0.isSubscriptionRequired && $0.currentMinutes == 0 }
    }
}

/// A single list feeds the completion count and the miner rows.
/// Finishing one tier (or reaching the watch time before a claim) isn't delivery.
struct DropsMinerSummary {
    let accounts: [AccountState]
    let completed: Int
    let notes: [String: DropsMinerNote]

    /// Muted miners stay listed but don't count against completion.
    private var counted: Int { accounts.count - notes.values.filter(\.isMuted).count }
    var isComplete: Bool { completed > 0 && completed == counted }
    var completionText: String {
        if isComplete { return completed == 1 ? "Completed" : "All \(completed) completed" }
        return "\(completed) of \(counted) completed"
    }

    /// `noted` rows only stand in where the miner has nothing more useful to show from
    /// another campaign for the same game.
    init(
        accounts: [AccountState],
        noted: [(account: AccountState, note: DropsMinerNote)] = [],
        selectedAccountID: String?
    ) {
        let inScope = { (id: String) in selectedAccountID == nil || id == selectedAccountID }
        var merged = Dictionary(
            accounts.filter { inScope($0.accountId) }.map { ($0.accountId, $0) }, uniquingKeysWith: Self.preferred
        )
        var notes: [String: DropsMinerNote] = [:]
        let finishedIDs = Set(noted.filter(\.note.isFinished).map(\.account.accountId))
            .union(merged.values.filter { $0.miningStatus == .claimed }.map(\.accountId))
        for entry in noted.sorted(by: { $0.note.rank < $1.note.rank }) {
            let id = entry.account.accountId
            guard inScope(id), notes[id] == nil else { continue }
            let existing = merged[id]
            guard existing == nil || (!entry.note.isMuted && existing?.miningStatus == .claimed) else { continue }
            merged[id] = entry.account
            // A paid campaign doesn't undo what the miner finished in another one.
            notes[id] = entry.note == .subscriptionRequired && finishedIDs.contains(id)
                ? .watchRewardsClaimed(remindersMuted: false)
                : entry.note
        }
        self.notes = notes
        self.accounts = merged.values.sorted {
            let lhsMuted = notes[$0.accountId]?.isMuted == true
            let rhsMuted = notes[$1.accountId]?.isMuted == true
            if lhsMuted != rhsMuted { return rhsMuted }
            let lhs = dropsCardAccountStatusPriority(notes[$0.accountId]?.isFinished == true ? .claimed : $0.miningStatus)
            let rhs = dropsCardAccountStatusPriority(notes[$1.accountId]?.isFinished == true ? .claimed : $1.miningStatus)
            if lhs != rhs { return lhs < rhs }
            return $0.username.localizedCaseInsensitiveCompare($1.username) == .orderedAscending
        }
        // A claim awaiting a game link still needs a visible row.
        completed = self.accounts.filter {
            $0.miningStatus == .claimed || notes[$0.accountId]?.isFinished == true
        }.count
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
    @Environment(\.swiftMinerAppearance) private var appearance
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var campaignGame: Game {
        Game(id: group.campaigns.first?.campaign.gameId ?? "", name: group.gameName, boxArtURL: group.artworkURL)
    }

    private var minerSummary: DropsMinerSummary {
        var accounts: [AccountState] = []
        var noted: [(account: AccountState, note: DropsMinerNote)] = []
        let settings = Settings.shared
        for entry in group.campaigns {
            let campaign = entry.campaign
            let active = activityProvider(campaign).activeMiners
            for account in campaign.accountStates {
                // Muting a warning removes the prompt, not the miner.
                if account.miningStatus == .blocked, !isDropsCardClaimedButNotLinked(account),
                   settings.isIgnoringAccountLinkWarnings(for: account.accountId, gameId: campaign.gameId ?? "") ||
                   settings.isIgnoringAccountLinkWarnings(for: account.accountId, gameId: "all") {
                    noted.append((account, .linkMuted))
                } else if let note = DropsMinerNote.subscription(
                    account, in: campaign,
                    remindersMuted: settings.isIgnoringSubscriptionRequiredWarnings(
                        for: account.accountId, campaignId: campaign.id
                    )
                ) {
                    noted.append((account, note))
                } else if !settings.enableBadgesEmotes, DropsMinerNote.isBadgeOnly(account, in: campaign) {
                    noted.append((account, .badgesOff))
                } else {
                    accounts.append(account)
                }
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
        return DropsMinerSummary(accounts: accounts, noted: noted, selectedAccountID: selectedAccountId)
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
        .padding(.horizontal, 16)
        .padding(.vertical, 15)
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

    private func titleBlock(count: Int) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(group.gameName)
                .font(.system(size: 16, weight: .semibold))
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
            titleBlock(count: drops.count)
        } rewards: {
            if drops.isEmpty {
                Text("No rewards available").font(.caption).foregroundStyle(.secondary)
            } else {
                rewardShelf(drops, accounts: accounts, style: drops.count <= 2 ? .named : .standard)
            }
        }
    }

    private func rewardShelf(
        _ drops: [DropViewData], accounts: [AccountState], style: BeautifulRewardCard.Style
    ) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(spacing: style == .named ? 20 : 8) {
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
            minerHeader(miners)
            LazyVGrid(
                columns: Array(repeating: GridItem(.flexible(), spacing: 15), count: singleColumn ? 1 : 2),
                alignment: .leading, spacing: 10
            ) {
                ForEach(miners.accounts) { account in
                    DropsMinerRow(
                        account: account, note: miners.notes[account.accountId],
                        singleColumn: singleColumn, ended: group.aggregateState == .unavailable
                    )
                }
            }
        }
    }

    /// Each row's symbol shows who has finished; VoiceOver also gets the count.
    private func minerHeader(_ miners: DropsMinerSummary) -> some View {
        Text("Miners")
            .font(.headline)
            .accessibilityLabel("Miners for \(group.gameName), \(miners.completionText)")
    }
}

private struct DropsMinerRow: View {
    let account: AccountState
    let note: DropsMinerNote?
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
            // Green: the reward is claimed. The slash says the game account still needs linking.
            return ("Claimed, game not linked", SystemSymbolCompatibility.resolvedName(for: "personalhotspot.slash"), .green)
        }
        switch note {
        case .linkMuted:
            return ("Game not linked, reminders muted", "link.circle.fill", .secondary)
        case .watchRewardsClaimed:
            return (ended ? "Completed" : "Completed, the rest needs a paid sub", "checkmark.circle.fill", .green)
        case .subscriptionRequired where !ended:
            return ("Every reward needs a paid sub", "creditcard.fill", .pink)
        case .subscriptionMuted where !ended:
            return ("Every reward needs a paid sub, reminders muted", "creditcard.fill", .secondary)
        case .badgesOff where !ended:
            return ("Not mining, badge and emote campaigns are off in Settings", "pause.circle.fill", .secondary)
        case .subscriptionRequired, .subscriptionMuted, .badgesOff, nil: break
        }
        switch account.miningStatus {
        case .claimed: return ("Completed", "checkmark.circle.fill", .green)
        case .needsAuth: return ("Reconnect Twitch", "exclamationmark.circle.fill", .red)
        case .blocked, .claimedUnlinked: return ("Link game", "link.circle.fill", .orange)
        case .mining where !ended: return ("Mining", "bolt.circle.fill", .blue)
        case .mining, .ready, .idle:
            let waiting = account.isLinkUnreported ? "Waiting, Twitch hasn’t confirmed the game link" : "Waiting"
            return (ended ? "Ended" : waiting, "clock.fill", .secondary)
        }
    }

    private var progress: Double? {
        guard !ended, note == nil, let value = account.progressFraction, value.isFinite, value > 0,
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
            HStack(spacing: 7) {
                statusSymbol
                if singleColumn {
                    nameText(name)
                    Spacer(minLength: 4)
                    actionText
                } else {
                    VStack(alignment: .leading, spacing: 1) {
                        nameText(name)
                        actionText
                    }
                }
            }
        }
        .font(.caption)
        .lineLimit(1)
        .help("\(name) — \(detail)")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(name), \(detail)")
    }

    private func nameText(_ name: String) -> some View {
        Text(name).font(.subheadline.weight(.medium))
    }

    /// Sits before the name in a fixed-width slot, so symbols line up down the card
    /// whatever the length of the name or the shape of the symbol.
    private var statusSymbol: some View {
        Image(systemName: status.symbol)
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(symbolTint)
            .symbolEffect(
                .pulse, options: .repeating.speed(0.7),
                isActive: !reduceMotion && controlActiveState != .inactive && !ended && account.miningStatus == .mining
            )
            .symbolEffect(.bounce, value: !reduceMotion && account.miningStatus == .claimed)
            .frame(width: 20)
    }

    private var symbolTint: Color {
        let mining = !ended && account.miningStatus == .mining
        return mining && appearance.usesTintedSurfaces ? appearance.accent : status.tint
    }

    /// The symbol covers mining, waiting, completed and claimed-but-unlinked. Words appear
    /// only when the miner needs the user to do something, or left a paid reward behind;
    /// everything else stays in the tooltip.
    @ViewBuilder private var actionText: some View {
        if note == .watchRewardsClaimed(remindersMuted: false), !ended {
            Text("Sub reward left").foregroundStyle(.secondary)
        } else if note != nil || isDropsCardClaimedButNotLinked(account) {
            EmptyView()
        } else {
            switch account.miningStatus {
            case .needsAuth, .blocked, .claimedUnlinked:
                Text(status.name).foregroundStyle(status.tint)
            case .mining, .ready, .idle, .claimed:
                EmptyView()
            }
        }
    }
}

/// The artwork, title and reward layout at the top of a game card.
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
        case named, standard
    }

    let style: Style
    let compactSpacing: Bool

    private var wellSize: CGFloat {
        switch style {
        case .named: return 60
        case .standard: return compactSpacing ? 52 : 56
        }
    }
    private let wellRadius: CGFloat = 8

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
            case .standard:
                VStack(spacing: 4) {
                    rewardWell
                    durationLabel
                }
                .frame(width: wellSize)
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
            statusBadge.padding(3)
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
        } else if drop.isSubscriptionRequired {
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
        .foregroundStyle(needsSubscription ? Color.pink : .secondary)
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

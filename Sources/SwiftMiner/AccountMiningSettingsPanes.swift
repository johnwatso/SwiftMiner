// Accounts and Mining panes of the Settings window.
import SwiftUI
import SwiftMinerCore
import SwiftMinerService
import AppKit
import UniformTypeIdentifiers

// MARK: - Account Settings

/// Column widths shared by the account list's header captions and its rows, so
/// the two stay aligned without a Grid.
private enum AccountRowMetrics {
    static let avatar: CGFloat = 40
    /// Reserved whether or not a fleet is large enough to arrange, so a second
    /// account appearing does not shift every row sideways.
    static let gripColumn: CGFloat = 14
    static let operatorColumn: CGFloat = 62
    /// Narrow because the source control is two brand marks, not two words.
    static let pictureColumn: CGFloat = 76
    static let removeColumn: CGFloat = 24
    static let spacing: CGFloat = 12
    static let horizontalPadding: CGFloat = 14
}

/// Twitch and Discord drawn with their own marks, the way the Integrations pane
/// already identifies them — an unselected mark is greyed rather than hidden so
/// the pair still reads as a choice.
private struct AccountSourceMark: View {
    let source: AccountAvatarSource
    var isMuted = false

    var body: some View {
        Group {
            switch source {
            case .twitch: TwitchLogo()
            case .discord: DiscordLogo()
            }
        }
        .grayscale(isMuted ? 1 : 0)
        .opacity(isMuted ? 0.55 : 1)
    }
}

struct AccountSettingsView: View {
    let navigation: NavigationModel
    private var settings: Settings { .shared }
    private var twitchAvatars: TwitchAvatarStore { .shared }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The account currently being dragged, if any.
    @State private var draggingAccountId: String?

    /// The fleet in its arranged order — the same order Overview and the Miners
    /// tab show, since this pane is where that order is edited. Read through
    /// `SwiftMinerFleet` so a screenshot fixture's sample accounts appear here too.
    private var miners: [MinerManager.ManagedMiner] {
        SwiftMinerFleet.displayedMiners(from: navigation.minerManager.miners)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                header
                accountList
            }
        }
        .contentMargins(20, for: .scrollContent)
        .task(id: navigation.minerManager.miners.map(\.id)) {
            await refreshAvatarPreviews()
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Text("Accounts")
                .font(.headline)

            Spacer(minLength: 12)

            Button {
                navigation.showAddAccountSheet = true
            } label: {
                Label("Add Account\u{2026}", systemImage: "person.crop.circle.badge.plus")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
        }
    }

    @ViewBuilder
    private var accountList: some View {
        let miners = self.miners

        if miners.isEmpty {
            SettingsSecondaryText("No accounts connected yet. Add or import an account to start mining.")
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .tahoeCard()
        } else {
            let orderedIds = miners.map(\.accountId)
            let canReorder = miners.count > 1

            VStack(spacing: 0) {
                columnCaptions

                ForEach(miners) { miner in
                    Divider()
                    AccountSettingsAccountRow(
                        miner: miner,
                        navigation: navigation,
                        canReorder: canReorder,
                        isDragging: draggingAccountId == miner.accountId
                    )
                    .minerReorderable(
                        id: miner.accountId,
                        ids: orderedIds,
                        isEnabled: canReorder,
                        draggingId: $draggingAccountId,
                        onReorder: applyOrder
                    )
                }
            }
            // Clipped before the card's own background so the tinted caption
            // strip follows the card's rounded top corners.
            .clipShape(RoundedRectangle(cornerRadius: TahoeMetrics.card, style: .continuous))
            .tahoeCard()

            if canReorder {
                SettingsSecondaryText("Drag a row to change the order miners appear in on Overview and the Miners tab. It does not affect what they mine.")
            }
        }
    }

    /// Saves the whole displayed fleet as the arrangement, which also drops the
    /// account ids of accounts that have since been removed.
    private func applyOrder(_ ids: [String]) {
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.24)) {
            settings.minerOrder = ids
        }
    }

    /// Captions do the labelling the rows themselves no longer repeat, which is
    /// what lets each row collapse to a single line — and what lets the picture
    /// column be two brand marks with no words next to them.
    private var columnCaptions: some View {
        HStack(spacing: AccountRowMetrics.spacing) {
            Text("Account")
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(
                    .leading,
                    AccountRowMetrics.gripColumn + AccountRowMetrics.spacing
                        + AccountRowMetrics.avatar + AccountRowMetrics.spacing
                )

            Text("Host")
                .frame(width: AccountRowMetrics.operatorColumn, alignment: .center)

            Text("Picture")
                .frame(width: AccountRowMetrics.pictureColumn, alignment: .center)

            Color.clear
                .frame(width: AccountRowMetrics.removeColumn, height: 1)
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(.secondary)
        .padding(.horizontal, AccountRowMetrics.horizontalPadding)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity)
        .background(.quaternary.opacity(0.3))
    }

    private func refreshAvatarPreviews() async {
        let miners = navigation.minerManager.miners
        twitchAvatars.pruneEntries(keepingAccountIds: Set(miners.map(\.accountId)))
        guard !miners.isEmpty else { return }

        // Discord is optional and can take a few seconds to time out. Let its
        // best-effort refresh run independently so every account can resolve
        // its Twitch picture right away, including Discord selections that need
        // to use Twitch as their fallback.
        if Settings.shared.swiftBotEnabled,
           miners.contains(where: { $0.ownerDiscordId != nil }) {
            Task { await navigation.refreshDiscordDisplayNames() }
        }

        await twitchAvatars.refreshIfNeeded(miners: miners, manager: navigation.minerManager)
    }
}

struct AccountSettingsAccountRow: View {
    let miner: MinerManager.ManagedMiner
    let navigation: NavigationModel
    var canReorder = false
    var isDragging = false

    @State private var nickname: String
    @State private var isRemoveHovered = false
    @State private var isConfirmingRemoval = false
    @State private var removalFailed = false
    @State private var isRemoving = false
    /// Resolved when the button is pressed, so the dialog cannot change wording mid-display.
    @State private var removalIsIrreplaceable = false
    @State private var isRowHovered = false
    @FocusState private var isNicknameFocused: Bool

    init(
        miner: MinerManager.ManagedMiner,
        navigation: NavigationModel,
        canReorder: Bool = false,
        isDragging: Bool = false
    ) {
        self.miner = miner
        self.navigation = navigation
        self.canReorder = canReorder
        self.isDragging = isDragging
        self._nickname = State(initialValue: miner.nickname ?? "")
    }

    var body: some View {
        HStack(spacing: AccountRowMetrics.spacing) {
            dragHandle

            profilePicture

            VStack(alignment: .leading, spacing: 3) {
                Text(miner.username)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)

                TextField("Nickname", text: $nickname)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .focused($isNicknameFocused)
                    .onSubmit { saveNickname() }
                    .onChange(of: isNicknameFocused) { _, focused in
                        if !focused {
                            saveNickname()
                        }
                    }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            operatorToggle

            profilePictureSourcePicker

            removeButton
        }
        .padding(.horizontal, AccountRowMetrics.horizontalPadding)
        .padding(.vertical, 9)
        .background(isRowHovered ? Color.primary.opacity(0.04) : .clear)
        .opacity(isDragging ? 0.4 : 1)
        .onHover { isRowHovered = $0 }
        .onChange(of: miner.nickname) { _, newValue in
            nickname = newValue ?? ""
        }
    }

    /// Drawn only once there are two accounts to arrange, and faintly until the
    /// row is under the pointer — the column is held either way, so rows do not
    /// move when the handle appears.
    private var dragHandle: some View {
        Image(systemName: "line.3.horizontal")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.tertiary)
            .opacity(canReorder ? (isRowHovered ? 1 : 0.45) : 0)
            .frame(width: AccountRowMetrics.gripColumn)
            .accessibilityHidden(true)
            .help("Drag to reorder")
    }

    private var operatorToggle: some View {
        Toggle("Mark as host", isOn: Binding(
            get: { miner.isOperator },
            set: { newValue in
                Task {
                    await navigation.minerManager.updateMinerOperatorStatus(minerId: miner.id, isOperator: newValue)
                }
            }
        ))
        .toggleStyle(.switch)
        .controlSize(.small)
        .labelsHidden()
        .frame(width: AccountRowMetrics.operatorColumn, alignment: .center)
        .help("Mark \(miner.username) as the host")
        .accessibilityLabel("Mark \(miner.username) as the host")
    }

    private var settings: Settings { .shared }

    private var twitchAvatars: TwitchAvatarStore { .shared }

    private var avatarSource: AccountAvatarSource {
        settings.avatarSource(forAccountId: miner.accountId)
    }

    private var twitchAvatarURL: URL? {
        twitchAvatars.url(forAccountId: miner.accountId)
    }

    private var discordAvatarURL: URL? {
        guard let discordId = miner.ownerDiscordId else { return nil }
        return navigation.discordUsersById[discordId]?.avatarURL
    }

    private var avatarURL: URL? {
#if DEBUG
        if let url = MarketingScreenshotFixture.avatarURL(forAccountId: miner.accountId) {
            return url
        }
#endif
        return avatarSource.resolve(discord: discordAvatarURL, twitch: twitchAvatarURL)
    }

    /// Whether a Discord picture is reachable at all: the account has to be linked
    /// and SwiftBot has to be on for `refreshDiscordDisplayNames` to resolve one.
    private var canUseDiscord: Bool {
        miner.ownerDiscordId != nil && settings.swiftBotEnabled
    }

    /// The service the drawn picture actually came from, which is not always the
    /// selected one — the badge reports this rather than the selection so it never
    /// claims Discord over a Twitch image.
    private var resolvedSource: AccountAvatarSource? {
        guard let avatarURL else { return nil }
        return avatarURL == MinerAvatarURL.usable(discordAvatarURL) ? .discord : .twitch
    }

    private var profilePicture: some View {
        CachedAvatarImage(url: avatarURL) {
            initialAvatar
        }
        .frame(width: AccountRowMetrics.avatar, height: AccountRowMetrics.avatar)
        .clipShape(Circle())
        .overlay(alignment: .bottomTrailing) {
            if let resolvedSource {
                profilePictureSourceBadge(for: resolvedSource)
                    .offset(x: 2, y: 2)
            }
        }
        .accessibilityLabel(avatarAccessibilityLabel)
    }

    private var initialAvatar: some View {
        Circle()
            .fill(.tint)
            .overlay {
                Text(String(miner.username.trimmingCharacters(in: .whitespacesAndNewlines).first ?? "?").uppercased())
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
            }
    }

    /// The service mark on its own light disc rather than knocked out in white,
    /// so both brands keep their own colour at 9pt.
    private func profilePictureSourceBadge(for source: AccountAvatarSource) -> some View {
        AccountSourceMark(source: source)
            .frame(width: 9, height: 9)
            .frame(width: 16, height: 16)
            .background(.background, in: Circle())
            .overlay {
                Circle().strokeBorder(.separator.opacity(0.5), lineWidth: 0.5)
            }
            .shadow(color: .black.opacity(0.16), radius: 1, y: 0.5)
            .accessibilityHidden(true)
    }

    private var avatarAccessibilityLabel: String {
        guard let resolvedSource else { return "No profile picture" }
        if resolvedSource != avatarSource {
            return "\(avatarSource.label) profile picture selected; using \(resolvedSource.label) fallback"
        }
        return "\(resolvedSource.label) profile picture"
    }

    /// Hand-rolled rather than a segmented `Picker`: a segmented picker only
    /// renders `Text`/`Image` content, and these segments are the services' own
    /// vector marks.
    private var profilePictureSourcePicker: some View {
        HStack(spacing: 2) {
            ForEach(AccountAvatarSource.allCases) { source in
                sourceSegment(source)
            }
        }
        .padding(2)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(.separator.opacity(0.4), lineWidth: 0.5)
        }
        .frame(width: AccountRowMetrics.pictureColumn)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Profile picture source for \(miner.username)")
    }

    private func sourceSegment(_ source: AccountAvatarSource) -> some View {
        let isSelected = avatarSource == source
        // Only the unreachable segment dims. Dimming the whole control would
        // also grey out Twitch, which is perfectly usable on an unlinked account.
        let isAvailable = source != .discord || canUseDiscord
        return Button {
            guard !isSelected else { return }
            settings.setAvatarSource(source, forAccountId: miner.accountId)
            Task { await refreshAvatarPreview(for: source) }
        } label: {
            AccountSourceMark(source: source, isMuted: !isSelected)
                .frame(width: 14, height: 14)
                .frame(maxWidth: .infinity, minHeight: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isAvailable)
        .opacity(isAvailable ? 1 : 0.3)
        .background {
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(.background)
                .shadow(color: .black.opacity(0.12), radius: 1, y: 0.5)
                .opacity(isSelected ? 1 : 0)
        }
        .accessibilityLabel(source.label)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
        .help(isAvailable
              ? source.detail
              : "Link this account to a Discord user and enable SwiftBot to use a Discord picture.")
    }

    private var removeButton: some View {
        Button {
            // Android-app sessions cannot be recreated since Twitch stopped accepting that
            // client for new sign-ins, so their removal carries a stronger warning.
            removalIsIrreplaceable = navigation.minerManager.usesLegacyAndroidSignIn(accountId: miner.accountId)
            isConfirmingRemoval = true
        } label: {
            Image(systemName: "trash")
                .font(.system(size: 12, weight: .medium))
                .frame(width: AccountRowMetrics.removeColumn, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .foregroundStyle(isRemoveHovered ? .red : .secondary)
        .onHover { isRemoveHovered = $0 }
        .disabled(isRemoving)
        .help("Remove account")
        .accessibilityLabel("Remove \(miner.username)")
        .alert(
            removalIsIrreplaceable
                ? "Remove \(miner.username) permanently?"
                : "Remove \(miner.username)?",
            isPresented: $isConfirmingRemoval
        ) {
            Button(
                removalIsIrreplaceable ? "Remove Permanently" : "Remove Account",
                role: .destructive
            ) { removeAccount() }
            Button("Cancel", role: .cancel) {}
        } message: {
            if removalIsIrreplaceable {
                Text("This account uses Twitch's Android app sign-in, which Twitch has shut down for new sign-ins. Once removed, it cannot be added back this way. Signing in again gives a TV app sign-in, which cannot read the Drops dashboard and only finds campaigns that are live when it looks.")
            } else {
                Text("Mining stops and SwiftMiner signs this account out of Twitch. You can add it again later.")
            }
        }
        .alert("Couldn’t finish removing the account", isPresented: $removalFailed) {
            Button("Retry") { removeAccount() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Mining stopped, but SwiftMiner couldn’t finish clearing the saved account. Please retry.")
        }
    }

    private func removeAccount() {
        isRemoving = true
        Task {
            removalFailed = !(await navigation.minerManager.removeAccount(minerId: miner.id))
            isRemoving = false
        }
    }

    private func saveNickname() {
        let normalized = Account.normalizedNickname(nickname)
        guard normalized != miner.nickname else { return }

        Task {
            await navigation.minerManager.updateMinerNickname(minerId: miner.id, nickname: normalized)
        }
    }

    private func refreshAvatarPreview(for source: AccountAvatarSource) async {
        switch source {
        case .discord:
            // The persisted source changes before this request begins, so any
            // cached Discord picture appears immediately. Awaiting a fresh
            // SwiftBot lookup then replaces a missing or changed picture in the
            // preview and every other consumer of this account avatar.
            await navigation.refreshDiscordDisplayNames()
            if discordAvatarURL == nil {
                await twitchAvatars.refreshIfNeeded(miners: [miner], manager: navigation.minerManager)
            }
        case .twitch:
            // A picker click is explicit refresh intent. Bypass the daily URL
            // cache so an updated Twitch picture is pulled straight away.
            await twitchAvatars.refresh(miner: miner, manager: navigation.minerManager)
            if twitchAvatarURL == nil, canUseDiscord {
                await navigation.refreshDiscordDisplayNames()
            }
        }
    }
}

// MARK: - Mining Settings

struct MiningSettingsView: View {
    @Bindable var settings: Settings
    @Environment(NavigationModel.self) private var navigation
    @State private var isShowingGameRules = false

    private var hasAccounts: Bool {
        !navigation.minerManager.miners.isEmpty
    }

    var body: some View {
        Form {
            Section {
                Toggle("Auto-claim drops", isOn: $settings.autoClaimEnabled)
                Toggle("Auto-claim community points", isOn: $settings.autoClaimPointsEnabled)
            } header: {
                Text("Automation")
            }

            Section {
                Picker(selection: $settings.miningStrategy) {
                    ForEach(MiningStrategy.allCases) { strategy in
                        Text(strategy.displayName).tag(strategy)
                    }
                } label: {
                    SettingsLabel("Mining strategy", detail: strategyDetailText)
                }

                Toggle(isOn: $settings.avoidDuplicateStreams) {
                    SettingsLabel("Spread miners across streams", detail: "Avoids putting multiple miners on the same stream when a campaign has more than four verified live channels. Small restricted campaigns can still share streams.")
                }

                Toggle(isOn: $settings.mineIRLCampaigns) {
                    SettingsLabel("Mine IRL campaigns", detail: "Allows Twitch IRL-category campaigns to be treated as special earn-anywhere drops. Turn this off to skip IRL campaigns.")
                }
                    .onChange(of: settings.mineIRLCampaigns) { _, _ in
                        Task { await refreshMiningPreferences() }
                    }

                Toggle(isOn: $settings.enableBadgesEmotes) {
                    SettingsLabel("Mine badge and emote campaigns", detail: "Include campaigns that only offer Twitch badges or emotes, for games each miner has linked or prioritised. Other games’ badges are skipped.")
                }
                    .onChange(of: settings.enableBadgesEmotes) { _, _ in
                        Task { await refreshMiningPreferences() }
                    }

                Toggle(isOn: $settings.prioritiseFollowedStreamers) {
                    SettingsLabel("Prioritise followed streamers", detail: "When a followed streamer is live and verified for a matching campaign, SwiftMiner chooses it before falling back to normal stream ranking. Accounts connected before follow access was requested may need to reconnect.")
                }
                    .onChange(of: settings.prioritiseFollowedStreamers) { _, newValue in
                        Task { await navigation.minerManager.updateFollowedStreamerPriority(enabled: newValue) }
                    }
            } header: {
                Text("Strategy")
            }

            Section {
                if !hasAccounts {
                    SettingsStatusLabel("Connect a Twitch account before adding games — game search has nothing to search without one.", systemImage: "exclamationmark.triangle.fill", tint: .orange)
                }

                gameRuleSummary

                Button {
                    isShowingGameRules = true
                } label: {
                    HStack {
                        Text("Manage Game Rules\u{2026}")
                            .foregroundStyle(.primary)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } header: {
                Text("Game Priority")
            } footer: {
                Text("Control which games SwiftMiner prioritises or avoids.")
            }

            Section {
                LabeledContent {
                    Text(MinerEngineVersion.current)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                } label: {
                    SettingsLabel("Version", detail: "Updated \(MinerEngineVersion.updated). This only changes when the way SwiftMiner mines changes, so it can stay the same between app updates.")
                }
            } header: {
                Text("Mining Engine")
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $isShowingGameRules) {
            GamePreferenceManagementView(
                settings: settings,
                minerManager: navigation.minerManager
            )
            .environment(navigation)
        }
    }

    /// At-a-glance counts, so the common question ("how many rules do I have?") needs no sheet.
    private var gameRuleSummary: some View {
        HStack(spacing: 0) {
            gameRuleCount(
                count: prioritisedGameCount,
                symbol: "star",
                tint: .accentColor,
                singular: "Prioritised game",
                plural: "Prioritised games"
            )

            Divider()
                .frame(height: 34)
                .padding(.horizontal, 14)

            gameRuleCount(
                count: excludedGameCount,
                symbol: "minus.circle",
                tint: .red,
                singular: "Excluded game",
                plural: "Excluded games"
            )

            Spacer(minLength: 0)
        }
        .padding(.vertical, 2)
    }

    private func gameRuleCount(
        count: Int,
        symbol: String,
        tint: Color,
        singular: String,
        plural: String
    ) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.title3)
                .foregroundStyle(tint)

            VStack(alignment: .leading, spacing: 0) {
                Text("\(count)")
                    .font(.title3.weight(.semibold))
                    .monospacedDigit()
                Text(count == 1 ? singular : plural)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var prioritisedGameCount: Int {
        settings.gamePreferences.count { $0.state == .preferred }
    }

    private var excludedGameCount: Int {
        settings.gamePreferences.count { $0.state == .excluded }
    }

    private var strategyDetailText: String {
        switch settings.miningStrategy {
        case .mineAll:
            return "Mine campaigns ending soonest, then prioritised games, then any other eligible drops."
        case .prioritiseSelected:
            return "Mine prioritised games first, then choose the campaign ending soonest."
        case .onlyPriority:
            return "Ignore non-prioritised campaigns entirely."
        }
    }

    private func refreshMiningPreferences() async {
        await navigation.refreshRunningMinerPreferences()
    }

}

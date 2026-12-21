import SwiftUI
import SwiftMinerCore

/// Group by broadcaster ID, never by a display name or the game being streamed.
/// Older campaigns have no channel association, so keep each of those separate.
struct CreatorDropsRow: Identifiable {
    let id: String
    let creator: DropCreator?
    let campaigns: [CampaignViewData]

    var title: String { title(for: creator) }

    func title(for profile: DropCreator?) -> String {
        if let profile, !profile.displayName.isEmpty { return profile.displayName }
        if let name = campaigns.first?.campaignName, !name.isEmpty { return name }
        return "Twitch creator"
    }

    static func rows(for campaigns: [CampaignViewData]) -> [Self] {
        let grouped = Dictionary(grouping: campaigns) { campaign in
            if let id = campaign.creator?.id, !id.isEmpty { return "channel:\(id)" }
            return "campaign:\(campaign.id)"
        }
        return grouped.map { id, events in
            let creators = events.compactMap(\.creator)
            return Self(id: id, creator: creators.first { !$0.login.isEmpty } ?? creators.first, campaigns: events)
        }.sorted {
            let order = $0.title.localizedStandardCompare($1.title)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }
}

struct CreatorDropsCard: View {
    let group: GameAggregate
    let selectedAccountID: String?
    @State private var expanded = false
    @State private var hovering = false
    @State private var compactHeader = false
    @State private var hasMoreBadges = false
    @State private var profiles: [String: DropCreator] = [:]
    @Environment(NavigationModel.self) private var navigation
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var campaigns: [CampaignViewData] { group.campaigns.map(\.campaign) }

    var body: some View {
        let rows = CreatorDropsRow.rows(for: campaigns)
        return LazyVStack(alignment: .leading, spacing: 0) {
            Button { expanded.toggle() } label: {
                HStack(spacing: 16) {
                    header(rows)
                    disclosure
                }
                .onGeometryChange(for: Bool.self) { $0.size.width < 490 } action: { compactHeader = $0 }
                .padding(.vertical, 15)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: hovering)
            .accessibilityLabel("\(group.gameName), \(summary)")
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")
            .accessibilityHint(expanded ? "Hide streamers" : "View streamers")

            if expanded {
                ForEach(rows) { row in
                    VStack(spacing: 0) {
                        Divider()
                        CreatorStreamerView(
                            row: row, profile: profiles[row.id] ?? row.creator, selectedAccountID: selectedAccountID
                        )
                        .padding(.vertical, 12)
                    }
                    .task(id: row.creator) {
                        guard let creator = row.creator, !creator.id.isEmpty,
                              creator.login.isEmpty || creator.avatarURL == nil,
                              profiles[row.id] == nil,
                              let miner = navigation.minerManager.miners.first,
                              let engine = navigation.minerManager.getEngine(minerId: miner.id),
                              let profile = await engine.creatorProfile(id: creator.id),
                              !Task.isCancelled else { return }
                        profiles[row.id] = DropCreator(
                            id: creator.id, login: profile.login.isEmpty ? creator.login : profile.login,
                            displayName: profile.displayName.isEmpty ? creator.displayName : profile.displayName,
                            avatarURL: profile.avatarURL ?? creator.avatarURL
                        )
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .background { AppearanceRoundedSurface(role: .secondary, cornerRadius: TahoeMetrics.card) }
    }

    private func header(_ rows: [CreatorDropsRow]) -> some View {
        // Use the space occupied by the game card’s subscription notice for
        // broadcaster captions. Watch-only cards keep a single-line heading.
        let paid = campaigns.contains { $0.hasSubscriptionRequiredRewards }
        return DropsCampaignHeader(hasSubscriptionRewards: false) {
            LinearGradient(
                colors: [Color(red: 0.67, green: 0.41, blue: 1), Color(red: 0.48, green: 0.2, blue: 0.96),
                         Color(red: 0.28, green: 0.08, blue: 0.67)],
                startPoint: .topLeading, endPoint: .bottomTrailing
            )
            .overlay {
                TwitchLogo(color: .white.opacity(0.11)).frame(width: 155, height: 155).offset(x: 24, y: 18)
                TwitchLogo(color: .white).frame(width: 48, height: 48)
                    .shadow(color: .black.opacity(0.18), radius: 4, y: 3)
            }
        } title: {
            let title = Text(group.gameName).font(.system(size: 16, weight: .semibold))
            let counts = Text(summary).font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
            if paid {
                VStack(alignment: .leading, spacing: 3) {
                    title
                    counts
                }
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        title
                        counts
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        title
                        counts
                    }
                }
            }
        } rewards: {
            // Each caption travels with its own badges when the shelf scrolls.
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 20) {
                    ForEach(rows) { row in
                        let creator = profiles[row.id] ?? row.creator
                        let title = row.title(for: creator)
                        VStack(alignment: .leading, spacing: paid ? 9 : 7) {
                            HStack(spacing: 5) {
                                CachedAvatarImage(url: creator?.avatarURL) {
                                    TwitchLogo().padding(2).background(.purple.opacity(0.12))
                                }
                                .frame(width: 14, height: 14)
                                .clipShape(Circle())
                                Text(title).font(.caption.weight(.semibold)).lineLimit(1)
                            }
                            .frame(maxWidth: row.campaigns.count == 1 && row.campaigns.first?.drops.count == 1 ? 56 : 120, alignment: .leading)
                            .help(title)
                            HStack(spacing: 8) {
                                ForEach(row.campaigns) { campaign in
                                    ForEach(campaign.creatorRewards(for: selectedAccountID)) { drop in
                                        BeautifulRewardCard(drop: drop, accountStates: campaign.accountStates,
                                                            style: .creator, compactSpacing: false)
                                    }
                                }
                            }
                        }
                    }
                }
                .onGeometryChange(for: Bool.self) { proxy in
                    guard let viewport = proxy.bounds(of: .scrollView) else { return false }
                    return proxy.size.width > viewport.maxX + 1
                } action: { hasMoreBadges = $0 }
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            .mask {
                HStack(spacing: 0) {
                    Color.black
                    if hasMoreBadges {
                        LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                            .frame(width: 32)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var summary: String {
        let count = group.campaigns.count
        let rewards = group.campaigns.reduce(0) { $0 + $1.campaign.drops.count }
        return "\(count) \(count == 1 ? "campaign" : "campaigns")  ·  \(rewards) \(rewards == 1 ? "reward" : "rewards")"
    }

    private var disclosure: some View {
        HStack(spacing: 7) {
            if !compactHeader {
                Text(expanded ? "Hide streamers" : "View streamers")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(hovering ? .primary : .secondary)
            }
            Image(systemName: expanded ? "chevron.down" : "chevron.right")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(hovering || compactHeader ? .secondary : .tertiary)
        }
        .fixedSize()
    }
}

private extension CampaignViewData {
    func creatorRewards(for accountID: String?) -> [DropViewData] {
        let ordered = drops.sorted { !$0.isSubscriptionRequired && $1.isSubscriptionRequired }
        guard let accountID else { return ordered }
        return ordered.map { $0.projected(forAccountID: accountID) }
    }
}

private struct CreatorStreamerView: View {
    let row: CreatorDropsRow
    let profile: DropCreator?
    let selectedAccountID: String?

    private var name: String { row.title(for: profile) }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            CachedAvatarImage(url: profile?.avatarURL) {
                TwitchLogo().padding(9).background(.purple.opacity(0.12))
            }
            .frame(width: 42, height: 42)
            .clipShape(Circle())
            .padding(.top, 5)
            VStack(alignment: .leading, spacing: 12) {
                ForEach(row.campaigns) { campaign in
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 20) {
                            details(campaign)
                            Spacer(minLength: 0)
                            rewards(campaign).fixedSize()
                        }
                        VStack(alignment: .leading, spacing: 10) {
                            details(campaign)
                            ViewThatFits(in: .horizontal) {
                                rewards(campaign).fixedSize()
                                VStack(alignment: .leading, spacing: 6) { rewardItems(campaign) }
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func details(_ campaign: CampaignViewData) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if campaign.id == row.campaigns.first?.id {
                if let login = profile?.login, !login.isEmpty,
                   let url = URL(string: "https://www.twitch.tv")?.appendingPathComponent(login) {
                    Link(destination: url) {
                        HStack(spacing: 5) {
                            Text(name).font(.headline)
                            Image(systemName: "arrow.up.right").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                    .help("Open \(name) on Twitch")
                } else {
                    Text(name).font(.headline)
                }
            }
            if !campaign.campaignName.isEmpty && campaign.campaignName != name {
                Text(campaign.campaignName).font(.subheadline).lineLimit(2)
            }
            Text(dateLabel(campaign)).foregroundStyle(.secondary).font(.caption)
            if campaign.accountStates.contains(where: {
                (selectedAccountID == nil || $0.accountId == selectedAccountID) && $0.miningStatus == .needsAuth
            }) {
                Label("Sign in to Twitch", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.orange)
            }
        }
        .frame(minWidth: 120, alignment: .leading)
    }

    private func dateLabel(_ campaign: CampaignViewData) -> String {
        let upcoming = campaign.startDate > Date()
        let date = upcoming ? campaign.startDate : campaign.endDate
        let verb = upcoming ? "Starts" : campaign.isExpired() ? "Ended" : "Ends"
        return "\(verb) \(date.formatted(date: .abbreviated, time: .shortened))"
    }

    private func rewards(_ campaign: CampaignViewData) -> some View {
        HStack(spacing: 16) { rewardItems(campaign) }
    }

    @ViewBuilder private func rewardItems(_ campaign: CampaignViewData) -> some View {
        ForEach(campaign.creatorRewards(for: selectedAccountID)) { drop in
            HStack(spacing: 8) {
                BeautifulRewardCard(drop: drop, accountStates: campaign.accountStates, style: .thumbnail, compactSpacing: true)
                Group {
                    if drop.isClaimed {
                        Label("Claimed", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    } else if drop.isClaimable {
                        Label("Claimable", systemImage: "sparkles").foregroundStyle(.orange)
                    } else if drop.isSubscriptionRequired {
                        let count = drop.requiredSubs ?? 0
                        Label(count > 1 ? "\(count) paid subs" : "Paid sub", systemImage: "creditcard.fill")
                    } else {
                        let required = BeautifulRewardCard.duration(minutes: drop.requiredMinutes)
                        let watched = BeautifulRewardCard.duration(minutes: drop.currentMinutes)
                        Label(drop.currentMinutes > 0 ? "\(watched) / \(required)" : required, systemImage: "timer")
                            .monospacedDigit()
                    }
                }
                .font(.subheadline.weight(.medium))
                .frame(width: 110, alignment: .leading)
            }
        }
    }
}

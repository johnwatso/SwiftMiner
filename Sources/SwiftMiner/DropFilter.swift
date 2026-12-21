import Foundation
import SwiftMinerCore

/// Filter options for the Drops list view.
public enum DropFilter: String, CaseIterable, Identifiable, Hashable, Codable {
    case active
    case prioritised
    case needsSetup
    case upcoming
    case completed
    case ended

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .active: return "Active"
        case .prioritised: return "Prioritised"
        case .needsSetup: return "Needs Setup"
        case .upcoming: return "Upcoming"
        case .completed: return "Completed"
        case .ended: return "Ended"
        }
    }

    public var symbol: String {
        switch self {
        case .active: return "bolt.fill"
        case .prioritised: return "star.fill"
        case .needsSetup: return SystemSymbolCompatibility.resolvedName(for: "personalhotspot.slash")
        case .upcoming: return "calendar.badge.clock"
        case .completed: return "checkmark.circle.fill"
        case .ended: return "clock"
        }
    }
}

/// Each campaign contributes once to All, even when several chips match it.
struct DropsFilterCounts {
    private(set) var total = 0
    private var counts: [DropFilter: Int] = [:]

    subscript(filter: DropFilter) -> Int { counts[filter, default: 0] }

    mutating func record(_ filters: Set<DropFilter>) {
        guard !filters.isEmpty else { return }
        total += 1
        for filter in filters {
            counts[filter, default: 0] += 1
        }
    }
}

/// Drops-filter rules that must remain independent of the miner scheduler.
/// An unlinked campaign remains actionable in Drops because linking the game
/// account is a setup task, even when an explicit priority lets mining proceed.
enum DropsCampaignFilterRules {
    /// Specific chips use additive (OR) behaviour. With no chips selected,
    /// no campaigns match.
    static func matchesSelectedFilters(
        campaignFilters: Set<DropFilter>,
        selectedFilters: Set<DropFilter>
    ) -> Bool {
        !campaignFilters.intersection(selectedFilters).isEmpty
    }

    static func allFiltersSelected(in selectedFilters: Set<DropFilter>) -> Bool {
        Set(DropFilter.allCases).isSubset(of: selectedFilters)
    }

    static func togglingAllFilters(in selectedFilters: Set<DropFilter>) -> Set<DropFilter> {
        allFiltersSelected(in: selectedFilters) ? [] : Set(DropFilter.allCases)
    }

    static func migratingLegacyAllSelection(
        _ selectedFilters: Set<DropFilter>,
        migrationAlreadyApplied: Bool
    ) -> Set<DropFilter> {
        guard !migrationAlreadyApplied, selectedFilters.isEmpty else { return selectedFilters }
        return Set(DropFilter.allCases)
    }

    static func matchesPrioritised(
        _ campaign: CampaignViewData,
        priorityGameNames: [String],
        priorityGameIDs: Set<String> = []
    ) -> Bool {
        let campaignID = normalizedID(campaign.gameId)
        if !campaignID.isEmpty,
           priorityGameIDs.contains(where: { normalizedID($0) == campaignID }) {
            return true
        }

        let campaignName = comparableGameName(campaign.gameName)
        guard !campaignName.isEmpty else { return false }
        // Same matcher the engine's campaign selection uses, so wildcard
        // priorities (e.g. "Call of Duty*") count here as they do for mining.
        return priorityGameNames.contains { comparableGameName($0) == campaignName }
            || PriorityGameMatcher(priorityGameNames).matches(gameId: campaign.gameId ?? "", gameName: campaign.gameName)
    }

    /// Classify each campaign before grouping by game. A merged reward can
    /// reach 100% as soon as one miner earns one tier.
    static func filters(
        for campaign: CampaignViewData,
        selectedAccountId: String? = nil,
        isPrioritised: Bool = false,
        now: Date
    ) -> Set<DropFilter> {
        let curated = campaign.relevance != .irrelevant || campaign.isCreatorDrop
        if campaign.isExpired(now: now) { return curated ? [.ended] : [] }

        var result: Set<DropFilter> = isPrioritised ? [.prioritised] : []
        if campaign.startDate > now {
            if curated || isPrioritised { result.insert(.upcoming) }
            return result
        }

        let accounts = campaign.accountStates.filter {
            selectedAccountId == nil || $0.accountId == selectedAccountId
        }
        // Older snapshots have only inventory. A selected live miner can
        // also arrive before its row, in which case ignore other miners.
        let completed = campaign.accountStates.isEmpty
            ? campaign.isCompleted
            : !accounts.isEmpty && accounts.allSatisfy { $0.miningStatus == .claimed }
        if completed {
            result.insert(.completed)
            return result
        }

        // Creator badges arrive with no game account link. Only a real Twitch
        // sign-in problem needs setup, including on pre-upgrade snapshots.
        if campaign.isCreatorDrop {
            if accounts.contains(where: { $0.miningStatus == .needsAuth }) { result.insert(.needsSetup) }
            let available = accounts.filter { $0.miningStatus != .needsAuth }
            if !available.isEmpty && available.allSatisfy({ $0.miningStatus == .claimed || $0.miningStatus == .claimedUnlinked }) {
                result.insert(.completed)
            } else if accounts.isEmpty || !available.isEmpty {
                result.insert(.active)
            }
            return result
        }

        // Public, unlinked games can be outside the curated feed. They still
        // belong in Needs Setup, including claims awaiting a game link.
        if accounts.contains(where: { needsSetup($0, in: campaign) }) {
            result.insert(.needsSetup)
        }
        if (curated || isPrioritised) && (accounts.isEmpty || accounts.contains(where: {
            $0.miningStatus == .mining || $0.miningStatus == .ready || $0.miningStatus == .idle
        })) {
            result.insert(.active)
        }
        return result
    }

    private static func needsSetup(_ account: AccountState, in campaign: CampaignViewData) -> Bool {
        switch account.miningStatus {
        case .claimedUnlinked, .needsAuth:
            return true
        case .blocked:
            // Global claim counts include other miners. Check this miner's
            // rewards before deciding that nothing remains to be earned.
            if campaign.drops.isEmpty { return account.claimedDropCount < campaign.totalDrops }
            return campaign.drops.contains {
                let drop = $0.projected(forAccountID: account.accountId)
                return !drop.isClaimed && (!drop.isSubscriptionRequired || drop.currentMinutes > 0)
            }
        default:
            return false
        }
    }

    private static func normalizedID(_ value: String?) -> String {
        value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
    }

    private static func comparableGameName(_ value: String) -> String {
        value
            .lowercased()
            .unicodeScalars
            .filter { CharacterSet.alphanumerics.contains($0) }
            .map(String.init)
            .joined()
    }
}

/// Filter options for the Activity Log view.
public enum EventFilter: String, CaseIterable, Identifiable, Hashable, Codable {
    case mining
    case heartbeats
    case drops
    case warnings
    case errors
    case accountLink
    case scan
    case discord
    case audit
    case updates
    case system

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .mining: return "Mining"
        case .heartbeats: return "Heartbeats"
        case .drops: return "Drops"
        case .warnings: return "Warnings"
        case .errors: return "Errors"
        case .accountLink: return "Linking"
        case .scan: return "Scan"
        case .discord: return "Discord"
        case .audit: return "Audit"
        case .updates: return "Updates"
        case .system: return "System"
        }
    }

    public var symbol: String {
        switch self {
        case .mining: return "bolt.circle"
        case .heartbeats: return "heart.fill"
        case .drops: return "shippingbox"
        case .warnings: return "exclamationmark.triangle"
        case .errors: return "xmark.octagon"
        case .accountLink: return SystemSymbolCompatibility.resolvedName(for: "personalhotspot.slash")
        case .scan: return "barcode.viewfinder"
        case .discord: return "checkmark.message.fill"
        case .audit: return "person.text.rectangle"
        case .updates: return "arrow.down.circle"
        case .system: return "gearshape"
        }
    }

    public var description: String {
        switch self {
        case .mining:
            return "Streams the miner is trying, watching, or switching between."
        case .heartbeats:
            return "Background watch signals that keep Twitch counting progress."
        case .drops:
            return "Progress updates, ready-to-claim rewards, and claims."
        case .warnings:
            return "Things to notice, but the miner kept running."
        case .errors:
            return "Problems that stopped something from working."
        case .accountLink:
            return "Games that need account linking before drops can count."
        case .scan:
            return "Campaign checks and why some campaigns were skipped."
        case .discord:
            return "DMs sent to linked Discord users for setup, drops, and recovery."
        case .audit:
            return "Web dashboard activity: sign-ins and priority changes made by users."
        case .updates:
            return "App update checks, downloads, and automatic installs."
        case .system:
            return "App startup, setup, and other general messages."
        }
    }
}

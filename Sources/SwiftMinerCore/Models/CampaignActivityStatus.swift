import Foundation

/// Resolved status for a specific campaign from a miner's perspective (Phase: Attention System).
public enum CampaignActivityStatus: Sendable, Equatable {
    /// Actively watching/mining this campaign.
    case watching
    
    /// Campaign is active but the account is not linked.
    case requiresLink
    
    /// Campaign is upcoming.
    case upcoming
    
    /// Campaign has expired.
    case expired
    
    /// Campaign has no remaining rewards.
    case completed

    /// Campaign has drops that require purchasing Twitch subscriptions.
    case requiresSubscription

    /// Campaign is live, but no participating channels are broadcasting.
    case waitingForStream
    
    /// The user-facing label for this status.
    public var label: String {
        switch self {
        case .watching: return "Watching"
        case .requiresLink: return "Requires linked account"
        case .upcoming: return "Campaign upcoming"
        case .expired: return "Campaign expired"
        case .completed: return "Completed"
        case .requiresSubscription: return "Requires subscription"
        case .waitingForStream: return "Waiting — No channels live"
        }
    }
}

// MARK: - Factory

extension Campaign {
    /// Resolves the activity status for this campaign relative to a specific miner.
    @MainActor
    public func activityStatus(for miner: MinerManager.ManagedMiner) -> CampaignActivityStatus {
        // If SwiftMiner is actively watching this campaign, surface that first.
        // Missing game-account linkage remains a warning elsewhere, not a reason
        // to hide active mining.
        if miner.status == .watching && miner.currentCampaignId == id {
            return .watching
        }

        // 1. Account linkage warning
        if miner.needsAccountLink(self) {
            return .requiresLink
        }

        let statesByDropId = Dictionary(
            (miner.stateStore?.dropStates ?? []).map { ($0.dropId, $0) },
            uniquingKeysWith: DropState.preferred
        )
        // TV-only paid tiers are part of the displayed status, even when
        // every watch tier is complete. Keep eligibility on the mining row.
        let display = forDisplay
        let allDropsComplete = !display.drops.isEmpty && display.drops.allSatisfy { drop in
            if drop.isClaimed { return true }
            guard let state = statesByDropId[drop.id] else { return false }
            // Zero watch minutes cannot prove a subscription was purchased.
            return state.isClaimed || (state.isComplete && (!drop.isSubscriptionRequired || state.requiredMinutes > 0))
        }

        if allDropsComplete {
            return .completed
        }
        
        // 2. Time window
        if Date() < startDate {
            return .upcoming
        }
        if Date() > endDate {
            return .expired
        }
        
        // 3. Subscription-required drops without progress
        if !display.subscriptionRequiredDrops.isEmpty && eligibleDrops.isEmpty {
            return .requiresSubscription
        }

        // 4. Eligibility (all claimed or precondition locked)
        if eligibleDrops.isEmpty {
            return .completed
        }

        // 5. Fallback (campaign is ready but nothing to watch right now)
        return .waitingForStream
    }
}

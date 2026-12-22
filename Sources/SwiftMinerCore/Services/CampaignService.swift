import Foundation

/// Stateless service for fetching and enriching Twitch drop campaigns.
public enum CampaignService {
    
    /// Fetch all drop campaigns and enrich them with account-specific inventory data.
    /// - Parameters:
    ///   - apiClient: The authenticated API client to use for the fetch.
    ///   - inventoryService: The account-specific inventory service for enrichment.
    /// - Returns: The enriched campaigns and the inventory snapshot they were merged against.
    ///   The snapshot is returned rather than re-read by the caller so that every decision in
    ///   one refresh — enrichment, and the caller's own preservation pass — is made against
    ///   the same account state.
    public static func fetchCampaigns(
        using apiClient: TwitchAPIClient,
        inventoryService: InventoryService,
        forceInventoryRefresh: Bool = false
    ) async throws -> (campaigns: [Campaign], inventory: InventorySnapshot) {
        // Parallelize fetching campaigns and inventory to speed up discovery
        async let campaignsTask = apiClient.fetchDropCampaigns()
        async let inventoryTask: InventorySnapshot = {
            if forceInventoryRefresh {
                // The post-claim campaign refresh must not reconcile restored definitions
                // against a pre-claim snapshot. A forced inventory failure is safer to
                // surface than to make a mining decision from stale claimed state.
                return try await inventoryService.fetchInventory(forceRefresh: true)
            }
            do {
                return try await inventoryService.fetchInventory()
            } catch {
                return await inventoryService.currentSnapshot() ?? .empty(accountId: "")
            }
        }()

        let (dashboardCampaigns, snapshot) = try await (campaignsTask, inventoryTask)
        let reconciled = await apiClient.reconcileDiscoveredCampaigns(
            dashboard: dashboardCampaigns,
            discovered: snapshot.discoveredCampaigns
        )
        return (DropsService.mergeInventory(snapshot, into: reconciled), snapshot)
    }

    /// Combines the broad dashboard campaign with account-specific Inventory metadata.
    /// Inventory is allowed to fill fields that the dashboard omitted, especially approved
    /// channels for short-lived esports campaigns.
    ///
    /// `inventoryDefinesDrops` is set for accounts whose campaigns come from live channels
    /// rather than the dashboard. `DropsHighlightService_AvailableDrops` omits each reward's
    /// type, so such a drop reads as an in-game item until inventory says otherwise — WARDOGS'
    /// badge was mined for a quarter of an hour with badge campaigns switched off. Once
    /// inventory has the campaign its drop list is used outright: it lists every watch-time
    /// tier with full definitions and leaves out subscription rewards, whose unknown type
    /// would otherwise keep a badge-only campaign looking like an in-game one.
    internal static func mergeDashboardCampaign(
        _ dashboard: Campaign,
        withInventory inventory: Campaign,
        inventoryDefinesDrops: Bool = false
    ) -> Campaign {
        let drops: [Drop]
        if dashboard.drops.isEmpty {
            drops = inventory.drops
        } else if inventoryDefinesDrops, !inventory.drops.isEmpty {
            drops = inventory.drops
        } else {
            drops = dashboard.drops
        }
        return Campaign(
            id: dashboard.id,
            name: dashboard.name.isEmpty ? inventory.name : dashboard.name,
            game: dashboard.game.name.isEmpty ? inventory.game : dashboard.game,
            status: dashboard.status,
            startDate: dashboard.startDate,
            endDate: dashboard.endDate,
            drops: drops,
            channels: dashboard.channels.isEmpty ? inventory.channels : dashboard.channels,
            isAccountConnected: dashboard.isAccountConnected || inventory.isAccountConnected,
            allowIsEnabled: dashboard.allowIsEnabled ?? inventory.allowIsEnabled,
            isPrioritised: dashboard.isPrioritised
        )
    }
}

extension TwitchAPIClient {
    /// Both the UI and the miner use the same account-specific definitions. Keep
    /// the entire reconciliation pass on this actor so no other refresh can
    /// change the remembered facts between campaigns in the same snapshot.
    func reconcileDiscoveredCampaigns(
        dashboard: [Campaign], discovered: [Campaign], forDisplay: Bool = false, cachedFeed: [Campaign] = []
    ) -> [Campaign] {
        let inventoryDefinesDrops = !canReadDropsDashboard
        var inventoryDefinitions = Set<Int>()
        var campaigns = dashboard
        if !discovered.isEmpty {
            // Preserve the original first-match and append order even when Twitch
            // returns a duplicate. Index once instead of searching for each item.
            var indices: [String: Int] = [:]
            for (index, campaign) in dashboard.enumerated() where indices[campaign.id] == nil {
                indices[campaign.id] = index
            }
            for campaign in discovered {
                if inventoryDefinesDrops, !campaign.drops.isEmpty {
                    inventoryDefinitions.insert(indices[campaign.id] ?? campaigns.count)
                }
                guard let index = indices[campaign.id] else {
                    Logger.campaigns.info("Discovered campaign from inventory: \(campaign.name)")
                    indices[campaign.id] = campaigns.count
                    campaigns.append(campaign)
                    continue
                }
                let existing = campaigns[index]
                let merged = CampaignService.mergeDashboardCampaign(
                    existing, withInventory: campaign, inventoryDefinesDrops: inventoryDefinesDrops
                )
                if merged.isAccountConnected && !existing.isAccountConnected {
                    Logger.campaigns.info("Inventory confirmed connection for \(campaign.name)")
                }
                if existing.channels.isEmpty && !merged.channels.isEmpty {
                    Logger.campaigns.info("Inventory supplied \(merged.channels.count) approved channel(s) for \(campaign.name)")
                }
                campaigns[index] = merged
            }
        }
        // Inventory-only campaigns can also lose definitions on a later refresh.
        // Game-less entries (Creator Drops) are dropped only after merging, because a
        // dashboard row can arrive without its game and take it from inventory.
        guard inventoryDefinesDrops else {
            return campaigns.filter(\.hasGame).map { reconcilingCampaign($0) }
        }

        // TV clients bypass the dashboard detail fetch that normally loads
        // and flushes the per-account campaign cache.
        loadPersistedCampaignCachesIfNeeded()
        // A cold feed can recover the last channel definitions from this account's
        // disk cache. Never write them to the miner's typed watch definitions.
        for previous in cachedFeed where previous.isTimeActive && tvSubscriptionRewards[previous.id] == nil {
            let paid = previous.drops.filter(\.isSubscriptionRequired)
            if !paid.isEmpty { tvSubscriptionRewards[previous.id] = (paid, previous.endDate) }
        }
        for row in dashboard {
            let paid = row.drops.filter(\.isSubscriptionRequired)
            if !paid.isEmpty { tvSubscriptionRewards[row.id] = (paid, row.endDate) }
        }
        Self.pruneCache(&tvSubscriptionRewards, maxEntries: maxCampaignDetailsCacheEntries, expiresAt: { $0.expiresAt })
        defer {
            if !forDisplay {
                pruneRememberedCampaignFacts()
                persistCampaignCachesIfNeeded()
            }
        }

        return campaigns.enumerated().map { index, campaign in
            let hasInventory = inventoryDefinitions.contains(index)
            var source = campaign
            // Preserve channel-only watch tiers through partial replies without
            // mistaking them for authoritative inventory definitions. A fresh
            // inventory row always wins for the same ID.
            let known = lastKnownCampaignDrops[campaign.id]?.drops.filter { !$0.isSubscriptionRequired } ?? []
            var typedIDs = Set(known.map(\.id))
            if hasInventory {
                typedIDs.formUnion(source.drops.map(\.id))
                // Inventory can still be one tier behind a newly updated catalog.
                if index < dashboard.count, campaign.isTimeActive {
                    var seen = typedIDs
                    for tier in dashboard[index].drops where !tier.isSubscriptionRequired && seen.insert(tier.id).inserted {
                        source.drops.append(tier)
                    }
                }
            } else {
                source.drops.removeAll(where: \.isSubscriptionRequired)
                if campaign.isTimeActive, !known.isEmpty {
                    let byID = Dictionary(
                        known.map { ($0.id, $0) },
                        uniquingKeysWith: { first, _ in first }
                    )
                    source.drops = source.drops.map { byID[$0.id] ?? $0 }
                }
            }
            let update: CampaignFactUpdate = forDisplay ? .none : .tv(typedIDs: typedIDs)
            var result = reconcilingCampaign(source, update: update)
            result.displayOnlySubscriptionDrops = tvSubscriptionRewards[campaign.id]?.drops
            return forDisplay ? result.forDisplay : result
        }
        .filter(\.hasGame)
    }
}

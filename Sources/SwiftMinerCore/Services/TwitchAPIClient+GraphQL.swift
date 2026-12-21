// GraphQL operations for TwitchAPIClient. Split from TwitchAPIClient.swift;
// same actor, same isolation.
import Foundation

extension TwitchAPIClient {
    // MARK: - GraphQL Methods

    /// Fetch drop campaigns
    public func fetchDropCampaigns() async throws -> [Campaign] {
        if let dropCampaignRefresh {
            return try await dropCampaignRefresh.task.value
        }

        let refreshID = UUID()
        let refreshTask = Task { [self] in
            try await fetchDropCampaignsUncoalesced()
        }
        dropCampaignRefresh = DropCampaignRefresh(id: refreshID, task: refreshTask)

        do {
            let campaigns = try await refreshTask.value
            if dropCampaignRefresh?.id == refreshID {
                dropCampaignRefresh = nil
            }
            return campaigns
        } catch {
            if dropCampaignRefresh?.id == refreshID {
                dropCampaignRefresh = nil
            }
            throw error
        }
    }

    /// Performs the actual dashboard/detail fan-out. Callers enter through
    /// `fetchDropCampaigns()`, which shares this work when the mining engine and the
    /// Drops projection ask for the same cold data at launch.
    private func fetchDropCampaignsUncoalesced() async throws -> [Campaign] {
        guard canReadDropsDashboard else {
            if let shared = await campaignsFromSharedOperatorCatalog() {
                return shared
            }
            return try await discoverCampaignsFromLiveChannels()
        }

        let request = graphQLRequest(
            for: .viewerDropsDashboard,
            variables: ["fetchRewardCampaigns": false]
        )

        let data = try await makeGraphQLRequest(request: request)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]

        await traceGQLResponse("ViewerDropsDashboard raw", data: data, maxCharacters: 3000)

        guard let responseData = json?["data"] as? [String: Any] else {
            await traceGQLDebug { "[TwitchAPIClient] fetchDropCampaigns: missing data object" }
            if let failure = reportedServerFailure(.viewerDropsDashboard, in: data) { throw failure }
            throw TwitchMinerError.twitchAPICompatibility(
                operation: "ViewerDropsDashboard",
                reason: "Twitch returned no data object."
            )
        }

        // Twitch GQL response can have dropCampaigns either under currentUser or directly under root
        let currentUser = responseData["currentUser"] as? [String: Any]
        let drops = (currentUser?["dropCampaigns"] as? [[String: Any]]) ?? (responseData["dropCampaigns"] as? [[String: Any]])

        guard let drops = drops else {
            let hasCurrentUser = currentUser != nil
            await traceGQLDebug { "[TwitchAPIClient] fetchDropCampaigns: unexpected shape — currentUser=\(hasCurrentUser), drops=nil" }
            // Twitch drops the campaign list, with an `errors` entry saying why, when its
            // backend is failing for this account. That is an outage to wait out, not a
            // stale hash: reporting it as one stopped the worker and told users to update.
            if let failure = reportedServerFailure(.viewerDropsDashboard, in: data) { throw failure }
            throw TwitchMinerError.twitchAPICompatibility(
                operation: "ViewerDropsDashboard",
                reason: "The response no longer contains drop campaigns."
            )
        }

        let dropsCount = drops.count
        await traceGQLDebug { "[TwitchAPIClient] fetchDropCampaigns: \(dropsCount) raw campaigns from API" }
        
        // Build basic campaigns first, then only fetch details for time-active ones
        let parsedCampaigns = drops.compactMap { drop -> Campaign? in
            guard drop["id"] as? String != nil else { return nil }
            return parseBasicCampaign(from: drop)
        }
        // A rejected shell is a campaign Twitch listed that we cannot act on. Count it for the
        // miner to report; `Logger.api` alone never reaches a diagnostic export.
        recordRejectedCampaignShells(drops.count - parsedCampaigns.count)
        let basicCampaigns = CampaignMergeEngine.deduplicatedByID(parsedCampaigns)
        if basicCampaigns.count != parsedCampaigns.count {
            Logger.campaigns.warning(
                "ViewerDropsDashboard returned \(parsedCampaigns.count - basicCampaigns.count) duplicate campaign(s)"
            )
        }

        let activeCampaigns = basicCampaigns.filter { $0.isActive }
        let inactiveCampaigns = basicCampaigns.filter { !$0.isActive }
        await traceGQLDebug { "[TwitchAPIClient] fetchDropCampaigns: \(activeCampaigns.count) active campaigns, fetching details" }

        // Fetch campaign details with a concurrency cap of 10 to avoid socket exhaustion.
        // The details request identifies the account by numeric user ID; see
        // `dropCampaignDetailsUserVariable`. `userLogin` still keys the per-account cache.
        var enrichedActive = activeCampaigns
        if !activeCampaigns.isEmpty {
            let maxConcurrent = 10
            try await withThrowingTaskGroup(of: (Int, Campaign).self) { group in
                var nextIndex = 0

                func addNext() {
                    guard nextIndex < activeCampaigns.count else { return }
                    let i = nextIndex
                    var campaign = activeCampaigns[i]
                    nextIndex += 1
                    group.addTask {
                        do {
                            let details = try await self.fetchCampaignDetails(
                                campaignId: campaign.id,
                                userLogin: self.userLogin,
                                basicCampaign: campaign
                            )
                            let merged = Self.mergeBasicCampaign(campaign, withDetails: details)
                            campaign = await self.reconcilingCampaign(merged)
                        } catch {
                            Logger.api.error("Failed to fetch details for campaign \(campaign.id): \(error)")
                        }
                        return (i, campaign)
                    }
                }

                // Seed initial batch
                for _ in 0..<min(maxConcurrent, activeCampaigns.count) {
                    addNext()
                }

                // As each task finishes, slot result in-place and start the next one
                for try await (i, campaign) in group {
                    enrichedActive[i] = campaign
                    addNext()
                }
            }
        }

        let campaigns = enrichedActive + inactiveCampaigns
        // Once per refresh, not once per campaign. `remember()` runs for every campaign in the
        // fan-out, and pruning there is O(cache) each time — ~600 entries × ~100 campaigns per
        // account per cycle, for a bound that only needs checking when the cycle ends.
        pruneRememberedCampaignFacts()
        persistCampaignCachesIfNeeded()
        await traceGQLDebug { "[TwitchAPIClient] fetchDropCampaigns: \(campaigns.count) parsed successfully" }
        return campaigns
    }

    /// Uses the operator's complete dashboard as a discovery map for a TV-session account.
    /// The snapshot contains no operator state. Local campaigns already found for this viewer
    /// remain in the union, while the richer operator definition wins for matching IDs; this
    /// viewer's inventory is merged later by `CampaignService` and remains authoritative for
    /// progress, claims and account linkage.
    private func campaignsFromSharedOperatorCatalog() async -> [Campaign]? {
        guard let snapshot = await SharedTwitchLookupCache.shared.campaignCatalogSnapshot(),
              !snapshot.campaigns.isEmpty else { return nil }

        let local = (discoveredCampaigns?.campaigns ?? [])
            + (provisionalDiscoveredCampaigns?.campaigns ?? [])
        let campaigns = Self.mergingSharedCampaignCatalog(
            snapshot.campaigns,
            withLocalCampaigns: local
        )
        discoveredCampaignIDs.formUnion(campaigns.map(\.id))
        Logger.campaigns.info(
            "Using operator campaign catalogue: \(snapshot.campaigns.count) shared, \(local.count) locally discovered"
        )
        return campaigns
    }

    /// Called after `DropsService` has merged the operator's own inventory and preserved any
    /// still-active campaign omitted by one Twitch response. Publishing at that boundary keeps
    /// a transient partial dashboard/detail response from replacing a known-good shared map.
    func publishSharedCampaignCatalogIfProvider(_ campaigns: [Campaign]) async {
        guard publishesSharedCampaignCatalog, canReadDropsDashboard, let accountId else { return }
        await SharedTwitchLookupCache.shared.storeCampaignCatalog(
            campaigns,
            sourceAccountID: accountId,
            ttl: sharedCampaignCatalogTTL
        )
        Logger.campaigns.info(
            "Operator campaign catalogue published \(campaigns.count) campaign(s) for limited-session miners"
        )
    }

    nonisolated static func mergingSharedCampaignCatalog(
        _ shared: [Campaign],
        withLocalCampaigns local: [Campaign]
    ) -> [Campaign] {
        var byID = Dictionary(
            uniqueKeysWithValues: CampaignMergeEngine.deduplicatedByID(shared).map { ($0.id, $0) }
        )
        for campaign in local where byID[campaign.id] == nil {
            byID[campaign.id] = campaign
        }
        return byID.values.sorted {
            if $0.endDate != $1.endDate { return $0.endDate < $1.endDate }
            return $0.id < $1.id
        }
    }

    /// Restores the campaign-details and link-state caches from disk on first use.
    ///
    /// Without this, every cold launch re-fetched `DropCampaignDetails` for each of the
    /// ~100 time-active campaigns per account through the coordinated request gate — the
    /// bulk of the wait before mining starts.
    ///
    /// Existing in-memory entries always win: a live cycle's answer is never displaced by
    /// a file. Loading is deferred until a login is known, because the cache keys embed it.
    func loadPersistedCampaignCachesIfNeeded() {
        guard persistsCampaignCaches, !hasLoadedPersistedCampaignCaches, !userLogin.isEmpty else { return }
        hasLoadedPersistedCampaignCaches = true

        let contents = CampaignDetailsDiskCache.load(userLogin: userLogin)
        guard !contents.isEmpty else { return }

        for (key, entry) in contents.details where campaignDetailsByKey[key] == nil {
            campaignDetailsByKey[key] = CampaignDetailsCacheEntry(
                campaign: entry.campaign,
                expiresAt: entry.expiresAt
            )
        }
        for (campaignId, entry) in contents.approvedChannels where lastKnownApprovedChannels[campaignId] == nil {
            lastKnownApprovedChannels[campaignId] = entry.channels
            lastKnownApprovedChannelExpiry[campaignId] = entry.expiresAt
        }
        for (key, entry) in contents.linkStates where campaignLinkStateByKey[key] == nil {
            campaignLinkStateByKey[key] = CampaignLinkStateEntry(
                isAccountConnected: entry.isAccountConnected,
                expiresAt: entry.expiresAt
            )
        }
        for (campaignId, entry) in contents.rememberedCampaigns where lastKnownCampaignDrops[campaignId] == nil {
            lastKnownCampaignDrops[campaignId] = RememberedCampaignEntry(
                drops: entry.drops,
                allowIsEnabled: entry.allowIsEnabled,
                expiresAt: entry.expiresAt,
                channelWatchDrops: entry.channelWatchDrops
            )
        }

        Self.pruneCache(
            &campaignDetailsByKey,
            maxEntries: maxCampaignDetailsCacheEntries,
            expiresAt: { $0.expiresAt }
        )
        Self.pruneCache(
            &campaignLinkStateByKey,
            maxEntries: maxCampaignDetailsCacheEntries,
            expiresAt: { $0.expiresAt }
        )
        Self.pruneCache(
            &lastKnownCampaignDrops,
            maxEntries: maxCampaignDetailsCacheEntries,
            expiresAt: { $0.expiresAt }
        )

        let restoredDetails = campaignDetailsByKey.count
        let restoredLinkStates = campaignLinkStateByKey.count
        let restoredCampaignFacts = lastKnownCampaignDrops.count
        Logger.campaigns.info(
            "[CampaignDetailsDiskCache] Restored \(restoredDetails) campaign details, \(restoredLinkStates) link states, \(restoredCampaignFacts) remembered campaign facts"
        )
    }

    /// Writes both caches out when they have gained anything since the last write. Called
    /// once at the end of a campaign refresh, so a cycle costs a single write rather than
    /// one per campaign, and an all-cache-hit cycle costs nothing.
    func persistCampaignCachesIfNeeded() {
        guard persistsCampaignCaches, campaignCachesNeedPersisting, !userLogin.isEmpty else { return }
        campaignCachesNeedPersisting = false

        CampaignDetailsDiskCache.save(
            details: campaignDetailsByKey.mapValues {
                CampaignDetailsDiskCache.DetailsEntry(campaign: $0.campaign, expiresAt: $0.expiresAt)
            },
            linkStates: campaignLinkStateByKey.mapValues {
                CampaignDetailsDiskCache.LinkStateEntry(
                    isAccountConnected: $0.isAccountConnected,
                    expiresAt: $0.expiresAt
                )
            },
            approvedChannels: approvedChannelsForPersistence(),
            rememberedCampaigns: lastKnownCampaignDrops.mapValues {
                CampaignDetailsDiskCache.RememberedCampaignEntry(
                    drops: $0.drops,
                    allowIsEnabled: $0.allowIsEnabled,
                    expiresAt: $0.expiresAt,
                    channelWatchDrops: $0.channelWatchDrops
                )
            },
            userLogin: userLogin
        )
    }

    /// A successful claim changes the account-specific drop state held inside the claimed
    /// campaign's detailed response. Remove that entry from memory and disk immediately so
    /// quitting before the next refresh cannot resurrect the pre-claim response on relaunch.
    ///
    /// Only the claimed campaign is affected. Claimed state is recomputed from inventory
    /// benefit IDs on every merge (`DropsService.mergeInventory`), so no other campaign's
    /// entry can be made wrong by a claim. Clearing all of them used to send every one of
    /// this account's ~130 active campaigns back to Twitch after each claim — mostly unlinked
    /// campaigns with no shared path — and clearing the cross-account metadata did the same
    /// to the other accounts' next expiries, although that copy carries no progress or claim
    /// state for a claim to invalidate. It is left alone.
    ///
    /// When neither the campaign nor the drop can be matched to an entry, every entry for
    /// this account is cleared, as before.
    func invalidateCampaignDetailsAfterClaim(campaignId: String? = nil, dropId: String? = nil) async {
        let keys = Self.campaignDetailsKeysToInvalidate(
            in: campaignDetailsByKey,
            campaignKey: campaignId.map { Self.cacheKey("campaign-details", userLogin, $0) },
            dropId: dropId
        )
        if let keys {
            for key in keys {
                campaignDetailsByKey.removeValue(forKey: key)
            }
        } else {
            campaignDetailsByKey.removeAll(keepingCapacity: true)
        }
        await PerformanceDiagnostics.shared.incrementCounter(
            keys == nil ? "DropCampaignDetails.claimInvalidation.all" : "DropCampaignDetails.claimInvalidation.scoped"
        )
        if persistsCampaignCaches {
            campaignCachesNeedPersisting = true
            persistCampaignCachesIfNeeded()
        }
    }

    /// The details entries a claim makes stale: the claimed campaign's, found by campaign id
    /// or else by the drop it contains. `nil` means nothing could be matched and the caller
    /// should fall back to clearing everything.
    nonisolated static func campaignDetailsKeysToInvalidate(
        in entries: [String: CampaignDetailsCacheEntry],
        campaignKey: String?,
        dropId: String?
    ) -> [String]? {
        if let campaignKey, entries[campaignKey] != nil {
            return [campaignKey]
        }
        if let dropId {
            let matches = entries
                .filter { _, entry in entry.campaign.drops.contains { drop in drop.id == dropId } }
                .map(\.key)
            if !matches.isEmpty { return matches }
        }
        // A campaign we know but have no entry for has nothing stale to remove.
        if campaignKey != nil { return [] }
        return nil
    }

    /// Fetch detailed campaign info including timeBasedDrops
    public func fetchCampaignDetails(
        campaignId: String,
        userLogin: String,
        basicCampaign: Campaign? = nil
    ) async throws -> Campaign {
        loadPersistedCampaignCachesIfNeeded()
        let cacheKey = Self.cacheKey("campaign-details", userLogin, campaignId)
        let now = Date()
        let knownLinkState = campaignLinkStateByKey[cacheKey].flatMap { $0.expiresAt > now ? $0 : nil }
        // Details outlive mutable account linkage, but only one field of a details entry is
        // account-specific. Drops, the ACL, the window and status are campaign-global and stay
        // good for the full `detailsCacheTTL`; `isAccountConnected` answers to the much shorter
        // `campaignLinkStateTTL`. So re-derive that one field on the way out rather than
        // discarding the entry.
        //
        // Discarding it instead costs far more than it looks: for a campaign the dashboard
        // reports unlinked — ~83 of ~97 time-active campaigns per account on John's estate —
        // every subsequent path is also gated on link state, so the request falls through to an
        // uncoalesced network fetch, per account, every twenty minutes. Measured against the
        // live diagnostics that is roughly 12x the observed `DropCampaignDetails` rate, on the
        // operation already carrying ~52 minutes of cumulative rate-limit wait. A throttled or
        // failed details fetch is one of the ways a degraded response arrives, so paying that
        // to avoid a stale link answer raises the odds of the failure this whole path exists
        // to survive.
        let cached = campaignDetailsByKey[cacheKey]
        if let cached, cached.expiresAt > now {
            let served = Self.applyingCurrentLinkState(
                to: cached.campaign,
                basicCampaign: basicCampaign,
                knownLinkState: knownLinkState
            )
            // An unlinked restricted campaign is cached for the long window because its ACL
            // could not be used here. Once it is linked, that ACL is the one this account
            // mines from, so it must be no older than the restricted window — refetch rather
            // than serve the unlinked-era copy.
            if !Self.isUnlinkedEraACLNowNeeded(cached: cached.campaign, served: served) {
                await recordCampaignDetailsPath("cacheHit")
                await traceGQLDebug { "[TwitchAPIClient] DropCampaignDetails cache hit for \(campaignId)" }
                return served
            }
            await recordCampaignDetailsPath("miss.newlyLinkedACL")
        } else {
            await recordCampaignDetailsPath(cached == nil ? "miss.absent" : "miss.expired")
        }
        // The cross-miner cache holds only campaign-global metadata; the account-specific
        // parts are supplied here. Everything except link state comes from `basicCampaign`,
        // which is already per-account. Link state is the one field a real fetch can know
        // and the dashboard can miss — `mergeBasicCampaign` takes `details || basic` — so
        // the shared path is only safe when this account's answer for this campaign is
        // already known: either the dashboard says connected, or a previous real fetch told
        // us. Without that, serving shared metadata could silently downgrade a linked
        // campaign to unlinked and drop it out of mining.
        let sharedKey = Self.cacheKey("campaign-metadata", campaignId)
        if let basicCampaign,
           basicCampaign.isAccountConnected || knownLinkState != nil,
           let shared = await SharedTwitchLookupCache.shared.campaignMetadata(for: sharedKey, now: now) {
            // Mirrors `mergeBasicCampaign`'s `details || basic`, with the remembered fetch
            // standing in for details.
            let reconstructed = Self.campaign(
                fromSharedMetadata: shared,
                accountContext: basicCampaign,
                isAccountConnected: basicCampaign.isAccountConnected
                    || (knownLinkState?.isAccountConnected ?? false)
            )
            let campaign = reconcilingCampaign(reconstructed, cacheKey: cacheKey)
            campaignDetailsByKey[cacheKey] = CampaignDetailsCacheEntry(
                campaign: campaign,
                expiresAt: Self.sharedCampaignDetailsExpiration(
                    now: now,
                    detailsTTL: detailsCacheTTL(for: campaign),
                    basicIsAccountConnected: basicCampaign.isAccountConnected,
                    knownLinkStateExpiresAt: knownLinkState?.expiresAt
                )
            )
            campaignCachesNeedPersisting = true
            await recordCampaignDetailsPath("sharedHit")
            await traceGQLDebug { "[TwitchAPIClient] DropCampaignDetails shared metadata hit for \(campaignId)" }
            return campaign
        }

        // A dashboard-confirmed link gives this account all of the account-specific context
        // needed to use scrubbed campaign metadata safely. Coalesce the remaining cold lookup
        // across miners: its initiator keeps the full response, while every waiter receives a
        // copy with progress, claims, and link state removed and supplies its own context here.
        if let basicCampaign, basicCampaign.isAccountConnected {
            let resolution = try await SharedTwitchLookupCache.shared.resolveCampaignMetadata(
                for: sharedKey,
                ttl: { [self] in sharedMetadataTTL(for: $0) }
            ) { [self] in
                let fetched = try await fetchCampaignDetailsFromNetwork(
                    campaignId: campaignId,
                    userLogin: userLogin
                )
                // The shared resolver writes the loader result to its six-hour cache before
                // returning it. Reconcile inside the loader so no degraded global metadata is
                // ever published for another account to consume.
                return await reconcilingCampaign(fetched, cacheKey: cacheKey)
            }
            var accountCampaign = resolution.loadedByCaller
                ? resolution.campaign
                : Self.campaign(
                    fromSharedMetadata: resolution.campaign,
                    accountContext: basicCampaign,
                    isAccountConnected: true
                )
            // A current dashboard confirmation is account-specific truth even if the details
            // response omitted its self field.
            if !accountCampaign.isAccountConnected {
                accountCampaign = accountCampaign.withAccountConnected(true)
            }
            let campaign = reconcilingCampaign(accountCampaign, cacheKey: cacheKey)
            cacheCampaignDetailsForAccount(campaign, cacheKey: cacheKey)
            await recordCampaignDetailsPath(resolution.loadedByCaller ? "network.sharedLoad" : "sharedInFlight")
            await traceGQLDebug {
                resolution.loadedByCaller
                    ? "[TwitchAPIClient] DropCampaignDetails populated shared metadata for \(campaignId)"
                    : "[TwitchAPIClient] DropCampaignDetails shared in-flight hit for \(campaignId)"
            }
            return campaign
        }

        // A dashboard that omits link state still requires this account's own response.
        // Concurrent callers on this client can share it without borrowing another viewer's
        // eligibility, progress, or claims. Install the task before the first actor hop.
        if let pending = campaignDetailsLookups[cacheKey] {
            await recordCampaignDetailsPath("accountInFlight")
            return try await pending.task.value
        }
        let lookupID = UUID()
        let task = Task { [self] in
            await recordCampaignDetailsPath(basicCampaign == nil ? "network.noDashboard" : "network.noLinkState")
            let fetched = try await fetchCampaignDetailsFromNetwork(
                campaignId: campaignId,
                userLogin: userLogin
            )
            let campaign = reconcilingCampaign(fetched, cacheKey: cacheKey)
            cacheCampaignDetailsForAccount(campaign, cacheKey: cacheKey)
            await SharedTwitchLookupCache.shared.storeCampaignMetadata(
                Self.sharedCampaignMetadata(from: campaign),
                key: sharedKey,
                ttl: sharedMetadataTTL(for: campaign)
            )
            return campaign
        }
        campaignDetailsLookups[cacheKey] = CampaignDetailsLookup(id: lookupID, task: task)
        defer {
            if campaignDetailsLookups[cacheKey]?.id == lookupID {
                campaignDetailsLookups[cacheKey] = nil
            }
        }
        return try await task.value
    }

    /// Whether a cached entry stored while its campaign was unlinked is about to be served as
    /// linked with an approved-channel list that was cached under the long, unlinked window.
    nonisolated static func isUnlinkedEraACLNowNeeded(cached: Campaign, served: Campaign) -> Bool {
        cached.hasChannelRestrictions && !cached.isAccountConnected && served.isAccountConnected
    }

    /// Counts which path answered a `DropCampaignDetails` lookup, so a diagnostic export can
    /// say *why* the operation's request count is what it is. `network.*` paths are the ones
    /// that reached Twitch; `miss.*` say why the per-account cache could not answer.
    private func recordCampaignDetailsPath(_ path: String) async {
        await PerformanceDiagnostics.shared.incrementCounter("DropCampaignDetails.\(path)")
    }

    /// The value sent as `DropCampaignDetails`'s `channelLogin`. Despite its name, the persisted
    /// document resolves it as the numeric user ID, and SwiftMiner's own document passes it
    /// to `user(id:)`. Twitch used to fall back to a login there; since 2026-10 it
    /// answers a login with `user: null` and no error, which took every account's campaign
    /// details offline and turned each refresh into a full uncached re-fetch (~545k requests
    /// in 21h on John's five accounts). The login is only a fallback for a client with no ID.
    nonisolated static func dropCampaignDetailsUserVariable(accountId: String?, userLogin: String) -> String {
        if let accountId, !accountId.isEmpty, accountId.allSatisfy(\.isNumber) {
            return accountId
        }
        return userLogin
    }

    private func fetchCampaignDetailsFromNetwork(
        campaignId: String,
        userLogin: String
    ) async throws -> Campaign {

        let request = graphQLRequest(
            for: .dropCampaignDetails,
            variables: [
                "dropID": campaignId,
                "channelLogin": Self.dropCampaignDetailsUserVariable(accountId: accountId, userLogin: userLogin)
            ]
        )

        let data = try await makeGraphQLRequest(request: request)

        await traceGQLResponse("DropCampaignDetails raw", data: data, maxCharacters: 3000)

        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]

        guard let jsonDict = json,
              let responseData = jsonDict["data"] as? [String: Any] else {
            throw TwitchMinerError.invalidResponse
        }
        // `user: null` with no error is how Twitch answers a `channelLogin` it cannot resolve.
        // Nothing is cached on that path, so every refresh repeats the whole fan-out; count it
        // where a diagnostic export can see it rather than only in `Logger.api`.
        guard let user = responseData["user"] as? [String: Any] else {
            await recordCampaignDetailsPath("invalid.noUser")
            throw TwitchMinerError.invalidResponse
        }
        guard let dropCampaign = user["dropCampaign"] as? [String: Any] else {
            await recordCampaignDetailsPath("invalid.noCampaign")
            throw TwitchMinerError.invalidResponse
        }

        return parseDetailedCampaign(from: dropCampaign)
    }

    private func cacheCampaignDetailsForAccount(_ campaign: Campaign, cacheKey: String) {
        Self.pruneCache(
            &campaignDetailsByKey,
            maxEntries: maxCampaignDetailsCacheEntries,
            expiresAt: { $0.expiresAt }
        )
        campaignDetailsByKey[cacheKey] = CampaignDetailsCacheEntry(
            campaign: campaign,
            expiresAt: Date().addingTimeInterval(detailsCacheTTL(for: campaign))
        )
        rememberLinkState(isAccountConnected: campaign.isAccountConnected, cacheKey: cacheKey)
    }

    /// Remembers what a fetch established about this account's link to a campaign, so later
    /// cycles can take the shared metadata path without losing that answer — and so a single
    /// contrary response cannot unlink a campaign outright. See `CampaignRefreshPolicy`.
    func rememberLinkState(isAccountConnected: Bool, cacheKey: String) {
        Self.pruneCache(
            &campaignLinkStateByKey,
            maxEntries: maxCampaignDetailsCacheEntries,
            expiresAt: { $0.expiresAt }
        )
        // An unchanged answer keeps the deadline it already had. `CampaignRefreshPolicy`
        // runs before this, so a reinstated `true` arrives here looking like a fresh one —
        // re-arming the window on it would let a campaign hold a link forever and break the
        // twenty-minute unlink contract `campaignLinkStateTTL` documents. The window
        // therefore runs from the last answer that actually changed.
        let now = Date()
        var expiresAt = now.addingTimeInterval(campaignLinkStateTTL)
        if let existing = campaignLinkStateByKey[cacheKey],
           existing.isAccountConnected == isAccountConnected,
           existing.expiresAt > now {
            expiresAt = existing.expiresAt
        }

        campaignLinkStateByKey[cacheKey] = CampaignLinkStateEntry(
            isAccountConnected: isAccountConnected,
            expiresAt: expiresAt
        )
        campaignCachesNeedPersisting = true
    }

    /// A shared reconstruction must never keep an account-specific answer alive beyond the
    /// authoritative link-state entry that made reconstruction safe. Dashboard-confirmed
    /// linkage is current account context and therefore uses the normal details lifetime.
    nonisolated static func sharedCampaignDetailsExpiration(
        now: Date,
        detailsTTL: TimeInterval,
        basicIsAccountConnected: Bool,
        knownLinkStateExpiresAt: Date?
    ) -> Date {
        let normalExpiration = now.addingTimeInterval(detailsTTL)
        guard !basicIsAccountConnected, let knownLinkStateExpiresAt else {
            return normalExpiration
        }
        return min(normalExpiration, knownLinkStateExpiresAt)
    }

    /// Global detail metadata is slow-moving; its embedded account linkage is not.
    ///
    /// A cached details entry may therefore be served past `campaignLinkStateTTL`, but never
    /// with the link answer it was stored with. This restates the entry's account-specific
    /// field from the only two sources entitled to answer for it: the dashboard, refetched
    /// every cycle, and a link observation still inside its own window. When neither confirms
    /// a link, the entry is served unlinked — which is what an expired observation means.
    nonisolated static func applyingCurrentLinkState(
        to campaign: Campaign,
        basicCampaign: Campaign?,
        knownLinkState: CampaignLinkStateEntry?
    ) -> Campaign {
        let linked = (basicCampaign?.isAccountConnected ?? false)
            || (knownLinkState?.isAccountConnected ?? false)
        return linked == campaign.isAccountConnected
            ? campaign
            : campaign.withAccountConnected(linked)
    }

    enum CampaignFactUpdate: Equatable {
        case all
        case tv(typedIDs: Set<String>)
        case none
    }

    /// Reconciles a freshly fetched campaign against everything this client already knows
    /// about it, then records the result as the new baseline.
    ///
    /// This is the only place that decides what happens when a refresh disagrees with what
    /// we had. The rules live in `CampaignMiningGate.refreshPolicy`; this function supplies
    /// the remembered facts and stores the good ones. Doing it in one place is the point:
    /// the same rule had previously been written out four separate times, once per outage,
    /// and the fields nobody had been burned by yet were left unprotected.
    ///
    /// Called on every campaign every refresh — cache hit or miss — and again before a
    /// network response is cached, so a degraded answer is repaired rather than pinned for
    /// the four-hour `campaignDetailsCacheTTL`.
    func reconcilingCampaign(
        _ campaign: Campaign, cacheKey: String? = nil, update: CampaignFactUpdate = .all
    ) -> Campaign {
        let linkStateKey = cacheKey ?? Self.cacheKey("campaign-details", userLogin, campaign.id)
        let rememberedLink = campaignLinkStateByKey[linkStateKey]
            .flatMap { $0.expiresAt > Date() ? $0.isAccountConnected : nil }

        // Older caches can contain untyped subscription tiers from TV discovery.
        // Never resurrect those when repairing incomplete watch definitions.
        let prior = lastKnownCampaignDrops[campaign.id]
        let known = prior.map { $0.drops + ($0.channelWatchDrops ?? []) }
        let result = CampaignRefreshPolicy.reconcile(
            fetched: campaign,
            remembered: RememberedCampaignFacts(
                drops: canReadDropsDashboard ? known : known?.filter { !$0.isSubscriptionRequired },
                channels: lastKnownApprovedChannels[campaign.id],
                isAccountConnected: rememberedLink,
                allowIsEnabled: lastKnownCampaignDrops[campaign.id]?.allowIsEnabled
            )
        )

        guard update != .none else { return result.campaign }
        if result.describesRepair {
            let gates = result.repaired.map(\.rawValue).joined(separator: ", ")
            Logger.api.info(
                "[CampaignDetails] \(campaign.name) came back missing \(gates) for \(userLogin); restored from the last good answer."
            )
            recordCampaignRepair(campaignId: campaign.id, gates: result.repaired)
        }

        remember(result.campaign, update: update)
        return result.campaign
    }

    /// Stores the parts of a campaign worth defending on a later refresh. Only better
    /// answers are recorded — an empty list never overwrites a list we already have, which
    /// is what makes the remembered copy a floor rather than a mirror of the last response.
    private func remember(_ campaign: Campaign, update: CampaignFactUpdate) {
        if !campaign.channels.isEmpty {
            // A list we did not have before is exactly what a future launch needs, so make
            // sure the cycle writes it out rather than relying on some other change to.
            if lastKnownApprovedChannels[campaign.id] != campaign.channels {
                campaignCachesNeedPersisting = true
            }
            lastKnownApprovedChannels[campaign.id] = campaign.channels
            lastKnownApprovedChannelExpiry[campaign.id] = campaign.endDate
        }

        if campaign.allowIsEnabled == false {
            let removedChannels = lastKnownApprovedChannels.removeValue(forKey: campaign.id) != nil
            let removedExpiry = lastKnownApprovedChannelExpiry.removeValue(forKey: campaign.id) != nil
            if removedChannels || removedExpiry {
                campaignCachesNeedPersisting = true
            }
        }

        let existing = lastKnownCampaignDrops[campaign.id]
        let definitions = campaign.drops.isEmpty ? existing?.drops ?? [] : campaign.drops
        let drops: [Drop]
        let channelOnly: [Drop]
        if case .tv(let typedIDs) = update {
            drops = definitions.filter { typedIDs.contains($0.id) }
            channelOnly = definitions.filter { !typedIDs.contains($0.id) && !$0.isSubscriptionRequired }
        } else {
            drops = definitions
            channelOnly = []
        }
        let allowIsEnabled = campaign.allowIsEnabled ?? existing?.allowIsEnabled
        guard !drops.isEmpty || !channelOnly.isEmpty || allowIsEnabled != nil else { return }

        let entry = RememberedCampaignEntry(
            drops: drops,
            allowIsEnabled: allowIsEnabled,
            expiresAt: campaign.endDate,
            channelWatchDrops: channelOnly.isEmpty ? nil : channelOnly
        )
        // Compare definitions, not whole values. `Drop: Equatable` is synthesised over
        // `progress` and `isClaimed`, which change every minute on the campaign being mined,
        // so comparing entries directly would mark the cache dirty on essentially every
        // refresh and rewrite a multi-megabyte file per account per cycle. Only a changed
        // definition is worth a write; progress is never read back from this store.
        if existing == nil
            || existing?.allowIsEnabled != entry.allowIsEnabled
            || existing?.expiresAt != entry.expiresAt
            || !Self.haveMatchingDefinitions(existing?.drops ?? [], entry.drops)
            || !Self.haveMatchingDefinitions(existing?.channelWatchDrops ?? [], channelOnly) {
            campaignCachesNeedPersisting = true
        }
        lastKnownCampaignDrops[campaign.id] = entry
    }

    /// Keeps the remembered-facts store inside its bound. Called once at the end of a refresh.
    func pruneRememberedCampaignFacts(now: Date = Date()) {
        Self.pruneCache(
            &lastKnownCampaignDrops,
            maxEntries: maxCampaignDetailsCacheEntries,
            expiresAt: { $0.expiresAt }
        )
        pruneRememberedApprovedChannels(now: now)
    }

    /// Approved-channel lists are kept per campaign for the life of the process, so without
    /// this every restricted campaign ever seen kept its full channel list in memory — on
    /// each account's client — long after it ended. The disk copy already drops ended
    /// campaigns; this applies the same bound in memory.
    ///
    /// A day of grace past the recorded end date, because a details response without an
    /// `endAt` is stamped with the time it was parsed. A live campaign is re-stamped on every
    /// refresh, so only lists for campaigns that have stopped appearing age out.
    private func pruneRememberedApprovedChannels(now: Date) {
        let cutoff = now.addingTimeInterval(-Self.approvedChannelsEndedGrace)
        var removed = false
        for (campaignId, expiry) in lastKnownApprovedChannelExpiry where expiry <= cutoff {
            lastKnownApprovedChannels.removeValue(forKey: campaignId)
            lastKnownApprovedChannelExpiry.removeValue(forKey: campaignId)
            removed = true
        }

        let overflow = lastKnownApprovedChannels.count - CampaignDetailsDiskCache.maxApprovedChannelEntries
        if overflow > 0 {
            let earliestEnding = lastKnownApprovedChannels.keys
                .sorted {
                    (lastKnownApprovedChannelExpiry[$0] ?? .distantPast)
                        < (lastKnownApprovedChannelExpiry[$1] ?? .distantPast)
                }
                .prefix(overflow)
            for campaignId in earliestEnding {
                lastKnownApprovedChannels.removeValue(forKey: campaignId)
                lastKnownApprovedChannelExpiry.removeValue(forKey: campaignId)
            }
            removed = true
        }

        if removed {
            campaignCachesNeedPersisting = true
        }
    }

    static let approvedChannelsEndedGrace: TimeInterval = 24 * 60 * 60

    /// Whether two drop lists describe the same rewards on the same terms. Deliberately blind
    /// to per-account progress and claim state, which are recomputed from inventory on every
    /// merge and have no business deciding whether a definition cache is stale.
    nonisolated static func haveMatchingDefinitions(_ lhs: [Drop], _ rhs: [Drop]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        return zip(lhs, rhs).allSatisfy { a, b in
            a.id == b.id
                && a.name == b.name
                && a.reward?.type == b.reward?.type
                && a.reward?.isExplicitlyInGame == b.reward?.isExplicitlyInGame
                && a.requiredMinutes == b.requiredMinutes
                && a.benefitIds == b.benefitIds
                && a.preconditionDrops == b.preconditionDrops
                && a.requiredSubs == b.requiredSubs
                && a.dropStartDate == b.dropStartDate
                && a.dropEndDate == b.dropEndDate
        }
    }

    /// Approved-channel lists worth writing out: the campaign's own end date bounds how
    /// long the list can matter, and one whose end date was never seen is kept for a week
    /// rather than discarded, since a list we cannot date is still better than none.
    private func approvedChannelsForPersistence() -> [String: CampaignDetailsDiskCache.ApprovedChannelsEntry] {
        let fallbackExpiry = Date().addingTimeInterval(7 * 24 * 60 * 60)
        return lastKnownApprovedChannels.reduce(into: [:]) { result, element in
            let (campaignId, channels) = element
            guard !channels.isEmpty else { return }
            result[campaignId] = CampaignDetailsDiskCache.ApprovedChannelsEntry(
                channels: channels,
                expiresAt: lastKnownApprovedChannelExpiry[campaignId] ?? fallbackExpiry
            )
        }
    }

    nonisolated static func mergeBasicCampaign(_ basic: Campaign, withDetails details: Campaign) -> Campaign {
        let detailedGame = details.game
        let basicGame = basic.game
        let mergedGame = Game(
            id: detailedGame.id.isEmpty ? basicGame.id : detailedGame.id,
            name: detailedGame.name.isEmpty ? basicGame.name : detailedGame.name,
            slug: detailedGame.slug ?? basicGame.slug,
            boxArtURL: detailedGame.boxArtURL ?? basicGame.boxArtURL
        )

        return Campaign(
            id: details.id.isEmpty ? basic.id : details.id,
            name: details.name.isEmpty ? basic.name : details.name,
            game: mergedGame,
            // ViewerDropsDashboard is fetched every refresh and is authoritative for the
            // campaign window. Cached details can be four hours old, so letting them win here
            // can hide an extension or status correction for the entire cache lifetime.
            status: basic.status,
            startDate: basic.startDate,
            endDate: basic.endDate,
            drops: details.drops.isEmpty ? basic.drops : details.drops,
            channels: details.channels,
            isAccountConnected: details.isAccountConnected || basic.isAccountConnected,
            allowIsEnabled: details.allowIsEnabled ?? basic.allowIsEnabled,
            isPrioritised: basic.isPrioritised,
            creator: details.creator ?? basic.creator
        )
    }

    /// Fetch inventory with drops
    public func fetchInventory() async throws -> (progress: [Progress], discoveredCampaigns: [Campaign]) {
        let request = graphQLRequest(
            for: .inventory,
            variables: ["fetchRewardCampaigns": false]
        )

        let data = try await makeGraphQLRequest(request: request)

        await traceGQLResponse("fetchInventory raw", data: data, maxCharacters: 2000)

        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]

        guard let responseData = json?["data"] as? [String: Any] else {
            if let failure = reportedServerFailure(.inventory, in: data) { throw failure }
            throw TwitchMinerError.twitchAPICompatibility(
                operation: "Inventory",
                reason: "Twitch returned no data object."
            )
        }

        guard let currentUser = responseData["currentUser"] as? [String: Any],
              let inventory = currentUser["inventory"] as? [String: Any] else {
            await traceGQLDebug { "[TwitchAPIClient] fetchInventory: missing currentUser/inventory" }
            if let failure = reportedServerFailure(.inventory, in: data) { throw failure }
            throw TwitchMinerError.twitchAPICompatibility(
                operation: "Inventory",
                reason: "The response no longer contains the account inventory."
            )
        }

        // Parse gameEventDrops — maps benefit ID → ClaimedBenefit.
        // Twitch omits `self.isClaimed` for fully-claimed drops in DropCampaignDetails,
        // so we use this dict as a fallback to detect claimed drops by ID or name.
        //
        // A discovered hash whose reply lacks this field never reaches here: the field is
        // `GQLQuery.inventory`'s response contract, checked before the hash is trusted.
        // Reaching here without it means the bundled document itself answered that way, so
        // leave the last known benefits alone — an account Twitch has never awarded
        // anything reads as the same shape, and believing it would mark every earned drop
        // unclaimed.
        if let gameEventDrops = inventory["gameEventDrops"] as? [[String: Any]] {
            var benefits: [String: ClaimedBenefit] = [:]
            for benefit in gameEventDrops {
                guard let benefitId = benefit["id"] as? String else { continue }
                let benefitName = benefit["name"] as? String ?? "Unknown"
                let date = (benefit["lastAwardedAt"] as? String).flatMap { parseDate($0) } ?? .distantPast
                benefits[benefitId] = ClaimedBenefit(id: benefitId, name: benefitName, lastAwardedAt: date)
            }
            lastKnownClaimedBenefits = benefits
            let benefitCount = benefits.count
            await traceGQLDebug { "[TwitchAPIClient] fetchInventory: \(benefitCount) claimed benefit IDs" }
        } else {
            await traceGQLDebug { "[TwitchAPIClient] fetchInventory: no gameEventDrops in response" }
        }

        // dropCampaignsInProgress is null when no campaigns are actively in-progress (all claimed or not started)
        guard let dropProgress = inventory["dropCampaignsInProgress"] as? [[String: Any]] else {
            await traceGQLDebug { "[TwitchAPIClient] fetchInventory: dropCampaignsInProgress is null (all drops claimed or not started)" }
            return ([], [])
        }

        let dropProgressCount = dropProgress.count
        await traceGQLDebug { "[TwitchAPIClient] fetchInventory: \(dropProgressCount) campaigns in progress" }

        // Cache campaign entities for injection — handles stale "EXPIRED" status in dashboard
        lastKnownInProgressCampaigns = dropProgress.compactMap { parseCampaignFromInProgressDict($0) }
        if !lastKnownInProgressCampaigns.isEmpty {
            let campaignNames = lastKnownInProgressCampaigns.map(\.name)
            await traceGQLDebug { "[TwitchAPIClient] fetchInventory: cached \(campaignNames.count) in-progress campaign(s): \(campaignNames)" }
        }

        let progress = parseDropProgress(from: dropProgress)
        let discovered = parseDiscoveredCampaigns(from: dropProgress)
        
        return (progress, discovered)
    }

    /// Parses full Campaign objects from the Inventory response.
    /// Uses parseCampaignFromInProgressDict which correctly handles the inventory channel
    /// format ("name" field) vs the dashboard format ("login"/"displayName").
    func parseDiscoveredCampaigns(from progressDicts: [[String: Any]]) -> [Campaign] {
        return progressDicts.compactMap { parseCampaignFromInProgressDict($0) }
    }

    /// Fetch current drop progress for the watched channel.
    /// Returns (dropId, currentMinutes) if a drop is being earned, nil otherwise.
    public func fetchCurrentDrop(channelId: String) async throws -> (dropId: String, currentMinutes: Int)? {
        let request = graphQLRequest(
            for: .dropCurrentSessionContext,
            variables: [
                "channelID": channelId,
                "channelLogin": ""
            ]
        )

        let data = try await makeGraphQLRequest(request: request)
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]

        guard let responseData = json?["data"] as? [String: Any],
              let currentUser = responseData["currentUser"] as? [String: Any],
              let session = currentUser["dropCurrentSession"] as? [String: Any] else {
            return nil
        }

        let rawDropId = session["dropID"]
        let rawCurrentMinutes = session["currentMinutesWatched"]
        guard let dropId = rawDropId as? String,
              let currentMinutes = rawCurrentMinutes as? Int else {
            traceGQL(
                "DropCurrentSessionContext parse-failed drop=\(String(describing: rawDropId)) " +
                "rawCurrent=\(String(describing: rawCurrentMinutes))"
            )
            return nil
        }

        traceGQL(
            "DropCurrentSessionContext parsed drop=\(dropId) rawCurrent=\(String(describing: rawCurrentMinutes)) " +
            "parsedCurrent=\(currentMinutes)"
        )

        return (dropId: dropId, currentMinutes: currentMinutes)
    }

    /// Fetch drops available for a specific channel.
    /// Returns a list of campaign IDs that this channel can progress.
    public func fetchAvailableDrops(channelId: String) async throws -> [String] {
        let cacheKey = Self.normalizedLookupKey(channelId)
        let now = Date()
        if let cached = availableDropsByChannel[cacheKey], cached.expiresAt > now {
            await traceGQLDebug { "[TwitchAPIClient] AvailableDrops cache hit for channel \(channelId)" }
            return cached.campaignIds
        }
        let request = graphQLRequest(
            for: .dropsHighlightServiceAvailableDrops,
            variables: ["channelID": channelId]
        )

        let data = try await makeGraphQLRequest(request: request)
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]

        guard let responseData = json?["data"] as? [String: Any],
              let channel = responseData["channel"] as? [String: Any],
              let campaigns = channel["viewerDropCampaigns"] as? [[String: Any]] else {
            return []
        }

        let campaignIds = campaigns.compactMap { $0["id"] as? String }
        Self.pruneCache(
            &availableDropsByChannel,
            maxEntries: maxAvailableDropsCacheEntries,
            expiresAt: { $0.expiresAt }
        )
        availableDropsByChannel[cacheKey] = AvailableDropsCacheEntry(
            campaignIds: campaignIds,
            expiresAt: Date().addingTimeInterval(availableDropsCacheTTL)
        )
        return campaignIds
    }

    // MARK: - Live-channel campaign discovery

    /// Prioritised games are searched directly, several channels deep, because a prioritised
    /// campaign restricted to a few channels must not be missed. Every other game with live
    /// drops-enabled streams is checked on one channel, which is enough for game-wide campaigns.
    static let maxPrioritisedDiscoveryGames = 10
    static let maxDiscoveryChannelsPerPrioritisedGame = 3
    static let maxBrowsedDiscoveryGames = 120
    static let discoveryConcurrency = 10
    static let discoveredCampaignsTTL: TimeInterval = 10 * 60
    /// How long the prioritised pass answers for while the all-games pass is still running.
    static let provisionalDiscoveryTTL: TimeInterval = 3 * 60

    /// Games whose live channels are searched first when this account's token cannot read
    /// the drops dashboard. Set from the miner's prioritised games.
    public func setCampaignDiscoveryGames(_ games: [String]) {
        var seen = Set<String>()
        let normalized = games
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
        guard normalized != campaignDiscoveryGames else { return }
        campaignDiscoveryGames = normalized
        campaignDiscoveryGeneration &+= 1
        discoveredCampaigns = nil
        provisionalDiscoveredCampaigns = nil
        fullDiscoveryTask?.cancel()
        fullDiscoveryTask = nil
    }

    /// Campaigns found on live channels whose account-link state Twitch has not reported yet.
    ///
    /// A TV-issued token cannot ask whether a campaign's game account is linked; Twitch only
    /// says so in inventory, once the campaign has progress. Until then the campaign is
    /// unknown rather than unlinked, and selection may try it — the first credited minute puts
    /// it in inventory with its real link state. Empty for accounts that read the dashboard.
    public func campaignIDsAwaitingLinkState() -> Set<String> {
        guard !canReadDropsDashboard else { return [] }
        let reported = Set(lastKnownInProgressCampaigns.map(\.id))
        return discoveredCampaignIDs.subtracting(reported)
    }

    /// Campaigns for an account whose token cannot read the drops dashboard.
    ///
    /// Twitch returns a silent `null` for `ViewerDropsDashboard` and `DropCampaignDetails` to
    /// TV-issued tokens — with or without an integrity token — but still answers the directory
    /// and `DropsHighlightService_AvailableDrops`. So campaigns are found the way a viewer finds
    /// them: live drops-enabled channels, and the campaigns each of those channels is running.
    /// Inventory then adds the campaigns already under way, with their allow-lists and
    /// account-link state.
    ///
    /// A full pass over every game costs around 190 requests, and the request coordinator allows
    /// five a second per account, so it cannot finish in under ~40 seconds. Prioritised games are
    /// the ones a TV account mines without a confirmed link, so they are searched first and
    /// returned at once; the all-games pass runs in the background and is picked up by the next
    /// refresh. Until it lands, the last full result is kept rather than letting the list shrink.
    func discoverCampaignsFromLiveChannels() async throws -> [Campaign] {
        if let cached = discoveredCampaigns, cached.expiresAt > Date() {
            return cached.campaigns
        }
        // While the all-games pass runs, every other caller (the miner and the Drops views both
        // ask at launch) is answered from the prioritised pass. Repeating that pass would queue
        // it behind the background search's requests and take the better part of a minute.
        if let provisional = provisionalDiscoveredCampaigns, provisional.expiresAt > Date() {
            return provisional.campaigns
        }

        let prioritised: (campaigns: [Campaign], channelCount: Int, failedRequestCount: Int)
        do {
            prioritised = try await discoverCampaigns(includingAllGames: false)
        } catch {
            // A stale campaign list is safer than translating a transient Twitch failure into
            // "this account has no campaigns". It remains expired, so the next caller retries.
            if let stale = discoveredCampaigns?.campaigns, !stale.isEmpty {
                Logger.campaigns.warning("Prioritised campaign discovery failed; keeping \(stale.count) last-known campaign(s): \(error.localizedDescription)")
                return stale
            }
            throw error
        }
        let lastKnown = (discoveredCampaigns?.campaigns ?? [])
            + (provisionalDiscoveredCampaigns?.campaigns ?? [])
        var byID = Dictionary(lastKnown.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for campaign in prioritised.campaigns { byID[campaign.id] = campaign }
        let campaigns = byID.values.sorted { $0.endDate < $1.endDate }
        discoveredCampaignIDs.formUnion(campaigns.map(\.id))
        provisionalDiscoveredCampaigns = DiscoveredCampaignsCacheEntry(
            campaigns: campaigns,
            expiresAt: Date().addingTimeInterval(Self.provisionalDiscoveryTTL)
        )
        Logger.campaigns.info("Found \(prioritised.campaigns.count) campaign(s) for prioritised games; searching every game in the background")

        startFullCampaignDiscoveryIfNeeded()
        return campaigns
    }

    private func startFullCampaignDiscoveryIfNeeded() {
        guard fullDiscoveryTask == nil else { return }
        let generation = campaignDiscoveryGeneration
        fullDiscoveryTask = Task { [weak self] in
            guard let self else { return }
            await self.runFullCampaignDiscovery(generation: generation)
        }
    }

    private func runFullCampaignDiscovery(generation: UInt64) async {
        defer {
            if generation == campaignDiscoveryGeneration {
                fullDiscoveryTask = nil
            }
        }
        let result: (campaigns: [Campaign], channelCount: Int, failedRequestCount: Int)
        do {
            result = try await discoverCampaigns(includingAllGames: true)
        } catch is CancellationError {
            return
        } catch {
            Logger.campaigns.warning("Full live-channel campaign discovery failed; keeping the last-known result: \(error.localizedDescription)")
            return
        }
        guard !Task.isCancelled, generation == campaignDiscoveryGeneration else { return }

        // A partial pass must not erase campaigns that happened to sit behind failed channel
        // requests. Merge it into the last-known result and retry sooner than a complete pass.
        let lastKnown = (discoveredCampaigns?.campaigns ?? [])
            + (provisionalDiscoveredCampaigns?.campaigns ?? [])
        var byID = Dictionary(lastKnown.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for campaign in result.campaigns { byID[campaign.id] = campaign }
        let campaigns = result.failedRequestCount == 0
            ? result.campaigns
            : byID.values.sorted { $0.endDate < $1.endDate }
        if result.failedRequestCount == 0 {
            provisionalDiscoveredCampaigns = nil
        }
        discoveredCampaignIDs.formUnion(campaigns.map(\.id))
        discoveredCampaigns = DiscoveredCampaignsCacheEntry(
            campaigns: campaigns,
            expiresAt: Date().addingTimeInterval(
                result.failedRequestCount == 0 ? Self.discoveredCampaignsTTL : Self.provisionalDiscoveryTTL
            )
        )
        if result.failedRequestCount > 0 {
            Logger.campaigns.warning("Campaign discovery was partial: \(result.failedRequestCount) discovery request(s) failed while checking \(result.channelCount) live channel(s); keeping \(campaigns.count) current or last-known campaign(s)")
        } else {
            Logger.campaigns.info("Found \(campaigns.count) campaign(s) on \(result.channelCount) live drops channel(s)")
        }
    }

    /// One discovery pass: prioritised games several channels deep, and optionally one channel
    /// for every other game with live drops-enabled streams.
    private func discoverCampaigns(
        includingAllGames: Bool
    ) async throws -> (campaigns: [Campaign], channelCount: Int, failedRequestCount: Int) {
        var channelIds: [String] = []
        var unresolvedChannelLogins: [String: String] = [:]
        var broadcasters: [String: DropCreator] = [:]
        var seenChannels = Set<String>()
        var coveredGames = Set<String>()
        var answeredRequests = 0
        var failedRequestCount = 0
        var lastError: Error?

        // The all-games browse is the slow part; start it while prioritised games are looked up.
        let browseTask: Task<[SharedDropsDirectory.Entry], Error>? = includingAllGames
            ? Task { [self] in
                try await SharedDropsDirectory.shared.channelsByGame { [self] in
                    try await fetchDropsEnabledChannelsByGame()
                }
            }
            : nil

        // Each game is a slug lookup then a directory read. Run them side by side — one after
        // another they spent most of the prioritised pass waiting on round trips — and put the
        // answers back in priority order.
        let games = Array(campaignDiscoveryGames.prefix(Self.maxPrioritisedDiscoveryGames))
        let lookups: [(index: Int, game: String, result: Result<[Channel], Error>)] = await withTaskGroup(
            of: (Int, String, Result<[Channel], Error>).self
        ) { group in
            for (index, game) in games.enumerated() {
                group.addTask {
                    do {
                        let slug = try await self.getGameSlug(name: game)
                        return (index, game, .success(try await self.getLiveChannels(gameSlug: slug, limit: 30)))
                    } catch {
                        return (index, game, .failure(error))
                    }
                }
            }
            var collected: [(index: Int, game: String, result: Result<[Channel], Error>)] = []
            for await lookup in group { collected.append(lookup) }
            return collected.sorted { $0.index < $1.index }
        }

        for lookup in lookups {
            switch lookup.result {
            case .success(let channels):
                answeredRequests += 1
                coveredGames.insert(Self.normalizedLookupKey(lookup.game))
                for channel in channels.prefix(Self.maxDiscoveryChannelsPerPrioritisedGame)
                    where seenChannels.insert(channel.id).inserted {
                    channelIds.append(channel.id)
                    broadcasters[channel.id] = DropCreator(
                        id: channel.id, login: channel.login, displayName: channel.displayName, avatarURL: channel.profileImageUrl
                    )
                    if channel.id == channel.login {
                        unresolvedChannelLogins[channel.id] = channel.login
                    }
                }
            case .failure(let error):
                failedRequestCount += 1
                lastError = error
            }
        }

        if let browseTask {
            do {
                let browsed = try await browseTask.value
                answeredRequests += 1
                for entry in browsed.prefix(Self.maxBrowsedDiscoveryGames)
                    where !coveredGames.contains(Self.normalizedLookupKey(entry.gameName))
                        && seenChannels.insert(entry.channelId).inserted {
                    channelIds.append(entry.channelId)
                    broadcasters[entry.channelId] = entry.broadcaster
                }
            } catch {
                failedRequestCount += 1
                lastError = error
            }
        }

        let channelResult = try await fetchCampaignsForDiscovery(
            channelIds: channelIds,
            unresolvedChannelLogins: unresolvedChannelLogins,
            broadcasters: broadcasters
        )

        // Nothing answered at all: surface the failure so the caller retries rather than
        // concluding that no campaigns exist.
        if answeredRequests == 0, let lastError {
            throw lastError
        }
        return (
            channelResult.campaigns.sorted { $0.endDate < $1.endDate },
            channelIds.count,
            failedRequestCount + channelResult.failedChannelCount
        )
    }

    /// Fetch campaign definitions for a bounded set of live channels.
    ///
    /// A directory response only proves that channels exist; it does not answer which campaigns
    /// they carry. If every detail request fails, propagate that failure instead of caching an
    /// empty campaign list as a successful discovery result.
    func fetchCampaignsForDiscovery(
        channelIds: [String],
        unresolvedChannelLogins: [String: String] = [:],
        broadcasters: [String: DropCreator] = [:]
    ) async throws -> (campaigns: [Campaign], failedChannelCount: Int) {
        let queue = channelIds
        let results: [Result<[Campaign], Error>] = await withTaskGroup(
            of: Result<[Campaign], Error>.self
        ) { group in
            var next = 0
            var collected: [Result<[Campaign], Error>] = []
            func enqueue(_ channelID: String) {
                group.addTask {
                    do {
                        var broadcaster = broadcasters[channelID]
                        if let login = unresolvedChannelLogins[channelID] {
                            let channel = try await self.getChannel(login: login)
                            broadcaster = DropCreator(
                                id: channel.id, login: channel.login, displayName: channel.displayName,
                                avatarURL: channel.profileImageUrl ?? broadcaster?.avatarURL
                            )
                        }
                        return .success(try await self.fetchAvailableDropCampaigns(
                            channelId: broadcaster?.id ?? channelID, broadcaster: broadcaster
                        ))
                    } catch {
                        return .failure(error)
                    }
                }
            }
            while next < min(Self.discoveryConcurrency, queue.count) {
                enqueue(queue[next])
                next += 1
            }
            while let result = await group.next() {
                collected.append(result)
                if next < queue.count {
                    enqueue(queue[next])
                    next += 1
                }
            }
            return collected
        }

        var found: [String: Campaign] = [:]
        var successfulChannelCount = 0
        var failedChannelCount = 0
        var lastError: Error?
        for result in results {
            switch result {
            case .success(let campaigns):
                successfulChannelCount += 1
                for campaign in campaigns where found[campaign.id] == nil {
                    found[campaign.id] = campaign
                }
            case .failure(let error):
                failedChannelCount += 1
                lastError = error
            }
        }

        if !channelIds.isEmpty, successfulChannelCount == 0 {
            throw lastError ?? TwitchMinerError.networkError(
                "Every live-channel campaign request failed"
            )
        }
        return (Array(found.values), failedChannelCount)
    }

    /// One live drops-enabled channel per game, most-watched first, across all of Twitch.
    ///
    /// Browse → Live Channels accepts the `DROPS_ENABLED` filter for every game at once, but
    /// ends after roughly 1,600 streams. Reading it in several orders at once — including
    /// fewest viewers first — reaches small games the top of the list never gets to.
    func fetchDropsEnabledChannelsByGame() async throws -> [SharedDropsDirectory.Entry] {
        // The list ends after roughly 1,600 streams and pages are sequential, so several short
        // reads in different orders reach further, sooner, than one long one.
        async let mostWatched = dropsEnabledChannels(sort: "VIEWER_COUNT", maxPages: 15)
        async let leastWatched = dropsEnabledChannels(sort: "VIEWER_COUNT_ASC", maxPages: 15)
        async let newest = dropsEnabledChannels(sort: "RECENT", maxPages: 10)
        async let relevant = dropsEnabledChannels(sort: "RELEVANCE", maxPages: 10)
        let pages = await [mostWatched, leastWatched, newest, relevant]

        guard pages.contains(where: { $0.answered }) else {
            throw pages.compactMap(\.error).first ?? TwitchMinerError.networkError("Live channel browse failed")
        }
        var entries: [SharedDropsDirectory.Entry] = []
        var seenGames = Set<String>()
        for entry in pages.flatMap(\.entries) where seenGames.insert(Self.normalizedLookupKey(entry.gameName)).inserted {
            entries.append(entry)
        }
        return entries
    }

    /// One direction of Browse → Live Channels, filtered to drops, as game/channel pairs.
    private func dropsEnabledChannels(
        sort: String,
        maxPages: Int
    ) async -> (entries: [SharedDropsDirectory.Entry], answered: Bool, error: Error?) {
        var entries: [SharedDropsDirectory.Entry] = []
        var seenGames = Set<String>()
        var answered = false
        var cursor: String?
        for _ in 0..<maxPages {
            var variables: [String: Any] = [
                "imageWidth": 50,
                "limit": 30,
                "platformType": "all",
                "options": [
                    "includeRestricted": ["SUB_ONLY_LIVE"],
                    "sort": sort,
                    "freeformTags": NSNull(),
                    "tags": [],
                    "recommendationsContext": ["platform": "web"],
                    "requestID": "JIRA-VXP-2397",
                    "broadcasterLanguages": [],
                    "systemFilters": ["DROPS_ENABLED"]
                ],
                "sortTypeIsRecency": sort == "RECENT",
                "includeCostreaming": false
            ]
            if let cursor { variables["cursor"] = cursor }

            let data: Data
            do {
                data = try await makeGraphQLRequest(request: graphQLRequest(for: .browsePagePopular, variables: variables))
            } catch {
                return (entries, answered, error)
            }
            answered = true
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            guard let streams = (json?["data"] as? [String: Any])?["streams"] as? [String: Any],
                  let edges = streams["edges"] as? [[String: Any]], !edges.isEmpty else { break }

            for edge in edges {
                if let next = edge["cursor"] as? String, !next.isEmpty { cursor = next }
                guard let node = edge["node"] as? [String: Any],
                      let broadcaster = node["broadcaster"] as? [String: Any],
                      let channelId = broadcaster["id"] as? String,
                      let game = node["game"] as? [String: Any],
                      let gameName = (game["displayName"] as? String) ?? (game["name"] as? String),
                      seenGames.insert(Self.normalizedLookupKey(gameName)).inserted else { continue }
                let creator = DropCreator(
                    id: channelId, login: broadcaster["login"] as? String ?? "",
                    displayName: broadcaster["displayName"] as? String ?? "",
                    avatarURL: (broadcaster["profileImageURL"] as? String).flatMap(URL.init(string:))
                )
                entries.append(SharedDropsDirectory.Entry(gameName: gameName, channelId: channelId, broadcaster: creator))
            }

            let hasNextPage = ((streams["pageInfo"] as? [String: Any])?["hasNextPage"] as? Bool) ?? false
            guard hasNextPage else { break }
        }
        return (entries, answered, nil)
    }

    /// The full campaigns a live channel is running, from `DropsHighlightService_AvailableDrops`.
    ///
    /// The response carries each campaign's game, window and timed drops with their rewards,
    /// but no campaign start date, allow-list or account-link state. The start is taken from
    /// the earliest drop; the allow-list stays empty because channel selection verifies every
    /// channel against this same query before watching it.
    func fetchAvailableDropCampaigns(channelId: String, broadcaster: DropCreator? = nil) async throws -> [Campaign] {
        let request = graphQLRequest(
            for: .dropsHighlightServiceAvailableDrops,
            variables: ["channelID": channelId]
        )
        let data = try await makeGraphQLRequest(request: request)
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard let channel = (json?["data"] as? [String: Any])?["channel"] as? [String: Any],
              let campaignDicts = channel["viewerDropCampaigns"] as? [[String: Any]] else {
            return []
        }

        // The IDs are what channel verification caches; keep it warm while we have them.
        let cacheKey = Self.normalizedLookupKey(channelId)
        let campaignIds = campaignDicts.compactMap { $0["id"] as? String }
        availableDropsByChannel[cacheKey] = AvailableDropsCacheEntry(
            campaignIds: campaignIds,
            expiresAt: Date().addingTimeInterval(availableDropsCacheTTL)
        )

        return campaignDicts.compactMap { dict -> Campaign? in
            guard let id = dict["id"] as? String, !id.isEmpty else { return nil }
            let parsed = parseDetailedCampaign(from: dict)
            guard parsed.endDate > Date(), !parsed.drops.isEmpty else { return nil }
            let earliestDropStart = parsed.drops.compactMap(\.dropStartDate).min()
            return Campaign(
                id: parsed.id,
                name: parsed.name,
                game: parsed.game,
                status: parsed.status,
                startDate: earliestDropStart ?? parsed.startDate,
                endDate: parsed.endDate,
                drops: parsed.drops,
                channels: [],
                isAccountConnected: false,
                allowIsEnabled: nil,
                creator: parsed.game.id.isEmpty && parsed.game.name.isEmpty
                    ? broadcaster ?? DropCreator(id: channelId, login: "", displayName: "")
                    : nil
            )
        }
    }

    /// Response field for the `DropsPage_ClaimDropRewards` mutation.
    static let claimRewardsKey = "claimDropRewards"
    /// Older field name, still accepted so a mixed rollout can't break claims.
    static let legacyClaimBenefitKey = "claimDropBenefit"

    /// Claim a drop
    /// `campaignId` and `dropId` identify the claimed drop's campaign so only its cached
    /// details are invalidated; pass whichever the caller knows.
    public func claimDrop(
        dropInstanceId: String,
        campaignId: String? = nil,
        dropId: String? = nil
    ) async throws -> ClaimDropResponse {
        let request = graphQLRequest(
            for: .dropsPageClaimDropRewards,
            variables: [
                "input": [
                    "dropInstanceID": dropInstanceId
                ]
            ]
        )

        let data = try await makeGraphQLRequest(request: request)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]

        // Twitch returns GraphQL-level failures as HTTP 200 with an `errors`
        // array and no usable `data`, so they have to be read here or the
        // reason is lost. A retired persisted-query hash
        // ("PersistedQueryNotFound"), a renamed field, and a genuinely
        // unclaimable instance are otherwise indistinguishable — they all used
        // to collapse into a bare "Invalid response".
        if let errors = json?["errors"] as? [[String: Any]], !errors.isEmpty {
            let messages = errors.compactMap { $0["message"] as? String }.filter { !$0.isEmpty }
            let detail = messages.isEmpty
                ? "\(errors.count) unnamed GraphQL error(s)"
                : messages.joined(separator: "; ")
            traceClaim("claim mutation GraphQL error: \(detail)")
            throw TwitchMinerError.claimFailed("Twitch GraphQL error: \(detail)")
        }

        guard let responseData = json?["data"] as? [String: Any] else {
            traceClaim("claim mutation response had no data object")
            throw TwitchMinerError.claimFailed("Response contained no data object")
        }

        // The `DropsPage_ClaimDropRewards` mutation answers with
        // `claimDropRewards`. This previously read `claimDropBenefit` — a
        // different, older mutation field that is never present in this
        // response — so every claim threw, even though Twitch had recorded it.
        // `claimDropBenefit` is still accepted in case Twitch serves the older
        // shape to some clients.
        let claimPayload = responseData[Self.claimRewardsKey] as? [String: Any]
            ?? responseData[Self.legacyClaimBenefitKey] as? [String: Any]

        guard let claim = claimPayload else {
            // An explicit null is Twitch saying this instance isn't claimable —
            // already claimed, expired, or not owned by this account.
            let isExplicitNull = responseData[Self.claimRewardsKey] is NSNull
                || responseData[Self.legacyClaimBenefitKey] is NSNull
            if isExplicitNull {
                traceClaim("claim mutation returned null for \(dropInstanceId)")
                throw TwitchMinerError.claimFailed("Claim payload was null — drop instance not claimable")
            }
            // Data came back without either known field, which points at another
            // response-shape change. Name the keys so the new shape is
            // identifiable straight from the log.
            let keys = responseData.keys.sorted().joined(separator: ", ")
            traceClaim("claim payload key absent; data keys: [\(keys)]")
            throw TwitchMinerError.claimFailed(
                "Response missing \(Self.claimRewardsKey) (data keys: [\(keys)])"
            )
        }

        await invalidateCampaignDetailsAfterClaim(campaignId: campaignId, dropId: dropId)

        return ClaimDropResponse(
            id: claim["id"] as? String ?? "",
            status: claim["status"] as? String ?? "unknown"
        )
    }

    /// Fetches a playback access token for a channel.
    /// This is used to verify that the session is valid and the user can earn drops.
    public func fetchPlaybackAccessToken(channelLogin: String) async throws -> (value: String, signature: String) {
        let request = graphQLRequest(
            for: .playbackAccessToken,
            variables: [
                "isLive": true,
                "isVod": false,
                "login": channelLogin,
                "platform": "web",
                "playerType": "site",
                "vodID": ""
            ]
        )

        let data = try await makeGraphQLRequest(request: request)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]

        guard let responseData = json?["data"] as? [String: Any],
              let tokenData = responseData["streamPlaybackAccessToken"] as? [String: Any],
              let value = tokenData["value"] as? String,
              let signature = tokenData["signature"] as? String else {
            throw TwitchMinerError.networkError("Failed to fetch playback access token")
        }

        return (value: value, signature: signature)
    }

    /// Watch stream heartbeat (maintains watch session)
    public func sendWatchHeartbeat(channelId: String, channelLogin: String) async throws {
        let request = graphQLRequest(
            for: .playbackAccessToken,
            variables: [
                "isLive": true,
                "isVod": false,
                "login": channelLogin,
                "platform": "web",
                "playerType": "site",
                "vodID": ""
            ]
        )

        _ = try await makeGraphQLRequest(request: request)
    }

    /// Send Twitch's GQL watch event payload used to advance active drop sessions.
    ///
    /// This is retained as a fallback when posting directly to Spade fails. The payload
    /// is gzip-compressed JSON, then base64 encoded inside the GraphQL input.
    public func sendSpadeEvents(
        channelLogin: String,
        channelId: String,
        broadcastId: String,
        userId: String,
        gameName: String,
        gameId: String
    ) async throws {
        let event: [String: Any] = [
            "event": "minute-watched",
            "properties": [
                "broadcast_id": broadcastId,
                "channel_id": channelId,
                "channel": channelLogin,
                "client_time": iso8601Internet.string(from: Date()),
                "game": gameName,
                "game_id": gameId,
                "hidden": false,
                "is_live": true,
                "live": true,
                "logged_in": true,
                "minutes_logged": 1,
                "muted": false,
                "user_id": userId
            ]
        ]

        let jsonData = try JSONSerialization.data(withJSONObject: [event], options: [])
        let gzipped = try gzipCompress(jsonData)
        let encoded = gzipped.base64EncodedString()
        let body: [String: Any] = [
            "query": """
             mutation SendEvents($input: SendSpadeEventsInput!) {
              sendSpadeEvents(input: $input) {
               statusCode
              }
             }
            """,
            "variables": [
                "input": [
                    "data": encoded,
                    "repository": "twilight",
                    "encoding": "GZIP_B64"
                ]
            ]
        ]

        let data = try await makeRawGraphQLRequest(body: body, operationName: "SendSpadeEvents")
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        let statusCode = (((json?["data"] as? [String: Any])?["sendSpadeEvents"] as? [String: Any])?["statusCode"] as? Int)
        guard statusCode == 204 || statusCode == 200 else {
            let raw = String(data: data, encoding: .utf8) ?? "unknown response"
            throw TwitchMinerError.apiError(statusCode: statusCode ?? -1, message: "SendSpadeEvents failed: \(raw)")
        }
    }
    
    /// Get live channels for a specific game
    public func getLiveChannels(
        gameSlug: String,
        limit: Int = 100,
        expectedGameId: String? = nil
    ) async throws -> [Channel] {
        let lookupKey = Self.cacheKey("live-channels", gameSlug, "\(limit)", expectedGameId ?? "")
        let now = Date()
        if let cached = liveChannelsByLookup[lookupKey], cached.expiresAt > now {
            await traceGQLDebug { "[TwitchAPIClient] getLiveChannels cache hit for slug '\(gameSlug)'" }
            return cached.channels
        }
        if let shared = await SharedTwitchLookupCache.shared.liveChannels(for: lookupKey, now: now) {
            liveChannelsByLookup[lookupKey] = LiveChannelsCacheEntry(
                channels: shared,
                expiresAt: now.addingTimeInterval(liveChannelsCacheTTL)
            )
            await traceGQLDebug { "[TwitchAPIClient] getLiveChannels shared cache hit for slug '\(gameSlug)'" }
            return shared
        }

        let request = graphQLRequest(
            for: .directoryPageGame,
            variables: [
                "limit": limit,
                "slug": gameSlug,
                "imageWidth": 50,
                "includeCostreaming": false,
                "options": [
                    "broadcasterLanguages": [],
                    "freeformTags": nil,
                    "includeRestricted": ["SUB_ONLY_LIVE"],
                    "recommendationsContext": ["platform": "web"],
                    "sort": "RELEVANCE",
                    "systemFilters": ["DROPS_ENABLED"],
                    "tags": [],
                    "requestID": "JIRA-VXP-2397"
                ],
                "sortTypeIsRecency": false
            ]
        )
        
        let data = try await makeGraphQLRequest(request: request)

        await traceGQLResponse("getLiveChannels raw", data: data, maxCharacters: 1000)

        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard let responseData = json?["data"] as? [String: Any] else { return [] }

        // Response key is "game" (not "directoryPageGame") — confirmed from live response
        let directory = (responseData["game"] as? [String: Any])
            ?? (responseData["directoryPageGame"] as? [String: Any])
            ?? [:]

        let expectedId = expectedGameId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !expectedId.isEmpty,
           let directoryGameId = directory["id"] as? String,
           !directoryGameId.isEmpty,
           directoryGameId != expectedId {
            let directoryName = (directory["displayName"] as? String) ?? (directory["name"] as? String) ?? gameSlug
            await traceGQLDebug { "[TwitchAPIClient] getLiveChannels: slug '\(gameSlug)' resolved to \(directoryName) (\(directoryGameId)), expected game id \(expectedId); skipping" }
            return await storeLiveChannels([], lookupKey: lookupKey)
        }

        // Parse streams.edges[].node.broadcaster
        // broadcaster may only have "login" (no "id"/"displayName") — use login as fallback for both
        if let streams = directory["streams"] as? [String: Any],
           let edges = streams["edges"] as? [[String: Any]], !edges.isEmpty {
            let edgeCount = edges.count
            await traceGQLDebug { "[TwitchAPIClient] getLiveChannels: found \(edgeCount) edges" }
            if let firstNode = (edges.first?["node"] as? [String: Any]) {
                let firstNodeKeys = firstNode.keys.sorted()
                await traceGQLDebug { "[TwitchAPIClient] getLiveChannels: first node keys = \(firstNodeKeys)" }
            }
            let channels = edges.compactMap { edge -> Channel? in
                guard let node = edge["node"] as? [String: Any] else { return nil }
                let person = (node["broadcaster"] as? [String: Any])
                    ?? (node["user"] as? [String: Any])
                    ?? (node["channel"] as? [String: Any])
                guard let person = person,
                      let login = person["login"] as? String else { return nil }
                // "id" and "displayName" may be absent — fall back to login
                let id = (person["id"] as? String) ?? login
                let displayName = (person["displayName"] as? String) ?? login
                // Parse viewer count for channel quality sorting
                let viewerCount = node["viewersCount"] as? Int
                let gameDict = node["game"] as? [String: Any]
                let streamGameId = (gameDict?["id"] as? String) ?? (directory["id"] as? String)
                if !expectedId.isEmpty,
                   let streamGameId,
                   !streamGameId.isEmpty,
                   streamGameId != expectedId {
                    return nil
                }
                let streamGameName = (gameDict?["displayName"] as? String)
                    ?? (gameDict?["name"] as? String)
                    ?? (directory["displayName"] as? String)
                    ?? (directory["name"] as? String)
                return Channel(
                    id: id, 
                    login: login, 
                    displayName: displayName,
                    profileImageUrl: (person["profileImageURL"] as? String).flatMap(URL.init(string:)),
                    isLive: true,
                    viewerCount: viewerCount,
                    gameId: streamGameId,
                    gameName: streamGameName,
                    hasDropsEnabled: true
                )
            }
            let channelCount = channels.count
            await traceGQLDebug { "[TwitchAPIClient] getLiveChannels: parsed \(channelCount) channels from \(edgeCount) edges" }
            return await storeLiveChannels(channels, lookupKey: lookupKey)
        }

        // Fallback: flat channelList shape
        guard let list = directory["channelList"] as? [[String: Any]] else {
            await traceGQLDebug { "[TwitchAPIClient] getLiveChannels: no streams/edges or channelList in response" }
            return await storeLiveChannels([], lookupKey: lookupKey)
        }

        let channels = list.compactMap { dict -> Channel? in
            guard let id = dict["id"] as? String,
                  let login = dict["login"] as? String,
                  let displayName = dict["displayName"] as? String else {
                return nil
            }
            return Channel(
                id: id,
                login: login,
                displayName: displayName,
                gameId: directory["id"] as? String,
                gameName: (directory["displayName"] as? String) ?? (directory["name"] as? String)
            )
        }
        return await storeLiveChannels(channels, lookupKey: lookupKey)
    }
    
    /// Fetch the live broadcast ID (stream ID) for a channel.
    /// Returns nil if the channel is offline or the query fails.
    /// Used to populate `WatchSession.broadcastId` for accurate Spade beacons.
    public func fetchBroadcastId(channelLogin: String) async throws -> String? {
        let request = graphQLRequest(
            for: .videoPlayerStreamInfoOverlayChannel,
            variables: [
                "channel": channelLogin,
                "platform": "web",
                "playerType": "site"
            ]
        )

        let data = try await makeGraphQLRequest(request: request)
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]

        guard
            let responseData = json?["data"] as? [String: Any],
            let user = responseData["user"] as? [String: Any],
            let streamValue = user["stream"],
            (json?["errors"] as? [Any] ?? []).isEmpty
        else { throw TwitchMinerError.invalidResponse }

        // Only an explicit null on a valid user proves the channel is offline.
        if streamValue is NSNull { return nil }
        guard let stream = streamValue as? [String: Any],
              let broadcastId = stream["id"] as? String, !broadcastId.isEmpty else {
            throw TwitchMinerError.invalidResponse
        }
        return broadcastId
    }


    /// Get channel points context for a channel.
    /// Returns the available claim ID if a bonus is ready, nil otherwise.
    public func getChannelPointsContext(channelLogin: String) async throws -> ChannelPointsContext? {
        let request = graphQLRequest(
            for: .channelPointsContext,
            variables: ["channelLogin": channelLogin]
        )

        let data = try await makeGraphQLRequest(request: request)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]

        guard
            let responseData = json?["data"] as? [String: Any],
            let community = responseData["community"] as? [String: Any],
            let channel = community["channel"] as? [String: Any],
            let points = channel["communityPoints"] as? [String: Any],
            let balance = points["balance"] as? Int
        else { return nil }

        let claimId: String?
        if let self_ = (points["user"] as? [String: Any])?["self"] as? [String: Any],
           let availableClaim = self_["communityPointsAvailableClaim"] as? [String: Any] {
            claimId = availableClaim["id"] as? String
        } else {
            claimId = nil
        }

        return ChannelPointsContext(balance: balance, availableClaimId: claimId)
    }
    
    /// Claim channel points bonus
    public func claimCommunityPoints(channelId: String, claimId: String) async throws {
        let request = graphQLRequest(
            for: .claimCommunityPoints,
            variables: [
                "input": [
                    "channelID": channelId,
                    "claimID": claimId
                ]
            ]
        )
        
        _ = try await makeGraphQLRequest(request: request)
    }
}

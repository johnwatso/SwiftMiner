import XCTest
@testable import SwiftMinerCore

/// Campaign details were cached only in actor memory, so every cold launch re-ran the
/// `DropCampaignDetails` fan-out — roughly one request per active campaign, per account,
/// through the process-wide 5-per-second gate. Persisting the cache removes that from a
/// relaunch, but only if the restored keys match what the client looks up and only if a
/// restart never extends an entry's lifetime.
final class CampaignDetailsPersistenceTests: XCTestCase {
    private let login = "swiftminerpersistencetest"
    private let otherLogin = "swiftminerotherpersistencetest"

    override func tearDown() {
        CampaignDetailsDiskCache.clear(userLogin: login)
        CampaignDetailsDiskCache.clear(userLogin: otherLogin)
        super.tearDown()
    }

    private func makeCampaign(id: String, connected: Bool) -> Campaign {
        Campaign(
            id: id,
            name: "Season 4 Launch",
            game: Game(id: "1", name: "Battlefield 6"),
            startDate: Date(timeIntervalSince1970: 1_700_000_000),
            endDate: Date(timeIntervalSince1970: 1_700_600_000),
            drops: [
                Drop(
                    id: "drop-a",
                    name: "Drop A",
                    requiredMinutes: 60,
                    benefitID: "benefit-a",
                    progress: nil,
                    isClaimed: false
                )
            ],
            channels: [Channel(id: "c1", login: "streamer", displayName: "Streamer")],
            isAccountConnected: connected,
            allowIsEnabled: true,
            isPrioritised: false
        )
    }

    private func detailsKey(_ campaignId: String) -> String {
        TwitchAPIClient.cacheKey("campaign-details", login, campaignId)
    }

    private func makeClient() -> TwitchAPIClient {
        TwitchAPIClient(
            authService: TwitchAuthService(clientId: "test", tokenStore: InMemoryTokenStore()),
            clientId: "test"
        )
    }

    func testLargeCacheCompressesAndRestoresAllCampaignsAndChannels() throws {
        let expiry = Date().addingTimeInterval(3600)
        let channels = (0..<50).map { Channel(id: "c-\($0)", login: "streamer\($0)", displayName: "Streamer \($0)") }
        var details: [String: CampaignDetailsDiskCache.DetailsEntry] = [:]
        for index in 0..<175 {
            let id = "campaign-\(index)"
            let campaign = Campaign(
                id: id, name: "Campaign \(index)", game: Game(id: "g", name: "Game"),
                startDate: Date(timeIntervalSince1970: 1_700_000_000), endDate: expiry,
                drops: [Drop(id: "drop-\(index)", name: "Reward", requiredMinutes: 60)],
                channels: channels
            )
            details[detailsKey(id)] = .init(campaign: campaign, expiresAt: expiry)
        }
        let plainBytes = try JSONEncoder().encode(details).count
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.swiftminer/campaign-details/\(login).json")
        CampaignDetailsDiskCache.save(details: details, linkStates: [:], userLogin: login)
        let bytes = try Data(contentsOf: url).count
        print("Campaign cache fixture: \(plainBytes) bytes of JSON, \(bytes) bytes written")
        XCTAssertLessThan(bytes, plainBytes / 2)
        XCTAssertEqual(CampaignDetailsDiskCache.load(userLogin: login).details, details)
    }

    func testIdleRefreshesSkipIdenticalWritesAndBatchExpiryExtensions() throws {
        let now = Date()
        let key = detailsKey("campaign-1")
        let campaign = makeCampaign(id: "campaign-1", connected: true)
        let expiry = now.addingTimeInterval(3_600)
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.swiftminer/campaign-details/\(login).json")
        func save(_ seconds: TimeInterval, until deadline: Date,
                  previous: CampaignDetailsDiskCache.Contents?, linked: Bool = true) throws -> CampaignDetailsDiskCache.Contents {
            try XCTUnwrap(CampaignDetailsDiskCache.save(
                details: [key: .init(campaign: campaign, expiresAt: deadline)],
                linkStates: [key: .init(isAccountConnected: linked, expiresAt: expiry)],
                userLogin: login, previous: previous, now: now.addingTimeInterval(seconds)
            ))
        }

        var previous = try save(0, until: expiry, previous: nil)
        let initial = try Data(contentsOf: url)
        for minute in 1...14 {
            let seconds = TimeInterval(minute * 60)
            let deadline = minute == 1 ? expiry : expiry.addingTimeInterval(seconds)
            previous = try save(seconds, until: deadline, previous: previous)
            XCTAssertEqual(try Data(contentsOf: url), initial, "No change to savedAt or file contents")
        }
        let extended = expiry.addingTimeInterval(900)
        previous = try save(900, until: extended, previous: previous)
        XCTAssertEqual(CampaignDetailsDiskCache.load(userLogin: login).details[key]?.expiresAt, extended)
        previous = try save(901, until: expiry, previous: previous)
        XCTAssertEqual(CampaignDetailsDiskCache.load(userLogin: login).details[key]?.expiresAt, expiry)
        previous = try save(902, until: expiry, previous: previous, linked: false)
        XCTAssertEqual(CampaignDetailsDiskCache.load(userLogin: login).linkStates[key]?.isAccountConnected, false)

        CampaignDetailsDiskCache.clear(userLogin: login)
        _ = try save(903, until: expiry, previous: previous, linked: false)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }

    func testReconciliationThatReturnsToOriginalFactsDoesNotRewriteFile() async throws {
        let client = makeClient()
        await client.setUserLogin(login)
        let now = Date()
        let campaign = Campaign(
            id: "active", name: "Active", game: Game(id: "g", name: "Game"),
            startDate: now.addingTimeInterval(-60), endDate: now.addingTimeInterval(3600),
            drops: [Drop(id: "a", name: "Reward", requiredMinutes: 60)]
        )
        _ = await client.reconcilingCampaign(campaign)
        await client.persistCampaignCachesIfNeeded()
        let first = CampaignDetailsDiskCache.load(userLogin: login)
        XCTAssertNotNil(first.rememberedCampaigns[campaign.id])
        let changed = campaign.withDrops([Drop(id: "a", name: "Reward", requiredMinutes: 30)])
        _ = await client.reconcilingCampaign(changed)
        _ = await client.reconcilingCampaign(campaign)
        await client.persistCampaignCachesIfNeeded()
        XCTAssertEqual(CampaignDetailsDiskCache.load(userLogin: login).savedAt, first.savedAt)
        _ = await client.reconcilingCampaign(changed)
        await client.persistCampaignCachesIfNeeded()
        XCTAssertEqual(CampaignDetailsDiskCache.load(userLogin: login).rememberedCampaigns[campaign.id]?.drops.first?.requiredMinutes, 30)
    }

    /// The point of the whole change: a fresh client must answer from the restored file
    /// rather than the network. `NetworkGuard` fails the test if any request escapes, so a
    /// broken restore (or a key-format mismatch) shows up here as a network failure.
    func testRestoredDetailsAnswerWithoutNetwork() async throws {
        let campaign = makeCampaign(id: "campaign-1", connected: true)
        let expiry = Date().addingTimeInterval(10 * 60)
        CampaignDetailsDiskCache.save(
            details: [detailsKey("campaign-1"): .init(campaign: campaign, expiresAt: expiry)],
            linkStates: [detailsKey("campaign-1"): .init(isAccountConnected: true, expiresAt: expiry)],
            userLogin: login
        )

        let client = makeClient()
        await client.setUserLogin(login)

        let restored = try await client.fetchCampaignDetails(campaignId: "campaign-1", userLogin: login)

        XCTAssertEqual(restored.id, campaign.id)
        XCTAssertEqual(restored.name, campaign.name)
        XCTAssertEqual(restored.drops.count, 1)
        XCTAssertEqual(restored.channels.count, 1)
        XCTAssertTrue(restored.isAccountConnected)
    }

    /// A restart must not resurrect an entry past the lifetime the in-memory cache gave it,
    /// or a stale link state could keep a campaign in (or out of) mining indefinitely.
    func testExpiredEntriesAreNotRestored() {
        let live = makeCampaign(id: "live", connected: true)
        let stale = makeCampaign(id: "stale", connected: true)
        CampaignDetailsDiskCache.save(
            details: [
                detailsKey("live"): .init(campaign: live, expiresAt: Date().addingTimeInterval(600)),
                detailsKey("stale"): .init(campaign: stale, expiresAt: Date().addingTimeInterval(-1))
            ],
            linkStates: [
                detailsKey("live"): .init(isAccountConnected: true, expiresAt: Date().addingTimeInterval(600)),
                detailsKey("stale"): .init(isAccountConnected: true, expiresAt: Date().addingTimeInterval(-1))
            ],
            userLogin: login
        )

        let contents = CampaignDetailsDiskCache.load(userLogin: login)

        XCTAssertEqual(Set(contents.details.keys), [detailsKey("live")])
        XCTAssertEqual(Set(contents.linkStates.keys), [detailsKey("live")])
    }

    /// Link state is what lets a second account reuse shared metadata instead of repeating
    /// the fan-out, so it has to survive the round trip alongside the details.
    func testLinkStateSurvivesRoundTrip() {
        let expiry = Date().addingTimeInterval(600)
        CampaignDetailsDiskCache.save(
            details: [:],
            linkStates: [
                detailsKey("linked"): .init(isAccountConnected: true, expiresAt: expiry),
                detailsKey("unlinked"): .init(isAccountConnected: false, expiresAt: expiry)
            ],
            userLogin: login
        )

        let contents = CampaignDetailsDiskCache.load(userLogin: login)

        XCTAssertEqual(contents.linkStates[detailsKey("linked")]?.isAccountConnected, true)
        XCTAssertEqual(contents.linkStates[detailsKey("unlinked")]?.isAccountConnected, false)
    }

    func testPreReconciliationDetailsAreInvalidatedOnUpgrade() throws {
        struct LegacyEnvelope: Encodable {
            let savedAt: Date
            let details: [String: CampaignDetailsDiskCache.DetailsEntry]
            let linkStates: [String: CampaignDetailsDiskCache.LinkStateEntry]
            let approvedChannels: [String: CampaignDetailsDiskCache.ApprovedChannelsEntry]
        }

        let expiry = Date().addingTimeInterval(600)
        let legacy = LegacyEnvelope(
            savedAt: Date(),
            details: [
                detailsKey("campaign-1"): .init(
                    campaign: makeCampaign(id: "campaign-1", connected: true),
                    expiresAt: expiry
                )
            ],
            linkStates: [
                detailsKey("campaign-1"): .init(isAccountConnected: true, expiresAt: expiry)
            ],
            approvedChannels: [:]
        )
        let directory = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        ).first!
            .appendingPathComponent("com.swiftminer", isDirectory: true)
            .appendingPathComponent("campaign-details", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("\(login).json")
        try JSONEncoder().encode(legacy).write(to: url, options: .atomic)

        let restored = CampaignDetailsDiskCache.load(userLogin: login)

        XCTAssertTrue(restored.details.isEmpty, "legacy details need one fresh post-upgrade fetch")
        XCTAssertEqual(restored.linkStates[detailsKey("campaign-1")]?.isAccountConnected, true)
    }

    func testChangingLoginDropsPreviousAccountsInMemoryCaches() async throws {
        let campaign = makeCampaign(id: "campaign-1", connected: true)
        let expiry = Date().addingTimeInterval(600)
        CampaignDetailsDiskCache.save(
            details: [detailsKey(campaign.id): .init(campaign: campaign, expiresAt: expiry)],
            linkStates: [detailsKey(campaign.id): .init(isAccountConnected: true, expiresAt: expiry)],
            userLogin: login
        )

        let client = makeClient()
        await client.setUserLogin(login)
        _ = try await client.fetchCampaignDetails(campaignId: campaign.id, userLogin: login)

        await client.setUserLogin(otherLogin)

        let detailKeys = await client.campaignDetailsByKey.keys
        let linkStateKeys = await client.campaignLinkStateByKey.keys
        XCTAssertTrue(detailKeys.isEmpty)
        XCTAssertTrue(linkStateKeys.isEmpty)
    }

    func testSuccessfulClaimInvalidationRemovesPersistedDetails() async throws {
        let campaign = makeCampaign(id: "campaign-1", connected: true)
        let expiry = Date().addingTimeInterval(600)
        CampaignDetailsDiskCache.save(
            details: [detailsKey(campaign.id): .init(campaign: campaign, expiresAt: expiry)],
            linkStates: [detailsKey(campaign.id): .init(isAccountConnected: true, expiresAt: expiry)],
            userLogin: login
        )

        let client = makeClient()
        await client.setUserLogin(login)
        _ = try await client.fetchCampaignDetails(campaignId: campaign.id, userLogin: login)

        await client.invalidateCampaignDetailsAfterClaim()

        let contents = CampaignDetailsDiskCache.load(userLogin: login)
        XCTAssertTrue(contents.details.isEmpty)
        XCTAssertEqual(contents.linkStates[detailsKey(campaign.id)]?.isAccountConnected, true)
    }

    /// A claim changes only the claimed campaign's account-specific state. Clearing every
    /// entry sent all of an account's active campaigns back to Twitch after each claim.
    func testClaimInvalidationIsScopedToTheClaimedCampaign() async throws {
        let claimed = makeCampaign(id: "campaign-1", connected: true)
        let untouched = makeCampaign(id: "campaign-2", connected: true)
        let expiry = Date().addingTimeInterval(600)
        CampaignDetailsDiskCache.save(
            details: [
                detailsKey(claimed.id): .init(campaign: claimed, expiresAt: expiry),
                detailsKey(untouched.id): .init(campaign: untouched, expiresAt: expiry)
            ],
            linkStates: [:],
            userLogin: login
        )

        let client = makeClient()
        await client.setUserLogin(login)
        _ = try await client.fetchCampaignDetails(campaignId: claimed.id, userLogin: login)

        await client.invalidateCampaignDetailsAfterClaim(campaignId: claimed.id, dropId: "drop-a")

        let memoryKeys = await Set(client.campaignDetailsByKey.keys)
        XCTAssertEqual(memoryKeys, [detailsKey(untouched.id)])
        let contents = CampaignDetailsDiskCache.load(userLogin: login)
        XCTAssertEqual(Set(contents.details.keys), [detailsKey(untouched.id)])
    }

    func testClaimInvalidationFindsTheCampaignByDropAndFallsBackToClearingAll() {
        let entry = { (id: String, dropId: String) in
            TwitchAPIClient.CampaignDetailsCacheEntry(
                campaign: Campaign(
                    id: id,
                    name: id,
                    game: Game(id: "1", name: "Game"),
                    startDate: Date().addingTimeInterval(-3600),
                    endDate: Date().addingTimeInterval(3600),
                    drops: [Drop(id: dropId, name: dropId, requiredMinutes: 60)]
                ),
                expiresAt: Date().addingTimeInterval(600)
            )
        }
        let entries = ["key-a": entry("a", "drop-a"), "key-b": entry("b", "drop-b")]

        XCTAssertEqual(
            TwitchAPIClient.campaignDetailsKeysToInvalidate(in: entries, campaignKey: "key-a", dropId: "drop-b"),
            ["key-a"],
            "a matching campaign id wins"
        )
        XCTAssertEqual(
            TwitchAPIClient.campaignDetailsKeysToInvalidate(in: entries, campaignKey: nil, dropId: "drop-b"),
            ["key-b"]
        )
        XCTAssertEqual(
            TwitchAPIClient.campaignDetailsKeysToInvalidate(in: entries, campaignKey: "key-gone", dropId: nil),
            [],
            "a known campaign with no cached entry has nothing stale"
        )
        XCTAssertNil(
            TwitchAPIClient.campaignDetailsKeysToInvalidate(in: entries, campaignKey: nil, dropId: "drop-unknown")
        )
        XCTAssertNil(TwitchAPIClient.campaignDetailsKeysToInvalidate(in: entries, campaignKey: nil, dropId: nil))
    }

    /// The login comes from the Twitch API, so it is reduced to a safe basename rather than
    /// trusted as one — a traversal attempt must not write outside the cache directory.
    func testLoginIsReducedToASafeFilename() {
        let hostile = "../../../etc/swiftminerpersistencetest"
        defer { CampaignDetailsDiskCache.clear(userLogin: hostile) }

        CampaignDetailsDiskCache.save(
            details: [:],
            linkStates: ["k": .init(isAccountConnected: true, expiresAt: Date().addingTimeInterval(600))],
            userLogin: hostile
        )

        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let expected = appSupport
            .appendingPathComponent("com.swiftminer", isDirectory: true)
            .appendingPathComponent("campaign-details", isDirectory: true)
            .appendingPathComponent("etcswiftminerpersistencetest.json")

        XCTAssertTrue(FileManager.default.fileExists(atPath: expected.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: "/etc/swiftminerpersistencetest.json"))
    }

    // MARK: - DropCampaignDetails account variable

    func testDetailsRequestIdentifiesTheAccountByNumericID() {
        XCTAssertEqual(
            TwitchAPIClient.dropCampaignDetailsUserVariable(accountId: "193463407", userLogin: "jonwatso"),
            "193463407"
        )
        // No usable ID: the login is the only thing left to send.
        XCTAssertEqual(
            TwitchAPIClient.dropCampaignDetailsUserVariable(accountId: nil, userLogin: "jonwatso"),
            "jonwatso"
        )
        XCTAssertEqual(
            TwitchAPIClient.dropCampaignDetailsUserVariable(accountId: "", userLogin: "jonwatso"),
            "jonwatso"
        )
        XCTAssertEqual(
            TwitchAPIClient.dropCampaignDetailsUserVariable(accountId: "user123", userLogin: "jonwatso"),
            "jonwatso"
        )
    }

    /// Twitch answers a login in `channelLogin` with `user: null` and no error. Before the
    /// variable carried the ID, that failure cached nothing, so every refresh re-sent the
    /// whole fan-out. A resolvable request must be cached and answer the next lookup.
    func testDetailsFetchedByAccountIDAreCachedForTheNextLookup() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer {
            MockURLProtocol.requestHandler = nil
            MockURLProtocol.lastRequest = nil
        }

        let accountId = "193463407"
        let detailsRequests = LockedCounter()
        MockURLProtocol.requestHandler = { request in
            let ok = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if request.url?.path == "/integrity" {
                return (ok, Data(#"{"token":"integrity","expiration":4102444800000}"#.utf8))
            }
            let body = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let variables = body?["variables"] as? [String: Any]
            detailsRequests.increment()
            guard variables?["channelLogin"] as? String == accountId else {
                return (ok, Data(#"{"data":{"user":null}}"#.utf8))
            }
            return (ok, Data(#"""
            {"data":{"user":{"id":"193463407","dropCampaign":{"id":"campaign-1","name":"Season 4 Launch","status":"ACTIVE","timeBasedDrops":[]}}}}
            """#.utf8))
        }

        let client = TwitchAPIClient(
            authService: TwitchAuthService(
                clientId: TwitchClientIDs.android,
                tokenStore: InMemoryTokenStore(),
                urlSession: session
            ),
            clientId: TwitchClientIDs.android,
            session: session,
            persistsCampaignCaches: false
        )
        await client.setAccountId(accountId)
        await client.setUserLogin(login)
        await client.updateAccessToken("token")

        let first = try await client.fetchCampaignDetails(campaignId: "campaign-1", userLogin: login)
        let second = try await client.fetchCampaignDetails(campaignId: "campaign-1", userLogin: login)

        XCTAssertEqual(first.id, "campaign-1")
        XCTAssertEqual(second.id, "campaign-1")
        XCTAssertEqual(detailsRequests.value, 1, "the second lookup must be a cache hit")
    }

    func testConcurrentDetailsLookupsForOneAccountShareOneRequest() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer {
            MockURLProtocol.requestHandler = nil
            MockURLProtocol.lastRequest = nil
        }

        let accountId = "193463407"
        let detailsRequests = LockedCounter()
        MockURLProtocol.requestHandler = { request in
            let ok = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if request.url?.path == "/integrity" {
                return (ok, Data(#"{"token":"integrity","expiration":4102444800000}"#.utf8))
            }
            let body = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let variables = body?["variables"] as? [String: Any]
            detailsRequests.increment()
            Thread.sleep(forTimeInterval: 0.1)
            guard variables?["channelLogin"] as? String == accountId else {
                return (ok, Data(#"{"data":{"user":null}}"#.utf8))
            }
            return (ok, Data(#"""
            {"data":{"user":{"id":"193463407","dropCampaign":{"id":"campaign-1","name":"Season 4 Launch","status":"ACTIVE","timeBasedDrops":[]}}}}
            """#.utf8))
        }

        let client = TwitchAPIClient(
            authService: TwitchAuthService(
                clientId: TwitchClientIDs.android,
                tokenStore: InMemoryTokenStore(),
                urlSession: session
            ),
            clientId: TwitchClientIDs.android,
            session: session,
            persistsCampaignCaches: false
        )
        await client.setAccountId(accountId)
        await client.setUserLogin(login)
        await client.updateAccessToken("token")

        let results = try await withThrowingTaskGroup(of: Campaign.self) { group in
            for _ in 0..<8 {
                group.addTask { [login] in
                    try await client.fetchCampaignDetails(campaignId: "campaign-1", userLogin: login)
                }
            }
            var campaigns: [Campaign] = []
            for try await campaign in group { campaigns.append(campaign) }
            return campaigns
        }
        XCTAssertEqual(results.count, 8)
        XCTAssertTrue(results.allSatisfy { $0.id == "campaign-1" })
        let pending = await client.campaignDetailsLookups.count
        XCTAssertEqual(pending, 0, "Completed lookups must not retain response tasks")

        XCTAssertEqual(detailsRequests.value, 1, "the second lookup must be a cache hit")
    }

    func testFailedConcurrentLookupsCanBeRetried() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer {
            MockURLProtocol.requestHandler = nil
            MockURLProtocol.lastRequest = nil
        }

        let accountId = "193463407"
        let detailsRequests = LockedCounter()
        MockURLProtocol.requestHandler = { request in
            let ok = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if request.url?.path == "/integrity" {
                return (ok, Data(#"{"token":"integrity","expiration":4102444800000}"#.utf8))
            }
            let body = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let variables = body?["variables"] as? [String: Any]
            detailsRequests.increment()
            Thread.sleep(forTimeInterval: 0.1)
            if detailsRequests.value == 1 {
                return (ok, Data(#"{"data":{"user":null}}"#.utf8))
            }
            guard variables?["channelLogin"] as? String == accountId else {
                return (ok, Data(#"{"data":{"user":null}}"#.utf8))
            }
            return (ok, Data(#"""
            {"data":{"user":{"id":"193463407","dropCampaign":{"id":"campaign-1","name":"Season 4 Launch","status":"ACTIVE","timeBasedDrops":[]}}}}
            """#.utf8))
        }

        let client = TwitchAPIClient(
            authService: TwitchAuthService(
                clientId: TwitchClientIDs.android,
                tokenStore: InMemoryTokenStore(),
                urlSession: session
            ),
            clientId: TwitchClientIDs.android,
            session: session,
            persistsCampaignCaches: false
        )
        await client.setAccountId(accountId)
        await client.setUserLogin(login)
        await client.updateAccessToken("token")

        let failures = await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<8 {
                group.addTask { [login] in
                    do {
                        _ = try await client.fetchCampaignDetails(campaignId: "campaign-1", userLogin: login)
                        return false
                    } catch { return true }
                }
            }
            var results: [Bool] = []
            for await failure in group { results.append(failure) }
            return results
        }
        XCTAssertEqual(failures.filter { $0 }.count, 8)
        XCTAssertEqual(detailsRequests.value, 1)
        let pending = await client.campaignDetailsLookups.count
        XCTAssertEqual(pending, 0)
        let retried = try await client.fetchCampaignDetails(campaignId: "campaign-1", userLogin: login)
        XCTAssertEqual(retried.id, "campaign-1")
        XCTAssertEqual(detailsRequests.value, 2)
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }
}

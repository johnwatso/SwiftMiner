import XCTest
@testable import SwiftMiner
import SwiftMinerService
@testable import SwiftMinerCore

@MainActor
final class ServiceTests: XCTestCase {
    
    var mockSession: URLSession!
    var authService: TwitchAuthService!
    var apiClient: TwitchAPIClient!
    
    override func setUp() async throws {
        try await super.setUp()
        
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        mockSession = URLSession(configuration: config)
        
        authService = TwitchAuthService(clientId: "test_client", tokenStore: TestTokenStore())
        apiClient = TwitchAPIClient(authService: authService, clientId: "test_client", session: mockSession, persistsCampaignCaches: false)
    }
    
    override func tearDown() async throws {
        MockURLProtocol.stubResponseData = nil
        MockURLProtocol.stubError = nil
        MockURLProtocol.lastRequest = nil
        MockURLProtocol.requestHandler = nil
        try await super.tearDown()
    }
    
    func testCommunityPointsPreferenceCanDisableAndResumePolling() async throws {
        let preference = CommunityPointsPreference()
        let contexts = Counter()
        let claims = Counter()
        installCommunityPointsResponses(contexts: contexts, claims: claims)
        let service = CommunityPointsService(apiClient: apiClient, isEnabled: { await preference.isEnabled() })

        try await service.claimAvailablePoints(channelLogin: "testchannel", channelId: "channel")
        XCTAssertEqual(contexts.value, 0)
        XCTAssertEqual(claims.value, 0)

        await preference.setEnabled(true)
        try await service.claimAvailablePoints(channelLogin: "testchannel", channelId: "channel")
        XCTAssertEqual(contexts.value, 1)
        XCTAssertEqual(claims.value, 1)

        await preference.setEnabled(false)
        try await service.claimAvailablePoints(channelLogin: "testchannel", channelId: "channel")
        XCTAssertEqual(contexts.value, 1)
        XCTAssertEqual(claims.value, 1)

        await preference.setEnabled(true)
        try await service.claimAvailablePoints(channelLogin: "testchannel", channelId: "channel")
        XCTAssertEqual(contexts.value, 2)
        XCTAssertEqual(claims.value, 2)
    }

    func testCommunityPointsDisabledDuringPollDoesNotClaim() async throws {
        let reads = Counter()
        let contexts = Counter()
        let claims = Counter()
        installCommunityPointsResponses(contexts: contexts, claims: claims)
        let service = CommunityPointsService(apiClient: apiClient, isEnabled: { reads.next() == 1 })

        try await service.claimAvailablePoints(channelLogin: "testchannel", channelId: "channel")

        XCTAssertEqual(contexts.value, 1)
        XCTAssertEqual(reads.value, 2)
        XCTAssertEqual(claims.value, 0, "Disabling points while the context request is in flight must suppress its bonus claim")
    }

    func testCancelledCommunityPointsPollDoesNotRequestOrClaim() async throws {
        let contexts = Counter()
        let claims = Counter()
        installCommunityPointsResponses(contexts: contexts, claims: claims)
        let service = CommunityPointsService(apiClient: apiClient, isEnabled: {
            withUnsafeCurrentTask { $0?.cancel() }
            return true
        })
        let poll = Task {
            try await service.claimAvailablePoints(channelLogin: "testchannel", channelId: "channel")
        }
        try await poll.value
        XCTAssertEqual(contexts.value, 0)
        XCTAssertEqual(claims.value, 0)
    }

    private func installCommunityPointsResponses(contexts: Counter, claims: Counter) {
        MockURLProtocol.requestHandler = { request in
            let body = String(data: request.httpBody ?? Data(), encoding: .utf8) ?? ""
            let payload: String
            if request.url?.path == "/integrity" {
                payload = #"{"token":"integrity-token","expiration":4102444800000}"#
            } else if body.contains("ChannelPointsContext") {
                _ = contexts.next()
                payload = #"{"data":{"community":{"channel":{"communityPoints":{"balance":100,"user":{"self":{"communityPointsAvailableClaim":{"id":"bonus"}}}}}}}}"#
            } else {
                XCTAssertTrue(body.contains("ClaimCommunityPoints"))
                _ = claims.next()
                payload = #"{"data":{"claimCommunityPoints":{"status":"SUCCESS"}}}"#
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(payload.utf8))
        }
    }

    // MARK: - Category search recovery

    func testCategorySearchRecoversFromHelix404ForFinalsAndArcRaiders() async throws {
        let helixRequests = Counter()
        let directoryRequests = Counter()
        MockURLProtocol.requestHandler = { request in
            if request.url?.path == "/helix/search/categories" {
                _ = helixRequests.next()
                return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data(#"{"error":"Not Found","status":404,"message":""}"#.utf8))
            }
            XCTAssertEqual(request.url?.absoluteString, "https://gql.twitch.tv/gql")
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            XCTAssertNil(request.value(forHTTPHeaderField: "Client-Integrity"))
            XCTAssertEqual(request.value(forHTTPHeaderField: "Client-Id"), TwitchClientIDs.web)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])
            XCTAssertEqual(body["operationName"] as? String, "SwiftMinerCategorySearch")
            let variables = try XCTUnwrap(body["variables"] as? [String: String])
            _ = directoryRequests.next()
            let name = variables["query"] == "The Finals" ? "THE FINALS" : "ARC Raiders"
            let id = name == "THE FINALS" ? "1910103699" : "464339927"
            let payload: [String: Any] = ["data": ["searchFor": ["games": ["edges": [
                ["item": ["id": "other", "name": "Other game"]],
                ["item": ["id": id, "name": name, "boxArtURL": "https://example.com/game.jpg"]],
                ["item": ["id": id, "name": name]]
            ]]]]]
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, try JSONSerialization.data(withJSONObject: payload))
        }

        let finals = try await apiClient.searchCategories(query: " The Finals ", limit: 1)
        XCTAssertEqual(finals.map(\.name), ["THE FINALS"])
        XCTAssertEqual(finals.first?.id, "1910103699")
        XCTAssertEqual(finals.first?.boxArtURL?.absoluteString, "https://example.com/game.jpg")
        let arc = try await apiClient.searchCategories(query: "Arc Raiders")
        XCTAssertEqual(arc.map(\.id), ["464339927", "other"])
        XCTAssertEqual(helixRequests.value, 1, "Further searches should reuse the working directory route")
        XCTAssertEqual(directoryRequests.value, 2)
    }

    func testCategorySearchKeepsSuccessfulHelixResults() async throws {
        MockURLProtocol.requestHandler = { request in
            XCTAssertEqual(request.url?.path, "/helix/search/categories")
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(#"{"data":[{"id":"1910103699","name":"THE FINALS"}]}"#.utf8))
        }
        let games = try await apiClient.searchCategories(query: "The Finals")
        XCTAssertEqual(games.map(\.name), ["THE FINALS"])
    }

    func testCategorySearchDoesNotTreatGraphQLErrorsAsNoMatches() async throws {
        MockURLProtocol.requestHandler = { request in
            let helix = request.url?.path == "/helix/search/categories"
            let payload = helix ? #"{"error":"Not Found"}"# : #"{"errors":[{"message":"Unknown field"}],"data":{"searchFor":{"games":{"edges":[]}}}}"#
            return (HTTPURLResponse(url: request.url!, statusCode: helix ? 404 : 200, httpVersion: nil, headerFields: nil)!, Data(payload.utf8))
        }
        do {
            _ = try await apiClient.searchCategories(query: "The Finals")
            XCTFail("An unusable directory response must surface as a search error")
        } catch TwitchMinerError.twitchAPICompatibility(let operation, _) {
            XCTAssertEqual(operation, "SwiftMinerCategorySearch")
        }
    }

    func testCategorySearchAcceptsAnEmptyDirectoryResponse() async throws {
        MockURLProtocol.requestHandler = { request in
            let helix = request.url?.path == "/helix/search/categories"
            let payload = helix ? #"{"error":"Not Found"}"# : #"{"data":{"searchFor":{"games":{"edges":[]}}}}"#
            return (HTTPURLResponse(url: request.url!, statusCode: helix ? 404 : 200, httpVersion: nil, headerFields: nil)!, Data(payload.utf8))
        }
        let games = try await apiClient.searchCategories(query: "qzx")
        XCTAssertTrue(games.isEmpty)
    }

    func testCategorySearchDoesNotBypassRateLimits() async throws {
        let client = TwitchAPIClient(
            authService: authService,
            clientId: "test_client",
            session: mockSession,
            requestCoordinator: TwitchRequestCoordinator(),
            persistsCampaignCaches: false
        )
        let requests = Counter()
        MockURLProtocol.requestHandler = { request in
            _ = requests.next()
            XCTAssertEqual(request.url?.path, "/helix/search/categories")
            return (HTTPURLResponse(url: request.url!, statusCode: 429, httpVersion: nil, headerFields: ["Retry-After": "120"])!, Data())
        }
        do {
            _ = try await client.searchCategories(query: "The Finals")
            XCTFail("Rate limits must surface without trying another route")
        } catch TwitchMinerError.rateLimited { }
        XCTAssertEqual(requests.value, 1)
    }

    // MARK: - TwitchAPIClient Tests

    func testBrowserAccountUsesItsCapturedFingerprintAndIntegrityToken() async throws {
        let context = TwitchAuthenticationContext.browser(.init(
            clientID: TwitchClientIDs.web,
            origin: TwitchClientIDs.webOrigin,
            userAgent: "Browser UA",
            xDeviceID: "browser-device",
            deviceID: "header-device",
            clientSessionID: "session-id",
            clientVersion: "web-version",
            acceptLanguage: "en-NZ",
            integrityToken: "captured-integrity",
            capturedAt: Date(),
            expiresAt: Date().addingTimeInterval(600),
            sdkCookieValue: "sdk-seed",
            cookieExpiresAt: Date().addingTimeInterval(86_400),
            generation: 1
        ))
        await apiClient.setAuthenticationContext(context)
        await apiClient.setAccountId("browser-viewer")
        await apiClient.updateAccessToken("browser-oauth")

        MockURLProtocol.requestHandler = { request in
            XCTAssertNotEqual(request.url?.path, "/integrity", "A fresh captured token should be reused")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "OAuth browser-oauth")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Client-Id"), TwitchClientIDs.web)
            XCTAssertEqual(request.value(forHTTPHeaderField: "Client-Integrity"), "captured-integrity")
            XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "Browser UA")
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Device-Id"), "browser-device")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Device-ID"), "header-device")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Client-Session-Id"), "session-id")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Client-Version"), "web-version")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Accept-Language"), "en-NZ")
            XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"), "The renewal seed must not ride GQL")
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil
            )!
            return (response, Data(#"{"data":{"currentUser":{"dropCampaigns":[]}}}"#.utf8))
        }

        let campaigns = try await apiClient.fetchDropCampaigns()
        XCTAssertTrue(campaigns.isEmpty)
    }

    func testExpiredBrowserIntegrityRenewsWithOnlyScopedSDKCookie() async throws {
        let context = TwitchAuthenticationContext.browser(.init(
            clientID: TwitchClientIDs.web,
            origin: TwitchClientIDs.webOrigin,
            userAgent: "Renewal Browser UA",
            xDeviceID: "renewal-device",
            clientSessionID: "renewal-session",
            clientVersion: "renewal-version",
            acceptLanguage: "en-GB",
            integrityToken: "expired-integrity",
            capturedAt: Date().addingTimeInterval(-600),
            expiresAt: Date().addingTimeInterval(-60),
            sdkCookieValue: "renewal-seed",
            cookieExpiresAt: Date().addingTimeInterval(86_400),
            generation: 1
        ))
        await apiClient.setAuthenticationContext(context)
        await apiClient.setAccountId("browser-renewal-viewer")
        await apiClient.updateAccessToken("browser-oauth")

        let requests = StringRequestRecorder()
        MockURLProtocol.requestHandler = { request in
            requests.append(request.url?.path ?? "")
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil
            )!
            if request.url?.path == "/integrity" {
                XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), "KP_UIDz-ssn=renewal-seed")
                XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "Renewal Browser UA")
                XCTAssertEqual(request.value(forHTTPHeaderField: "X-Device-Id"), "renewal-device")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Client-Session-Id"), "renewal-session")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Client-Version"), "renewal-version")
                return (response, Data(#"{"token":"renewed-integrity","expiration":4102444800000}"#.utf8))
            }
            XCTAssertEqual(request.value(forHTTPHeaderField: "Client-Integrity"), "renewed-integrity")
            XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
            return (response, Data(#"{"data":{"currentUser":{"dropCampaigns":[]}}}"#.utf8))
        }

        let campaigns = try await apiClient.fetchDropCampaigns()
        XCTAssertTrue(campaigns.isEmpty)
        XCTAssertEqual(requests.recordedValues, ["/integrity", "/gql"])
    }

    func testStalePersistedQueryIsFlaggedAsTwitchCompatibilityIssue() async throws {
        MockURLProtocol.stubResponseData = #"{"errors":[{"message":"PersistedQueryNotFound"}]}"#.data(using: .utf8)

        do {
            _ = try await apiClient.fetchDropCampaigns()
            XCTFail("A stale persisted query must not look like an empty campaign list")
        } catch let error as TwitchMinerError {
            guard case .twitchAPICompatibility(let operation, _) = error else {
                return XCTFail("Expected a compatibility issue, got \(error)")
            }
            XCTAssertEqual(operation, "ViewerDropsDashboard")
            XCTAssertTrue(error.isTwitchAPICompatibilityIssue)
        }
    }

    /// Twitch registers persisted queries per edge node, so one node can miss a hash the
    /// rest of the fleet serves. A single miss must not be reported as "update the app".
    func testPersistedQueryMissOnOneEdgeIsRetriedRatherThanCalledIncompatible() async throws {
        let attempts = Counter()
        MockURLProtocol.requestHandler = { request in
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil
            )!
            let body = attempts.next() == 1
                ? #"{"errors":[{"message":"PersistedQueryNotFound"}]}"#
                : #"{"data":{"currentUser":{"dropCampaigns":[]}}}"#
            return (response, Data(body.utf8))
        }

        let campaigns = try await apiClient.fetchDropCampaigns()

        XCTAssertEqual(campaigns.count, 0)
        XCTAssertEqual(attempts.value, 2, "The miss should have been retried exactly once")
    }

    /// A hash Twitch has genuinely retired fails identically every time, so the client
    /// must stop spending a full retry budget on it once it has proven that.
    func testRepeatedlyMissingPersistedQueryStopsBeingRetried() async throws {
        let attempts = Counter()
        MockURLProtocol.requestHandler = { request in
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil
            )!
            _ = attempts.next()
            return (response, Data(#"{"errors":[{"message":"PersistedQueryNotFound"}]}"#.utf8))
        }

        func failingCallRequestCount() async -> Int {
            let before = attempts.value
            do {
                _ = try await apiClient.fetchDropCampaigns()
                XCTFail("A retired persisted query must still surface as a compatibility issue")
            } catch let error as TwitchMinerError {
                XCTAssertTrue(error.isTwitchAPICompatibilityIssue)
            } catch {
                XCTFail("Unexpected error \(error)")
            }
            return attempts.value - before
        }

        let provingCall = await failingCallRequestCount()
        let laterCall = await failingCallRequestCount()

        // The first call spends its retry budget establishing that the hash is dead.
        // Every call after that gives up on the first miss instead of paying for it again.
        XCTAssertGreaterThan(provingCall, laterCall)
    }

    func testRuntimeQueryHashIsPromotedAfterSuccessfulTwitchResponse() async throws {
        let suiteName = "com.swiftminer.tests.query-hash-api.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = TwitchQueryHashStore(defaults: defaults)
        let candidate = String(repeating: "a", count: 64)
        XCTAssertTrue(store.submitCandidate(candidate, for: .viewerDropsDashboard))

        let client = TwitchAPIClient(
            authService: authService,
            clientId: "test_client",
            session: mockSession,
            queryHashStore: store,
            persistsCampaignCaches: false
        )
        MockURLProtocol.requestHandler = { request in
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil
            )!
            if request.url?.path == "/integrity" {
                return (response, Data(#"{"token":"test","expiration":4102444800000}"#.utf8))
            }
            let body = try XCTUnwrap(request.httpBody)
            let json = try XCTUnwrap(
                JSONSerialization.jsonObject(with: body) as? [String: Any]
            )
            let extensions = try XCTUnwrap(json["extensions"] as? [String: Any])
            let persisted = try XCTUnwrap(extensions["persistedQuery"] as? [String: Any])
            XCTAssertEqual(persisted["sha256Hash"] as? String, candidate)
            return (response, Data(#"{"data":{"currentUser":{"dropCampaigns":[]}}}"#.utf8))
        }

        _ = try await client.fetchDropCampaigns()

        XCTAssertNil(store.candidate(for: .viewerDropsDashboard))
        XCTAssertEqual(store.override(for: .viewerDropsDashboard), candidate)
    }

    /// Twitch refuses an expired or rejected `Client-Integrity` token with a GraphQL error in an
    /// HTTP 200. That is a session problem: it must not retire the hash that carried it, raise
    /// the "Twitch changed a query" alarm, or reach the miner as a compatibility error.
    func testIntegrityRejectionIsASessionErrorNotAQueryChange() async throws {
        let suiteName = "com.swiftminer.tests.integrity-rejection.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = TwitchQueryHashStore(defaults: defaults)
        let candidate = String(repeating: "b", count: 64)
        XCTAssertTrue(store.submitCandidate(candidate, for: .viewerDropsDashboard))

        let client = TwitchAPIClient(
            authService: authService,
            clientId: "test_client",
            session: mockSession,
            queryHashStore: store,
            persistsCampaignCaches: false
        )
        let integrityRequests = StringRequestRecorder()
        let rejectionNotices = StringRequestRecorder()
        let observer = NotificationCenter.default.addObserver(
            forName: TwitchAPIClient.integrityRejectedNotification,
            object: nil,
            queue: nil
        ) { _ in rejectionNotices.append("rejected") }
        defer { NotificationCenter.default.removeObserver(observer) }
        MockURLProtocol.requestHandler = { request in
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil
            )!
            if request.url?.path == "/integrity" {
                integrityRequests.append("integrity")
                return (response, Data(#"{"token":"test","expiration":4102444800000}"#.utf8))
            }
            return (response, Data(#"{"errors":[{"message":"failed integrity check"}],"data":null}"#.utf8))
        }

        do {
            _ = try await client.fetchDropCampaigns()
            XCTFail("Expected the integrity rejection to surface")
        } catch TwitchMinerError.integrityRejected(let operation) {
            XCTAssertEqual(operation, "ViewerDropsDashboard")
        }

        XCTAssertEqual(store.candidate(for: .viewerDropsDashboard), candidate)
        XCTAssertNil(store.recoveryNeededSince(for: .viewerDropsDashboard))
        XCTAssertEqual(rejectionNotices.recordedValues.count, 1)

        // The refused token is dropped, so the next request is issued a fresh one.
        _ = try? await client.fetchDropCampaigns()
        XCTAssertEqual(integrityRequests.recordedValues.count, 2)
    }

    /// The recovery alarm is raised by a persisted-query miss that outlasted its retries,
    /// which one out-of-step edge node can produce. A later working reply from the bundled
    /// hash must lower it, or the recovery scan keeps reopening Safari for a healthy query.
    func testWorkingBundledReplyClearsTheRecoveryAlarm() async throws {
        let suiteName = "com.swiftminer.tests.query-hash-recovery.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = TwitchQueryHashStore(defaults: defaults)
        store.recordRecoveryNeeded(for: .viewerDropsDashboard)

        let client = TwitchAPIClient(
            authService: authService,
            clientId: "test_client",
            session: mockSession,
            queryHashStore: store,
            persistsCampaignCaches: false
        )
        MockURLProtocol.requestHandler = { request in
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil
            )!
            if request.url?.path == "/integrity" {
                return (response, Data(#"{"token":"test","expiration":4102444800000}"#.utf8))
            }
            return (response, Data(#"{"data":{"currentUser":{"dropCampaigns":[]}}}"#.utf8))
        }

        _ = try await client.fetchDropCampaigns()

        XCTAssertTrue(store.queriesNeedingRecovery().isEmpty)
    }

    func testRejectedRuntimeQueryHashFallsBackToBundledValue() async throws {
        let suiteName = "com.swiftminer.tests.query-hash-fallback.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = TwitchQueryHashStore(defaults: defaults)
        let candidate = String(repeating: "b", count: 64)
        XCTAssertTrue(store.submitCandidate(candidate, for: .viewerDropsDashboard))
        let attemptedHashes = StringRequestRecorder()
        let immediateClock = RuntimeClock(
            nowNanoseconds: { 0 },
            sleepNanoseconds: { _ in }
        )

        let client = TwitchAPIClient(
            authService: authService,
            clientId: "test_client",
            session: mockSession,
            runtimeClock: immediateClock,
            retryJitterFactor: { 1 },
            queryHashStore: store,
            persistsCampaignCaches: false
        )
        MockURLProtocol.requestHandler = { request in
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil
            )!
            if request.url?.path == "/integrity" {
                return (response, Data(#"{"token":"test","expiration":4102444800000}"#.utf8))
            }
            let body = try XCTUnwrap(request.httpBody)
            let json = try XCTUnwrap(
                JSONSerialization.jsonObject(with: body) as? [String: Any]
            )
            let extensions = try XCTUnwrap(json["extensions"] as? [String: Any])
            let persisted = try XCTUnwrap(extensions["persistedQuery"] as? [String: Any])
            let hash = try XCTUnwrap(persisted["sha256Hash"] as? String)
            attemptedHashes.append(hash)
            if hash == candidate {
                return (response, Data(#"{"errors":[{"message":"PersistedQueryNotFound"}]}"#.utf8))
            }
            return (response, Data(#"{"data":{"currentUser":{"dropCampaigns":[]}}}"#.utf8))
        }

        _ = try await client.fetchDropCampaigns()

        XCTAssertEqual(attemptedHashes.recordedValues.last, GQLHashes.viewerDropsDashboard)
        XCTAssertNil(store.candidate(for: .viewerDropsDashboard))
        XCTAssertNil(store.override(for: .viewerDropsDashboard))
        XCTAssertNotNil(store.date(for: .rejected, query: .viewerDropsDashboard))
    }

    func testNewerCandidateSurvivesWhileInFlightCandidateFallsBack() async throws {
        let suiteName = "com.swiftminer.tests.query-hash-race.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = TwitchQueryHashStore(defaults: defaults)
        let firstCandidate = String(repeating: "c", count: 64)
        let newerCandidate = String(repeating: "d", count: 64)
        XCTAssertTrue(store.submitCandidate(firstCandidate, for: .viewerDropsDashboard))
        let attemptedHashes = StringRequestRecorder()
        let immediateClock = RuntimeClock(
            nowNanoseconds: { 0 },
            sleepNanoseconds: { _ in }
        )

        let client = TwitchAPIClient(
            authService: authService,
            clientId: "test_client",
            session: mockSession,
            runtimeClock: immediateClock,
            retryJitterFactor: { 1 },
            queryHashStore: store,
            persistsCampaignCaches: false
        )
        MockURLProtocol.requestHandler = { request in
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil
            )!
            if request.url?.path == "/integrity" {
                return (response, Data(#"{"token":"test","expiration":4102444800000}"#.utf8))
            }
            let body = try XCTUnwrap(request.httpBody)
            let json = try XCTUnwrap(
                JSONSerialization.jsonObject(with: body) as? [String: Any]
            )
            let extensions = try XCTUnwrap(json["extensions"] as? [String: Any])
            let persisted = try XCTUnwrap(extensions["persistedQuery"] as? [String: Any])
            let hash = try XCTUnwrap(persisted["sha256Hash"] as? String)
            attemptedHashes.append(hash)
            if hash == firstCandidate {
                XCTAssertTrue(store.submitCandidate(newerCandidate, for: .viewerDropsDashboard))
                return (response, Data(#"{"errors":[{"message":"PersistedQueryNotFound"}]}"#.utf8))
            }
            return (response, Data(#"{"data":{"currentUser":{"dropCampaigns":[]}}}"#.utf8))
        }

        _ = try await client.fetchDropCampaigns()

        XCTAssertEqual(attemptedHashes.recordedValues.last, GQLHashes.viewerDropsDashboard)
        XCTAssertEqual(store.candidate(for: .viewerDropsDashboard), newerCandidate)
    }

    func testMissingInventoryShapeIsFlaggedAsTwitchCompatibilityIssue() async throws {
        MockURLProtocol.stubResponseData = #"{"data":{"currentUser":{}}}"#.data(using: .utf8)

        do {
            _ = try await apiClient.fetchInventory()
            XCTFail("A changed inventory response must not look like an empty inventory")
        } catch let error as TwitchMinerError {
            guard case .twitchAPICompatibility(let operation, _) = error else {
                return XCTFail("Expected a compatibility issue, got \(error)")
            }
            XCTAssertEqual(operation, "Inventory")
        }
    }

    func testInventoryFetchReportsCacheAndForcedRefreshNeverMasqueradesAsFresh() async throws {
        let accountId = "inventory-source-\(UUID().uuidString)"
        let snapshot = InventorySnapshot(
            accountId: accountId,
            benefitIDs: ["benefit"],
            progress: [],
            lastUpdated: Date()
        )
        InventoryDiskCache.save(snapshot)
        defer { InventoryDiskCache.clear(accountId: accountId) }

        let service = InventoryService(apiClient: apiClient)
        await service.setAccountId(accountId)
        MockURLProtocol.stubError = URLError(.notConnectedToInternet)

        let cached = try await service.fetchInventoryResult()
        XCTAssertEqual(cached.source, .cache)
        XCTAssertFalse(cached.isAuthoritative)

        do {
            _ = try await service.fetchInventoryResult(forceRefresh: true)
            XCTFail("A forced refresh must not return the cached snapshot after a network failure")
        } catch {
            XCTAssertFalse(error.localizedDescription.isEmpty)
        }
    }

    func testRepeatedBenefitAwardIsPersistedBeforePeriodicSave() async throws {
        let accountId = "inventory-repeat-award-\(UUID().uuidString)"
        let oldAward = Date(timeIntervalSince1970: 1_700_000_000)
        let newAward = oldAward.addingTimeInterval(86_400)
        InventoryDiskCache.save(InventorySnapshot(
            accountId: accountId,
            benefitIDs: ["daily-reward"],
            benefitAwardedAt: ["daily-reward": oldAward],
            progress: []
        ))
        defer { InventoryDiskCache.clear(accountId: accountId) }

        let service = InventoryService(apiClient: apiClient)
        await service.setAccountId(accountId)
        MockURLProtocol.requestHandler = { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if request.url?.path == "/integrity" {
                return (response, Data(#"{"token":"integrity","expiration":4102444800000}"#.utf8))
            }
            return (response, Data(#"{"data":{"currentUser":{"inventory":{"gameEventDrops":[{"id":"daily-reward","name":"Daily reward","lastAwardedAt":"2023-11-15T22:13:20Z"}],"dropCampaignsInProgress":[]}}}}"#.utf8))
        }

        let fetched = try await service.fetchInventory(forceRefresh: true)
        XCTAssertEqual(fetched.benefitAwardedAt["daily-reward"], newAward)

        // A new service models relaunch before the thirty-minute periodic save.
        let relaunched = InventoryService(apiClient: apiClient)
        await relaunched.setAccountId(accountId)
        let restored = await relaunched.currentSnapshot()
        XCTAssertEqual(restored?.benefitIDs, fetched.benefitIDs)
        XCTAssertEqual(restored?.benefitAwardedAt["daily-reward"], newAward)
    }

    func testClearingInventoryDiscardsResponseAlreadyInFlight() async throws {
        let accountId = "inventory-clear-\(UUID().uuidString)"
        defer { InventoryDiskCache.clear(accountId: accountId) }
        let service = InventoryService(apiClient: apiClient)
        await service.setAccountId(accountId)
        let started = expectation(description: "Inventory request started")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        MockURLProtocol.requestHandler = { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if request.url?.path == "/integrity" {
                return (response, Data(#"{"token":"integrity","expiration":4102444800000}"#.utf8))
            }
            started.fulfill()
            guard release.wait(timeout: .now() + 5) == .success else { throw URLError(.timedOut) }
            return (response, Data(#"{"data":{"currentUser":{"inventory":{"gameEventDrops":[{"id":"old-reward"}],"dropCampaignsInProgress":[]}}}}"#.utf8))
        }

        let refresh = Task { try await service.fetchInventory(forceRefresh: true) }
        await fulfillment(of: [started], timeout: 3)
        await service.clearCache()
        release.signal()
        do {
            _ = try await refresh.value
            XCTFail("A cleared inventory must reject the old response")
        } catch is CancellationError {
            // The response belongs to the cache generation that was cleared.
        }
        let current = await service.currentSnapshot()
        XCTAssertNil(current)
        XCTAssertNil(InventoryDiskCache.load(accountId: accountId))
    }

    func testChangingInventoryAccountDiscardsPreviousAccountsResponse() async throws {
        let oldAccountId = "inventory-old-\(UUID().uuidString)"
        let newAccountId = "inventory-new-\(UUID().uuidString)"
        defer {
            InventoryDiskCache.clear(accountId: oldAccountId)
            InventoryDiskCache.clear(accountId: newAccountId)
        }
        InventoryDiskCache.save(InventorySnapshot(accountId: newAccountId, benefitIDs: ["new-reward"], progress: []))
        let service = InventoryService(apiClient: apiClient)
        await service.setAccountId(oldAccountId)
        let started = expectation(description: "Old account's inventory request started")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        MockURLProtocol.requestHandler = { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if request.url?.path == "/integrity" {
                return (response, Data(#"{"token":"integrity","expiration":4102444800000}"#.utf8))
            }
            started.fulfill()
            guard release.wait(timeout: .now() + 5) == .success else { throw URLError(.timedOut) }
            return (response, Data(#"{"data":{"currentUser":{"inventory":{"gameEventDrops":[{"id":"old-reward"}],"dropCampaignsInProgress":[]}}}}"#.utf8))
        }

        let refresh = Task { try await service.fetchInventoryResult() }
        await fulfillment(of: [started], timeout: 3)
        await service.setAccountId(newAccountId)
        release.signal()
        do {
            _ = try await refresh.value
            XCTFail("The old request must not return either account's inventory after switching")
        } catch is CancellationError {}
        let current = await service.currentSnapshot()
        XCTAssertEqual(current?.accountId, newAccountId)
        XCTAssertEqual(current?.benefitIDs, ["new-reward"])
        XCTAssertNil(InventoryDiskCache.load(accountId: oldAccountId))
    }

    func testClearingCampaignHistoryDiscardsRefreshAlreadyInFlight() async throws {
        let accountId = "campaign-clear-\(UUID().uuidString)"
        defer {
            InventoryDiskCache.clear(accountId: accountId)
            CampaignDiskCache.clear(accountId: accountId)
        }
        let inventory = InventoryService(apiClient: apiClient)
        await inventory.setAccountId(accountId)
        let service = CampaignDataService(apiClient: apiClient, inventoryService: inventory, accountId: accountId)
        let started = expectation(description: "Dashboard request started")
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        MockURLProtocol.requestHandler = { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if request.url?.path == "/integrity" {
                return (response, Data(#"{"token":"integrity","expiration":4102444800000}"#.utf8))
            }
            let body = try JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any]
            if body?["operationName"] as? String == "Inventory" {
                return (response, Data(#"{"data":{"currentUser":{"inventory":{"gameEventDrops":[],"dropCampaignsInProgress":[]}}}}"#.utf8))
            }
            started.fulfill()
            guard release.wait(timeout: .now() + 5) == .success else { throw URLError(.timedOut) }
            return (response, Data(#"{"data":{"currentUser":{"dropCampaigns":[{"id":"old-campaign","name":"Old campaign","status":"UPCOMING","startAt":"2099-11-14T00:00:00Z","endAt":"2099-11-15T00:00:00Z"}]}}}"#.utf8))
        }

        let refresh = Task { await service.refresh() }
        await fulfillment(of: [started], timeout: 3)
        await service.clearCache()
        release.signal()
        await refresh.value
        let current = await service.allCampaigns()
        XCTAssertTrue(current.isEmpty)
        XCTAssertNil(CampaignDiskCache.loadWithMetadata(accountId: accountId).savedAt)

        // A deliberate refresh after clearing is still allowed to populate new history.
        release.signal()
        MockURLProtocol.requestHandler = { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data(#"{"data":{"currentUser":{"inventory":{"gameEventDrops":[],"dropCampaignsInProgress":[]},"dropCampaigns":[]}}}"#.utf8))
        }
        await service.refresh()
        XCTAssertNotNil(CampaignDiskCache.loadWithMetadata(accountId: accountId).savedAt)
    }

    func testInventoryNormalReadLabelsExpiredOfflineFallbackAsStale() async throws {
        let accountId = "inventory-stale-\(UUID().uuidString)"
        let snapshot = InventorySnapshot(
            accountId: accountId,
            benefitIDs: [],
            progress: [],
            lastUpdated: Date().addingTimeInterval(-600)
        )
        InventoryDiskCache.save(snapshot)
        defer { InventoryDiskCache.clear(accountId: accountId) }

        let service = InventoryService(apiClient: apiClient)
        await service.setAccountId(accountId)
        MockURLProtocol.stubError = URLError(.notConnectedToInternet)

        let result = try await service.fetchInventoryResult()
        XCTAssertEqual(result.source, .staleCacheFallback)
        XCTAssertFalse(result.isAuthoritative)
    }
    
    func testGetCurrentUser() async throws {
        let jsonString = """
        {
            "data": [
                {
                    "id": "12345",
                    "login": "testuser",
                    "display_name": "TestUser",
                    "type": "",
                    "broadcaster_type": "",
                    "description": "Test bio",
                    "profile_image_url": "https://example.com/img.png",
                    "offline_image_url": "https://example.com/offline.png",
                    "view_count": 100,
                    "created_at": "2020-01-01T00:00:00Z"
                }
            ]
        }
        """
        MockURLProtocol.stubResponseData = jsonString.data(using: .utf8)
        
        let user = try await apiClient.getCurrentUser()
        
        XCTAssertEqual(user.id, "12345")
        XCTAssertEqual(user.login, "testuser")
        XCTAssertEqual(MockURLProtocol.lastRequest?.url?.path, "/helix/users")
    }

    func testPublicProfileImageLookupSendsNoCredentials() async throws {
        await apiClient.updateAccessToken("secret-token")
        MockURLProtocol.stubResponseData = Data("""
        {"data":{"user":{"id":"12345","profileImageURL":"https://static-cdn.jtvnw.net/jtv_user_pictures/abc-profile_image-300x300.png"}}}
        """.utf8)

        let url = try await apiClient.getPublicProfileImageURL(userId: "12345")

        XCTAssertEqual(
            url?.absoluteString,
            "https://static-cdn.jtvnw.net/jtv_user_pictures/abc-profile_image-300x300.png"
        )
        let request = try XCTUnwrap(MockURLProtocol.lastRequest)
        XCTAssertEqual(request.url?.host, "gql.twitch.tv")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertNil(request.value(forHTTPHeaderField: "Client-Integrity"))
        let body = try XCTUnwrap(request.httpBody.flatMap {
            try JSONSerialization.jsonObject(with: $0) as? [String: Any]
        })
        XCTAssertEqual((body["variables"] as? [String: Any])?["id"] as? String, "12345")
    }

    func testPublicProfileImageLookupReturnsNilForUnknownUser() async throws {
        MockURLProtocol.stubResponseData = Data(#"{"data":{"user":null}}"#.utf8)

        let url = try await apiClient.getPublicProfileImageURL(userId: "999")

        XCTAssertNil(url)
    }

    func testFollowedChannelRankingUsesOnePaginatedLookup() async throws {
        let requestedPaths = StringRequestRecorder()
        MockURLProtocol.requestHandler = { request in
            requestedPaths.append(request.url?.path ?? "")
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: nil
            )!
            let json = """
            {
              "data": [
                {
                  "broadcaster_id": "followed",
                  "broadcaster_login": "followed_streamer",
                  "broadcaster_name": "Followed Streamer"
                }
              ],
              "pagination": {}
            }
            """
            return (response, Data(json.utf8))
        }

        let relationships = await apiClient.getChannelRelationships(
            userId: "viewer",
            broadcasterIds: ["followed", "not-followed"]
        )

        XCTAssertEqual(relationships["followed"], ChannelRelationship(isFollowed: true))
        XCTAssertEqual(relationships["not-followed"], ChannelRelationship())
        XCTAssertEqual(requestedPaths.recordedValues, ["/helix/channels/followed"])
    }

    func testChangedAccessTokenRetriesFollowLookupRejectedByPreviousToken() async throws {
        let requestedPaths = StringRequestRecorder()
        MockURLProtocol.requestHandler = { request in
            requestedPaths.append(request.url?.path ?? "")
            let attempt = requestedPaths.recordedValues.count
            let status = attempt == 1 ? 403 : 200
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: status,
                httpVersion: nil,
                headerFields: nil
            )!
            let body = attempt == 1
                ? #"{"message":"Forbidden"}"#
                : #"{"data":[{"broadcaster_id":"followed","broadcaster_login":"followed_streamer","broadcaster_name":"Followed Streamer"}],"pagination":{}}"#
            return (response, Data(body.utf8))
        }

        await apiClient.updateAccessToken("old-token")
        let rejected = await apiClient.getChannelRelationships(
            userId: "viewer",
            broadcasterIds: ["followed"]
        )
        XCTAssertTrue(rejected.isEmpty)

        // Reusing the same token stays suppressed so channel selection cannot hammer a
        // permanently unsupported endpoint.
        await apiClient.updateAccessToken("old-token")
        let stillSuppressed = await apiClient.getChannelRelationships(
            userId: "viewer",
            broadcasterIds: ["followed"]
        )
        XCTAssertTrue(stillSuppressed.isEmpty)
        XCTAssertEqual(requestedPaths.recordedValues.count, 1)

        await apiClient.updateAccessToken("new-token")
        let recovered = await apiClient.getChannelRelationships(
            userId: "viewer",
            broadcasterIds: ["followed"]
        )

        XCTAssertEqual(recovered["followed"], ChannelRelationship(isFollowed: true))
        XCTAssertEqual(requestedPaths.recordedValues, ["/helix/channels/followed", "/helix/channels/followed"])
    }

    /// An account signed in while the preference was off never received `user:read:follows`.
    /// Asking anyway earns a 401, which is indistinguishable from an expired token, so the
    /// client forces a refresh and is refused again — once per launch, per account, forever.
    /// The grant is knowable without asking Twitch, so nothing should go out.
    func testFollowLookupIsSkippedWhenTheAccountNeverGrantedTheScope() async throws {
        let requestedPaths = StringRequestRecorder()
        MockURLProtocol.requestHandler = { request in
            requestedPaths.append(request.url?.path ?? "")
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil
            )!
            return (response, Data(#"{"message":"Unauthorized"}"#.utf8))
        }

        await authService.setCurrentAccount(
            makeAccount(scopes: ["user:read:email"])
        )

        let relationships = await apiClient.getChannelRelationships(
            userId: "viewer",
            broadcasterIds: ["followed"]
        )

        XCTAssertTrue(relationships.isEmpty)
        XCTAssertEqual(requestedPaths.recordedValues, [], "A scope the account never granted must not cost a request or a token refresh")

        // The user turned the preference on, so they are entitled to know it is inert and why.
        let notice = await apiClient.drainFollowLookupNotice(userId: "viewer")
        guard case .unavailableForSession(let reason) = notice else {
            return XCTFail("Expected the preference to be reported inert for this session, got \(String(describing: notice))")
        }
        XCTAssertTrue(reason.contains(TwitchAuthService.followedChannelsScope), "The reason should name the missing permission, got: \(reason)")
        // No request went out, so the report must not claim Twitch rejected the token.
        let degradation = await apiClient.followLookupDegradation(userId: "viewer")
        XCTAssertEqual(degradation, .missingFollowScope)
        XCTAssertTrue(degradation?.summary.contains(TwitchAuthService.followedChannelsScope) == true)
        XCTAssertFalse(degradation?.summary.contains("rejects") == true)
    }

    func testFollowLookupProceedsWhenTheAccountGrantedTheScope() async throws {
        let requestedPaths = StringRequestRecorder()
        MockURLProtocol.requestHandler = { request in
            requestedPaths.append(request.url?.path ?? "")
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil
            )!
            let body = #"{"data":[{"broadcaster_id":"followed","broadcaster_login":"followed_streamer","broadcaster_name":"Followed Streamer"}],"pagination":{}}"#
            return (response, Data(body.utf8))
        }

        await authService.setCurrentAccount(
            makeAccount(scopes: ["user:read:email", TwitchAuthService.followedChannelsScope])
        )

        let relationships = await apiClient.getChannelRelationships(
            userId: "viewer",
            broadcasterIds: ["followed", "not-followed"]
        )

        XCTAssertEqual(relationships["followed"], ChannelRelationship(isFollowed: true))
        XCTAssertEqual(relationships["not-followed"], ChannelRelationship())
        XCTAssertEqual(requestedPaths.recordedValues, ["/helix/channels/followed"])
        let degradation = await apiClient.followLookupDegradation(userId: "viewer")
        XCTAssertNil(degradation)
    }

    /// The scope check is only meaningful for the account it was read from. Asked about a
    /// different user, the client must fall back to asking Twitch rather than letting one
    /// account's grant decide another's.
    func testFollowLookupForADifferentUserIgnoresTheBoundAccountsScopes() async throws {
        let requestedPaths = StringRequestRecorder()
        MockURLProtocol.requestHandler = { request in
            requestedPaths.append(request.url?.path ?? "")
            let response = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil
            )!
            let body = #"{"data":[{"broadcaster_id":"followed","broadcaster_login":"followed_streamer","broadcaster_name":"Followed Streamer"}],"pagination":{}}"#
            return (response, Data(body.utf8))
        }

        // Bound to an account with no follow grant, but asked about somebody else.
        await authService.setCurrentAccount(
            makeAccount(id: "someone-else", scopes: ["user:read:email"])
        )

        let relationships = await apiClient.getChannelRelationships(
            userId: "viewer",
            broadcasterIds: ["followed"]
        )

        XCTAssertEqual(relationships["followed"], ChannelRelationship(isFollowed: true))
        XCTAssertEqual(requestedPaths.recordedValues, ["/helix/channels/followed"])
    }

    func testGetChannelByLoginResolvesNumericId() async throws {
        let jsonString = """
        {
            "data": [
                {
                    "id": "98765",
                    "login": "dropstreamer",
                    "display_name": "DropStreamer",
                    "type": "",
                    "broadcaster_type": "",
                    "description": "",
                    "profile_image_url": "https://example.com/img.png",
                    "offline_image_url": "",
                    "view_count": 100,
                    "created_at": "2020-01-01T00:00:00Z"
                }
            ]
        }
        """
        MockURLProtocol.stubResponseData = jsonString.data(using: .utf8)

        let channel = try await apiClient.getChannel(login: "DropStreamer")

        XCTAssertEqual(channel.id, "98765")
        XCTAssertEqual(channel.login, "dropstreamer")
        XCTAssertEqual(channel.displayName, "DropStreamer")
        XCTAssertEqual(MockURLProtocol.lastRequest?.url?.path, "/helix/users")
        XCTAssertEqual(MockURLProtocol.lastRequest?.url?.query, "login=dropstreamer")
    }
    
    func testGetGameSlug() async throws {
        let jsonString = """
        {
            "data": {
                "game": {
                    "name": "fortnite"
                }
            }
        }
        """
        MockURLProtocol.stubResponseData = jsonString.data(using: .utf8)
        
        let slug = try await apiClient.getGameSlug(name: "Fortnite")
        
        XCTAssertEqual(slug, "fortnite")
        
        let lastRequest = MockURLProtocol.lastRequest
        XCTAssertNotNil(lastRequest)
        
        let bodyData = lastRequest?.httpBody
        XCTAssertNotNil(bodyData)
        
        if let bodyData = bodyData,
           let json = try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any],
           let variables = json["variables"] as? [String: Any] {
            XCTAssertEqual(variables["name"] as? String, "Fortnite")
        }
    }

    func testGetGameSlugUsesCanonicalSlugFromCurrentDirectoryResponse() async throws {
        // Twitch's display name derives to "overwatch", but its live directory is
        // "overwatch-2". The slug must also win when a name field is present.
        MockURLProtocol.stubResponseData = Data(
            #"{"data":{"game":{"id":"515025","slug":"overwatch-2","name":"Overwatch","__typename":"Game"}}}"#.utf8
        )

        let slug = try await apiClient.getGameSlug(name: "Overwatch")

        XCTAssertEqual(slug, "overwatch-2")
    }

    func testFindLiveChannelsUsesCanonicalCategorySearchWhenDropsNameDiffersFromDirectoryName() async throws {
        let redirectNames = StringRequestRecorder()
        let directorySlugs = StringRequestRecorder()
        MockURLProtocol.requestHandler = { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: nil
            )!

            if request.url?.path == "/integrity" {
                return (response, #"{"token":"integrity-token","expiration":4102444800000}"#.data(using: .utf8)!)
            }

            if request.url?.path == "/helix/search/categories" {
                let payload = """
                {
                  "data": [
                    {
                      "id": "460630",
                      "name": "Tom Clancy's Rainbow Six Siege",
                      "box_art_url": "https://example.com/{width}x{height}.jpg"
                    }
                  ]
                }
                """
                return (response, payload.data(using: .utf8)!)
            }

            let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any]
            let operationName = body?["operationName"] as? String
            let variables = body?["variables"] as? [String: Any]

            switch operationName {
            case "DirectoryGameRedirect":
                let requestedName = variables?["name"] as? String ?? ""
                redirectNames.append(requestedName)
                let payload: String
                if requestedName == "Tom Clancy's Rainbow Six Siege" {
                    payload = #"{"data":{"game":{"name":"tom-clancys-rainbow-six-siege"}}}"#
                } else {
                    payload = #"{"data":{"game":{"name":"rainbow-six-siege"}}}"#
                }
                return (response, payload.data(using: .utf8)!)

            case "DirectoryPage_Game":
                let slug = variables?["slug"] as? String ?? ""
                directorySlugs.append(slug)
                let gameId = slug == "tom-clancys-rainbow-six-siege" ? "460630" : "wrong-game"
                let payload = """
                {
                  "data": {
                    "game": {
                      "id": "\(gameId)",
                      "displayName": "Tom Clancy's Rainbow Six Siege",
                      "streams": {
                        "edges": [
                          {
                            "node": {
                              "viewersCount": 1234,
                              "game": {
                                "id": "\(gameId)",
                                "displayName": "Tom Clancy's Rainbow Six Siege"
                              },
                              "broadcaster": {
                                "id": "channel-1",
                                "login": "r6streamer",
                                "displayName": "R6Streamer"
                              }
                            }
                          }
                        ]
                      }
                    }
                  }
                }
                """
                return (response, payload.data(using: .utf8)!)

            default:
                return (response, #"{"data":{}}"#.data(using: .utf8)!)
            }
        }

        let dropsService = DropsService(apiClient: apiClient)
        let channels = try await dropsService.findLiveChannels(
            forGame: Game(id: "460630", name: "Rainbow Six Siege")
        )

        XCTAssertEqual(channels.map(\.login), ["r6streamer"])
        XCTAssertEqual(redirectNames.recordedValues, ["Rainbow Six Siege", "Tom Clancy's Rainbow Six Siege"])
        XCTAssertEqual(directorySlugs.recordedValues, ["rainbow-six-siege", "tom-clancys-rainbow-six-siege"])
    }

    func testFetchDropCampaignsKeepsConnectionStateFromDetails() async throws {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let startAt = formatter.string(from: Date().addingTimeInterval(-3600))
        let endAt = formatter.string(from: Date().addingTimeInterval(3600))
        let boxArtURL = "https://example.com/the-finals-box.png"

        MockURLProtocol.requestHandler = { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: nil
            )!

            if request.url?.path == "/integrity" {
                return (response, #"{"token":"integrity-token","expiration":4102444800000}"#.data(using: .utf8)!)
            }

            let bodyData = request.httpBody ?? Data()
            let body = (try? JSONSerialization.jsonObject(with: bodyData)) as? [String: Any]
            let operationName = body?["operationName"] as? String

            switch operationName {
            case "ViewerDropsDashboard":
                let json = """
                {
                  "data": {
                    "currentUser": {
                      "dropCampaigns": [
                        {
                          "id": "finals-respec",
                          "name": "RESPEC ORDER DROPS",
                          "status": "ACTIVE",
                          "startAt": "\(startAt)",
                          "endAt": "\(endAt)",
                          "self": { "isAccountConnected": false },
                          "game": {
                            "id": "1910103699",
                            "displayName": "THE FINALS",
                            "boxArtURL": "\(boxArtURL)"
                          }
                        }
                      ]
                    }
                  }
                }
                """
                return (response, json.data(using: .utf8)!)

            case "DropCampaignDetails":
                let json = """
                {
                  "data": {
                    "user": {
                      "dropCampaign": {
                        "id": "finals-respec",
                        "name": "RESPEC ORDER DROPS",
                        "status": "ACTIVE",
                        "startAt": "\(startAt)",
                        "endAt": "\(endAt)",
                        "self": { "isAccountConnected": true },
                        "allow": { "isEnabled": false, "channels": null },
                        "game": {
                          "id": "1910103699",
                          "displayName": "THE FINALS"
                        },
                        "timeBasedDrops": [
                          {
                            "id": "tangerine-spear",
                            "name": "Tangerine Spear",
                            "requiredMinutesWatched": 60,
                            "benefitEdges": [
                              {
                                "benefit": {
                                  "id": "benefit-spear",
                                  "name": "Tangerine Spear",
                                  "imageAssetURL": "https://example.com/spear.png",
                                  "distributionType": "DIRECT_ENTITLEMENT"
                                }
                              }
                            ],
                            "self": {
                              "currentMinutesWatched": 0,
                              "isClaimed": false,
                              "dropInstanceID": "instance-spear"
                            }
                          }
                        ]
                      }
                    }
                  }
                }
                """
                return (response, json.data(using: .utf8)!)

            default:
                return (response, #"{"data":{}}"#.data(using: .utf8)!)
            }
        }

        await apiClient.setUserLogin("ruffcrumble")
        let campaigns = try await apiClient.fetchDropCampaigns()

        XCTAssertEqual(campaigns.count, 1)
        let campaign = try XCTUnwrap(campaigns.first)
        XCTAssertEqual(campaign.name, "RESPEC ORDER DROPS")
        XCTAssertEqual(campaign.game.name, "THE FINALS")
        XCTAssertEqual(campaign.game.boxArtURL?.absoluteString, boxArtURL)
        XCTAssertTrue(campaign.isAccountConnected)
        XCTAssertFalse(campaign.allowIsEnabled ?? true)
        XCTAssertTrue(campaign.hasDropsEnabled)
        XCTAssertTrue(campaign.channels.isEmpty)
        XCTAssertEqual(campaign.drops.map(\.name), ["Tangerine Spear"])
        XCTAssertTrue(campaign.isMiningEligible)
    }

    func testDegradedConnectedDetailsAreReconciledBeforeSharedAndAccountCaches() async throws {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let startDate = Date().addingTimeInterval(-3600)
        let endDate = Date().addingTimeInterval(3600)
        let startAt = formatter.string(from: startDate)
        let endAt = formatter.string(from: endDate)
        let campaignId = "reconciled-cache-\(UUID().uuidString)"
        let operations = StringRequestRecorder()

        MockURLProtocol.requestHandler = { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: nil
            )!

            if request.url?.path == "/integrity" {
                return (response, #"{"token":"integrity-token","expiration":4102444800000}"#.data(using: .utf8)!)
            }

            let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any]
            let operationName = body?["operationName"] as? String ?? ""
            operations.append(operationName)

            switch operationName {
            case "ViewerDropsDashboard":
                let json = """
                {
                  "data": {
                    "currentUser": {
                      "dropCampaigns": [{
                        "id": "\(campaignId)",
                        "name": "Reconciled Cache Campaign",
                        "status": "ACTIVE",
                        "startAt": "\(startAt)",
                        "endAt": "\(endAt)",
                        "self": { "isAccountConnected": true },
                        "game": { "id": "game", "displayName": "Apex Legends" }
                      }]
                    }
                  }
                }
                """
                return (response, json.data(using: .utf8)!)

            case "DropCampaignDetails":
                let json = """
                {
                  "data": {
                    "user": {
                      "dropCampaign": {
                        "id": "\(campaignId)",
                        "name": "Reconciled Cache Campaign",
                        "status": "ACTIVE",
                        "startAt": "\(startAt)",
                        "endAt": "\(endAt)",
                        "self": { "isAccountConnected": true },
                        "allow": { "isEnabled": false, "channels": null },
                        "game": { "id": "game", "displayName": "Apex Legends" }
                      }
                    }
                  }
                }
                """
                return (response, json.data(using: .utf8)!)

            default:
                return (response, #"{"data":{}}"#.data(using: .utf8)!)
            }
        }

        let remembered = Campaign(
            id: campaignId,
            name: "Reconciled Cache Campaign",
            game: Game(id: "game", name: "Apex Legends"),
            startDate: startDate,
            endDate: endDate,
            drops: [Drop(id: "charm", name: "Sushi Nessie Gun Charm", requiredMinutes: 60)],
            isAccountConnected: true,
            allowIsEnabled: false
        )
        await apiClient.setUserLogin("cache-owner")
        _ = await apiClient.reconcilingCampaign(remembered)

        let ownerCampaigns = try await apiClient.fetchDropCampaigns()
        XCTAssertEqual(ownerCampaigns.first?.drops.map(\.id), ["charm"])

        let ownerCache = await apiClient.campaignDetailsByKey
        let ownerKey = TwitchAPIClient.cacheKey("campaign-details", "cache-owner", campaignId)
        XCTAssertEqual(ownerCache[ownerKey]?.campaign.drops.map(\.id), ["charm"])

        let secondClient = TwitchAPIClient(
            authService: authService,
            clientId: "test_client",
            session: mockSession,
            persistsCampaignCaches: false
        )
        await secondClient.setUserLogin("cache-reader")
        let readerCampaigns = try await secondClient.fetchDropCampaigns()

        XCTAssertEqual(readerCampaigns.first?.drops.map(\.id), ["charm"])
        XCTAssertEqual(
            operations.recordedValues.filter { $0 == "DropCampaignDetails" }.count,
            1,
            "the second account should receive the reconciled shared copy"
        )
    }

    func testFetchDropCampaignsParsesNameOnlyApprovedChannel() async throws {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let startAt = formatter.string(from: Date().addingTimeInterval(-3600))
        let endAt = formatter.string(from: Date().addingTimeInterval(3600))
        let campaignId = "cdl-day-4-\(UUID().uuidString)"

        MockURLProtocol.requestHandler = { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: nil
            )!

            if request.url?.path == "/integrity" {
                return (response, #"{"token":"integrity-token","expiration":4102444800000}"#.data(using: .utf8)!)
            }

            let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any]
            switch body?["operationName"] as? String {
            case "ViewerDropsDashboard":
                let json = """
                {
                  "data": {
                    "currentUser": {
                      "dropCampaigns": [
                        {
                          "id": "\(campaignId)",
                          "name": "CDL Championship - Day 4",
                          "status": "ACTIVE",
                          "startAt": "\(startAt)",
                          "endAt": "\(endAt)",
                          "self": { "isAccountConnected": true },
                          "game": {
                            "id": "2012789438",
                            "displayName": "Call of Duty: Black Ops 7"
                          }
                        }
                      ]
                    }
                  }
                }
                """
                return (response, json.data(using: .utf8)!)

            case "DropCampaignDetails":
                let json = """
                {
                  "data": {
                    "user": {
                      "dropCampaign": {
                        "id": "\(campaignId)",
                        "name": "CDL Championship - Day 4",
                        "status": "ACTIVE",
                        "startAt": "\(startAt)",
                        "endAt": "\(endAt)",
                        "self": { "isAccountConnected": true },
                        "allow": {
                          "isEnabled": true,
                          "channels": [
                            { "id": "1494318985", "name": "CallofDuty_Esports" }
                          ]
                        },
                        "game": {
                          "id": "2012789438",
                          "displayName": "Call of Duty: Black Ops 7"
                        },
                        "timeBasedDrops": [
                          {
                            "id": "cdl-drop",
                            "name": "30 Minute Drop",
                            "requiredMinutesWatched": 30,
                            "benefitEdges": [],
                            "self": {
                              "currentMinutesWatched": 0,
                              "isClaimed": false,
                              "dropInstanceID": "cdl-instance"
                            }
                          }
                        ]
                      }
                    }
                  }
                }
                """
                return (response, json.data(using: .utf8)!)

            default:
                return (response, #"{"data":{}}"#.data(using: .utf8)!)
            }
        }

        await apiClient.setUserLogin("cdlviewer")
        let campaigns = try await apiClient.fetchDropCampaigns()
        let campaign = try XCTUnwrap(campaigns.first)

        XCTAssertEqual(campaign.channels.count, 1)
        XCTAssertEqual(campaign.channels.first?.id, "1494318985")
        XCTAssertEqual(campaign.channels.first?.login, "CallofDuty_Esports")
        XCTAssertEqual(campaign.channels.first?.displayName, "CallofDuty_Esports")
        XCTAssertTrue(campaign.channels.first?.aclBased ?? false)
        XCTAssertTrue(campaign.hasKnownChannelRestrictions)
        XCTAssertFalse(campaign.hasUnresolvedChannelRestrictions)
    }

    /// An unlinked esports campaign cannot be mined on this account, so its ACL is cached for
    /// the long window instead of being refetched every twenty minutes — the 1.44.2 export
    /// traced most `DropCampaignDetails` traffic to exactly that. Linking it must still yield
    /// an entry held to the short restricted window rather than the unlinked-era copy.
    func testUnlinkedRestrictedCampaignUsesLongWindowUntilLinked() async throws {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let startAt = formatter.string(from: Date().addingTimeInterval(-3600))
        let endAt = formatter.string(from: Date().addingTimeInterval(6 * 3600))
        let campaignId = "unlinked-acl-\(UUID().uuidString)"
        let operations = StringRequestRecorder()
        let linkEvents = StringRequestRecorder()

        MockURLProtocol.requestHandler = { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: nil
            )!

            if request.url?.path == "/integrity" {
                return (response, #"{"token":"integrity-token","expiration":4102444800000}"#.data(using: .utf8)!)
            }

            let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any]
            let operationName = body?["operationName"] as? String ?? ""
            operations.append(operationName)
            let linked = !linkEvents.recordedValues.isEmpty

            switch operationName {
            case "ViewerDropsDashboard":
                let json = """
                {
                  "data": {
                    "currentUser": {
                      "dropCampaigns": [{
                        "id": "\(campaignId)",
                        "name": "PEC Fall Finals",
                        "status": "ACTIVE",
                        "startAt": "\(startAt)",
                        "endAt": "\(endAt)",
                        "self": { "isAccountConnected": \(linked) },
                        "game": { "id": "game", "displayName": "PUBG: BATTLEGROUNDS" }
                      }]
                    }
                  }
                }
                """
                return (response, json.data(using: .utf8)!)

            case "DropCampaignDetails":
                let json = """
                {
                  "data": {
                    "user": {
                      "dropCampaign": {
                        "id": "\(campaignId)",
                        "name": "PEC Fall Finals",
                        "status": "ACTIVE",
                        "startAt": "\(startAt)",
                        "endAt": "\(endAt)",
                        "self": { "isAccountConnected": \(linked) },
                        "allow": {
                          "isEnabled": true,
                          "channels": [{ "id": "1", "name": "PUBG_Esports" }]
                        },
                        "game": { "id": "game", "displayName": "PUBG: BATTLEGROUNDS" },
                        "timeBasedDrops": [{
                          "id": "spray",
                          "name": "RIP YOU (Spray)",
                          "requiredMinutesWatched": 60,
                          "benefitEdges": []
                        }]
                      }
                    }
                  }
                }
                """
                return (response, json.data(using: .utf8)!)

            default:
                return (response, #"{"data":{}}"#.data(using: .utf8)!)
            }
        }

        let login = "unlinked-acl-viewer"
        let key = TwitchAPIClient.cacheKey("campaign-details", login, campaignId)
        await apiClient.setUserLogin(login)

        _ = try await apiClient.fetchDropCampaigns()
        let unlinkedEntryCache = await apiClient.campaignDetailsByKey
        let unlinkedEntry = try XCTUnwrap(unlinkedEntryCache[key])
        XCTAssertFalse(unlinkedEntry.campaign.isAccountConnected)
        XCTAssertTrue(unlinkedEntry.campaign.hasChannelRestrictions)
        XCTAssertGreaterThan(
            unlinkedEntry.expiresAt.timeIntervalSinceNow,
            60 * 60,
            "an ACL this account cannot mine from should not be refetched every twenty minutes"
        )

        _ = try await apiClient.fetchDropCampaigns()
        XCTAssertEqual(operations.recordedValues.filter { $0 == "DropCampaignDetails" }.count, 1)

        linkEvents.append("linked")
        let linkedCampaigns = try await apiClient.fetchDropCampaigns()
        XCTAssertEqual(linkedCampaigns.first?.isAccountConnected, true)
        XCTAssertEqual(linkedCampaigns.first?.channels.map(\.login), ["PUBG_Esports"])
        let linkedEntryCache = await apiClient.campaignDetailsByKey
        let linkedEntry = try XCTUnwrap(linkedEntryCache[key])
        XCTAssertTrue(linkedEntry.campaign.isAccountConnected)
        XCTAssertLessThanOrEqual(
            linkedEntry.expiresAt.timeIntervalSinceNow,
            20 * 60,
            "once linked, the ACL answers to the restricted window again"
        )
    }

    func testCampaignServiceInventoryFillsMissingApprovedChannels() {
        let now = Date()
        let game = Game(id: "2012789438", name: "Call of Duty: Black Ops 7")
        let dashboard = Campaign(
            id: "cdl-day-4",
            name: "CDL Championship - Day 4",
            game: game,
            status: .active,
            startDate: now.addingTimeInterval(-3600),
            endDate: now.addingTimeInterval(3600),
            drops: [Drop(id: "drop", name: "30 Minute Drop", requiredMinutes: 30)],
            channels: [],
            isAccountConnected: false,
            allowIsEnabled: true
        )
        let inventory = Campaign(
            id: dashboard.id,
            name: dashboard.name,
            game: game,
            status: .active,
            startDate: dashboard.startDate,
            endDate: dashboard.endDate,
            drops: dashboard.drops,
            channels: [
                Channel(
                    id: "1494318985",
                    login: "CallofDuty_Esports",
                    displayName: "CallofDuty_Esports",
                    aclBased: true
                )
            ],
            isAccountConnected: true,
            allowIsEnabled: true
        )

        let merged = CampaignService.mergeDashboardCampaign(dashboard, withInventory: inventory)

        XCTAssertEqual(merged.channels.map(\.login), ["CallofDuty_Esports"])
        XCTAssertTrue(merged.isAccountConnected)
        XCTAssertTrue(merged.hasKnownChannelRestrictions)
    }

    func testFetchDropCampaignsReusesRecentCampaignDetails() async throws {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let startAt = formatter.string(from: Date().addingTimeInterval(-3600))
        let endAt = formatter.string(from: Date().addingTimeInterval(3600))
        let operations = StringRequestRecorder()

        MockURLProtocol.requestHandler = { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: nil
            )!

            if request.url?.path == "/integrity" {
                return (response, #"{"token":"integrity-token","expiration":4102444800000}"#.data(using: .utf8)!)
            }

            let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any]
            let operationName = body?["operationName"] as? String ?? ""
            operations.append(operationName)

            switch operationName {
            case "ViewerDropsDashboard":
                let json = """
                {
                  "data": {
                    "currentUser": {
                      "dropCampaigns": [
                        {
                          "id": "cached-campaign",
                          "name": "Cached Campaign",
                          "status": "ACTIVE",
                          "startAt": "\(startAt)",
                          "endAt": "\(endAt)",
                          "self": { "isAccountConnected": true },
                          "game": {
                            "id": "game-1",
                            "displayName": "Cache Game"
                          }
                        }
                      ]
                    }
                  }
                }
                """
                return (response, json.data(using: .utf8)!)

            case "DropCampaignDetails":
                let json = """
                {
                  "data": {
                    "user": {
                      "dropCampaign": {
                        "id": "cached-campaign",
                        "name": "Cached Campaign",
                        "status": "ACTIVE",
                        "startAt": "\(startAt)",
                        "endAt": "\(endAt)",
                        "self": { "isAccountConnected": true },
                        "allow": { "isEnabled": false, "channels": null },
                        "game": {
                          "id": "game-1",
                          "displayName": "Cache Game"
                        },
                        "timeBasedDrops": [
                          {
                            "id": "drop-1",
                            "name": "Drop One",
                            "requiredMinutesWatched": 30,
                            "benefitEdges": [
                              {
                                "benefit": {
                                  "id": "benefit-1",
                                  "name": "Drop One",
                                  "distributionType": "DIRECT_ENTITLEMENT"
                                }
                              }
                            ],
                            "self": {
                              "currentMinutesWatched": 0,
                              "isClaimed": false,
                              "dropInstanceID": "instance-1"
                            }
                          }
                        ]
                      }
                    }
                  }
                }
                """
                return (response, json.data(using: .utf8)!)

            default:
                return (response, #"{"data":{}}"#.data(using: .utf8)!)
            }
        }

        await apiClient.setUserLogin("cacheuser")

        let first = try await apiClient.fetchDropCampaigns()
        let second = try await apiClient.fetchDropCampaigns()

        XCTAssertEqual(first.map(\.id), ["cached-campaign"])
        XCTAssertEqual(second.map(\.id), ["cached-campaign"])
        XCTAssertEqual(operations.recordedValues.filter { $0 == "ViewerDropsDashboard" }.count, 2)
        XCTAssertEqual(operations.recordedValues.filter { $0 == "DropCampaignDetails" }.count, 1)
    }

    func testDropsServiceCoalescesConcurrentColdCampaignRefreshes() async throws {
        let operations = StringRequestRecorder()

        MockURLProtocol.requestHandler = { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: nil
            )!

            if request.url?.path == "/integrity" {
                return (response, #"{"token":"integrity-token","expiration":4102444800000}"#.data(using: .utf8)!)
            }

            let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any]
            let operationName = body?["operationName"] as? String ?? ""
            operations.append(operationName)
            if operationName == "ViewerDropsDashboard" {
                Thread.sleep(forTimeInterval: 0.05)
                let json = #"{"data":{"currentUser":{"dropCampaigns":[]}}}"#
                return (response, json.data(using: .utf8)!)
            }
            return (response, #"{"data":{}}"#.data(using: .utf8)!)
        }

        let dropsService = DropsService(apiClient: apiClient)
        async let first = dropsService.fetchCampaigns()
        async let second = dropsService.fetchCampaigns()
        let results = try await (first, second)

        XCTAssertTrue(results.0.isEmpty)
        XCTAssertTrue(results.1.isEmpty)
        XCTAssertEqual(
            operations.recordedValues.filter { $0 == "ViewerDropsDashboard" }.count,
            1,
            "concurrent launch consumers must share one campaign fan-out"
        )
    }

    func testCoalescedCampaignRefreshesBothReceivePreservedMissingCampaign() async throws {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let startAt = formatter.string(from: Date().addingTimeInterval(-3600))
        let endAt = formatter.string(from: Date().addingTimeInterval(3600))
        let campaignId = "coalesced-preservation-\(UUID().uuidString)"
        let operations = StringRequestRecorder()

        MockURLProtocol.requestHandler = { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: nil
            )!

            if request.url?.path == "/integrity" {
                return (response, #"{"token":"integrity-token","expiration":4102444800000}"#.data(using: .utf8)!)
            }

            let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any]
            let operationName = body?["operationName"] as? String ?? ""
            operations.append(operationName)

            if operationName == "ViewerDropsDashboard" {
                Thread.sleep(forTimeInterval: 0.05)
                let dashboardFetchCount = operations.count(of: "ViewerDropsDashboard")
                if dashboardFetchCount == 1 {
                    let json = """
                    {
                      "data": {
                        "currentUser": {
                          "dropCampaigns": [{
                            "id": "\(campaignId)",
                            "name": "Preserved Campaign",
                            "status": "ACTIVE",
                            "startAt": "\(startAt)",
                            "endAt": "\(endAt)",
                            "self": { "isAccountConnected": true },
                            "game": { "id": "game", "displayName": "Apex Legends" }
                          }]
                        }
                      }
                    }
                    """
                    return (response, json.data(using: .utf8)!)
                }
                return (response, #"{"data":{"currentUser":{"dropCampaigns":[]}}}"#.data(using: .utf8)!)
            }

            if operationName == "DropCampaignDetails" {
                let json = """
                {
                  "data": {
                    "user": {
                      "dropCampaign": {
                        "id": "\(campaignId)",
                        "name": "Preserved Campaign",
                        "status": "ACTIVE",
                        "startAt": "\(startAt)",
                        "endAt": "\(endAt)",
                        "self": { "isAccountConnected": true },
                        "allow": { "isEnabled": false, "channels": null },
                        "game": { "id": "game", "displayName": "Apex Legends" },
                        "timeBasedDrops": [{
                          "id": "drop",
                          "name": "Sushi Nessie Gun Charm",
                          "requiredMinutesWatched": 60,
                          "benefitEdges": [{
                            "benefit": {
                              "id": "benefit",
                              "name": "Sushi Nessie Gun Charm",
                              "distributionType": "DIRECT_ENTITLEMENT"
                            }
                          }]
                        }]
                      }
                    }
                  }
                }
                """
                return (response, json.data(using: .utf8)!)
            }

            return (response, #"{"data":{}}"#.data(using: .utf8)!)
        }

        await apiClient.setUserLogin("coalesced-preservation")
        let dropsService = DropsService(apiClient: apiClient)
        let initial = try await dropsService.fetchCampaigns(forceRefresh: true)
        XCTAssertEqual(initial.map(\.id), [campaignId])

        async let first = dropsService.fetchCampaigns(forceRefresh: true)
        async let second = dropsService.fetchCampaigns(forceRefresh: true)
        let results = try await (first, second)

        XCTAssertEqual(results.0.map(\.id), [campaignId])
        XCTAssertEqual(results.1.map(\.id), [campaignId])
        XCTAssertEqual(
            operations.recordedValues.filter { $0 == "ViewerDropsDashboard" }.count,
            2,
            "both callers should join one refresh and receive its preservation result"
        )
    }

    func testAPIClientCoalescesConcurrentColdCampaignRefreshes() async throws {
        let operations = StringRequestRecorder()

        MockURLProtocol.requestHandler = { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: nil
            )!

            if request.url?.path == "/integrity" {
                return (response, #"{"token":"integrity-token","expiration":4102444800000}"#.data(using: .utf8)!)
            }

            let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any]
            let operationName = body?["operationName"] as? String ?? ""
            operations.append(operationName)
            if operationName == "ViewerDropsDashboard" {
                Thread.sleep(forTimeInterval: 0.05)
                return (response, #"{"data":{"currentUser":{"dropCampaigns":[]}}}"#.data(using: .utf8)!)
            }
            return (response, #"{"data":{}}"#.data(using: .utf8)!)
        }

        let client = apiClient!
        async let engineRefresh = client.fetchDropCampaigns()
        async let projectionRefresh = client.fetchDropCampaigns()
        let results = try await (engineRefresh, projectionRefresh)

        XCTAssertTrue(results.0.isEmpty)
        XCTAssertTrue(results.1.isEmpty)
        XCTAssertEqual(
            operations.recordedValues.filter { $0 == "ViewerDropsDashboard" }.count,
            1,
            "engine and projection refreshes must share the same API-client fan-out"
        )
    }

    func testFetchDropCampaignsReusesSharedCampaignMetadataAcrossClients() async throws {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let startAt = formatter.string(from: Date().addingTimeInterval(-3600))
        let endAt = formatter.string(from: Date().addingTimeInterval(3600))
        let campaignId = "shared-campaign-\(UUID().uuidString)"
        let operations = StringRequestRecorder()

        MockURLProtocol.requestHandler = { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: nil
            )!

            if request.url?.path == "/integrity" {
                return (response, #"{"token":"integrity-token","expiration":4102444800000}"#.data(using: .utf8)!)
            }

            let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any]
            let operationName = body?["operationName"] as? String ?? ""
            operations.append(operationName)

            switch operationName {
            case "ViewerDropsDashboard":
                let json = """
                {
                  "data": {
                    "currentUser": {
                      "dropCampaigns": [
                        {
                          "id": "\(campaignId)",
                          "name": "Shared Campaign",
                          "status": "ACTIVE",
                          "startAt": "\(startAt)",
                          "endAt": "\(endAt)",
                          "self": { "isAccountConnected": true },
                          "game": {
                            "id": "shared-game",
                            "displayName": "Shared Game"
                          }
                        }
                      ]
                    }
                  }
                }
                """
                return (response, json.data(using: .utf8)!)

            case "DropCampaignDetails":
                Thread.sleep(forTimeInterval: 0.05)
                let json = """
                {
                  "data": {
                    "user": {
                      "dropCampaign": {
                        "id": "\(campaignId)",
                        "name": "Shared Campaign",
                        "status": "ACTIVE",
                        "startAt": "\(startAt)",
                        "endAt": "\(endAt)",
                        "self": { "isAccountConnected": true },
                        "allow": { "isEnabled": false, "channels": null },
                        "game": {
                          "id": "shared-game",
                          "displayName": "Shared Game"
                        },
                        "timeBasedDrops": [
                          {
                            "id": "shared-drop",
                            "name": "Shared Drop",
                            "requiredMinutesWatched": 30,
                            "benefitEdges": [
                              {
                                "benefit": {
                                  "id": "shared-benefit",
                                  "name": "Shared Drop",
                                  "distributionType": "DIRECT_ENTITLEMENT"
                                }
                              }
                            ],
                            "self": {
                              "currentMinutesWatched": 12,
                              "isClaimed": false,
                              "dropInstanceID": "shared-instance"
                            }
                          }
                        ]
                      }
                    }
                  }
                }
                """
                return (response, json.data(using: .utf8)!)

            case "DropsPage_ClaimDropRewards":
                let json = """
                {
                  "data": {
                    "claimDropRewards": {
                      "id": "shared-instance",
                      "status": "CLAIMED"
                    }
                  }
                }
                """
                return (response, json.data(using: .utf8)!)

            default:
                return (response, #"{"data":{}}"#.data(using: .utf8)!)
            }
        }

        await apiClient.setUserLogin("firstuser")
        let secondClient = TwitchAPIClient(
            authService: authService,
            clientId: "test_client",
            session: mockSession,
            persistsCampaignCaches: false
        )
        await secondClient.setUserLogin("seconduser")
        let thirdClient = TwitchAPIClient(
            authService: authService,
            clientId: "test_client",
            session: mockSession,
            persistsCampaignCaches: false
        )
        await thirdClient.setUserLogin("thirduser")

        let firstClient = apiClient!
        async let firstRefresh = firstClient.fetchDropCampaigns()
        async let secondRefresh = secondClient.fetchDropCampaigns()
        let (first, second) = try await (firstRefresh, secondRefresh)

        let accountProgress = [first, second].compactMap { campaigns in
            campaigns.first?.drops.first?.progress?.currentMinutes
        }
        XCTAssertEqual(accountProgress, [12], "only the account that made the detail request keeps its progress")
        XCTAssertEqual(second.first?.isAccountConnected, true)
        XCTAssertEqual(operations.recordedValues.filter { $0 == "ViewerDropsDashboard" }.count, 2)
        XCTAssertEqual(operations.recordedValues.filter { $0 == "DropCampaignDetails" }.count, 1)

        let claim = try await apiClient.claimDrop(dropInstanceId: "shared-instance")
        XCTAssertEqual(claim.status, "CLAIMED")

        // The shared copy carries no progress or claim state, so a claim on one account must
        // not send every other account back to Twitch for it.
        _ = try await thirdClient.fetchDropCampaigns()
        XCTAssertEqual(operations.recordedValues.filter { $0 == "ViewerDropsDashboard" }.count, 3)
        XCTAssertEqual(operations.recordedValues.filter { $0 == "DropCampaignDetails" }.count, 1)
    }

    func testFetchAvailableDropsUsesShortLivedChannelCache() async throws {
        let operations = StringRequestRecorder()

        MockURLProtocol.requestHandler = { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: nil
            )!

            if request.url?.path == "/integrity" {
                return (response, #"{"token":"integrity-token","expiration":4102444800000}"#.data(using: .utf8)!)
            }

            let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any]
            let operationName = body?["operationName"] as? String ?? ""
            operations.append(operationName)

            let json = """
            {
              "data": {
                "channel": {
                  "viewerDropCampaigns": [
                    { "id": "campaign-a" },
                    { "id": "campaign-b" }
                  ]
                }
              }
            }
            """
            return (response, json.data(using: .utf8)!)
        }

        let channelId = "available-drops-cache-test-channel"
        let first = try await apiClient.fetchAvailableDrops(channelId: channelId)
        let second = try await apiClient.fetchAvailableDrops(channelId: channelId)

        XCTAssertEqual(first, ["campaign-a", "campaign-b"])
        XCTAssertEqual(second, ["campaign-a", "campaign-b"])
        XCTAssertEqual(operations.recordedValues.filter { $0 == "DropsHighlightService_AvailableDrops" }.count, 1)
    }

    func testLiveChannelDiscoveryIgnoresCreatorDropsAndKeepsGameCampaigns() async throws {
        MockURLProtocol.requestHandler = { request in
            let ok = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if request.url?.path == "/integrity" {
                return (ok, Data(#"{"token":"integrity-token","expiration":4102444800000}"#.utf8))
            }
            return (ok, Data("""
            {"data":{"channel":{"viewerDropCampaigns":[
              {"id":"creator","name":"Watch party","game":null,"endAt":"2099-01-01T00:00:00Z",
               "timeBasedDrops":[{"id":"watch","name":"","requiredMinutesWatched":60,
                 "benefitEdges":[{"benefit":{"id":"b","name":"Party","imageAssetURL":"https://static-cdn.jtvnw.net/badges/v1/party/3"}}]}]},
              {"id":"game","name":"Winter","game":{"name":"Game","id":"2"},"endAt":"2099-01-01T00:00:00Z",
               "timeBasedDrops":[{"id":"item","name":"Reward","requiredMinutesWatched":30}]}
            ]}}}
            """.utf8))
        }
        let result = try await apiClient.fetchCampaignsForDiscovery(channelIds: ["42"])
        XCTAssertEqual(result.campaigns.map(\.id), ["game"])
    }

    func testInventoryIgnoresCreatorDropsSoTheyAreNeverClaimed() async throws {
        MockURLProtocol.requestHandler = { request in
            let ok = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if request.url?.path == "/integrity" {
                return (ok, Data(#"{"token":"integrity-token","expiration":4102444800000}"#.utf8))
            }
            return (ok, Data("""
            {"data":{"currentUser":{"inventory":{"gameEventDrops":[],"dropCampaignsInProgress":[
              {"id":"creator","name":"Watch party","game":null,"endAt":"2099-01-01T00:00:00Z",
               "timeBasedDrops":[{"id":"party","name":"Party","requiredMinutesWatched":60,
                 "self":{"currentMinutesWatched":60,"isClaimed":false,"dropInstanceID":"creator-instance"}}]},
              {"id":"arc","name":"ARC Raiders","game":{"id":"g-arc","name":"ARC Raiders"},"endAt":"2099-01-01T00:00:00Z",
               "timeBasedDrops":[{"id":"badge","name":"Raider badge","requiredMinutesWatched":60,
                 "self":{"currentMinutesWatched":60,"isClaimed":false,"dropInstanceID":"arc-instance"}}]}
            ]}}}}
            """.utf8))
        }
        let inventory = try await apiClient.fetchInventory()
        XCTAssertEqual(inventory.progress.map(\.campaignId), ["arc"])
        XCTAssertEqual(inventory.discoveredCampaigns.map(\.id), ["arc"])
    }

    func testCampaignListsDropGamelessEventsEvenFromOlderCaches() {
        let creator = Campaign(
            id: "creator", name: "Watch party", game: Game(id: "", name: ""),
            startDate: Date().addingTimeInterval(-60), endDate: Date().addingTimeInterval(3600),
            drops: [Drop(id: "party", name: "Party", requiredMinutes: 60)]
        )
        let game = Campaign(
            id: "game", name: "Winter", game: Game(id: "2", name: "Game"),
            startDate: Date().addingTimeInterval(-60), endDate: Date().addingTimeInterval(3600),
            drops: [Drop(id: "item", name: "Reward", requiredMinutes: 30)]
        )
        XCTAssertFalse(creator.hasGame)
        XCTAssertTrue(game.hasGame)
        let merged = CampaignMergeEngine.merge(fresh: [game], cached: [creator], inventory: nil)
        XCTAssertEqual(merged.map(\.id), ["game"])
        XCTAssertFalse(CampaignMapper.mapSingle(campaign: creator, inventory: nil).hasGame)
    }

    func testCampaignDiscoveryResolvesDirectoryLoginBeforeCheckingDrops() async throws {
        let channelIDs = StringRequestRecorder()
        MockURLProtocol.requestHandler = { request in
            let ok = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if request.url?.path == "/integrity" {
                return (ok, Data(#"{"token":"integrity-token","expiration":4102444800000}"#.utf8))
            }
            if request.url?.path == "/helix/users" {
                XCTAssertEqual(request.url?.query, "login=discovery_streamer")
                return (ok, Data(#"{"data":[{"id":"471317143","login":"discovery_streamer","display_name":"Discovery Streamer","type":"","broadcaster_type":"","description":"","profile_image_url":"https://example.com/img.png","offline_image_url":"","view_count":100,"created_at":"2020-01-01T00:00:00Z"}]}"#.utf8))
            }
            let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
            let variables = body["variables"] as! [String: Any]
            channelIDs.append(variables["channelID"] as? String ?? "")
            return (ok, Data(#"{"data":{"channel":{"viewerDropCampaigns":[]}}}"#.utf8))
        }

        let result = try await apiClient.fetchCampaignsForDiscovery(
            channelIds: ["discovery_streamer"],
            unresolvedChannelLogins: ["discovery_streamer": "discovery_streamer"]
        )

        XCTAssertEqual(channelIDs.recordedValues, ["471317143"])
        XCTAssertEqual(result.failedChannelCount, 0)
    }

    func testCampaignDiscoveryRejectsAnAllChannelFailure() async throws {
        MockURLProtocol.requestHandler = { request in
            if request.url?.path == "/integrity" {
                let ok = HTTPURLResponse(
                    url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil
                )!
                return (ok, Data(#"{"token":"integrity-token","expiration":4102444800000}"#.utf8))
            }
            let forbidden = HTTPURLResponse(
                url: request.url!, statusCode: 403, httpVersion: nil, headerFields: nil
            )!
            return (forbidden, Data(#"{"message":"temporary discovery failure"}"#.utf8))
        }

        do {
            _ = try await apiClient.fetchCampaignsForDiscovery(
                channelIds: ["channel-1", "channel-2"]
            )
            XCTFail("Every failed detail request must not become a successful empty campaign list")
        } catch let TwitchMinerError.authenticationFailed(message) {
            XCTAssertEqual(message, "Forbidden")
        } catch {
            XCTFail("Expected the channel-detail failure, got \(error)")
        }
    }

    func testCampaignDiscoveryReportsPartialFailureAndKeepsSuccessfulAnswer() async throws {
        MockURLProtocol.requestHandler = { request in
            let ok = HTTPURLResponse(
                url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil
            )!
            if request.url?.path == "/integrity" {
                return (ok, Data(#"{"token":"integrity-token","expiration":4102444800000}"#.utf8))
            }
            let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any]
            let variables = body?["variables"] as? [String: Any]
            if variables?["channelID"] as? String == "bad-channel" {
                let forbidden = HTTPURLResponse(
                    url: request.url!, statusCode: 403, httpVersion: nil, headerFields: nil
                )!
                return (forbidden, Data(#"{"message":"temporary discovery failure"}"#.utf8))
            }
            return (ok, Data(#"{"data":{"channel":{"viewerDropCampaigns":[]}}}"#.utf8))
        }

        let result = try await apiClient.fetchCampaignsForDiscovery(
            channelIds: ["good-channel", "bad-channel"]
        )

        XCTAssertTrue(result.campaigns.isEmpty)
        XCTAssertEqual(result.failedChannelCount, 1)
    }

    func testChangingDiscoveryGamesInvalidatesEveryOldDiscoveryLayer() async {
        await apiClient.seedCampaignDiscoveryStateForTesting()
        let before = await apiClient.campaignDiscoveryStateForTesting()

        await apiClient.setCampaignDiscoveryGames(["New Priority"])
        let after = await apiClient.campaignDiscoveryStateForTesting()

        XCTAssertEqual(after.generation, before.generation + 1)
        XCTAssertEqual(after.games, ["New Priority"])
        XCTAssertFalse(after.hasCompletedCache)
        XCTAssertFalse(after.hasProvisionalCache)
        XCTAssertFalse(after.hasFullTask)
    }

    func testGetLiveChannelsUsesShortLivedDirectoryCache() async throws {
        let operations = StringRequestRecorder()

        MockURLProtocol.requestHandler = { request in
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: nil
            )!

            if request.url?.path == "/integrity" {
                return (response, #"{"token":"integrity-token","expiration":4102444800000}"#.data(using: .utf8)!)
            }

            let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any]
            let operationName = body?["operationName"] as? String ?? ""
            operations.append(operationName)

            let json = """
            {
              "data": {
                "game": {
                  "id": "game-1",
                  "displayName": "Cache Game",
                  "streams": {
                    "edges": [
                      {
                        "node": {
                          "viewersCount": 123,
                          "game": {
                            "id": "game-1",
                            "displayName": "Cache Game"
                          },
                          "broadcaster": {
                            "id": "channel-1",
                            "login": "cachedstreamer",
                            "displayName": "CachedStreamer"
                          }
                        }
                      }
                    ]
                  }
                }
              }
            }
            """
            return (response, json.data(using: .utf8)!)
        }

        let first = try await apiClient.getLiveChannels(gameSlug: "cache-game", expectedGameId: "game-1")
        let second = try await apiClient.getLiveChannels(gameSlug: "cache-game", expectedGameId: "game-1")

        XCTAssertEqual(first.map(\.login), ["cachedstreamer"])
        XCTAssertEqual(second.map(\.login), ["cachedstreamer"])
        XCTAssertEqual(operations.recordedValues.filter { $0 == "DirectoryPage_Game" }.count, 1)
    }

    // MARK: - CommunityPointsService Tests
    
    func testCommunityPointsAutoClaim() async throws {
        let pointsService = CommunityPointsService(apiClient: apiClient)
        
        // Mock GQL response for context
        let contextJson = """
        {
            "data": {
                "community": {
                    "channel": {
                        "communityPoints": {
                            "balance": 500,
                            "user": {
                                "self": {
                                    "communityPointsAvailableClaim": {
                                        "id": "claim_123"
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        """
        MockURLProtocol.stubResponseData = contextJson.data(using: .utf8)
        
        // Start auto-claim
        await pointsService.startAutoClaim(channelLogin: "testchannel", channelId: "999")
        
        // Wait a bit for the first poll
        try await Task.sleep(nanoseconds: 100_000_000) // 0.1s
        
        // Verify a request was made
        XCTAssertNotNil(MockURLProtocol.lastRequest)
        
        await pointsService.stopAutoClaim()
    }
}

private extension ServiceTests {
    func makeAccount(
        id: String = "viewer",
        username: String = "testuser",
        scopes: [String]
    ) -> Account {
        Account(
            id: id,
            username: username,
            accessToken: "test_token",
            refreshToken: "test_refresh",
            tokenExpiry: Date().addingTimeInterval(3600),
            scopes: scopes
        )
    }
}

// MARK: - Mocking Infrastructure

private extension TwitchAPIClient {
    func seedCampaignDiscoveryStateForTesting() {
        let entry = DiscoveredCampaignsCacheEntry(
            campaigns: [],
            expiresAt: Date().addingTimeInterval(600)
        )
        discoveredCampaigns = entry
        provisionalDiscoveredCampaigns = entry
        fullDiscoveryTask = Task {
            try? await Task.sleep(nanoseconds: 60_000_000_000)
        }
    }

    func campaignDiscoveryStateForTesting() -> (
        generation: UInt64,
        games: [String],
        hasCompletedCache: Bool,
        hasProvisionalCache: Bool,
        hasFullTask: Bool
    ) {
        (
            campaignDiscoveryGeneration,
            campaignDiscoveryGames,
            discoveredCampaigns != nil,
            provisionalDiscoveredCampaigns != nil,
            fullDiscoveryTask != nil
        )
    }
}

private final class StringRequestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []

    func append(_ value: String) {
        lock.lock()
        values.append(value)
        lock.unlock()
    }

    var recordedValues: [String] {
        lock.lock()
        defer { lock.unlock() }
        return values
    }

    func count(of value: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return values.lazy.filter { $0 == value }.count
    }
}

class MockURLProtocol: URLProtocol {
    nonisolated(unsafe) static var stubResponseData: Data?
    nonisolated(unsafe) static var stubError: Error?
    nonisolated(unsafe) static var lastRequest: URLRequest?
    nonisolated(unsafe) static var requestHandler: ((URLRequest) throws -> (HTTPURLResponse, Data))?
    
    override class func canInit(with request: URLRequest) -> Bool {
        return true
    }
    
    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        return request
    }
    
    override func startLoading() {
        var captured = request
        // URLSession moves POST body to httpBodyStream when routed through URLProtocol.
        // Drain the stream and re-attach it as httpBody so tests can inspect it.
        if let stream = request.httpBodyStream {
            stream.open()
            var data = Data()
            let bufferSize = 4096
            var buffer = [UInt8](repeating: 0, count: bufferSize)
            while stream.hasBytesAvailable {
                let read = stream.read(&buffer, maxLength: bufferSize)
                if read > 0 { data.append(contentsOf: buffer[..<read]) }
            }
            stream.close()
            if !data.isEmpty { captured.httpBody = data }
        }
        MockURLProtocol.lastRequest = captured

        if let handler = MockURLProtocol.requestHandler {
            do {
                let (response, data) = try handler(captured)
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            } catch {
                client?.urlProtocol(self, didFailWithError: error)
            }
            return
        }
        
        if let error = MockURLProtocol.stubError {
            client?.urlProtocol(self, didFailWithError: error)
        } else {
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: nil
            )!
            
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            
            if let data = MockURLProtocol.stubResponseData {
                client?.urlProtocol(self, didLoad: data)
            }
            
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    
    override func stopLoading() {}
}

/// Counts handler invocations across the concurrent URLProtocol callbacks.
final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    /// Increments and returns the new count.
    func next() -> Int {
        lock.lock(); defer { lock.unlock() }
        count += 1
        return count
    }

    var value: Int {
        lock.lock(); defer { lock.unlock() }
        return count
    }
}

/// Campaigns found on live channels carry drop definitions without reward types.
final class LiveChannelCampaignMergeTests: XCTestCase {
    private func campaign(drops: [Drop]) -> Campaign {
        Campaign(
            id: "wardogs", name: "WARDOGS Beta & Launch", game: Game(id: "743893402", name: "WARDOGS"),
            status: .active, startDate: Date().addingTimeInterval(-3600), endDate: Date().addingTimeInterval(86_400),
            drops: drops
        )
    }

    private func drop(_ id: String, minutes: Int, subs: Int = 0, type: RewardType) -> Drop {
        Drop(id: id, name: id, requiredMinutes: minutes,
             reward: Reward(id: "b-\(id)", type: type, name: id, description: ""), requiredSubs: subs)
    }

    private func tvClient() -> TwitchAPIClient {
        let auth = TwitchAuthService(clientId: TwitchClientIDs.tv, tokenStore: TestTokenStore())
        return TwitchAPIClient(authService: auth, clientId: TwitchClientIDs.tv, persistsCampaignCaches: false)
    }

    private var channelCampaign: Campaign {
        campaign(drops: [
            drop("warlord", minutes: 0, subs: 1, type: .inGame),
            drop("wardog", minutes: 30, type: .inGame)
        ])
    }

    private var inventoryCampaign: Campaign {
        campaign(drops: [drop("wardog", minutes: 30, type: .badge)])
    }

    @MainActor
    func testColdTVMiningExcludesPaidTiersWithoutInventory() async throws {
        let client = tvClient()
        let mining = await client.reconcileDiscoveredCampaigns(dashboard: [channelCampaign], discovered: [])
        XCTAssertEqual(mining.first?.drops.map(\.id), ["wardog"])
        let display = await client.reconcileDiscoveredCampaigns(
            dashboard: [channelCampaign], discovered: [], forDisplay: true
        )
        XCTAssertEqual(display.first?.subscriptionRequiredDrops.map(\.id), ["warlord"])
    }

    @MainActor
    func testAuditThirdRefreshKeepsNewWatchTier() async throws {
        let client = tvClient()
        var old = drop("wardog", minutes: 30, type: .badge)
        old.benefitIds = ["earned"]
        let previous = inventoryCampaign.withDrops([old])
        var raw = drop("wardog", minutes: 30, type: .inGame)
        raw.benefitIds = ["earned"]
        let first = campaign(drops: [raw])
        _ = await client.reconcileDiscoveredCampaigns(dashboard: [first], discovered: [previous])
        let new = campaign(drops: [raw, drop("newWatch", minutes: 90, type: .inGame)])
        let snapshot = InventorySnapshot(accountId: "tv", benefitIDs: ["earned"], progress: [], discoveredCampaigns: [], lastUpdated: Date())
        let second = await client.reconcileDiscoveredCampaigns(dashboard: [new], discovered: [])
        XCTAssertTrue(MinerManager.completedCampaigns(in: DropsService.mergeInventory(snapshot, into: second)).isEmpty)
        let third = await client.reconcileDiscoveredCampaigns(dashboard: [first], discovered: [])
        let enriched = DropsService.mergeInventory(snapshot, into: third)
        XCTAssertEqual(enriched.first?.drops.map(\.id), ["wardog", "newWatch"])
        XCTAssertTrue(MinerManager.completedCampaigns(in: enriched).isEmpty, "Unfinished campaign became complete")
    }

    @MainActor
    func testPartialInventoryCanCatchUpWithANewChannelWatchTier() async throws {
        let client = tvClient()
        let new = channelCampaign.withDrops(channelCampaign.drops + [drop("next", minutes: 60, type: .inGame)])
        let partial = await client.reconcileDiscoveredCampaigns(dashboard: [new], discovered: [inventoryCampaign])
        XCTAssertEqual(partial.first?.drops.map(\.id), ["wardog", "next"])
        let typed = inventoryCampaign.withDrops(inventoryCampaign.drops + [drop("next", minutes: 60, type: .emote)])
        let complete = await client.reconcileDiscoveredCampaigns(dashboard: [new], discovered: [typed])
        XCTAssertEqual(complete.first?.hasOnlyBadgesOrEmotes, true)
        let missing = await client.reconcileDiscoveredCampaigns(dashboard: [channelCampaign], discovered: [])
        XCTAssertEqual(missing.first?.drops.map(\.id), ["wardog", "next"])
        XCTAssertEqual(missing.first?.hasOnlyBadgesOrEmotes, true)
    }

    @MainActor
    func testChannelWatchTierSurvivesRelaunchUntilInventorySuppliesItsType() async throws {
        let login = "tv-watch-\(UUID().uuidString)"
        defer { CampaignDetailsDiskCache.clear(userLogin: login) }
        func client() async -> TwitchAPIClient {
            let auth = TwitchAuthService(clientId: TwitchClientIDs.tv, tokenStore: TestTokenStore())
            let result = TwitchAPIClient(authService: auth, clientId: TwitchClientIDs.tv)
            await result.setUserLogin(login)
            return result
        }
        let first = await client()
        _ = await first.reconcileDiscoveredCampaigns(dashboard: [channelCampaign], discovered: [])
        let second = await client()
        let shell = channelCampaign.withDrops([])
        let restored = await second.reconcileDiscoveredCampaigns(dashboard: [shell], discovered: [])
        XCTAssertEqual(restored.first?.drops.map(\.id), ["wardog"])
        _ = await second.reconcileDiscoveredCampaigns(dashboard: [channelCampaign], discovered: [inventoryCampaign])
        let third = await client()
        let typed = await third.reconcileDiscoveredCampaigns(dashboard: [channelCampaign], discovered: [])
        XCTAssertEqual(typed.first?.drops.map(\.id), ["wardog"])
        XCTAssertEqual(typed.first?.hasOnlyBadgesOrEmotes, true)
        let entry = await third.lastKnownCampaignDrops["wardogs"]
        XCTAssertNil(entry?.channelWatchDrops)
    }

    @MainActor
    func testReviewTVNewWatchTierAfterInventoryOmission() async throws {
        let client = tvClient()
        var original = drop("wardog", minutes: 30, type: .badge)
        original.benefitIds = ["earned"]
        let previous = inventoryCampaign.withDrops([original])
        _ = await client.reconcileDiscoveredCampaigns(dashboard: [previous], discovered: [previous])
        let new = channelCampaign.withDrops(channelCampaign.drops + [drop("newWatch", minutes: 90, type: .inGame)])
        let next = await client.reconcileDiscoveredCampaigns(dashboard: [new], discovered: [])
        let snapshot = InventorySnapshot(accountId: "tv", benefitIDs: ["earned"], progress: [], discoveredCampaigns: [], lastUpdated: Date())
        let merged = DropsService.mergeInventory(snapshot, into: next)
        let drops = try XCTUnwrap(merged.first).drops
        XCTAssertEqual(drops.map(\.id), ["wardog", "newWatch"])
        XCTAssertEqual(drops.first?.reward?.type, .badge)
        XCTAssertEqual(drops.first?.isClaimed, true)
        XCTAssertEqual(drops.last?.isClaimed, false)
        XCTAssertTrue(MinerManager.completedCampaigns(in: merged).isEmpty, "Reported a completed campaign despite a new, unclaimed watch tier")
    }

    @MainActor
    func testAuditApprovedListWithoutFlag() async throws {
        let client = tvClient()
        let restricted = channelCampaign.withChannels([Channel(id: "42", login: "caster", displayName: "Caster")])
        let first = await client.reconcileDiscoveredCampaigns(dashboard: [restricted], discovered: [])
        XCTAssertEqual(first.first?.hasChannelRestrictions, true)
        let next = await client.reconcileDiscoveredCampaigns(dashboard: [channelCampaign], discovered: [])
        XCTAssertEqual(next.first?.channels.map(\.id), ["42"])
        XCTAssertEqual(next.first?.hasChannelRestrictions, true)
        let open = channelCampaign.withAllowIsEnabled(false)
        _ = await client.reconcileDiscoveredCampaigns(dashboard: [open], discovered: [])
        let cleared = await client.reconcileDiscoveredCampaigns(dashboard: [channelCampaign], discovered: [])
        XCTAssertEqual(cleared.first?.hasChannelRestrictions, false)
        let restored = await client.reconcileDiscoveredCampaigns(dashboard: [restricted], discovered: [])
        XCTAssertEqual(restored.first?.channels.map(\.id), ["42"])
    }

    @MainActor
    func testReviewTVRestrictionSurvivesLossOfSharedCatalogue() async throws {
        let client = tvClient()
        let approved = Channel(id: "42", login: "streamer", displayName: "Streamer")
        let restricted = channelCampaign.withAllowIsEnabled(true).withChannels([approved])
        let first = await client.reconcileDiscoveredCampaigns(dashboard: [restricted], discovered: [])
        XCTAssertEqual(first.first?.channels.map(\.id), ["42"])
        let remembered = await client.lastKnownCampaignDrops["wardogs"]
        XCTAssertEqual(remembered?.drops, [])
        let next = await client.reconcileDiscoveredCampaigns(dashboard: [channelCampaign], discovered: [])
        XCTAssertEqual(next.first?.allowIsEnabled, true)
        XCTAssertEqual(next.first?.channels.map(\.id), ["42"])
    }

    @MainActor
    func testReviewTVNoInventoryCanClearRestrictions() async throws {
        let client = tvClient()
        let approved = Channel(id: "42", login: "streamer", displayName: "Streamer")
        let restricted = channelCampaign.withAllowIsEnabled(true).withChannels([approved])
        _ = await client.reconcileDiscoveredCampaigns(dashboard: [restricted], discovered: [inventoryCampaign])
        let open = await client.reconcileDiscoveredCampaigns(dashboard: [channelCampaign.withAllowIsEnabled(false)], discovered: [])
        XCTAssertEqual(open.first?.allowIsEnabled, false)
        let next = await client.reconcileDiscoveredCampaigns(dashboard: [channelCampaign], discovered: [])
        XCTAssertEqual(next.first?.allowIsEnabled, false)
        XCTAssertEqual(next.first?.channels.map(\.id), [])
        XCTAssertEqual(next.first?.drops.map(\.id), ["wardog"])
        XCTAssertEqual(next.first?.drops.first?.reward?.type, .badge)
    }

    @MainActor
    func testTVRestrictionsPersistAcrossRelaunchWithoutInventory() async {
        let login = "tv-restrictions-\(UUID().uuidString)"
        defer { CampaignDetailsDiskCache.clear(userLogin: login) }
        func relaunchedClient() async -> TwitchAPIClient {
            let auth = TwitchAuthService(clientId: TwitchClientIDs.tv, tokenStore: TestTokenStore())
            let client = TwitchAPIClient(authService: auth, clientId: TwitchClientIDs.tv)
            await client.setUserLogin(login)
            return client
        }

        let first = await relaunchedClient()
        let approved = Channel(id: "42", login: "streamer", displayName: "Streamer")
        let restricted = channelCampaign.withAllowIsEnabled(true).withChannels([approved])
        _ = await first.reconcileDiscoveredCampaigns(dashboard: [restricted], discovered: [])

        let second = await relaunchedClient()
        let restored = await second.reconcileDiscoveredCampaigns(dashboard: [channelCampaign], discovered: [])
        XCTAssertEqual(restored.first?.channels.map(\.id), ["42"])
        _ = await second.reconcileDiscoveredCampaigns(
            dashboard: [channelCampaign.withAllowIsEnabled(false)], discovered: []
        )

        let third = await relaunchedClient()
        let open = await third.reconcileDiscoveredCampaigns(dashboard: [channelCampaign], discovered: [])
        XCTAssertEqual(open.first?.allowIsEnabled, false)
        XCTAssertEqual(open.first?.channels, [])
    }

    func testPaidRewardWarningsSurvivePartialRefreshAndIgnoreExcludedGames() async {
        let engine = MinerEngine(clientId: "test", tokenStore: InMemoryTokenStore())
        let counter = Counter()
        await engine.setLogMessageHandler { message in
            if message.contains("Subscription required:") { _ = counter.next() }
        }
        await engine.updateMiningPreferences(priorityGames: ["WARDOGS"], excludedGames: ["743893402"])
        await engine.warnForSubscriptionRequiredCampaigns(in: [channelCampaign])
        XCTAssertEqual(counter.value, 0)
        await engine.updateMiningPreferences(priorityGames: ["WARDOGS"], excludedGames: [])
        let original = channelCampaign
        await engine.warnForSubscriptionRequiredCampaigns(in: [original])
        await engine.warnForSubscriptionRequiredCampaigns(in: [])
        await engine.warnForSubscriptionRequiredCampaigns(in: [original])
        XCTAssertEqual(counter.value, 1)
        let warnings = await engine.subscriptionWarningKeys
        XCTAssertEqual(warnings["wardogs|warlord"], original.endDate)
        let added = drop("second", minutes: 0, subs: 1, type: .inGame)
        await engine.warnForSubscriptionRequiredCampaigns(in: [original.withDrops(original.drops + [added])])
        XCTAssertEqual(counter.value, 2)
    }

    @MainActor
    func testAuditTVNativeSubscriptionReminder() async throws {
        let client = tvClient()
        var reward = channelCampaign.drops[0]
        reward.benefitIds = ["paid"]
        let paid = channelCampaign.withDrops([reward])
        let inventory = inventoryCampaign.withDrops([]).withAccountConnected(true)
        let inputs = await client.reconcileDiscoveredCampaigns(dashboard: [paid], discovered: [inventory])
        let snapshot = InventorySnapshot(accountId: "tv", benefitIDs: [], progress: [], discoveredCampaigns: [inventory], lastUpdated: Date())
        let rows = DropsService.mergeInventory(snapshot, into: inputs)
        let miner = MinerManager.ManagedMiner(id: "m", accountId: "tv", username: "tester", status: .idle, allCampaigns: rows)
        let row = try XCTUnwrap(rows.first)
        XCTAssertTrue(row.isAccountConnected)
        XCTAssertEqual(NavigationModel.webCampaignSummary(from: row, includesBadgeAndEmoteCampaigns: true)?.requiresSubscription, true)
        XCTAssertEqual(row.forDisplay.activityStatus(for: miner), .requiresSubscription)
        XCTAssertEqual(row.activityStatus(for: miner), .requiresSubscription)
        let reminder = try XCTUnwrap(MinerAttention.subscriptionReminderCampaign(for: miner, settings: .shared))
        XCTAssertEqual(reminder.id, row.id)
        XCTAssertEqual(reminder.subscriptionRequiredDrops.map(\.name), ["warlord"])
        XCTAssertTrue(row.drops.isEmpty)
        XCTAssertFalse(row.canAttemptMining)

        var watch = inventoryCampaign.drops[0]
        XCTAssertEqual(row.withDrops([watch]).activityStatus(for: miner), .waitingForStream)
        watch.isClaimed = true
        XCTAssertEqual(row.withDrops([watch]).activityStatus(for: miner), .requiresSubscription)

        let engine = MinerEngine(clientId: "test")
        await engine.updatePriorityGames(["WARDOGS"])
        await engine.warnForSubscriptionRequiredCampaigns(in: rows)
        let warnings = await engine.subscriptionWarningKeys
        XCTAssertEqual(Set(warnings.keys), ["wardogs|warlord"])

        let claimed = InventorySnapshot(accountId: "tv", benefitIDs: ["paid"], progress: [], discoveredCampaigns: [inventory], lastUpdated: Date())
        var finished = miner
        finished.allCampaigns = DropsService.mergeInventory(claimed, into: inputs)
        XCTAssertEqual(finished.allCampaigns.first?.activityStatus(for: finished), .completed)
        XCTAssertNil(MinerAttention.subscriptionReminderCampaign(for: finished, settings: .shared))
    }

    @MainActor
    func testMergedRewardTypeIsStableAcrossAccountOrder() async throws {
        func reward(_ type: RewardType) throws -> DropViewData {
            let row = campaign(drops: [drop("watch", minutes: 30, type: type)])
            return try XCTUnwrap(CampaignMapper.mapSingle(campaign: row, inventory: nil).drops.first)
        }
        let channel = try reward(.inGame)
        let typed = try reward(.badge)
        for merged in [typed.merging(with: channel), channel.merging(with: typed)] {
            XCTAssertEqual(merged.rewardType, .badge)
        }

        // Even badge-shaped artwork cannot override an explicit in-game type.
        let parsed = await tvClient().parseDrop(from: [
            "id": "watch", "name": "watch", "requiredMinutesWatched": 30,
            "benefitEdges": [["benefit": [
                "id": "b-watch", "name": "watch", "distributionType": "IN_GAME",
                "imageAssetURL": "https://static-cdn.jtvnw.net/badges/v1/watch/3"
            ]]]
        ])
        let row = campaign(drops: [try XCTUnwrap(parsed)])
        let explicit = try XCTUnwrap(CampaignMapper.mapSingle(campaign: row, inventory: nil).drops.first)
        for merged in [explicit, typed.merging(with: explicit), explicit.merging(with: typed)] {
            XCTAssertEqual(merged.rewardType, .inGame)
        }
    }

    @MainActor
    func testReviewTVWebRewardProjection() async throws {
        let client = tvClient()
        let inventory = inventoryCampaign.withAccountConnected(true)
        let inputs = await client.reconcileDiscoveredCampaigns(dashboard: [channelCampaign], discovered: [inventory])
        let snapshot = InventorySnapshot(accountId: "tv", benefitIDs: [], progress: [], discoveredCampaigns: [inventory], lastUpdated: Date())
        let all = DropsService.mergeInventory(snapshot, into: inputs)
        XCTAssertTrue(try XCTUnwrap(all.first).isAccountConnected)
        XCTAssertTrue(try XCTUnwrap(all.first).hasOnlyBadgesOrEmotes)
        for enabled in [true, false] {
            let result = NavigationModel.webCampaignSummaries(from: all, priorityGames: ["WARDOGS"], includesBadgeAndEmoteCampaigns: enabled)
            XCTAssertEqual(result.first?.subscriptionRequiredDropCount, 1, "badge setting \(enabled)")
            XCTAssertEqual(result.first?.dropCount, 2)
            XCTAssertEqual(result.first?.rewards?.map(\.id), ["wardog", "warlord"])
            XCTAssertEqual(result.first?.earnableDropIDs, enabled ? ["wardog"] : [])
        }
    }

    @MainActor
    func testReviewTVCachedRewardSurvivesStreamerGoingOffline() async throws {
        let client = tvClient()
        let first = await client.reconcileDiscoveredCampaigns(dashboard: [channelCampaign], discovered: [inventoryCampaign], forDisplay: true)
        XCTAssertEqual(first.first?.subscriptionRequiredDrops.count, 1)
        let next = await client.reconcileDiscoveredCampaigns(dashboard: [], discovered: [inventoryCampaign], forDisplay: true)
        let snapshot = InventorySnapshot(accountId: "tv", benefitIDs: [], progress: [], discoveredCampaigns: [inventoryCampaign], lastUpdated: Date())
        let feed = CampaignMergeEngine.merge(fresh: next, cached: first, inventory: snapshot)
        XCTAssertEqual(feed.first?.subscriptionRequiredDrops.count, 1)
    }

    @MainActor
    func testTVOfflinePaidRewardsFollowClaimsAndStayWithTheirAccount() async throws {
        let client = tvClient()
        await client.setUserLogin("first")
        var watch = inventoryCampaign.drops[0]
        watch.benefitIds = ["watch"]
        var paid = channelCampaign.drops[0]
        paid.benefitIds = ["paid"]
        let inventory = inventoryCampaign.withDrops([watch]).withAccountConnected(true)
        let cached = [channelCampaign.withDrops([watch, paid])]
        let restored = await client.reconcileDiscoveredCampaigns(
            dashboard: [], discovered: [inventory], forDisplay: true, cachedFeed: cached
        )
        XCTAssertEqual(restored.first?.subscriptionRequiredDrops.map(\.id), ["warlord"])
        let mining = await client.reconcileDiscoveredCampaigns(dashboard: [], discovered: [inventory])
        XCTAssertEqual(mining.first?.drops.map(\.id), ["wardog"])
        func summaries(awards: Set<String>) -> [WebCampaignSummary] {
            let snapshot = InventorySnapshot(
                accountId: "first", benefitIDs: awards, progress: [], discoveredCampaigns: [inventory], lastUpdated: Date()
            )
            return NavigationModel.webCampaignSummaries(
                from: DropsService.mergeInventory(snapshot, into: mining),
                priorityGames: ["WARDOGS"], includesBadgeAndEmoteCampaigns: true
            )
        }
        XCTAssertEqual(summaries(awards: ["watch"]).first?.requiresSubscription, true)
        XCTAssertEqual(summaries(awards: ["paid"]).first?.subscriptionRequiredDropCount, 0)
        XCTAssertTrue(summaries(awards: ["watch", "paid"]).isEmpty)
        await client.setUserLogin("second")
        let other = await client.reconcileDiscoveredCampaigns(dashboard: [], discovered: [inventory])
        XCTAssertEqual(other.first?.forDisplay.drops.map(\.id), ["wardog"])
    }

    @MainActor
    func testColdTVFeedKeepsPaidTierAndUsesInventoryWatchType() async throws {
        let client = tvClient()
        let fresh = await client.reconcileDiscoveredCampaigns(
            dashboard: [channelCampaign], discovered: [inventoryCampaign], forDisplay: true
        )
        let snapshot = InventorySnapshot(
            accountId: "tv", benefitIDs: [], progress: [], discoveredCampaigns: [inventoryCampaign], lastUpdated: Date()
        )
        let feed = CampaignMergeEngine.merge(fresh: fresh, cached: [], inventory: snapshot)
        let view = try XCTUnwrap(CampaignMapper.map(campaigns: feed, inventory: snapshot).first)
        XCTAssertEqual(view.totalDrops, 2)
        XCTAssertEqual(view.drops.first { $0.id == "warlord" }?.requiredSubs, 1)
        XCTAssertEqual(view.drops.first { $0.id == "wardog" }?.rewardType, .badge)
        let remembered = await client.lastKnownCampaignDrops
        XCTAssertTrue(remembered.isEmpty)
    }

    @MainActor
    func testTVFeedAndInventoryOutagesDoNotChangeMinerBadgeFilter() async throws {
        let client = tvClient()
        _ = await client.reconcileDiscoveredCampaigns(
            dashboard: [channelCampaign], discovered: [], forDisplay: true
        )
        let remembered = await client.lastKnownCampaignDrops
        XCTAssertTrue(remembered.isEmpty)

        // Simulate an older cache populated from an untyped channel before the upgrade.
        _ = await client.reconcilingCampaign(channelCampaign)
        for inventory in [[inventoryCampaign], []] {
            let mining = await client.reconcileDiscoveredCampaigns(
                dashboard: [channelCampaign], discovered: inventory
            )
            let result = try XCTUnwrap(mining.first)
            XCTAssertEqual(result.drops.map(\.id), ["wardog"])
            XCTAssertTrue(result.hasOnlyBadgesOrEmotes)

            let display = await client.reconcileDiscoveredCampaigns(
                dashboard: [channelCampaign], discovered: inventory, forDisplay: true
            )
            XCTAssertEqual(display.first?.subscriptionRequiredDrops.map(\.id), ["warlord"])
            XCTAssertEqual(display.first?.drops.first { $0.id == "wardog" }?.reward?.type, .badge)
        }
    }

    /// WARDOGS: the channel lists a subscription reward and the 30-minute drop, both read as
    /// in-game; inventory knows the watch drop is a badge. Inventory's list must win, so the
    /// badge filter applies.
    func testInventoryDropsReplaceChannelDropsForLiveChannelAccounts() {
        let merged = CampaignService.mergeDashboardCampaign(
            channelCampaign, withInventory: inventoryCampaign, inventoryDefinesDrops: true
        )

        XCTAssertEqual(merged.drops.map(\.id), ["wardog"])
        XCTAssertTrue(merged.hasOnlyBadgesOrEmotes)
    }

    /// Dashboard accounts keep the dashboard's complete drop list, as before.
    func testDashboardDropsStillWinForDashboardAccounts() {
        let fromDashboard = campaign(drops: [
            drop("warlord", minutes: 0, subs: 1, type: .badge),
            drop("wardog", minutes: 30, type: .badge)
        ])
        let fromInventory = campaign(drops: [drop("wardog", minutes: 30, type: .badge)])

        let merged = CampaignService.mergeDashboardCampaign(fromDashboard, withInventory: fromInventory)

        XCTAssertEqual(merged.drops.map(\.id), ["warlord", "wardog"])
    }
}

private actor CommunityPointsPreference {
    private var enabled = false
    func isEnabled() -> Bool { enabled }
    func setEnabled(_ value: Bool) { enabled = value }
}

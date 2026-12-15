import XCTest
@testable import SwiftMinerCore

@MainActor
final class WatchSessionManagerTests: XCTestCase {
    
    var mockSession: URLSession!
    var authService: TwitchAuthService!
    var apiClient: TwitchAPIClient!
    var manager: WatchSessionManager!
    
    override func setUp() async throws {
        try await super.setUp()
        
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        mockSession = URLSession(configuration: config)
        
        authService = TwitchAuthService(clientId: "test_client", tokenStore: TestTokenStore())
        apiClient = TwitchAPIClient(authService: authService, clientId: "test_client", session: mockSession, persistsCampaignCaches: false)
        
        // Use a very short interval for testing heartbeats (0.1s)
        manager = WatchSessionManager(apiClient: apiClient, urlSession: mockSession, heartbeatInterval: 0.1)
        await manager.setUserId("12345")
    }
    
    override func tearDown() async throws {
        await manager.stopWatching()
        MockURLProtocol.stubResponseData = nil
        MockURLProtocol.stubError = nil
        MockURLProtocol.lastRequest = nil
        MockURLProtocol.requestHandler = nil
        try await super.tearDown()
    }

    // MARK: - Session Management Tests

    func testStopWhileAcquiringPlayback() async throws {
        let watcher = try XCTUnwrap(manager)
        let reached = expectation(description: "waiting for playback")
        let release = DispatchSemaphore(value: 0)
        let requests = Counter()
        defer { MockURLProtocol.requestHandler = nil; MockURLProtocol.lastRequest = nil }
        MockURLProtocol.requestHandler = { request in
            if requests.next() == 1 {
                reached.fulfill()
                let result = release.wait(timeout: .now() + 6)
                guard result == .success else { throw URLError(.timedOut) }
            }
            let body = #"{"data":{"streamPlaybackAccessToken":{"value":"t", "signature":"s"}}}"#
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
        }
        let task = Task {
            try await watcher.startWatching(channel: Channel(id: "fixture", login: "reviewfixture", displayName: "Fixture"), campaignId: "test")
        }
        await fulfillment(of: [reached], timeout: 3)
        await watcher.stopWatching()
        let afterStop = await watcher.currentSession
        XCTAssertNil(afterStop)
        release.signal()
        do {
            _ = try await task.value
            XCTFail("A stopped watch must not start")
        } catch is CancellationError {}
        let late = await watcher.currentSession
        XCTAssertNil(late?.campaignId, "late completion reactivated watching")
        await watcher.stopWatching()
    }

    func testReleasingClientDoesNotInvalidateInjectedSession() async throws {
        MockURLProtocol.requestHandler = { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data("ok".utf8))
        }
        var client: TwitchAPIClient? = TwitchAPIClient(
            authService: authService, clientId: "test_client", session: mockSession,
            persistsCampaignCaches: false
        )
        let releasedClient = { [weak client] in client }
        client = nil
        XCTAssertNil(releasedClient())

        let (data, _) = try await mockSession.data(from: URL(string: "https://example.com/")!)
        XCTAssertEqual(String(data: data, encoding: .utf8), "ok")
    }

    func testHLSWatchHeartbeatHeadsCurrentPlaylistSegments() async throws {
        let playbackTokenJson = #"{"data":{"streamPlaybackAccessToken":{"value":"test token","signature":"test-signature"}}}"#
        let headRequests = Counter()
        let playbackRequests = Counter()
        MockURLProtocol.requestHandler = { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if request.url?.host == "gql.twitch.tv" {
                if String(data: request.httpBody ?? Data(), encoding: .utf8)?.contains("testchannel") == true {
                    _ = playbackRequests.next()
                }
                return (response, playbackTokenJson.data(using: .utf8)!)
            }
            if request.url?.host == "usher.ttvnw.net", request.httpMethod == "GET",
               request.url?.path.hasSuffix("testchannel.m3u8") == true {
                let master = "#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1200000\nmedia.m3u8\n"
                return (response, master.data(using: .utf8)!)
            }
            if request.httpMethod == "GET", request.url?.path.hasSuffix("media.m3u8") == true {
                let media = "#EXTM3U\n#EXTINF:2,\nsegment-1.ts\n#EXTINF:2,\nsegment-2.ts\n"
                return (response, media.data(using: .utf8)!)
            }
            if request.httpMethod == "HEAD" {
                _ = headRequests.next()
                return (response, Data())
            }
            throw URLError(.badServerResponse)
        }

        let count = try await apiClient.sendHLSWatchHeartbeat(channelLogin: "testchannel")
        let secondCount = try await apiClient.sendHLSWatchHeartbeat(channelLogin: "testchannel")

        XCTAssertEqual(count, 2)
        XCTAssertEqual(secondCount, 2)
        XCTAssertEqual(headRequests.value, 4)
        XCTAssertEqual(playbackRequests.value, 1, "The cached playback token should avoid a GraphQL token fetch on every heartbeat")
    }
    
    func testStartWatchingSuccess() async throws {
        let heartbeat = expectation(description: "First Spade fallback heartbeat")
        heartbeat.assertForOverFulfill = false
        await manager.setHeartbeatSentHandler { _ in heartbeat.fulfill() }
        // Mock GQL for playback access token
        let playbackTokenJson = "{\"data\": {\"streamPlaybackAccessToken\": {\"value\": \"test_token\", \"signature\": \"test_sig\"}}}"
        
        // Since startWatching makes multiple GQL calls, we need a way to handle sequential mocks.
        // For now, let's just make sure it starts and we can verify heartbeats.
        // MockURLProtocol needs to return different things for different URLs.
        
        MockURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            
            if url.contains("twitch.tv/testchannel") {
                // Channel page for Spade URL extraction
                let html = "<html><body><script>var spade_url = \"https://spade.twitch.tv/track\";</script></body></html>"
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, html.data(using: .utf8)!)
            } else if url.contains("spade.twitch.tv/track") {
                // Spade beacon POST
                return (HTTPURLResponse(url: request.url!, statusCode: 204, httpVersion: nil, headerFields: nil)!, Data())
            } else {
                // GQL calls
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, playbackTokenJson.data(using: .utf8)!)
            }
        }
        
        let channel = Channel(id: "ch123", login: "testchannel", displayName: "TestChannel")
        
        let session = try await manager.startWatching(channel: channel, campaignId: "camp456")
        
        XCTAssertEqual(session.channelId, "ch123")
        XCTAssertEqual(session.campaignId, "camp456")
        
        let isWatching = await manager.isWatching
        XCTAssertEqual(isWatching, true)
        
        await fulfillment(of: [heartbeat], timeout: 3)
        
        let watchTime = await manager.totalWatchTime
        XCTAssertGreaterThan(watchTime, 0)
        let currentSession = await manager.currentSession
        XCTAssertEqual(currentSession?.lastHeartbeatTransport, "Spade fallback")
        
        await manager.stopWatching()
        
        let isWatchingAfterStop = await manager.isWatching
        XCTAssertEqual(isWatchingAfterStop, false)
    }

    func testHeartbeatFallsBackToGQLWhenDirectSpadeFails() async throws {
        let heartbeat = expectation(description: "First Twitch GQL fallback heartbeat")
        heartbeat.assertForOverFulfill = false
        await manager.setHeartbeatSentHandler { _ in heartbeat.fulfill() }
        let playbackTokenJson = #"{"data":{"streamPlaybackAccessToken":{"value":"test_token","signature":"test_sig"}}}"#

        MockURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            let response: (Int) -> HTTPURLResponse = { status in
                HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            }

            if url.contains("twitch.tv/testchannel") {
                let html = #"<script>var spade_url = "https://spade.twitch.tv/track";</script>"#
                return (response(200), html.data(using: .utf8)!)
            }
            if url.contains("spade.twitch.tv/track") {
                return (response(500), Data())
            }
            if let body = request.httpBody,
               let rawBody = String(data: body, encoding: .utf8),
               rawBody.contains("SendSpadeEvents") {
                let payload = #"{"data":{"sendSpadeEvents":{"statusCode":204}}}"#
                return (response(200), payload.data(using: .utf8)!)
            }
            return (response(200), playbackTokenJson.data(using: .utf8)!)
        }

        let channel = Channel(id: "ch123", login: "testchannel", displayName: "TestChannel")
        _ = try await manager.startWatching(channel: channel, campaignId: "camp456")

        await fulfillment(of: [heartbeat], timeout: 3)

        let currentSession = await manager.currentSession
        XCTAssertEqual(currentSession?.lastHeartbeatTransport, "Twitch GQL fallback")
        let watchTime = await manager.totalWatchTime
        XCTAssertGreaterThan(watchTime, 0)
        await manager.stopWatching()
    }

    func testRepeatedFailureOfBothHeartbeatTransportsEndsSession() async throws {
        let playbackTokenJson = #"{"data":{"streamPlaybackAccessToken":{"value":"test_token","signature":"test_sig"}}}"#
        let repeatedFailure = expectation(description: "repeated heartbeat failure surfaced")

        MockURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            let response: (Int) -> HTTPURLResponse = { status in
                HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            }

            if url.contains("twitch.tv/testchannel") {
                let html = #"<script>var spade_url = "https://spade.twitch.tv/track";</script>"#
                return (response(200), html.data(using: .utf8)!)
            }
            if url.contains("spade.twitch.tv/track") {
                return (response(500), Data())
            }
            if let body = request.httpBody,
               let rawBody = String(data: body, encoding: .utf8),
               rawBody.contains("SendSpadeEvents") {
                // Use a non-retryable failure here. HTTP 5xx is deliberately retried by the
                // API client and is covered by MiningReliabilityChaosTests; this test isolates
                // the watch manager's consecutive *transport* failure budget.
                return (response(400), Data())
            }
            return (response(200), playbackTokenJson.data(using: .utf8)!)
        }

        manager = WatchSessionManager(
            apiClient: apiClient,
            urlSession: mockSession,
            heartbeatInterval: 0.02,
            heartbeatFailureThreshold: 2,
            runtimeClock: .continuous
        )
        await manager.setUserId("12345")
        await manager.setErrorHandler { error in
            if case .watchSessionFailed(let message) = error,
               message.hasPrefix("Repeated heartbeat delivery failure") {
                repeatedFailure.fulfill()
            }
        }

        let channel = Channel(id: "ch123", login: "testchannel", displayName: "TestChannel")
        _ = try await manager.startWatching(channel: channel, campaignId: "camp456")

        await fulfillment(of: [repeatedFailure], timeout: 3)
        let isWatching = await manager.isWatching
        XCTAssertFalse(isWatching)
        let activeSession = await manager.currentSession
        let currentSession = try XCTUnwrap(activeSession)
        XCTAssertEqual(currentSession.consecutiveHeartbeatFailures, 2)
        if case .error = currentSession.state {
            // Expected terminal state.
        } else {
            XCTFail("Repeated heartbeat failures should end the watch session")
        }
        await manager.stopWatching()
    }
    
    func testStartWatchingReplacesResidualSession() async throws {
        let playbackTokenJson = "{\"data\": {\"streamPlaybackAccessToken\": {\"value\": \"t\", \"signature\": \"s\"}}}"
        MockURLProtocol.stubResponseData = playbackTokenJson.data(using: .utf8)
        
        let channel = Channel(id: "ch1", login: "l1", displayName: "d1")
        _ = try await manager.startWatching(channel: channel, campaignId: "c1")

        let replacement = try await manager.startWatching(channel: channel, campaignId: "c2")
        let currentCampaignId = await manager.currentSession?.campaignId

        XCTAssertEqual(replacement.campaignId, "c2")
        XCTAssertEqual(currentCampaignId, "c2")
    }
    
    func testPauseAndResume() async throws {
        let playbackTokenJson = "{\"data\": {\"streamPlaybackAccessToken\": {\"value\": \"t\", \"signature\": \"s\"}}}"
        MockURLProtocol.stubResponseData = playbackTokenJson.data(using: .utf8)
        
        let channel = Channel(id: "ch1", login: "l1", displayName: "d1")
        _ = try await manager.startWatching(channel: channel, campaignId: "c1")
        
        try await manager.pauseWatching()
        let isWatchingPaused = await manager.isWatching
        XCTAssertEqual(isWatchingPaused, false)
        
        try await manager.resumeWatching()
        let isWatchingResumed = await manager.isWatching
        XCTAssertEqual(isWatchingResumed, true)
    }
}

extension WatchSessionManagerTests {
    func testAuditDeferredPreemptionKeepsWatchingIdentity() async throws {
        MockURLProtocol.stubResponseData = Data(#"{"data":{"user":{"stream":{"id":"123"}},"channel":{"viewerDropCampaigns":[{"id":"next"}]}}}"#.utf8)
        let engine = MinerEngine(clientId: "test", tokenStore: InMemoryTokenStore())
        await engine.auditSetWatchingChannel(apiClient)
        let candidate = Campaign(id: "next", name: "Next", game: Game(id: "g", name: "Game"),
            startDate: Date().addingTimeInterval(-60), endDate: Date().addingTimeInterval(86400),
            drops: [Drop(id: "d", name: "Reward", requiredMinutes: 60)],
            channels: [Channel(id: "222", login: "auditnext", displayName: "Next")], isAccountConnected: true)
        let probe = await engine.selectBestChannel(forGameCandidates: [candidate],
            knownSameGameCampaigns: [candidate], probeOnly: true)
        let selection = try XCTUnwrap(probe)
        XCTAssertEqual(selection.channel.id, "222")
        XCTAssertTrue(MinerEngine.shouldDeferPreemption(remainingMinutesOnActiveDrop: 3, preemptorEndDate: candidate.endDate))
        let actual = await engine.currentSession?.currentChannelId
        let displayed = await engine.getStallState().currentChannelId
        XCTAssertEqual(actual, "111")
        XCTAssertEqual(displayed, actual)
    }

    func testAuditExplicitOfflineDoesNotStartWatch() async throws {
        MockURLProtocol.stubResponseData = Data(#"{"data":{"streamPlaybackAccessToken":{"value":"test","signature":"test"},"user":{"stream":null}}}"#.utf8)
        let watcher = WatchSessionManager(apiClient: apiClient, urlSession: mockSession, autoClaimPointsEnabled: { false })
        do {
            _ = try await watcher.startWatching(channel: Channel(id: "444", login: "auditoffline", displayName: "Offline"),
                campaignId: "campaign")
            XCTFail("An offline channel must be rejected")
        } catch WatchSessionManager.WatchStartError.offline {}
        let watching = await watcher.isWatching
        await watcher.stopWatching()
        XCTAssertFalse(watching, "A successful lookup with stream: null must not publish a watching session")
    }
}

private extension MinerEngine {
    func auditSetWatchingChannel(_ client: TwitchAPIClient) {
        apiClient = client
        dropsService = DropsService(apiClient: client)
        session = MiningSession()
        session?.currentCampaignId = "active"
        session?.currentChannelId = "111"
        currentChannelId = "111"
        currentChannelName = "Active"
        currentChannelLogin = "auditactive"
    }
}

extension WatchSessionManagerTests {
    func testAuditWatchingCallbackMatchesSessionUsedByReconciliation() async throws {
        let campaign = """
        {"id":"audit-live","name":"Live","startAt":"2020-01-01T00:00:00Z","endAt":"2099-01-01T00:00:00Z",
         "game":{"id":"111","name":"Live Game"},"self":{"isAccountConnected":true},
         "timeBasedDrops":[{"id":"live-reward","name":"Pack","requiredMinutesWatched":60}],
         "allow":{"isEnabled":true,"channels":[{"id":"888","login":"auditlive"}]}}
        """
        let body = """
        {"data":{"currentUser":{"dropCampaigns":[\(campaign)]},
         "user":{"stream":{"id":"123"},"dropCampaign":\(campaign)},
         "streamPlaybackAccessToken":{"value":"test","signature":"test"},
         "channel":{"viewerDropCampaigns":[{"id":"audit-live"}]}}}
        """
        MockURLProtocol.stubResponseData = Data(body.utf8)
        let engine = MinerEngine(clientId: "test", tokenStore: InMemoryTokenStore())
        let watcher = WatchSessionManager(apiClient: apiClient, urlSession: mockSession, autoClaimPointsEnabled: { false })
        await engine.auditPrepareLoop(apiClient, watcher: watcher)
        let ready = expectation(description: "Engine emitted watching")
        await engine.setStatusChangeHandler { status in
            if status == .watching { ready.fulfill() }
        }
        let loop = Task { await engine.runMiningLoop() }
        await fulfillment(of: [ready], timeout: 5)
        let state = await engine.currentSession
        let watching = await watcher.isWatching
        loop.cancel()
        await loop.value
        await engine.stop()
        XCTAssertTrue(watching)
        XCTAssertEqual(state?.currentCampaignId, "audit-live")
        XCTAssertEqual(state?.status, .watching)
    }
}

private extension MinerEngine {
    func auditPrepareLoop(_ client: TwitchAPIClient, watcher: WatchSessionManager) {
        apiClient = client
        dropsService = DropsService(apiClient: client)
        watchSessionManager = watcher
        session = MiningSession()
        isRunning = true
    }
}

extension WatchSessionManagerTests {
    private func browserHost(generation: Int) -> Account {
        Account(id: "test-host", username: "host", accessToken: "test", refreshToken: "",
            tokenExpiry: .distantFuture, scopes: [], isOperator: true,
            authenticationContext: .browser(.init(
                clientID: TwitchClientIDs.web, origin: TwitchClientIDs.webOrigin, userAgent: "Test",
                integrityToken: "proof-\(generation)", capturedAt: Date(), expiresAt: .distantFuture,
                sdkCookieValue: "fixture", cookieExpiresAt: .distantFuture, generation: generation
            )))
    }

    func testBrowserRenewalWakesRejectedCampaignScan() async {
        let waiting = expectation(description: "Rejected dashboard entered retry delay")
        let recovered = expectation(description: "Poll succeeded with renewed session")
        let clock = RuntimeClock(nowNanoseconds: { DispatchTime.now().uptimeNanoseconds }) { delay in
            if delay == 300_000_000_000 { waiting.fulfill() }
            try await Task.sleep(nanoseconds: delay)
        }
        let engine = MinerEngine(clientId: "test", tokenStore: InMemoryTokenStore(), runtimeClock: clock)
        await engine.auditPrepareLoop(apiClient, watcher: manager)
        MockURLProtocol.requestHandler = { request in
            let renewed = request.value(forHTTPHeaderField: "Client-Integrity") == "proof-2"
            let body = renewed
                ? #"{"data":{"currentUser":{"dropCampaigns":[]}}}"#
                : #"{"errors":[{"message":"failed integrity check"}],"data":null}"#
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
        }
        await engine.setAccount(browserHost(generation: 1))
        let cleared = expectation(description: "Retry deadline cleared before rescan")
        await engine.setErrorHandler { _ in XCTFail("A rejection must not report a stopped worker") }
        await engine.setOperationalEventHandler { event in
            if event == .integrityRetryAt(nil) { cleared.fulfill() }
            if event == .successfulPoll { recovered.fulfill() }
        }
        let loop = Task { await engine.runMiningLoop() }
        await fulfillment(of: [waiting], timeout: 3)
        await engine.setAccount(browserHost(generation: 2))
        await fulfillment(of: [cleared, recovered], timeout: 3, enforceOrder: true)
        loop.cancel()
        await loop.value
        await engine.stop()
    }

    func testCancellingRejectedScanClearsDeadlineWithoutRestartingWorker() async {
        let engine = MinerEngine(clientId: "test", tokenStore: InMemoryTokenStore())
        await engine.auditPrepareLoop(apiClient, watcher: manager)
        await engine.setAccount(browserHost(generation: 1))
        MockURLProtocol.stubResponseData = Data(#"{"errors":[{"message":"failed integrity check"}]}"#.utf8)
        let waiting = expectation(description: "Published retry deadline")
        let cleared = expectation(description: "Cancelled retry")
        await engine.setOperationalEventHandler { event in
            if case .integrityRetryAt(let deadline) = event {
                if let deadline {
                    XCTAssertEqual(deadline.timeIntervalSinceNow, 300, accuracy: 2)
                    waiting.fulfill()
                } else {
                    cleared.fulfill()
                }
            }
        }
        let loop = Task { await engine.runMiningLoop() }
        await fulfillment(of: [waiting], timeout: 3)
        loop.cancel()
        await fulfillment(of: [cleared], timeout: 3)
        await engine.setAccount(browserHost(generation: 2))
        await loop.value
        let status = await engine.currentSession?.status
        XCTAssertEqual(status, .error)
        await engine.stop()
    }

    func testOverrideFindsANewCampaignWithoutChangingStreamer() async throws {
        let engine = MinerEngine(clientId: "test", tokenStore: InMemoryTokenStore())
        await engine.auditPrepareLoop(apiClient, watcher: manager)
        await engine.setStreamOverride(login: "fixture")
        let channel = Channel(id: "888", login: "fixture", displayName: "Fixture")
        let initial = try await engine.overrideHasEligibleCampaign(on: channel, refresh: false)
        XCTAssertFalse(initial)
        let campaign = """
        {"id":"new-override","name":"New","startAt":"2020-01-01T00:00:00Z","endAt":"2099-01-01T00:00:00Z",
         "game":{"id":"111","name":"Live Game"},"self":{"isAccountConnected":true},
         "timeBasedDrops":[{"id":"new-reward","name":"New pack","requiredMinutesWatched":60}]}
        """
        let body = """
        {"data":{"currentUser":{"dropCampaigns":[\(campaign)]},"user":{"dropCampaign":\(campaign)},
         "channel":{"viewerDropCampaigns":[{"id":"new-override"}]}}}
        """
        MockURLProtocol.stubResponseData = Data(body.utf8)
        let upgraded = try await engine.overrideHasEligibleCampaign(on: channel, refresh: true)
        let login = await engine.streamOverrideLogin
        XCTAssertTrue(upgraded)
        XCTAssertEqual(login, "fixture")
        await engine.stop()
    }
}

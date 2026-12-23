import XCTest
@testable import SwiftMinerCore

/// Issue 14: the directory lists about 100 live streams but one bounded batch covers 30. Which
/// 30 depends on an in-memory offset, so a fresh launch always starts at the top of the list and
/// could go idle with a working stream sitting further down it.
///
/// These drive the real selection path against a stubbed Twitch directory.
final class DirectoryVerificationSweepTests: XCTestCase {
    private var session: URLSession!

    override func setUp() async throws {
        try await super.setUp()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        session = URLSession(configuration: config)
    }

    override func tearDown() async throws {
        MockURLProtocol.requestHandler = nil
        MockURLProtocol.lastRequest = nil
        session.invalidateAndCancel()
        try await super.tearDown()
    }

    func testFreshLaunchFindsAnEligibleStreamBelowTheFirstBatch() async throws {
        // Rank 59 of 100 is where the reporter's working stream sat.
        let twitch = StubDirectory(streamCount: 100, eligibleRanks: [59])
        let engine = await makeEngine(twitch)

        let selection = await engine.selectBestChannel(forGameCandidates: [twitch.campaign()])

        XCTAssertEqual(selection?.channel.id, twitch.channelID(rank: 59))
        XCTAssertEqual(selection?.wasVerified, true)
        XCTAssertEqual(twitch.checked.count, Set(twitch.checked).count, "No stream may be asked about twice in one scan")
        XCTAssertLessThan(twitch.checked.count, 100, "The scan must stop once a batch finds a match")
    }

    func testSearchWithNoMatchChecksEveryStreamOnceBeforeGivingUp() async throws {
        let twitch = StubDirectory(streamCount: 100, eligibleRanks: [])
        let engine = await makeEngine(twitch)
        let log = LogRecorder()
        await engine.setLogMessageHandler { log.append($0) }

        let selection = await engine.selectBestChannel(forGameCandidates: [twitch.campaign()])

        XCTAssertNil(selection)
        XCTAssertEqual(twitch.checked.count, 100)
        XCTAssertEqual(Set(twitch.checked).count, 100)
        XCTAssertTrue(log.contains("Search complete: went through all 100 live channel(s)"))
    }

    func testMatchInTheFirstBatchCostsNoExtraRequests() async throws {
        let twitch = StubDirectory(streamCount: 100, eligibleRanks: [5, 59])
        let engine = await makeEngine(twitch)

        let selection = await engine.selectBestChannel(forGameCandidates: [twitch.campaign()])

        XCTAssertEqual(selection?.channel.id, twitch.channelID(rank: 5))
        XCTAssertLessThanOrEqual(twitch.checked.count, 30)
    }

    /// The probe runs beside a stream that is already earning, so it must stay cheap.
    func testProbeWhileWatchingKeepsToOneBatch() async throws {
        let twitch = StubDirectory(streamCount: 100, eligibleRanks: [59])
        let engine = await makeEngine(twitch)

        let selection = await engine.selectBestChannel(forGameCandidates: [twitch.campaign()], probeOnly: true)

        XCTAssertNil(selection)
        XCTAssertEqual(twitch.checked.count, 30)
    }

    func testRateLimitStopsTheSearch() async throws {
        let twitch = StubDirectory(streamCount: 100, eligibleRanks: [59])
        twitch.onCheck = { count in count == 35 ? 429 : 200 }
        let engine = await makeEngine(twitch)
        let log = LogRecorder()
        await engine.setLogMessageHandler { log.append($0) }

        let selection = await engine.selectBestChannel(forGameCandidates: [twitch.campaign()])

        XCTAssertNil(selection)
        XCTAssertEqual(twitch.checked.count, 35, "Nothing may be sent after Twitch asks for a pause")
        XCTAssertTrue(log.contains("Search incomplete"))
        XCTAssertFalse(log.contains("Search complete"))
    }

    func testOutageDoesNotWidenTheSearch() async throws {
        let twitch = StubDirectory(streamCount: 100, eligibleRanks: [59])
        twitch.onCheck = { _ in 400 }
        let engine = await makeEngine(twitch)

        let selection = await engine.selectBestChannel(forGameCandidates: [twitch.campaign()])

        XCTAssertEqual(twitch.checked.count, 30)
        XCTAssertEqual(selection?.wasVerified, false, "The existing total-outage fallback still applies")
    }

    func testCancellationStopsTheSearch() async throws {
        let twitch = StubDirectory(streamCount: 100, eligibleRanks: [])
        let engine = await makeEngine(twitch)
        let search = TaskBox()
        twitch.onCheck = { count in
            if count == 35 { search.cancel() }
            return 200
        }

        let campaign = twitch.campaign()
        let task = Task { await engine.selectBestChannel(forGameCandidates: [campaign]) }
        search.set { task.cancel() }
        let selection = await task.value

        XCTAssertNil(selection)
        XCTAssertEqual(twitch.checked.count, 35)
    }

    func testRescanRequestInterruptsTheSearch() async throws {
        let twitch = StubDirectory(streamCount: 100, eligibleRanks: [])
        let engine = await makeEngine(twitch)
        twitch.onCheck = { count in
            guard count == 35 else { return 200 }
            let delivered = DispatchSemaphore(value: 0)
            Task {
                await engine.updateFollowedStreamerPriority(enabled: false)
                delivered.signal()
            }
            _ = delivered.wait(timeout: .now() + 5)
            return 200
        }

        let selection = await engine.selectBestChannel(forGameCandidates: [twitch.campaign()])

        XCTAssertNil(selection)
        XCTAssertEqual(twitch.checked.count, 35)
    }

    /// The interrupted search found nothing, so without a prompt second cycle the change would sit
    /// behind the five-minute idle wait.
    func testMiningLoopRescansAtOnceAfterAnInterruptedSearch() async throws {
        let twitch = StubDirectory(streamCount: 100, eligibleRanks: [])
        let engine = await makeEngine(twitch)
        let secondCycle = expectation(description: "second cycle started without the idle wait")
        let cycles = Counter()
        await engine.setLogMessageHandler { line in
            if line.contains("Fetching active campaigns..."), cycles.next() == 2 { secondCycle.fulfill() }
        }
        twitch.onCheck = { count in
            guard count == 35 else { return 200 }
            let delivered = DispatchSemaphore(value: 0)
            Task {
                await engine.updateFollowedStreamerPriority(enabled: false)
                delivered.signal()
            }
            _ = delivered.wait(timeout: .now() + 5)
            return 200
        }

        await engine.markRunning()
        let loop = Task { await engine.runMiningLoop() }
        await fulfillment(of: [secondCycle], timeout: 10)
        loop.cancel()
        await loop.value
        await engine.stop()
    }

    /// Engine 4.50: a live approved channel is tried when Twitch omits the campaign everywhere.
    /// The longer search has to finish first and then still reach that trial.
    func testApprovedChannelTrialStillFollowsAnExhaustedSearch() async throws {
        let twitch = StubDirectory(streamCount: 70, eligibleRanks: [])
        let engine = await makeEngine(twitch)

        let selection = await engine.selectBestChannel(
            forGameCandidates: [twitch.campaign(approvedRanks: 1...70)]
        )

        XCTAssertEqual(selection?.channel.id, twitch.channelID(rank: 1))
        XCTAssertEqual(selection?.wasVerified, false)
        XCTAssertEqual(Set(twitch.checked).count, 70)
    }

    func testSearchNeverChecksStreamsOutsideAnApprovedList() async throws {
        let twitch = StubDirectory(streamCount: 100, eligibleRanks: [5])
        let engine = await makeEngine(twitch)

        // Rank 5 reports the campaign but is not approved for it.
        let approved = 41...100
        _ = await engine.selectBestChannel(forGameCandidates: [twitch.campaign(approvedRanks: approved)])

        XCTAssertEqual(Set(twitch.checked), Set(approved.map { twitch.channelID(rank: $0) }))
    }

    // MARK: - Helpers

    private func makeEngine(_ twitch: StubDirectory) async -> MinerEngine {
        MockURLProtocol.requestHandler = { try twitch.respond(to: $0) }
        let client = TwitchAPIClient(
            authService: TwitchAuthService(clientId: "test", tokenStore: TestTokenStore()),
            clientId: "test",
            session: session,
            requestCoordinator: TwitchRequestCoordinator(maxRequests: 10_000),
            persistsCampaignCaches: false
        )
        let engine = MinerEngine(clientId: "test", tokenStore: InMemoryTokenStore())
        await engine.useStubbedTwitch(client, prioritising: twitch.gameID)
        return engine
    }
}

private extension MinerEngine {
    func markRunning() {
        session = MiningSession()
        isRunning = true
    }

    func useStubbedTwitch(_ client: TwitchAPIClient, prioritising game: String) {
        apiClient = client
        priorityGames = [game]
        dropsService = DropsService(apiClient: client)
    }
}

private final class LogRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    func append(_ line: String) { lock.withLock { lines.append(line) } }
    func contains(_ text: String) -> Bool { lock.withLock { lines.contains { $0.contains(text) } } }
}

private final class TaskBox: @unchecked Sendable {
    private let isSet = DispatchSemaphore(value: 0)
    private var action: (@Sendable () -> Void)?
    func set(_ action: @escaping @Sendable () -> Void) {
        self.action = action
        isSet.signal()
    }
    /// Waits for `set`, since the search can reach the cancelling request first.
    func cancel() {
        guard isSet.wait(timeout: .now() + 5) == .success else { return }
        action?()
    }
}

/// A game directory of `streamCount` live streams in descending viewer order, rank 1 first.
/// Identifiers are unique per instance because directory and liveness lookups are cached
/// process-wide.
private final class StubDirectory: @unchecked Sendable {
    private let lock = NSLock()
    private let token = UUID().uuidString.lowercased().prefix(8)
    private let idBase = Int.random(in: 10_000...900_000) * 1_000
    private let streamCount: Int
    private let eligibleRanks: Set<Int>
    private var checkedIDs: [String] = []
    /// HTTP status for the nth campaign check, counted from 1.
    var onCheck: (@Sendable (Int) -> Int)?

    init(streamCount: Int, eligibleRanks: Set<Int>) {
        self.streamCount = streamCount
        self.eligibleRanks = eligibleRanks
    }

    var campaignID: String { "campaign-\(token)" }
    var gameID: String { "\(idBase)" }
    private var slug: String { "game-\(token)" }

    /// Channels asked for their active campaigns, in order.
    var checked: [String] { lock.withLock { checkedIDs } }

    func channelID(rank: Int) -> String { "\(idBase + rank)" }

    private func login(rank: Int) -> String { "s\(token)x\(rank)" }

    func campaign(approvedRanks: ClosedRange<Int>? = nil) -> Campaign {
        let approved = (approvedRanks.map(Array.init) ?? []).map {
            Channel(id: channelID(rank: $0), login: login(rank: $0), displayName: "Stream \($0)")
        }
        return Campaign(
            id: campaignID, name: "Campaign", game: Game(id: gameID, name: "Game \(token)", slug: slug),
            status: .active, startDate: Date().addingTimeInterval(-60), endDate: Date().addingTimeInterval(86_400),
            drops: [Drop(id: "drop-\(token)", name: "Reward", requiredMinutes: 60)],
            channels: approved, isAccountConnected: true, allowIsEnabled: approvedRanks != nil
        )
    }

    func respond(to request: URLRequest) throws -> (HTTPURLResponse, Data) {
        let body = request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let variables = body?["variables"] as? [String: Any]
        var status = 200
        let payload: [String: Any]
        switch body?["operationName"] as? String {
        case "DirectoryGameRedirect":
            payload = ["data": ["game": ["id": gameID, "slug": slug]]]
        case "DirectoryPage_Game":
            payload = ["data": ["game": ["id": gameID, "streams": ["edges": (1...streamCount).map { rank in
                ["node": [
                    "viewersCount": 10_000 - rank,
                    "broadcaster": ["id": channelID(rank: rank), "login": login(rank: rank), "displayName": "Stream \(rank)"]
                ] as [String: Any]]
            }]] as [String: Any]]]
        case "DropsHighlightService_AvailableDrops":
            let id = variables?["channelID"] as? String ?? ""
            let count = lock.withLock { () -> Int in
                checkedIDs.append(id)
                return checkedIDs.count
            }
            status = onCheck?(count) ?? 200
            let isEligible = eligibleRanks.contains { channelID(rank: $0) == id }
            payload = ["data": ["channel": ["id": id, "viewerDropCampaigns": isEligible ? [["id": campaignID]] : []]]]
        case nil where request.url?.path.hasSuffix("/streams") == true:
            // Helix live-game lookup used by the approved-channel trial.
            payload = ["data": (1...streamCount).map { ["user_id": channelID(rank: $0), "game_id": gameID] }]
        default:
            let campaign: [String: Any] = [
                "id": campaignID, "name": "Campaign", "startAt": "2020-01-01T00:00:00Z", "endAt": "2099-01-01T00:00:00Z",
                "game": ["id": gameID, "name": "Game \(token)", "slug": slug], "self": ["isAccountConnected": true],
                "timeBasedDrops": [["id": "drop-\(token)", "name": "Reward", "requiredMinutesWatched": 60]],
                "allow": ["isEnabled": false, "channels": []]
            ]
            payload = ["data": [
                "currentUser": ["dropCampaigns": [campaign]],
                "user": ["stream": ["id": "1"], "dropCampaign": campaign]
            ]]
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        return (response, try JSONSerialization.data(withJSONObject: payload))
    }
}

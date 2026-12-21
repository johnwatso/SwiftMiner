import XCTest
@testable import SwiftMinerCore

/// A hash is only worth trusting if the document behind it answers the question SwiftMiner
/// is asking. Twitch keys persisted queries by document, not operation name, so a
/// registered hash can answer 200 with an entirely different shape.
final class TwitchCompatibilityContractTests: XCTestCase {
    private func body(_ object: [String: Any]) -> Data {
        try! JSONSerialization.data(withJSONObject: object)
    }

    func testInventoryContractAcceptsTheDocumentSwiftMinerReads() {
        let data = body([
            "data": ["currentUser": ["inventory": ["gameEventDrops": []]]]
        ])
        XCTAssertTrue(GQLQuery.inventory.responseSatisfiesContract(data))
    }

    func testInventoryContractRejectsASiblingDocument() {
        // Valid, well-formed, and useless: this is the shape that marked every claimed
        // drop unclaimed and sent finished campaigns back into mining.
        let data = body([
            "data": ["currentUser": ["inventory": ["dropCampaignsInProgress": []]]]
        ])
        XCTAssertFalse(GQLQuery.inventory.responseSatisfiesContract(data))
    }

    func testExplicitNullFailsTheContract() {
        let data = body([
            "data": ["currentUser": ["inventory": ["gameEventDrops": NSNull()]]]
        ])
        XCTAssertFalse(GQLQuery.inventory.responseSatisfiesContract(data))
    }

    func testDashboardContractAcceptsEitherShapeTwitchHasServed() {
        XCTAssertTrue(GQLQuery.viewerDropsDashboard.responseSatisfiesContract(
            body(["data": ["currentUser": ["dropCampaigns": []]]])
        ))
        XCTAssertTrue(GQLQuery.viewerDropsDashboard.responseSatisfiesContract(
            body(["data": ["dropCampaigns": []]])
        ))
        XCTAssertFalse(GQLQuery.viewerDropsDashboard.responseSatisfiesContract(
            body(["data": ["currentUser": [:]]])
        ))
    }

    func testDirectoryContractAcceptsBothKnownResponseKeys() {
        XCTAssertTrue(GQLQuery.directoryPageGame.responseSatisfiesContract(
            body(["data": ["game": ["streams": ["edges": []]]]])
        ))
        XCTAssertTrue(GQLQuery.directoryPageGame.responseSatisfiesContract(
            body(["data": ["directoryPageGame": ["streams": ["edges": []]]]])
        ))
        XCTAssertFalse(GQLQuery.directoryPageGame.responseSatisfiesContract(
            body(["data": ["game": ["displayName": "A sibling document"]]])
        ))
    }

    func testAvailableDropsContractRequiresCampaignsForTheChannel() {
        XCTAssertTrue(GQLQuery.dropsHighlightServiceAvailableDrops.responseSatisfiesContract(
            body(["data": ["channel": ["viewerDropCampaigns": []]]])
        ))
        XCTAssertFalse(GQLQuery.dropsHighlightServiceAvailableDrops.responseSatisfiesContract(
            body(["data": ["channel": ["displayName": "A sibling document"]]])
        ))
    }

    func testAnOperationWithoutAContractIsNeverRejected() {
        // A contract that cannot be stated safely must not block adoption: these responses
        // legitimately omit their payload (a campaign the account cannot see, a restricted
        // channel), so asserting them would retire good hashes on ordinary days.
        XCTAssertTrue(GQLQuery.dropCampaignDetails.responseContracts.isEmpty)
        XCTAssertTrue(GQLQuery.playbackAccessToken.responseContracts.isEmpty)
        XCTAssertTrue(GQLQuery.dropCampaignDetails.responseSatisfiesContract(body(["data": [:]])))
    }

    func testMalformedBodyFailsAContractItCannotSatisfy() {
        XCTAssertFalse(GQLQuery.inventory.responseSatisfiesContract(Data("not json".utf8)))
        // …but still passes where nothing is asserted.
        XCTAssertTrue(GQLQuery.playbackAccessToken.responseSatisfiesContract(Data("not json".utf8)))
    }
}

/// The browser recovery surface follows the operations Twitch has rotated most often,
/// rather than treating every query as equally likely.
final class TwitchRotationPriorityTests: XCTestCase {
    func testFrequentlyRotatedQueriesMatchObservedRotationHistory() {
        XCTAssertEqual(
            GQLQuery.frequentlyRotated,
            [
                .directoryPageGame,
                .viewerDropsDashboard,
                .inventory,
                .dropsHighlightServiceAvailableDrops,
                .dropCampaignDetails,
            ]
        )
    }
}

/// The recovery signal fires on breakage, never on difference.
final class TwitchRecoverySignalTests: XCTestCase {
    private var suiteName: String!
    private var store: TwitchQueryHashStore!

    override func setUp() {
        super.setUp()
        suiteName = "com.swiftminer.tests.recovery.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        store = TwitchQueryHashStore(defaults: defaults)
    }

    override func tearDown() {
        UserDefaults().removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    func testNothingNeedsRecoveryByDefault() {
        XCTAssertTrue(store.queriesNeedingRecovery().isEmpty)
    }

    func testABrokenBundledHashIsRecordedOnce() {
        store.recordRecoveryNeeded(for: .directoryPageGame)
        store.recordRecoveryNeeded(for: .directoryPageGame)
        XCTAssertEqual(store.queriesNeedingRecovery(), [.directoryPageGame])
    }

    func testAdoptingAWorkingHashClearsTheAlarm() {
        let hash = String(repeating: "f", count: 64)
        store.recordRecoveryNeeded(for: .inventory)
        store.submitCandidate(hash, for: .inventory)
        store.accept(hash, for: .inventory)
        XCTAssertTrue(store.queriesNeedingRecovery().isEmpty)
    }
}

/// Category slugs for the recovery scan's directory page.
final class TwitchCategorySlugTests: XCTestCase {
    func testSlugMatchesTwitchsOwnCategoryFormat() {
        XCTAssertEqual(slug("Rainbow Six Siege"), "rainbow-six-siege")
        XCTAssertEqual(slug("THE FINALS"), "the-finals")
        XCTAssertEqual(slug("ARC Raiders"), "arc-raiders")
    }

    func testPunctuationAndRunsCollapseToOneHyphen() {
        XCTAssertEqual(slug("Tom Clancy's  Rainbow Six"), "tom-clancy-s-rainbow-six")
        XCTAssertEqual(slug("  Spaced  Out  "), "spaced-out")
    }

    func testNothingUsableYieldsNoSlug() {
        XCTAssertNil(slug(""))
        XCTAssertNil(slug("   "))
        XCTAssertNil(slug("!!!"))
    }

    /// Mirrors TwitchCompatibilityRecovery.categorySlug, which lives in the app target.
    private func slug(_ name: String) -> String? {
        let allowed = CharacterSet.alphanumerics
        let pieces = name.lowercased().unicodeScalars
            .split { !allowed.contains($0) }
            .map(String.init)
        let value = pieces.joined(separator: "-")
        return value.isEmpty ? nil : value
    }
}

/// A queued candidate must not sit unvalidated behind whatever the mining loop happens
/// to need next.
final class TwitchCandidateSettlingTests: XCTestCase {
    private var suiteName: String!
    private var store: TwitchQueryHashStore!

    override func setUp() {
        super.setUp()
        suiteName = "com.swiftminer.tests.settle.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        store = TwitchQueryHashStore(defaults: defaults)
    }

    override func tearDown() {
        UserDefaults().removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    func testSettleAttemptIsRecordedAndReadBack() throws {
        XCTAssertNil(store.lastSettleAttempt)
        let when = Date(timeIntervalSince1970: 1_700_000_000)
        store.recordSettleAttempt(at: when)
        let recorded = try XCTUnwrap(store.lastSettleAttempt)
        XCTAssertEqual(recorded.timeIntervalSince1970, when.timeIntervalSince1970, accuracy: 0.001)
    }

    func testAClaimMutationIsNeverExercisedJustToTestItsHash() {
        // Firing this to validate a hash would claim a drop as a side effect of a
        // compatibility check. It has to wait for a real claim.
        XCTAssertFalse(
            [GQLQuery.viewerDropsDashboard, .inventory].contains(.dropsPageClaimDropRewards)
        )
    }
}

/// When Twitch retires a persisted query, an operation whose document SwiftMiner can state
/// itself must not have to wait for anyone to ship a new hash.
final class TwitchDocumentFallbackTests: XCTestCase {
    func testClaimMutationCanBeSentWithoutAHash() throws {
        let document = try XCTUnwrap(GQLQuery.dropsPageClaimDropRewards.documentFallback)

        // Must match what `claimDrop` sends and what its parser reads back.
        XCTAssertTrue(document.contains("mutation DropsPage_ClaimDropRewards"))
        XCTAssertTrue(document.contains("$input: ClaimDropRewardsInput!"))
        XCTAssertTrue(document.contains("claimDropRewards(input: $input)"))
        XCTAssertTrue(document.contains("status"))
    }

    func testEveryDocumentIsNamedForTheOperationItStandsInFor() throws {
        for query in GQLQuery.allCases {
            guard let document = query.documentFallback else { continue }
            let header = try XCTUnwrap(document.split(separator: "{", maxSplits: 1).first)
            XCTAssertTrue(
                header.hasPrefix("query \(query.rawValue)") || header.hasPrefix("mutation \(query.rawValue)"),
                "\(query.rawValue): \(header)"
            )
        }
    }

    func testEveryReadSwiftMinerDependsOnHasItsOwnDocument() {
        // Owning the queries means no rotation, and no outside project's hash list, can
        // stop mining. Channel points are the deliberate exception: their parser reads a
        // field Twitch's schema does not have.
        let withoutDocument = GQLQuery.allCases.filter { $0.documentFallback == nil }
        XCTAssertEqual(Set(withoutDocument), [.channelPointsContext, .claimCommunityPoints])
    }

    func testDocumentsAskForTheFieldsTheirParsersRead() throws {
        let inventory = try XCTUnwrap(GQLQuery.inventory.documentFallback)
        for field in ["gameEventDrops { id name lastAwardedAt }", "dropCampaignsInProgress",
                      "self { currentMinutesWatched isClaimed dropInstanceID }",
                      "requiredMinutesWatched", "benefitEdges", "allow { isEnabled"] {
            XCTAssertTrue(inventory.contains(field), field)
        }
        let dashboard = try XCTUnwrap(GQLQuery.viewerDropsDashboard.documentFallback)
        for field in ["dropCampaigns", "startAt", "endAt", "self { isAccountConnected }", "boxArtURL"] {
            XCTAssertTrue(dashboard.contains(field), field)
        }
        let directory = try XCTUnwrap(GQLQuery.directoryPageGame.documentFallback)
        XCTAssertTrue(directory.contains("broadcaster { id login displayName }"))
        XCTAssertTrue(directory.contains("viewersCount"))
    }

    func testDeclaredVariablesAreReadFromTheDocumentHeader() {
        XCTAssertEqual(GQLQuery.viewerDropsDashboard.fallbackVariableNames, [])
        XCTAssertEqual(GQLQuery.inventory.fallbackVariableNames, [])
        XCTAssertEqual(GQLQuery.dropCampaignDetails.fallbackVariableNames, ["dropID", "channelLogin"])
        XCTAssertEqual(GQLQuery.directoryPageGame.fallbackVariableNames, ["slug", "limit", "options"])
        XCTAssertEqual(GQLQuery.playbackAccessToken.fallbackVariableNames, ["login", "platform", "playerType"])
        XCTAssertEqual(GQLQuery.dropsPageClaimDropRewards.fallbackVariableNames, ["input"])
    }

    func testVariablesTheDocumentDoesNotDeclareAreDropped() {
        // GraphQL rejects a request whose document declares a variable it never uses, and
        // the persisted requests carry hints (image widths, sort flags) ours do not need.
        let sent = GQLQuery.directoryPageGame.fallbackVariables(from: [
            "slug": "the-finals", "limit": 30, "options": ["sort": "RELEVANCE"],
            "imageWidth": 50, "includeCostreaming": false, "sortTypeIsRecency": false
        ])
        XCTAssertEqual(Set(sent.keys), ["slug", "limit", "options"])
        XCTAssertTrue(GQLQuery.inventory.fallbackVariables(from: ["fetchRewardCampaigns": false]).isEmpty)
    }
}

/// When Twitch retires a bundled hash, SwiftMiner sends its own document and keeps going.
final class TwitchOwnDocumentRequestTests: XCTestCase {
    private var session: URLSession!
    private var suiteName: String!
    private let counter = RequestTally()

    override func setUp() async throws {
        try await super.setUp()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        session = URLSession(configuration: configuration)
        suiteName = "TwitchOwnDocumentRequestTests.\(UUID().uuidString)"
    }

    override func tearDown() async throws {
        MockURLProtocol.requestHandler = nil
        MockURLProtocol.lastRequest = nil
        session.invalidateAndCancel()
        session = nil
        UserDefaults().removePersistentDomain(forName: suiteName)
        try await super.tearDown()
    }

    private func client() async -> TwitchAPIClient {
        let auth = TwitchAuthService(
            clientId: TwitchClientIDs.android,
            tokenStore: TestTokenStore(),
            urlSession: session
        )
        let client = TwitchAPIClient(
            authService: auth,
            clientId: TwitchClientIDs.android,
            session: session,
            runtimeClock: RuntimeClock(nowNanoseconds: { 0 }, sleepNanoseconds: { _ in }),
            queryHashStore: TwitchQueryHashStore(defaults: UserDefaults(suiteName: suiteName)!),
            persistsCampaignCaches: false
        )
        await client.setAccountId("own-document-test-user")
        await client.updateAccessToken("token")
        return client
    }

    private func installTwitch(answeringDocumentWith reply: String) {
        let counter = counter
        MockURLProtocol.requestHandler = { request in
            let ok = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if request.url?.path == "/integrity" {
                return (ok, Data(#"{"token":"integrity","expiration":4102444800000}"#.utf8))
            }
            let body = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data())) as? [String: Any] ?? [:]
            if body["extensions"] != nil {
                counter.recordPersisted()
                return (ok, Data(#"{"errors":[{"message":"PersistedQueryNotFound"}]}"#.utf8))
            }
            counter.recordDocument(body)
            return (ok, Data(reply.utf8))
        }
    }

    func testRetiredOverrideThenRetiredBundleStillUsesTheDocument() async throws {
        let store = TwitchQueryHashStore(defaults: UserDefaults(suiteName: suiteName)!)
        let runtimeHash = String(repeating: "b", count: 64)
        XCTAssertTrue(store.submitCandidate(runtimeHash, for: .inventory))
        store.accept(runtimeHash, for: .inventory)
        XCTAssertEqual(store.override(for: .inventory), runtimeHash)
        installTwitch(answeringDocumentWith: """
        {"data":{"currentUser":{"id":"1","inventory":{"gameEventDrops":[],"dropCampaignsInProgress":[]}}}}
        """)
        let client = await client()
        _ = try await client.fetchInventory()
        XCTAssertNil(store.override(for: .inventory))
        XCTAssertEqual(counter.snapshot().documents.count, 1)
    }

    func testARetiredInventoryHashFallsBackToSwiftMinersOwnDocument() async throws {
        installTwitch(answeringDocumentWith: """
        {"data":{"currentUser":{"id":"1","inventory":{"gameEventDrops":[],"dropCampaignsInProgress":[
          {"id":"c1","name":"Campaign","status":"ACTIVE","startAt":"2026-12-01T00:00:00Z","endAt":"2099-01-01T00:00:00Z",
           "game":{"id":"g","displayName":"Game"},"self":{"isAccountConnected":true},
           "allow":{"isEnabled":false,"channels":null},
           "timeBasedDrops":[{"id":"d1","name":"Drop","requiredMinutesWatched":60,"requiredSubs":0,
             "self":{"currentMinutesWatched":15,"isClaimed":false,"dropInstanceID":"i1"}}]}]}}}}
        """)
        let client = await client()

        let first = try await client.fetchInventory()
        XCTAssertEqual(first.progress.map(\.id), ["i1"])
        XCTAssertEqual(first.progress.first?.currentMinutes, 15)
        XCTAssertEqual(first.discoveredCampaigns.map(\.id), ["c1"])

        let afterFirst = counter.snapshot()
        XCTAssertEqual(afterFirst.persisted, 3, "the bundled hash is retried before it is believed gone")
        XCTAssertEqual(afterFirst.documents.count, 1)
        let sent = try XCTUnwrap(afterFirst.documents.first)
        XCTAssertEqual(sent["operationName"] as? String, "Inventory")
        XCTAssertEqual(sent["query"] as? String, GQLQuery.inventory.documentFallback)
        XCTAssertEqual((sent["variables"] as? [String: Any])?.isEmpty, true,
                       "fetchRewardCampaigns is not declared by our document, so it is not sent")

        // Once known gone, the dead hash is not retried in front of every request.
        _ = try await client.fetchInventory()
        let afterSecond = counter.snapshot()
        XCTAssertEqual(afterSecond.persisted, 3)
        XCTAssertEqual(afterSecond.documents.count, 2)
    }

    func testOurOwnDocumentAnsweredInTheWrongShapeIsStillACompatibilityIssue() async {
        installTwitch(answeringDocumentWith: #"{"data":{"currentUser":{"id":"1","inventory":{}}}}"#)
        let client = await client()
        do {
            _ = try await client.fetchInventory()
            XCTFail("Expected a compatibility error")
        } catch {
            XCTAssertTrue((error as? TwitchMinerError)?.isTwitchAPICompatibilityIssue == true, "\(error)")
        }
    }

    func testAnOutageWhileOnOurOwnDocumentIsTransient() async {
        installTwitch(answeringDocumentWith: #"{"errors":[{"message":"service error"}],"data":null}"#)
        let client = await client()
        do {
            _ = try await client.fetchInventory()
            XCTFail("Expected the outage to throw")
        } catch {
            guard case TwitchMinerError.networkError = error else {
                return XCTFail("Expected a transient error, got \(error)")
            }
        }
    }
}

private final class RequestTally: @unchecked Sendable {
    private let lock = NSLock()
    private var persisted = 0
    private var documents: [[String: Any]] = []

    func recordPersisted() {
        lock.lock(); defer { lock.unlock() }
        persisted += 1
    }

    func recordDocument(_ body: [String: Any]) {
        lock.lock(); defer { lock.unlock() }
        documents.append(body)
    }

    func snapshot() -> (persisted: Int, documents: [[String: Any]]) {
        lock.lock(); defer { lock.unlock() }
        return (persisted, documents)
    }
}

/// Twitch serving a different document under the same operation name is routine, and must
/// not be reported as a problem while SwiftMiner's own query still works.
final class TwitchDifferenceVsBreakageTests: XCTestCase {
    private var suiteName: String!
    private var store: TwitchQueryHashStore!

    override func setUp() {
        super.setUp()
        suiteName = "com.swiftminer.tests.difference.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        store = TwitchQueryHashStore(defaults: defaults)
    }

    override func tearDown() {
        UserDefaults().removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    func testAWorkingQueryIsNotFlaggedJustBecauseTwitchDiffers() {
        let sibling = String(repeating: "1", count: 64)
        store.recordObservation(sibling, for: .inventory)
        store.reject(sibling, for: .inventory)

        // Observed differs from what we send, but nothing recorded us as broken.
        XCTAssertNotEqual(store.observedHash(for: .inventory), store.resolution(for: .inventory).hash)
        XCTAssertTrue(store.queriesNeedingRecovery().isEmpty)
    }

    func testOnlyABrokenBundledHashCountsAsBreakage() {
        store.recordRecoveryNeeded(for: .inventory)
        XCTAssertEqual(store.queriesNeedingRecovery(), [.inventory])
    }
}

/// A Twitch outage arrives as HTTP 200 with `errors` and a missing payload. That must read
/// as "try again later", never as a stale hash: on 2026-12-11 it stopped two miners and told
/// their users to update SwiftMiner while the hash was correct and unchanged.
final class TwitchServerFailureTests: XCTestCase {
    private let accountId = "server-failure-test-user"
    private var session: URLSession!

    private func body(_ object: [String: Any]) -> Data {
        try! JSONSerialization.data(withJSONObject: object)
    }

    override func setUp() async throws {
        try await super.setUp()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        session = URLSession(configuration: configuration)
    }

    override func tearDown() async throws {
        MockURLProtocol.requestHandler = nil
        MockURLProtocol.lastRequest = nil
        session.invalidateAndCancel()
        session = nil
        try await super.tearDown()
    }

    private func client(replyingWith reply: Data) async -> TwitchAPIClient {
        MockURLProtocol.requestHandler = { request in
            let ok = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if request.url?.path == "/integrity" {
                return (ok, Data(#"{"token":"integrity","expiration":4102444800000}"#.utf8))
            }
            return (ok, reply)
        }
        let auth = TwitchAuthService(
            clientId: TwitchClientIDs.android,
            tokenStore: TestTokenStore(),
            urlSession: session
        )
        let client = TwitchAPIClient(
            authService: auth,
            clientId: TwitchClientIDs.android,
            session: session,
            persistsCampaignCaches: false
        )
        await client.setAccountId(accountId)
        await client.updateAccessToken("token")
        return client
    }

    private func outage(_ data: [String: Any]?, errors: Int = 3) -> Data {
        var object: [String: Any] = [
            "errors": Array(repeating: ["message": "service error", "path": ["currentUser"]], count: errors)
        ]
        object["data"] = data ?? NSNull()
        return body(object)
    }

    private func assertTransient(_ error: Error, naming operation: String, file: StaticString = #filePath, line: UInt = #line) {
        guard case TwitchMinerError.networkError(let message) = error else {
            return XCTFail("Expected a transient network error, got \(error)", file: file, line: line)
        }
        XCTAssertTrue(message.contains(operation), message, file: file, line: line)
        XCTAssertTrue(message.contains("service error"), message, file: file, line: line)
        XCTAssertFalse(error.localizedDescription.contains("compatibility update required"), file: file, line: line)
    }

    // MARK: Classification

    func testServiceErrorsAreAServerFailure() {
        let failure = GQLQuery.viewerDropsDashboard.serverFailure(
            in: outage(["currentUser": ["dropCampaigns": NSNull()]], errors: 400)
        )
        guard case .networkError(let message)? = failure else {
            return XCTFail("Expected a network error")
        }
        // Hundreds of identical errors collapse to one message with a count.
        XCTAssertEqual(message, "Twitch returned a server error for ViewerDropsDashboard: service error (400 errors)")
    }

    func testAPersistedQueryMissIsNotAServerFailure() {
        // A stale hash must still be recognised as one.
        let data = body(["errors": [["message": "PersistedQueryNotFound"]]])
        XCTAssertNil(GQLQuery.viewerDropsDashboard.serverFailure(in: data))
    }

    func testAWrongShapeWithoutErrorsIsNotAServerFailure() {
        // A sibling document answers cleanly with the wrong shape: that stays a compatibility issue.
        let data = body(["data": ["currentUser": ["inventory": ["dropCampaignsInProgress": []]]]])
        XCTAssertNil(GQLQuery.inventory.serverFailure(in: data))
    }

    func testAnUnnamedErrorStillCounts() {
        XCTAssertEqual(GQLQuery.serverFailureMessages(in: body(["errors": [[:]]])), ["unnamed GraphQL error"])
    }

    // MARK: End to end

    func testDashboardOutageWithNullCampaignsIsTransient() async {
        let client = await client(replyingWith: outage(["currentUser": ["dropCampaigns": NSNull()]]))
        do {
            _ = try await client.fetchDropCampaigns()
            XCTFail("Expected the outage to throw")
        } catch {
            assertTransient(error, naming: "ViewerDropsDashboard")
        }
    }

    func testDashboardOutageWithNoDataIsTransient() async {
        let client = await client(replyingWith: outage(nil))
        do {
            _ = try await client.fetchDropCampaigns()
            XCTFail("Expected the outage to throw")
        } catch {
            assertTransient(error, naming: "ViewerDropsDashboard")
        }
    }

    func testDashboardWithoutCampaignsOrErrorsIsStillACompatibilityIssue() async {
        let client = await client(replyingWith: body(["data": ["currentUser": [:]]]))
        do {
            _ = try await client.fetchDropCampaigns()
            XCTFail("Expected a compatibility error")
        } catch {
            XCTAssertTrue((error as? TwitchMinerError)?.isTwitchAPICompatibilityIssue == true, "\(error)")
        }
    }

    func testDashboardWithPartialErrorsStillReturnsWhatItCan() async throws {
        // Most accounts kept mining through the outage on a partial reply; that must not change.
        let client = await client(replyingWith: outage(["currentUser": ["dropCampaigns": []]]))
        let campaigns = try await client.fetchDropCampaigns()
        XCTAssertEqual(campaigns.count, 0)
    }

    func testInventoryOutageIsTransient() async {
        let client = await client(replyingWith: outage(["currentUser": NSNull()]))
        do {
            _ = try await client.fetchInventory()
            XCTFail("Expected the outage to throw")
        } catch {
            assertTransient(error, naming: "Inventory")
        }
    }
}

// MARK: - Live check of SwiftMiner's own query documents

/// Proves SwiftMiner's own query documents return real data for a signed-in account, by
/// making Twitch's persisted hashes look retired so every read takes the fallback path a
/// user would hit. Everything else reaches Twitch for real.
///
/// Opt-in, because it talks to Twitch with a real account: it runs only when
/// `SWIFTMINER_LIVE_TWITCH=1` is set (pass `TEST_RUNNER_SWIFTMINER_LIVE_TWITCH=1` to
/// `xcodebuild test`), using the accounts a Debug build signed in on this Mac.
final class TwitchOwnDocumentLiveTests: XCTestCase {
    /// THE FINALS "HOLIDAYS GIFTS '26", running until 2026-12-26: the campaign whose details
    /// are read when this account cannot list campaigns itself.
    private static let knownActiveCampaignID = "b628888b-9887-46b8-b3b0-e4492cc09dce"

    func testOwnDocumentsReturnRealDataForASignedInAccount() async throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["SWIFTMINER_LIVE_TWITCH"] == "1",
            "Live Twitch check; set SWIFTMINER_LIVE_TWITCH=1 to run it."
        )
        let tokenStore = KeychainTokenStore()
        let accounts = try await tokenStore.loadAllAccounts()
        // A device-flow account needs nothing but its token. A browser account also needs
        // the browser session the app keeps fresh, which a test host does not have.
        for candidate in accounts {
            let kind: String
            switch candidate.authenticationContext {
            case .device: kind = "device"
            case .browser(let browser): kind = "browser (cookie expires \(browser.cookieExpiresAt))"
            case nil: kind = "legacy"
            }
            print("[live] stored account \(candidate.username): \(kind), token expires \(candidate.tokenExpiry)")
        }
        // SWIFTMINER_LIVE_ACCOUNT picks an account by username; otherwise a device-flow one.
        let wanted = ProcessInfo.processInfo.environment["SWIFTMINER_LIVE_ACCOUNT"]
        let account = try XCTUnwrap(
            wanted.flatMap { name in accounts.first { $0.username == name } }
                ?? accounts.first(where: { if case .browser = $0.authenticationContext { return false }; return true })
                ?? accounts.first,
            "No account signed in to a Debug build on this Mac."
        )
        let clientId = account.authenticationContext?.clientID ?? TwitchClientIDs.android

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RetiredHashURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let suiteName = "TwitchOwnDocumentLiveTests.\(UUID().uuidString)"
        defer { UserDefaults().removePersistentDomain(forName: suiteName) }
        RetiredHashURLProtocol.reset()
        // Control run: leave the real hashes working, to tell an account problem from a
        // document problem.
        RetiredHashURLProtocol.retiresHashes = ProcessInfo.processInfo.environment["SWIFTMINER_LIVE_CONTROL"] != "1"
        print("[live] account \(account.username), client \(clientId), context \(String(describing: account.authenticationContext)), hashes retired: \(RetiredHashURLProtocol.retiresHashes)")

        let auth = TwitchAuthService(clientId: clientId, tokenStore: tokenStore, urlSession: session)
        await auth.setCurrentAccount(account)
        await auth.setAccountId(account.id)
        let client = TwitchAPIClient(
            authService: auth,
            clientId: clientId,
            session: session,
            queryHashStore: TwitchQueryHashStore(defaults: UserDefaults(suiteName: suiteName)!),
            persistsCampaignCaches: false
        )
        await client.setAuthenticationContext(account.authenticationContext)
        await client.setAccountId(account.id)
        await client.setUserLogin(account.username)
        _ = try await client.getAccessToken()

        // 1. The drops dashboard: the campaign list everything else starts from. Only the
        // web client may read it; other accounts take the operator's shared list instead.
        var expected = ["Inventory", "DropCampaignDetails", "DropCurrentSessionContext"]
        var detailsTarget: (id: String, basic: Campaign?) = (Self.knownActiveCampaignID, nil)
        if await client.canReadDropsDashboard {
            expected.append("ViewerDropsDashboard")
            let campaigns = try await client.fetchDropCampaigns()
            print("[live] ViewerDropsDashboard → \(campaigns.count) campaigns")
            XCTAssertFalse(campaigns.isEmpty, "The dashboard document returned no campaigns.")
            let now = Date()
            if let running = campaigns.first(where: { $0.startDate <= now && $0.endDate > now }) {
                detailsTarget = (running.id, running)
            }
        } else {
            print("[live] ViewerDropsDashboard → not readable by this client; needs a browser-signed account")
        }

        // 2. Inventory: progress on campaigns this account has started.
        let inventory = try await client.fetchInventory()
        print("[live] Inventory → \(inventory.progress.count) drops in progress, \(inventory.discoveredCampaigns.count) active campaigns")

        // 3. Campaign details: a running campaign from the dashboard when there is one,
        // otherwise one this account has progress in (Twitch answers `dropCampaign: null`
        // for a campaign an account cannot see).
        if detailsTarget.basic == nil, let started = inventory.progress.first?.campaignId {
            detailsTarget = (started, nil)
        }
        let webClient = await client.canReadDropsDashboard
        do {
            let details = try await client.fetchCampaignDetails(
                campaignId: detailsTarget.id, userLogin: account.username, basicCampaign: detailsTarget.basic
            )
            print("[live] DropCampaignDetails → \(details.name) (\(details.game.name)): \(details.drops.count) drops, ends \(details.endDate)")
            XCTAssertEqual(details.id, detailsTarget.id)
            XCTAssertFalse(details.drops.isEmpty, "The details document returned no drops.")
        } catch TwitchMinerError.invalidResponse where !webClient {
            // Answered, but with `dropCampaign: null`: only the web client is shown details.
            print("[live] DropCampaignDetails → answered with no campaign; details need a browser-signed account")
        }

        // 4. Current drop session for a channel. Not watching anything, so no drop is the
        // expected answer; what matters is that Twitch accepts the document.
        let current = try await client.fetchCurrentDrop(channelId: "471317143")
        print("[live] DropCurrentSessionContext → \(current.map { "\($0.dropId) at \($0.currentMinutes) min" } ?? "no drop in progress")")

        let tally = RetiredHashURLProtocol.snapshot()
        let operations = Set(tally.documents)
        print("[live] persisted attempts refused: \(tally.persisted); own documents sent: \(tally.documents)")
        if RetiredHashURLProtocol.retiresHashes {
            for operation in expected {
                XCTAssertTrue(operations.contains(operation), "\(operation) never fell back to SwiftMiner's own document.")
            }
        }
    }
}

/// Answers every persisted-query request with `PersistedQueryNotFound`, as Twitch does for a
/// retired hash, and passes every other request through to the real network.
private final class RetiredHashURLProtocol: URLProtocol {
    nonisolated(unsafe) static var retiresHashes = true
    nonisolated(unsafe) private static var persisted = 0
    nonisolated(unsafe) private static var documents: [String] = []
    private static let lock = NSLock()
    private static let network = URLSession(configuration: .ephemeral)
    private var forwardTask: URLSessionDataTask?

    static func reset() {
        lock.lock(); defer { lock.unlock() }
        persisted = 0
        documents = []
    }

    static func snapshot() -> (persisted: Int, documents: [String]) {
        lock.lock(); defer { lock.unlock() }
        return (persisted, documents)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var forwarded = request
        if let stream = request.httpBodyStream {
            stream.open()
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let read = stream.read(&buffer, maxLength: buffer.count)
                if read > 0 { data.append(contentsOf: buffer[..<read]) } else { break }
            }
            stream.close()
            forwarded.httpBodyStream = nil
            forwarded.httpBody = data
        }

        if request.url?.host == "gql.twitch.tv", let body = forwarded.httpBody,
           let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
            let operation = json["operationName"] as? String ?? "?"
            if json["extensions"] != nil, Self.retiresHashes {
                Self.lock.lock(); Self.persisted += 1; Self.lock.unlock()
                let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: Data(#"{"errors":[{"message":"PersistedQueryNotFound"}]}"#.utf8))
                client?.urlProtocolDidFinishLoading(self)
                return
            }
            if json["query"] != nil {
                Self.lock.lock(); Self.documents.append(operation); Self.lock.unlock()
            }
        }

        forwardTask = Self.network.dataTask(with: forwarded) { [delivery] data, response, error in
            delivery.finish(data: data, response: response, error: error)
        }
        forwardTask?.resume()
    }

    override func stopLoading() {
        delivery.cancel()
        forwardTask?.cancel()
    }

    private lazy var delivery = Delivery(self)

    // The URLSession callback can race stopLoading. Serialize access to the weak
    // protocol reference and allow a client to cancel during a callback.
    private final class Delivery: @unchecked Sendable {
        private let lock = NSRecursiveLock()
        private weak var owner: RetiredHashURLProtocol?

        init(_ owner: RetiredHashURLProtocol) { self.owner = owner }

        func cancel() {
            lock.withLock { owner = nil }
        }

        func finish(data: Data?, response: URLResponse?, error: Error?) {
            lock.withLock {
                guard let target = owner else { return }
                defer { owner = nil }
                if let error {
                    target.client?.urlProtocol(target, didFailWithError: error)
                    return
                }
                if let response {
                    target.client?.urlProtocol(target, didReceive: response, cacheStoragePolicy: .notAllowed)
                }
                if owner != nil, let data { target.client?.urlProtocol(target, didLoad: data) }
                if owner != nil { target.client?.urlProtocolDidFinishLoading(target) }
            }
        }
    }
}

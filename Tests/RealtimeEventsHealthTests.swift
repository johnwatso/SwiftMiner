import XCTest
@testable import SwiftMinerCore

/// Real-time drop progress rides Twitch's legacy PubSub edge. Mining survives without it — the
/// reconcile tick keeps progress correct — but a transport that dies quietly is exactly what
/// once let a whole fleet look healthy while earning nothing, so a sustained outage has to be
/// reported and withdrawn.
final class RealtimeEventsHealthTests: XCTestCase {
    func testStoppingMinerDisconnectsRealtimeTransportWithoutReportingAnOutage() async throws {
        try await assertRealtimeTransportStops(requiresReauthentication: false)
    }

    func testReauthenticationPauseDisconnectsRealtimeTransportWithoutReportingAnOutage() async throws {
        try await assertRealtimeTransportStops(requiresReauthentication: true)
    }

    private func assertRealtimeTransportStops(requiresReauthentication: Bool) async throws {
        let factory = MockSocketFactory()
        let client = PubSubClient(
            accessToken: "test-token",
            socketFactory: { factory.make(url: $0) },
            pingInterval: 600,
            pongTimeout: 600,
            baseReconnectDelay: 0.01,
            maxReconnectDelay: 0.08,
            runtimeClock: .continuous,
            reconnectJitterFactor: { 1 }
        )
        addTeardownBlock { await client.disconnect() }
        let engine = MinerEngine(clientId: "test_client")
        let outage = expectation(description: "intentional shutdown must not report an outage")
        outage.isInverted = true
        await engine.setRealtimeEventsOutageGrace(0.01)
        await engine.setOperationalEventHandler { event in
            if case .realtimeEventsOffline = event { outage.fulfill() }
        }
        await engine.installRealtimeTransportForLifecycleTest(client)
        try await client.connect()
        try await engine.dropEventsService.startWatching(userId: "123", channelId: "456")
        let socket = try XCTUnwrap(factory[0])

        if requiresReauthentication {
            await engine.pauseForManualReauthentication()
        } else {
            await engine.stop()
        }

        XCTAssertTrue(socket.cancelled, "Stopping must release the socket and its receive/ping tasks")
        await fulfillment(of: [outage], timeout: 0.1)

        // The same engine can resume later and restore real-time subscriptions.
        try await client.connect()
        await engine.startDropEventsWatching(userId: "123", channelId: "456")
        let replacement = try XCTUnwrap(factory[1])
        XCTAssertTrue(replacement.sent.contains { $0.type == .listen })
    }

    func testSubscriptionOutageIsReportedAndClearedWhenSubscriptionRecovers() async throws {
        let factory = MockSocketFactory()
        let client = PubSubClient(
            accessToken: "test-token",
            socketFactory: { factory.make(url: $0) },
            pingInterval: 600, pongTimeout: 600,
            baseReconnectDelay: 0.01, maxReconnectDelay: 0.08,
            runtimeClock: .continuous, reconnectJitterFactor: { 1 }
        )
        let events = EventLog()
        let engine = await makeEngine(grace: 0.01, log: events)
        await engine.installRealtimeTransportForLifecycleTest(client)
        addTeardownBlock { await engine.stop() }
        try await client.connect()
        let occupiedTopics = (0..<50).map { "occupied.\($0)" }
        try await client.listen(to: occupiedTopics)

        await engine.startDropEventsWatching(userId: "123", channelId: "456")
        let offline = await waitForEvents(events, count: 1)
        guard case .realtimeEventsOffline? = offline.first else {
            return XCTFail("Expected a sustained subscription outage, got \(offline)")
        }

        try await client.unlisten(from: occupiedTopics)
        await engine.startDropEventsWatching(userId: "123", channelId: "456")
        let recovered = await waitForEvents(events, count: 2)
        XCTAssertEqual(recovered.last, .realtimeEventsRestored)
        XCTAssertEqual(factory.count, 1, "Subscription recovery must work on an already-connected socket")
    }

    private actor EventLog {
        private(set) var events: [MinerEngine.OperationalEvent] = []
        func append(_ event: MinerEngine.OperationalEvent) { events.append(event) }
    }

    private func makeEngine(grace: TimeInterval, log: EventLog) async -> MinerEngine {
        let engine = MinerEngine(clientId: "test_client")
        await engine.setRealtimeEventsOutageGrace(grace)
        await engine.setOperationalEventHandler { event in
            Task { await log.append(event) }
        }
        return engine
    }

    private func waitForEvents(_ log: EventLog, count: Int) async -> [MinerEngine.OperationalEvent] {
        for _ in 0..<200 {
            let events = await log.events
            if events.count >= count { return events }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return await log.events
    }

    func testSustainedOutageIsReportedOnceAndWithdrawnOnReconnect() async throws {
        let log = EventLog()
        let engine = await makeEngine(grace: 0.05, log: log)

        await engine.noteRealtimeEvents(connected: false, detail: "socket closed")
        // A retry storm must not re-arm the report.
        await engine.noteRealtimeEvents(connected: false, detail: "socket closed")

        let offline = await waitForEvents(log, count: 1)
        guard case .realtimeEventsOffline(let detail)? = offline.first else {
            return XCTFail("Expected a realtimeEventsOffline event, got \(offline)")
        }
        XCTAssertTrue(detail.contains("socket closed"), "The report should carry the cause: \(detail)")
        XCTAssertEqual(offline.count, 1, "One outage must produce one report")

        await engine.noteRealtimeEvents(connected: true)
        let restored = await waitForEvents(log, count: 2)
        XCTAssertEqual(restored.last, .realtimeEventsRestored)
    }

    /// An ordinary reconnect inside the grace window is routine — nothing should be reported,
    /// and nothing should be withdrawn either.
    func testBriefDropIsNotReported() async throws {
        let log = EventLog()
        let engine = await makeEngine(grace: 60, log: log)

        await engine.noteRealtimeEvents(connected: false, detail: "blip")
        await engine.noteRealtimeEvents(connected: true)

        try await Task.sleep(nanoseconds: 100_000_000)
        let events = await log.events
        XCTAssertTrue(events.isEmpty, "A reconnect inside the grace window should stay silent, got \(events)")
    }
}

private extension MinerEngine {
    func installRealtimeTransportForLifecycleTest(_ client: PubSubClient) async {
        pubSubClient = client
        dropEventsService = DropEventsService(pubSubClient: client)
        await dropEventsService.configure()
        await client.setConnectionStateHandler { [weak self] connected in
            await self?.noteRealtimeEvents(connected: connected)
        }
        isRunning = true
    }

}

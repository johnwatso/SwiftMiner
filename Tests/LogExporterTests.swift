import XCTest
@testable import SwiftMinerCore
@testable import SwiftMiner

final class LogRedactorTests: XCTestCase {

    func testRedactsTwitchOAuthToken() {
        let input = "Authorizing miner with oauth:abcd1234efgh5678ijkl9012mnop3456 for stream"
        let output = LogRedactor.redact(input)
        XCTAssertFalse(output.contains("abcd1234"))
        XCTAssertTrue(output.contains("oauth:<redacted>"))
    }

    func testRedactsBearerHeader() {
        let input = "Authorization: Bearer eyJhbGciOiJIUzI1NiJ9.payloadhere.signature"
        let output = LogRedactor.redact(input)
        XCTAssertFalse(output.contains("eyJhbGciOiJIUzI1NiJ9"))
        XCTAssertTrue(output.contains("Bearer <redacted>") || output.contains("<jwt-redacted>"))
    }

    func testRedactsCookieValues() {
        let input = "Cookie: auth-token=xy12abc34; persistent=98zzz76; login=user_name"
        let output = LogRedactor.redact(input)
        XCTAssertFalse(output.contains("xy12abc34"))
        XCTAssertFalse(output.contains("98zzz76"))
        XCTAssertTrue(output.contains("auth-token=<redacted>"))
        XCTAssertTrue(output.contains("persistent=<redacted>"))
    }

    func testRedactsCookieJsonForm() {
        let input = #"{"auth-token":"sekrit-value","other":"ok"}"#
        let output = LogRedactor.redact(input)
        XCTAssertFalse(output.contains("sekrit-value"))
        XCTAssertTrue(output.contains(#""auth-token":"<redacted>""#))
    }

    func testRedactsEmailAddresses() {
        let input = "User miner@example.com signed in"
        let output = LogRedactor.redact(input)
        XCTAssertFalse(output.contains("miner@"))
        XCTAssertFalse(output.contains("example.com"))
        XCTAssertTrue(output.contains("<email>"))
    }

    func testRedactsDiscordIdHinted() {
        let input = "discord_id=123456789012345678 reported in"
        let output = LogRedactor.redact(input)
        XCTAssertFalse(output.contains("123456789012345678"))
        XCTAssertTrue(output.contains("<discord-id>"))
    }

    func testLeavesShortIdentifiersAlone() {
        // Short ids and ordinary words must not be redacted by the generic rule.
        let input = "campaign id=loh-launch-week-2 status=watching"
        let output = LogRedactor.redact(input)
        XCTAssertEqual(output, input)
    }
}

final class LogExporterTests: XCTestCase {

    private func event(
        _ message: String,
        level: String = "info",
        miner: String? = nil,
        offset: TimeInterval = 0
    ) -> LogExporter.Snapshot.Event {
        LogExporter.Snapshot.Event(
            timestamp: Date(timeIntervalSince1970: 1_730_000_000 + offset),
            level: level,
            minerId: miner,
            message: message
        )
    }

    private func snapshot(
        miners: [LogExporter.Snapshot.Miner] = [],
        events: [LogExporter.Snapshot.Event] = [],
        settings: [(String, String)] = [("logLevel", "info")],
        resourceUsage: ResourceUsageMonitor.Diagnostics? = nil,
        performance: PerformanceDiagnostics.Snapshot? = nil,
        earningSummaries: [EarningLedgerSummary] = [],
        nonEarningHours: [EarningLedgerBucket] = [],
        earningBuckets: [EarningLedgerBucket] = [],
        accountNames: [String: String] = [:]
    ) -> LogExporter.Snapshot {
        LogExporter.Snapshot(
            generatedAt: Date(timeIntervalSince1970: 1_730_000_500),
            appVersion: "1.21",
            appBuild: "2026050414",
            osVersion: "macOS 15.0",
            arch: "arm64",
            miners: miners,
            settings: settings,
            resourceUsage: resourceUsage,
            performance: performance,
            earningSummaries: earningSummaries,
            nonEarningHours: nonEarningHours,
            earningBuckets: earningBuckets,
            accountNames: accountNames,
            events: events
        )
    }

    func testReportRendersWithEmptyInputs() {
        let report = LogExporter.buildReport(snapshot())
        XCTAssertTrue(report.contains("=== SwiftMiner Diagnostic Report ==="))
        XCTAssertTrue(report.contains("App: 1.21 (build 2026050414)"))
        XCTAssertTrue(report.contains("=== Miners (0) ==="))
        XCTAssertTrue(report.contains("=== Events (oldest → newest, 0) ==="))
    }

    func testReportRedactsSecretsInsideEvents() {
        let snap = snapshot(events: [
            event("connecting with oauth:abcd1234efgh5678ijkl9012mnop3456", miner: "gabe")
        ])
        let report = LogExporter.buildReport(snap)
        XCTAssertFalse(report.contains("abcd1234"))
        XCTAssertTrue(report.contains("oauth:<redacted>"))
        XCTAssertTrue(report.contains("gabe"))
    }

    func testReportIncludesMinerStuckDuration() {
        let now = Date(timeIntervalSince1970: 1_730_000_500)
        let miner = LogExporter.Snapshot.Miner(
            id: "gabe",
            username: "gabe",
            nickname: "Gabe",
            status: "watching",
            needsAuth: false,
            isRunning: true,
            dropsClaimed: 12,
            currentCampaign: "LoH Launch Drops Week 2",
            currentCampaignId: "abc-123",
            priorityGames: ["Skull and Bones"],
            statusChangedAt: now.addingTimeInterval(-2_820), // 47m ago
            statusLabel: "Waiting — Refreshing campaigns",
            health: "idle",
            workerState: "running",
            workerTaskID: "task-123",
            isHealthy: false,
            isStalled: false,
            showsNoRecentActivityAttention: false,
            lastEventAt: now.addingTimeInterval(-120),
            lastSuccessfulPollAt: now.addingTimeInterval(-240),
            lastCampaignRefreshAt: now.addingTimeInterval(-360),
            nextCampaignCheckAt: now.addingTimeInterval(180),
            stallConfidencePercent: 50,
            stallSignals: ["No successful poll in 15m"]
        )
        let report = LogExporter.buildReport(snapshot(miners: [miner]), now: now)
        XCTAssertTrue(report.contains("[Gabe]"))
        XCTAssertTrue(report.contains("status=watching"))
        XCTAssertTrue(report.contains("inStatusFor=47m0s"))
        XCTAssertTrue(report.contains(#"statusLabel="Waiting — Refreshing campaigns""#))
        XCTAssertTrue(report.contains("health=idle workerState=running isHealthy=false isStalled=false showsNoRecentActivityAttention=false"))
        XCTAssertTrue(report.contains("workerTaskID=task-123"))
        XCTAssertTrue(report.contains("lastEventAt=2024-10-27T03:39:40Z (age=2m0s)"))
        XCTAssertTrue(report.contains("lastSuccessfulPollAt=2024-10-27T03:37:40Z (age=4m0s)"))
        XCTAssertTrue(report.contains("lastCampaignRefreshAt=2024-10-27T03:35:40Z (age=6m0s)"))
        // An idle miner's next check is the difference between "waiting" and "wedged"
        // when reading an export after the fact.
        XCTAssertTrue(report.contains("nextCampaignCheckAt=2024-10-27T03:44:40Z (in=3m0s)"))
        XCTAssertTrue(report.contains("stallConfidence=50% signals=[No successful poll in 15m]"))
        XCTAssertTrue(report.contains("LoH Launch Drops Week 2"))
    }

    func testReportIncludesPerformanceDiagnostics() async {
        let now = Date(timeIntervalSince1970: 1_730_000_500)
        await PerformanceDiagnostics.shared.reset(startedAt: now.addingTimeInterval(-180))
        await PerformanceDiagnostics.shared.recordRequest(
            operation: "ViewerDropsDashboard",
            durationSeconds: 1.25,
            succeeded: true,
            retryCount: 1,
            rateLimitWaitSeconds: 0.2,
            finishedAt: now.addingTimeInterval(-30)
        )
        await PerformanceDiagnostics.shared.recordMiningCycle(
            PerformanceDiagnostics.MiningCycleTiming(
                minerId: "miner-1",
                minerLabel: "Gabe",
                startedAt: now.addingTimeInterval(-120),
                finishedAt: now.addingTimeInterval(-118),
                outcome: "watching",
                totalSeconds: 2.0,
                campaignFetchSeconds: 0.8,
                claimCheckSeconds: 0.1,
                channelSelectionSeconds: 0.9,
                watchStartupSeconds: 0.2,
                candidateCount: 3,
                selectedCampaign: "LoH Launch Drops Week 2",
                selectedChannel: "StreamerOne"
            )
        )
        await PerformanceDiagnostics.shared.recordTransport(
            HTTPTransportTiming(
                host: "gql.twitch.tv",
                taskSeconds: 0.42,
                dnsSeconds: 0.02,
                connectSeconds: 0.06,
                tlsSeconds: 0.03,
                responseSeconds: 0.40,
                reusedConnection: true,
                networkProtocol: "h2"
            )
        )
        await PerformanceDiagnostics.shared.recordEventOutboxQueue(
            pendingCount: 3,
            deliveringCount: 1,
            retryableCount: 2,
            terminalCount: 4,
            sentCount: 20,
            oldestUndeliveredAt: now.addingTimeInterval(-120),
            observedAt: now
        )
        await PerformanceDiagnostics.shared.recordEventOutboxDelivery(
            networkSeconds: 0.25,
            queuedAt: now.addingTimeInterval(-120),
            outcome: .succeeded,
            finishedAt: now
        )
        await PerformanceDiagnostics.shared.incrementCounter("ExportProbe.cacheHit", by: 3)
        await PerformanceDiagnostics.shared.incrementCounter("ExportProbe.network.noLinkState")
        var performance = await PerformanceDiagnostics.shared.snapshot()
        let lifecycle = RuntimeLifecycleDiagnostics()
        let socket = lifecycle.track(.pubSubSocket)
        socket.finish()
        performance.lifecycle = lifecycle.snapshot()
        let usage = ResourceUsageMonitor.Diagnostics(
            isRunning: true,
            startedAt: now.addingTimeInterval(-3600),
            durationSeconds: 3600,
            sampleCount: 2,
            currentCPUPercent: 12.25,
            averageCPUPercent: 8.5,
            peakCPUPercent: 24.0,
            currentMemoryBytes: 130 * 1024 * 1024,
            averageMemoryBytes: 125 * 1024 * 1024,
            peakMemoryBytes: 132 * 1024 * 1024,
            firstSampleAt: now.addingTimeInterval(-1800),
            lastSampleAt: now.addingTimeInterval(-900),
            memoryDeltaBytes: 4 * 1024 * 1024,
            memoryGrowthMBPerHour: 16.0,
            topCPUSamples: [
                ResourceUsageMonitor.Sample(
                    timestamp: now.addingTimeInterval(-900),
                    cpuPercent: 24.0,
                    memoryBytes: 132 * 1024 * 1024
                )
            ],
            topMemorySamples: [
                ResourceUsageMonitor.Sample(
                    timestamp: now.addingTimeInterval(-900),
                    cpuPercent: 24.0,
                    memoryBytes: 132 * 1024 * 1024
                )
            ]
        )

        let report = LogExporter.buildReport(
            snapshot(resourceUsage: usage, performance: performance),
            now: now
        )

        XCTAssertTrue(report.contains("=== Performance Diagnostics ==="))
        XCTAssertTrue(report.contains("Resource usage: monitoring=true samples=2"))
        XCTAssertTrue(report.contains("Runtime metrics: collectedSince="))
        XCTAssertTrue(report.contains("Lifecycle (since process launch):"))
        XCTAssertTrue(report.contains("pubSubSocket: active=0 created=1 released=1 peak=1"))
        XCTAssertTrue(report.contains("duration=3m0s"))
        XCTAssertTrue(report.contains("startup (first 2m0s): requests=0 failures=0 miningCycles=1 cycleAvg=2.00s cycleMax=2.00s"))
        XCTAssertTrue(report.contains("steady-state: requests=1 failures=0 avg=1.25s max=1.25s miningCycles=0"))
        XCTAssertTrue(report.contains("cpu current=12.25% avg=8.50% peak=24.00%"))
        XCTAssertTrue(report.contains("memory current=130.00 MB avg=125.00 MB peak=132.00 MB delta=+4.00 MB growth=+16.00 MB/hour"))
        XCTAssertTrue(report.contains("ViewerDropsDashboard: count=1 ok=1 fail=0 avg=1.25s p95=1.25s max=1.25s retries=1 rateLimitWait=200ms"))
        XCTAssertTrue(report.contains("[Gabe] cycles=1 avg=2.00s p95=2.00s max=2.00s"))
        XCTAssertTrue(report.contains("outcome=watching total=2.00s campaigns=800ms claims=100ms channels=900ms watchStart=200ms candidates=3"))
        XCTAssertTrue(report.contains("gql.twitch.tv: count=1 reused=1 taskAvg=420ms dnsAvg=20ms connectAvg=60ms tlsAvg=30ms responseAvg=400ms protocols=h2"))
        XCTAssertTrue(report.contains("Event outbox: pending=3 delivering=1 retryable=2 terminal=4 sent=20 oldestUndelivered=2m0s"))
        XCTAssertTrue(report.contains("deliveries: attempts=1 ok=1 retryable=0 terminal=0 networkAvg=250ms networkMax=250ms endToEndAvg=120.00s endToEndMax=120.00s"))
        XCTAssertTrue(report.contains("ExportProbe: cacheHit=3 network.noLinkState=1"))

        await PerformanceDiagnostics.shared.reset()
    }

    func testReportShowsHeapAndHourlyMemoryTimeline() {
        let now = Date(timeIntervalSince1970: 1_730_000_500)
        let mb: UInt64 = 1024 * 1024
        var usage = ResourceUsageMonitor.Diagnostics(
            isRunning: true,
            startedAt: now.addingTimeInterval(-7200),
            durationSeconds: 7200,
            sampleCount: 2,
            currentCPUPercent: 10,
            averageCPUPercent: 10,
            peakCPUPercent: 10,
            currentMemoryBytes: 400 * mb,
            averageMemoryBytes: 350 * mb,
            peakMemoryBytes: 400 * mb,
            firstSampleAt: now.addingTimeInterval(-7200),
            lastSampleAt: now,
            memoryDeltaBytes: Int64(100 * mb),
            memoryGrowthMBPerHour: 50,
            topCPUSamples: [],
            topMemorySamples: []
        )
        usage.currentHeapBytes = 180 * mb
        usage.heapDeltaBytes = Int64(30 * mb)
        usage.inMemoryActivityLogEntries = 1234
        usage.hourlyTimeline = [
            ResourceUsageMonitor.Sample(
                timestamp: now.addingTimeInterval(-3600),
                cpuPercent: 10,
                memoryBytes: 300 * mb,
                heapBytes: 150 * mb,
                windowVisible: false
            ),
            ResourceUsageMonitor.Sample(
                timestamp: now,
                cpuPercent: 10,
                memoryBytes: 400 * mb,
                heapBytes: 180 * mb,
                windowVisible: true,
                lifecycleUsage: RuntimeLifecycleDiagnostics.Usage(engines: 6, workers: 6, sockets: 6, pubSubTasks: 12)
            )
        ]

        let report = LogExporter.buildReport(snapshot(resourceUsage: usage), now: now)

        XCTAssertTrue(report.contains("engines=6 workers=6 sockets=6 pubSubTasks=12"))
        XCTAssertTrue(report.contains("inMemory activityLogEntries=1234"))
        XCTAssertTrue(report.contains("heap current=180.00 MB delta=+30.00 MB"))
        XCTAssertTrue(report.contains("memoryTimeline (last sample per hour):"))
        XCTAssertTrue(report.contains("memory=300.00 MB heap=150.00 MB window=closed"))
        XCTAssertTrue(report.contains("memory=400.00 MB heap=180.00 MB window=open"))
    }

    func testHourlyTimelineKeepsLastSamplePerHour() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let hour = Date(timeIntervalSince1970: 1_730_000_000 - 1_730_000_000.truncatingRemainder(dividingBy: 3600))
        func sample(_ offset: TimeInterval, _ memory: UInt64) -> ResourceUsageMonitor.Sample {
            ResourceUsageMonitor.Sample(timestamp: hour.addingTimeInterval(offset), cpuPercent: 0, memoryBytes: memory)
        }

        let timeline = ResourceUsageMonitor.hourlyTimeline(
            [sample(10, 1), sample(1800, 2), sample(3599, 3), sample(3600, 4), sample(7300, 5)],
            calendar: calendar
        )

        XCTAssertEqual(timeline.map(\.memoryBytes), [3, 4, 5])
    }

    func testReportDoesNotPresentMissingResourceSamplesAsZeroUsage() {
        let now = Date(timeIntervalSince1970: 1_730_000_500)
        let usage = ResourceUsageMonitor.Diagnostics(
            isRunning: true,
            startedAt: now,
            durationSeconds: 0,
            sampleCount: 0,
            currentCPUPercent: 0,
            averageCPUPercent: 0,
            peakCPUPercent: 0,
            currentMemoryBytes: 0,
            averageMemoryBytes: 0,
            peakMemoryBytes: 0,
            firstSampleAt: nil,
            lastSampleAt: nil,
            memoryDeltaBytes: nil,
            memoryGrowthMBPerHour: nil,
            topCPUSamples: [],
            topMemorySamples: []
        )

        let report = LogExporter.buildReport(snapshot(resourceUsage: usage), now: now)

        XCTAssertTrue(report.contains("cpu=not measured yet"))
        XCTAssertTrue(report.contains("memory=not measured yet"))
        XCTAssertFalse(report.contains("cpu current=0.00%"))
        XCTAssertFalse(report.contains("memory current=0.00 MB"))
    }

    func testTransportDiagnosticsKeepOnlyBoundedTimingSamples() async {
        await PerformanceDiagnostics.shared.reset()

        for value in 0...200 {
            await PerformanceDiagnostics.shared.recordTransport(
                HTTPTransportTiming(
                    host: "gql.twitch.tv",
                    taskSeconds: 0,
                    dnsSeconds: TimeInterval(value)
                )
            )
        }

        let snapshot = await PerformanceDiagnostics.shared.snapshot()
        guard let host = snapshot.transportHosts.first else {
            return XCTFail("expected transport diagnostics for gql.twitch.tv")
        }
        XCTAssertEqual(host.requestCount, 201)
        // The first of 201 samples is dropped; this catches accidental unbounded growth.
        XCTAssertEqual(host.averageDNSSeconds ?? -1, 100.5, accuracy: 0.000_001)

        await PerformanceDiagnostics.shared.reset()
    }

    func testTransportDiagnosticsKeepOnlyBoundedHostEntries() async {
        await PerformanceDiagnostics.shared.reset()

        for value in 0...20 {
            await PerformanceDiagnostics.shared.recordTransport(
                HTTPTransportTiming(host: "host-\(value).example", taskSeconds: 0)
            )
        }

        let hosts = await PerformanceDiagnostics.shared.snapshot().transportHosts
        XCTAssertEqual(hosts.count, 20)
        XCTAssertFalse(hosts.contains { $0.host == "host-0.example" })
        XCTAssertTrue(hosts.contains { $0.host == "host-20.example" })

        await PerformanceDiagnostics.shared.reset()
    }

    func testDefaultFilenameUsesUTCTimestamp() {
        let date = Date(timeIntervalSince1970: 1_730_000_000)
        let name = LogExporter.defaultFilename(for: date)
        XCTAssertTrue(name.hasPrefix("SwiftMiner-logs-"))
        XCTAssertTrue(name.hasSuffix(".zip"))
        // The report inside the zip carries the same timestamp, so the unzipped file
        // still identifies the export it came from.
        XCTAssertEqual(
            LogExporter.reportFilename(for: date),
            name.replacingOccurrences(of: ".zip", with: ".txt")
        )
    }

    // MARK: - Archive

    /// Unzips `archive` the way Finder does and returns the files it holds, by name.
    private func unzip(_ archive: Data) throws -> [String: Data] {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LogExporterTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let zipURL = directory.appendingPathComponent("archive.zip")
        let outURL = directory.appendingPathComponent("out", isDirectory: true)
        try archive.write(to: zipURL)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-x", "-k", zipURL.path, outURL.path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)

        var files: [String: Data] = [:]
        for name in try FileManager.default.contentsOfDirectory(atPath: outURL.path) {
            files[name] = try Data(contentsOf: outURL.appendingPathComponent(name))
        }
        return files
    }

    func testArchiveUnzipsToTheSameReadableReport() throws {
        let report = LogExporter.buildReport(snapshot(events: [
            event("Watch heartbeat sent for streamer → ok", miner: "m1"),
            event("Bearer abcdefghij1234567890abcdefghij is gone", level: "error", offset: 30)
        ]))
        let date = Date(timeIntervalSince1970: 1_730_000_500)
        let archive = try LogExporter.makeArchive(
            report: report,
            filename: LogExporter.reportFilename(for: date)
        )

        XCTAssertEqual(archive.prefix(4), Data([0x50, 0x4B, 0x03, 0x04]), "expected a zip local file header")
        let files = try unzip(archive)
        XCTAssertEqual(Array(files.keys), [LogExporter.reportFilename(for: date)])
        let unzipped = try XCTUnwrap(files.values.first.map { String(decoding: $0, as: UTF8.self) })
        XCTAssertEqual(unzipped, report)
        // Redaction happens before zipping, so the archive never holds the secret.
        XCTAssertFalse(unzipped.contains("abcdefghij1234567890abcdefghij"))
    }

    /// A week of activity log runs to tens of megabytes of plain text, past GitHub's 25 MB
    /// attachment limit. The zip has to land well under it.
    func testArchiveOfLargeReportFitsGitHubAttachmentLimit() throws {
        let channels = ["hadi_ow", "jambre", "marvelrivals", "lady_k", "pikaboo", "stodeh"]
        let campaigns = ["Hardware XP", "Standard Pack", "Tier 2", "Tier 3"]
        let miners = (0..<5).map { _ in UUID().uuidString }
        var events: [LogExporter.Snapshot.Event] = []
        events.reserveCapacity(240_000)
        for index in 0..<240_000 {
            let miner = miners[index % miners.count]
            let message: String
            switch index % 4 {
            case 0: message = "Watch heartbeat sent for \(channels[index % channels.count]) (broadcast \(index * 7919))"
            case 1: message = "Progress +1 min on \(campaigns[index % campaigns.count]) (\(index % 240)/240 min)"
            case 2: message = "[CampaignSelect] Smart: \(index % 90) total, \(index % 12) eligible, chose campaign id=\(UUID().uuidString)"
            default: message = "[Perf] cycle no-candidates: total=\(index % 997)ms gql=\(index % 211)ms inventory=\(index % 83)ms"
            }
            events.append(event(message, miner: miner, offset: TimeInterval(index)))
        }
        let report = LogExporter.buildReport(snapshot(events: events))
        XCTAssertGreaterThan(report.utf8.count, 30_000_000, "fixture should match the size users report")

        let archive = try LogExporter.makeArchive(report: report, filename: "report.txt")
        XCTAssertLessThan(archive.count, 25_000_000)
        XCTAssertLessThan(archive.count, report.utf8.count / 4)
    }

    func testDiagnosticExportDefaultsToDesktop() {
        XCTAssertEqual(LogExporter.defaultExportDirectory, .desktopDirectory)
    }

    // MARK: - Earning ledger

    private func bucket(
        _ accountID: String,
        hourOffset: Int,
        watching: TimeInterval,
        earned: Int = 0,
        claims: Int = 0
    ) -> EarningLedgerBucket {
        EarningLedgerBucket(
            accountID: accountID,
            hourStart: Date(timeIntervalSince1970: 1_699_999_200 + Double(hourOffset) * 3600),
            watchingSeconds: watching,
            earnedMinutes: earned,
            claimedDrops: claims
        )
    }

    func testReportRendersEmptyEarningLedger() {
        let report = LogExporter.buildReport(snapshot())
        XCTAssertTrue(report.contains("=== Earning Ledger ==="))
        XCTAssertTrue(report.contains("(no earning history recorded)"))
    }

    func testReportRendersEarningRateAndNonEarningHours() {
        let good = bucket("gabe", hourOffset: 0, watching: 3600, earned: 58, claims: 1)
        let bad = bucket("gabe", hourOffset: 1, watching: 3600)
        let snap = snapshot(
            earningSummaries: [EarningLedgerSummary.make(accountID: "gabe", buckets: [good, bad])],
            nonEarningHours: [bad],
            earningBuckets: [good, bad],
            accountNames: ["gabe": "Gabe"]
        )

        let report = LogExporter.buildReport(snap)
        XCTAssertTrue(report.contains("[Gabe] watched=2h0m earned=58min claims=1 rate=29.0min/h"))
        XCTAssertTrue(report.contains("coveredHours=2 nonEarningHours=1"))
        XCTAssertTrue(report.contains("Non-earning hours (newest first, 1):"))
        XCTAssertTrue(report.contains("Hourly detail (oldest \u{2192} newest, 2):"))
    }

    func testReportRedactsMinerNamesInLedgerRows() {
        let bad = bucket("gabe", hourOffset: 0, watching: 3600)
        let snap = snapshot(
            earningSummaries: [EarningLedgerSummary.make(accountID: "gabe", buckets: [bad])],
            nonEarningHours: [bad],
            accountNames: ["gabe": "user@example.com"]
        )

        let report = LogExporter.buildReport(snap)
        XCTAssertFalse(report.contains("user@example.com"))
        XCTAssertTrue(report.contains("<email>"))
    }

    func testReportIncludesNotEarningFlagAndProgressTimestamp() {
        let now = Date(timeIntervalSince1970: 1_730_000_500)
        let miner = LogExporter.Snapshot.Miner(
            id: "gabe",
            username: "gabe",
            nickname: "Gabe",
            status: "watching",
            needsAuth: false,
            isRunning: true,
            dropsClaimed: 3,
            currentCampaign: nil,
            currentCampaignId: nil,
            priorityGames: [],
            statusChangedAt: now.addingTimeInterval(-7200),
            showsNotEarningAttention: true,
            lastDropProgressAt: now.addingTimeInterval(-3600)
        )

        let report = LogExporter.buildReport(snapshot(miners: [miner]), now: now)
        XCTAssertTrue(report.contains("showsNotEarningAttention=true"))
        XCTAssertTrue(report.contains("lastDropProgressAt="))
    }

    func testScheduledCampaignCheckReportsDueAndOverdueTimes() {
        let now = Date(timeIntervalSince1970: 1_730_000_500)
        for (offset, expected) in [(0.0, "due=now"), (-75.0, "overdue=1m15s")] {
            let miner = LogExporter.Snapshot.Miner(
                id: "miner", username: "miner", nickname: nil,
                status: "idle", needsAuth: false, isRunning: true, dropsClaimed: 0,
                currentCampaign: nil, currentCampaignId: nil, priorityGames: [],
                statusChangedAt: now, nextCampaignCheckAt: now.addingTimeInterval(offset)
            )
            let report = LogExporter.buildReport(snapshot(miners: [miner]), now: now)
            XCTAssertTrue(report.contains("nextCampaignCheckAt="))
            XCTAssertTrue(report.contains("(\(expected))"))
        }
    }
}

final class RuntimeLifecycleDiagnosticsTests: XCTestCase {
    func testCountersBalanceAfterReleaseAndFinishIsIdempotent() {
        let diagnostics = RuntimeLifecycleDiagnostics()
        var token: RuntimeLifecycleDiagnostics.Token? = diagnostics.track(.engine)
        let second = diagnostics.track(.engine)
        XCTAssertEqual(diagnostics.snapshot()[.engine]?.active, 2)
        token = nil
        XCTAssertNil(token)
        second.finish()
        second.finish()
        let counts = diagnostics.snapshot()[.engine]
        XCTAssertEqual(counts?.created, 2)
        XCTAssertEqual(counts?.released, 2)
        XCTAssertEqual(counts?.active, 0)
        XCTAssertEqual(counts?.peak, 2)
    }

    func testCancelledTaskStaysCountedUntilItActuallyExits() async {
        let diagnostics = RuntimeLifecycleDiagnostics()
        let lifetime = diagnostics.track(.miningWorker)
        let task = Task {
            defer { lifetime.finish() }
            try? await Task.sleep(nanoseconds: 60_000_000_000)
        }
        XCTAssertEqual(diagnostics.usage().workers, 1)
        task.cancel()
        await task.value
        XCTAssertEqual(diagnostics.usage().workers, 0)
    }
}

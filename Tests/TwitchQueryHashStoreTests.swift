import XCTest
@testable import SwiftMinerCore

final class TwitchQueryHashStoreTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var store: TwitchQueryHashStore!

    func testSafariUpdateRequiresCurrentNonceAndRequestedOperation() {
        let nonce = store.beginSafariUpdate([.inventory])
        let hash = String(repeating: "a", count: 64)
        store.receiveSafariHash(hash, query: .inventory, nonce: UUID().uuidString)
        store.receiveSafariHash(hash, query: .viewerDropsDashboard, nonce: nonce)
        XCTAssertNil(store.candidate(for: .inventory))
        XCTAssertNil(store.candidate(for: .viewerDropsDashboard))
        store.receiveSafariHash(hash, query: .inventory, nonce: nonce)
        store.receiveSafariHash(String(repeating: "b", count: 64), query: .inventory, nonce: nonce)
        XCTAssertEqual(store.observedHash(for: .inventory), hash)
        store.finishSafariUpdate("wrong", succeeded: [.inventory], failed: [])
        XCTAssertNil(store.latestSessionResult)
        store.finishSafariUpdate(nonce, succeeded: [.inventory], failed: [])
        XCTAssertEqual(store.latestSessionResult?.succeeded, [.inventory])
        XCTAssertFalse(SafariUpdateSession.accepts(nonce, defaults: defaults))
        let old = SafariUpdateSession.begin(["Inventory"], defaults: defaults, now: Date().addingTimeInterval(-250))
        XCTAssertFalse(SafariUpdateSession.consume(old, operation: "Inventory", defaults: defaults))
    }

    func testSharedSessionUsesFileAcrossIndependentClientsAndFailsClosed() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let client = try XCTUnwrap(UserDefaults(suiteName: suiteName + "-extension"))
        let storage = SafariUpdateSession.Storage.group(dir)
        let nonce = SafariUpdateSession.begin(["A", "B"], defaults: defaults, storage: storage)
        XCTAssertFalse(nonce.isEmpty)
        XCTAssertFalse(SafariUpdateSession.accepts(nonce, defaults: client, storage: .group(nil)))
        XCTAssertTrue(SafariUpdateSession.consume(nonce, operation: "A", defaults: client, storage: storage))
        XCTAssertFalse(SafariUpdateSession.consume(nonce, operation: "A", defaults: defaults, storage: storage))
        XCTAssertFalse(SafariUpdateSession.finish(nonce, succeeded: [], failed: ["A","B"], defaults: client, storage: storage))
        XCTAssertTrue(SafariUpdateSession.finish(nonce, succeeded: ["A"], failed: ["B"], defaults: client, storage: storage))
        XCTAssertFalse(SafariUpdateSession.accepts(nonce, defaults: defaults, storage: storage))
        let next = SafariUpdateSession.begin(["A"], defaults: defaults, storage: storage)
        SafariUpdateSession.cancel(defaults: defaults, storage: storage)
        XCTAssertFalse(SafariUpdateSession.accepts(next, defaults: client, storage: storage))
    }

    // Sample the actual lock at the comparison and removal points. A pair of
    // clients in one process would also be serialized by the recursive lock.
    private final class CandidateDefaults: UserDefaults {
        var onRead: (() -> Void)?
        var onRemove: (() -> Void)?

        override func string(forKey key: String) -> String? {
            let value = super.string(forKey: key)
            if key == "TwitchQueryHash.candidate.Inventory" { onRead?() }
            return value
        }

        override func removeObject(forKey key: String) {
            if key == "TwitchQueryHash.candidate.Inventory" { onRemove?() }
            super.removeObject(forKey: key)
        }
    }

    private func otherProcessCanWrite(in directory: URL) throws -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-I", "-S", "-c", """
            import fcntl, sys
            with open(sys.argv[1], 'a') as lock:
                try:
                    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                except BlockingIOError:
                    sys.exit(42)
            """, directory.appendingPathComponent("query-session.lock").path]
        try process.run()
        process.waitUntilExit()
        XCTAssertTrue([0, 42].contains(process.terminationStatus))
        return process.terminationStatus == 0
    }

    func testSharedValidationLocksCandidateComparisonAndRemovalAcrossProcesses() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let monitored = try XCTUnwrap(CandidateDefaults(suiteName: suiteName))
        let app = TwitchQueryHashStore(defaults: monitored, sessionStorage: .group(dir))
        let browser = TwitchQueryHashStore(defaults: defaults, sessionStorage: .group(dir))
        let first = String(repeating: "a", count: 64)
        let next = String(repeating: "b", count: 64)
        XCTAssertTrue(app.submitCandidate(first, for: .inventory))

        var lastReadWasLocked = false
        var removals = 0
        monitored.onRead = {
            do { lastReadWasLocked = try !self.otherProcessCanWrite(in: dir) }
            catch { XCTFail("Could not inspect the group lock: \(error)") }
        }
        monitored.onRemove = {
            XCTAssertTrue(lastReadWasLocked)
            do {
                let canWrite = try self.otherProcessCanWrite(in: dir)
                XCTAssertFalse(canWrite)
            } catch {
                XCTFail("Could not inspect the group lock: \(error)")
            }
            lastReadWasLocked = false
            removals += 1
        }
        app.accept(first, for: .inventory)
        XCTAssertEqual(removals, 1)
        XCTAssertTrue(try otherProcessCanWrite(in: dir))

        let nonce = app.beginSafariUpdate([.inventory])
        browser.receiveSafariHash(next, query: .inventory, nonce: nonce)
        app.accept(first, for: .inventory)
        XCTAssertFalse(app.reject(first, for: .inventory, source: .candidate))
        XCTAssertEqual(app.candidate(for: .inventory), next)
        XCTAssertTrue(app.reject(next, for: .inventory, source: .candidate))
        XCTAssertEqual(removals, 2)
        XCTAssertEqual(app.override(for: .inventory), first)
        XCTAssertEqual(app.rejectedHash(for: .inventory), next)
        XCTAssertTrue(try otherProcessCanWrite(in: dir))
    }

    func testUnavailableGroupCannotPromoteOrDeletePendingCandidate() {
        let candidate = String(repeating: "c", count: 64)
        XCTAssertTrue(store.submitCandidate(candidate, for: .inventory))
        let unavailable = TwitchQueryHashStore(defaults: defaults, sessionStorage: .group(nil))
        unavailable.accept(candidate, for: .inventory)
        XCTAssertFalse(unavailable.reject(candidate, for: .inventory))
        unavailable.reset(.inventory)
        XCTAssertEqual(store.candidate(for: .inventory), candidate)
        XCTAssertNil(store.override(for: .inventory))
        XCTAssertNil(store.rejectedHash(for: .inventory))
    }

    override func setUp() {
        super.setUp()
        suiteName = "com.swiftminer.tests.query-hashes.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        defaults.removePersistentDomain(forName: suiteName)
        store = TwitchQueryHashStore(defaults: defaults)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        store = nil
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    func testBundledHashIsPermanentFallback() {
        let resolution = store.resolution(for: .viewerDropsDashboard)

        XCTAssertEqual(resolution.source, .bundled)
        XCTAssertEqual(resolution.hash, GQLHashes.viewerDropsDashboard)
    }

    func testCandidateMustBeLowercaseSHA256() {
        XCTAssertFalse(store.submitCandidate("not-a-hash", for: .viewerDropsDashboard))
        XCTAssertFalse(store.submitCandidate(String(repeating: "A", count: 64), for: .viewerDropsDashboard))
        XCTAssertNil(store.candidate(for: .viewerDropsDashboard))
    }

    func testCandidateIsUsedThenPromotedOnlyAfterAcceptance() {
        let candidate = String(repeating: "a", count: 64)

        XCTAssertTrue(store.submitCandidate(candidate, for: .viewerDropsDashboard))
        XCTAssertEqual(
            store.resolution(for: .viewerDropsDashboard),
            TwitchQueryHashResolution(hash: candidate, source: .candidate)
        )

        store.accept(candidate, for: .viewerDropsDashboard)

        XCTAssertNil(store.candidate(for: .viewerDropsDashboard))
        XCTAssertEqual(store.override(for: .viewerDropsDashboard), candidate)
        XCTAssertEqual(store.resolution(for: .viewerDropsDashboard).source, .override)
        XCTAssertNotNil(store.date(for: .accepted, query: .viewerDropsDashboard))
    }

    func testRejectedCandidateReturnsToBundledHash() {
        let candidate = String(repeating: "b", count: 64)
        XCTAssertTrue(store.submitCandidate(candidate, for: .inventory))

        store.reject(candidate, for: .inventory)

        XCTAssertNil(store.candidate(for: .inventory))
        XCTAssertNil(store.override(for: .inventory))
        XCTAssertEqual(store.resolution(for: .inventory).hash, GQLHashes.inventory)
        XCTAssertNotNil(store.date(for: .rejected, query: .inventory))
    }

    func testStaleCandidateFailureDoesNotRemovePromotedOverride() {
        let candidate = String(repeating: "e", count: 64)
        XCTAssertTrue(store.submitCandidate(candidate, for: .inventory))
        store.accept(candidate, for: .inventory)

        XCTAssertFalse(store.reject(candidate, for: .inventory, source: .candidate))

        XCTAssertEqual(store.override(for: .inventory), candidate)
        XCTAssertNil(store.date(for: .rejected, query: .inventory))
    }

    func testResetNeverRemovesBundledHash() {
        let candidate = String(repeating: "c", count: 64)
        XCTAssertTrue(store.submitCandidate(candidate, for: .directoryPageGame))
        store.accept(candidate, for: .directoryPageGame)

        store.reset(.directoryPageGame)

        XCTAssertEqual(
            store.resolution(for: .directoryPageGame),
            TwitchQueryHashResolution(
                hash: GQLHashes.directoryPage_Game,
                source: .bundled
            )
        )
    }

    func testBundledAndAlreadyAcceptedObservationsDoNotBecomeCandidates() {
        XCTAssertTrue(
            store.submitCandidate(GQLHashes.viewerDropsDashboard, for: .viewerDropsDashboard)
        )
        XCTAssertNil(store.candidate(for: .viewerDropsDashboard))

        let accepted = String(repeating: "d", count: 64)
        XCTAssertTrue(store.submitCandidate(accepted, for: .viewerDropsDashboard))
        store.accept(accepted, for: .viewerDropsDashboard)
        XCTAssertTrue(store.submitCandidate(accepted, for: .viewerDropsDashboard))

        XCTAssertNil(store.candidate(for: .viewerDropsDashboard))
        XCTAssertEqual(store.override(for: .viewerDropsDashboard), accepted)
    }

    func testObservationIsRecordedWhenHashStillMatchesBundledFallback() {
        XCTAssertTrue(
            store.recordObservation(GQLHashes.viewerDropsDashboard, for: .viewerDropsDashboard)
        )

        XCTAssertEqual(
            store.observedHash(for: .viewerDropsDashboard),
            GQLHashes.viewerDropsDashboard
        )
        XCTAssertNotNil(store.date(for: .observed, query: .viewerDropsDashboard))
        XCTAssertNil(store.candidate(for: .viewerDropsDashboard))
    }

    func testClearingObservationsPreservesCandidateAndOverrideState() {
        let candidate = String(repeating: "f", count: 64)
        XCTAssertTrue(store.recordObservation(candidate, for: .inventory))

        store.clearObservations()

        XCTAssertNil(store.observedHash(for: .inventory))
        XCTAssertNil(store.date(for: .observed, query: .inventory))
        XCTAssertEqual(store.candidate(for: .inventory), candidate)
    }

    // MARK: Retired hashes

    func testRejectingAPromotedCandidateRemovesItWhereverItLanded() {
        let hash = String(repeating: "a", count: 64)
        store.submitCandidate(hash, for: .inventory)
        // Transport success promotes before any response body is read.
        store.accept(hash, for: .inventory)
        XCTAssertEqual(store.resolution(for: .inventory).hash, hash)

        // The parser only now discovers the reply is unusable. An unqualified source must
        // retire the hash from the override slot it was promoted into.
        XCTAssertTrue(store.reject(hash, for: .inventory))

        XCTAssertEqual(store.resolution(for: .inventory).hash, GQLQuery.inventory.bundledHash)
        XCTAssertEqual(store.resolution(for: .inventory).source, .bundled)
    }

    func testRejectedHashIsNotQueuedAgainByANewObservation() {
        let hash = String(repeating: "b", count: 64)
        store.submitCandidate(hash, for: .inventory)
        store.accept(hash, for: .inventory)
        store.reject(hash, for: .inventory)

        // Twitch serves the same hash on every page load; re-queueing it is the loop that
        // left the status row checking forever.
        XCTAssertFalse(store.recordObservation(hash, for: .inventory))
        XCTAssertNil(store.candidate(for: .inventory))
        XCTAssertEqual(store.resolution(for: .inventory).source, .bundled)
        // The observation itself is still recorded, so the UI can say Twitch has changed.
        XCTAssertEqual(store.observedHash(for: .inventory), hash)
    }

    func testAnExplicitRecheckGivesARejectedHashAnotherGo() {
        let hash = String(repeating: "c", count: 64)
        store.submitCandidate(hash, for: .inventory)
        store.accept(hash, for: .inventory)
        store.reject(hash, for: .inventory)

        store.clearObservations()

        XCTAssertNil(store.rejectedHash(for: .inventory))
        XCTAssertTrue(store.recordObservation(hash, for: .inventory))
        XCTAssertEqual(store.candidate(for: .inventory), hash)
    }

    func testADifferentHashIsStillTriedAfterOneWasRejected() {
        let bad = String(repeating: "d", count: 64)
        let next = String(repeating: "e", count: 64)
        store.submitCandidate(bad, for: .inventory)
        store.accept(bad, for: .inventory)
        store.reject(bad, for: .inventory)

        XCTAssertTrue(store.recordObservation(next, for: .inventory))
        XCTAssertEqual(store.candidate(for: .inventory), next)
    }

    // MARK: Browser session results

    func testBrowserSessionResultRoundTripsAndDeduplicatesOperations() throws {
        let finishedAt = Date(timeIntervalSince1970: 1_800_000_000)
        store.recordSessionResult(
            succeeded: [.inventory, .inventory],
            failed: [.inventory, .directoryPageGame, .directoryPageGame],
            at: finishedAt
        )

        let result = try XCTUnwrap(store.latestSessionResult)
        XCTAssertEqual(result.succeeded, [.inventory])
        XCTAssertEqual(result.failed, [.directoryPageGame])
        XCTAssertEqual(result.finishedAt.timeIntervalSince1970, finishedAt.timeIntervalSince1970)
    }

    func testClearingBrowserSessionResultRemovesOnlyTheRunSummary() {
        let candidate = String(repeating: "a", count: 64)
        store.recordObservation(candidate, for: .inventory)
        store.recordSessionResult(succeeded: [.inventory], failed: [])

        store.clearSessionResult()

        XCTAssertNil(store.latestSessionResult)
        XCTAssertEqual(store.observedHash(for: .inventory), candidate)
        XCTAssertEqual(store.candidate(for: .inventory), candidate)
    }
}

/// An explicit re-check has to mean "try a refused value again" without meaning "forget
/// what Twitch was last seen using" — the compatibility screen is built from that
/// comparison, so wiping it turns a delivery failure into a loss of information.
final class TwitchRecheckPreservesKnownStateTests: XCTestCase {
    private var suiteName: String!
    private var store: TwitchQueryHashStore!

    override func setUp() {
        super.setUp()
        suiteName = "com.swiftminer.tests.recheck.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        store = TwitchQueryHashStore(defaults: defaults)
    }

    override func tearDown() {
        UserDefaults().removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    func testClearingRejectionsKeepsTheLastObservation() throws {
        let refused = String(repeating: "1", count: 64)
        store.recordObservation(refused, for: .inventory)
        store.reject(refused, for: .inventory)
        XCTAssertEqual(store.rejectedHash(for: .inventory), refused)

        store.clearRejections()

        // The refusal is lifted, so an update can try the value again…
        XCTAssertNil(store.rejectedHash(for: .inventory))
        // …while the screen still knows what Twitch was last seen using, and when.
        XCTAssertEqual(store.observedHash(for: .inventory), refused)
        XCTAssertNotNil(store.date(for: .observed, query: .inventory))
    }

    func testClearingObservationsStillClearsRejectionsToo() {
        let refused = String(repeating: "2", count: 64)
        store.recordObservation(refused, for: .viewerDropsDashboard)
        store.reject(refused, for: .viewerDropsDashboard)

        store.clearObservations()

        XCTAssertNil(store.observedHash(for: .viewerDropsDashboard))
        XCTAssertNil(store.rejectedHash(for: .viewerDropsDashboard))
    }
}

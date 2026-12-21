import os
import XCTest
@testable import SwiftMiner
@testable import SwiftMinerService

final class SwiftMinerDMEventServiceTests: XCTestCase {
    func testRecurringNotificationsCarryBucketedEventIds() async {
        let connection = RecordingConnectionService()
        let service = SwiftMinerDMEventService(connectionService: connection)

        await service.emitReauthRequired(
            accountId: "account-1",
            discordUserId: "discord-1",
            twitchUsername: "miner",
            priorityGames: ["THE FINALS"]
        )
        await service.emitPrioritisedGameNeedsLinking(
            gameName: "THE FINALS",
            gameId: "game-1",
            accountId: "account-1",
            minerDisplayName: "miner",
            discordUserId: "discord-1",
            priorityGames: ["THE FINALS"]
        )
        await service.emitWelcomeBack(
            accountId: "account-1",
            discordUserId: "discord-1",
            twitchUsername: "miner",
            priorityGames: ["THE FINALS"]
        )
        await service.emitAccountActionRequired(
            accountId: "account-1",
            reason: "miner stalled",
            discordUserId: "discord-1",
            twitchUsername: "miner",
            priorityGames: ["THE FINALS"]
        )

        let requests = await connection.sentRequests
        XCTAssertEqual(requests.count, 4)
        XCTAssertEqual(requests.map(\.messageType), [.reauth, .prioritisedGameNeedsLinking, .welcomeBack, .accountActionRequired])

        let ids = requests.compactMap(\.eventId)
        XCTAssertEqual(ids.count, 4, "All cooldown-based events should carry an eventId for cross-restart dedup")
        XCTAssertTrue(ids[0].hasPrefix("reauth:account-1:"))
        XCTAssertTrue(ids[1].hasPrefix("linkWarning:the finals:"))
        XCTAssertTrue(ids[2].hasPrefix("welcomeBack:account-1:"))
        XCTAssertTrue(ids[3].hasPrefix("accountAction:account-1:"))

        // Reauth request should now also carry the user's priority games.
        XCTAssertEqual(requests[0].priorityGames, ["THE FINALS"])
    }

    func testReauthDedupesWithinCooldownWindow() async {
        let connection = RecordingConnectionService()
        let service = SwiftMinerDMEventService(connectionService: connection)

        await service.emitReauthRequired(
            accountId: "account-1",
            discordUserId: "discord-1",
            twitchUsername: "miner",
            priorityGames: []
        )
        await service.emitReauthRequired(
            accountId: "account-1",
            discordUserId: "discord-1",
            twitchUsername: "miner",
            priorityGames: []
        )

        let requests = await connection.sentRequests
        XCTAssertEqual(requests.count, 1, "Second reauth within cooldown should be suppressed in-process")
    }

    func testCampaignDetectedUsesStableEventIdAndDedupesByCampaign() async {
        let connection = RecordingConnectionService()
        let service = SwiftMinerDMEventService(connectionService: connection)

        await service.emitCampaignDetected(
            campaignId: "campaign-1",
            campaignName: "Launch Drops",
            gameName: "THE FINALS",
            gameId: "game-1",
            gameArtworkURL: "https://example.com/finals.jpg",
            accountId: "account-1",
            minerDisplayName: "miner",
            discordUserId: "discord-1",
            priorityGames: ["THE FINALS"]
        )
        await service.emitCampaignDetected(
            campaignId: "campaign-1",
            campaignName: "Launch Drops",
            gameName: "THE FINALS",
            gameId: "game-1",
            gameArtworkURL: "https://example.com/finals.jpg",
            accountId: "account-1",
            minerDisplayName: "miner",
            discordUserId: "discord-1",
            priorityGames: ["THE FINALS"]
        )

        let requests = await connection.sentRequests
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.messageType, .campaignDetected)
        XCTAssertEqual(requests.first?.eventId, "campaignDetected:campaign-1")
        XCTAssertEqual(requests.first?.affectedGame, "THE FINALS")
        XCTAssertEqual(requests.first?.affectedGameId, "game-1")
        XCTAssertEqual(requests.first?.accountId, "account-1")
        XCTAssertEqual(requests.first?.gameArtworkURL, "https://example.com/finals.jpg")
    }

    // MARK: - Portal deep links

    private static let portalBase = "https://swiftminer.example.com"

    /// A DM that says "do something" has to say where. Each automatic event
    /// should land on the page that explains or resolves it, not the root.
    func testEachEventDeepLinksAtWhatItIsAbout() async {
        let connection = RecordingConnectionService()
        let service = SwiftMinerDMEventService(
            connectionService: connection,
            portalBase: Self.portalBase
        )

        await service.emitReauthRequired(
            accountId: "account-1", discordUserId: "discord-1",
            twitchUsername: "miner", priorityGames: []
        )
        await service.emitPrioritisedGameNeedsLinking(
            gameName: "Cyberpunk 2077", gameId: "game-1", accountId: "account-1",
            minerDisplayName: "miner", discordUserId: "discord-1", priorityGames: []
        )
        await service.emitCampaignDetected(
            campaignId: "camp-1", campaignName: "Phantom Liberty Drops",
            gameName: "Cyberpunk 2077", gameId: "game-1", gameArtworkURL: nil,
            accountId: "account-1", minerDisplayName: "miner",
            discordUserId: "discord-1", priorityGames: []
        )
        await service.emitCampaignCompleted(
            campaignId: "camp-2", campaignName: "Phantom Liberty Drops",
            gameName: "Cyberpunk 2077", gameId: "game-1", gameArtworkURL: nil,
            accountId: "account-1", minerDisplayName: "miner",
            discordUserId: "discord-1", priorityGames: []
        )

        let requests = await connection.sentRequests
        let byType = Dictionary(uniqueKeysWithValues: requests.map { ($0.messageType, $0) })

        XCTAssertEqual(byType[.reauth]?.portalURL, "\(Self.portalBase)/app#/account/connection")
        XCTAssertEqual(byType[.reauth]?.portalDestination, "account_connection")
        XCTAssertEqual(byType[.reauth]?.issueKind, "connection_expired")

        XCTAssertEqual(byType[.prioritisedGameNeedsLinking]?.portalURL, "\(Self.portalBase)/app#/miner/account%2D1")
        XCTAssertEqual(byType[.prioritisedGameNeedsLinking]?.portalDestination, "miner")
        XCTAssertEqual(byType[.prioritisedGameNeedsLinking]?.issueKind, "account_link_required")

        XCTAssertEqual(byType[.campaignDetected]?.portalURL, "\(Self.portalBase)/app#/campaign/camp%2D1")
        XCTAssertEqual(byType[.campaignDetected]?.campaignId, "camp-1")

        XCTAssertEqual(byType[.campaignCompleted]?.portalURL, "\(Self.portalBase)/app#/drops")
        XCTAssertEqual(byType[.campaignCompleted]?.portalDestination, "drops")
    }

    /// With no public URL there is nothing honest to link to. SwiftBot should
    /// then render no button rather than one that cannot resolve.
    func testNoPortalConfiguredMeansNoPortalButton() async {
        let connection = RecordingConnectionService()
        let service = SwiftMinerDMEventService(connectionService: connection)

        await service.emitReauthRequired(
            accountId: "account-1", discordUserId: "discord-1",
            twitchUsername: "miner", priorityGames: []
        )

        let request = await connection.sentRequests.first
        XCTAssertNil(request?.portalURL)
        XCTAssertNil(request?.portalDestination)
        // The cause is still classified — it does not depend on the portal.
        XCTAssertEqual(request?.issueKind, "connection_expired")
    }

    func testPortalBaseCanBeRepointedAfterTheURLChanges() async {
        let connection = RecordingConnectionService()
        let service = SwiftMinerDMEventService(connectionService: connection)

        await service.updatePortalBase(Self.portalBase)
        await service.emitReauthRequired(
            accountId: "account-1", discordUserId: "discord-1",
            twitchUsername: "miner", priorityGames: []
        )

        let request = await connection.sentRequests.first
        XCTAssertEqual(request?.portalURL, "\(Self.portalBase)/app#/account/connection")
    }

    /// The catch-all type must be able to name its actual cause, so a DM can
    /// read "Twitch Subscription Required" instead of "Needs a Look".
    func testAccountActionCarriesItsClassifiedCauseAndCampaign() async {
        let connection = RecordingConnectionService()
        let service = SwiftMinerDMEventService(
            connectionService: connection,
            portalBase: Self.portalBase
        )

        await service.emitAccountActionRequired(
            accountId: "account-1",
            reason: "A paid Twitch subscription is required.",
            discordUserId: "discord-1",
            twitchUsername: "miner",
            priorityGames: [],
            issueKind: .subscriptionRequired,
            campaignId: "camp-9"
        )

        let request = await connection.sentRequests.first
        XCTAssertEqual(request?.issueKind, "subscription_required")
        XCTAssertEqual(request?.campaignId, "camp-9")
        XCTAssertEqual(request?.portalURL, "\(Self.portalBase)/app#/campaign/camp%2D9")
        XCTAssertEqual(request?.helpURL, SwiftMinerHelpLink.url(for: .subscriptionRequired))
    }

    func testUnclassifiedAccountActionStillLandsOnTheMiner() async {
        let connection = RecordingConnectionService()
        let service = SwiftMinerDMEventService(
            connectionService: connection,
            portalBase: Self.portalBase
        )

        await service.emitAccountActionRequired(
            accountId: "account-1", reason: "miner stalled",
            discordUserId: "discord-1", twitchUsername: "miner", priorityGames: []
        )

        let request = await connection.sentRequests.first
        XCTAssertEqual(request?.issueKind, "unknown")
        XCTAssertEqual(request?.portalURL, "\(Self.portalBase)/app#/miner/account%2D1")
        XCTAssertNil(request?.campaignId)
    }
}

extension SwiftMinerDMEventServiceTests {
    private func makeService(
        filter: SwiftMinerDMEventService.NotificationFilter?
    ) async -> (SwiftMinerDMEventService, RecordingConnectionService) {
        let connection = RecordingConnectionService()
        let service = SwiftMinerDMEventService(connectionService: connection, portalBase: "https://swiftminer.example.com")
        await service.setNotificationFilter(filter)
        return (service, connection)
    }

    private func completed(_ service: SwiftMinerDMEventService, campaign: String = "c1", account: String = "a1", owner: String? = "d1") async {
        await service.emitCampaignCompleted(
            campaignId: campaign, campaignName: "Launch", gameName: "THE FINALS", gameId: nil, gameArtworkURL: nil,
            accountId: account, minerDisplayName: "miner", discordUserId: owner, priorityGames: []
        )
    }

    func testDisabledEventSendsNothingAndDoesNotConsumeDedup() async {
        let (service, connection) = await makeService(filter: { _, event in event != .campaignClaimed })
        await completed(service)
        let sentWhileOff = await connection.sentRequests.count
        XCTAssertEqual(sentWhileOff, 0)

        // Turning it back on still announces the campaign: the skipped event
        // did not mark it as already notified.
        await service.setNotificationFilter { _, _ in true }
        await completed(service)
        let sentAfter = await connection.sentRequests.count
        XCTAssertEqual(sentAfter, 1)
    }

    func testFilterReceivesTheAccountAndEvent() async {
        let seen = EventLog()
        let (service, _) = await makeService(filter: { accountId, event in
            await seen.append(accountId, event)
            return true
        })
        await service.emitReauthRequired(accountId: "a1", discordUserId: "d1", twitchUsername: "miner", priorityGames: [])
        await service.emitAccountActionRequired(accountId: "a2", reason: "stalled", discordUserId: "d2", twitchUsername: "m2", priorityGames: [])
        await service.emitWelcomeBack(accountId: "a3", discordUserId: "d3", twitchUsername: "m3", priorityGames: [])
        let entries = await seen.entries
        XCTAssertEqual(entries.map(\.0), ["a1", "a2", "a3"])
        XCTAssertEqual(entries.map(\.1), [.signInRequired, .signInRequired, nil])
    }

    func testWithoutAFilterBehaviourIsUnchanged() async {
        let (service, connection) = await makeService(filter: nil)
        await completed(service, campaign: "c1")
        await completed(service, campaign: "c2", owner: nil)
        let sent = await connection.sentRequests.count
        XCTAssertEqual(sent, 1, "A DM when there is a Discord owner, nothing otherwise")
    }

    @MainActor
    func testDisablingIntegrationStopsLinkConfirmationAndRemainingAnnouncements() async {
        let original = Settings.shared.swiftBotEnabled
        defer { Settings.shared.swiftBotEnabled = original }
        let connection = RecordingConnectionService()
        Settings.shared.swiftBotEnabled = false
        await NavigationModel.confirmLinkedAccount(using: connection, to: "disabled", username: "miner")
        Settings.shared.swiftBotEnabled = true
        await NavigationModel.confirmLinkedAccount(using: connection, to: "enabled", username: "miner")
        let confirmations = await connection.confirmations
        XCTAssertEqual(confirmations, ["enabled"])

        await connection.disableAfterNextEvent()
        let sent = await NavigationModel.sendDashboardAnnouncements(using: connection, to: ["one", "two"])
        let requests = await connection.sentRequests
        XCTAssertEqual(sent, 1)
        XCTAssertEqual(requests.map(\.eventId), ["webDashboardAvailable:one"])
    }

    func testDisablingIntegrationStopsAutomaticDMsAndPreservesPendingRetry() async {
        let (service, connection) = await makeService(filter: NavigationModel.automaticDMFilter)
        let original = await MainActor.run {
            let previous = Settings.shared.swiftBotEnabled
            Settings.shared.swiftBotEnabled = true
            return previous
        }
        await connection.failNext(1)
        await completed(service)
        await MainActor.run { Settings.shared.swiftBotEnabled = false }
        await completed(service)
        await service.emitWelcomeBack(accountId: "a1", discordUserId: "d1", twitchUsername: "miner", priorityGames: [])
        let disabled = await connection.sentRequests
        XCTAssertEqual(disabled.count, 1)

        await MainActor.run { Settings.shared.swiftBotEnabled = true }
        await completed(service)
        await completed(service)
        let restored = await connection.sentRequests
        await MainActor.run { Settings.shared.swiftBotEnabled = original }
        XCTAssertEqual(restored.count, 2)
        XCTAssertEqual(restored.first?.eventId, restored.last?.eventId)
    }

    func testFailedDeliveryAllowsRetryButSuccessSuppressesDuplicates() async {
        let (service, connection) = await makeService(filter: nil)
        await connection.failNext(2)
        for _ in 0..<3 {
            await completed(service)
            await service.emitReauthRequired(accountId: "a", discordUserId: "d", twitchUsername: nil, priorityGames: [])
        }
        let requests = await connection.sentRequests
        XCTAssertEqual(requests.filter { $0.messageType == .campaignCompleted }.count, 2)
        XCTAssertEqual(requests.filter { $0.messageType == .reauth }.count, 2)
    }

    func testRepeatedDeliveryFailureThrottlesOnlyThatRecipient() async {
        let connection = RecordingConnectionService()
        let time = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
        let service = SwiftMinerDMEventService(connectionService: connection, now: { time.withLock { $0 } })
        await connection.failNext(2)
        for _ in 0..<10 { await completed(service) }
        await completed(service, owner: "d2")
        let duringOutage = await connection.sentRequests
        XCTAssertEqual(duringOutage.count, 3)
        time.withLock { $0 += .seconds(30) }
        await completed(service)
        await completed(service)
        let afterRecovery = await connection.sentRequests
        XCTAssertEqual(afterRecovery.count, 4)
        XCTAssertEqual(afterRecovery.first?.eventId, afterRecovery.last?.eventId)
    }

    /// Several miners usually work the same campaign. One owner's DM must not
    /// suppress another's, while one owner is still told once per campaign.
    func testDedupIsPerRecipient() async {
        let (service, connection) = await makeService(filter: nil)
        await completed(service, account: "a1", owner: "d1")
        await completed(service, account: "a2", owner: "d2")
        await completed(service, account: "a3", owner: "d1")
        await completed(service, account: "a4", owner: nil)

        for account in ["a1", "a2", "a3"] {
            await service.emitCampaignDetected(
                campaignId: "c9", campaignName: "Kickoff", gameName: "Marvel Rivals", gameId: nil, gameArtworkURL: nil,
                accountId: account, minerDisplayName: "miner", discordUserId: account == "a2" ? "d2" : "d1", priorityGames: []
            )
            await service.emitPrioritisedGameNeedsLinking(
                gameName: "Marvel Rivals", gameId: nil, accountId: account, minerDisplayName: "miner",
                discordUserId: account == "a2" ? "d2" : "d1", priorityGames: []
            )
        }

        let requests = await connection.sentRequests
        XCTAssertEqual(requests.filter { $0.messageType == .campaignCompleted }.count, 2)
        XCTAssertEqual(requests.filter { $0.messageType == .campaignDetected }.count, 2)
        XCTAssertEqual(requests.filter { $0.messageType == .prioritisedGameNeedsLinking }.count, 2)
    }
}

private actor EventLog {
    private(set) var entries: [(String?, MinerNotificationEvent?)] = []
    func append(_ accountId: String?, _ event: MinerNotificationEvent?) { entries.append((accountId, event)) }
}

private actor RecordingConnectionService: SwiftBotConnectionService {
    private(set) var sentRequests: [SwiftBotDMRequest] = []

    func updateEndpoint(_ urlString: String) async {}

    func checkHealth() async -> SwiftBotConnectionState { .connected }

    func sendTestEvent() async -> Bool { true }

    func fetchDiscordUsers() async -> [SwiftBotDiscordUser] { [] }

    private(set) var confirmations: [String] = []
    private var disableAfterEvent = false
    func disableAfterNextEvent() { disableAfterEvent = true }

    func sendLinkedDM(to discordUserId: String, twitchUsername: String?, priorityGames: [String], portalBase: String?) async -> Bool {
        confirmations.append(discordUserId)
        return true
    }

    func sendDebugDM(to discordUserId: String, request: SwiftBotDMRequest) async -> Bool {
        sentRequests.append(request)
        return true
    }

    private var failures = 0
    func failNext(_ count: Int) { failures = count }

    func sendEventDM(to discordUserId: String, request: SwiftBotDMRequest) async -> Bool {
        sentRequests.append(request)
        if disableAfterEvent {
            disableAfterEvent = false
            await MainActor.run { Settings.shared.swiftBotEnabled = false }
        }
        if failures > 0 { failures -= 1; return false }
        return true
    }
}

final class OperatorAlertTests: XCTestCase {
    func testOperatorAlertIsAnAccountActionDMWithTheReason() async {
        let connection = RecordingConnectionService()
        let service = SwiftMinerDMEventService(connectionService: connection)

        await service.emitOperatorAlert(
            key: "outage:Inventory",
            reason: "Twitch has been answering Inventory with server errors for 15 minutes.",
            operatorAccountId: "account-1",
            discordUserId: "discord-1",
            twitchUsername: "operator"
        )

        let requests = await connection.sentRequests
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(requests.first?.messageType, .accountActionRequired)
        XCTAssertEqual(requests.first?.issueKind, "unknown")
        XCTAssertEqual(requests.first?.recoveryReason, "Twitch has been answering Inventory with server errors for 15 minutes.")
        XCTAssertTrue(requests.first?.eventId?.hasPrefix("operatorAlert:") == true)
    }

    func testSameProblemIsDMedOncePerCooldownButOthersStillArrive() async {
        let connection = RecordingConnectionService()
        let service = SwiftMinerDMEventService(connectionService: connection)

        for key in ["outage:Inventory", "outage:Inventory", "compatibility:ViewerDropsDashboard"] {
            await service.emitOperatorAlert(
                key: key, reason: "reason", operatorAccountId: "account-1",
                discordUserId: "discord-1", twitchUsername: "operator"
            )
        }

        let requests = await connection.sentRequests
        XCTAssertEqual(requests.count, 2)
    }

    func testOperatorAlertDoesNotConsumeTheAccountActionCooldown() async {
        let connection = RecordingConnectionService()
        let service = SwiftMinerDMEventService(connectionService: connection)

        await service.emitOperatorAlert(
            key: "outage:Inventory", reason: "reason", operatorAccountId: "account-1",
            discordUserId: "discord-1", twitchUsername: "operator"
        )
        await service.emitAccountActionRequired(
            accountId: "account-1", reason: "miner stalled",
            discordUserId: "discord-1", twitchUsername: "operator", priorityGames: []
        )

        let requests = await connection.sentRequests
        XCTAssertEqual(requests.count, 2)
    }

    func testNoDiscordOwnerMeansNoDM() async {
        let connection = RecordingConnectionService()
        let service = SwiftMinerDMEventService(connectionService: connection)

        await service.emitOperatorAlert(
            key: "outage:Inventory", reason: "reason", operatorAccountId: "account-1",
            discordUserId: nil, twitchUsername: "operator"
        )

        let requests = await connection.sentRequests
        XCTAssertTrue(requests.isEmpty)
    }
}

final class TwitchOutageTrackerTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    func testBriefServiceErrorsDoNotCountAsAnOutage() {
        var tracker = TwitchOutageTracker()
        XCTAssertNil(tracker.recordFailure(operation: "Inventory", at: start))
        XCTAssertNil(tracker.recordFailure(operation: "Inventory", at: start.addingTimeInterval(120)))
    }

    func testFailuresThatContinueForFifteenMinutesAreAnOutage() {
        var tracker = TwitchOutageTracker()
        var result: TimeInterval?
        for minute in stride(from: 0, through: 15, by: 3) {
            result = tracker.recordFailure(operation: "Inventory", at: start.addingTimeInterval(Double(minute) * 60))
        }
        XCTAssertEqual(result, 15 * 60)
    }

    func testAQuietSpellStartsTheClockAgain() {
        var tracker = TwitchOutageTracker()
        _ = tracker.recordFailure(operation: "Inventory", at: start)
        _ = tracker.recordFailure(operation: "Inventory", at: start.addingTimeInterval(8 * 60))
        // Eleven minutes with no failure: the next one is a new incident.
        XCTAssertNil(tracker.recordFailure(operation: "Inventory", at: start.addingTimeInterval(19 * 60)))
    }

    func testOperationsAreTrackedSeparately() {
        var tracker = TwitchOutageTracker()
        _ = tracker.recordFailure(operation: "Inventory", at: start)
        _ = tracker.recordFailure(operation: "Inventory", at: start.addingTimeInterval(9 * 60))
        XCTAssertNil(tracker.recordFailure(operation: "ViewerDropsDashboard", at: start.addingTimeInterval(16 * 60)))
        XCTAssertNotNil(tracker.recordFailure(operation: "Inventory", at: start.addingTimeInterval(16 * 60)))
    }
}

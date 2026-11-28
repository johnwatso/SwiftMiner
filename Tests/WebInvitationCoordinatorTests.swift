import Foundation
import XCTest
@testable import SwiftMiner
@testable import SwiftMinerService
import SwiftMinerCore

@MainActor
final class WebInvitationCoordinatorTests: XCTestCase {

    func testConcurrentCreatesCannotExceedThePendingLimit() async throws {
        let twitch = Gate()
        let harness = Harness()
        harness.startDeviceFlow = {
            await twitch.wait()
            return Harness.flowThatNeverConnects()
        }
        let coordinator = harness.makeCoordinator()

        let creates = (0..<WebInvitationCoordinator.maxPendingInvitations).map { _ in
            Task { try await coordinator.createInvitation() }
        }
        await twitch.waitForArrivals(WebInvitationCoordinator.maxPendingInvitations)

        // Every slot is reserved while Twitch is still answering the first three.
        await assertThrows(.tooManyPending) { try await coordinator.createInvitation() }

        twitch.open()
        for create in creates {
            let invitation = try await create.value
            XCTAssertEqual(invitation.status, .pending)
        }
        await assertThrows(.tooManyPending) { try await coordinator.createInvitation() }
    }

    func testFailedCreateReleasesItsReservation() async throws {
        let harness = Harness()
        var attempts = 0
        harness.startDeviceFlow = {
            attempts += 1
            if attempts == 1 { throw URLError(.timedOut) }
            return Harness.flowThatNeverConnects()
        }
        let coordinator = harness.makeCoordinator()

        await assertThrows(.startFailed) { try await coordinator.createInvitation() }
        for _ in 0..<WebInvitationCoordinator.maxPendingInvitations {
            _ = try await coordinator.createInvitation()
        }
    }

    func testConcurrentSendsDeliverOnlyOneDM() async throws {
        let swiftBot = Gate()
        let harness = Harness()
        harness.sendDiscordInvitation = { _ in
            await swiftBot.wait()
            return true
        }
        let coordinator = harness.makeCoordinator()
        let invitation = try await coordinator.createInvitation()

        let first = Task { try await coordinator.sendInvitation(id: invitation.id, toDiscordId: Harness.friend.id) }
        await swiftBot.waitForArrivals(1)

        await assertThrows(.alreadySent) {
            try await coordinator.sendInvitation(id: invitation.id, toDiscordId: Harness.friend.id)
        }

        swiftBot.open()
        let sent = try await first.value
        XCTAssertEqual(sent.delivery, .discord)
        XCTAssertEqual(sent.recipient?.discordId, Harness.friend.id)
        XCTAssertEqual(harness.deliveredTo, [Harness.friend.id])

        await assertThrows(.alreadySent) {
            try await coordinator.sendInvitation(id: invitation.id, toDiscordId: Harness.friend.id)
        }
    }

    func testFailedDeliveryAllowsARetry() async throws {
        let harness = Harness()
        var deliveries = 0
        harness.sendDiscordInvitation = { _ in
            deliveries += 1
            return deliveries > 1
        }
        let coordinator = harness.makeCoordinator()
        let invitation = try await coordinator.createInvitation()

        await assertThrows(.deliveryFailed) {
            try await coordinator.sendInvitation(id: invitation.id, toDiscordId: Harness.friend.id)
        }
        let sent = try await coordinator.sendInvitation(id: invitation.id, toDiscordId: Harness.friend.id)
        XCTAssertEqual(sent.delivery, .discord)
    }

    func testCancellingWhileMembersLoadPreventsDelivery() async throws {
        let members = Gate()
        let harness = Harness()
        harness.discordMembers = {
            await members.wait()
            return [Harness.friend]
        }
        let coordinator = harness.makeCoordinator()
        let invitation = try await coordinator.createInvitation()

        let send = Task { try await coordinator.sendInvitation(id: invitation.id, toDiscordId: Harness.friend.id) }
        await members.waitForArrivals(1)
        try await coordinator.cancelInvitation(id: invitation.id)
        members.open()

        do {
            _ = try await send.value
            XCTFail("A cancelled invitation must not be delivered")
        } catch let error as WebInvitationError {
            XCTAssertEqual(error, .notPending)
        }
        XCTAssertTrue(harness.deliveredTo.isEmpty)
    }

    func testOnlyEligibleMembersCanBeSentTo() async throws {
        let harness = Harness()
        let bot = SwiftBotDiscordUser(id: "222222222222222222", displayName: "Bot", isBot: true)
        let linked = SwiftBotDiscordUser(id: "333333333333333333", displayName: "Linked")
        harness.members = [Harness.friend, bot, linked]
        harness.linkedIds = [linked.id]
        let coordinator = harness.makeCoordinator()

        let listed = try await coordinator.invitableMembers()
        XCTAssertEqual(listed.map(\.discordId), [Harness.friend.id])

        let invitation = try await coordinator.createInvitation()
        for id in [bot.id, linked.id, "444444444444444444"] {
            await assertThrows(.invalidRecipient) {
                try await coordinator.sendInvitation(id: invitation.id, toDiscordId: id)
            }
        }
        XCTAssertTrue(harness.deliveredTo.isEmpty)
    }

    func testDiscordDeliveryRequiresSwiftBot() async throws {
        let harness = Harness()
        harness.discordAvailable = false
        let coordinator = harness.makeCoordinator()
        let availability = await coordinator.availability()
        XCTAssertFalse(availability.discordDelivery)

        let invitation = try await coordinator.createInvitation()
        await assertThrows(.swiftBotUnavailable) {
            try await coordinator.sendInvitation(id: invitation.id, toDiscordId: Harness.friend.id)
        }
        await assertThrows(.swiftBotUnavailable) { try await coordinator.invitableMembers() }
    }

    func testExpiredInvitationCannotBeSent() async throws {
        let harness = Harness()
        let coordinator = harness.makeCoordinator()
        let invitation = try await coordinator.createInvitation()

        harness.clock = harness.clock.addingTimeInterval(31 * 60)
        let expired = try await coordinator.invitation(id: invitation.id)
        XCTAssertEqual(expired.status, .expired)
        await assertThrows(.expired) {
            try await coordinator.sendInvitation(id: invitation.id, toDiscordId: Harness.friend.id)
        }
    }

    func testConnectedInvitationAddsTheAccountOnce() async throws {
        let harness = Harness()
        let account = Account(
            id: "twitch-friend",
            username: "friend",
            accessToken: "access",
            refreshToken: "refresh",
            tokenExpiry: Date().addingTimeInterval(3600),
            scopes: []
        )
        harness.startDeviceFlow = {
            WebInvitationCoordinator.DeviceFlow(userCode: "ABCDEFGH", expiresIn: 1800, waitForAccount: { account })
        }
        let coordinator = harness.makeCoordinator()
        let invitation = try await coordinator.createInvitation()
        XCTAssertTrue(invitation.invitationURL.hasPrefix("https://swiftminer.app/setup/"))
        XCTAssertFalse(invitation.invitationURL.contains("ABCDEFGH"), "The code is only carried encoded in the fragment")

        var current = invitation
        for _ in 0..<100 where current.status == .pending {
            await Task.yield()
            current = try await coordinator.invitation(id: invitation.id)
        }
        XCTAssertEqual(current.status, .connected)
        XCTAssertEqual(current.connectedAccount?.username, "friend")
        XCTAssertEqual(harness.addedAccountIds, ["twitch-friend"])
    }

    func testTwitchEndingTheFlowAtItsDeadlineReadsAsExpiredNotFailed() async throws {
        let harness = Harness()
        let twitch = Gate()
        harness.startDeviceFlow = {
            WebInvitationCoordinator.DeviceFlow(userCode: "WAITCODE", expiresIn: 1800, waitForAccount: {
                await twitch.wait()
                throw URLError(.timedOut)
            })
        }
        let coordinator = harness.makeCoordinator()
        let invitation = try await coordinator.createInvitation()

        // Twitch reports the dead code a few seconds before our own deadline passes.
        harness.clock = harness.clock.addingTimeInterval(1800 - 5)
        twitch.open()
        let status = try await waitForTerminalStatus(coordinator, id: invitation.id)
        XCTAssertEqual(status.status, .expired)
    }

    func testEarlyDeviceFlowErrorIsAFailure() async throws {
        let harness = Harness()
        harness.startDeviceFlow = {
            WebInvitationCoordinator.DeviceFlow(userCode: "WAITCODE", expiresIn: 1800, waitForAccount: {
                throw URLError(.userAuthenticationRequired)
            })
        }
        let coordinator = harness.makeCoordinator()
        let invitation = try await coordinator.createInvitation()
        let status = try await waitForTerminalStatus(coordinator, id: invitation.id)
        XCTAssertEqual(status.status, .failed)
    }

    func testConnectedAccountPicksUpItsPictureOnALaterPoll() async throws {
        let harness = Harness()
        let account = Account(
            id: "twitch-friend", username: "friend", accessToken: "a", refreshToken: "r",
            tokenExpiry: Date().addingTimeInterval(3600), scopes: []
        )
        harness.startDeviceFlow = {
            WebInvitationCoordinator.DeviceFlow(userCode: "ABCDEFGH", expiresIn: 1800, waitForAccount: { account })
        }
        let coordinator = harness.makeCoordinator()
        let invitation = try await coordinator.createInvitation()

        let connected = try await waitForTerminalStatus(coordinator, id: invitation.id)
        XCTAssertEqual(connected.status, .connected)
        XCTAssertNil(connected.connectedAccount?.profileImageURL)

        harness.avatars["twitch-friend"] = URL(string: "http://insecure.example/friend.png")
        let insecure = try await coordinator.invitation(id: invitation.id)
        XCTAssertNil(insecure.connectedAccount?.profileImageURL, "Only HTTPS pictures reach the dashboard")

        harness.avatars["twitch-friend"] = URL(string: "https://static-cdn.jtvnw.net/user/friend.png")
        let later = try await coordinator.invitation(id: invitation.id)
        XCTAssertEqual(later.connectedAccount?.profileImageURL, "https://static-cdn.jtvnw.net/user/friend.png")
    }

    private func waitForTerminalStatus(_ coordinator: WebInvitationCoordinator, id: String) async throws -> WebInvitation {
        var current = try await coordinator.invitation(id: id)
        for _ in 0..<200 where current.status == .pending {
            await Task.yield()
            current = try await coordinator.invitation(id: id)
        }
        return current
    }

    // MARK: - Helpers

    private func assertThrows<T>(
        _ expected: WebInvitationError,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ body: () async throws -> T
    ) async {
        do {
            _ = try await body()
            XCTFail("Expected \(expected)", file: file, line: line)
        } catch let error as WebInvitationError {
            XCTAssertEqual(error, expected, file: file, line: line)
        } catch {
            XCTFail("Unexpected error \(error)", file: file, line: line)
        }
    }
}

/// Holds callers at a suspension point until the test opens it.
@MainActor
private final class Gate {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false
    private(set) var arrivals = 0

    func wait() async {
        arrivals += 1
        guard !isOpen else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func waitForArrivals(_ count: Int) async {
        while arrivals < count { await Task.yield() }
    }

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters.removeAll()
    }
}

@MainActor
private final class Harness {
    static let friend = SwiftBotDiscordUser(id: "111111111111111111", displayName: "Friend", username: "friend")

    var startDeviceFlow: @MainActor () async throws -> WebInvitationCoordinator.DeviceFlow = { Harness.flowThatNeverConnects() }
    var sendDiscordInvitation: @MainActor (String) async -> Bool = { _ in true }
    var discordMembers: (@MainActor () async -> [SwiftBotDiscordUser])?
    var members: [SwiftBotDiscordUser] = [Harness.friend]
    var linkedIds: Set<String> = []
    var discordAvailable = true
    var clock = Date(timeIntervalSince1970: 1_800_000_000)
    private(set) var deliveredTo: [String] = []
    private(set) var addedAccountIds: [String] = []
    var avatars: [String: URL] = [:]

    nonisolated static func flowThatNeverConnects() -> WebInvitationCoordinator.DeviceFlow {
        WebInvitationCoordinator.DeviceFlow(userCode: "WAITCODE", expiresIn: 1800, waitForAccount: {
            try await Task.sleep(for: .seconds(3600))
            throw CancellationError()
        })
    }

    func makeCoordinator() -> WebInvitationCoordinator {
        WebInvitationCoordinator(dependencies: .init(
            startDeviceFlow: { [unowned self] in try await self.startDeviceFlow() },
            inviterName: { "Operator" },
            discordDeliveryAvailable: { [unowned self] in self.discordAvailable },
            discordMembers: { [unowned self] in
                if let discordMembers = self.discordMembers { return await discordMembers() }
                return self.members
            },
            linkedDiscordIds: { [unowned self] in self.linkedIds },
            sendDiscordInvitation: { [unowned self] discordId, _, _, _ in
                let sent = await self.sendDiscordInvitation(discordId)
                if sent { self.deliveredTo.append(discordId) }
                return sent
            },
            isMined: { [unowned self] accountId in self.addedAccountIds.contains(accountId) },
            addAccount: { [unowned self] account in self.addedAccountIds.append(account.id) },
            profileImageURL: { [unowned self] accountId in self.avatars[accountId] },
            now: { [unowned self] in self.clock }
        ))
    }
}

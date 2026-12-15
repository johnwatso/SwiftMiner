import Foundation
import SwiftMinerCore
import SwiftMinerService

/// Backs the web dashboard's operator invitations with the same device-code
/// flow and setup link the native "Send It to Them" / "Invite via SwiftBot"
/// options use. Each invitation polls Twitch on its own task, so the friend can
/// finish setting up after the operator has closed the dashboard.
///
/// Main-actor isolated, but every `await` is a suspension point other requests
/// can run through, so limits are reserved before suspending and state is
/// re-read afterwards.
@MainActor
final class WebInvitationCoordinator: WebInvitationProvider {
    static let maxPendingInvitations = 3
    /// Finished invitations stay readable briefly so a polling page sees the outcome.
    static let finishedRetention: TimeInterval = 60 * 60

    /// A started Twitch device flow: the code for the setup link, and a wait
    /// that returns the signed-in account (or throws once it expires).
    struct DeviceFlow: Sendable {
        let userCode: String
        let expiresIn: TimeInterval
        let waitForAccount: @Sendable () async throws -> Account
    }

    /// Everything the coordinator needs from the app, injectable for tests.
    struct Dependencies {
        var startDeviceFlow: @MainActor () async throws -> DeviceFlow
        var inviterName: @MainActor () -> String
        var discordDeliveryAvailable: @MainActor () -> Bool
        var discordMembers: @MainActor () async -> [SwiftBotDiscordUser]
        var linkedDiscordIds: @MainActor () -> Set<String>
        var sendDiscordInvitation: @MainActor (_ discordId: String, _ url: String, _ inviter: String, _ expiresAt: Date) async -> Bool
        var isMined: @MainActor (_ accountId: String) -> Bool
        var addAccount: @MainActor (Account) throws -> Void
        /// The connected account's picture, if resolved; starts resolving it otherwise.
        var profileImageURL: @MainActor (_ accountId: String) -> URL? = { _ in nil }
        var now: @MainActor () -> Date = { Date() }
    }

    private struct Record {
        let id: String
        let invitationURL: String
        let inviterDisplayName: String
        let expiresAt: Date
        var status: WebInvitation.Status = .pending
        var delivery: WebInvitation.Delivery = .link
        var recipient: WebInvitationRecipient?
        var connectedAccount: WebInvitationConnectedAccount?
        var finishedAt: Date?
        var pollingTask: Task<Void, Never>?

        var snapshot: WebInvitation {
            WebInvitation(
                id: id,
                invitationURL: invitationURL,
                expiresAt: expiresAt,
                status: status,
                delivery: delivery,
                recipient: recipient,
                connectedAccount: connectedAccount
            )
        }
    }

    private let dependencies: Dependencies
    private var records: [String: Record] = [:]
    /// Creates waiting on Twitch, counted against the pending limit.
    private var reservedCreates = 0
    /// Invitations with a SwiftBot delivery in flight, so a double click can't DM twice.
    private var sendingIds: Set<String> = []

    init(dependencies: Dependencies) {
        self.dependencies = dependencies
    }

    convenience init(model: NavigationModel) {
        self.init(dependencies: .live(model: model))
    }

    // MARK: - WebInvitationProvider

    func availability() async -> WebInvitationAvailability {
        WebInvitationAvailability(available: true, discordDelivery: dependencies.discordDeliveryAvailable())
    }

    func createInvitation() async throws(WebInvitationError) -> WebInvitation {
        refreshExpiry()
        let pending = records.values.filter { $0.status == .pending }.count
        guard pending + reservedCreates < Self.maxPendingInvitations else { throw .tooManyPending }
        reservedCreates += 1
        defer { reservedCreates -= 1 }

        let flow: DeviceFlow
        do {
            flow = try await dependencies.startDeviceFlow()
        } catch {
            Logger.auth.error("Web invitation could not start a device flow: \(error.localizedDescription)")
            throw .startFailed
        }

        let invitation = SwiftMinerInvitation(
            inviterName: dependencies.inviterName(),
            deviceCode: flow.userCode,
            expiresAt: dependencies.now().addingTimeInterval(flow.expiresIn)
        )
        let id = UUID().uuidString
        var record = Record(
            id: id,
            invitationURL: invitation.invitationURL.absoluteString,
            inviterDisplayName: invitation.inviterDisplayName,
            expiresAt: invitation.expiresAt
        )
        record.pollingTask = Task { [weak self] in
            do {
                let account = try await flow.waitForAccount()
                self?.complete(id: id, with: account)
            } catch {
                guard !Task.isCancelled else { return }
                self?.deviceFlowEnded(id: id)
            }
        }
        records[id] = record
        Logger.auth.info("Created web invitation \(id)")
        return record.snapshot
    }

    func invitation(id: String) async throws(WebInvitationError) -> WebInvitation {
        refreshExpiry()
        guard var record = records[id] else { throw .notFound }
        // The picture usually resolves a moment after the account connects, so it is
        // read on every poll rather than frozen at connection time.
        if let connected = record.connectedAccount, connected.profileImageURL == nil,
           let url = dependencies.profileImageURL(connected.accountId).flatMap(WebCampaignReward.artworkURL) {
            record.connectedAccount = WebInvitationConnectedAccount(
                accountId: connected.accountId,
                username: connected.username,
                profileImageURL: url
            )
            records[id] = record
        }
        return record.snapshot
    }

    func sendInvitation(id: String, toDiscordId discordId: String) async throws(WebInvitationError) -> WebInvitation {
        try requireSendable(id)
        guard dependencies.discordDeliveryAvailable() else { throw .swiftBotUnavailable }
        sendingIds.insert(id)
        defer { sendingIds.remove(id) }

        // Only someone the picker would offer: a person in the server who isn't already linked.
        guard let member = await eligibleDiscordMembers().first(where: { $0.id == discordId }) else {
            throw .invalidRecipient
        }

        // Cancellation, expiry or a connection may have landed while SwiftBot listed members.
        try requireSendable(id, ignoringInFlight: true)
        guard let record = records[id] else { throw .notFound }
        let sent = await dependencies.sendDiscordInvitation(
            member.id,
            record.invitationURL,
            record.inviterDisplayName,
            record.expiresAt
        )
        guard sent else { throw .deliveryFailed }

        // The DM has gone out, so record it even if the invitation changed state meanwhile.
        guard var current = records[id] else { throw .notFound }
        current.delivery = .discord
        current.recipient = WebInvitationRecipient(discordId: member.id, displayName: member.displayName)
        records[id] = current
        return current.snapshot
    }

    func cancelInvitation(id: String) async throws(WebInvitationError) {
        refreshExpiry()
        guard records[id] != nil else { throw .notFound }
        finish(id: id, as: .cancelled)
    }

    func invitableMembers() async throws(WebInvitationError) -> [WebInvitationMember] {
        guard dependencies.discordDeliveryAvailable() else { throw .swiftBotUnavailable }
        return await eligibleDiscordMembers()
            .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
            .map {
                WebInvitationMember(
                    discordId: $0.id,
                    displayName: $0.displayName,
                    username: $0.username,
                    avatarURL: $0.avatarURL?.absoluteString
                )
            }
    }

    // MARK: - Lifecycle

    /// An invitation can be sent once, while it is still open.
    private func requireSendable(_ id: String, ignoringInFlight: Bool = false) throws(WebInvitationError) {
        refreshExpiry()
        guard let record = records[id] else { throw .notFound }
        guard record.delivery != .discord, ignoringInFlight || !sendingIds.contains(id) else { throw .alreadySent }
        switch record.status {
        case .pending: return
        case .expired: throw .expired
        case .connected, .cancelled, .failed: throw .notPending
        }
    }

    private func eligibleDiscordMembers() async -> [SwiftBotDiscordUser] {
        let members = await dependencies.discordMembers()
        return SwiftBotInvitationEligibility.eligibleMembers(from: members, excluding: dependencies.linkedDiscordIds())
    }

    private func complete(id: String, with account: Account) {
        guard records[id]?.status == .pending else { return }
        // Someone already mined here re-signing through an invitation only refreshes their token.
        if !dependencies.isMined(account.id) {
            do {
                try dependencies.addAccount(account)
            } catch {
                Logger.auth.error("Web invitation \(id) connected but the account could not be added: \(error.localizedDescription)")
                finish(id: id, as: .failed)
                return
            }
        }
        records[id]?.connectedAccount = WebInvitationConnectedAccount(accountId: account.id, username: account.username)
        finish(id: id, as: .connected)
        Logger.auth.info("Web invitation \(id) connected \(account.username)")
    }

    /// Twitch ends the device flow itself when the code runs out, a poll or two
    /// after our own deadline; that is an expiry, not a failure, to the operator.
    private func deviceFlowEnded(id: String) {
        guard let record = records[id] else { return }
        let expired = dependencies.now() >= record.expiresAt.addingTimeInterval(-Self.expiryGrace)
        finish(id: id, as: expired ? .expired : .failed)
    }

    /// Twitch polls every few seconds, so its expiry can be reported slightly early or late.
    static let expiryGrace: TimeInterval = 15

    private func finish(id: String, as status: WebInvitation.Status) {
        guard var record = records[id], record.status == .pending else { return }
        record.pollingTask?.cancel()
        record.pollingTask = nil
        record.status = status
        record.finishedAt = dependencies.now()
        records[id] = record
    }

    /// Expires overdue invitations and forgets ones that finished long ago.
    private func refreshExpiry() {
        let now = dependencies.now()
        for (id, record) in records where record.status == .pending && record.expiresAt <= now {
            finish(id: id, as: .expired)
        }
        records = records.filter { _, record in
            guard let finishedAt = record.finishedAt else { return true }
            return now.timeIntervalSince(finishedAt) < Self.finishedRetention
        }
    }
}

extension WebInvitationCoordinator.Dependencies {
    static func live(model: NavigationModel) -> Self {
        Self(
            startDeviceFlow: { [manager = model.minerManager] in
                let authService = TwitchAuthService(
                    clientId: Settings.shared.resolvedSignInClientId,
                    tokenStore: TokenStoreFactory.makeDefault()
                )
                let response = try await authService.initiateDeviceFlow()
                return WebInvitationCoordinator.DeviceFlow(
                    userCode: response.userCode,
                    expiresIn: TimeInterval(response.expiresIn),
                    waitForAccount: {
                        try await authService.pollForToken(deviceCode: response.deviceCode, interval: response.interval) {
                            try await manager.saveSignIn($0)
                        }
                    }
                )
            },
            inviterName: { [weak model] in
                AdditionalAccountSetup.inviterName(accounts: model?.minerManager.miners.map {
                    (name: $0.username, isOperator: $0.isOperator)
                } ?? [])
            },
            discordDeliveryAvailable: { [weak model] in
                Settings.shared.swiftBotEnabled && model?.swiftBotState == .connected
            },
            discordMembers: { [weak model] in
                await model?.swiftBotConnectionService.fetchDiscordUsers() ?? []
            },
            linkedDiscordIds: { [weak model] in
                Set(model?.minerManager.miners.compactMap(\.ownerDiscordId) ?? [])
            },
            sendDiscordInvitation: { [weak model] discordId, url, inviter, expiresAt in
                guard let model else { return false }
                return await model.swiftBotConnectionService.sendFriendInvitationDM(
                    to: discordId,
                    invitationURL: url,
                    inviterDisplayName: inviter,
                    expiresAt: expiresAt
                )
            },
            isMined: { [weak model] accountId in
                model?.minerManager.miners.contains { $0.accountId == accountId } ?? false
            },
            addAccount: { [weak model] account in
                guard let model else { throw WebInvitationError.unavailable("SwiftMiner is not available.") }
                try model.addAndStartAccount(account)
                // Same as the native sheet: resolve their picture for the success state.
                Task { @MainActor [weak model] in
                    guard let model,
                          let miner = model.minerManager.miners.first(where: { $0.accountId == account.id }) else { return }
                    await TwitchAvatarStore.shared.refresh(miner: miner, manager: model.minerManager)
                }
            },
            profileImageURL: { accountId in
                TwitchAvatarStore.shared.url(forAccountId: accountId)
            }
        )
    }
}

extension NavigationModel {
    /// Adds a newly signed-in account to the fleet and starts mining with the
    /// operator's current settings — what the native Add Account sheet does.
    @discardableResult
    func addAndStartAccount(_ account: Account) throws -> String {
        // The engine must use the client ID that issued the token, which may come from Settings.
        minerManager.updateClientId(Settings.shared.resolvedClientId)
        let minerId = try minerManager.addAccount(account)
        Task {
            let settings = Settings.shared
            try? await minerManager.startMiner(
                minerId: minerId,
                priorityGames: settings.priorityGames(forAccountId: account.id),
                excludedGames: settings.excludedGames(forAccountId: account.id),
                strategy: settings.miningStrategy,
                enableBadgesEmotes: settings.enableBadgesEmotes,
                showClaimNotifications: settings.showClaimNotifications && settings.allowsOperatorNotifications(),
                avoidDuplicateStreams: settings.avoidDuplicateStreams,
                antiStallRecoveryEnabled: settings.antiStallRecoveryEnabled,
                prioritiseFollowedStreamers: settings.prioritiseFollowedStreamers,
                failoverStreamers: settings.gameFailoverStreamers
            )
        }
        return minerId
    }
}

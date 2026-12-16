import CryptoKit
import Foundation
import SwiftMinerCore

/// A verified login is only a candidate for mining. Bind the approval and
/// device flow to the original server-side session, never to a submitted ID.
struct SetupIdentity: Codable, Sendable, Equatable {
    let twitchID: String
    let login: String
    let discordID: String?

    init?(session: WebSessionRecord) {
        guard session.principalType == "setup",
              let value = try? JSONDecoder().decode(Self.self, from: Data(session.principalId.utf8)) else { return nil }
        self = value
    }

    init(twitchID: String, login: String, discordID: String?) {
        self.twitchID = twitchID
        self.login = login
        self.discordID = discordID
    }
}

/// Requests survive browser reloads. A host restart intentionally clears all
/// approvals. The host view never includes a device grant or session ID.
public actor WebAccessRequests {
    public typealias Validate = @Sendable (Account, Account?) async throws -> Void
    public struct Device: Sendable {
        let code: String
        let lifetime: TimeInterval
        let poll: @Sendable (@escaping Validate) async throws -> Account

        public init(code: String, lifetime: TimeInterval,
                    poll: @escaping @Sendable (@escaping Validate) async throws -> Account) {
            self.code = code
            self.lifetime = lifetime
            self.poll = poll
        }
    }

    enum Status: String, Encodable {
        case ready, pending, approved, starting, waiting, saving, connected, declined, cancelled, expired, failed
        var open: Bool {
            switch self {
            case .pending, .approved, .starting, .waiting, .saving: true
            default: false
            }
        }
    }

    struct View: Encodable, Sendable {
        let id: String
        let identity: SetupIdentity
        var expiresAt: Date
        var status: Status
        var userCode: String?
    }

    private struct Entry {
        let session: String
        var view: View
        var task: Task<Void, Never>?
    }

    private var invitations: [String: Date] = [:]
    private var requests: [String: Entry] = [:]
    private let start: @Sendable () async throws -> Device
    private let attach: @Sendable (Account, String?) async throws -> Void
    private let available: @Sendable (String) async -> Bool
    private let now: @Sendable () -> Date

    public init(now: @escaping @Sendable () -> Date = { Date() },
                available: @escaping @Sendable (String) async -> Bool,
                start: @escaping @Sendable () async throws -> Device,
                attach: @escaping @Sendable (Account, String?) async throws -> Void) {
        self.now = now
        self.available = available
        self.start = start
        self.attach = attach
    }

    deinit { for entry in requests.values { entry.task?.cancel() } }

    private func finish(_ id: String, _ status: Status) {
        requests[id]?.task?.cancel()
        requests[id]?.task = nil
        requests[id]?.view.userCode = nil
        requests[id]?.view.status = status
    }

    private func prune() {
        let date = now()
        invitations = invitations.filter { $0.value > date }
        for (id, item) in requests where item.view.status != .saving && item.view.expiresAt <= date {
            if item.view.status.open || item.view.status == .ready { finish(id, .expired) }
            if date.timeIntervalSince(item.view.expiresAt) > 600 { requests[id] = nil }
        }
    }

    private func invitationKey(_ token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func createInvitation() -> String? {
        prune()
        guard invitations.count < 256 else { return nil }
        let token = WebSecurity.randomToken()
        invitations[invitationKey(token)] = now().addingTimeInterval(1800)
        return token
    }

    // Page views and OAuth starts are read-only. Only the digest enters OAuth state.
    func validInvitation(_ token: String) -> String? {
        guard token.utf8.count == 64 else { return nil }
        let key = invitationKey(token)
        guard let deadline = invitations[key], deadline > now() else { return nil }
        return key
    }

    // No suspension between the single-use check and binding the verified session.
    func claimInvitation(_ key: String, session: String, identity: SetupIdentity) -> Bool {
        prune()
        guard requests.count < 256, !requests.values.contains(where: { $0.session == session }),
              invitations.removeValue(forKey: key) != nil else { return false }
        let id = UUID().uuidString
        requests[id] = Entry(session: session, view: View(id: id, identity: identity,
            expiresAt: now().addingTimeInterval(1800), status: .ready))
        return true
    }

    func queue() -> [View] {
        prune()
        return requests.values.filter { $0.view.status.open }.map {
            var summary = $0.view
            summary.userCode = nil
            return summary
        }.sorted { $0.id < $1.id }
    }

    func current(_ session: String, identity: SetupIdentity) -> View {
        prune()
        return requests.values.first { $0.session == session }?.view
            ?? View(id: "", identity: identity, expiresAt: Date(timeIntervalSince1970: 0), status: .expired)
    }

    func request(_ session: String, identity: SetupIdentity, deadline: Date = .distantFuture) async -> Bool {
        guard await available(identity.twitchID) else { return false }
        prune()
        guard let item = requests.values.first(where: { $0.session == session }),
              item.view.status == .ready, item.view.identity == identity, deadline > now(),
              !requests.values.contains(where: {
                  $0.view.identity.twitchID == identity.twitchID && $0.view.status.open
              }) else { return false }
        requests[item.view.id]?.view.expiresAt = min(deadline, now().addingTimeInterval(1800))
        requests[item.view.id]?.view.status = .pending
        return true
    }

    func consume(_ session: String, id: String) -> Bool {
        prune()
        guard requests[id]?.session == session, requests[id]?.view.status == .connected else { return false }
        requests[id] = nil
        return true
    }

    func decide(_ id: String, approve: Bool) -> Bool {
        prune()
        guard let status = requests[id]?.view.status else { return false }
        if approve {
            guard status == .pending else { return false }
            requests[id]?.view.status = .approved
        } else {
            guard status.open, status != .saving else { return false }
            finish(id, .declined)
        }
        return true
    }

    func cancel(_ session: String, id: String? = nil) -> Bool {
        guard let entry = requests.values.first(where: { $0.session == session }),
              id == nil || id == entry.view.id, entry.view.status.open, entry.view.status != .saving else { return false }
        finish(entry.view.id, .cancelled)
        return true
    }

    func activate(_ session: String, id: String) async -> Bool {
        prune()
        guard let item = requests[id], item.session == session, item.view.status == .approved else { return false }
        requests[id]?.view.status = .starting
        do {
            let device = try await start()
            prune()
            guard requests[id]?.view.status == .starting else { return false }
            requests[id]?.view.expiresAt = min(item.view.expiresAt, now().addingTimeInterval(device.lifetime))
            requests[id]?.view.status = .waiting
            requests[id]?.view.userCode = device.code
            requests[id]?.task = Task { [weak self, attach] in
                do {
                    let account = try await device.poll { [weak self] issued, existing in
                        guard let self else { throw CancellationError() }
                        try await self.reserve(id, issued: issued, existing: existing)
                    }
                    guard await self?.canAttach(id, account: account) == true else { throw CancellationError() }
                    try await attach(account, item.view.identity.discordID)
                    await self?.complete(id, success: true)
                } catch {
                    await self?.complete(id, success: false)
                }
            }
            return true
        } catch {
            if requests[id]?.view.status == .starting { finish(id, .failed) }
            return false
        }
    }

    // The final check runs before TwitchAuthService writes any credentials.
    private func reserve(_ id: String, issued: Account, existing: Account?) async throws {
        guard existing == nil, !issued.isOperator, issued.ownerDiscordId == nil,
              requests[id]?.view.identity.twitchID == issued.id, await available(issued.id) else {
            throw CancellationError()
        }
        prune()
        guard requests[id]?.view.status == .waiting else { throw CancellationError() }
        requests[id]?.view.userCode = nil
        requests[id]?.view.status = .saving
    }

    private func canAttach(_ id: String, account: Account) -> Bool {
        requests[id]?.view.status == .saving && requests[id]?.view.identity.twitchID == account.id
            && !account.isOperator && account.ownerDiscordId == nil
    }

    private func complete(_ id: String, success: Bool) {
        prune()
        if requests[id]?.view.status.open == true { finish(id, success ? .connected : .failed) }
    }
}

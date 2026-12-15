import Foundation

/// Protocol for persisting Twitch account tokens (v1.1).
/// Decouples the mining engine core from specific storage implementations (Keychain vs SQLite).
public protocol TokenStore: Sendable {
    /// Persist or update an account. Implementation MUST perform an upsert based on Twitch User ID.
    func save(account: Account) async throws
    
    /// Merge freshly issued credentials with local identity inside one store operation.
    /// A reconnect must never create a missing account.
    func persistSignIn(_ login: Account, requiringExisting: Bool) async throws -> Account

    /// Retrieve all accounts managed by this store.
    func loadAllAccounts() async throws -> [Account]
    
    /// Retrieve a specific account by its stable Twitch User ID.
    func loadAccount(twitchUserId: String) async throws -> Account?
    
    /// Apply a field-level change to the latest stored row without suspending between read
    /// and write. A missing account stays deleted. A newer sign-in wins over a late refresh.
    func updateExistingAccount(twitchUserId: String, change: AccountUpdate) async throws -> Account?

    /// Update an account's local display nickname without changing token material.
    func updateNickname(twitchUserId: String, nickname: String?) async throws

    /// Update whether an account is designated as operator (limit one operator app-wide).
    func updateOperatorStatus(twitchUserId: String, isOperator: Bool) async throws
    
    /// Remove an account and its tokens from the store.
    func deleteAccount(twitchUserId: String) async throws
}

extension Account {
    /// Twitch owns the login fields. Host selection, nickname and Discord ownership
    /// belong to the latest local record, including fields deliberately cleared.
    func preservingIdentity(of existing: Account?, requiringExisting: Bool) throws -> Account {
        guard let existing else {
            if requiringExisting { throw TwitchMinerError.sessionNotStarted }
            return self
        }
        return Account(
            id: id, username: username, nickname: existing.nickname,
            ownerDiscordId: existing.ownerDiscordId, accessToken: accessToken,
            refreshToken: refreshToken, tokenExpiry: tokenExpiry, scopes: scopes,
            isOperator: existing.isOperator,
            authenticationContext: authenticationContext ?? existing.authenticationContext
        )
    }
}

public enum AccountUpdate: Sendable {
    case credentials(
        replacing: String?, accessToken: String, refreshToken: String?, expiry: Date,
        scopes: [String]?, context: TwitchAuthenticationContext?
    )
    case browserRenewal(accessToken: String, previous: TwitchAuthenticationContext.Browser,
                        renewed: TwitchAuthenticationContext.Browser)
    case discordOwner(String?)

    public func applying(to account: Account) -> Account {
        switch self {
        case let .credentials(previous, access, refresh, expiry, scopes, context):
            guard previous == nil || previous == account.accessToken else { return account }
            return Account(
                id: account.id, username: account.username, nickname: account.nickname,
                ownerDiscordId: account.ownerDiscordId, accessToken: access,
                refreshToken: refresh ?? account.refreshToken, tokenExpiry: expiry,
                scopes: scopes ?? account.scopes, isOperator: account.isOperator,
                authenticationContext: account.authenticationContext ?? context
            )
        case let .browserRenewal(accessToken, previous, renewed):
            guard account.isOperator, account.accessToken == accessToken,
                  account.authenticationContext == .browser(previous) else { return account }
            return Account(
                id: account.id, username: account.username, nickname: account.nickname,
                ownerDiscordId: account.ownerDiscordId, accessToken: account.accessToken,
                refreshToken: account.refreshToken, tokenExpiry: account.tokenExpiry,
                scopes: account.scopes, isOperator: true, authenticationContext: .browser(renewed)
            )
        case .discordOwner(let owner):
            return Account(
                id: account.id, username: account.username, nickname: account.nickname,
                ownerDiscordId: owner, accessToken: account.accessToken,
                refreshToken: account.refreshToken, tokenExpiry: account.tokenExpiry,
                scopes: account.scopes, isOperator: account.isOperator,
                authenticationContext: account.authenticationContext
            )
        }
    }
}

public extension TokenStore {
    func updateTokenMaterial(twitchUserId: String, accessToken: String, refreshToken: String?, expiry: Date) async throws {
        _ = try await updateExistingAccount(twitchUserId: twitchUserId, change: .credentials(
            replacing: nil, accessToken: accessToken, refreshToken: refreshToken, expiry: expiry,
            scopes: nil, context: nil
        ))
    }
}

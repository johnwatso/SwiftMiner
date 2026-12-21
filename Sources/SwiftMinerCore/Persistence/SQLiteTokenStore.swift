import Foundation
import SQLite3

/// Legacy database-backed TokenStore. Production accounts use KeychainAccountStore.
/// This implementation stores plaintext credentials and must not be used for new installs.
public final class SQLiteTokenStore: TokenStore, Sendable {
    public let manager: SQLiteManager
    private let dateFormatter: DateFormatter

    public init(manager: SQLiteManager) {
        self.manager = manager
        self.dateFormatter = DateFormatter()
        self.dateFormatter.locale = Locale(identifier: "en_US_POSIX")
        self.dateFormatter.calendar = Calendar(identifier: .gregorian)
        self.dateFormatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        self.dateFormatter.timeZone = TimeZone(secondsFromGMT: 0)
    }

    public func save(account: Account) async throws {
        try await manager.transaction { db in
            try self.write(account, to: db)
            // Existing users may have an old orphaned owner. Assignment must check
            // the FK, but saving unrelated fields must not revalidate a stale link.
            guard let owner = account.ownerDiscordId else { return }
            let sql = "UPDATE twitch_accounts SET owner_discord_id = ?1 WHERE twitch_id = ?2 AND owner_discord_id IS NOT ?1;"
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK,
                  sqlite3_bind_text(stmt, 1, owner, -1, SQLITE_TRANSIENT) == SQLITE_OK,
                  sqlite3_bind_text(stmt, 2, account.id, -1, SQLITE_TRANSIENT) == SQLITE_OK,
                  sqlite3_step(stmt) == SQLITE_DONE else { throw self.dbError(db) }
        }
    }

    public func persistSignIn(_ login: Account, requiringExisting: Bool) async throws -> Account {
        try await manager.transaction { db in
            let existing = try self.readAccount(login.id, from: db)
            let account = try login.preservingIdentity(of: existing, requiringExisting: requiringExisting)
            try self.write(account, to: db)
            return account
        }
    }

    private func write(_ account: Account, to db: OpaquePointer) throws {
        let authenticationContextJSON = try Self.encodeAuthenticationContext(account.authenticationContext)
        let sql = """
        INSERT INTO twitch_accounts (twitch_id, username, nickname, access_token, refresh_token, token_expiry, scopes, owner_discord_id, link_state, auth_context_json, is_operator)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(twitch_id) DO UPDATE SET
            username=excluded.username,
            nickname=excluded.nickname,
            access_token=excluded.access_token,
            refresh_token=excluded.refresh_token,
            token_expiry=excluded.token_expiry,
            scopes=excluded.scopes,
            auth_context_json=excluded.auth_context_json,
            link_state=CASE
                WHEN excluded.owner_discord_id IS NOT NULL THEN 'linked'
                ELSE link_state
            END;
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw self.dbError(db)
        }
        defer { sqlite3_finalize(statement) }

        sqlite3_bind_text(statement, 1, account.id, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(statement, 2, account.username, -1, SQLITE_TRANSIENT)
        Self.bindOptionalText(statement, 3, account.nickname)
        sqlite3_bind_text(statement, 4, account.accessToken, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(statement, 5, account.refreshToken, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(statement, 6, self.dateFormatter.string(from: account.tokenExpiry), -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(statement, 7, account.scopes.joined(separator: ","), -1, SQLITE_TRANSIENT)
        if let ownerDiscordId = account.ownerDiscordId {
            sqlite3_bind_text(statement, 8, ownerDiscordId, -1, SQLITE_TRANSIENT)
            sqlite3_bind_text(statement, 9, "linked", -1, SQLITE_TRANSIENT)
        } else {
            sqlite3_bind_null(statement, 8)
            sqlite3_bind_text(statement, 9, "unowned", -1, SQLITE_TRANSIENT)
        }
        Self.bindOptionalRawText(statement, 10, authenticationContextJSON)
        sqlite3_bind_int(statement, 11, account.isOperator ? 1 : 0)

        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw self.dbError(db)
        }
    }

    public func loadAllAccounts() async throws -> [Account] {
        return try await manager.query { db in
            let sql = "SELECT twitch_id, username, nickname, access_token, refresh_token, token_expiry, scopes, owner_discord_id, is_operator, auth_context_json FROM twitch_accounts;"
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
                throw self.dbError(db)
            }
            defer { sqlite3_finalize(statement) }

            var results: [Account] = []
            var step = sqlite3_step(statement)
            while step == SQLITE_ROW {
                results.append(try self.parseAccount(statement))
                step = sqlite3_step(statement)
            }
            guard step == SQLITE_DONE else { throw self.dbError(db) }
            return results
        }
    }

    public func loadAccount(twitchUserId: String) async throws -> Account? {
        try await manager.query { db in try self.readAccount(twitchUserId, from: db) }
    }

    private func readAccount(_ id: String, from db: OpaquePointer) throws -> Account? {
        let sql = """
        SELECT twitch_id, username, nickname, access_token, refresh_token, token_expiry,
               scopes, owner_discord_id, is_operator, auth_context_json
        FROM twitch_accounts WHERE twitch_id = ?;
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw dbError(db)
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, id, -1, SQLITE_TRANSIENT)
        switch sqlite3_step(statement) {
        case SQLITE_ROW: return try parseAccount(statement)
        case SQLITE_DONE: return nil
        default: throw dbError(db)
        }
    }

    public func updateExistingAccount(twitchUserId: String, change: AccountUpdate) async throws -> Account? {
        try await manager.transaction { db in
            guard let existing = try self.readAccount(twitchUserId, from: db) else { return nil }
            let updated = change.applying(to: existing)
            guard updated != existing else { return existing }
            let sql: String
            switch change {
            case .credentials, .browserRenewal:
                sql = """
                UPDATE twitch_accounts SET access_token = ?2, refresh_token = ?3,
                    token_expiry = ?4, scopes = ?5, auth_context_json = ?6 WHERE twitch_id = ?1;
                """
            case .discordOwner:
                sql = "UPDATE twitch_accounts SET owner_discord_id = ?2, link_state = ?3 WHERE twitch_id = ?1;"
            }
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw self.dbError(db) }
            defer { sqlite3_finalize(statement) }
            sqlite3_bind_text(statement, 1, twitchUserId, -1, SQLITE_TRANSIENT)
            switch change {
            case .credentials, .browserRenewal:
                sqlite3_bind_text(statement, 2, updated.accessToken, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(statement, 3, updated.refreshToken, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(statement, 4, self.dateFormatter.string(from: updated.tokenExpiry), -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(statement, 5, updated.scopes.joined(separator: ","), -1, SQLITE_TRANSIENT)
                Self.bindOptionalRawText(statement, 6, try Self.encodeAuthenticationContext(updated.authenticationContext))
            case .discordOwner(let owner):
                Self.bindOptionalRawText(statement, 2, owner)
                sqlite3_bind_text(statement, 3, owner == nil ? "unowned" : "linked", -1, SQLITE_TRANSIENT)
            }
            guard sqlite3_step(statement) == SQLITE_DONE else { throw self.dbError(db) }
            return updated
        }
    }

    public func updateNickname(twitchUserId: String, nickname: String?) async throws {
        try await manager.execute { db in
            let sql = "UPDATE twitch_accounts SET nickname = ? WHERE twitch_id = ?;"
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
                throw self.dbError(db)
            }
            defer { sqlite3_finalize(statement) }

            Self.bindOptionalText(statement, 1, Account.normalizedNickname(nickname))
            sqlite3_bind_text(statement, 2, twitchUserId, -1, SQLITE_TRANSIENT)

            guard sqlite3_step(statement) == SQLITE_DONE else {
                throw self.dbError(db)
            }
        }
    }

    public func updateOperatorStatus(twitchUserId: String, isOperator: Bool) async throws {
        try await manager.transaction { db in
            guard try self.readAccount(twitchUserId, from: db) != nil else { return }
            let sql = isOperator
                ? "UPDATE twitch_accounts SET is_operator = (twitch_id = ?1) WHERE is_operator = 1 OR twitch_id = ?1;"
                : "UPDATE twitch_accounts SET is_operator = 0 WHERE twitch_id = ?1;"
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw self.dbError(db) }
            defer { sqlite3_finalize(statement) }
            sqlite3_bind_text(statement, 1, twitchUserId, -1, SQLITE_TRANSIENT)
            guard sqlite3_step(statement) == SQLITE_DONE else { throw self.dbError(db) }
        }
    }

    public func deleteAccount(twitchUserId: String) async throws {
        try await manager.execute { db in
            let sql = "DELETE FROM twitch_accounts WHERE twitch_id = ?;"
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
                throw self.dbError(db)
            }
            defer { sqlite3_finalize(statement) }

            sqlite3_bind_text(statement, 1, twitchUserId, -1, SQLITE_TRANSIENT)

            guard sqlite3_step(statement) == SQLITE_DONE else {
                throw self.dbError(db)
            }
        }
    }

    private func parseAccount(_ statement: OpaquePointer) throws -> Account {
        let id = try SQLiteColumn.text(statement, 0)
        let username = try SQLiteColumn.text(statement, 1)
        let nickname = try SQLiteColumn.optionalText(statement, 2)
        let accessToken = try SQLiteColumn.text(statement, 3)
        let refreshToken = try SQLiteColumn.optionalText(statement, 4)
        let expiryStr = try SQLiteColumn.text(statement, 5)
        let scopesStr = try SQLiteColumn.optionalText(statement, 6) ?? ""
        let ownerDiscordId = try SQLiteColumn.optionalText(statement, 7)
        let isOperator = sqlite3_column_int(statement, 8) != 0
        let authenticationContext: TwitchAuthenticationContext?
        if let rawContext = try SQLiteColumn.optionalText(statement, 9) {
            authenticationContext = try Self.decodeAuthenticationContext(rawContext)
        } else {
            authenticationContext = nil
        }
        
        let expiry = dateFormatter.date(from: expiryStr) ?? Date()
        let scopes = Self.parseScopes(scopesStr)

        return Account(
            id: id,
            username: username,
            nickname: nickname,
            ownerDiscordId: ownerDiscordId,
            accessToken: accessToken,
            refreshToken: refreshToken ?? "",
            tokenExpiry: expiry,
            scopes: scopes,
            isOperator: isOperator,
            authenticationContext: authenticationContext
        )
    }

    private static func parseScopes(_ value: String) -> [String] {
        value
            .components(separatedBy: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private func dbError(_ db: OpaquePointer?) -> Error {
        let message = sqlite3_errmsg(db).map { String(cString: $0) } ?? "Unknown SQLite error"
        return NSError(domain: "SQLiteTokenStore", code: 3, userInfo: [NSLocalizedDescriptionKey: message])
    }

    private static func bindOptionalText(_ statement: OpaquePointer?, _ index: Int32, _ value: String?) {
        if let value = Account.normalizedNickname(value) {
            sqlite3_bind_text(statement, index, value, -1, SQLITE_TRANSIENT)
        } else {
            sqlite3_bind_null(statement, index)
        }
    }

    private static func bindOptionalRawText(_ statement: OpaquePointer?, _ index: Int32, _ value: String?) {
        if let value {
            sqlite3_bind_text(statement, index, value, -1, SQLITE_TRANSIENT)
        } else {
            sqlite3_bind_null(statement, index)
        }
    }

    private static func encodeAuthenticationContext(
        _ context: TwitchAuthenticationContext?
    ) throws -> String? {
        guard let context else { return nil }
        return String(decoding: try JSONEncoder().encode(context), as: UTF8.self)
    }

    private static func decodeAuthenticationContext(_ value: String) throws -> TwitchAuthenticationContext {
        do {
            return try JSONDecoder().decode(TwitchAuthenticationContext.self, from: Data(value.utf8))
        } catch {
            // Never include the stored JSON in this error: browser contexts contain an integrity
            // token and SDK cookie. A non-NULL malformed value must fail closed rather than being
            // mistaken for a legacy account and silently changing its client fingerprint.
            throw NSError(
                domain: "SQLiteTokenStore",
                code: 4,
                userInfo: [NSLocalizedDescriptionKey: "The stored Twitch authentication context is invalid."]
            )
        }
    }
}

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

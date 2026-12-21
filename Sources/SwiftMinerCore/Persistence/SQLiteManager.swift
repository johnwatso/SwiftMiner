import Foundation
import SQLite3

/// SQLite permits NULL in a TEXT PRIMARY KEY. A malformed identity must not
/// become an empty string or be silently truncated at an embedded NUL byte.
public enum SQLiteColumn {
    public static func text(_ statement: OpaquePointer?, _ column: Int32) throws -> String {
        guard let bytes = sqlite3_column_text(statement, column),
              let value = String(bytes: UnsafeBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(statement, column))),
                                 encoding: .utf8),
              !value.utf8.contains(0) else {
            Logger.storage.error("Missing or invalid SQLite text at column \(column)")
            throw CocoaError(.fileReadCorruptFile)
        }
        return value
    }

    public static func optionalText(_ statement: OpaquePointer?, _ column: Int32) throws -> String? {
        guard sqlite3_column_type(statement, column) != SQLITE_NULL else { return nil }
        return try text(statement, column)
    }
}

/// Serializes access to the app's local service database.
public actor SQLiteManager {
    // Keep the raw handle actor-owned and close it even on implicit teardown.
    private final class Connection {
        var handle: OpaquePointer?
        deinit { sqlite3_close_v2(handle) }
    }
    private var connection: Connection?
    private var db: OpaquePointer? { connection?.handle }
    private let dbPath: URL

    public init(databaseURL: URL) {
        self.dbPath = databaseURL
    }

    public func open() throws {
        guard connection == nil else { return }
        let dirURL = dbPath.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dirURL.path)
        let opened = Connection()
        guard sqlite3_open(dbPath.path, &opened.handle) == SQLITE_OK, let handle = opened.handle else {
            let error = sqlite3_errmsg(opened.handle).map { String(cString: $0) } ?? "Unknown SQLite error"
            throw NSError(domain: "SQLiteManager", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to open DB: \(error)"])
        }
        connection = opened
        do {
            try restrictDatabaseFilePermissions()
            // Enable enforcement before the migration transaction. SQLite checks
            // new references and does not discard old orphaned records or grant
            // access by registering missing identities on upgrade.
            guard sqlite3_busy_timeout(handle, 5_000) == SQLITE_OK else { throw SQLiteWebError.stepFailed }
            try execute("PRAGMA foreign_keys = ON;")
            guard try schemaContains("SELECT 1 FROM pragma_foreign_keys WHERE foreign_keys = 1;") else {
                throw SQLiteWebError.stepFailed
            }
            try execute("PRAGMA journal_mode = WAL;")
            try execute("BEGIN IMMEDIATE;")
            try createSchema()
            try applyMigrations()
            try restrictDatabaseFilePermissions()
            try execute("COMMIT;")
        } catch {
            try? execute("ROLLBACK;")
            close()
            throw error
        }
    }

    private func restrictDatabaseFilePermissions() throws {
        for suffix in ["", "-wal", "-shm"] {
            let path = dbPath.path + suffix
            if FileManager.default.fileExists(atPath: path) {
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
            }
        }
    }

    public func close() {
        connection = nil
    }

    private func createSchema() throws {
        let schema = """
        -- 1. miner_users
        CREATE TABLE IF NOT EXISTS miner_users (
            discord_id TEXT PRIMARY KEY,
            status TEXT NOT NULL CHECK(status IN ('registered', 'active', 'suspended')),
            has_received_welcome_message INTEGER NOT NULL DEFAULT 0,
            has_completed_initial_dm_flow INTEGER NOT NULL DEFAULT 0,
            created_at DATETIME DEFAULT CURRENT_TIMESTAMP
        );
        CREATE INDEX IF NOT EXISTS idx_miner_users_status ON miner_users(status);

        -- 2. twitch_accounts
        CREATE TABLE IF NOT EXISTS twitch_accounts (
            twitch_id TEXT PRIMARY KEY,
            owner_discord_id TEXT,
            username TEXT NOT NULL,
            nickname TEXT,
            access_token TEXT NOT NULL,
            refresh_token TEXT,
            token_expiry DATETIME NOT NULL,
            scopes TEXT,
            auth_context_json TEXT,
            link_state TEXT NOT NULL CHECK(link_state IN ('linked', 'expired', 'unowned')),
            FOREIGN KEY(owner_discord_id) REFERENCES miner_users(discord_id) ON DELETE SET NULL
        );

        -- 3. user_game_preferences
        CREATE TABLE IF NOT EXISTS user_game_preferences (
            discord_id TEXT,
            game_id TEXT,
            state TEXT NOT NULL CHECK(state IN ('preferred', 'excluded', 'neutral')),
            PRIMARY KEY(discord_id, game_id),
            FOREIGN KEY(discord_id) REFERENCES miner_users(discord_id) ON DELETE CASCADE
        );

        -- 4. Historical claims survive disconnect and can predate identity sync.
        CREATE TABLE IF NOT EXISTS reward_ledger (
            twitch_id TEXT,
            benefit_id TEXT PRIMARY KEY,
            reward_name TEXT,
            claimed_at DATETIME DEFAULT CURRENT_TIMESTAMP
        );

        -- 5. oauth_link_sessions
        CREATE TABLE IF NOT EXISTS oauth_link_sessions (
            id TEXT PRIMARY KEY,
            discord_id TEXT NOT NULL,
            state_nonce TEXT NOT NULL,
            expires_at DATETIME NOT NULL,
            FOREIGN KEY(discord_id) REFERENCES miner_users(discord_id) ON DELETE CASCADE
        );

        -- 6. event_outbox
        CREATE TABLE IF NOT EXISTS event_outbox (
            id TEXT PRIMARY KEY,
            event_type TEXT NOT NULL,
            payload TEXT NOT NULL,
            idempotency_key TEXT,
            status TEXT NOT NULL, -- 'pending', 'delivering', 'sent', 'failed_retryable', 'failed_terminal'
            retry_count INTEGER DEFAULT 0,
            last_attempt DATETIME,
            created_at DATETIME DEFAULT CURRENT_TIMESTAMP
        );
        CREATE INDEX IF NOT EXISTS idx_outbox_status_created ON event_outbox(status, created_at);
        CREATE INDEX IF NOT EXISTS idx_outbox_event_type ON event_outbox(event_type);
        CREATE INDEX IF NOT EXISTS idx_outbox_retry ON event_outbox(retry_count);
        CREATE INDEX IF NOT EXISTS idx_twitch_accounts_owner ON twitch_accounts(owner_discord_id);

        -- 7. user_issues
        CREATE TABLE IF NOT EXISTS user_issues (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            discord_id TEXT NOT NULL,
            twitch_id TEXT NOT NULL,
            issue_type TEXT NOT NULL,
            message TEXT,
            created_at DATETIME DEFAULT CURRENT_TIMESTAMP,
            FOREIGN KEY(discord_id) REFERENCES miner_users(discord_id) ON DELETE CASCADE
        );

        -- 8. opportunity_blocked_events
        CREATE TABLE IF NOT EXISTS opportunity_blocked_events (
            dedupe_key TEXT PRIMARY KEY, -- (user, campaign, window, reason)
            discord_id TEXT NOT NULL,
            last_notified DATETIME DEFAULT CURRENT_TIMESTAMP,
            FOREIGN KEY(discord_id) REFERENCES miner_users(discord_id) ON DELETE CASCADE
        );

        -- 9. progress_event_state
        CREATE TABLE IF NOT EXISTS progress_event_state (
            campaign_id TEXT,
            twitch_id TEXT,
            last_milestone INTEGER, -- 25, 50, 75, 100
            PRIMARY KEY(campaign_id, twitch_id)
        );

        -- 10. admin_audit_log
        CREATE TABLE IF NOT EXISTS admin_audit_log (
            id TEXT PRIMARY KEY,
            action_type TEXT NOT NULL DEFAULT 'account_assigned',
            operator_id TEXT NOT NULL,
            twitch_id TEXT,
            from_discord_id TEXT,
            to_discord_id TEXT,
            metadata_json TEXT,
            created_at DATETIME DEFAULT CURRENT_TIMESTAMP
        );

        -- 12. dm_log
        CREATE TABLE IF NOT EXISTS dm_log (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            discord_id TEXT NOT NULL,
            message_type TEXT NOT NULL,
            sent_at REAL NOT NULL,
            payload_json TEXT,
            debug INTEGER NOT NULL DEFAULT 0
        );
        CREATE INDEX IF NOT EXISTS idx_dm_log_discord_recent ON dm_log(discord_id, sent_at DESC);

        -- 13. activity_log_entries
        CREATE TABLE IF NOT EXISTS activity_log_entries (
            id TEXT PRIMARY KEY,
            timestamp REAL NOT NULL,
            message TEXT NOT NULL,
            level TEXT NOT NULL CHECK(level IN ('info', 'warning', 'error')),
            miner_id TEXT,
            raw_message TEXT,
            category TEXT,
            created_at DATETIME DEFAULT CURRENT_TIMESTAMP
        );
        CREATE INDEX IF NOT EXISTS idx_activity_log_timestamp ON activity_log_entries(timestamp DESC);
        CREATE INDEX IF NOT EXISTS idx_activity_log_raw_message ON activity_log_entries(raw_message);

        -- 11. user_campaign_decisions
        CREATE TABLE IF NOT EXISTS user_campaign_decisions (
            discord_id TEXT,
            campaign_id TEXT,
            decision TEXT NOT NULL CHECK(decision IN ('ignored', 'prioritised')),
            scope TEXT NOT NULL CHECK(scope IN ('temporary', 'permanent')),
            created_at DATETIME DEFAULT CURRENT_TIMESTAMP,
            PRIMARY KEY(discord_id, campaign_id),
            FOREIGN KEY(discord_id) REFERENCES miner_users(discord_id) ON DELETE CASCADE
        );
        """
        try execute(schema)
    }

    public func execute(_ sql: String) throws {
        guard let db else { throw SQLiteWebError.notOpen }
        var error: UnsafeMutablePointer<Int8>?
        if sqlite3_exec(db, sql, nil, nil, &error) != SQLITE_OK {
            let message = error.map { String(cString: $0) } ?? "Unknown error"
            sqlite3_free(error)
            throw NSError(domain: "SQLiteManager", code: 2, userInfo: [NSLocalizedDescriptionKey: "SQL error: \(message)"])
        }
    }

    /// Perform a transaction on the DB.
    public func transaction<T: Sendable>(_ block: @Sendable (OpaquePointer) throws -> T) async throws -> T {
        guard let db else { throw NSError(domain: "SQLiteManager", code: 3, userInfo: [NSLocalizedDescriptionKey: "DB not open"]) }
        
        try execute("BEGIN IMMEDIATE;")
        do {
            let result = try block(db)
            try execute("COMMIT;")
            return result
        } catch {
            try? execute("ROLLBACK;")
            throw error
        }
    }

    /// Perform a write operation on the raw DB pointer.
    public func execute<T: Sendable>(_ block: @Sendable (OpaquePointer) throws -> T) async throws -> T {
        guard let db else { throw NSError(domain: "SQLiteManager", code: 3, userInfo: [NSLocalizedDescriptionKey: "DB not open"]) }
        return try block(db)
    }

    /// Perform a read operation on the raw DB pointer.
    public func query<T: Sendable>(_ block: @Sendable (OpaquePointer) throws -> T) async throws -> T {
        guard let db else { throw NSError(domain: "SQLiteManager", code: 4, userInfo: [NSLocalizedDescriptionKey: "DB not open"]) }
        return try block(db)
    }
    
    // MARK: - Migrations

    private func applyMigrations() throws {
        try execute("""
        CREATE TABLE IF NOT EXISTS _schema_migrations (
            version INTEGER PRIMARY KEY,
            applied_at DATETIME DEFAULT CURRENT_TIMESTAMP
        );
        """)

        if try !columnExists("action_type", in: "admin_audit_log") {
            try migration1_recreateAdminAuditLog()
        }
        try createAdminAuditIndexes()

        if try !isMigrationApplied(1) {
            try execute("INSERT OR IGNORE INTO _schema_migrations (version) VALUES (1);")
        }

        if try !isMigrationApplied(2) {
            if try !columnExists("idempotency_key", in: "event_outbox") {
                try execute("ALTER TABLE event_outbox ADD COLUMN idempotency_key TEXT;")
            }
            try execute("""
            CREATE INDEX IF NOT EXISTS idx_outbox_status_created ON event_outbox(status, created_at);
            CREATE INDEX IF NOT EXISTS idx_outbox_event_type ON event_outbox(event_type);
            CREATE INDEX IF NOT EXISTS idx_outbox_retry ON event_outbox(retry_count);
            CREATE INDEX IF NOT EXISTS idx_twitch_accounts_owner ON twitch_accounts(owner_discord_id);
            """)
            try execute("INSERT OR IGNORE INTO _schema_migrations (version) VALUES (2);")
        }

        if try !isMigrationApplied(3) {
            try execute("""
            CREATE TABLE IF NOT EXISTS user_campaign_decisions (
                discord_id TEXT,
                campaign_id TEXT,
                decision TEXT NOT NULL CHECK(decision IN ('ignored', 'prioritised')),
                scope TEXT NOT NULL CHECK(scope IN ('temporary', 'permanent')),
                created_at DATETIME DEFAULT CURRENT_TIMESTAMP,
                PRIMARY KEY(discord_id, campaign_id),
                FOREIGN KEY(discord_id) REFERENCES miner_users(discord_id) ON DELETE CASCADE
            );
            """)
            try execute("INSERT OR IGNORE INTO _schema_migrations (version) VALUES (3);")
        }

        if try !isMigrationApplied(4) {
            try execute("""
            DELETE FROM event_outbox
            WHERE idempotency_key IS NOT NULL
              AND rowid NOT IN (
                SELECT MIN(rowid)
                FROM event_outbox
                WHERE idempotency_key IS NOT NULL
                GROUP BY idempotency_key
              );
            CREATE UNIQUE INDEX IF NOT EXISTS idx_outbox_idempotency_key_unique
                ON event_outbox(idempotency_key)
                WHERE idempotency_key IS NOT NULL;
            """)
            try execute("INSERT OR IGNORE INTO _schema_migrations (version) VALUES (4);")
        }

        if try !isMigrationApplied(5) {
            if try !columnExists("nickname", in: "twitch_accounts") {
                try execute("ALTER TABLE twitch_accounts ADD COLUMN nickname TEXT;")
            }
            try execute("INSERT OR IGNORE INTO _schema_migrations (version) VALUES (5);")
        }

        if try !isMigrationApplied(6) {
            if try !columnExists("has_received_welcome_message", in: "miner_users") {
                try execute("ALTER TABLE miner_users ADD COLUMN has_received_welcome_message INTEGER NOT NULL DEFAULT 0;")
            }
            if try !columnExists("has_completed_initial_dm_flow", in: "miner_users") {
                try execute("ALTER TABLE miner_users ADD COLUMN has_completed_initial_dm_flow INTEGER NOT NULL DEFAULT 0;")
            }
            try execute("INSERT OR IGNORE INTO _schema_migrations (version) VALUES (6);")
        }

        if try !isMigrationApplied(7) {
            try execute("""
            CREATE TABLE IF NOT EXISTS dm_log (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                discord_id TEXT NOT NULL,
                message_type TEXT NOT NULL,
                sent_at REAL NOT NULL
            );
            CREATE INDEX IF NOT EXISTS idx_dm_log_discord_recent ON dm_log(discord_id, sent_at DESC);
            """)
            try execute("INSERT OR IGNORE INTO _schema_migrations (version) VALUES (7);")
        }

        if try !isMigrationApplied(8) {
            if try !columnExists("payload_json", in: "dm_log") {
                try execute("ALTER TABLE dm_log ADD COLUMN payload_json TEXT;")
            }
            if try !columnExists("debug", in: "dm_log") {
                try execute("ALTER TABLE dm_log ADD COLUMN debug INTEGER NOT NULL DEFAULT 0;")
            }
            try execute("INSERT OR IGNORE INTO _schema_migrations (version) VALUES (8);")
        }

        // Web dashboard sessions + OAuth state. Only ever written when the
        // optional web dashboard feature is configured; inert otherwise.
        if try !isMigrationApplied(9) {
            try execute("""
            CREATE TABLE IF NOT EXISTS web_sessions (
                id TEXT PRIMARY KEY,
                discord_id TEXT NOT NULL,
                csrf_token TEXT NOT NULL,
                created_at REAL NOT NULL,
                expires_at REAL NOT NULL,
                FOREIGN KEY(discord_id) REFERENCES miner_users(discord_id) ON DELETE CASCADE
            );
            CREATE INDEX IF NOT EXISTS idx_web_sessions_expires ON web_sessions(expires_at);
            CREATE INDEX IF NOT EXISTS idx_web_sessions_discord ON web_sessions(discord_id);

            CREATE TABLE IF NOT EXISTS web_oauth_states (
                state TEXT PRIMARY KEY,
                created_at REAL NOT NULL,
                expires_at REAL NOT NULL
            );
            CREATE INDEX IF NOT EXISTS idx_web_oauth_states_expires ON web_oauth_states(expires_at);
            """)
            try execute("INSERT OR IGNORE INTO _schema_migrations (version) VALUES (9);")
        }

        // Generalise web sessions to support multiple identity providers
        // (Discord OR Twitch). The dashboard is unreleased, so any existing
        // sessions can be dropped rather than migrated. `principal_id` holds a
        // discord_id or a twitch_id depending on `principal_type` — so there is
        // no longer a foreign key to miner_users (Twitch principals have none).
        if try !isMigrationApplied(10) {
            try execute("""
            DROP TABLE IF EXISTS web_sessions;
            CREATE TABLE web_sessions (
                id TEXT PRIMARY KEY,
                principal_type TEXT NOT NULL DEFAULT 'discord',
                principal_id TEXT NOT NULL,
                csrf_token TEXT NOT NULL,
                created_at REAL NOT NULL,
                expires_at REAL NOT NULL
            );
            CREATE INDEX idx_web_sessions_expires ON web_sessions(expires_at);
            CREATE INDEX idx_web_sessions_principal ON web_sessions(principal_type, principal_id);
            """)
            // Bind each OAuth state to the provider that minted it.
            if try !columnExists("provider", in: "web_oauth_states") {
                try execute("ALTER TABLE web_oauth_states ADD COLUMN provider TEXT NOT NULL DEFAULT 'discord';")
            }
            try execute("INSERT OR IGNORE INTO _schema_migrations (version) VALUES (10);")
        }

        if try !isMigrationApplied(11) {
            try execute("""
            CREATE TABLE IF NOT EXISTS activity_log_entries (
                id TEXT PRIMARY KEY,
                timestamp REAL NOT NULL,
                message TEXT NOT NULL,
                level TEXT NOT NULL CHECK(level IN ('info', 'warning', 'error')),
                miner_id TEXT,
                raw_message TEXT,
                category TEXT,
                created_at DATETIME DEFAULT CURRENT_TIMESTAMP
            );
            CREATE INDEX IF NOT EXISTS idx_activity_log_timestamp ON activity_log_entries(timestamp DESC);
            CREATE INDEX IF NOT EXISTS idx_activity_log_raw_message ON activity_log_entries(raw_message);
            """)
            try execute("INSERT OR IGNORE INTO _schema_migrations (version) VALUES (11);")
        }

        if try !isMigrationApplied(12) {
            if try !columnExists("is_operator", in: "twitch_accounts") {
                try execute("ALTER TABLE twitch_accounts ADD COLUMN is_operator INTEGER DEFAULT 0;")
            }
            try execute("INSERT OR IGNORE INTO _schema_migrations (version) VALUES (12);")
        }

        // Records what kind of event each Activity Log row is, so retention can
        // protect the rare ones. Pruning by recency alone deleted every audit
        // entry and every warning within about an hour on a 5-miner instance,
        // because routine cycle chatter is ~99.9% of the volume. Repair the
        // schema even when this migration is already recorded: an earlier build
        // could leave the migration marker behind without adding the column.
        let needsCategoryMigration = try !isMigrationApplied(13)
        try ensureActivityLogCategorySchema(backfill: needsCategoryMigration)
        if needsCategoryMigration {
            try execute("INSERT OR IGNORE INTO _schema_migrations (version) VALUES (13);")
        }

        // Keep the complete issuing-client/browser context beside its OAuth token. This check is
        // intentionally outside the migration-marker guard so a database left half-upgraded by
        // an interrupted build repairs itself on the next launch.
        if try !columnExists("auth_context_json", in: "twitch_accounts") {
            try execute("ALTER TABLE twitch_accounts ADD COLUMN auth_context_json TEXT;")
        }
        if try !isMigrationApplied(14) {
            try execute("INSERT OR IGNORE INTO _schema_migrations (version) VALUES (14);")
        }
        if try !columnExists("local_credential_fingerprint", in: "web_sessions") {
            try execute("ALTER TABLE web_sessions ADD COLUMN local_credential_fingerprint TEXT;")
        }
        if try !isMigrationApplied(15) {
            // Sessions minted before credential binding cannot retain operator access.
            try execute("DELETE FROM web_sessions WHERE principal_type = 'local';")
            try execute("INSERT OR IGNORE INTO _schema_migrations (version) VALUES (15);")
        }
        // Account removal through the native UI or service revokes its browser
        // sessions in the same SQLite statement, including on later re-addition.
        try execute("""
        CREATE TRIGGER IF NOT EXISTS revoke_removed_account_web_sessions
        AFTER DELETE ON twitch_accounts
        BEGIN
            DELETE FROM web_sessions WHERE principal_type = 'twitch' AND principal_id = OLD.twitch_id;
        END;
        """)
        if try !isMigrationApplied(16) {
            try execute("INSERT OR IGNORE INTO _schema_migrations (version) VALUES (16);")
        }
        if try !isMigrationApplied(17) {
            // Preserve every claim, including accounts already disconnected before upgrade.
            if try schemaContains("SELECT 1 FROM pragma_foreign_key_list('reward_ledger')") {
                try execute("""
                CREATE TABLE reward_ledger_history (
                    twitch_id TEXT, benefit_id TEXT PRIMARY KEY, reward_name TEXT,
                    claimed_at DATETIME DEFAULT CURRENT_TIMESTAMP
                );
                INSERT INTO reward_ledger_history (twitch_id, benefit_id, reward_name, claimed_at)
                    SELECT twitch_id, benefit_id, reward_name, claimed_at FROM reward_ledger;
                DROP TABLE reward_ledger;
                ALTER TABLE reward_ledger_history RENAME TO reward_ledger;
                """)
            }
            try execute("""
            CREATE INDEX IF NOT EXISTS idx_reward_account_date ON reward_ledger(twitch_id, claimed_at);
            INSERT INTO _schema_migrations (version) VALUES (17);
            """)
        }
        if try !columnExists("delivery_id", in: "event_outbox") {
            try execute("ALTER TABLE event_outbox ADD COLUMN delivery_id TEXT;")
        }
        if try !isMigrationApplied(18) {
            try execute("INSERT INTO _schema_migrations (version) VALUES (18);")
        }
    }

    /// Ensures audit entries can be identified before Activity Log retention runs.
    /// This is deliberately idempotent because databases created by an interrupted
    /// upgrade may have a migration record without the matching table column.
    private func ensureActivityLogCategorySchema(backfill: Bool) throws {
        let needsRepair = try !columnExists("category", in: "activity_log_entries")
        if needsRepair {
            try execute("ALTER TABLE activity_log_entries ADD COLUMN category TEXT;")
        }
        if needsRepair || backfill {
            // Backfill the one category identifiable from the stored text alone, so
            // existing audit rows are protected from the next prune.
            try execute("""
            UPDATE activity_log_entries
            SET category = 'audit'
            WHERE category IS NULL
              AND (message LIKE '%[web-audit]%' OR raw_message LIKE '%[web-audit]%');
            """)
        }
        try execute("""
        CREATE INDEX IF NOT EXISTS idx_activity_log_category_timestamp
            ON activity_log_entries(category, timestamp DESC);
        """)
    }

    private func schemaContains(_ sql: String) throws -> Bool {
        guard let db else { throw SQLiteWebError.notOpen }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw SQLiteWebError.prepareFailed }
        defer { sqlite3_finalize(stmt) }
        switch sqlite3_step(stmt) {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw SQLiteWebError.stepFailed
        }
    }

    private func isMigrationApplied(_ version: Int) throws -> Bool {
        try schemaContains("SELECT 1 FROM _schema_migrations WHERE version = \(version);")
    }

    private func columnExists(_ column: String, in table: String) throws -> Bool {
        try schemaContains("SELECT 1 FROM pragma_table_info('\(table)') WHERE name = '\(column)';")
    }

    private func migration1_recreateAdminAuditLog() throws {
        try execute("DROP TABLE IF EXISTS admin_audit_log_new;")
        try execute("""
        CREATE TABLE admin_audit_log_new (
            id TEXT PRIMARY KEY,
            action_type TEXT NOT NULL DEFAULT 'account_assigned',
            operator_id TEXT NOT NULL,
            twitch_id TEXT,
            from_discord_id TEXT,
            to_discord_id TEXT,
            metadata_json TEXT,
            created_at DATETIME DEFAULT CURRENT_TIMESTAMP
        );
        """)
        try execute("""
        INSERT INTO admin_audit_log_new
            (id, action_type, operator_id, twitch_id, from_discord_id, to_discord_id, metadata_json, created_at)
        SELECT id, 'account_assigned', operator_id, twitch_id, from_discord_id, to_discord_id, metadata_json, created_at
        FROM admin_audit_log;
        """)
        try execute("DROP TABLE admin_audit_log;")
        try execute("ALTER TABLE admin_audit_log_new RENAME TO admin_audit_log;")
        try execute("""
        CREATE INDEX IF NOT EXISTS idx_audit_operator ON admin_audit_log(operator_id);
        CREATE INDEX IF NOT EXISTS idx_audit_twitch_id ON admin_audit_log(twitch_id);
        CREATE INDEX IF NOT EXISTS idx_audit_to_discord ON admin_audit_log(to_discord_id);
        CREATE INDEX IF NOT EXISTS idx_audit_action_type ON admin_audit_log(action_type);
        CREATE INDEX IF NOT EXISTS idx_audit_created_at ON admin_audit_log(created_at);
        """)
    }

    private func createAdminAuditIndexes() throws {
        try execute("""
        CREATE INDEX IF NOT EXISTS idx_audit_operator ON admin_audit_log(operator_id);
        CREATE INDEX IF NOT EXISTS idx_audit_twitch_id ON admin_audit_log(twitch_id);
        CREATE INDEX IF NOT EXISTS idx_audit_to_discord ON admin_audit_log(to_discord_id);
        CREATE INDEX IF NOT EXISTS idx_audit_action_type ON admin_audit_log(action_type);
        CREATE INDEX IF NOT EXISTS idx_audit_created_at ON admin_audit_log(created_at);
        """)
    }

    // MARK: - Web Dashboard Sessions

    /// Persist a new web session. Caller supplies cryptographically random `id`
    /// and `csrfToken`. `principalType` is "discord" or "twitch"; `principalId`
    /// is the corresponding id. Times are `Date.timeIntervalSince1970`.
    public func createWebSession(id: String, principalType: String, principalId: String, csrfToken: String, createdAt: Double, expiresAt: Double, localCredentialFingerprint: String? = nil) throws {
        guard let db else { throw SQLiteWebError.notOpen }
        let sql = "INSERT INTO web_sessions (id, principal_type, principal_id, csrf_token, created_at, expires_at, local_credential_fingerprint) VALUES (?, ?, ?, ?, ?, ?, ?);"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw SQLiteWebError.prepareFailed }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, id, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, principalType, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 3, principalId, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 4, csrfToken, -1, SQLITE_TRANSIENT)
        sqlite3_bind_double(stmt, 5, createdAt)
        sqlite3_bind_double(stmt, 6, expiresAt)
        if let localCredentialFingerprint {
            sqlite3_bind_text(stmt, 7, localCredentialFingerprint, -1, SQLITE_TRANSIENT)
        } else {
            sqlite3_bind_null(stmt, 7)
        }
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw SQLiteWebError.stepFailed }
    }

    /// Fetch a non-expired session by id. Returns nil if absent or expired.
    public func fetchWebSession(id: String, now: Double) -> WebSessionRecord? {
        guard let db, !id.utf8.contains(0) else { return nil }
        let sql = "SELECT principal_type, principal_id, csrf_token, expires_at, local_credential_fingerprint FROM web_sessions WHERE id = ? AND expires_at > ?;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, id, -1, SQLITE_TRANSIENT)
        sqlite3_bind_double(stmt, 2, now)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        guard let principalType = try? SQLiteColumn.text(stmt, 0),
              let principalId = try? SQLiteColumn.text(stmt, 1),
              let csrf = try? SQLiteColumn.text(stmt, 2) else { return nil }
        let expiresAt = sqlite3_column_double(stmt, 3)
        let fingerprint: String?
        do { fingerprint = try SQLiteColumn.optionalText(stmt, 4) }
        catch { return nil }
        return WebSessionRecord(id: id, principalType: principalType, principalId: principalId, csrfToken: csrf,
                                expiresAt: expiresAt, localCredentialFingerprint: fingerprint)
    }

    public func revokeWebSessions(principalType: String, principalId: String) throws {
        guard let db else { throw SQLiteWebError.notOpen }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "DELETE FROM web_sessions WHERE principal_type = ? AND principal_id = ?;", -1, &stmt, nil) == SQLITE_OK else {
            throw SQLiteWebError.prepareFailed
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, principalType, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, principalId, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw SQLiteWebError.stepFailed }
    }

    private func deleteWebRecords(_ sql: String, bind: (OpaquePointer) -> Int32) {
        guard let db else {
            Logger.storage.error("Cannot delete web records from a closed database")
            return
        }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt,
              bind(stmt) == SQLITE_OK, sqlite3_step(stmt) == SQLITE_DONE else {
            Logger.storage.error("Failed to delete web records (SQLite code \(sqlite3_errcode(db)))")
            return
        }
    }

    public func deleteWebSession(id: String) {
        deleteWebRecords("DELETE FROM web_sessions WHERE id = ?;") {
            sqlite3_bind_text($0, 1, id, -1, SQLITE_TRANSIENT)
        }
    }

    public func purgeExpiredWebSessions(now: Double) {
        deleteWebRecords("DELETE FROM web_sessions WHERE expires_at <= ?;") {
            sqlite3_bind_double($0, 1, now)
        }
    }

    /// Record a one-time OAuth `state` value (bound to the minting provider) for
    /// CSRF protection of the login flow.
    public func createOAuthState(_ state: String, provider: String, createdAt: Double, expiresAt: Double) throws {
        guard let db else { throw SQLiteWebError.notOpen }
        let sql = "INSERT INTO web_oauth_states (state, provider, created_at, expires_at) VALUES (?, ?, ?, ?);"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw SQLiteWebError.prepareFailed }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, state, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(stmt, 2, provider, -1, SQLITE_TRANSIENT)
        sqlite3_bind_double(stmt, 3, createdAt)
        sqlite3_bind_double(stmt, 4, expiresAt)
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw SQLiteWebError.stepFailed }
    }

    /// Atomically consume an OAuth `state`: deletes it and returns the provider
    /// that minted it ("discord"/"twitch") if it existed and was unexpired, or
    /// nil otherwise. Single-use by construction — a state can never be replayed,
    /// and the returned provider tells the single callback which flow to run.
    public func consumeOAuthState(_ state: String, now: Double) -> String? {
        // A caller-managed transaction could roll back an apparently successful
        // consumption. Only return a provider after the implicit commit succeeds.
        guard let db, sqlite3_get_autocommit(db) != 0, !state.utf8.contains(0) else { return nil }
        let sql = "DELETE FROM web_oauth_states WHERE state = ? RETURNING expires_at, provider;"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK,
              sqlite3_bind_text(stmt, 1, state, -1, SQLITE_TRANSIENT) == SQLITE_OK else {
            Logger.storage.error("Could not prepare OAuth state consumption")
            return nil
        }
        switch sqlite3_step(stmt) {
        case SQLITE_ROW:
            let expiresAt = sqlite3_column_double(stmt, 0)
            let provider = try? SQLiteColumn.text(stmt, 1)
            guard sqlite3_step(stmt) == SQLITE_DONE else {
                Logger.storage.error("Failed to commit OAuth state consumption")
                return nil
            }
            return expiresAt > now ? provider : nil
        case SQLITE_DONE: return nil
        default:
            Logger.storage.error("Failed to consume OAuth state")
            return nil
        }
    }

    public func purgeExpiredOAuthStates(now: Double) {
        deleteWebRecords("DELETE FROM web_oauth_states WHERE expires_at <= ?;") {
            sqlite3_bind_double($0, 1, now)
        }
    }

    /// Returns the Discord owner of a Twitch account, or nil if the account is
    /// unknown or unowned. Used to enforce per-session ownership of nested ids.
    public func ownerDiscordId(forTwitchAccount twitchId: String) -> String? {
        guard let db else { return nil }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT owner_discord_id FROM twitch_accounts WHERE twitch_id = ?;", -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, twitchId, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return try? SQLiteColumn.optionalText(stmt, 0)
    }

    /// Returns the first mined Twitch account owned by a Discord user, if any.
    /// The web dashboard uses this to scope session-owned campaign browsing.
    public func firstTwitchAccountId(ownerDiscordId discordId: String) -> String? {
        guard let db else { return nil }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT twitch_id FROM twitch_accounts WHERE owner_discord_id = ? ORDER BY username LIMIT 1;", -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, discordId, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return try? SQLiteColumn.optionalText(stmt, 0)
    }

    /// All mined Twitch account ids, for the operator (local) overview.
    public func allTwitchAccountIds() -> [String] {
        guard let db else { return [] }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT twitch_id FROM twitch_accounts ORDER BY username;", -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        var ids: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let id = try? SQLiteColumn.text(stmt, 0) { ids.append(id) }
        }
        return ids
    }

    /// Look up a mined Twitch account by id. Returns its username and current
    /// Discord owner (nil if unowned), or nil if SwiftMiner doesn't know the
    /// account at all — which is how a Twitch web login is rejected for someone
    /// whose account isn't mined here.
    public func twitchAccount(twitchId: String) -> (username: String, ownerDiscordId: String?)? {
        guard let db else { return nil }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT username, owner_discord_id FROM twitch_accounts WHERE twitch_id = ?;", -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, twitchId, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        do {
            return try (SQLiteColumn.text(stmt, 0), SQLiteColumn.optionalText(stmt, 1))
        } catch {
            return nil
        }
    }

    /// Identity of the account flagged as this host's operator.
    public struct OperatorAccount: Sendable {
        public let twitchId: String
        public let username: String
        public let ownerDiscordId: String?
    }

    /// The account flagged as this host's operator, if one is designated.
    /// At most one row carries `is_operator`, so this is the closest thing the
    /// database has to "who runs this SwiftMiner" — which is who the shared
    /// priority list belongs to.
    public func operatorAccount() async -> OperatorAccount? {
        do {
            return try await query { db in
                let sql = "SELECT twitch_id, username, owner_discord_id FROM twitch_accounts WHERE is_operator = 1 LIMIT 1;"
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
                defer { sqlite3_finalize(stmt) }
                guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
                let twitchId = try SQLiteColumn.text(stmt, 0)
                guard !twitchId.isEmpty else { return nil }
                let username = try SQLiteColumn.text(stmt, 1)
                let owner = try SQLiteColumn.optionalText(stmt, 2)
                return OperatorAccount(twitchId: twitchId, username: username, ownerDiscordId: owner)
            }
        } catch {
            return nil
        }
    }

    public func isOperatorTwitchAccount(twitchId: String) async -> Bool {
        do {
            return try await query { db in
                let sql = "SELECT 1 FROM twitch_accounts WHERE twitch_id = ? AND is_operator = 1;"
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
                defer { sqlite3_finalize(stmt) }
                sqlite3_bind_text(stmt, 1, twitchId, -1, SQLITE_TRANSIENT)
                return sqlite3_step(stmt) == SQLITE_ROW
            }
        } catch {
            return false
        }
    }

    public func isOperatorDiscordUser(discordId: String) async -> Bool {
        do {
            return try await query { db in
                let sql = "SELECT 1 FROM twitch_accounts WHERE owner_discord_id = ? AND is_operator = 1;"
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
                defer { sqlite3_finalize(stmt) }
                sqlite3_bind_text(stmt, 1, discordId, -1, SQLITE_TRANSIENT)
                return sqlite3_step(stmt) == SQLITE_ROW
            }
        } catch {
            return false
        }
    }

    /// Records a claimed reward so the Discord "drops claimed today / this week"
    /// stats have something to count. Nothing wrote this table previously, so
    /// both of those figures always reported zero.
    ///
    /// `benefit_id` is the primary key, which makes re-recording the same reward
    /// a harmless no-op — claims can be retried, and a repeat must not inflate
    /// the count.
    public func recordClaimedReward(twitchId: String, benefitId: String, rewardName: String) async {
        guard !twitchId.isEmpty, !benefitId.isEmpty else { return }
        do {
            try await execute { db in
                let sql = """
                INSERT OR IGNORE INTO reward_ledger (twitch_id, benefit_id, reward_name)
                VALUES (?, ?, ?);
                """
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw SQLiteWebError.prepareFailed }
                defer { sqlite3_finalize(stmt) }
                sqlite3_bind_text(stmt, 1, twitchId, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 2, benefitId, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 3, rewardName, -1, SQLITE_TRANSIENT)
                guard sqlite3_step(stmt) == SQLITE_DONE else { throw SQLiteWebError.stepFailed }
            }
        } catch {
            Logger.storage.error("[SQLiteManager] recordClaimedReward failed: \(error)")
        }
    }

    public func fetchClaimsCountToday() async -> Int {
        do {
            return try await query { db in
                let sql = "SELECT COUNT(*) FROM reward_ledger WHERE datetime(claimed_at) >= datetime('now', 'start of day');"
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return 0 }
                defer { sqlite3_finalize(stmt) }
                if sqlite3_step(stmt) == SQLITE_ROW {
                    return Int(sqlite3_column_int(stmt, 0))
                }
                return 0
            }
        } catch {
            return 0
        }
    }

    /// Count of drops claimed by a single Twitch account within a trailing
    /// window (rolling, relative to now). Backs the dashboard's "Drops Claimed
    /// This Week" stat. Defaults to 7 days.
    public func fetchClaimsCount(twitchId: String, withinDays days: Int = 7) async -> Int {
        do {
            return try await query { db in
                let sql = "SELECT COUNT(*) FROM reward_ledger WHERE twitch_id = ? AND datetime(claimed_at) >= datetime('now', ?);"
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return 0 }
                defer { sqlite3_finalize(stmt) }
                sqlite3_bind_text(stmt, 1, twitchId, -1, SQLITE_TRANSIENT)
                sqlite3_bind_text(stmt, 2, "-\(max(days, 0)) days", -1, SQLITE_TRANSIENT)
                if sqlite3_step(stmt) == SQLITE_ROW {
                    return Int(sqlite3_column_int(stmt, 0))
                }
                return 0
            }
        } catch {
            return 0
        }
    }

    /// When each of one account's rewards was claimed, keyed by the ledger's
    /// `benefit_id` (`<twitchId>:<benefitId>`). Rewards claimed before the
    /// ledger existed, or outside SwiftMiner, are simply absent.
    public func fetchClaimTimes(twitchId: String) async -> [String: Date] {
        do {
            return try await query { db in
                // claimed_at is SQLite's CURRENT_TIMESTAMP: UTC, "yyyy-MM-dd HH:mm:ss".
                let sql = "SELECT benefit_id, CAST(strftime('%s', claimed_at) AS INTEGER) FROM reward_ledger WHERE twitch_id = ? AND claimed_at IS NOT NULL;"
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [:] }
                defer { sqlite3_finalize(stmt) }
                sqlite3_bind_text(stmt, 1, twitchId, -1, SQLITE_TRANSIENT)
                var times: [String: Date] = [:]
                while sqlite3_step(stmt) == SQLITE_ROW {
                    guard let key = sqlite3_column_text(stmt, 0) else { continue }
                    let seconds = sqlite3_column_int64(stmt, 1)
                    guard seconds > 0 else { continue }
                    times[String(cString: key)] = Date(timeIntervalSince1970: TimeInterval(seconds))
                }
                return times
            }
        } catch {
            return [:]
        }
    }
}

/// A persisted web dashboard session, surfaced to the service layer.
/// `principalType` is "discord" or "twitch"; `principalId` is the matching id.
public struct WebSessionRecord: Sendable {
    public let id: String
    public let principalType: String
    public let principalId: String
    public let csrfToken: String
    public let expiresAt: Double
    public let localCredentialFingerprint: String?

    public init(id: String, principalType: String, principalId: String, csrfToken: String, expiresAt: Double, localCredentialFingerprint: String? = nil) {
        self.id = id
        self.principalType = principalType
        self.principalId = principalId
        self.csrfToken = csrfToken
        self.expiresAt = expiresAt
        self.localCredentialFingerprint = localCredentialFingerprint
    }
}

enum SQLiteWebError: Error {
    case notOpen
    case prepareFailed
    case stepFailed
}

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

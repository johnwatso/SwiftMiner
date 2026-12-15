import Foundation

/// One-time migration of accounts from the legacy hardware-UUID encrypted file
/// (`KeychainTokenStore` → `~/Library/Application Support/com.swiftminer/accounts.enc`)
/// into the real macOS Keychain (`KeychainAccountStore`).
///
/// Runs in Release only — DEBUG builds keep using the legacy file store directly, so there is
/// nothing to migrate. The legacy file is **never** modified or deleted here; it stays on disk
/// as a backup until the user opts to remove it (see the weekly prompt driven by
/// `legacyBackupExists`).
public enum LegacyAccountMigrator {
    /// UserDefaults key recording when the one-time check ran. In production this lives in the
    /// same suite (`.standard`) that the app's `Settings.appStorageStore` uses.
    public static let migratedAtKey = "legacyAccountsMigratedAt"

    private static let pendingIDsKey = "legacyAccountsPendingIDs"

    /// Only a verified backup may be offered for deletion on this launch. Older builds
    /// recorded a completed check even when the destination contained a partial import.
    public static func migrateIfNeeded(defaults: UserDefaults = .standard) async -> Bool {
        #if DEBUG
        return false
        #else
        if defaults.object(forKey: migratedAtKey) != nil && !legacyBackupExists { return false }
        do {
            return try await migrate(from: KeychainTokenStore(), into: TokenStoreFactory.makeDefault(), defaults: defaults)
        } catch {
            Logger.storage.error("Account migration verification failed: \(error.localizedDescription)")
            return false
        }
        #endif
    }

    /// The completion marker prevents future imports, including after an intentional
    /// removal. It is never sufficient evidence that a backup can be deleted.
    @discardableResult
    static func migrate(from source: any TokenStore, into target: any TokenStore, defaults: UserDefaults) async throws -> Bool {
        let legacy = try await source.loadAllAccounts()
        let expected = Set(legacy.map(\.id))
        var stored = Set(try await target.loadAllAccounts().map(\.id))

        if defaults.object(forKey: migratedAtKey) == nil {
            var pending = defaults.stringArray(forKey: pendingIDsKey).map(Set.init)
            if pending == nil && stored.isEmpty && !expected.isEmpty {
                // Record intent before the first write. An unrelated nonempty Keychain
                // must never be populated from an old backup.
                pending = expected
                defaults.set(expected.sorted(), forKey: pendingIDsKey)
            }
            if var remaining = pending {
                guard remaining.isSubset(of: expected) else {
                    throw MigrationError.incompleteBackup
                }
                for account in legacy where remaining.contains(account.id) {
                    if !stored.contains(account.id) {
                        try await target.save(account: account)
                        guard try await target.loadAccount(twitchUserId: account.id)?.id == account.id else {
                            throw MigrationError.incompleteImport
                        }
                    }
                    // Never restore an already imported account deleted before a retry.
                    remaining.remove(account.id)
                    defaults.set(remaining.sorted(), forKey: pendingIDsKey)
                }
                stored = Set(try await target.loadAllAccounts().map(\.id))
                guard expected.isSubset(of: stored) else { throw MigrationError.incompleteImport }
            }
            defaults.set(Date(), forKey: migratedAtKey)
            defaults.removeObject(forKey: pendingIDsKey)
        }

        return !expected.isEmpty && expected.isSubset(of: stored)
    }

    private enum MigrationError: Error {
        case incompleteBackup, incompleteImport
    }

    // MARK: - Legacy backup file

    /// Location of the legacy encrypted accounts file. Single source of truth for the path so the
    /// migrator and the app's delete prompt agree.
    public static var legacyStoreFileURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSupport
            .appendingPathComponent("com.swiftminer", isDirectory: true)
            .appendingPathComponent("accounts.enc")
    }

    /// Whether a leftover legacy backup file is still present on disk.
    public static var legacyBackupExists: Bool {
        FileManager.default.fileExists(atPath: legacyStoreFileURL.path)
    }

    /// Remove the leftover legacy backup file. No-op if it is already gone.
    public static func deleteLegacyBackup() throws {
        let url = legacyStoreFileURL
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }
}

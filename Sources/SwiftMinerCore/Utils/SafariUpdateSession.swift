import Darwin
import Foundation

/// One active, app-issued authorization. Debug and isolated tests use preferences.
/// Signed processes coordinate on a stable lock file, separate from the session
/// file because replacing the latter atomically also replaces its inode.
enum SafariUpdateSession {
    enum Storage: Sendable {
        case preferences
        case group(URL?)

        static func shared(_ identifier: String) -> Self {
            .group(FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: identifier))
        }
    }

    private static let key = "TwitchQueryHash.session.active"
    static let lock = NSRecursiveLock()

    private struct Session: Codable {
        let nonce: String
        let expires: Date
        let requested: Set<String>
        var received: Set<String> = []
    }

    /// Keep the associated observation or summary inside the same critical
    /// section. Neither a stale defaults cache nor a missing group can authorize
    /// a write. The file is authoritative even if preferences are delayed.
    private static func transaction(
        _ defaults: UserDefaults, _ storage: Storage,
        _ body: (URL?) throws -> Bool
    ) -> Bool {
        lock.withLock {
            do {
                switch storage {
                case .preferences:
                    return try body(nil)
                case .group(let directory):
                    guard let directory else { return false }
                    let path = directory.appendingPathComponent("query-session.lock")
                    let fd = open(path.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
                    guard fd >= 0 else { return false }
                    defer { close(fd) }
                    guard flock(fd, LOCK_EX) == 0 else { return false }
                    defer { flock(fd, LOCK_UN) }
                    defaults.synchronize()
                    defer { defaults.synchronize() }
                    return try body(directory.appendingPathComponent("query-session.json"))
                }
            } catch {
                return false
            }
        }
    }

    /// App-side changes to the extension's defaults share its observation lock.
    /// Callers already inside consume, begin or finish must update directly, since
    /// taking flock a second time on a newly opened descriptor would deadlock.
    @discardableResult
    static func updateDefaults(_ defaults: UserDefaults, storage: Storage, _ body: () -> Bool) -> Bool {
        transaction(defaults, storage) { _ in body() }
    }

    private static func save(_ session: Session?, to file: URL?, defaults: UserDefaults) throws {
        let data = try session.map { try JSONEncoder().encode($0) }
        if let file {
            if let data {
                try data.write(to: file, options: .atomic)
            } else if unlink(file.path) != 0 && errno != ENOENT {
                throw CocoaError(.fileWriteUnknown)
            }
        } else {
            defaults.set(data, forKey: key)
        }
    }

    private static func current(_ nonce: String, _ defaults: UserDefaults, _ now: Date, _ file: URL?) throws -> Session? {
        let data = try file.map { try Data(contentsOf: $0) } ?? defaults.data(forKey: key)
        guard let data else { return nil }
        let session = try JSONDecoder().decode(Session.self, from: data)
        guard now < session.expires else {
            try save(nil, to: file, defaults: defaults)
            return nil
        }
        return session.nonce == nonce ? session : nil
    }

    static func begin(_ operations: [String], defaults: UserDefaults, now: Date = Date(),
                      storage: Storage = .preferences, onBegin: () -> Void = {}) -> String {
        let nonce = UUID().uuidString
        let session = Session(nonce: nonce, expires: now.addingTimeInterval(240), requested: Set(operations))
        let started = transaction(defaults, storage) { file in
            try save(session, to: file, defaults: defaults)
            onBegin()
            return true
        }
        return started ? nonce : ""
    }

    static func cancel(defaults: UserDefaults, storage: Storage = .preferences) {
        _ = transaction(defaults, storage) { file in
            try save(nil, to: file, defaults: defaults)
            return true
        }
    }

    static func accepts(_ nonce: String, defaults: UserDefaults, storage: Storage = .preferences) -> Bool {
        transaction(defaults, storage) { try current(nonce, defaults, Date(), $0) != nil }
    }

    static func consume(_ nonce: String, operation: String, defaults: UserDefaults, now: Date = Date(),
                        storage: Storage = .preferences, onAccept: () -> Void = {}) -> Bool {
        transaction(defaults, storage) { file in
            guard var session = try current(nonce, defaults, now, file),
                  session.requested.contains(operation),
                  session.received.insert(operation).inserted else { return false }
            try save(session, to: file, defaults: defaults)
            onAccept()
            return true
        }
    }

    static func finish(_ nonce: String, succeeded: [String], failed: [String], defaults: UserDefaults,
                       storage: Storage = .preferences, onAccept: () -> Void = {}) -> Bool {
        transaction(defaults, storage) { file in
            guard let session = try current(nonce, defaults, Date(), file),
                  Set(succeeded) == session.received,
                  Set(succeeded + failed) == session.requested,
                  succeeded.count + failed.count == session.requested.count else { return false }
            try save(nil, to: file, defaults: defaults)
            onAccept()
            return true
        }
    }
}

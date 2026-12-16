import Foundation

/// A Safari update is initiated by the app. The page's queue and sessionStorage
/// never authorize a write. Both the signed extension and Debug host use this gate.
enum SafariUpdateSession {
    private static let key = "TwitchQueryHash.session.active"
    private static let lock = NSLock()

    private struct Session: Codable {
        let nonce: String
        let expires: Date
        let requested: Set<String>
        var received: Set<String> = []
    }

    static func begin(_ operations: [String], defaults: UserDefaults, now: Date = Date()) -> String {
        let nonce = UUID().uuidString
        let session = Session(nonce: nonce, expires: now.addingTimeInterval(240), requested: Set(operations))
        lock.withLock { defaults.set(try? JSONEncoder().encode(session), forKey: key) }
        return nonce
    }

    static func cancel(defaults: UserDefaults) {
        lock.withLock { defaults.removeObject(forKey: key) }
    }

    private static func current(_ nonce: String, _ defaults: UserDefaults, _ now: Date) -> Session? {
        guard let data = defaults.data(forKey: key),
              let session = try? JSONDecoder().decode(Session.self, from: data) else { return nil }
        guard now < session.expires else {
            defaults.removeObject(forKey: key)
            return nil
        }
        return session.nonce == nonce ? session : nil
    }

    static func accepts(_ nonce: String, defaults: UserDefaults) -> Bool {
        lock.withLock { current(nonce, defaults, Date()) != nil }
    }

    static func consume(_ nonce: String, operation: String, defaults: UserDefaults, now: Date = Date()) -> Bool {
        lock.withLock {
            guard var session = current(nonce, defaults, now),
                  session.requested.contains(operation),
                  session.received.insert(operation).inserted,
                  let updated = try? JSONEncoder().encode(session) else { return false }
            defaults.set(updated, forKey: key)
            return true
        }
    }

    static func finish(_ nonce: String, succeeded: [String], failed: [String], defaults: UserDefaults) -> Bool {
        lock.withLock {
            guard let session = current(nonce, defaults, Date()),
                  Set(succeeded) == session.received,
                  Set(succeeded + failed) == session.requested,
                  succeeded.count + failed.count == session.requested.count else { return false }
            defaults.removeObject(forKey: key)
            return true
        }
    }
}

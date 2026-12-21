import Foundation
import SafariServices

/// Receives already-scrubbed operation/hash pairs from the extension's background
/// worker during a SwiftMiner update session, plus the summary when that session
/// ends. The handler never receives or persists request headers, cookies,
/// variables or responses.
final class SafariWebExtensionHandler: NSObject, NSExtensionRequestHandling {
    // A Team-ID-prefixed group works on macOS without provisioning profiles,
    // which keeps Developer ID archives compatible with ShipHook's signer.
    private static let suiteName = "FHXMYC956U.com.swiftminer.shared"
    private static let debugNotificationName = Notification.Name(
        "com.swiftminer.debug.query-hash-candidate"
    )
    private static let debugSessionNotificationName = Notification.Name(
        "com.swiftminer.debug.query-hash-session"
    )
    private static let allowedOperations: Set<String> = [
        "DirectoryGameRedirect",
        "ViewerDropsDashboard",
        "DropCampaignDetails",
        "Inventory",
        "DropsPage_ClaimDropRewards",
        "PlaybackAccessToken",
        "DirectoryPage_Game",
        "VideoPlayerStreamInfoOverlayChannel",
        "DropCurrentSessionContext",
        "DropsHighlightService_AvailableDrops",
        "ChannelPointsContext",
        "ClaimCommunityPoints",
        "BrowsePage_Popular"
    ]

    func beginRequest(with context: NSExtensionContext) {
        let item = context.inputItems.first as? NSExtensionItem
        let message = item?.userInfo?[SFExtensionMessageKey] as? [String: Any]

        let accepted: Bool
        switch message?["type"] as? String {
        case "queryHashSessionCheck":
            #if DEBUG
            // Debug hosts validate messages on receipt, without an App Group.
            accepted = UUID(uuidString: message?["nonce"] as? String ?? "") != nil
            #else
            if let defaults = Self.sharedDefaults, let nonce = message?["nonce"] as? String {
                accepted = SafariUpdateSession.accepts(nonce, defaults: defaults, storage: .shared(Self.suiteName))
            } else {
                accepted = false
            }
            #endif
        case "queryHashCandidate":
            accepted = storeCandidate(from: message)
        case "queryHashSessionFinished":
            accepted = storeSessionResult(from: message)
        default:
            accepted = false
        }

        let response = NSExtensionItem()
        response.userInfo = [SFExtensionMessageKey: ["accepted": accepted]]
        context.completeRequest(returningItems: [response], completionHandler: nil)
    }

    /// Records how an update session ended so SwiftMiner can report it without having to
    /// infer success from the absence of observations.
    private func storeSessionResult(from message: [String: Any]?) -> Bool {
        guard let message, let nonce = message["nonce"] as? String, UUID(uuidString: nonce) != nil else { return false }
        let succeeded = (message["succeeded"] as? [String] ?? [])
            .filter(Self.allowedOperations.contains)
        let failed = (message["failed"] as? [String] ?? [])
            .filter(Self.allowedOperations.contains)

        #if DEBUG
        DistributedNotificationCenter.default().postNotificationName(
            Self.debugSessionNotificationName,
            object: "\(nonce)|\(succeeded.joined(separator: ","))|\(failed.joined(separator: ","))",
            userInfo: nil,
            options: [.deliverImmediately]
        )
        return true
        #else
        guard let defaults = Self.sharedDefaults else { return false }
        return SafariUpdateSession.finish(nonce, succeeded: succeeded, failed: failed,
            defaults: defaults, storage: .shared(Self.suiteName)) {
            defaults.set(succeeded, forKey: "TwitchQueryHash.session.succeeded")
            defaults.set(failed, forKey: "TwitchQueryHash.session.failed")
            defaults.set(Date().timeIntervalSince1970, forKey: "TwitchQueryHash.session.finishedDate")
        }
        #endif
    }

    private func storeCandidate(from message: [String: Any]?) -> Bool {
        guard let message, let nonce = message["nonce"] as? String, UUID(uuidString: nonce) != nil,
              let operation = message["operationName"] as? String,
              Self.allowedOperations.contains(operation),
              let hash = message["sha256Hash"] as? String,
              Self.isValidHash(hash) else {
            return false
        }

        #if DEBUG
        // Sandboxed local builds cannot use the Release App Group when signed
        // ad hoc. A distributed notification may carry no userInfo from a
        // sandbox, so the two allow-listed values travel in the object string.
        DistributedNotificationCenter.default().postNotificationName(
            Self.debugNotificationName,
            object: "\(nonce):\(operation):\(hash)",
            userInfo: nil,
            options: [.deliverImmediately]
        )
        // Delivery succeeded. The Debug host validates the notification again and decides
        // whether discovery is enabled; this acknowledgement only prevents Safari from
        // claiming success when the native handler was never reached.
        return true
        #else
        guard let defaults = Self.sharedDefaults else { return false }
        return SafariUpdateSession.consume(nonce, operation: operation,
            defaults: defaults, storage: .shared(Self.suiteName)) {
            defaults.set(hash, forKey: "TwitchQueryHash.observed.\(operation)")
            defaults.set(
                Date().timeIntervalSince1970,
                forKey: "TwitchQueryHash.observedDate.\(operation)"
            )

            // Match TwitchQueryHashStore.recordObservation's most important safety rule.
            // Twitch keeps serving a sibling document after SwiftMiner has proved it cannot
            // satisfy the app's response contract; putting that same value back into the
            // candidate slot on every Safari run creates an endless validate/reject loop.
            if defaults.string(forKey: "TwitchQueryHash.rejected.\(operation)") == hash {
                return
            }

            // Re-observing the value already in use is still a successful collection, but it
            // is not pending work. Clear a stale candidate if one survived an interrupted run.
            if defaults.string(forKey: "TwitchQueryHash.override.\(operation)") == hash {
                defaults.removeObject(forKey: "TwitchQueryHash.candidate.\(operation)")
                defaults.removeObject(forKey: "TwitchQueryHash.candidateDate.\(operation)")
                return
            }

            defaults.set(hash, forKey: "TwitchQueryHash.candidate.\(operation)")
            defaults.set(
                Date().timeIntervalSince1970,
                forKey: "TwitchQueryHash.candidateDate.\(operation)"
            )
        }
        #endif
    }

    private static func isValidHash(_ value: String) -> Bool {
        value.count == 64 && value.utf8.allSatisfy {
            ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102)
        }
    }

    private static var sharedDefaults: UserDefaults? {
        UserDefaults(suiteName: suiteName)
    }
}

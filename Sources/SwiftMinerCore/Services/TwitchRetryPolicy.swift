import Foundation

/// Controls which failures the request loop can absorb. Longer rate limits
/// propagate to the caller after updating the shared request coordinator.
struct TwitchRetryPolicy: Sendable {
    let jitterFactor: @Sendable () -> Double

    static func canWaitInline(seconds: TimeInterval, attempt: Int, maxAttempts: Int) -> Bool {
        attempt < maxAttempts && seconds <= 30
    }

    static func isTransientHTTPStatus(_ status: Int) -> Bool {
        switch status {
        case 408, 425, 500...599: true
        default: false
        }
    }

    // A GraphQL response can report a temporary upstream error with HTTP 200.
    static let retryableGraphQLErrorMessages: Set<String> = [
        "service timeout",
        "request cancelled",
        "service unavailable",
        "context deadline exceeded",
    ]

    static func retryAfterSeconds(from value: String?, now: Date = Date()) -> TimeInterval? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
            return nil
        }
        if let seconds = TimeInterval(value), seconds.isFinite, seconds >= 0 {
            return seconds
        }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE',' dd MMM yyyy HH':'mm':'ss zzz"
        guard let date = formatter.date(from: value) else { return nil }
        return max(0, date.timeIntervalSince(now))
    }

    func retryDelay(for attempt: Int) -> TimeInterval {
        let base = min(pow(2, Double(max(0, attempt - 1))) * 2, 30)
        return base * min(1.2, max(0.8, jitterFactor()))
    }
}

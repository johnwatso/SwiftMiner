import Foundation
import SwiftMinerCore
import WebKit

struct TwitchBrowserIntegrityIssuance: Sendable, Equatable {
    let token: String
    let expiresAt: Date
    let sdkCookieValue: String
    let cookieExpiresAt: Date
}

struct TwitchBrowserSDKCookie: Sendable, Equatable {
    let value: String
    let expiresAt: Date
}

@MainActor
protocol TwitchBrowserIntegrityIssuing: AnyObject {
    func issue(
        oauthToken: String,
        clientID: String,
        deviceID: String,
        previousCookie: TwitchBrowserSDKCookie?
    ) async throws -> TwitchBrowserIntegrityIssuance
}

@MainActor
protocol TwitchBrowserIntegrityValidating: AnyObject {
    func validate(
        account: Account,
        browser: TwitchAuthenticationContext.Browser,
        issuance: TwitchBrowserIntegrityIssuance
    ) async throws
}

/// Proves a rotated session against Twitch before it replaces the last working generation.
@MainActor
final class TwitchBrowserIntegrityValidator: TwitchBrowserIntegrityValidating {
    enum ValidationError: LocalizedError {
        case identity
        case dashboard
        case inventory

        var errorDescription: String? {
            switch self {
            case .identity:
                return "Twitch did not confirm the Host identity"
            case .dashboard:
                return "Twitch rejected the rotated session for the Drops dashboard"
            case .inventory:
                return "Twitch rejected the rotated session for the Drops inventory"
            }
        }
    }

    private struct Identity: Decodable {
        let clientID: String
        let userID: String

        private enum CodingKeys: String, CodingKey {
            case clientID = "client_id"
            case userID = "user_id"
        }
    }

    func validate(
        account: Account,
        browser: TwitchAuthenticationContext.Browser,
        issuance: TwitchBrowserIntegrityIssuance
    ) async throws {
        var identityRequest = URLRequest(url: URL(string: "https://id.twitch.tv/oauth2/validate")!)
        identityRequest.timeoutInterval = 30
        identityRequest.setValue("OAuth \(account.accessToken)", forHTTPHeaderField: "Authorization")
        let (identityData, identityResponse) = try await URLSession.shared.data(for: identityRequest)
        guard (identityResponse as? HTTPURLResponse)?.statusCode == 200,
              let identity = try? JSONDecoder().decode(Identity.self, from: identityData),
              identity.clientID == browser.clientID,
              Account.isTwitchUserID(identity.userID), identity.userID == account.id else {
            throw ValidationError.identity
        }

        let dashboard = try await protectedQuery(
            .viewerDropsDashboard,
            account: account,
            browser: browser,
            integrityToken: issuance.token
        )
        guard GQLQuery.viewerDropsDashboard.responseSatisfiesContract(dashboard) else {
            throw ValidationError.dashboard
        }

        let inventory = try await protectedQuery(
            .inventory,
            account: account,
            browser: browser,
            integrityToken: issuance.token
        )
        guard GQLQuery.inventory.responseSatisfiesContract(inventory) else {
            throw ValidationError.inventory
        }
    }

    private func protectedQuery(
        _ query: GQLQuery,
        account: Account,
        browser: TwitchAuthenticationContext.Browser,
        integrityToken: String
    ) async throws -> Data {
        let body: [String: Any] = [
            "operationName": query.rawValue,
            "variables": ["fetchRewardCampaigns": false],
            "extensions": [
                "persistedQuery": [
                    "version": 1,
                    "sha256Hash": TwitchQueryHashStore.standard.resolution(for: query).hash,
                ],
            ],
        ]
        var request = URLRequest(url: URL(string: "https://gql.twitch.tv/gql")!)
        request.timeoutInterval = 30
        request.httpMethod = "POST"
        request.setValue("OAuth \(account.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue(browser.clientID, forHTTPHeaderField: "Client-Id")
        request.setValue(integrityToken, forHTTPHeaderField: "Client-Integrity")
        request.setValue(browser.origin, forHTTPHeaderField: "Origin")
        request.setValue("\(browser.origin)/", forHTTPHeaderField: "Referer")
        request.setValue(browser.userAgent, forHTTPHeaderField: "User-Agent")
        if let value = browser.xDeviceID { request.setValue(value, forHTTPHeaderField: "X-Device-Id") }
        if let value = browser.deviceID { request.setValue(value, forHTTPHeaderField: "Device-ID") }
        if let value = browser.clientSessionID { request.setValue(value, forHTTPHeaderField: "Client-Session-Id") }
        if let value = browser.clientVersion { request.setValue(value, forHTTPHeaderField: "Client-Version") }
        if let value = browser.acceptLanguage { request.setValue(value, forHTTPHeaderField: "Accept-Language") }
        request.setValue("application/json; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw query == .inventory ? ValidationError.inventory : ValidationError.dashboard
        }
        return data
    }
}

/// Refreshes Twitch's scoped SDK seed in WebKit, then issues integrity material natively.
///
/// WebKit blocks the SDK's cookie when it is a third-party resource on twitch.tv. The helper
/// view therefore uses k.twitchcdn.net as its top-level origin. It uses an isolated SDK store
/// for fresh sessions and SwiftMiner's own store for seeded renewals; Safari is never inspected.
@MainActor
final class TwitchBrowserIntegrityIssuer: TwitchBrowserIntegrityIssuing {
    static let dataStoreID = UUID(uuidString: "BC84D78C-5850-4C22-A462-0C52AD91F395")!

    private static let sdkOrigin = URL(string: "https://k.twitchcdn.net/")!
    static let integrityURL = URL(string: "https://gql.twitch.tv/integrity")!
    private static let integritySDKURL =
        "https://k.twitchcdn.net/149e9513-01fa-4fb0-aad4-566afd725d1b/" +
        "2d206a39-8ed7-437e-a3be-862e0f06eea3/p.js"

    /// The page is allowed to refresh only the narrowly scoped SDK seed. The OAuth credential
    /// is added later by ``makeIntegrityRequest`` and never enters a JavaScript content world.
    static let sdkBootstrapScript = """
    return await new Promise(resolve => {
      let settled = false;
      let issued = false;
      let fallback;
      const deadline = setTimeout(
        () => finish({ failure: 'sdk_timeout' }),
        90000
      );
      const finish = value => {
        if (settled) return;
        settled = true;
        clearTimeout(deadline);
        if (fallback) clearTimeout(fallback);
        resolve(value);
      };
      const issue = async () => {
        if (issued || settled) return;
        issued = true;
        const controller = new AbortController();
        const fetchDeadline = setTimeout(() => controller.abort(), 30000);
        try {
          const headers = { 'Client-Id': clientId, 'X-Device-Id': deviceId };
          const response = await window.fetch('https://gql.twitch.tv/integrity', {
            method: 'POST',
            headers,
            body: null,
            credentials: 'omit',
            mode: 'cors',
            signal: controller.signal
          });
          finish({ status: response.status, body: await response.text() });
        } catch (_) {
          finish({ failure: 'issuance_fetch' });
        } finally {
          clearTimeout(fetchDeadline);
        }
      };
      const configure = () => {
        try {
          window.KPSDK.configure([{
            protocol: 'https:',
            method: 'POST',
            domain: 'gql.twitch.tv',
            path: '/integrity'
          }]);
          return true;
        } catch (_) {
          finish({ failure: 'sdk_configure' });
          return false;
        }
      };

      document.addEventListener('kpsdk-ready', issue, { once: true });
      if (window.KPSDK) {
        if (configure()) fallback = setTimeout(issue, 250);
        return;
      }

      document.addEventListener('kpsdk-load', configure, { once: true });
      const sdkScript = document.createElement('script');
      sdkScript.onerror = () => finish({ failure: 'sdk_script' });
      sdkScript.src = sdkURL;
      (document.body || document.documentElement).appendChild(sdkScript);
    });
    """

    /// Installed before any remote script. Twitch's SDK can wrap this transport and add its
    /// proof headers, but only the native message handler can add the reusable OAuth credential.
    static let nativeTransportScript = """
    (() => {
      const originalFetch = window.fetch.bind(window);
      const NativeRequest = window.Request;
      const NativeResponse = window.Response;
      const NativeHeaders = window.Headers;
      window.fetch = async (input, init) => {
        const request = new NativeRequest(input, init);
        if (request.url !== 'https://gql.twitch.tv/integrity') {
          return originalFetch(input, init);
        }
        if (request.method !== 'POST') {
          throw new TypeError('Unsupported integrity request');
        }
        const headers = {};
        request.headers.forEach((value, name) => { headers[name] = value; });
        const result = await window.webkit.messageHandlers.swiftMinerIntegrity.postMessage({
          url: request.url,
          method: request.method,
          headers
        });
        return new NativeResponse(result.body, {
          status: result.status,
          headers: new NativeHeaders(result.headers)
        });
      };
    })();
    """

    @MainActor
    private final class NativeIntegrityBridge: NSObject, WKScriptMessageHandlerWithReply {
        private let oauthToken: String
        private let clientID: String
        private let deviceID: String
        private var userAgent: String?
        private var remainingRequests = 8
        private(set) var issuance: Data?

        init(oauthToken: String, clientID: String, deviceID: String) {
            self.oauthToken = oauthToken
            self.clientID = clientID
            self.deviceID = deviceID
        }

        func activate(userAgent: String) {
            self.userAgent = userAgent
        }

        func userContentController(
            _ userContentController: WKUserContentController,
            didReceive message: WKScriptMessage,
            replyHandler: @escaping @MainActor @Sendable (Any?, String?) -> Void
        ) {
            guard message.frameInfo.isMainFrame,
                  message.frameInfo.request.url?.scheme == "https",
                  message.frameInfo.request.url?.host()
                    == TwitchBrowserIntegrityIssuer.sdkOrigin.host(),
                  remainingRequests > 0,
                  let userAgent,
                  let body = message.body as? [String: Any],
                  body["url"] as? String == TwitchBrowserIntegrityIssuer.integrityURL.absoluteString,
                  body["method"] as? String == "POST",
                  let rawHeaders = body["headers"] as? [String: Any],
                  rawHeaders.count <= 16 else {
                replyHandler(nil, "invalid_integrity_request")
                return
            }
            remainingRequests -= 1
            let proofHeaders = rawHeaders.reduce(into: [String: String]()) { result, item in
                guard let value = item.value as? String else { return }
                result[item.key] = value
            }
            let request = TwitchBrowserIntegrityIssuer.makeIntegrityRequest(
                oauthToken: oauthToken,
                clientID: clientID,
                deviceID: deviceID,
                userAgent: userAgent,
                proofHeaders: proofHeaders
            )
            Task { @MainActor in
                do {
                    let (data, response) = try await
                        TwitchBrowserIntegrityIssuer.performIntegrityRequest(request)
                    // Keep the issued token in native memory. Only challenge responses
                    // need to go back to the SDK.
                    let issued = (response.statusCode == 200 || response.statusCode == 429)
                        && (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["token"] is String
                    if issued {
                        issuance = data
                        remainingRequests = 0
                    }
                    replyHandler([
                        "status": response.statusCode,
                        "body": issued ? "{}" : String(decoding: data, as: UTF8.self),
                        "headers": TwitchBrowserIntegrityIssuer.bridgeResponseHeaders(response),
                    ], nil)
                } catch {
                    replyHandler(nil, "integrity_request_failed")
                }
            }
        }
    }

    private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        nonisolated func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    private static let noRedirectDelegate = NoRedirectDelegate()

    static func sdkBootstrapArguments(clientID: String, deviceID: String) -> [String: Any] {
        [
            "clientId": clientID,
            "deviceId": deviceID,
            "sdkURL": integritySDKURL,
        ]
    }

    private static func bridgeResponseHeaders(_ response: HTTPURLResponse) -> [String: String] {
        response.allHeaderFields.reduce(into: [String: String]()) { result, item in
            let name = String(describing: item.key)
            let lowercasedName = name.lowercased()
            guard lowercasedName.hasPrefix("x-kpsdk-")
                    || lowercasedName == "content-type"
                    || lowercasedName == "retry-after" else { return }
            result[name] = String(describing: item.value)
        }
    }

    private static func isAllowedProofHeader(name: String, value: String) -> Bool {
        let lowercasedName = name.lowercased()
        return lowercasedName.hasPrefix("x-kpsdk-")
            && name.utf8.count <= 64
            && name.utf8.allSatisfy { byte in
                byte == 45
                    || (48 ... 57).contains(byte)
                    || (65 ... 90).contains(byte)
                    || (97 ... 122).contains(byte)
            }
            && !value.isEmpty
            && value.utf8.count <= 16_384
            && !value.contains("\r")
            && !value.contains("\n")
            && !value.contains("\0")
    }

    enum IssuanceError: Error {
        case pageUnavailable
        case sdkUnavailable
        case integrityUnavailable
        case missingSDKCookie
    }

    let dataStore: WKWebsiteDataStore

    init(dataStore: WKWebsiteDataStore? = nil) {
        self.dataStore = dataStore ?? WKWebsiteDataStore(forIdentifier: Self.dataStoreID)
    }

    /// Page load (20s) plus the SDK's own 90s deadline, with headroom.
    static let issuanceTimeout: TimeInterval = 150

    /// The view issuing now, so a timeout can navigate it away and release its WebKit process.
    private var activeWebView: WKWebView?

    /// Always returns within ``issuanceTimeout``. A hidden web view's JavaScript can stall
    /// without ever settling, and the renewal coordinator renews one at a time, so a single
    /// stalled issuance used to switch renewal off silently until the app was relaunched.
    func issue(
        oauthToken: String,
        clientID: String,
        deviceID: String,
        previousCookie: TwitchBrowserSDKCookie? = nil
    ) async throws -> TwitchBrowserIntegrityIssuance {
        try await withAbandoningDeadline(
            operationName: "Browser security check issuance",
            seconds: Self.issuanceTimeout,
            onTimeout: { [weak self] in
                // Navigating away fails the pending callAsyncJavaScript call.
                self?.activeWebView?.loadHTMLString("", baseURL: nil)
                self?.activeWebView = nil
            },
            operation: { [self] in
                try await issueInWebView(
                    oauthToken: oauthToken,
                    clientID: clientID,
                    deviceID: deviceID,
                    previousCookie: previousCookie
                )
            }
        )
    }

    /// No seed means a fresh SDK session, including cookies and local storage. Merely
    /// omitting setCookie reused the persistent store's stale seed on every retry.
    func prepareDataStore(previousCookie: TwitchBrowserSDKCookie?) async throws -> WKWebsiteDataStore {
        guard let previousCookie else { return .nonPersistent() }
        guard previousCookie.expiresAt > Date(),
              let cookie = HTTPCookie(properties: [
                .domain: RemoteBrowserSessionBundle.sdkCookieDomain,
                .path: "/",
                .name: RemoteBrowserSessionBundle.sdkCookieName,
                .value: previousCookie.value,
                .secure: "TRUE",
                .expires: previousCookie.expiresAt,
              ]) else {
            throw IssuanceError.missingSDKCookie
        }
        await dataStore.httpCookieStore.setCookie(cookie)
        return dataStore
    }

    private func issueInWebView(
        oauthToken: String,
        clientID: String,
        deviceID: String,
        previousCookie: TwitchBrowserSDKCookie?
    ) async throws -> TwitchBrowserIntegrityIssuance {
        let issuanceStore = try await prepareDataStore(previousCookie: previousCookie)

        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = issuanceStore
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        let bridge = NativeIntegrityBridge(
            oauthToken: oauthToken,
            clientID: clientID,
            deviceID: deviceID
        )
        configuration.userContentController.addScriptMessageHandler(
            bridge,
            contentWorld: .page,
            name: "swiftMinerIntegrity"
        )
        configuration.userContentController.addUserScript(WKUserScript(
            source: Self.nativeTransportScript,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true,
            in: .page
        ))
        let integrityWebView = WKWebView(frame: .zero, configuration: configuration)
        activeWebView = integrityWebView
        defer { if activeWebView === integrityWebView { activeWebView = nil } }
        integrityWebView.load(URLRequest(url: Self.sdkOrigin))
        try await waitForPageLoad(integrityWebView)

        let userAgentRaw = try await integrityWebView.callAsyncJavaScript(
            "return navigator.userAgent;",
            arguments: [:],
            in: nil,
            contentWorld: .defaultClient
        )
        guard let userAgent = userAgentRaw as? String, !userAgent.isEmpty else {
            throw IssuanceError.pageUnavailable
        }
        bridge.activate(userAgent: userAgent)

        let raw = try await integrityWebView.callAsyncJavaScript(
            Self.sdkBootstrapScript,
            arguments: Self.sdkBootstrapArguments(clientID: clientID, deviceID: deviceID),
            in: nil,
            contentWorld: .page
        )
        guard let result = raw as? [String: Any] else {
            throw IssuanceError.sdkUnavailable
        }
        if let failure = result["failure"] as? String {
            Logger.auth.warning("Browser integrity SDK failed with safe code: \(failure)")
            throw IssuanceError.sdkUnavailable
        }
        guard let status = result["status"] as? Int,
              status == 200 || status == 429,
              let data = bridge.issuance,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let token = json["token"] as? String,
              !token.isEmpty else {
            if let status = result["status"] as? Int {
                Logger.auth.warning("Native browser integrity issuance returned HTTP \(status)")
            }
            throw IssuanceError.integrityUnavailable
        }

        let expiryMilliseconds = json["expiration"] as? Double
            ?? (Date().timeIntervalSince1970 + 300) * 1_000
        let expiresAt = Date(timeIntervalSince1970: expiryMilliseconds / 1_000)
        guard expiresAt > Date() else { throw IssuanceError.integrityUnavailable }

        // The credential-bearing request crossed only the native bridge. WebKit retains the
        // SDK's narrowly scoped HTTP-only seed for the next renewal.
        try? await Task.sleep(for: .milliseconds(500))
        let cookies = await issuanceStore.httpCookieStore.allCookies()
        guard let sdkCookie = cookies.first(where: {
            $0.name == RemoteBrowserSessionBundle.sdkCookieName
                && $0.domain.trimmingCharacters(in: CharacterSet(charactersIn: "."))
                    == RemoteBrowserSessionBundle.sdkCookieDomain
                && !$0.value.isEmpty
        }) else {
            let observedCookies = Set(cookies.map { "\($0.name)@\($0.domain)" })
                .sorted()
                .joined(separator: ", ")
            Logger.auth.warning(
                "Browser integrity SDK completed without its renewal cookie; observed cookie names/domains: \(observedCookies)"
            )
            throw IssuanceError.missingSDKCookie
        }

        return TwitchBrowserIntegrityIssuance(
            token: token,
            expiresAt: expiresAt,
            sdkCookieValue: sdkCookie.value,
            cookieExpiresAt: sdkCookie.expiresDate
                ?? expiresAt.addingTimeInterval(24 * 60 * 60)
        )
    }

    static func makeIntegrityRequest(
        oauthToken: String,
        clientID: String,
        deviceID: String,
        userAgent: String,
        proofHeaders: [String: String]
    ) -> URLRequest {
        var request = URLRequest(url: integrityURL)
        request.timeoutInterval = 30
        request.httpMethod = "POST"
        for (name, value) in proofHeaders where Self.isAllowedProofHeader(name: name, value: value) {
            request.setValue(value, forHTTPHeaderField: name)
        }
        request.setValue("OAuth \(oauthToken)", forHTTPHeaderField: "Authorization")
        request.setValue(clientID, forHTTPHeaderField: "Client-Id")
        if !deviceID.isEmpty {
            request.setValue(deviceID, forHTTPHeaderField: "X-Device-Id")
        }
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("https://k.twitchcdn.net", forHTTPHeaderField: "Origin")
        request.setValue(Self.sdkOrigin.absoluteString, forHTTPHeaderField: "Referer")
        return request
    }

    static func performIntegrityRequest(
        _ request: URLRequest
    ) async throws -> (Data, HTTPURLResponse) {
        guard request.url == integrityURL, request.httpMethod == "POST" else {
            throw IssuanceError.integrityUnavailable
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(
            for: request,
            delegate: noRedirectDelegate
        )
        guard let response = response as? HTTPURLResponse,
              response.url == integrityURL else {
            throw IssuanceError.integrityUnavailable
        }
        return (data, response)
    }

    private func waitForPageLoad(
        _ webView: WKWebView,
        timeout: TimeInterval = 20
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        try? await Task.sleep(for: .milliseconds(300))
        while webView.isLoading, Date() < deadline {
            try Task.checkCancellation()
            try? await Task.sleep(for: .milliseconds(250))
        }
        guard !webView.isLoading, webView.url?.host() == Self.sdkOrigin.host() else {
            throw IssuanceError.pageUnavailable
        }
        try? await Task.sleep(for: .seconds(1))
    }
}

@MainActor
private final class AbandoningDeadlineState {
    var settled = false
    var timer: Task<Void, Never>?
}

/// Like `withRuntimeTimeout`, but returns at the deadline even when `operation` ignores
/// cancellation (WebKit's JavaScript bridge does), leaving it to finish on its own.
@MainActor
func withAbandoningDeadline<T: Sendable>(
    operationName: String,
    seconds: TimeInterval,
    onTimeout: @escaping @MainActor () -> Void = {},
    operation: @escaping @MainActor () async throws -> T
) async throws -> T {
    let state = AbandoningDeadlineState()
    return try await withCheckedThrowingContinuation { continuation in
        let work = Task { @MainActor in
            let result: Result<T, Error>
            do { result = .success(try await operation()) } catch { result = .failure(error) }
            guard !state.settled else { return }
            state.settled = true
            state.timer?.cancel()
            continuation.resume(with: result)
        }
        state.timer = Task { @MainActor in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, !state.settled else { return }
            state.settled = true
            work.cancel()
            onTimeout()
            continuation.resume(
                throwing: RuntimeTimeoutError(operation: operationName, seconds: seconds)
            )
        }
    }
}

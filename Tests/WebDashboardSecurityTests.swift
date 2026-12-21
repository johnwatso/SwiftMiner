import Foundation
import Darwin
import CryptoKit
import JavaScriptCore
import XCTest
@testable import SwiftMiner
@testable import SwiftMinerService
import SwiftMinerCore

final class WebDashboardSecurityTests: XCTestCase {
    func testPairedLANAddressRequiresMatchingSecureOrigin() throws {
        let old = #"{"internetAccessEnabled":true,"domain":"example.com","swiftBotHostname":"bot.example.com"}"#
        let both = #"{"internetAccessEnabled":true,"domain":"example.com","swiftBotHostname":"bot.example.com","localDashboardAddress":"192.168.1.9","localDashboardHostname":"miner.example.com"}"#
        let url = try XCTUnwrap(URL(string: "https://miner.example.com"))
        let decoder = JSONDecoder()
        XCTAssertNil(try decoder.decode(SwiftBotTunnelInfo.self, from: Data(old.utf8)).localAddress(for: url))
        let info = try decoder.decode(SwiftBotTunnelInfo.self, from: Data(both.utf8))
        XCTAssertEqual(info.localAddress(for: url), "192.168.1.9")
        for other in ["https://other.example.com", "http://miner.example.com", "https://miner.example.com:8080"] {
            XCTAssertNil(info.localAddress(for: try XCTUnwrap(URL(string: other))))
        }
    }

    func testProxyHeadProbesAreBodylessAndLimitedToPublicPages() async {
        let router = HTTPRouter()
        for path in ["/", "/health", "/me/session"] {
            await router.register(HTTPRoute(method: "GET", pattern: path) { _, _ in .json(["ok": true]) })
            let response = await router.handle(HTTPRequest(method: "HEAD", path: path, headers: [:], body: Data()))
            if path == "/me/session" { XCTAssertEqual(response.statusCode, 404); continue }
            XCTAssertEqual(response.statusCode, 200)
            XCTAssertEqual(response.headers["Content-Length"], "11")
            XCTAssertTrue(response.body.isEmpty)
        }
    }


    func testPublicSessionsIgnoreCookiesPlantedUnderTheLegacyName() async throws {
        let mgr = try await openTempManager()
        let router = try await configuredWebRouter(manager: mgr)
        for id in ["attacker", "victim"] {
            try await mgr.createWebSession(id: WebDashboardRoutes.sessionStorageID(for: id), principalType: "twitch", principalId: id, csrfToken: "csrf-" + id,
                                           createdAt: 0, expiresAt: Date().addingTimeInterval(60).timeIntervalSince1970)
        }
        let planted = await router.handle(HTTPRequest(method: "GET", path: "/me/session",
            headers: ["host": "swiftminer.example.com", "cookie": "sm_session=attacker"], body: Data()))
        XCTAssertEqual(planted.statusCode, 401)
        let protected = await router.handle(HTTPRequest(method: "GET", path: "/me/session",
            headers: ["host": "swiftminer.example.com", "cookie": "__Host-sm_session=victim; sm_session=attacker"], body: Data()))
        XCTAssertEqual(protected.statusCode, 200)
        XCTAssertEqual(try decodeJSON(protected.body)["csrfToken"] as? String, "csrf-victim")
    }

    func testDisconnectRevokesEveryTwitchSessionButPreservesOtherAccounts() async throws {
        let mgr = try await openTempManager()
        for id in ["first", "second", "unrelated"] {
            try await mgr.createWebSession(id: id, principalType: "twitch", principalId: id == "unrelated" ? "other" : "removed",
                                           csrfToken: "csrf", createdAt: 0, expiresAt: 9999999999)
        }
        let api = DiscordAPIRoutes(manager: mgr, projectionBuilder: DiscordProjectionBuilder(manager: mgr), apiKey: "key")
        await api.setOnRemoveMinerByAccount { _ in false }
        let failed = await api.removeMinerByAccount(accountId: "removed")
        XCTAssertFalse(failed)
        let retained = await mgr.fetchWebSession(id: "first", now: 1)
        XCTAssertNotNil(retained)
        await api.setOnRemoveMinerByAccount { _ in true }
        let removed = await api.removeMinerByAccount(accountId: "removed")
        XCTAssertTrue(removed)
        let first = await mgr.fetchWebSession(id: "first", now: 1)
        let second = await mgr.fetchWebSession(id: "second", now: 1)
        let unrelated = await mgr.fetchWebSession(id: "unrelated", now: 1)
        XCTAssertNil(first)
        XCTAssertNil(second)
        XCTAssertNotNil(unrelated)
    }

    func testDeletingAccountRowRevokesSessionsBeforeItCanBeReadded() async throws {
        let mgr = try await openTempManager()
        let insert = """
        INSERT INTO twitch_accounts (twitch_id, username, access_token, token_expiry, link_state)
        VALUES ('removed', 'Removed', 'token', '2099-01-01', 'unowned');
        """
        try await mgr.execute(insert)
        try await mgr.createWebSession(id: "old-session", principalType: "twitch", principalId: "removed", csrfToken: "csrf",
                                       createdAt: 0, expiresAt: 9999999999)
        try await mgr.execute("DELETE FROM twitch_accounts WHERE twitch_id = 'removed';")
        try await mgr.execute(insert)
        let session = await mgr.fetchWebSession(id: "old-session", now: 1)
        XCTAssertNil(session)
    }

    func testLoopbackListenerAcceptsRequestsOnAConfiguredPort() async throws {
        // The normal app uses a fixed port. Port-zero tests miss a conflict between
        // requiredLocalEndpoint and NWListener's separate on: argument.
        let reservation = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard reservation >= 0 else { throw POSIXError(.EIO) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let port: UInt16
        do {
            defer { Darwin.close(reservation) }
            let bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(reservation, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bound == 0 else { throw POSIXError(.EIO) }
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let result = withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.getsockname(reservation, $0, &length) }
            }
            guard result == 0 else { throw POSIXError(.EIO) }
            port = UInt16(bigEndian: address.sin_port)
        }
        XCTAssertNotEqual(port, 0)
        let router = HTTPRouter()
        await router.register(HTTPRoute(method: "GET", pattern: "/health") { _, _ in .json(["ok": true]) })
        let server = HTTPAPIServer(port: port, apiKey: "key", router: router)
        addTeardownBlock { await server.stop() }
        try await server.start()
        let actualPort = await server.listeningPort
        XCTAssertEqual(actualPort, port)
        let socket = try connectTestSocket(port: port)
        defer { Darwin.close(socket) }
        writeTestSocket(socket, "GET /health HTTP/1.1\r\nHost: localhost\r\n\r\n")
        var buffer = [UInt8](repeating: 0, count: 1024)
        let received = Darwin.recv(socket, &buffer, buffer.count, 0)
        XCTAssertGreaterThan(received, 0)
        if received > 0 { XCTAssertTrue(String(decoding: buffer.prefix(received), as: UTF8.self).hasPrefix("HTTP/1.1 200")) }
    }

    func testSlowRequestCannotExtendItsTotalReadDeadline() async throws {
        let router = HTTPRouter()
        let server = HTTPAPIServer(port: 0, apiKey: "key", router: router, requestReadTimeout: 0.4)
        try await server.start()
        addTeardownBlock { await server.stop() }
        let listeningPort = await server.listeningPort
        let port = try XCTUnwrap(listeningPort)
        let socket = try connectTestSocket(port: port)
        defer { Darwin.close(socket) }
        writeTestSocket(socket, "GET /health HTTP/1.1\r\nHost: localhost\r\nX-Slow: ")
        // Bytes continue arriving within the old per-read deadline. The whole
        // request must still expire instead of renewing its lifetime each time.
        for _ in 0..<4 {
            try await Task.sleep(for: .milliseconds(150))
            writeTestSocket(socket, "a")
        }
        var byte: UInt8 = 0
        let received = Darwin.recv(socket, &byte, 1, 0)
        let receiveError = errno
        XCTAssertTrue(received == 0 || (received == -1 && receiveError == ECONNRESET),
                      "The server must close a request that trickles forever (received=\(received), errno=\(receiveError))")
        await server.stop()
    }

    func testHTTPConnectionLimitReleasesSlotsAfterDisconnect() async throws {
        let router = HTTPRouter()
        await router.register(HTTPRoute(method: "GET", pattern: "/health") { _, _ in .json(["ok": true]) })
        let server = HTTPAPIServer(port: 0, apiKey: "key", router: router, maximumConnections: 2)
        try await server.start()
        addTeardownBlock { await server.stop() }
        let listeningPort = await server.listeningPort
        let port = try XCTUnwrap(listeningPort)
        let first = try connectTestSocket(port: port)
        let second = try connectTestSocket(port: port)
        defer { Darwin.close(second) }
        for _ in 0..<100 {
            if await server.activeConnectionCount == 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let count = await server.activeConnectionCount
        XCTAssertEqual(count, 2)
        let excess = try connectTestSocket(port: port)
        defer { Darwin.close(excess) }
        var byte: UInt8 = 0
        XCTAssertEqual(Darwin.recv(excess, &byte, 1, 0), 0)
        Darwin.close(first)
        for _ in 0..<100 {
            if await server.activeConnectionCount < 2 { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let replacement = try connectTestSocket(port: port)
        defer { Darwin.close(replacement) }
        writeTestSocket(replacement, "GET /health HTTP/1.1\r\nHost: localhost\r\n\r\n")
        var buffer = [UInt8](repeating: 0, count: 1024)
        let received = Darwin.recv(replacement, &buffer, buffer.count, 0)
        XCTAssertGreaterThan(received, 0)
        if received > 0 { XCTAssertTrue(String(decoding: buffer.prefix(received), as: UTF8.self).hasPrefix("HTTP/1.1 200")) }
        await server.stop()
    }

    private func connectTestSocket(port: UInt16) throws -> Int32 {
        let socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard socket >= 0 else { throw POSIXError(.EIO) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(socket, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard result == 0 else { Darwin.close(socket); throw POSIXError(.ECONNREFUSED) }
        var noSignal: Int32 = 1
        setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(socket, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        return socket
    }

    private func writeTestSocket(_ socket: Int32, _ string: String) {
        let bytes = Array(string.utf8)
        _ = bytes.withUnsafeBytes { Darwin.send(socket, $0.baseAddress, $0.count, 0) }
    }

    func testCredentialBindingMigrationRevokesLegacyLocalSessionsOnly() async throws {
        let mgr = try await openTempManager()
        try await mgr.execute("""
        DELETE FROM _schema_migrations WHERE version = 15;
        ALTER TABLE web_sessions DROP COLUMN local_credential_fingerprint;
        INSERT INTO web_sessions (id, principal_type, principal_id, csrf_token, created_at, expires_at)
        VALUES ('old-local', 'local', 'admin', 'csrf', 0, 9999999999),
               ('old-twitch', 'twitch', 'member', 'csrf', 0, 9999999999);
        """)
        await mgr.close()
        try await mgr.open()
        let local = await mgr.fetchWebSession(id: "old-local", now: 1)
        let twitch = await mgr.fetchWebSession(id: "old-twitch", now: 1)
        XCTAssertNil(local)
        XCTAssertNotNil(twitch)
        XCTAssertNil(twitch?.localCredentialFingerprint)
        // Reopening the upgraded schema must retain newly bound local sessions.
        try await mgr.createWebSession(id: "new-local", principalType: "local", principalId: "admin", csrfToken: "csrf",
                                       createdAt: 0, expiresAt: 9999999999, localCredentialFingerprint: "fingerprint")
        await mgr.close()
        try await mgr.open()
        let bound = await mgr.fetchWebSession(id: "new-local", now: 1)
        XCTAssertEqual(bound?.localCredentialFingerprint, "fingerprint")
    }

    func testRequestTargetParsingRejectsCrashInputsBeforeRouting() throws {
        for target in ["?", "/login?=", "/login?=&x=1", "//evil.example/path", "https://evil.example/", "/#fragment", "/?x=%ZZ"] {
            XCTAssertNil(HTTPAPIServer.parseRequest(requestLine: "GET \(target) HTTP/1.1", headers: [:], body: Data()), target)
        }
        let valid = try XCTUnwrap(HTTPAPIServer.parseRequest(
            requestLine: "GET /login?empty=&bare&value=a%3Db HTTP/1.1", headers: [:], body: Data()))
        XCTAssertEqual(valid.path, "/login")
        XCTAssertEqual(valid.queryParams, ["empty": "", "bare": "", "value": "a=b"])
        XCTAssertNotNil(HTTPAPIServer.parseRequest(requestLine: "GET / HTTP/1.1", headers: [:], body: Data()))
    }

    func testSpoofedHostsAndForwardedRequestsCannotUseLocalLogin() async throws {
        let mgr = try await openTempManager()
        let router = try await configuredWebRouter(manager: mgr)
        let cases: [([String: String], String?)] = [
            (["host": "localhost"], "203.0.113.1"),
            (["host": "localhost"], nil),
            (["host": "localhost"], "100.100.1.1"),
            (["host": "localhost", "fly-client-ip": "203.0.113.1"], "127.0.0.1"),
            ([:], "127.0.0.1"),
            (["host": "attacker.example"], "127.0.0.1"),
            (["host": "swiftminer.example.com"], "127.0.0.1"),
            (["host": "localhost", "x-forwarded-for": "127.0.0.1"], "127.0.0.1"),
            (["host": "localhost", "forwarded": "for=203.0.113.1"], "127.0.0.1"),
            (["host": "localhost", "cf-connecting-ip": "203.0.113.1"], "127.0.0.1"),
            (["host": "localhost"], "2001:db8::1"),
        ]
        for (headers, peer) in cases {
            let response = await router.handle(HTTPRequest(method: "POST", path: "/login/local", headers: headers,
                                                          body: Data("username=admin&password=password".utf8), remoteAddress: peer))
            XCTAssertEqual(response.statusCode, 403, "\(headers), peer=\(peer ?? "nil")")
            XCTAssertNil(response.headers["Set-Cookie"])
        }
        for (host, peer) in [("192.168.1.50:8080", "192.168.1.20"), ("[::1]:8080", "::1")] {
            let response = await router.handle(HTTPRequest(method: "POST", path: "/login/local", headers: ["host": host],
                                                          body: Data("username=admin&password=password".utf8), remoteAddress: peer))
            XCTAssertEqual(response.statusCode, 302)
        }
    }

    func testLocalBaseURLStillAllowsDirectLocalSignIn() async throws {
        let mgr = try await openTempManager()
        let routes = WebDashboardRoutes(config: WebDashboardConfig(baseURL: URL(string: "http://127.0.0.1:8080"),
            discord: nil, twitch: nil,
            local: WebLocalCredentials(username: "admin", passwordHash: WebSecurity.hashLocalPassword("password", iterations: 1_000))),
            manager: mgr, apiRoutes: DiscordAPIRoutes(manager: mgr, projectionBuilder: DiscordProjectionBuilder(manager: mgr), apiKey: "key"))
        let router = HTTPRouter()
        await routes.configure(router)
        let response = await router.handle(HTTPRequest(method: "POST", path: "/login/local", headers: ["host": "127.0.0.1:8080"],
                                                      body: Data("username=admin&password=password".utf8), remoteAddress: "127.0.0.1"))
        XCTAssertEqual(response.statusCode, 302)
    }

    func testTwitchCallbackRequiresMatchingBrowserWithoutConsumingState() async throws {
        let mgr = try await openTempManager()
        let router = try await configuredWebRouter(manager: mgr)
        let start = await router.handle(HTTPRequest(method: "GET", path: "/login/twitch",
                                                   headers: ["host": "swiftminer.example.com"], body: Data()))
        XCTAssertEqual(start.statusCode, 302)
        let cookie = try XCTUnwrap(start.headers["Set-Cookie"])
        XCTAssertTrue(cookie.contains("HttpOnly"))
        XCTAssertTrue(cookie.contains("Secure"))
        let state = try XCTUnwrap(WebCookie.parse(cookie)[WebDashboardConfig.loginCookieName])
        for headers in [[:], ["cookie": "\(WebDashboardConfig.loginCookieName)=wrong-browser"]] {
            let callback = await router.handle(HTTPRequest(method: "GET", path: "/oauth/callback", headers: headers,
                                                           body: Data(), queryParams: ["code": "unused-code", "state": state]))
            XCTAssertEqual(callback.statusCode, 400)
            XCTAssertNil(callback.headers["Set-Cookie"])
        }
        let provider = await mgr.consumeOAuthState(state, now: Date().timeIntervalSince1970)
        XCTAssertEqual(provider, "twitch")
    }

    func testLocalLoginLimitsAttemptsAndRecoversAfterWindow() async throws {
        var limiter = WebLoginRateLimiter()
        for _ in 0..<5 { XCTAssertTrue(limiter.admit(peer: "peer", now: 100)) }
        XCTAssertFalse(limiter.admit(peer: "peer", now: 101))
        XCTAssertTrue(limiter.admit(peer: "peer", now: 400))
        for i in 0..<29 { XCTAssertTrue(limiter.admit(peer: "peer-\(i)", now: 400)) }
        XCTAssertFalse(limiter.admit(peer: "new-peer", now: 400))
        XCTAssertTrue(limiter.admit(peer: "new-peer", now: 700))

        let mgr = try await openTempManager()
        let router = try await configuredWebRouter(manager: mgr)
        for i in 0..<6 {
            let response = await router.handle(HTTPRequest(method: "POST", path: "/login/local", headers: ["host": "localhost"],
                                                          body: Data("username=unknown&password=wrong".utf8), remoteAddress: "127.0.0.1"))
            XCTAssertEqual(response.statusCode, i < 5 ? 401 : 429)
            if i == 5 { XCTAssertNotNil(response.headers["Retry-After"]) }
        }
    }

    func testLocalSessionsRejectCredentialChangesDisableAndPublicReplay() async throws {
        let mgr = try await openTempManager()
        let hash = WebSecurity.hashLocalPassword("password", iterations: 1_000)
        let original = WebLocalCredentials(username: "admin", passwordHash: hash, sessionVersion: "original")
        let provider = LocalCredentialFixture(original)
        let router = try await configuredWebRouter(manager: mgr, localCredentialsProvider: { await provider.current() })
        func login() async throws -> String {
            let response = await router.handle(HTTPRequest(method: "POST", path: "/login/local", headers: ["host": "localhost"],
                                                          body: Data("username=admin&password=password".utf8), remoteAddress: "127.0.0.1"))
            XCTAssertEqual(response.statusCode, 302)
            return try XCTUnwrap(response.headers["Set-Cookie"])
        }
        func check(_ cookie: String, host: String = "localhost") async -> Int {
            await router.handle(HTTPRequest(method: "GET", path: "/me/session", headers: ["host": host, "cookie": cookie],
                                            body: Data(), remoteAddress: "127.0.0.1")).statusCode
        }
        let cookie = try await login()
        let initially = await check(cookie)
        XCTAssertEqual(initially, 200)
        await provider.set(WebLocalCredentials(username: "admin", passwordHash: hash, sessionVersion: "after-disable"))
        let rotated = await check(cookie)
        XCTAssertEqual(rotated, 401, "Disable and re-enable invalidates even sessions unused while disabled")
        let next = try await login()
        await provider.set(nil)
        let disabled = await check(next)
        XCTAssertEqual(disabled, 401)
        await provider.set(original)
        let publicCookie = try await login()
        let publicReplay = await check(publicCookie, host: "swiftminer.example.com")
        XCTAssertEqual(publicReplay, 401)
        let changed = try await login()
        await provider.set(WebLocalCredentials(username: "admin", passwordHash: "new-password-hash"))
        let invalidated = await check(changed)
        XCTAssertEqual(invalidated, 401)
    }

    // MARK: - HTTP request framing

    func testResponseFramingUsesBodyBytesAndKeepsHeadAndNoContentBodyless() {
        let response = HTTPResponse(statusCode: 403, headers: ["X-Test": "hello\r\nBad: injected"], body: Data("é".utf8))
        let wire = String(decoding: response.serialized(), as: UTF8.self)
        XCTAssertTrue(wire.hasPrefix("HTTP/1.1 403 Forbidden\r\n"))
        XCTAssertTrue(wire.contains("Content-Length: 2\r\n"))
        XCTAssertTrue(wire.hasSuffix("\r\n\r\né"))
        XCTAssertFalse(wire.contains("Bad: injected"))

        let head = HTTPResponse(statusCode: 200, headers: ["Content-Length": "123"])
        let headers = String(decoding: head.serialized(head: true), as: UTF8.self)
        XCTAssertTrue(headers.contains("Content-Length: 123\r\n"))
        XCTAssertTrue(headers.hasSuffix("\r\n\r\n"))

        let empty = HTTPResponse(statusCode: 204, headers: ["Content-Length": "1"], body: Data([65]))
        let noContent = String(decoding: empty.serialized(), as: UTF8.self)
        XCTAssertFalse(noContent.contains("Content-Length:"))
        XCTAssertTrue(noContent.hasSuffix("\r\n\r\n"))
    }

    func testRepeatedHeadersRespectTheirFieldSemantics() throws {
        var framer = HTTPRequestFramer()
        let frame = try XCTUnwrap(framer.append(Data((
            "GET / HTTP/1.1\r\nCookie: a=1\r\ncookie: b=2\r\n" +
            "X-Forwarded-For: 192.0.2.1\r\nX-Forwarded-For: 192.0.2.2\r\n\r\n"
        ).utf8)))
        XCTAssertEqual(frame.headers["cookie"], "a=1; b=2")
        XCTAssertEqual(frame.headers["x-forwarded-for"], "192.0.2.1, 192.0.2.2")

        for fields in ["Authorization: first\r\nauthorization: second", "X-SM-CSRF: first\r\nX-SM-CSRF: second",
                       "Content-Length: +0", "Host : localhost", "A: value\nBad: line"] {
            var framer = HTTPRequestFramer()
            XCTAssertThrowsError(try framer.append(Data("GET / HTTP/1.1\r\n\(fields)\r\n\r\n".utf8)), fields)
        }
    }

    func testChunkedBodyCanSplitAtEveryByte() throws {
        let request = "PUT / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n"
            + String(repeating: "3;ext=test\r\nabc\r\n", count: 128) + "0\r\nTrailer: ok\r\n\r\n"
        var framer = HTTPRequestFramer()
        for byte in request.utf8.dropLast() {
            XCTAssertNil(try framer.append(Data([byte])))
        }
        let frame = try XCTUnwrap(framer.append(Data([10])))
        XCTAssertEqual(frame.body, Data(String(repeating: "abc", count: 128).utf8))
    }

    func testHTTPRequestFramerBuildsARequestAcrossChunks() throws {
        var framer = HTTPRequestFramer(maximumHeaderBytes: 256, maximumBodyBytes: 32)

        XCTAssertNil(try framer.append(Data("POST /api/test HTTP/1.1\r\nContent-Length: 5\r\n".utf8)))
        let frame = try XCTUnwrap(framer.append(Data("X-Test: yes\r\n\r\nhello".utf8)))

        XCTAssertEqual(frame.requestLine, "POST /api/test HTTP/1.1")
        XCTAssertEqual(frame.headers["x-test"], "yes")
        XCTAssertEqual(frame.body, Data("hello".utf8))
    }

    func testHTTPRequestFramerRejectsNegativeContentLength() {
        var framer = HTTPRequestFramer()
        XCTAssertThrowsError(
            try framer.append(Data("POST / HTTP/1.1\r\nContent-Length: -1\r\n\r\n".utf8))
        ) { error in
            XCTAssertEqual(error as? HTTPRequestFramingError, .invalidContentLength)
        }
    }

    func testHTTPRequestFramerRejectsNonNumericContentLength() {
        var framer = HTTPRequestFramer()
        XCTAssertThrowsError(
            try framer.append(Data("POST / HTTP/1.1\r\nContent-Length: nope\r\n\r\n".utf8))
        ) { error in
            XCTAssertEqual(error as? HTTPRequestFramingError, .invalidContentLength)
        }
    }

    func testHTTPRequestFramerRejectsAmbiguousAuthorityAndTransferEncoding() {
        for fields in ["Host: public.example\r\nHost: localhost", "Transfer-Encoding: chunked\r\nTransfer-Encoding: identity"] {
            var framer = HTTPRequestFramer()
            XCTAssertThrowsError(try framer.append(Data("GET /login HTTP/1.1\r\n\(fields)\r\n\r\n".utf8)))
        }
    }

    func testHTTPRequestFramerRejectsDuplicateContentLength() {
        var framer = HTTPRequestFramer()
        XCTAssertThrowsError(
            try framer.append(Data("POST / HTTP/1.1\r\nContent-Length: 1\r\nContent-Length: 2\r\n\r\n".utf8))
        ) { error in
            XCTAssertEqual(error as? HTTPRequestFramingError, .invalidContentLength)
        }
    }

    /// The Cloudflare tunnel forwards an empty POST from Chromium over HTTP/2
    /// as a chunked body; rejecting it made Refresh fail with "Bad request".
    func testHTTPRequestFramerDecodesAnEmptyChunkedBody() throws {
        var framer = HTTPRequestFramer()
        let frame = try XCTUnwrap(framer.append(Data(
            "POST /me/miners/1/control/refresh HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n".utf8
        )))
        XCTAssertEqual(frame.body, Data())
        XCTAssertNil(frame.headers["transfer-encoding"])
        XCTAssertEqual(frame.headers["content-length"], "0")
    }

    func testHTTPRequestFramerDecodesChunksAcrossReads() throws {
        var framer = HTTPRequestFramer(maximumHeaderBytes: 256, maximumBodyBytes: 32)
        XCTAssertNil(try framer.append(Data("PUT /x HTTP/1.1\r\nTransfer-Encoding: Chunked\r\n\r\n5;ext=1\r\nhel".utf8)))
        XCTAssertNil(try framer.append(Data("lo\r\n1\r\n!\r\n0\r\nX-Trailer: t\r\n".utf8)))
        let frame = try XCTUnwrap(framer.append(Data("\r\n".utf8)))
        XCTAssertEqual(frame.body, Data("hello!".utf8))
    }

    func testHTTPRequestFramerRejectsAmbiguousOrOversizedChunkedBodies() {
        let cases: [(String, HTTPRequestFramingError, Int)] = [
            ("POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\nContent-Length: 0\r\n\r\n", .malformedHeaders, 32),
            ("POST / HTTP/1.1\r\nTransfer-Encoding: gzip, chunked\r\n\r\n", .malformedHeaders, 32),
            ("POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\nzz\r\n", .malformedHeaders, 32),
            ("POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabcX\r\n", .malformedHeaders, 32),
            ("POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n5\r\n", .bodyTooLarge, 4),
        ]
        for (raw, expected, maxBody) in cases {
            var framer = HTTPRequestFramer(maximumHeaderBytes: 256, maximumBodyBytes: maxBody)
            XCTAssertThrowsError(try framer.append(Data(raw.utf8)), raw) { error in
                XCTAssertEqual(error as? HTTPRequestFramingError, expected, raw)
            }
        }
    }

    func testHTTPRequestFramerRejectsOversizedHeaders() {
        var framer = HTTPRequestFramer(maximumHeaderBytes: 24, maximumBodyBytes: 32)
        XCTAssertThrowsError(
            try framer.append(Data("GET / HTTP/1.1\r\nX-Long: abcdefghijklmnop".utf8))
        ) { error in
            XCTAssertEqual(error as? HTTPRequestFramingError, .headersTooLarge)
        }
    }

    func testHTTPRequestFramerRejectsOversizedBodyBeforeBufferingIt() {
        var framer = HTTPRequestFramer(maximumHeaderBytes: 256, maximumBodyBytes: 4)
        XCTAssertThrowsError(
            try framer.append(Data("POST / HTTP/1.1\r\nContent-Length: 5\r\n\r\n".utf8))
        ) { error in
            XCTAssertEqual(error as? HTTPRequestFramingError, .bodyTooLarge)
        }
    }

    // MARK: - Crypto / CSRF

    func testConstantTimeEqualsMatchesOnlyIdenticalStrings() {
        XCTAssertTrue(WebSecurity.constantTimeEquals("abc123", "abc123"))
        XCTAssertFalse(WebSecurity.constantTimeEquals("abc123", "abc124"))
        XCTAssertFalse(WebSecurity.constantTimeEquals("abc", "abc123"))   // length differs
        XCTAssertFalse(WebSecurity.constantTimeEquals("", "x"))
        XCTAssertTrue(WebSecurity.constantTimeEquals("", ""))
    }

    func testRandomTokensAreHexAndUnique() {
        let a = WebSecurity.randomToken()
        let b = WebSecurity.randomToken()
        XCTAssertEqual(a.count, 64)                       // 32 bytes hex
        XCTAssertNotEqual(a, b)
        XCTAssertTrue(a.allSatisfy { $0.isHexDigit })
    }

    // MARK: - Cookies

    func testCookieParseExtractsSessionAmongMany() {
        let cookies = WebCookie.parse("foo=bar; sm_session=abc.def; theme=dark")
        XCTAssertEqual(cookies["sm_session"], "abc.def")
        XCTAssertEqual(cookies["foo"], "bar")
        XCTAssertNil(WebCookie.parse(nil)["sm_session"])
    }

    func testSessionCookieFlagsAreHardened() {
        let secure = WebCookie.sessionCookie(name: "sm_session", value: "v", maxAge: 60, secure: true)
        XCTAssertTrue(secure.contains("HttpOnly"))
        XCTAssertTrue(secure.contains("SameSite=Lax"))
        XCTAssertTrue(secure.contains("Secure"))
        let insecure = WebCookie.sessionCookie(name: "sm_session", value: "v", maxAge: 60, secure: false)
        XCTAssertFalse(insecure.contains("Secure"))       // only omitted for plain-http dev
        XCTAssertTrue(insecure.contains("HttpOnly"))
    }

    // MARK: - Config

    func testConfigDisabledWhenCredentialsAbsent() throws {
        let suite = UserDefaults(suiteName: "web-test-empty-\(UUID().uuidString)")!
        // Skip if the host environment happens to inject real Discord creds.
        let env = ProcessInfo.processInfo.environment
        try XCTSkipIf(env["SWIFTMINER_DISCORD_CLIENT_ID"] != nil)
        try XCTSkipIf(env["SWIFTMINER_WEB_LOCAL_PASSWORD_HASH"] != nil)
        XCTAssertNil(WebDashboardConfig.fromEnvironment(suite))
    }

    func testLocalConfigFromDefaultsNeedsNoBaseURL() {
        let suiteName = "web-test-local-\(UUID().uuidString)"
        let suite = UserDefaults(suiteName: suiteName)!
        defer { suite.removePersistentDomain(forName: suiteName) }
        let hash = WebSecurity.hashLocalPassword("localpass", iterations: 1_000)
        suite.set("operator", forKey: "webDashboardLocalUsername")
        suite.set(hash, forKey: "webDashboardLocalPasswordHash")

        let config = WebDashboardConfig.fromEnvironment(suite)

        XCTAssertEqual(config?.local?.username, "operator")
        XCTAssertEqual(config?.local?.passwordHash, hash)
        XCTAssertTrue(config?.localEnabled == true)
        XCTAssertNil(config?.baseURL)
        XCTAssertFalse(config?.anyProviderEnabled == true)
    }

    func testRedirectURIAndSecureCookiePolicy() {
        let https = WebDashboardConfig(
            baseURL: URL(string: "https://swiftminer.example.com/")!,   // trailing slash
            discord: WebProviderCredentials(clientID: "id", clientSecret: "secret"),
            twitch: nil
        )
        XCTAssertEqual(https.redirectURI, "https://swiftminer.example.com/oauth/callback")
        XCTAssertTrue(https.useSecureCookies)
        XCTAssertTrue(https.discordEnabled)
        XCTAssertFalse(https.twitchEnabled)

        let http = WebDashboardConfig(
            baseURL: URL(string: "http://127.0.0.1:8080")!,
            discord: nil,
            twitch: WebProviderCredentials(clientID: "tid", clientSecret: "tsecret")
        )
        XCTAssertEqual(http.redirectURI, "http://127.0.0.1:8080/oauth/callback")
        XCTAssertFalse(http.useSecureCookies)
        XCTAssertTrue(http.twitchEnabled)
        XCTAssertTrue(http.anyProviderEnabled)
    }

    /// A public plain-HTTP origin must never enable OAuth: the callback carries the
    /// authorization `code` and the reply sets a week-long session cookie that cannot be
    /// marked `Secure` on an http origin. Loopback and LAN hosts keep working.
    func testPublicHTTPOriginCannotEnableSignIn() {
        let publicHTTP = WebDashboardConfig(
            baseURL: URL(string: "http://swiftminer.example.com")!,
            discord: WebProviderCredentials(clientID: "id", clientSecret: "secret"),
            twitch: WebProviderCredentials(clientID: "tid", clientSecret: "tsecret"),
            swiftBotSSO: WebSwiftBotSSO(origin: "http://swiftminer.example.com", hmacSecret: "secret")
        )
        XCTAssertFalse(publicHTTP.baseURLSupportsSignIn)
        XCTAssertFalse(publicHTTP.discordEnabled)
        XCTAssertFalse(publicHTTP.twitchEnabled)
        XCTAssertFalse(publicHTTP.swiftBotSSOEnabled)
        XCTAssertFalse(publicHTTP.anyProviderEnabled)
        XCTAssertFalse(publicHTTP.useSecureCookies)

        for local in ["http://localhost:8080", "http://127.0.0.1:8080", "http://192.168.1.20:8080",
                      "http://10.0.0.5", "http://172.16.4.4", "http://swiftminer.local", "http://mac-mini"] {
            let cfg = WebDashboardConfig(
                baseURL: URL(string: local)!,
                discord: nil,
                twitch: WebProviderCredentials(clientID: "tid", clientSecret: "tsecret")
            )
            XCTAssertTrue(cfg.twitchEnabled, "\(local) is a local origin and should keep working over http")
        }

        for publicHost in ["swiftminer.example.com", "203.0.113.10", "172.32.0.1", "8.8.8.8"] {
            XCTAssertFalse(
                WebDashboardConfig.isLocalHostname(publicHost),
                "\(publicHost) must not be treated as local"
            )
        }
    }

    /// The same rule at the configuration boundary: a public http base URL is dropped
    /// entirely rather than silently enabling an insecure dashboard.
    func testFromEnvironmentDropsPublicHTTPBaseURL() throws {
        let suiteName = "com.swiftminer.tests.web.\(UUID().uuidString)"
        let suite = UserDefaults(suiteName: suiteName)!
        suite.removePersistentDomain(forName: suiteName)
        defer { suite.removePersistentDomain(forName: suiteName) }

        suite.set("http://swiftminer.example.com", forKey: "webDashboardBaseURL")
        suite.set("tid", forKey: "webDashboardTwitchClientID")
        suite.set("tsecret", forKey: "webDashboardTwitchClientSecret")
        // Local sign-in keeps the dashboard itself alive, so a nil config can't mask the result.
        suite.set("operator", forKey: "webDashboardLocalUsername")
        suite.set(WebSecurity.hashLocalPassword("pw", iterations: 1_000), forKey: "webDashboardLocalPasswordHash")

        let publicHTTP = try XCTUnwrap(WebDashboardConfig.fromEnvironment(suite))
        XCTAssertNil(publicHTTP.baseURL, "A public http:// origin must be dropped, not accepted")
        XCTAssertFalse(publicHTTP.twitchEnabled)
        XCTAssertTrue(publicHTTP.localEnabled, "Local sign-in is unaffected")

        suite.set("http://127.0.0.1:8080", forKey: "webDashboardBaseURL")
        let loopback = try XCTUnwrap(WebDashboardConfig.fromEnvironment(suite))
        XCTAssertEqual(loopback.baseURL, URL(string: "http://127.0.0.1:8080"))
        XCTAssertTrue(loopback.twitchEnabled)
    }

    func testLocalPasswordHashRoundTrips() {
        let hash = WebSecurity.hashLocalPassword("hunter2", iterations: 2_000)
        let parts = hash.split(separator: ":")
        XCTAssertEqual(parts.count, 3)               // iterations:salt:hash
        XCTAssertTrue(WebSecurity.verifyLocalPassword("hunter2", encoded: hash))
        XCTAssertFalse(WebSecurity.verifyLocalPassword("Hunter2", encoded: hash))   // wrong case
        XCTAssertFalse(WebSecurity.verifyLocalPassword("", encoded: hash))
        XCTAssertFalse(WebSecurity.verifyLocalPassword("hunter2", encoded: "garbage"))
    }

    func testPasswordVerifierRejectsOutOfRangeIterationCounts() {
        let encoded = "\(WebSecurity.maximumPasswordIterations + 1):" + String(repeating: "ab", count: 16)
            + ":" + String(repeating: "cd", count: 32)
        XCTAssertFalse(WebSecurity.verifyLocalPassword("password", encoded: encoded))
    }

    func testPasswordHashesAreSaltedAndUnique() {
        let a = WebSecurity.hashLocalPassword("same", iterations: 1_000)
        let b = WebSecurity.hashLocalPassword("same", iterations: 1_000)
        XCTAssertNotEqual(a, b)   // random salt ⇒ different encodings for same password
        XCTAssertTrue(WebSecurity.verifyLocalPassword("same", encoded: a))
        XCTAssertTrue(WebSecurity.verifyLocalPassword("same", encoded: b))
    }

    func testLocalOnlyConfigNeedsNoBaseURLAndDisablesOAuth() {
        let cfg = WebDashboardConfig(
            baseURL: nil,
            discord: WebProviderCredentials(clientID: "id", clientSecret: "s"),  // present but...
            twitch: nil,
            local: WebLocalCredentials(username: "admin", passwordHash: WebSecurity.hashLocalPassword("pw", iterations: 1_000))
        )
        XCTAssertFalse(cfg.discordEnabled)   // no baseURL ⇒ OAuth cannot be used
        XCTAssertFalse(cfg.anyProviderEnabled)
        XCTAssertTrue(cfg.localEnabled)
        XCTAssertTrue(cfg.anyEnabled)
        XCTAssertNil(cfg.redirectURI)
        XCTAssertFalse(cfg.useSecureCookies)
    }

    func testSwiftBotSSOConfigWithoutBaseURLFallsBackToOrigin() {
        let cfg = WebDashboardConfig(
            baseURL: nil,
            discord: nil,
            twitch: nil,
            swiftBotSSO: WebSwiftBotSSO(origin: "https://swiftminer.roon.nz", hmacSecret: "secret")
        )
        XCTAssertEqual(cfg.baseURL, URL(string: "https://swiftminer.roon.nz"))
        XCTAssertTrue(cfg.swiftBotSSOEnabled)
        XCTAssertTrue(cfg.anyEnabled)
        XCTAssertEqual(cfg.redirectURI, "https://swiftminer.roon.nz/oauth/callback")
        XCTAssertTrue(cfg.useSecureCookies)
    }

    func testLiveSwiftBotProviderCanDisableCachedDiscordSignIn() async throws {
        let mgr = try await openTempManager()
        let apiRoutes = DiscordAPIRoutes(
            manager: mgr,
            projectionBuilder: DiscordProjectionBuilder(manager: mgr),
            apiKey: "test-api-key"
        )
        let webRoutes = WebDashboardRoutes(
            config: WebDashboardConfig(
                baseURL: URL(string: "https://swiftminer.example.com")!,
                discord: nil,
                twitch: nil,
                swiftBotSSO: WebSwiftBotSSO(origin: "https://swiftbot.example.com", hmacSecret: "secret")
            ),
            manager: mgr,
            apiRoutes: apiRoutes,
            swiftBotSSOProvider: { nil }
        )
        let router = HTTPRouter()
        await webRoutes.configure(router)

        let response = await router.handle(HTTPRequest(
            method: "GET",
            path: WebDashboardConfig.loginPath,
            headers: ["host": "swiftminer.example.com"],
            body: Data(),
            remoteAddress: "127.0.0.1"
        ))
        let html = String(decoding: response.body, as: UTF8.self)

        XCTAssertEqual(response.statusCode, 200)
        XCTAssertFalse(html.contains("Sign in with Discord"))
    }

    func testLiveTwitchProviderCanDisableCachedTwitchSignIn() async throws {
        let mgr = try await openTempManager()
        let apiRoutes = DiscordAPIRoutes(
            manager: mgr,
            projectionBuilder: DiscordProjectionBuilder(manager: mgr),
            apiKey: "test-api-key"
        )
        // Credentials captured at start-up, but the operator has since turned
        // "Allow Twitch OAuth sign-in" off — the live provider wins.
        let webRoutes = WebDashboardRoutes(
            config: WebDashboardConfig(
                baseURL: URL(string: "https://swiftminer.example.com")!,
                discord: nil,
                twitch: WebProviderCredentials(clientID: "client", clientSecret: "secret")
            ),
            manager: mgr,
            apiRoutes: apiRoutes,
            twitchCredentialsProvider: { nil }
        )
        let router = HTTPRouter()
        await webRoutes.configure(router)

        let publicHeaders = ["host": "swiftminer.example.com"]
        let login = await router.handle(HTTPRequest(
            method: "GET",
            path: WebDashboardConfig.loginPath,
            headers: publicHeaders,
            body: Data(),
            remoteAddress: "127.0.0.1"
        ))
        let html = String(decoding: login.body, as: UTF8.self)
        XCTAssertEqual(login.statusCode, 200)
        XCTAssertFalse(html.contains("Sign in with Twitch"))

        // A bookmarked/hand-typed start URL must be refused too.
        let start = await router.handle(HTTPRequest(
            method: "GET",
            path: "/login/twitch",
            headers: publicHeaders,
            body: Data(),
            remoteAddress: "127.0.0.1"
        ))
        XCTAssertEqual(start.statusCode, 404)
    }

    func testTwitchSignInStillOfferedWithoutALiveProvider() async throws {
        let mgr = try await openTempManager()
        let apiRoutes = DiscordAPIRoutes(
            manager: mgr,
            projectionBuilder: DiscordProjectionBuilder(manager: mgr),
            apiKey: "test-api-key"
        )
        let webRoutes = WebDashboardRoutes(
            config: WebDashboardConfig(
                baseURL: URL(string: "https://swiftminer.example.com")!,
                discord: nil,
                twitch: WebProviderCredentials(clientID: "client", clientSecret: "secret")
            ),
            manager: mgr,
            apiRoutes: apiRoutes
        )
        let router = HTTPRouter()
        await webRoutes.configure(router)

        let login = await router.handle(HTTPRequest(
            method: "GET",
            path: WebDashboardConfig.loginPath,
            headers: ["host": "swiftminer.example.com"],
            body: Data(),
            remoteAddress: "127.0.0.1"
        ))
        let html = String(decoding: login.body, as: UTF8.self)
        XCTAssertEqual(login.statusCode, 200)
        XCTAssertTrue(html.contains("Sign in with Twitch"))
    }

    func testRootIsNeverAPublicPrefix() {
        // hasPrefix("/") matches everything — the root must only ever be an
        // *exact* public path, never a prefix, or the Bot-key API would leak.
        XCTAssertFalse(WebDashboardConfig.publicPrefixes.contains("/"))
        XCTAssertTrue(WebDashboardConfig.publicExactPaths.contains("/"))
    }

    func testPublicPathsAreSegmentScoped() {
        let prefixes = WebDashboardConfig.publicPrefixes
        let exact = WebDashboardConfig.publicExactPaths

        XCTAssertTrue(HTTPAPIServer.isPublicPath("/", prefixes: prefixes, exactPaths: exact))
        XCTAssertTrue(HTTPAPIServer.isPublicPath("/invite", prefixes: prefixes, exactPaths: exact))
        XCTAssertFalse(HTTPAPIServer.isPublicPath("/invite/other", prefixes: prefixes, exactPaths: exact))
        XCTAssertTrue(HTTPAPIServer.isPublicPath("/me/session", prefixes: prefixes, exactPaths: exact))
        XCTAssertTrue(HTTPAPIServer.isPublicPath("/app/app.js", prefixes: prefixes, exactPaths: exact))
        XCTAssertTrue(HTTPAPIServer.isPublicPath("/health", prefixes: prefixes, exactPaths: exact))

        XCTAssertFalse(HTTPAPIServer.isPublicPath("/meevil", prefixes: prefixes, exactPaths: exact))
        XCTAssertFalse(HTTPAPIServer.isPublicPath("/application", prefixes: prefixes, exactPaths: exact))
        XCTAssertFalse(HTTPAPIServer.isPublicPath("/healthz", prefixes: prefixes, exactPaths: exact))
        XCTAssertFalse(HTTPAPIServer.isPublicPath("/api/users", prefixes: prefixes, exactPaths: exact))
    }

    func testDashboardScriptIsScopedAndAllowedByCSP() {
        XCTAssertTrue(WebDashboardAssets.appJS.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("(() => {"))
        let response = HTTPResponse.html(WebDashboardAssets.appHTML)
        let csp = response.headers["Content-Security-Policy"] ?? ""
        XCTAssertTrue(csp.contains("script-src 'self'"))
        XCTAssertTrue(csp.contains("frame-ancestors 'none'"))
        XCTAssertTrue(csp.contains("base-uri 'none'"))
        XCTAssertEqual(response.headers["X-Frame-Options"], "DENY")
    }

    func testDashboardWaitsForSessionWithoutSimulatedProgressOrAutoScrolling() {
        let html = WebDashboardAssets.appHTML
        XCTAssertTrue(html.contains("Loading dashboard…"))
        XCTAssertTrue(html.contains("prefers-reduced-motion"))
        XCTAssertFalse(html.contains("Warming up SwiftMiner"))
        XCTAssertFalse(html.contains("loading-meter"))
        let script = WebDashboardAssets.appJS
        XCTAssertFalse(script.contains("startLoadingCopy"))
        XCTAssertTrue(script.contains("let ROUTE ="))
        XCTAssertFalse(script.contains("behavior: 'smooth'"))
        XCTAssertTrue(html.contains("height: 100dvh"))
        XCTAssertTrue(html.contains("scrollbar-gutter: stable"))
    }

    func testLoadingAnimationDoesNotHoldTheDashboard() {
        let html = WebDashboardAssets.appHTML
        XCTAssertTrue(html.contains("--strike: 2s"))
        XCTAssertTrue(html.contains("loading-appear .14s ease-out var(--reveal) backwards"))
        XCTAssertFalse(html.contains("skipintro"))
        XCTAssertFalse(WebDashboardAssets.appJS.contains("finishIntro"))
        XCTAssertFalse(WebDashboardAssets.appJS.contains("swiftminer.introSeen"))
    }

    func testDashboardServesTheLoadingArtworkWithReducedMotionSupport() async throws {
        let manager = try await openTempManager()
        let router = try await configuredWebRouter(manager: manager)
        let html = WebDashboardAssets.appHTML
        XCTAssertTrue(html.contains(#"class="loading-scene" aria-hidden="true""#))
        XCTAssertTrue(html.contains("@media (prefers-reduced-motion: no-preference)"))
        for path in ["/app/loading-pickaxe.webp", "/app/loading-gem.webp"] {
            XCTAssertTrue(html.contains(path + "?v="))
            let response = await router.handle(HTTPRequest(method: "GET", path: path,
                headers: ["host": "swiftminer.example.com"], body: Data()))
            XCTAssertEqual(response.statusCode, 200)
            XCTAssertEqual(response.headers["Content-Type"], "image/webp")
            XCTAssertEqual(String(decoding: response.body.dropFirst(8).prefix(4), as: UTF8.self), "WEBP")
        }
    }

    func testDashboardSeparatesSubscriptionRequiredCampaignsFromUpNext() {
        XCTAssertTrue(WebDashboardAssets.appJS.contains("(p.campaigns || []).filter(c => !c.requiresSubscription)"))
        XCTAssertTrue(WebDashboardAssets.appJS.contains("(p.campaigns || []).filter(c => c.requiresSubscription)"))
        XCTAssertTrue(WebDashboardAssets.appJS.contains("Paid Twitch sub required"))
        // Sub-gated campaigns are their own exception card and never leak into
        // the Up Next decision; the render order is asserted alongside the other
        // exceptions in testActionableExceptionsRemainAvailableBelowDashboard.
        XCTAssertTrue(WebDashboardAssets.appJS.contains("<div class=\"dashboard-grid\">${prioritiesCard(p)}"))
    }

    /// Priorities are one switch: follow the shared list, or mine anything.
    func testPrioritiesAreASingleSharedSwitch() {
        let js = WebDashboardAssets.appJS
        let css = WebDashboardAssets.appHTML
        XCTAssertTrue(js.contains("Follow shared priorities"))
        XCTAssertTrue(js.contains("id=\"followsharedpriorities\" type=\"button\" role=\"switch\" aria-checked=\"${following}\""))
        XCTAssertTrue(js.contains("priority_source:follow ? 'global' : 'personal'"))
        XCTAssertTrue(css.contains(".priority-switch[aria-checked=\"true\"]"))
        // The retired three-way picker, Hybrid and personal list editing are gone.
        XCTAssertFalse(js.contains("prioritysourcemenu"))
        XCTAssertFalse(js.contains("name: 'Hybrid'"))
        XCTAssertFalse(js.contains("Hybrid Priorities"))
        XCTAssertFalse(js.contains("id=\"openaddgame\""))
        XCTAssertFalse(js.contains("function movePersonal("))
        XCTAssertTrue(js.contains("View all priorities →"))
    }

    /// Shared priorities are attributed to the person who set them. "Operator"
    /// is internal vocabulary and must not reach a reader.
    func testSharedPrioritiesAreAttributedToAPersonNotAnOperator() {
        let js = WebDashboardAssets.appJS
        XCTAssertTrue(js.contains("function sharedPriorityHandle(p)"))
        XCTAssertTrue(js.contains("p.sharedPriorityOwner"))
        XCTAssertTrue(js.contains("`Set by ${handle}`"))
        // No name to use is not a reason to print a bare "@".
        XCTAssertTrue(js.contains("'Using shared priorities'"))
        XCTAssertFalse(js.contains("Managed by your operator"))
        XCTAssertFalse(js.contains("operator’s shared"))
        XCTAssertFalse(js.contains("Based on what"))
    }

    /// Identity resolution lives in one place: Discord first, Twitch second,
    /// and nothing at all rather than an empty handle.
    func testPriorityOwnerResolutionPrefersDiscordThenTwitch() {
        typealias Owner = DiscordUserProjection.PriorityOwner
        XCTAssertEqual(
            Owner.resolve(discordUsername: "jonwatso", discordDisplayName: "John", twitchUsername: "jonwatso_tv"),
            Owner(handle: "jonwatso", source: .discord)
        )
        XCTAssertEqual(
            Owner.resolve(discordDisplayName: "John", twitchUsername: "jonwatso_tv"),
            Owner(handle: "John", source: .discord)
        )
        XCTAssertEqual(
            Owner.resolve(twitchUsername: "jonwatso_tv"),
            Owner(handle: "jonwatso_tv", source: .twitch)
        )
        // A leading @ from either service is not doubled up by the client.
        XCTAssertEqual(Owner.resolve(discordUsername: "@jonwatso")?.handle, "jonwatso")
        XCTAssertNil(Owner.resolve(discordUsername: "  ", twitchUsername: ""))
        XCTAssertNil(Owner.resolve())
    }

    /// The switch's two positions read the same on both surfaces.
    @MainActor
    func testPrioritySourceNamesMatchTheSwitch() {
        XCTAssertEqual(Settings.AccountPrioritySource.global.displayName, "Shared")
        XCTAssertEqual(Settings.AccountPrioritySource.personal.displayName, "Off")
        // Retired Hybrid still decodes, as following the shared list.
        XCTAssertEqual(Settings.AccountPrioritySource(rawValue: "globalAndPersonal")?.normalized, .global)
        let js = WebDashboardAssets.appJS
        XCTAssertTrue(js.contains("return source === 'personal' ? 'personal' : 'global';"))
    }

    /// With shared priorities off, the card shows what this miner has actually
    /// earned from: its current game, then its own claim history, deduplicated.
    func testPrioritiesOffShowsGamesThisMinerHasMined() throws {
        let script = WebDashboardAssets.appJS
        let start = try XCTUnwrap(script.range(of: "function minedGames(p)"))
        let end = try XCTUnwrap(script.range(of: "function minedGamesPreview(p)"))
        let context = JSContext()!
        context.evaluateScript(String(script[start.lowerBound..<end.lowerBound]))
        let result = context.evaluateScript("""
            JSON.stringify(minedGames({
              activeCampaign: { game: 'THE FINALS', boxArtURL: 'https://cdn.example/finals.jpg' },
              recentCompletedCampaigns: [
                { game: 'ARC Raiders', boxArtURL: 'http://insecure.example/arc.jpg' },
                { game: 'the finals', boxArtURL: 'https://cdn.example/other.jpg' },
                { game: 'Halo Infinite', boxArtURL: 'https://cdn.example/halo.jpg' }
              ]
            }))
            """)?.toString()
        XCTAssertNil(context.exception)
        XCTAssertEqual(result, #"[{"name":"THE FINALS","art":"https://cdn.example/finals.jpg"},{"name":"ARC Raiders","art":""},{"name":"Halo Infinite","art":"https://cdn.example/halo.jpg"}]"#)
        XCTAssertTrue(script.contains("if (prioritySourceOf(p) !== 'global') return minedGamesPreview(p);"))
        XCTAssertTrue(script.contains("Nothing mined yet. This miner will pick up any available campaign."))
    }

    /// Completed drops default to the games the miner is prioritising, with a
    /// chooser for everything; the choice is per browser and survives no storage.
    func testCompletedDropsFilterDefaultsToPriorities() {
        let js = WebDashboardAssets.appJS
        XCTAssertTrue(js.contains("let completedDropsFilter = readCompletedDropsFilter();"))
        XCTAssertTrue(js.contains("=== 'all' ? 'all' : 'priorities'"))
        // Filters against the same effective list the Priorities card previews.
        XCTAssertTrue(js.contains("const priorities = priorityPreviewGames(p);"))
        // The chooser stays when priorities are off, so the card doesn't jump;
        // its Priorities option is just disabled.
        XCTAssertTrue(js.contains("if (!priorities.length) return { rows: all, filterable: true, prioritiesOnly: false, prioritiesDisabled: true };"))
        XCTAssertTrue(js.contains("disabled title=\"Shared priorities are off\""))
        // Wildcard entries cover a whole franchise, so rows match by rule, not exact name.
        XCTAssertTrue(js.contains("priorityRuleIndex(p, priorities, c.game) >= 0"))
        XCTAssertTrue(js.contains("data-completed-filter=\"${value}\" aria-pressed=\"${chosen}\""))
        XCTAssertTrue(js.contains("${option('priorities', 'Priorities')}${option('all', 'All games')}"))
        XCTAssertTrue(js.contains("No priority games completed yet."))
        // Both the card and the dedicated history page honour the choice.
        XCTAssertEqual(js.components(separatedBy: "${view.filterable ? completedDropsChooser(view) : ''}").count - 1, 2)
    }

    /// Exclusions are summarised, never ranked — they have no order.
    func testExclusionsAreSummarisedNotRanked() {
        let js = WebDashboardAssets.appJS
        XCTAssertTrue(js.contains("games.length} ${games.length === 1 ? 'game' : 'games'} excluded"))
        XCTAssertTrue(js.contains("No games excluded for this miner."))
        XCTAssertTrue(js.contains("id=\"manageexclusions\""))
    }

    /// The portrait preview stays bounded over the effective priority list.
    func testPriorityPreviewSummarisesTheEffectiveList() {
        let js = WebDashboardAssets.appJS
        XCTAssertTrue(js.contains("function priorityPreviewGames(p)"))
        XCTAssertTrue(js.contains("return prioritySourceOf(p) === 'global' ? globalPriorityGames(p) : [];"))
        XCTAssertTrue(js.contains("games.slice(0, PRIORITY_PREVIEW_LIMIT).map"))
        XCTAssertTrue(js.contains("const PRIORITY_PREVIEW_LIMIT = 4;"))
        XCTAssertTrue(WebDashboardAssets.appHTML.contains("aspect-ratio: 3 / 4; object-fit: contain"))
        // No resize handling: the strip must not re-render the card.
        XCTAssertFalse(js.contains("addEventListener('resize'"))
        XCTAssertTrue(js.contains("priority-art-more"))
        // The count and the attribution sit under the artwork, not beside it.
        XCTAssertTrue(js.contains("class=\"priority-preview-meta\""))
    }

    func testIdleDashboardUsesUpToDateStateInsteadOfAnEmptyProgressBar() {
        XCTAssertTrue(WebDashboardAssets.appJS.contains("class=\"up-to-date-state\""))
        XCTAssertTrue(WebDashboardAssets.appJS.contains("Up to Date"))
        // The status card carries progress only when there is a campaign in
        // progress, so an idle miner never gets an empty bar under its headline.
        XCTAssertTrue(WebDashboardAssets.appJS.contains("Nothing waiting to be mined"))
        XCTAssertFalse(WebDashboardAssets.appJS.contains("Idle - no campaigns"))
        // Idle is a slim strip: headline, one line of detail, and Refresh.
        XCTAssertTrue(WebDashboardAssets.appJS.contains("card status-card status-strip"))
        XCTAssertTrue(WebDashboardAssets.appJS.contains("detail.push('Checked ' + checked)"))
    }

    /// The account and status share a header, while removal lives in the menu.
    func testMinerDetailFollowsTheStatusFirstHierarchy() {
        let js = WebDashboardAssets.appJS
        XCTAssertTrue(js.contains("class=\"account-status-header\""))
        XCTAssertTrue(js.contains("insertAdjacentHTML('beforeend', accountRemovalMenuItem(p))"))
        XCTAssertTrue(js.contains("<h3>Recent drops</h3>"))
        // One consolidated Priorities card, not a global card plus a personal card.
        XCTAssertTrue(js.contains("function prioritiesCard(p)"))
        XCTAssertFalse(js.contains("function globalCard(p)"))
        XCTAssertFalse(js.contains("function progressCard(p)"))
        // The mode is read off the segmented control, not repeated as a badge.
        XCTAssertFalse(js.contains("mode-badge"))
    }

    /// Status and Up Next are one adaptive card: mining, a named next campaign,
    /// a miner-level problem and idle are shapes of the same surface, never two
    /// cards saying the same thing twice.
    func testMinerStateIsASingleAdaptiveCard() {
        let js = WebDashboardAssets.appJS
        XCTAssertTrue(js.contains("function minerStateCard(p)"))
        XCTAssertFalse(js.contains("function statusCard(p)"))
        XCTAssertFalse(js.contains("function upNextCard(p)"))
        // The four shapes.
        XCTAssertTrue(js.contains("Currently mining"))
        XCTAssertTrue(js.contains("Up next"))
        XCTAssertTrue(js.contains("Nothing waiting to be mined"))
        XCTAssertTrue(js.contains("Checked ' + checked"))
        // Idle says it once: no second heading under the green card.
        XCTAssertFalse(js.contains("Nothing waiting</div>"))
        // Problem states never promise a next campaign.
        XCTAssertTrue(js.contains("cfg.kind === 'blocked' || cfg.kind === 'notConfigured'"))
    }

    /// Up Next must describe a decision the projection can actually support: a
    /// campaign is named only when it is eligible now and the priority list
    /// ranks it.
    func testUpNextOnlyNamesACampaignItCanRank() {
        let js = WebDashboardAssets.appJS
        XCTAssertTrue(js.contains("function upNextDecision(p)"))
        XCTAssertTrue(js.contains("if (!best) return { kind: 'unranked', count: eligible.length };"))
        XCTAssertTrue(js.contains("Nothing waiting"))
        XCTAssertTrue(js.contains("Next eligible campaign · ${esc(upNextReason(p, c.game))}"))
        XCTAssertTrue(js.contains("return 'Shared priority';"))
        XCTAssertTrue(js.contains("return 'Your priority';"))
        // A stopped miner is about to pick nothing, and a game the projection is
        // already raising an issue for cannot honestly be called next.
        XCTAssertTrue(js.contains("if (p.diagnostics && p.diagnostics.isRunning === false) return { kind: 'stopped' };"))
        XCTAssertTrue(js.contains("excluded.has(game) || blocked.has(game)"))
    }

    func testUpNextUsesSelectedMinersWatchableDropsAndSkipsFinishedRewards() throws {
        let context = try XCTUnwrap(JSContext())
        let script = WebDashboardAssets.appJS
        let start = try XCTUnwrap(script.range(of: "function upNextDecision(p)"))
        let end = try XCTUnwrap(script.range(of: "function campaignsModal(p)"))
        context.evaluateScript(String(script[start.lowerBound..<end.lowerBound]))
        let helpers = try XCTUnwrap(script.range(of: "function esc(s)"))
        let afterCard = try XCTUnwrap(script.range(of: "function allowedProfileImageURL("))
        context.evaluateScript(String(script[helpers.lowerBound..<afterCard.lowerBound]))
        context.evaluateScript("""
        function priorityRuleIndex(p, rules, game) { return rules.indexOf(game); }
        function prioritySourceOf() { return 'global'; }
        const arc = {game:'ARC Raiders', campaignId:'arc', status:'available', dropCount:3,
                     claimedDrops:1, subscriptionRequiredDropCount:1, earnableDropIDs:['watch']};
        const next = {game:'THE FINALS', campaignId:'next', status:'available', earnableDropIDs:['other']};
        const CAMPAIGNS = [arc];
        const miner = {state:'idle', priorityGames:['ARC Raiders','THE FINALS'], campaigns:[arc]};
        const done = {...miner, campaigns:[{...arc, requiresSubscription:true, earnableDropIDs:[]}]};
        const pending = {...miner, campaigns:[{...arc, earnableDropIDs:[]}]};
        const fresh = {...miner, campaigns:[arc,next], recentCompletedCampaigns:[
            {campaignId:'arc', rewards:[{id:'watch',isClaimed:true}, {id:'paid',requiresSubscription:true}]}
        ]};
        """)
        let idleCard = try XCTUnwrap(context.evaluateScript("minerStateCard(done)")?.toString())
        XCTAssertTrue(idleCard.contains("Up to Date"))
        XCTAssertFalse(idleCard.contains("Up next"))
        XCTAssertFalse(idleCard.contains("ARC Raiders"))
        XCTAssertEqual(context.evaluateScript("upNextDecision(done).kind")?.toString(), "none")
        XCTAssertEqual(context.evaluateScript("upNextDecision(pending).kind")?.toString(), "none")
        XCTAssertEqual(context.evaluateScript("upNextDecision(fresh).campaign.game")?.toString(), "THE FINALS")
        XCTAssertEqual(context.evaluateScript("upNextDecision({...done, priorityGames:[]}).kind")?.toString(), "none")
        XCTAssertEqual(context.evaluateScript("upNextDecision(miner).campaign.game")?.toString(), "ARC Raiders")
        XCTAssertNil(context.exception)
    }

    /// The Up Next action is labelled for where it actually lands: the campaign
    /// list opened on the named campaign, or the whole list when none is named.
    func testUpNextActionLabelFollowsItsDestination() {
        let js = WebDashboardAssets.appJS
        XCTAssertTrue(js.contains("View campaign →"))
        XCTAssertTrue(js.contains("View all campaigns →"))
        XCTAssertTrue(js.contains("data-focus-campaign="))
        XCTAssertTrue(js.contains("campaignsModalFocusId = open.dataset.focusCampaign || null;"))
    }

    /// A stalled miner surfaces issues above the normal dashboard. Other exceptions follow it.
    func testActionableExceptionsRemainAvailableBelowDashboard() {
        let js = WebDashboardAssets.appJS
        XCTAssertTrue(js.contains("${stalled ? issuesCard(p) : ''}<div class=\"dashboard-grid\">"))
        XCTAssertTrue(js.contains("${dropsCard(p)}</div>${stalled ? '' : issuesCard(p)}${subscriptionRequiredCard(p)}"))
        XCTAssertTrue(js.contains("section-card exception-card\" id=\"route-issues\""))
        XCTAssertTrue(js.contains("section-card exception-card\" id=\"route-subscription\""))
        // Both return early when there is nothing to report, so no empty space
        // is reserved for them.
        XCTAssertTrue(js.contains("if (!issues.length) return '';"))
        XCTAssertTrue(js.contains("if (!campaigns.length) return '';"))
    }

    /// Account-link warnings are a compact banner directly under the miner
    /// header, not a card at the bottom, and leave no gap when there are none.
    func testLinkWarningsAreACompactBannerUnderTheHeader() {
        let js = WebDashboardAssets.appJS
        let html = WebDashboardAssets.appHTML
        XCTAssertTrue(js.contains("<div id=\"linkwarnings\" class=\"link-warnings-slot\""))
        let header = try? XCTUnwrap(js.range(of: "<div id=\"linkwarnings\""))
        let grid = try? XCTUnwrap(js.range(of: "<div class=\"dashboard-grid\">${prioritiesCard(p)}"))
        if let header, let grid { XCTAssertLessThan(header.lowerBound, grid.lowerBound, "Banner sits above Priorities") }
        XCTAssertTrue(html.contains(".link-warnings-slot:empty { display: none; }"))
        XCTAssertTrue(js.contains("if (!warnings.length) return '';"))
        // Link issues are the banner's job, not the Needs attention card's.
        XCTAssertTrue(js.contains("!(String(is.action || '').includes('link_account') && is.game)"))
        for kind in ["remindLater", "campaign", "game"] {
            XCTAssertTrue(js.contains("data-link-suppress=\"\(kind)\""), kind)
        }
        for icon in ["lucide-triangle-alert", "lucide-arrow-up-right", "lucide-ellipsis", "lucide-clock", "lucide-calendar-x", "lucide-bell-off", "lucide-bell-ring"] {
            XCTAssertTrue(js.contains(icon), icon)
        }
        XCTAssertTrue(js.contains("<button class=\"toast-undo\" type=\"button\">Undo</button>"))
        XCTAssertTrue(js.contains("id=\"suppressedreminders\""))
    }

    /// The footer reports whatever version is actually serving the page, and
    /// omits it rather than inventing one when there is no bundle to read.
    func testFooterUsesTheRunningVersionAndRealDestinations() {
        XCTAssertTrue(WebDashboardAssets.appHTML.contains("class=\"portal-footer\""))
        XCTAssertTrue(WebDashboardAssets.appHTML.contains("https://swiftminer.app/help/"))
        XCTAssertTrue(WebDashboardAssets.appHTML.contains("https://swiftminer.app/help/security-privacy/"))
        XCTAssertTrue(WebDashboardAssets.appJS.contains("SESSION.app_version"))
        XCTAssertTrue(WebDashboardAssets.appJS.contains("new Date().getFullYear()"))
        XCTAssertFalse(WebDashboardAssets.appHTML.contains("v1.0.0"))
    }

    func testDashboardShowsArtworkPreviewForGlobalPriorities() {
        XCTAssertTrue(WebDashboardAssets.appJS.contains("function globalPriorityGames(p)"))
        XCTAssertTrue(WebDashboardAssets.appJS.contains("function priorityArtworkURL(p, game)"))
        XCTAssertTrue(WebDashboardAssets.appJS.contains("priorityGameArtwork"))
        XCTAssertTrue(WebDashboardAssets.appJS.contains("global-priority-artwork"))
        XCTAssertTrue(WebDashboardAssets.appJS.contains("View all priorities"))
        XCTAssertTrue(WebDashboardAssets.appJS.contains("function globalPrioritiesModal(p)"))
        XCTAssertTrue(WebDashboardAssets.appJS.contains("aria-modal=\"true\""))
    }

    func testDashboardElevatesTwitchIdentityAndGroupsCompletedDrops() {
        XCTAssertTrue(WebDashboardAssets.appJS.contains("function minerIdentity(p)"))
        XCTAssertTrue(WebDashboardAssets.appJS.contains("class=\"miner-avatar\""))
        XCTAssertTrue(WebDashboardAssets.appJS.contains("Completed Drops"))
        XCTAssertTrue(WebDashboardAssets.appJS.contains("class=\"miner-identity-copy\""))
        XCTAssertTrue(WebDashboardAssets.appJS.contains("dropsThisWeek === 1 ? 'drop' : 'drops'"))
        // The count says what it counts.
        XCTAssertTrue(WebDashboardAssets.appJS.contains("${dropsThisWeek} ${dropsThisWeek === 1 ? 'drop' : 'drops'} · Last 7 days"))
        XCTAssertFalse(WebDashboardAssets.appJS.contains("Drops Claimed This Week"))
    }

    func testOperatorOverviewHonoursAnExplicitDiscordPicturePreference() {
        XCTAssertTrue(WebDashboardAssets.appJS.contains("operator-miner-avatar"))
        XCTAssertTrue(WebDashboardAssets.appJS.contains("referrerpolicy=\"no-referrer\""))
        XCTAssertTrue(WebDashboardAssets.appJS.contains("function customProfileImageURL(...urls)"))
        XCTAssertTrue(WebDashboardAssets.appJS.contains("function secureProfileImageURL(url)"))
        XCTAssertTrue(WebDashboardAssets.appJS.contains("discordapp.com/embed/avatars/"))
        XCTAssertTrue(WebDashboardAssets.appJS.contains("customProfileImageURL(acc.profileImageURL, acc.discordProfileImageURL)"))
        XCTAssertTrue(WebDashboardAssets.appJS.contains("secureProfileImageURL(acc.discordProfileImageURL) || customProfileImageURL(acc.profileImageURL)"))
        XCTAssertFalse(WebDashboardAssets.appJS.contains("${esc(cfg.headline)}${watchingHTML}"))
    }

    func testOperatorDetailOffersAllMinersFromTheAccountMenu() {
        let context = JSContext()!
        let script = WebDashboardAssets.appJS
        let start = script.range(of: "function operatorBackMenuItem(p)")!
        let end = script.range(of: "function accountRemovalMenuItem(p)")!
        context.evaluateScript("var OPERATOR_MINERS = []; var SESSION = {provider:'discord'};")
        context.evaluateScript(String(script[start.lowerBound..<end.lowerBound]))
        XCTAssertEqual(context.evaluateScript("operatorBackMenuItem({})")?.toString(), "", "Members have no fleet to return to")
        context.evaluateScript("OPERATOR_MINERS = [{}];")
        let item = context.evaluateScript("operatorBackMenuItem({})")?.toString() ?? ""
        XCTAssertTrue(item.contains("id=\"backoverview\""))
        XCTAssertTrue(item.contains("account-menu-item"))
        XCTAssertTrue(item.contains("role=\"menuitem\""))
        XCTAssertTrue(item.contains("<span>All miners</span>"))
        XCTAssertTrue(item.contains("lucide-layout-grid"), "All miners uses the pinned Lucide grid icon")
        XCTAssertTrue(item.contains("@license lucide-static v0.460.0 - ISC"))
        XCTAssertNil(context.exception)
        // Lives in the menu, not the header; Completed Drops keeps its own back link.
        XCTAssertFalse(script.contains("class=\"detail-back\" id=\"backoverview\""))
        XCTAssertTrue(script.contains("insertAdjacentHTML('afterbegin', operatorBackMenuItem(p))"))
        // Notification settings live on the header bell, not in this menu.
        XCTAssertFalse(script.contains("notificationSettingsMenuItem"))
        XCTAssertTrue(script.contains("insertAdjacentHTML('beforeend', accountRemovalMenuItem(p))"))
        XCTAssertTrue(script.contains("id=\"backdashboard\""))
        XCTAssertTrue(script.contains("for (const id of ['removeaccount', 'backoverview'])"))
    }

    func testAccountMenuUsesLucideAccountAndNotificationSettingsIcons() {
        let html = WebDashboardAssets.appHTML
        XCTAssertTrue(html.contains("class=\"lucide lucide-circle-user account-menu-icon\""))
        XCTAssertTrue(html.contains("lucide-circle-user"))
        XCTAssertTrue(html.contains("<circle cx=\"12\" cy=\"12\" r=\"10\" />"))
        XCTAssertTrue(html.contains("lucide-chevron-down"))
        XCTAssertTrue(html.contains("lucide-log-out"))
        XCTAssertFalse(html.contains("accountmenuavatar"))
        // A bell beside the account menu makes the settings findable.
        XCTAssertTrue(html.contains("id=\"notificationsbtn\""))
        XCTAssertTrue(html.contains("lucide-bell account-menu-icon"))
        XCTAssertTrue(html.contains("aria-label=\"Notification settings\" title=\"Notification settings\" hidden"))
        XCTAssertTrue(html.contains(".header-icon-btn[hidden] { display: none; }"))
        XCTAssertTrue(WebDashboardAssets.appJS.contains("notificationsButton.addEventListener('click', openNotificationSettingsModal)"))
        XCTAssertTrue(html.contains("aria-label=\"Account menu\""))
        XCTAssertTrue(html.contains("class=\"account-menu-pop\""))
        let js = WebDashboardAssets.appJS
        XCTAssertFalse(js.contains("id=\"notificationsettingsmenuitem\""), "One way in: the header bell")
        XCTAssertTrue(js.contains("openNotificationSettingsModal"))
        XCTAssertTrue(html.contains("background: #211b35"))
        XCTAssertTrue(js.contains("document.addEventListener('pointerdown', onPointerDown, true)"))
        XCTAssertTrue(js.contains("event.key !== 'Escape'"))
        XCTAssertTrue(WebDashboardAssets.appHTML.contains("@keyframes account-menu-in"))
        XCTAssertTrue(WebDashboardAssets.appHTML.contains("@media (prefers-reduced-motion: reduce) { .account-menu-pop { animation: none; } }"))
    }

    func testDisconnectTwitchMenuItemHonoursExistingPermission() throws {
        let context = try XCTUnwrap(JSContext())
        let script = WebDashboardAssets.appJS
        let start = try XCTUnwrap(script.range(of: "function accountRemovalMenuItem(p)"))
        let end = try XCTUnwrap(script.range(of: "function accountRemovalUsesLegacyAndroidSignIn()"))
        context.evaluateScript("var SESSION = {provider:'discord'}; function esc(s) { return String(s || ''); }")
        context.evaluateScript(String(script[start.lowerBound..<end.lowerBound]))

        let allowed = context.evaluateScript("accountRemovalMenuItem({account:{twitchAccountId:'twitch-123'}})")?.toString() ?? ""
        XCTAssertTrue(allowed.contains("id=\"removeaccount\""))
        XCTAssertTrue(allowed.contains("account-menu-remove"))
        XCTAssertTrue(allowed.contains("<span>Disconnect Twitch…</span>"))
        XCTAssertTrue(allowed.contains("lucide-unlink"), "Disconnect Twitch uses the pinned Lucide unlink icon")

        context.evaluateScript("SESSION = {provider:'local', allows_operator_account_removal:false}")
        XCTAssertEqual(context.evaluateScript("accountRemovalMenuItem({account:{twitchAccountId:'twitch-123'}})")?.toString(), "")
        context.evaluateScript("SESSION = {provider:'local', allows_operator_account_removal:true}")
        XCTAssertTrue((context.evaluateScript("accountRemovalMenuItem({account:{twitchAccountId:'twitch-123'}})")?.toString() ?? "").contains("removeaccount"))
        XCTAssertNil(context.exception)
        XCTAssertTrue(WebDashboardAssets.appHTML.contains(".account-menu-remove { margin-top: 4px"))
        XCTAssertTrue(WebDashboardAssets.appHTML.contains(".account-menu-item.account-remove { color:"))
    }


    func testLocalLoginPageShowsOnlyUsernamePasswordForm() async throws {
        let mgr = try await openTempManager()
        let router = try await configuredWebRouter(manager: mgr)

        let response = await router.handle(HTTPRequest(
            method: "GET",
            path: "/login",
            headers: ["host": "localhost:8080"],
            body: Data(),
            remoteAddress: "127.0.0.1"
        ))

        XCTAssertEqual(response.statusCode, 200)
        let html = String(decoding: response.body, as: UTF8.self)
        XCTAssertTrue(html.contains("name=\"username\""))
        XCTAssertTrue(html.contains("name=\"password\""))
        XCTAssertTrue(html.contains("Sign in locally"))
        XCTAssertFalse(html.contains("Sign in with Twitch"))
        XCTAssertFalse(html.contains("Sign in with Discord"))
    }

    func testLANLoginPageShowsLocalUsernamePasswordForm() async throws {
        let mgr = try await openTempManager()
        let router = try await configuredWebRouter(manager: mgr)

        let response = await router.handle(HTTPRequest(
            method: "GET",
            path: "/login",
            headers: ["host": "192.168.1.50:8080"],
            body: Data(),
            remoteAddress: "127.0.0.1"
        ))

        XCTAssertEqual(response.statusCode, 200)
        let html = String(decoding: response.body, as: UTF8.self)
        XCTAssertTrue(html.contains("name=\"username\""))
        XCTAssertTrue(html.contains("name=\"password\""))
        XCTAssertTrue(html.contains("Sign in locally"))
        XCTAssertTrue(html.contains("Sign in locally with your host account"))
        XCTAssertFalse(html.contains("Sign in with Twitch"))
        XCTAssertFalse(html.contains("Sign in with Discord"))
    }

    func testLANProviderLoginIsRejected() async throws {
        let mgr = try await openTempManager()
        let router = try await configuredWebRouter(manager: mgr)

        let response = await router.handle(HTTPRequest(
            method: "GET",
            path: "/login/twitch",
            headers: ["host": "192.168.1.50:8080"],
            body: Data(),
            remoteAddress: "127.0.0.1"
        ))

        XCTAssertEqual(response.statusCode, 403)
        XCTAssertNil(response.headers["Location"])
    }

    func testPublicLoginPageKeepsOAuthAndHidesLocalForm() async throws {
        let mgr = try await openTempManager()
        let router = try await configuredWebRouter(manager: mgr)

        let response = await router.handle(HTTPRequest(
            method: "GET",
            path: "/login",
            headers: ["host": "swiftminer.example.com"],
            body: Data(),
            remoteAddress: "127.0.0.1"
        ))

        XCTAssertEqual(response.statusCode, 200)
        let html = String(decoding: response.body, as: UTF8.self)
        XCTAssertTrue(html.contains("Sign in with Twitch"))
        XCTAssertTrue(html.contains("Sign in with Discord"))
        XCTAssertFalse(html.contains("name=\"username\""))
        XCTAssertFalse(html.contains("Sign in locally"))
    }

    func testLoginPageUsesDynamicMobileViewport() {
        let html = WebDashboardAssets.loginPage(discordSSOURL: "https://swiftbot.example.com/sso", twitch: true, local: false)

        XCTAssertTrue(html.contains("min-height: 100dvh"))
        XCTAssertTrue(html.contains("env(safe-area-inset-bottom)"))
        XCTAssertTrue(WebDashboardAssets.loginJS.contains("window.visualViewport"))
    }

    func testLocalProviderLoginIsRejected() async throws {
        let mgr = try await openTempManager()
        let router = try await configuredWebRouter(manager: mgr)

        let response = await router.handle(HTTPRequest(
            method: "GET",
            path: "/login/twitch",
            headers: ["host": "localhost:8080"],
            body: Data(),
            remoteAddress: "127.0.0.1"
        ))

        XCTAssertEqual(response.statusCode, 403)
        XCTAssertNil(response.headers["Location"])
        let html = String(decoding: response.body, as: UTF8.self)
        XCTAssertTrue(html.contains("Use local sign-in from this address."))
    }

    func testLocalLoginIssuesNonSecureCookieForHTTPAccess() async throws {
        let mgr = try await openTempManager()
        let router = try await configuredWebRouter(manager: mgr)

        let body = Data("username=admin&password=password".utf8)
        let login = await router.handle(HTTPRequest(
            method: "POST",
            path: "/login/local",
            headers: ["host": "localhost:8080"],
            body: body,
            remoteAddress: "127.0.0.1"
        ))

        XCTAssertEqual(login.statusCode, 302)
        XCTAssertEqual(login.headers["Location"], WebDashboardConfig.appPath)
        let setCookie = try XCTUnwrap(login.headers["Set-Cookie"])
        XCTAssertFalse(setCookie.contains("Secure"))

        let app = await router.handle(HTTPRequest(
            method: "GET",
            path: WebDashboardConfig.appPath,
            headers: ["host": "localhost:8080", "cookie": setCookie],
            body: Data(),
            remoteAddress: "127.0.0.1"
        ))

        XCTAssertEqual(app.statusCode, 200)
    }

    func testLogoutRequiresCSRFAndClearsLocalSession() async throws {
        let mgr = try await openTempManager()
        let router = try await configuredWebRouter(manager: mgr)

        let login = await router.handle(HTTPRequest(
            method: "POST",
            path: "/login/local",
            headers: ["host": "localhost:8080"],
            body: Data("username=admin&password=password".utf8),
            remoteAddress: "127.0.0.1"
        ))
        let loginCookie = try XCTUnwrap(login.headers["Set-Cookie"])
        let sessionId = try XCTUnwrap(WebCookie.parse(loginCookie)[WebDashboardConfig.localSessionCookieName])
        let storedSessionId = WebDashboardRoutes.sessionStorageID(for: sessionId)
        let fetchedRecord = await mgr.fetchWebSession(id: storedSessionId, now: Date().timeIntervalSince1970)
        let sessionRecord = try XCTUnwrap(fetchedRecord)

        // Logout without CSRF header must be rejected and leave the session intact.
        let missingCSRF = await router.handle(HTTPRequest(
            method: "POST",
            path: WebDashboardConfig.logoutPath,
            headers: ["host": "localhost:8080", "cookie": loginCookie],
            body: Data(),
            remoteAddress: "127.0.0.1"
        ))
        XCTAssertEqual(missingCSRF.statusCode, 403)
        let retained = await mgr.fetchWebSession(id: storedSessionId, now: Date().timeIntervalSince1970)
        XCTAssertNotNil(retained)

        let logout = await router.handle(HTTPRequest(
            method: "POST",
            path: WebDashboardConfig.logoutPath,
            headers: ["host": "localhost:8080", "cookie": loginCookie, WebDashboardConfig.csrfHeaderName.lowercased(): sessionRecord.csrfToken],
            body: Data(),
            remoteAddress: "127.0.0.1"
        ))

        XCTAssertEqual(logout.statusCode, 302)
        XCTAssertEqual(logout.headers["Location"], WebDashboardConfig.loginPath)
        let clearCookie = try XCTUnwrap(logout.headers["Set-Cookie"])
        XCTAssertTrue(clearCookie.contains("Max-Age=0"))
        XCTAssertFalse(clearCookie.contains("Secure"))
        let session = await mgr.fetchWebSession(id: storedSessionId, now: Date().timeIntervalSince1970)
        XCTAssertNil(session)
    }

    func testDiscordLogoutAuditUsesLinkedMinerNameNotRawDiscordId() async throws {
        let mgr = try await openTempManager()

        let discordId = "123456789012345678"
        try await mgr.execute("""
        INSERT INTO miner_users (discord_id, status) VALUES ('\(discordId)', 'registered');
        INSERT INTO twitch_accounts (
            twitch_id, owner_discord_id, username, access_token, refresh_token, token_expiry, scopes, link_state
        ) VALUES (
            'twitch-1', '\(discordId)', 'Jonwatso', 'access', 'refresh', '2099-01-01T00:00:00Z', '', 'linked'
        );
        """)
        try await mgr.createWebSession(
            id: WebDashboardRoutes.sessionStorageID(for: "discord-session"),
            principalType: "discord",
            principalId: discordId,
            csrfToken: "csrf",
            createdAt: Date().timeIntervalSince1970,
            expiresAt: Date().addingTimeInterval(60).timeIntervalSince1970
        )

        let recorder = AuditRecorder()
        let router = try await configuredWebRouter(manager: mgr, audit: { message in
            await recorder.record(message)
        })

        let response = await router.handle(HTTPRequest(
            method: "POST",
            path: WebDashboardConfig.logoutPath,
            headers: ["host": "localhost:8080", "cookie": "\(WebDashboardConfig.sessionCookieName)=discord-session", "x-sm-csrf": "csrf"],
            body: Data(),
            remoteAddress: "127.0.0.1"
        ))

        XCTAssertEqual(response.statusCode, 302)
        let messages = await recorder.messages
        XCTAssertEqual(messages, ["Jonwatso signed out of the web dashboard"])
        XCTAssertFalse(messages.joined(separator: "\n").contains(discordId))
    }

    func testAccountRemovalRequiresCSRFAndExactTypedConfirmation() async throws {
        let mgr = try await openTempManager()
        try await mgr.execute("""
        INSERT INTO twitch_accounts (
            twitch_id, username, access_token, refresh_token, token_expiry, scopes, link_state
        ) VALUES (
            'twitch-1', 'Jonwatso', 'access', 'refresh', '2099-01-01T00:00:00Z', '', 'linked'
        );
        """)
        try await mgr.createWebSession(
            id: WebDashboardRoutes.sessionStorageID(for: "remove-session"),
            principalType: "twitch",
            principalId: "twitch-1",
            csrfToken: "csrf",
            createdAt: Date().timeIntervalSince1970,
            expiresAt: Date().addingTimeInterval(60).timeIntervalSince1970
        )

        let removed = AccountRemovalRecorder()
        let apiRoutes = DiscordAPIRoutes(
            manager: mgr,
            projectionBuilder: DiscordProjectionBuilder(manager: mgr),
            apiKey: "test-api-key"
        )
        await apiRoutes.setOnRemoveMinerByAccount { accountId in
            await removed.record(accountId)
            return true
        }
        let webRoutes = WebDashboardRoutes(
            config: WebDashboardConfig(baseURL: URL(string: "https://swiftminer.example.com")!, discord: nil, twitch: WebProviderCredentials(clientID: "id", clientSecret: "secret")),
            manager: mgr,
            apiRoutes: apiRoutes
        )
        let router = HTTPRouter()
        await webRoutes.configure(router)
        let cookie = "\(WebDashboardConfig.sessionCookieName)=remove-session"

        let noCSRF = await router.handle(HTTPRequest(
            method: "POST", path: "/me/account/remove", headers: ["cookie": cookie],
            body: Data("{\"confirmation\":\"swiftminer\",\"account_id\":\"twitch-1\"}".utf8)
        ))
        XCTAssertEqual(noCSRF.statusCode, 403)

        let wrongConfirmation = await router.handle(HTTPRequest(
            method: "POST", path: "/me/account/remove", headers: ["cookie": cookie, "x-sm-csrf": "csrf"],
            body: Data("{\"confirmation\":\"SwiftMiner\",\"account_id\":\"twitch-1\"}".utf8)
        ))
        XCTAssertEqual(wrongConfirmation.statusCode, 400)
        let accountIdsAfterWrongConfirmation = await removed.accountIds
        XCTAssertTrue(accountIdsAfterWrongConfirmation.isEmpty)

        let confirmed = await router.handle(HTTPRequest(
            method: "POST", path: "/me/account/remove", headers: ["cookie": cookie, "x-sm-csrf": "csrf"],
            body: Data("{\"confirmation\":\"swiftminer\",\"account_id\":\"twitch-1\"}".utf8)
        ))
        XCTAssertEqual(confirmed.statusCode, 200)
        let removedAccountIds = await removed.accountIds
        XCTAssertEqual(removedAccountIds, ["twitch-1"])
    }

    func testAccountRemovalUsesSelectedMinerWithoutFallingBackToSignedInAccount() async throws {
        for provider in ["twitch", "discord"] {
            for isOperator in [false, true] {
                let mgr = try await openTempManager()
                try await mgr.execute("""
                INSERT INTO miner_users (discord_id, status) VALUES ('discord-jon', 'registered'), ('discord-lance', 'registered');
                INSERT INTO twitch_accounts (twitch_id, owner_discord_id, username, access_token, refresh_token, token_expiry, scopes, link_state, is_operator)
                VALUES ('jon', 'discord-jon', 'Jonwatso', 'access', '', '2099-01-01T00:00:00Z', '', 'linked', \(isOperator ? 1 : 0)),
                       ('lance', 'discord-lance', 'Lancesroom', 'access', '', '2099-01-01T00:00:00Z', '', 'linked', 0);
                """)
                try await mgr.createWebSession(
                    id: WebDashboardRoutes.sessionStorageID(for: "session"), principalType: provider, principalId: provider == "twitch" ? "jon" : "discord-jon",
                    csrfToken: "csrf", createdAt: Date().timeIntervalSince1970, expiresAt: Date().addingTimeInterval(60).timeIntervalSince1970
                )
                let removed = AccountRemovalRecorder()
                let api = DiscordAPIRoutes(manager: mgr, projectionBuilder: DiscordProjectionBuilder(manager: mgr), apiKey: "test")
                await api.setOnRemoveMinerByAccount { id in await removed.record(id); return true }
                let routes = WebDashboardRoutes(
                    config: WebDashboardConfig(baseURL: URL(string: "https://swiftminer.example.com")!, discord: nil, twitch: WebProviderCredentials(clientID: "id", clientSecret: "secret")),
                    manager: mgr, apiRoutes: api
                )
                let router = HTTPRouter()
                await routes.configure(router)
                let headers = ["cookie": "\(WebDashboardConfig.sessionCookieName)=session", "x-sm-csrf": "csrf"]
                let missing = await router.handle(HTTPRequest(method: "POST", path: "/me/account/remove", headers: headers, body: Data("{\"confirmation\":\"swiftminer\"}".utf8)))
                XCTAssertEqual(missing.statusCode, 400)

                let selected = await router.handle(HTTPRequest(method: "POST", path: "/me/account/remove", headers: headers, body: Data("{\"confirmation\":\"swiftminer\",\"account_id\":\"lance\"}".utf8)))
                XCTAssertEqual(selected.statusCode, isOperator ? 200 : 403, "\(provider), operator=\(isOperator)")
                let ids = await removed.accountIds
                XCTAssertEqual(ids, isOperator ? ["lance"] : [])
                if isOperator {
                    let result = try decodeJSON(selected.body)
                    XCTAssertEqual(result["account_id"] as? String, "lance")
                    XCTAssertEqual(result["signed_in_account_removed"] as? Bool, false)
                }

                let own = await router.handle(HTTPRequest(method: "POST", path: "/me/account/remove", headers: headers, body: Data("{\"confirmation\":\"swiftminer\",\"account_id\":\"jon\"}".utf8)))
                XCTAssertEqual(own.statusCode, 200)
                let ownResult = try decodeJSON(own.body)
                XCTAssertEqual(ownResult["signed_in_account_removed"] as? Bool, true)
            }
        }
    }

    func testDisconnectConfirmationNamesTheSelectedTwitchAccount() throws {
        let context = try XCTUnwrap(JSContext())
        let script = WebDashboardAssets.appJS
        let start = try XCTUnwrap(script.range(of: "function accountRemovalUsesLegacyAndroidSignIn()"))
        let end = try XCTUnwrap(script.range(of: "function closeAccountRemovalModal()"))
        context.evaluateScript("""
        var accountRemovalAccountId = 'lance';
        var PROJ = {account:{twitchAccountId:'jon',username:'Jonwatso',usesLegacyAndroidSignIn:true}};
        var OPERATOR_MINERS = [PROJ,{account:{twitchAccountId:'lance',username:'Lancesroom'}}];
        function esc(s) { return String(s).replace(/&/g,'&amp;').replace(/</g,'&lt;').replace(/>/g,'&gt;'); }
        """)
        context.evaluateScript(String(script[start.lowerBound..<end.lowerBound]))
        let modal = context.evaluateScript("accountRemovalModal()")?.toString() ?? ""
        XCTAssertTrue(modal.contains("Disconnect Lancesroom from SwiftMiner?"))
        XCTAssertFalse(modal.contains("Jonwatso"))
        XCTAssertFalse(modal.contains("legacy Android"))
        context.evaluateScript("accountRemovalAccountId = 'jon'")
        let ownModal = context.evaluateScript("accountRemovalModal()")?.toString() ?? ""
        XCTAssertTrue(ownModal.contains("Disconnect Jonwatso from SwiftMiner?"))
        XCTAssertTrue(ownModal.contains("legacy Android"))
        context.evaluateScript("accountRemovalAccountId = 'missing'")
        XCTAssertTrue(context.evaluateScript("accountRemovalModal()")?.toString().contains("no longer available") == true)
        XCTAssertNil(context.exception)
    }

    func testDisconnectOnlyLogsOutWhenTheServerRemovedTheSignedInAccount() async throws {
        for removingSelf in [false, true] {
            let context = try XCTUnwrap(JSContext())
            let script = WebDashboardAssets.appJS
            let start = try XCTUnwrap(script.range(of: "function wireAccountRemoval()"))
            let end = try XCTUnwrap(script.range(of: "function setNotificationsButton(visible)"))
            context.evaluateScript("""
            var accountRemovalAccountId = 'lance', accountRemovalModalOpen = true, accountRemovalNotice = '';
            var OPERATOR_STATE = {selectedMinerId:'lance'}, logoutCount = 0, loadCount = 0, submittedId = null;
            var handlers = {};
            var modal = {querySelector:() => null, addEventListener:() => {}};
            var input = {value:'swiftminer', focus:() => {}, addEventListener:() => {}};
            var confirm = {addEventListener:(event, callback) => {handlers[event] = callback;}};
            var cancel = {addEventListener:() => {}};
            function $(id) { return {accountremovalmodal:modal,removalconfirmation:input,confirmaccountremoval:confirm,cancelaccountremoval:cancel,removalerror:{}}[id] || null; }
            var document = {querySelectorAll:() => []};
            function accountRemovalTarget() {return {username:'Lancesroom'};}
            function closeAccountRemovalModal() {}
            function setRoute(route) {}
            async function doLogout() {logoutCount++;}
            async function load() {loadCount++;}
            async function api(path, options) {
              submittedId = JSON.parse(options.body).account_id;
              return {ok:true,json:async () => ({username:'Lancesroom',signed_in_account_removed:\(removingSelf ? "true" : "false")})};
            }
            """)
            context.evaluateScript(String(script[start.lowerBound..<end.lowerBound]))
            let completed = expectation(description: "Disconnect completes")
            let done: @convention(block) () -> Void = { completed.fulfill() }
            context.setObject(done, forKeyedSubscript: "testDone" as NSString)
            context.evaluateScript("wireAccountRemoval(); handlers.click().then(testDone);")
            await fulfillment(of: [completed], timeout: 2)
            XCTAssertEqual(context.evaluateScript("submittedId")?.toString(), "lance")
            XCTAssertEqual(context.evaluateScript("logoutCount")?.toInt32(), removingSelf ? 1 : 0)
            XCTAssertEqual(context.evaluateScript("loadCount")?.toInt32(), removingSelf ? 0 : 1)
            XCTAssertNil(context.exception)
        }
    }

    func testUnknownSessionTypeCannotReadOverviewOrManageMiners() async throws {
        let manager = try await openTempManager()
        try await manager.createWebSession(
            id: WebDashboardRoutes.sessionStorageID(for: "unknown"), principalType: "future",
            principalId: "123456789012345678", csrfToken: "csrf",
            createdAt: Date().timeIntervalSince1970, expiresAt: Date().addingTimeInterval(60).timeIntervalSince1970
        )
        let router = try await configuredWebRouter(manager: manager)
        for (method, path) in [("GET", "/me/projection"), ("PUT", "/me/miners/test/exclusions")] {
            let response = await router.handle(HTTPRequest(
                method: method, path: path,
                headers: ["cookie": "\(WebDashboardConfig.sessionCookieName)=unknown", "x-sm-csrf": "csrf"],
                body: Data()
            ))
            XCTAssertEqual(response.statusCode, 401)
        }
    }

    func testBothOperatorIdentitiesCanUpdateAnotherMinersExclusions() async throws {
        let manager = try await openTempManager()
        let discordID = "123456789012345678"
        try await manager.execute("""
            INSERT INTO miner_users (discord_id, status) VALUES ('\(discordID)', 'registered');
            INSERT INTO twitch_accounts (twitch_id, owner_discord_id, username, access_token, token_expiry, link_state, is_operator)
            VALUES ('operator', '\(discordID)', 'Operator', 'fixture', '2099-01-01T00:00:00Z', 'linked', 1),
                   ('other', NULL, 'Other', 'fixture', '2099-01-01T00:00:00Z', 'linked', 0);
            """)
        let api = DiscordAPIRoutes(manager: manager, projectionBuilder: DiscordProjectionBuilder(manager: manager), apiKey: "key")
        let recorder = ExclusionsRecorder()
        await api.setOnSetExcludedGamesByAccount { id, games in
            await recorder.record(accountId: id, games: games)
            return games
        }
        let router = HTTPRouter()
        let config = WebDashboardConfig(baseURL: URL(string: "https://swiftminer.example.com"), discord: nil, twitch: nil)
        await WebDashboardRoutes(config: config, manager: manager, apiRoutes: api).configure(router)
        func editableAccounts(_ type: String) async throws -> Set<String> {
            let info = await router.handle(HTTPRequest(
                method: "GET", path: "/me/session",
                headers: ["cookie": "\(config.sessionCookieName)=\(type)"], body: Data()
            ))
            XCTAssertEqual(info.statusCode, 200)
            struct Session: Decodable { let editableExclusions: Set<String> }
            return try JSONDecoder().decode(Session.self, from: info.body).editableExclusions
        }

        for (type, id) in [("discord", discordID), ("twitch", "operator")] {
            try await manager.createWebSession(
                id: WebDashboardRoutes.sessionStorageID(for: type), principalType: type, principalId: id,
                csrfToken: "csrf", createdAt: Date().timeIntervalSince1970,
                expiresAt: Date().addingTimeInterval(60).timeIntervalSince1970
            )
            let accounts = try await editableAccounts(type)
            XCTAssertEqual(accounts, ["operator", "other"])
            let response = await router.handle(HTTPRequest(
                method: "PUT", path: "/me/miners/other/exclusions",
                headers: ["cookie": "\(config.sessionCookieName)=\(type)", "x-sm-csrf": "csrf"],
                body: Data(#"{"games":["Game"]}"#.utf8)
            ))
            XCTAssertEqual(response.statusCode, 200)
        }
        try await manager.execute("UPDATE twitch_accounts SET is_operator = 0;")
        for type in ["discord", "twitch"] {
            let accounts = try await editableAccounts(type)
            XCTAssertEqual(accounts, ["operator"])
        }
        let updates = await recorder.updates
        XCTAssertEqual(updates.map(\.0), ["other", "other"])
    }

    func testMinerExclusionsRequireCSRFAndAreScopedToTheSignedInMiner() async throws {
        let mgr = try await openTempManager()
        try await mgr.createWebSession(
            id: WebDashboardRoutes.sessionStorageID(for: "exclusions-session"),
            principalType: "twitch",
            principalId: "twitch-1",
            csrfToken: "csrf",
            createdAt: Date().timeIntervalSince1970,
            expiresAt: Date().addingTimeInterval(60).timeIntervalSince1970
        )

        let updated = ExclusionsRecorder()
        let apiRoutes = DiscordAPIRoutes(
            manager: mgr,
            projectionBuilder: DiscordProjectionBuilder(manager: mgr),
            apiKey: "test-api-key"
        )
        await apiRoutes.setOnSetExcludedGamesByAccount { accountId, games in
            await updated.record(accountId: accountId, games: games)
            return games
        }
        let webRoutes = WebDashboardRoutes(
            config: WebDashboardConfig(baseURL: URL(string: "https://swiftminer.example.com")!, discord: nil, twitch: WebProviderCredentials(clientID: "id", clientSecret: "secret")),
            manager: mgr,
            apiRoutes: apiRoutes
        )
        let router = HTTPRouter()
        await webRoutes.configure(router)
        let cookie = "\(WebDashboardConfig.sessionCookieName)=exclusions-session"
        let body = Data("{\"games\":[\"Game One\"]}".utf8)

        let noCSRF = await router.handle(HTTPRequest(
            method: "PUT", path: "/me/miners/twitch-1/exclusions", headers: ["cookie": cookie], body: body,
            remoteAddress: "127.0.0.1"
        ))
        XCTAssertEqual(noCSRF.statusCode, 403)

        let otherAccount = await router.handle(HTTPRequest(
            method: "PUT", path: "/me/miners/twitch-2/exclusions", headers: ["cookie": cookie, "x-sm-csrf": "csrf"], body: body,
            remoteAddress: "127.0.0.1"
        ))
        XCTAssertEqual(otherAccount.statusCode, 403)

        let confirmed = await router.handle(HTTPRequest(
            method: "PUT", path: "/me/miners/twitch-1/exclusions", headers: ["cookie": cookie, "x-sm-csrf": "csrf"], body: body,
            remoteAddress: "127.0.0.1"
        ))
        XCTAssertEqual(confirmed.statusCode, 200)
        let updates = await updated.updates
        XCTAssertEqual(updates.count, 1)
        XCTAssertEqual(updates.first?.0, "twitch-1")
        XCTAssertEqual(updates.first?.1, ["Game One"])
    }

    // MARK: - Session & OAuth-state persistence

    func testWebSessionLifecycleAndExpiry() async throws {
        let mgr = try await openTempManager()

        let now: Double = 1_000_000
        try await mgr.createWebSession(id: "sess1", principalType: "discord", principalId: "123456789012345678",
                                       csrfToken: "csrf", createdAt: now, expiresAt: now + 100)

        let fetched = await mgr.fetchWebSession(id: "sess1", now: now + 50)
        XCTAssertEqual(fetched?.principalType, "discord")
        XCTAssertEqual(fetched?.principalId, "123456789012345678")
        XCTAssertEqual(fetched?.csrfToken, "csrf")

        // Past expiry → not returned.
        let afterExpiry = await mgr.fetchWebSession(id: "sess1", now: now + 200)
        XCTAssertNil(afterExpiry)

        await mgr.deleteWebSession(id: "sess1")
        let afterDelete = await mgr.fetchWebSession(id: "sess1", now: now + 10)
        XCTAssertNil(afterDelete)
    }

    func testPurgeRemovesOnlyExpiredSessions() async throws {
        let mgr = try await openTempManager()
        let now: Double = 2_000_000
        try await mgr.createWebSession(id: "live", principalType: "twitch", principalId: "1", csrfToken: "c", createdAt: now, expiresAt: now + 1000)
        try await mgr.createWebSession(id: "dead", principalType: "discord", principalId: "2", csrfToken: "c", createdAt: now, expiresAt: now - 1)
        await mgr.purgeExpiredWebSessions(now: now)
        let live = await mgr.fetchWebSession(id: "live", now: now)
        let dead = await mgr.fetchWebSession(id: "dead", now: now)
        XCTAssertNotNil(live)
        XCTAssertNil(dead)
    }

    func testOAuthStateIsSingleUse() async throws {
        let mgr = try await openTempManager()
        let now: Double = 3_000_000
        try await mgr.createOAuthState("state-A", provider: "twitch", createdAt: now, expiresAt: now + 600)
        let firstUse = await mgr.consumeOAuthState("state-A", now: now + 10)
        let replay = await mgr.consumeOAuthState("state-A", now: now + 20)
        let unknown = await mgr.consumeOAuthState("never-existed", now: now)
        XCTAssertEqual(firstUse, "twitch")  // first use returns the minting provider
        XCTAssertNil(replay)                // replay rejected
        XCTAssertNil(unknown)               // unknown rejected
    }

    func testExpiredOAuthStateRejectedAndConsumed() async throws {
        let mgr = try await openTempManager()
        let now: Double = 4_000_000
        try await mgr.createOAuthState("stale", provider: "discord", createdAt: now - 1000, expiresAt: now - 1)
        let expired = await mgr.consumeOAuthState("stale", now: now)           // expired → nil
        let afterDelete = await mgr.consumeOAuthState("stale", now: now)       // and deleted
        XCTAssertNil(expired)
        XCTAssertNil(afterDelete)
    }

    func testOwnerDiscordIdNilForUnknownAccount() async throws {
        let mgr = try await openTempManager()
        let owner = await mgr.ownerDiscordId(forTwitchAccount: "no-such-account")
        XCTAssertNil(owner)
    }

    func testSwiftBotSSORegistersNewDiscordUserWithoutMiner() async throws {
        let mgr = try await openTempManager()
        let apiRoutes = DiscordAPIRoutes(
            manager: mgr,
            projectionBuilder: DiscordProjectionBuilder(manager: mgr),
            apiKey: "test-api-key"
        )
        let secret = "shared-pairing-secret"
        let webRoutes = WebDashboardRoutes(
            config: WebDashboardConfig(
                baseURL: URL(string: "https://swiftminer.example.com")!,
                discord: nil,
                twitch: nil,
                swiftBotSSO: WebSwiftBotSSO(origin: "https://swiftbot.example.com", hmacSecret: secret)
            ),
            manager: mgr,
            apiRoutes: apiRoutes
        )
        let router = HTTPRouter()
        await webRoutes.configure(router)

        let start = await router.handle(HTTPRequest(method: "GET", path: "/login/swiftbot",
                                                      headers: ["host": "swiftminer.example.com"], body: Data()))
        let bindingCookie = try XCTUnwrap(start.headers["Set-Cookie"])
        let state = try XCTUnwrap(WebCookie.parse(bindingCookie)[WebDashboardConfig.loginCookieName])
        let destination = try XCTUnwrap(URLComponents(string: try XCTUnwrap(start.headers["Location"])))
        let returnTo = try XCTUnwrap(destination.queryItems?.first(where: { $0.name == "return_to" })?.value)
        XCTAssertTrue(returnTo.contains("state=" + state))

        let discordId = "123456789012345678"
        let payload = try swiftBotPayload(
            discordId: discordId,
            username: "New Discord User",
            nonce: UUID().uuidString,
            exp: Int(Date().timeIntervalSince1970) + 600,
            isGuildMember: true
        )
        let signature = swiftBotSignature(payload: payload, secret: secret)

        let wrongBrowser = await router.handle(HTTPRequest(method: "GET", path: "/oauth/swiftbot/callback",
                                                            headers: [:], body: Data(),
                                                            queryParams: ["sso": payload, "sig": signature, "state": state]))
        XCTAssertEqual(wrongBrowser.statusCode, 400)
        XCTAssertNil(wrongBrowser.headers["Set-Cookie"])

        let response = await router.handle(HTTPRequest(
            method: "GET",
            path: "/oauth/swiftbot/callback",
            headers: ["cookie": bindingCookie],
            body: Data(),
            queryParams: ["sso": payload, "sig": signature, "state": state]
        ))

        XCTAssertEqual(response.statusCode, 302)
        XCTAssertEqual(response.headers["Location"], WebDashboardConfig.appPath)
        let userExists = await apiRoutes.webUserExists(discordId: discordId)
        XCTAssertTrue(userExists)

        let setCookie = try XCTUnwrap(response.headers["Set-Cookie"])
        XCTAssertTrue(setCookie.hasPrefix("__Host-sm_session="))
        XCTAssertTrue(setCookie.contains("Secure"))
        XCTAssertFalse(setCookie.contains("Domain="))
        let sessionId = try XCTUnwrap(WebCookie.parse(setCookie)[WebDashboardConfig.sessionCookieName])
        let rawSession = await mgr.fetchWebSession(id: sessionId, now: Date().timeIntervalSince1970)
        XCTAssertNil(rawSession, "Raw session cookie values must not be stored unhashed in web_sessions")
        let session = await mgr.fetchWebSession(id: WebDashboardRoutes.sessionStorageID(for: sessionId), now: Date().timeIntervalSince1970)
        XCTAssertEqual(session?.principalType, WebProvider.discord.rawValue)
        XCTAssertEqual(session?.principalId, discordId)

        let replay = await router.handle(HTTPRequest(method: "GET", path: "/oauth/swiftbot/callback",
                                                     headers: ["cookie": bindingCookie], body: Data(),
                                                     queryParams: ["sso": payload, "sig": signature, "state": state]))
        XCTAssertEqual(replay.statusCode, 400)
        XCTAssertNil(replay.headers["Set-Cookie"])

        let projection = await apiRoutes.webProjection(discordId: discordId)
        XCTAssertEqual(projection.statusCode, 200)
        let payloadJSON = try decodeJSON(projection.body)
        XCTAssertEqual(payloadJSON["state"] as? String, "notConfigured")
        XCTAssertNil(payloadJSON["account"] as? [String: Any])
    }

    func testSwiftBotSSORejectsDiscordUserOutsideAttachedServer() async throws {
        let mgr = try await openTempManager()
        let apiRoutes = DiscordAPIRoutes(
            manager: mgr,
            projectionBuilder: DiscordProjectionBuilder(manager: mgr),
            apiKey: "test-api-key"
        )
        let secret = "shared-pairing-secret"
        let webRoutes = WebDashboardRoutes(
            config: WebDashboardConfig(
                baseURL: URL(string: "https://swiftminer.example.com")!,
                discord: nil,
                twitch: nil,
                swiftBotSSO: WebSwiftBotSSO(origin: "https://swiftbot.example.com", hmacSecret: secret)
            ),
            manager: mgr,
            apiRoutes: apiRoutes
        )
        let router = HTTPRouter()
        await webRoutes.configure(router)

        let discordId = "123456789012345678"
        let payload = try swiftBotPayload(
            discordId: discordId,
            username: "Outside User",
            nonce: UUID().uuidString,
            exp: Int(Date().timeIntervalSince1970) + 600,
            isGuildMember: false
        )
        let signature = swiftBotSignature(payload: payload, secret: secret)

        let response = await router.handle(HTTPRequest(
            method: "GET",
            path: "/oauth/swiftbot/callback",
            headers: [:],
            body: Data(),
            queryParams: ["sso": payload, "sig": signature]
        ))

        XCTAssertEqual(response.statusCode, 403)
        XCTAssertNil(response.headers["Set-Cookie"])
        XCTAssertNil(response.headers["Location"])
        let html = String(decoding: response.body, as: UTF8.self)
        XCTAssertTrue(html.contains("Not in this server"))
        XCTAssertTrue(html.contains("not part of the server attached to this SwiftMiner"))
        let userExists = await apiRoutes.webUserExists(discordId: discordId)
        XCTAssertFalse(userExists)
    }

    func testUnknownTwitchAccountCannotUseWebDashboard() async throws {
        let mgr = try await openTempManager()
        let apiRoutes = DiscordAPIRoutes(
            manager: mgr,
            projectionBuilder: DiscordProjectionBuilder(manager: mgr),
            apiKey: "test-api-key"
        )

        let response = await apiRoutes.webProjectionTwitch(twitchId: "unknown-twitch-account")
        XCTAssertEqual(response.statusCode, 404)
        let body = try decodeJSON(response.body)
        XCTAssertEqual(body["error"] as? String, "miner_not_found")
    }

    func testDiscordOperatorSessionReceivesOperatorOverview() async throws {
        let mgr = try await openTempManager()
        let discordId = "123456789012345678"
        try await mgr.execute("""
        INSERT INTO miner_users (discord_id, status) VALUES ('\(discordId)', 'registered');
        INSERT INTO twitch_accounts (
            twitch_id, owner_discord_id, username, access_token, refresh_token, token_expiry, scopes, link_state, is_operator
        ) VALUES (
            'operator-twitch', '\(discordId)', 'Operator', 'access', 'refresh', '2099-01-01T00:00:00Z', '', 'linked', 1
        );
        """)
        try await mgr.createWebSession(
            id: WebDashboardRoutes.sessionStorageID(for: "discord-operator-session"),
            principalType: WebProvider.discord.rawValue,
            principalId: discordId,
            csrfToken: "csrf",
            createdAt: Date().timeIntervalSince1970,
            expiresAt: Date().addingTimeInterval(60).timeIntervalSince1970
        )
        let router = try await configuredWebRouter(manager: mgr)

        let response = await router.handle(HTTPRequest(
            method: "GET",
            path: "/me/projection",
            headers: ["host": "swiftminer.example.com", "cookie": "\(WebDashboardConfig.sessionCookieName)=discord-operator-session"],
            body: Data(),
            remoteAddress: "127.0.0.1"
        ))

        XCTAssertEqual(response.statusCode, 200)
        let payload = try decodeJSON(response.body)
        XCTAssertNotNil(payload["miners"] as? [[String: Any]])
    }

    func testDirectDiscordOAuthIsRejectedBecauseServerMembershipIsUnverified() async throws {
        let mgr = try await openTempManager()
        let apiRoutes = DiscordAPIRoutes(
            manager: mgr,
            projectionBuilder: DiscordProjectionBuilder(manager: mgr),
            apiKey: "test-api-key"
        )
        let webRoutes = WebDashboardRoutes(
            config: WebDashboardConfig(
                baseURL: URL(string: "https://swiftminer.example.com")!,
                discord: WebProviderCredentials(clientID: "discord-client", clientSecret: "discord-secret"),
                twitch: nil,
                swiftBotSSO: WebSwiftBotSSO(origin: "https://swiftbot.example.com", hmacSecret: "shared-pairing-secret")
            ),
            manager: mgr,
            apiRoutes: apiRoutes
        )
        let router = HTTPRouter()
        await webRoutes.configure(router)

        let response = await router.handle(HTTPRequest(
            method: "GET",
            path: "/login/discord",
            headers: [:],
            body: Data(),
            remoteAddress: "127.0.0.1"
        ))

        XCTAssertEqual(response.statusCode, 403)
        XCTAssertNil(response.headers["Location"])
        let userExists = await apiRoutes.webUserExists(discordId: "123456789012345678")
        XCTAssertFalse(userExists)
    }

    // MARK: - Helpers

    /// Waiting for a stream keeps the tall card and names the game it is
    /// waiting on; with nothing queued it falls back to the slim status row.
    func testWaitingForStreamNamesTheQueuedGame() throws {
        let context = try XCTUnwrap(JSContext())
        let script = WebDashboardAssets.appJS
        let start = try XCTUnwrap(script.range(of: "function minerStateCard(p)"))
        let end = try XCTUnwrap(script.range(of: "function allowedProfileImageURL(url)"))
        context.evaluateScript("""
            let NEXT = { kind: 'none' };
            function esc(s) { return String(s || ''); }
            function endsInPhrase() { return 'Ends in 4 days'; }
            function agoText() { return ''; } function dateLabel() { return ''; }
            function getStatusConfig() { return { kind: 'waiting', headline: 'Waiting for stream', subtitle: 'No participating channels are live right now.', color: '#56bcff', icon: '' }; }
            function upNextDecision() { return NEXT; }
            """)
        context.evaluateScript(String(script[start.lowerBound..<end.lowerBound]))
        let queued = context.evaluateScript("NEXT = { kind: 'campaign', campaign: { campaignId: 'c1', game: 'THE FINALS', endsAt: 'x' } }; minerStateCard({ state: 'active', account: { twitchAccountId: 'a' } })")?.toString() ?? ""
        XCTAssertTrue(queued.contains("state-feature"))
        XCTAssertTrue(queued.contains(">Waiting for stream<"))
        XCTAssertTrue(queued.contains("No live channels for THE FINALS right now"))
        XCTAssertTrue(queued.contains("data-focus-campaign=\"c1\""))
        let nothing = context.evaluateScript("NEXT = { kind: 'none' }; minerStateCard({ state: 'active', account: { twitchAccountId: 'a' } })")?.toString() ?? ""
        XCTAssertFalse(nothing.contains("state-feature"))
        XCTAssertTrue(nothing.contains("No participating channels are live right now."))
        XCTAssertNil(context.exception)
    }

    /// Sign out must land on the plain sign-in page. Passing doLogout straight
    /// to addEventListener handed it the click event, which read as
    /// accountRemoved and showed the "Account removed" page.
    func testSignOutDoesNotReportAccountRemoval() {
        let js = WebDashboardAssets.appJS
        XCTAssertTrue(js.contains("$('signout').addEventListener('click', () => doLogout());"))
        XCTAssertFalse(js.contains("addEventListener('click', doLogout)"))
        XCTAssertTrue(js.contains("accountRemoved === true ? '/login?account_removed=1' : '/login'"))
    }

    func testRecentDropsAlwaysLeadWithGameArtworkAndCampaignTitle() throws {
        let context = try XCTUnwrap(JSContext())
        let script = WebDashboardAssets.appJS
        let start = try XCTUnwrap(script.range(of: "function completedTitle(c)"))
        let end = try XCTUnwrap(script.range(of: "function completedDropsPageHTML(p)"))
        context.evaluateScript(String(script[start.lowerBound..<end.lowerBound]))
        let html = try XCTUnwrap(context.evaluateScript("""
            function esc(s) { return String(s).replaceAll('&', '&amp;'); }
            function agoText() { return ''; }
            function priorityPreviewGames() { return []; }
            function rewardArt(url) { return '<img data-reward-art="' + url + '">'; }
            const game = {game:'THE FINALS', boxArtURL:'https://example.com/finals.jpg'};
            const charm = {name:'NVIDIA Charm', imageURL:'https://example.com/charm.png', isClaimed:true};
            dropsCard({recentCompletedCampaigns:[
              {...game, campaignName:'THE FINALS x NVIDIA', claimedDrops:1, totalDrops:1, rewards:[charm]},
              {...game, campaignName:'Holiday Gifts', claimedDrops:2, totalDrops:2,
               rewards:[{name:'Gift 1', isClaimed:true}, {name:'Gift 2', isClaimed:true}]},
              {...game, campaignName:'Spring', claimedDrops:1, totalDrops:2,
               rewards:[{name:'Cap & Badge', isClaimed:true}, {name:'Boots', isClaimed:false}]},
              {...game, campaignName:'THE FINALS', claimedDrops:1, totalDrops:1}
            ]})
            """)?.toString())
        XCTAssertNil(context.exception)
        let artwork = #"data-game="THE FINALS" data-art="https://example.com/finals.jpg""#
        XCTAssertEqual(html.components(separatedBy: artwork).count - 1, 4)
        XCTAssertFalse(html.contains("charm.png"))
        XCTAssertTrue(html.contains("<strong>THE FINALS — THE FINALS x NVIDIA</strong>"))
        XCTAssertTrue(html.contains("<small>NVIDIA Charm · 1 / 1 claimed</small>"))
        XCTAssertTrue(html.contains("<strong>THE FINALS — Holiday Gifts</strong>"))
        XCTAssertTrue(html.contains("<small>2 / 2 claimed</small>"))
        XCTAssertTrue(html.contains("<small>Cap &amp; Badge · 1 / 2 claimed</small>"))
        XCTAssertTrue(html.contains("<strong>THE FINALS</strong>"))
        XCTAssertTrue(html.contains("<small>1 / 1 claimed</small>"))
    }

    func testCompletedRowsDistinguishPartialAndUnknownTotals() throws {
        let context = try XCTUnwrap(JSContext())
        let script = WebDashboardAssets.appJS
        let start = try XCTUnwrap(script.range(of: "function completedTitle(c)"))
        let end = try XCTUnwrap(script.range(of: "function readCompletedDropsFilter()"))
        context.evaluateScript("function esc(s) { return String(s || ''); } function agoText(iso) { return iso ? '2d ago' : ''; } function endsInPhrase() { return 'Ends in 3 days'; }")
        context.evaluateScript(String(script[start.lowerBound..<end.lowerBound]))
        let partial = context.evaluateScript("completedRow({game:'Game', claimedDrops:4, totalDrops:6})")?.toString() ?? ""
        XCTAssertTrue(partial.contains("4 / 6 rewards claimed"))
        XCTAssertEqual(partial.components(separatedBy: "4 / 6").count - 1, 1)
        XCTAssertFalse(partial.contains("completed-tally"))
        XCTAssertTrue(partial.contains("Partially claimed"))
        XCTAssertFalse(partial.contains("is-complete"))
        let datedPartial = context.evaluateScript("completedRow({game:'Game', claimedDrops:4, totalDrops:6, completedAt:'2026-11-28T00:00:00Z', endsAt:'2099-01-01T00:00:00Z'})")?.toString() ?? ""
        XCTAssertTrue(datedPartial.contains("Claimed 2d ago · Ends in 3 days"))
        let endedPartial = context.evaluateScript("completedRow({game:'Game', claimedDrops:4, totalDrops:6, endsAt:'2000-01-01T00:00:00Z'})")?.toString() ?? ""
        XCTAssertTrue(endedPartial.contains("Ended"))
        let complete = context.evaluateScript("completedRow({game:'Game', claimedDrops:6, totalDrops:6})")?.toString() ?? ""
        XCTAssertTrue(complete.contains("completion-check"))
        XCTAssertTrue(complete.contains("</svg>Completed"))
        let unknown = context.evaluateScript("completedRow({game:'Game', claimedDrops:0, totalDrops:0})")?.toString() ?? ""
        XCTAssertFalse(unknown.contains("is-complete"))
        XCTAssertNil(context.exception)
    }

    func testCompletedRewardThumbnailsValidateArtworkAndDistinguishClaimStates() throws {
        let context = try XCTUnwrap(JSContext())
        let script = WebDashboardAssets.appJS
        let start = try XCTUnwrap(script.range(of: "function completedTitle(c)"))
        let end = try XCTUnwrap(script.range(of: "function readCompletedDropsFilter()"))
        context.evaluateScript("""
            function esc(s) { return String(s || '').replaceAll('&', '&amp;').replaceAll('<', '&lt;').replaceAll('"', '&quot;'); }
            function agoText() { return ''; }
            function URL(s) { if (typeof s !== 'string' || !s.startsWith('https://')) throw Error('invalid'); this.protocol = 'https:'; this.href = s; }
            """)
        context.evaluateScript(String(script[start.lowerBound..<end.lowerBound]))
        let html = context.evaluateScript("""
            completedRow({game:'Game', claimedDrops:1, totalDrops:3, rewards:[
              {name:'<img onerror=alert(1)>', imageURL:'https://example.com/reward.png', isClaimed:true},
              {name:'Second', imageURL:'javascript:alert(1)', isClaimed:false, isClaimable:true},
              {name:'Third', imageURL:null, isClaimed:false}
            ]})
            """)?.toString() ?? ""
        XCTAssertTrue(html.contains("https://example.com/reward.png"))
        XCTAssertTrue(html.contains("&lt;img onerror=alert(1)>"))
        XCTAssertFalse(html.contains("<img onerror="))
        XCTAssertFalse(html.contains("javascript:"))
        XCTAssertTrue(html.contains("is-claimed"))
        // SwiftMiner claims earned rewards itself, so nothing prompts a claim.
        XCTAssertTrue(html.contains("Earned"))
        XCTAssertFalse(html.contains("Ready to claim"))
        XCTAssertTrue(html.contains("Not earned"))
        XCTAssertTrue(html.contains("reward-placeholder"))
        XCTAssertFalse(html.contains("data-sub-info"))

        // Rewards left only because they need a paid subscription say so.
        let gated = context.evaluateScript("""
            completedRow({game:'Gated', claimedDrops:1, totalDrops:2, rewards:[
              {name:'Free', isClaimed:true},
              {name:'Sub Only', isClaimed:false, isClaimable:false, requiresSubscription:true}
            ]})
            """)?.toString() ?? ""
        XCTAssertTrue(gated.contains("Needs a sub"))
        XCTAssertTrue(gated.contains("is-subscription"))
        // Explained by a tappable card badge, not a line that pushes rewards down.
        XCTAssertTrue(gated.contains("data-sub-info"))
        XCTAssertTrue(gated.contains("aria-expanded=\"false\""))
        XCTAssertTrue(gated.contains("class=\"reward-popover\" role=\"tooltip\" hidden>Needs a paid Twitch subscription to a participating channel."))
        XCTAssertFalse(gated.contains("completed-sub-note"))
        let legacy = context.evaluateScript("completedRow({game:'Legacy', claimedDrops:2, totalDrops:2})")?.toString() ?? ""
        XCTAssertFalse(legacy.contains("completed-rewards"))
        XCTAssertTrue(legacy.contains("</svg>Completed"))
        XCTAssertNil(context.exception)
    }

    func testSetupRendersOnlyCurrentStepAndHidesExpiredCodes() throws {
        let context = try XCTUnwrap(JSContext())
        context.evaluateScript("var location = {host:'host.example'}; function esc(s) { return String(s); }")
        context.evaluateScript(WebDashboardAssets.accessJS)
        context.evaluateScript("var item = {id:'one',identity:{login:'riley'},status:'pending',expiresAt:'2099-01-01T00:00:00Z'}; function page() {return setupHTML({setup:item,twitchSetup:true})}")
        XCTAssertTrue(context.evaluateScript("page()")!.toString().contains("Waiting for host approval"))
        XCTAssertTrue(context.evaluateScript("item.status='approved';page()")!.toString().contains("Start Twitch"))
        let waiting = context.evaluateScript("item.status='waiting';item.userCode='FAKE-CODE';page()")!.toString()!
        XCTAssertTrue(waiting.contains("FAKE-CODE"))
        let expired = context.evaluateScript("item.expiresAt='2000-01-01T00:00:00Z';page()")!.toString()!
        XCTAssertFalse(expired.contains("FAKE-CODE"))
        XCTAssertTrue(expired.contains("new invitation"))
        XCTAssertFalse(expired.contains("data-access="))
        XCTAssertNil(context.exception)
    }

    func testOperatorMinerCardsUseAccountScopedActionsAndClampProgress() throws {
        let context = try XCTUnwrap(JSContext())
        let script = WebDashboardAssets.appJS
        let start = try XCTUnwrap(script.range(of: "function operatorMinerCard(p)"))
        let end = try XCTUnwrap(script.range(of: "function accessButton("))
        context.evaluateScript("""
            function esc(s) { return String(s || '').replaceAll('<','&lt;').replaceAll('"','&quot;'); }
            function minerId(p) { return p.account.twitchAccountId; }
            function getStatusConfig(p) { return {headline:'Ready', kind:'mining', icon:'', subtitle:''}; }
            function accountProfileImageURL() { return ''; }
            function accountDisplayName(a) { return a.username; }
            function accountSecondaryName() { return ''; }
            function progressSummary() { return 'Ready to claim'; }
            """)
        context.evaluateScript(String(script[start.lowerBound..<end.lowerBound]))
        let html = context.evaluateScript("operatorMinerCard({account:{twitchAccountId:'account-A', username:'<Sam>'}, activeCampaign:{game:'Game', progress:{pct:150}}, dropsClaimedThisWeek:3})")?.toString() ?? ""
        XCTAssertTrue(html.contains("data-open-miner=\"account-A\""))
        XCTAssertTrue(html.contains("data-account-id=\"account-A\""))
        XCTAssertTrue(html.contains("width:100%"))
        XCTAssertFalse(html.contains("width:150%"))
        XCTAssertTrue(html.contains("&lt;Sam>"))
        XCTAssertFalse(html.contains("role=\"button\""), "Each action is a real button without nested card interactions")
        XCTAssertNil(context.exception)
    }

    func testCompletedHistoryPaginationClampsAfterHistoryChanges() throws {
        let context = try XCTUnwrap(JSContext())
        let script = WebDashboardAssets.appJS
        let start = try XCTUnwrap(script.range(of: "function showAllGamesAction(p, view)"))
        let end = try XCTUnwrap(script.range(of: "function wireCompletedDrops()"))
        context.evaluateScript("""
            var completedDropsPage = 2;
            const COMPLETED_PAGE_SIZE = 20;
            function completedDropsView(p) { return {rows: p.rows, filterable: false, prioritiesOnly: false}; }
            function completedRow(c) { return '<article>' + c + '</article>'; }
            """)
        context.evaluateScript(String(script[start.lowerBound..<end.lowerBound]))
        let lastPage = context.evaluateScript("completedDropsPageHTML({rows:Array.from({length:47}, (_, i) => i), dropsClaimedThisWeek:27})")?.toString() ?? ""
        XCTAssertEqual(lastPage.components(separatedBy: "<article>").count - 1, 7)
        XCTAssertTrue(lastPage.contains("Page 3 of 3"))
        let shortened = context.evaluateScript("completedDropsPageHTML({rows:[1], dropsClaimedThisWeek:27})")?.toString() ?? ""
        XCTAssertEqual(context.evaluateScript("completedDropsPage")?.toInt32(), 0)
        XCTAssertTrue(shortened.contains("<article>1</article>"))
        XCTAssertFalse(shortened.contains("history-pagination"))
        XCTAssertNil(context.exception)
    }

    func testServedDashboardIncludesTheTestedRouter() async throws {
        let manager = try await openTempManager()
        let router = try await configuredWebRouter(manager: manager)
        let response = await router.handle(HTTPRequest(
            method: "GET", path: "/app/app.js",
            headers: ["host": "swiftminer.example.com"], body: Data()
        ))
        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(response.body, Data(WebDashboardAssets.appJS.utf8))
    }

    func testCampaignLinksOpenTheRequestedRowOnceAndNeverHighlightAnUnrelatedMiner() throws {
        let context = try XCTUnwrap(JSContext())
        context.evaluateScript(WebDashboardAssets.routingJS)
        context.evaluateScript("""
            let PROJ = { campaigns: [{ campaignId: 'next' }] };
            let campaignsModalFocusId, campaignsModalOpen, renders = 0, notice = '';
            const document = {querySelector() { return null; }};
            const window = {};
            function needsOnboarding() { return false; }
            function dashboardNotice(message) { notice = message; }
            function render() { renders++; applyRoute(); }
            function $(id) { throw new Error('Unexpected fallback to ' + id); }
            ROUTE = parseRouteHash('#/campaign/next');
            applyRoute();
            applyRoute();
            """)
        XCTAssertNil(context.exception)
        XCTAssertEqual(context.evaluateScript("renders")?.toInt32(), 1)
        XCTAssertEqual(context.evaluateScript("campaignsModalFocusId")?.toString(), "next")
        XCTAssertTrue(context.evaluateScript("campaignsModalOpen")?.toBool() == true)
        context.evaluateScript("ROUTE = parseRouteHash('#/campaign/gone'); applyRoute()")
        XCTAssertNil(context.exception)
        XCTAssertEqual(context.evaluateScript("renders")?.toInt32(), 1)
        XCTAssertTrue(context.evaluateScript("notice.includes('unavailable')")?.toBool() == true)
    }

    func testAuditLinkWarningDoesNotCoverConnectWithEmptyCampaignList() throws {
        let context = try XCTUnwrap(JSContext())
        context.evaluateScript(WebDashboardAssets.routingJS)
        context.evaluateScript("""
            let PROJ = { campaigns: [] }, campaignsModalFocusId = null, campaignsModalOpen = false;
            function needsOnboarding() { return false; }
            function render() { applyRoute(); }
            ROUTE = parseRouteHash('#/campaigns');
            applyRoute();
            """)
        XCTAssertNil(context.exception)
        XCTAssertFalse(try XCTUnwrap(context.evaluateScript("campaignsModalOpen")?.toBool()))
    }

    func testAuditRetryDeepLinkOnLaterProjection() throws {
        let context = try XCTUnwrap(JSContext())
        context.evaluateScript(WebDashboardAssets.routingJS)
        context.evaluateScript("""
            let PROJ = { campaigns: [] }, campaignsModalFocusId = null, campaignsModalOpen = false, renders = 0;
            const document = {querySelector() { return null; }};
            const window = {};
            function needsOnboarding() { return false; }
            function dashboardNotice(message) {}
            function render() { renders++; applyRoute(); }
            ROUTE = parseRouteHash('#/campaign/late');
            applyRoute();
            PROJ = { campaigns: [{ campaignId: 'late' }] };
            applyRoute();
            applyRoute();
            """)
        XCTAssertNil(context.exception)
        XCTAssertEqual(context.evaluateScript("renders")?.toInt32(), 1)
        XCTAssertEqual(context.evaluateScript("campaignsModalFocusId")?.toString(), "late")
    }

    func testAttentionFilterUsesTheSameConditionAsFleetLabels() throws {
        let context = try XCTUnwrap(JSContext())
        let script = WebDashboardAssets.appJS
        let start = try XCTUnwrap(script.range(of: "function needsAttention("))
        let end = try XCTUnwrap(script.range(of: "function renderOverview(miners)"))
        context.evaluateScript("""
            function getStatusConfig(p) { return p; }
            function esc(s) { return s; }
            function fleetSummary(n, active, count) { return count + ' flagged'; }
            function operatorMinerCard(p) { return '<article>' + p.name + '</article>'; }
            const accountRemovalNotice = '';
            const miners = [{name:'healthy',kind:'mining'}, {name:'stopped',kind:'offline'},
                {name:'check',kind:'waiting',diagnostics:{health:'needsAuth'}}];
            """)
        context.evaluateScript(String(script[start.lowerBound..<end.lowerBound]))
        let fleet = try XCTUnwrap(context.evaluateScript("attentionOnly = true; fleetHTML(miners)")?.toString())
        XCTAssertNil(context.exception)
        XCTAssertTrue(fleet.contains("2 flagged"))
        XCTAssertTrue(fleet.contains("<article>stopped</article>"))
        XCTAssertTrue(fleet.contains("<article>check</article>"))
        XCTAssertFalse(fleet.contains("<article>healthy</article>"))
        XCTAssertTrue(context.evaluateScript("fleetHTML([miners[0]]).includes('<article>healthy</article>')")?.toBool() == true)
        XCTAssertFalse(try XCTUnwrap(context.evaluateScript("attentionOnly")?.toBool()))
    }

    func testBackgroundUpdatesRestoreOnlyTheSameMinersControl() throws {
        let context = try XCTUnwrap(JSContext())
        let script = WebDashboardAssets.appJS
        let start = try XCTUnwrap(script.range(of: "function rememberFocus()"))
        let end = try XCTUnwrap(script.range(of: "async function load(soft)"))
        context.evaluateScript(String(script[start.lowerBound..<end.lowerBound]))
        context.evaluateScript("""
            const button = {id: 'followsharedpriorities', dataset: {}, isConnected: false};
            const document = {body: {}, activeElement: button};
            let PROJ = 'one', restored = 0;
            function minerId(p) { return p; }
            function $(id) { return {getClientRects: () => [1], focus: () => restored++}; }
            const restore = rememberFocus();
            document.activeElement = document.body;
            restore();
            PROJ = 'two';
            restore();
            """)
        XCTAssertNil(context.exception)
        XCTAssertEqual(context.evaluateScript("restored")?.toInt32(), 1)
    }

    func testHostRoutesPreferAnActiveMinerAndKeepDeepLinksScoped() throws {
        let context = try XCTUnwrap(JSContext())
        let script = WebDashboardAssets.appJS
        let start = try XCTUnwrap(script.range(of: "function defaultMiner()"))
        let end = try XCTUnwrap(script.range(of: "function openMinerPage("))
        context.evaluateScript("""
        let OPERATOR_MINERS = [
            {id:'idle',kind:'idle',campaigns:[{campaignId:'paid-13'}, {campaignId:'shared'}]},
            {id:'live',kind:'mining',campaigns:[{campaignId:'shared'}]}
        ];
        let OPERATOR_STATE = {}, ROUTE, page, location = {hash:''};
        function minerId(p) { return p.id; }
        function getStatusConfig(p) { return p; }
        function render(p) { page = p.id; }
        function renderOverview() { page = 'fleet'; }
        function visit(name, id) { ROUTE = {name,id}; renderHostRoute(); return page; }
        """)
        context.evaluateScript(String(script[start.lowerBound..<end.lowerBound]))
        XCTAssertEqual(context.evaluateScript("visit('campaign', 'paid-13')")?.toString(), "idle")
        XCTAssertEqual(context.evaluateScript("visit('campaign', 'shared')")?.toString(), "live")
        XCTAssertEqual(context.evaluateScript("visit('campaign', 'expired')")?.toString(), "live")
        XCTAssertEqual(context.evaluateScript("visit('home')")?.toString(), "live")
        XCTAssertEqual(context.evaluateScript("visit('drops', 'idle')")?.toString(), "idle")
        XCTAssertEqual(context.evaluateScript("OPERATOR_STATE.selectedMinerId='idle'; visit('home')")?.toString(), "idle")
        XCTAssertEqual(context.evaluateScript("visit('campaign', 'shared')")?.toString(), "idle")
        XCTAssertEqual(context.evaluateScript("visit('campaign', 'expired')")?.toString(), "idle")
        XCTAssertEqual(context.evaluateScript("visit('miner', 'removed')")?.toString(), "fleet")
        XCTAssertEqual(context.evaluateScript("location.hash='#/'; visit('home')")?.toString(), "fleet")
        XCTAssertEqual(context.evaluateScript("visit('requests')")?.toString(), "fleet")
        XCTAssertEqual(context.evaluateScript("OPERATOR_MINERS=[]; location.hash=''; visit('home')")?.toString(), "fleet")
        XCTAssertNil(context.exception)
    }

    func testSingleMinerNavigationHasNoHostActionsEvenWithOneAccountHosts() throws {
        let context = try XCTUnwrap(JSContext())
        let script = WebDashboardAssets.appJS
        let start = try XCTUnwrap(script.range(of: "function renderNavigation(view)"))
        let end = try XCTUnwrap(script.range(of: "function defaultMiner()"))
        context.evaluateScript("""
        const shell = {dataset:{}}, document = {querySelector: () => shell};
        const elements = {};
        function $(id) {
          return elements[id] ||= {
            replaceChildren() { this.innerHTML = ''; },
            insertAdjacentHTML(_, html) { this.innerHTML += html; },
            querySelectorAll() { return []; }, querySelector() { return {}; }
          };
        }
        const PROJ = {account:{username:'A'}}, SESSION = {requests:[{status:'pending'},{status:'approved'}]};
        let OPERATOR_STATE = {host:false}, OPERATOR_MINERS = [];
        function minerId() { return 'one'; }
        function esc(s) { return s; }
        function accountDisplayName(a) { return a.username; }
        function accountProfileImageURL() { return ''; }
        function getStatusConfig() { return {headline:'Idle',kind:'idle'}; }
        function hideOnError() {}
        function nav() { renderNavigation('overview'); return $('dashboardnav').innerHTML + $('roster').innerHTML; }
        """)
        context.evaluateScript(String(script[start.lowerBound..<end.lowerBound]))
        let single = try XCTUnwrap(context.evaluateScript("nav()")?.toString())
        XCTAssertTrue(single.contains("Overview"))
        XCTAssertTrue(single.contains("Drops"))
        XCTAssertFalse(single.contains("Requests"))
        XCTAssertFalse(single.contains("All miners"))
        XCTAssertEqual(context.evaluateScript("shell.dataset.layout")?.toString(), "single")
        let host = try XCTUnwrap(context.evaluateScript("OPERATOR_STATE.host=true; OPERATOR_MINERS=[PROJ]; nav()")?.toString())
        XCTAssertTrue(host.contains("Requests"))
        XCTAssertTrue(host.contains("id=\"navfleet\""))
        XCTAssertTrue(host.contains("request-count\">1</span>"))
        XCTAssertTrue(host.contains("data-switch-miner=\"one\""))
        XCTAssertEqual(context.evaluateScript("shell.dataset.layout")?.toString(), "host")
        XCTAssertEqual(context.evaluateScript("OPERATOR_STATE.host=false; OPERATOR_MINERS=[]; nav()")?.toString(), single)
        XCTAssertNil(context.exception)
    }

    func testFeaturedRewardUsesOnlyTheActiveProjectionAndEscapesItsName() throws {
        let context = try XCTUnwrap(JSContext())
        let script = WebDashboardAssets.appJS
        let start = try XCTUnwrap(script.range(of: "function activeCampaignSubtitle("))
        let end = try XCTUnwrap(script.range(of: "function allowedProfileImageURL("))
        context.evaluateScript("""
        const CAMPAIGNS = [{campaignId:'a', campaignName:'Other', rewards:[{name:'Wrong account'}]}];
        function esc(s) { return String(s || '').replaceAll('<','&lt;'); }
        function endsInPhrase() { return ''; }
        function getStatusConfig() { return {kind:'mining'}; }
        function upNextDecision() { return {kind:'none'}; }
        const c = {game:'ARC Raiders', campaignId:'a', campaignName:'Frozen Trail',
          progress:{pct:25,current:15,required:60,unit:'minutes'}, nextDropName:'<Pack>', nextDropImageURL:'http://invalid'};
        function card() { return minerStateCard({activeCampaign:c}); }
        """)
        context.evaluateScript(String(script[start.lowerBound..<end.lowerBound]))
        let html = try XCTUnwrap(context.evaluateScript("card()")?.toString())
        XCTAssertTrue(html.contains("Frozen Trail"))
        XCTAssertTrue(html.contains("&lt;Pack>"))
        XCTAssertTrue(html.contains("45 min remaining"))
        XCTAssertFalse(html.contains("http://invalid"))
        XCTAssertFalse(html.contains("Wrong account"))
        let legacy = try XCTUnwrap(context.evaluateScript("delete c.nextDropName; delete c.campaignName; card()")?.toString())
        XCTAssertFalse(legacy.contains("Next drop"))
        XCTAssertFalse(legacy.contains("Wrong account"))
        XCTAssertNil(context.exception)
    }

    func testCompletedDropsRoutesRetainMinerContext() throws {
        let context = try XCTUnwrap(JSContext())
        let script = WebDashboardAssets.appJS
        let start = try XCTUnwrap(script.range(of: "function parseRoute()"))
        let end = try XCTUnwrap(script.range(of: "function routeKey(r)"))
        context.evaluateScript("var location = { hash: '#/miner/account-2/drops' };")
        context.evaluateScript(String(script[start.lowerBound..<end.lowerBound]))
        XCTAssertEqual(context.evaluateScript("parseRouteHash('#/requests').name")?.toString(), "requests")
        XCTAssertEqual(context.evaluateScript("parseRouteHash('#/miner/a%20b').id")?.toString(), "a b")
        XCTAssertEqual(context.evaluateScript("parseRoute().name")?.toString(), "drops")
        XCTAssertEqual(context.evaluateScript("parseRoute().id")?.toString(), "account-2")
        context.evaluateScript("location.hash = '#/drops'")
        XCTAssertEqual(context.evaluateScript("parseRoute().name")?.toString(), "drops")
        context.evaluateScript("location.hash = '#/miner/account-2'")
        XCTAssertEqual(context.evaluateScript("parseRoute().name")?.toString(), "miner")
        XCTAssertNil(context.exception)
    }

    /// A single bad quote in the embedded dashboard JS once shipped a
    /// SyntaxError that broke the whole web UI ("Loading…" forever). Parse the
    /// emitted scripts with JavaScriptCore — `new Function` compiles without
    /// executing, so only syntax errors throw.
    func testDialogKeysCycleVisibleActionsAndCloseOnEscape() throws {
        let context = try XCTUnwrap(JSContext())
        let script = WebDashboardAssets.appJS
        let start = try XCTUnwrap(script.range(of: "function wireDialogKeys("))
        let end = try XCTUnwrap(script.range(of: "function closeGlobalPrioritiesModal("))
        context.evaluateScript(String(script[start.lowerBound..<end.lowerBound]))
        context.evaluateScript("""
        const document = {};
        let keydown, closed = false;
        const action = (id, disabled = false, visible = true) => ({
          id, tabIndex: 0, matches: () => disabled, getClientRects: () => visible ? [1] : [],
          focus() { document.activeElement = this; }
        });
        const actions = [action('search'), action('hidden', false, false), action('disabled', true), action('done')];
        const dialog = action('dialog');
        dialog.querySelectorAll = () => actions;
        wireDialogKeys({querySelector: () => dialog, addEventListener: (_, fn) => keydown = fn}, () => closed = true);
        function press(key, shiftKey = false) {
          let prevented = false;
          keydown({key, shiftKey, preventDefault: () => prevented = true});
          return prevented ? document.activeElement.id : 'unhandled';
        }
        """)
        XCTAssertEqual(context.evaluateScript("press('Tab', true)")?.toString(), "done")
        XCTAssertEqual(context.evaluateScript("press('Tab')")?.toString(), "search")
        XCTAssertEqual(context.evaluateScript("press('Tab')")?.toString(), "done")
        XCTAssertEqual(context.evaluateScript("actions.push(action('result')); press('Tab')")?.toString(), "result")
        XCTAssertEqual(context.evaluateScript("press('Tab', true)")?.toString(), "done")
        XCTAssertEqual(context.evaluateScript("press('Escape'); closed")?.toBool(), true)
        XCTAssertNil(context.exception)
    }

    func testGameArtworkFallsBackOnceAndUsesTextForMissingArt() throws {
        let context = try XCTUnwrap(JSContext())
        let script = WebDashboardAssets.appJS
        let start = try XCTUnwrap(script.range(of: "function showGameInitial("))
        let end = try XCTUnwrap(script.range(of: "function wirePrioritySource()"))
        context.evaluateScript(String(script[start.lowerBound..<end.lowerBound]))
        context.evaluateScript("""
        const document = {createElement: () => ({classList:{add() {}}, setAttribute() {}})};
        function hideOnError() {}
        function boxart() { return 'guessed'; }
        function image(game, art, family) {
          return {className:'state-art', classList:{contains: name => name === 'state-art'}, dataset:{game, art, family},
            addEventListener(type, fn) { this[type] = fn; }, replaceWith(tile) { this.tile = tile; }};
        }
        const real = image('Rust', 'preferred'), wildcard = image('Halo', '', '1');
        hydrateArt({querySelectorAll: selector => selector === 'img[data-game]' ? [real, wildcard] : []});
        """)
        XCTAssertEqual(context.evaluateScript("real.src")?.toString(), "preferred")
        XCTAssertEqual(context.evaluateScript("real.error(); real.src")?.toString(), "guessed")
        XCTAssertEqual(context.evaluateScript("real.error(); real.tile.textContent")?.toString(), "R")
        XCTAssertEqual(context.evaluateScript("wildcard.tile.textContent")?.toString(), "H")
        XCTAssertNil(context.exception)
    }

    func testEmittedWebScriptsHaveValidSyntax() throws {
        let scripts: [(name: String, source: String)] = [
            ("app.js", WebDashboardAssets.appJS),
            ("login.js", WebDashboardAssets.loginJS)
        ]
        for script in scripts {
            let context = try XCTUnwrap(JSContext())
            context.setObject(script.source, forKeyedSubscript: "src" as NSString)
            context.evaluateScript("new Function(src)")
            XCTAssertNil(context.exception, "\(script.name) failed to parse: \(context.exception?.toString() ?? "unknown error")")
        }
    }

    /// Opens a throwaway database and registers its own teardown, so callers cannot forget —
    /// and so the close is *awaited* before the file is unlinked. The previous
    /// `defer { Task { await mgr.close() } }` never awaited the close and left every temp
    /// database behind.
    private func openTempManager() async throws -> SQLiteManager {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("SwiftMiner-WebSecTests-\(UUID().uuidString).sqlite")
        let mgr = SQLiteManager(databaseURL: url)
        try await mgr.open()
        addTeardownBlock {
            await mgr.close()
            try? FileManager.default.removeItem(at: url)
        }
        return mgr
    }

    private func configuredWebRouter(
        manager: SQLiteManager,
        audit: (@Sendable (String) async -> Void)? = nil,
        localCredentialsProvider: (@Sendable () async -> WebLocalCredentials?)? = nil
    ) async throws -> HTTPRouter {
        let apiRoutes = DiscordAPIRoutes(
            manager: manager,
            projectionBuilder: DiscordProjectionBuilder(manager: manager),
            apiKey: "test-api-key"
        )
        let webRoutes = WebDashboardRoutes(
            config: WebDashboardConfig(
                baseURL: URL(string: "https://swiftminer.example.com")!,
                discord: nil,
                twitch: WebProviderCredentials(clientID: "twitch-client", clientSecret: "twitch-secret"),
                local: WebLocalCredentials(
                    username: "admin",
                    passwordHash: WebSecurity.hashLocalPassword("password", iterations: 1_000)
                ),
                swiftBotSSO: WebSwiftBotSSO(origin: "https://swiftbot.example.com", hmacSecret: "shared-pairing-secret")
            ),
            manager: manager,
            apiRoutes: apiRoutes,
            audit: audit,
            localCredentialsProvider: localCredentialsProvider
        )
        let router = HTTPRouter()
        await webRoutes.configure(router)
        return router
    }

    private func swiftBotPayload(discordId: String, username: String, nonce: String, exp: Int, isGuildMember: Bool) throws -> String {
        let object: [String: Any] = [
            "discordUserId": discordId,
            "username": username,
            "nonce": nonce,
            "exp": exp,
            "isGuildMember": isGuildMember
        ]
        let data = try JSONSerialization.data(withJSONObject: object)
        return base64URL(data)
    }

    private func swiftBotSignature(payload: String, secret: String) -> String {
        let key = SymmetricKey(data: Data(secret.utf8))
        return HMAC<SHA256>.authenticationCode(for: Data(payload.utf8), using: key)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    private func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private func decodeJSON(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}

private actor AuditRecorder {
    private(set) var messages: [String] = []

    func record(_ message: String) {
        messages.append(message)
    }
}

private actor AccountRemovalRecorder {
    private(set) var accountIds: [String] = []

    func record(_ accountId: String) {
        accountIds.append(accountId)
    }
}

private actor ExclusionsRecorder {
    private(set) var updates: [(String, [String])] = []

    func record(accountId: String, games: [String]) {
        updates.append((accountId, games))
    }
}

/// Ruru's enhanced-monitoring status is public like `/health`, so it must hold
/// only counts and machine-coded states.
final class RuruMonitoringStatusTests: XCTestCase {
    func testStatusPathIsPublicWithoutTheWebDashboard() {
        XCTAssertTrue(HTTPAPIServer.isPublicPath("/.well-known/ruru", prefixes: [], exactPaths: []))
        XCTAssertFalse(HTTPAPIServer.isPublicPath("/.well-known/ruru/x", prefixes: [], exactPaths: []))
        XCTAssertFalse(HTTPAPIServer.isPublicPath("/.well-known/rurux", prefixes: [], exactPaths: []))
        XCTAssertFalse(HTTPAPIServer.isPublicPath("/.well-known", prefixes: [], exactPaths: []))
    }

    func testDocumentReportsCountsAndDegradedComponents() throws {
        let inputs = RuruMonitoringStatus.Inputs(version: "1.45.0", build: "2026101912", miners: [
            .init(isMining: true, needsSignIn: false, hasError: false, dropsClaimed: 4),
            .init(isMining: false, needsSignIn: true, hasError: false, dropsClaimed: 1)
        ], swiftBot: .disconnected, exposure: .everywhere)
        let status = RuruMonitoringStatus(inputs, uptimeSeconds: 90)
        XCTAssertEqual(status.state, .degraded)
        XCTAssertEqual(status.reasonCode, "account_needs_sign_in")
        XCTAssertEqual(status.components.map(\.reasonCode), ["account_needs_sign_in", "swiftbot_disconnected"])
        XCTAssertEqual(status.metrics.map(\.value), [2, 1, 1, 5])

        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(status)) as? [String: Any])
        XCTAssertEqual(json["ruru"] as? Int, 1)
        XCTAssertEqual((json["app"] as? [String: Any])?["version"] as? String, "1.45.0")
        XCTAssertEqual(Set(json.keys), ["ruru", "app", "state", "reasonCode", "uptimeSeconds", "components", "metrics"])
    }

    func testHealthyAppWithoutSwiftBotIsReady() {
        let status = RuruMonitoringStatus(.init(version: "1.45.0", build: nil, miners: [
            .init(isMining: true, needsSignIn: false, hasError: false, dropsClaimed: 0)
        ], swiftBot: nil, exposure: .everywhere), uptimeSeconds: nil)
        XCTAssertEqual(status.state, .ready)
        XCTAssertNil(status.reasonCode)
        XCTAssertEqual(status.components.map(\.id), ["miners"])
    }

    func testRouteIsNotFoundWithoutAnAppProvider() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("RuruStatus-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let manager = SQLiteManager(databaseURL: folder.appendingPathComponent("test.db"))
        try await manager.open()
        let routes = DiscordAPIRoutes(manager: manager, projectionBuilder: DiscordProjectionBuilder(manager: manager),
                                      apiKey: String(repeating: "k", count: 40))
        let router = HTTPRouter()
        await routes.configure(router)
        let missing = await router.handle(HTTPRequest(method: "GET", path: "/.well-known/ruru", headers: [:], body: Data()))
        XCTAssertEqual(missing.statusCode, 404)

        func get(_ exposure: RuruMonitoringStatus.Exposure, headers: [String: String] = [:], from address: String?) async -> Int {
            await routes.setOnRuruStatus { .init(version: "1.45.0", build: "1", miners: [], swiftBot: nil, exposure: exposure) }
            return await router.handle(HTTPRequest(method: "GET", path: "/.well-known/ruru", headers: headers, body: Data(),
                                                   remoteAddress: address)).statusCode
        }
        let offStatus = await get(.off, from: "127.0.0.1")
        XCTAssertEqual(offStatus, 404, "Off by default")
        let lan = await get(.localNetwork, from: "192.168.1.20")
        XCTAssertEqual(lan, 200)
        let tunnel = await get(.localNetwork, headers: ["cf-connecting-ip": "203.0.113.9"], from: "127.0.0.1")
        XCTAssertEqual(tunnel, 404, "The tunnel connects from loopback but is public")
        let forwarded = await get(.localNetwork, headers: ["X-Forwarded-Proto": "https"], from: "127.0.0.1")
        XCTAssertEqual(forwarded, 404)
        let internet = await get(.localNetwork, from: "203.0.113.9")
        XCTAssertEqual(internet, 404)
        let unknownPeer = await get(.localNetwork, from: nil)
        XCTAssertEqual(unknownPeer, 404)
        let everywhere = await get(.everywhere, headers: ["cf-connecting-ip": "203.0.113.9"], from: "127.0.0.1")
        XCTAssertEqual(everywhere, 200)
    }

    func testExposureDefaultsOffAndAddressesClassify() {
        XCTAssertEqual(RuruMonitoringStatus.Exposure(rawValue: "off"), .off)
        for address in ["127.0.0.1", "10.11.1.40", "172.20.0.1", "192.168.0.2", "100.100.1.1", "fd12::1", "fe80::1%en0", "::1"] {
            XCTAssertTrue(RuruMonitoringStatus.Exposure.isLocalAddress(address), address)
        }
        for address in ["8.8.8.8", "172.32.0.1", "2606:4700::1", "localhost.example.com"] {
            XCTAssertFalse(RuruMonitoringStatus.Exposure.isLocalAddress(address), address)
        }
    }
}

private actor LocalCredentialFixture {
    private var credentials: WebLocalCredentials?
    init(_ credentials: WebLocalCredentials?) { self.credentials = credentials }
    func current() -> WebLocalCredentials? { credentials }
    func set(_ credentials: WebLocalCredentials?) { self.credentials = credentials }
}

/// Small deterministic workloads. Compare on the same machine and configuration,
/// without imposing a wall-clock threshold on shared CI runners.
final class RemediationWorkloadTests: XCTestCase {
    func testFragmentedUpload() throws {
        let start = Data("POST /fixture HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n".utf8)
        let part = Data(("400\r\n" + String(repeating: "a", count: 1024) + "\r\n").utf8)
        for _ in 0..<5 {
            var framer = HTTPRequestFramer()
            _ = try framer.append(start)
            for _ in 0..<128 { _ = try framer.append(part) }
            let frame = try XCTUnwrap(framer.append(Data("0\r\n\r\n".utf8)))
            XCTAssertEqual(frame.body.count, 128 * 1024)
        }
    }

    func testCampaignMergeWorkload() {
        let campaigns = (0..<200).map { id in
            Campaign(id: String(id), name: "Fixture", game: Game(id: "g", name: "Game"),
                     startDate: .distantPast, endDate: .distantFuture, drops: [])
        }
        for _ in 0..<20 {
            XCTAssertEqual(CampaignMergeEngine.merge(fresh: campaigns, cached: campaigns, inventory: nil).count, 200)
        }
    }

    func testStateWriteAndConsume() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = SQLiteManager(databaseURL: dir.appendingPathComponent("fixture.db"))
        try await db.open()
        for i in 0..<100 {
            try await db.createOAuthState(String(i), provider: "fixture", createdAt: 1, expiresAt: 10)
            let result = await db.consumeOAuthState(String(i), now: 2)
            XCTAssertEqual(result, "fixture")
        }
        await db.close()
    }
}

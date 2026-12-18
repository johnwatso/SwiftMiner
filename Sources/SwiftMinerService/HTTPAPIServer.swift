import Foundation
import Network
import SwiftMinerCore

// MARK: - HTTP Types

public struct HTTPRequest: Sendable {
    public let method: String
    public let path: String
    public let headers: [String: String]
    public let body: Data
    public let queryParams: [String: String]
    /// The connection's peer IP address. A tunnel or proxy connects from its own
    /// address, so this alone never proves a request is local.
    public let remoteAddress: String?

    public init(method: String, path: String, headers: [String: String], body: Data, queryParams: [String: String] = [:],
                remoteAddress: String? = nil) {
        self.method = method
        self.path = path
        self.headers = headers
        self.body = body
        self.queryParams = queryParams
        self.remoteAddress = remoteAddress
    }

    public func header(_ name: String) -> String? {
        headers[name.lowercased()]
    }
}

public struct HTTPResponse: Sendable {
    public let statusCode: Int
    public let headers: [String: String]
    public let body: Data

    public init(statusCode: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.statusCode = statusCode
        self.headers = headers
        self.body = body
    }

    public static func json<T: Encodable>(_ value: T, statusCode: Int = 200) -> HTTPResponse {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.keyEncodingStrategy = .useDefaultKeys
        let data = (try? encoder.encode(value)) ?? Data()
        let headers = [
            "Content-Type": "application/json",
            "Content-Length": "\(data.count)",
            "Cache-Control": "no-store, no-cache, must-revalidate, max-age=0"
        ]
        return HTTPResponse(statusCode: statusCode, headers: headers, body: data)
    }

    public static func error(code: String, message: String, statusCode: Int) -> HTTPResponse {
        let obj: [String: Any] = ["error": code, "message": message]
        let data = (try? JSONSerialization.data(withJSONObject: obj)) ?? Data()
        let headers = [
            "Content-Type": "application/json",
            "Content-Length": "\(data.count)",
            "Cache-Control": "no-store, no-cache, must-revalidate, max-age=0"
        ]
        return HTTPResponse(statusCode: statusCode, headers: headers, body: data)
    }

    public static func redirect(to location: String, setCookie: String? = nil) -> HTTPResponse {
        var headers = ["Location": location, "Content-Length": "0", "Cache-Control": "no-store", "Referrer-Policy": "no-referrer"]
        if let setCookie { headers["Set-Cookie"] = setCookie }
        return HTTPResponse(statusCode: 302, headers: headers)
    }

    public static func html(_ markup: String, statusCode: Int = 200, setCookie: String? = nil) -> HTTPResponse {
        let data = Data(markup.utf8)
        var headers = [
            "Content-Type": "text/html; charset=utf-8",
            "Content-Length": "\(data.count)",
            // The dashboard renders only data the session owner already controls;
            // a strict CSP keeps the surface minimal regardless.
            "Content-Security-Policy": "default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data: https:; frame-ancestors 'none'; base-uri 'none'; form-action 'self'",
            "X-Content-Type-Options": "nosniff",
            "Referrer-Policy": "no-referrer",
            "X-Frame-Options": "DENY",
            "Cache-Control": "no-store, no-cache, must-revalidate, max-age=0"
        ]
        if let setCookie { headers["Set-Cookie"] = setCookie }
        return HTTPResponse(statusCode: statusCode, headers: headers, body: data)
    }

    public static let notFound = HTTPResponse.error(code: "not_found", message: "Resource not found.", statusCode: 404)
    public static let methodNotAllowed = HTTPResponse.error(code: "method_not_allowed", message: "Method not allowed.", statusCode: 405)
    public static let unauthorized = HTTPResponse.error(code: "unauthorized", message: "Invalid or missing Authorization header.", statusCode: 401)
    public static let badRequest = HTTPResponse.error(code: "bad_request", message: "Bad request.", statusCode: 400)
    public static let payloadTooLarge = HTTPResponse.error(code: "payload_too_large", message: "Request body is too large.", statusCode: 413)
    public static let requestHeaderFieldsTooLarge = HTTPResponse.error(code: "headers_too_large", message: "Request headers are too large.", statusCode: 431)
}

// MARK: - Bounded request framing

enum HTTPRequestFramingError: Error, Equatable {
    case headersTooLarge
    case malformedHeaders
    case invalidContentLength
    case bodyTooLarge
}

struct HTTPRequestFrame: Equatable {
    let requestLine: String?
    let headers: [String: String]
    let body: Data
}

/// Incrementally frames one HTTP/1.1 request while keeping unauthenticated input bounded.
/// The dashboard can listen on LAN interfaces, so limits are enforced before route auth runs.
struct HTTPRequestFramer {
    static let defaultMaximumHeaderBytes = 64 * 1024
    static let defaultMaximumBodyBytes = 1024 * 1024

    private let maximumHeaderBytes: Int
    private let maximumBodyBytes: Int
    private var buffer = Data()
    private var bodyStart: Int?
    private var expectedBodyBytes: Int?
    private var requestLine: String?
    private var headers: [String: String] = [:]
    private var headerEnd = 0
    private var isChunked = false

    init(
        maximumHeaderBytes: Int = Self.defaultMaximumHeaderBytes,
        maximumBodyBytes: Int = Self.defaultMaximumBodyBytes
    ) {
        self.maximumHeaderBytes = max(1, maximumHeaderBytes)
        self.maximumBodyBytes = max(0, maximumBodyBytes)
    }

    mutating func append(_ data: Data) throws -> HTTPRequestFrame? {
        buffer.append(data)

        if bodyStart == nil {
            guard let headerRange = buffer.range(of: Data("\r\n\r\n".utf8)) else {
                if buffer.count > maximumHeaderBytes {
                    throw HTTPRequestFramingError.headersTooLarge
                }
                return nil
            }

            guard headerRange.upperBound <= maximumHeaderBytes else {
                throw HTTPRequestFramingError.headersTooLarge
            }
            headerEnd = headerRange.upperBound
            guard let headerString = String(
                data: buffer.subdata(in: 0..<headerRange.upperBound),
                encoding: .utf8
            ) else {
                throw HTTPRequestFramingError.malformedHeaders
            }

            let lines = headerString.split(separator: "\r\n", omittingEmptySubsequences: false)
            requestLine = lines.first.map(String.init)
            for line in lines.dropFirst() where !line.isEmpty {
                let text = String(line)
                guard let colonIndex = text.firstIndex(of: ":") else {
                    throw HTTPRequestFramingError.malformedHeaders
                }
                let key = String(text[..<colonIndex]).trimmingCharacters(in: .whitespaces).lowercased()
                let value = String(text[text.index(after: colonIndex)...]).trimmingCharacters(in: .whitespaces)
                guard !key.isEmpty else {
                    throw HTTPRequestFramingError.malformedHeaders
                }
                if key == "content-length", headers[key] != nil {
                    throw HTTPRequestFramingError.invalidContentLength
                }
                if (key == "host" || key == "transfer-encoding"), headers[key] != nil {
                    throw HTTPRequestFramingError.malformedHeaders
                }
                headers[key] = value
            }

            // A proxy in front of the dashboard (the Cloudflare tunnel) re-sends a
            // body of unknown length, such as an empty POST from Chromium over
            // HTTP/2, as `Transfer-Encoding: chunked`. Only plain `chunked` is
            // understood, and never alongside Content-Length, so the framing of a
            // request can't be read two ways.
            if let transferEncoding = headers["transfer-encoding"] {
                guard transferEncoding.lowercased() == "chunked", headers["content-length"] == nil else {
                    throw HTTPRequestFramingError.malformedHeaders
                }
                bodyStart = headerRange.upperBound
                isChunked = true
            }
        }

        if isChunked, let bodyStart {
            guard let body = try decodeChunkedBody(from: bodyStart) else { return nil }
            var framedHeaders = headers
            framedHeaders["transfer-encoding"] = nil
            framedHeaders["content-length"] = String(body.count)
            return HTTPRequestFrame(requestLine: requestLine, headers: framedHeaders, body: body)
        }

        if bodyStart == nil {
            let contentLength: Int
            if let rawLength = headers["content-length"] {
                guard let parsed = Int(rawLength), parsed >= 0 else {
                    throw HTTPRequestFramingError.invalidContentLength
                }
                contentLength = parsed
            } else {
                contentLength = 0
            }
            guard contentLength <= maximumBodyBytes else {
                throw HTTPRequestFramingError.bodyTooLarge
            }

            bodyStart = headerEnd
            expectedBodyBytes = contentLength
        }

        guard let bodyStart, let expectedBodyBytes else { return nil }
        let receivedBodyBytes = buffer.count - bodyStart
        guard receivedBodyBytes >= expectedBodyBytes else { return nil }

        let bodyEnd = bodyStart + expectedBodyBytes
        return HTTPRequestFrame(
            requestLine: requestLine,
            headers: headers,
            body: buffer.subdata(in: bodyStart..<bodyEnd)
        )
    }

    /// The decoded body once the terminating chunk and trailers have arrived,
    /// or nil while more bytes are needed. Chunk extensions and trailer fields
    /// are read past and dropped.
    private func decodeChunkedBody(from start: Int) throws -> Data? {
        let crlf = Data("\r\n".utf8)
        let maximumLineBytes = 1024
        // Chunk framing and trailers cost bytes the decoded size doesn't count;
        // cap the raw stream too so a trickle of tiny chunks can't grow it forever.
        guard buffer.count - start <= maximumBodyBytes * 2 + 64 * 1024 else {
            throw HTTPRequestFramingError.bodyTooLarge
        }
        var body = Data()
        var cursor = start

        func line(at index: Int) throws -> (text: String, next: Int)? {
            guard let end = buffer.range(of: crlf, in: index..<buffer.count) else {
                if buffer.count - index > maximumLineBytes { throw HTTPRequestFramingError.malformedHeaders }
                return nil
            }
            guard end.lowerBound - index <= maximumLineBytes,
                  let text = String(data: buffer.subdata(in: index..<end.lowerBound), encoding: .utf8) else {
                throw HTTPRequestFramingError.malformedHeaders
            }
            return (text, end.upperBound)
        }

        while true {
            guard let sizeLine = try line(at: cursor) else { return nil }
            let sizeText = sizeLine.text.split(separator: ";", maxSplits: 1).first.map {
                $0.trimmingCharacters(in: .whitespaces)
            } ?? ""
            guard !sizeText.isEmpty, sizeText.count <= 8,
                  sizeText.allSatisfy(\.isHexDigit),
                  let size = Int(sizeText, radix: 16) else {
                throw HTTPRequestFramingError.malformedHeaders
            }
            cursor = sizeLine.next

            if size == 0 {
                // Trailer fields, if any, end with an empty line.
                while true {
                    guard let trailer = try line(at: cursor) else { return nil }
                    cursor = trailer.next
                    if trailer.text.isEmpty { return body }
                }
            }

            guard body.count + size <= maximumBodyBytes else {
                throw HTTPRequestFramingError.bodyTooLarge
            }
            guard buffer.count >= cursor + size + crlf.count else { return nil }
            body.append(buffer.subdata(in: cursor..<(cursor + size)))
            cursor += size
            guard buffer.subdata(in: cursor..<(cursor + crlf.count)) == crlf else {
                throw HTTPRequestFramingError.malformedHeaders
            }
            cursor += crlf.count
        }
    }
}

// MARK: - Router

public struct HTTPRoute: Sendable {
    public let method: String
    public let pattern: String
    public let handler: @Sendable (HTTPRequest, [String: String]) async -> HTTPResponse

    public init(method: String, pattern: String, handler: @escaping @Sendable (HTTPRequest, [String: String]) async -> HTTPResponse) {
        self.method = method
        self.pattern = pattern
        self.handler = handler
    }
}

public actor HTTPRouter {
    private var routes: [HTTPRoute] = []

    public init() {}

    public func register(_ route: HTTPRoute) {
        routes.append(route)
    }

    public func handle(_ request: HTTPRequest) async -> HTTPResponse {
        // Monitors probe these two public routes with HEAD. Keep the GET
        // headers, including Content-Length, without running any login flows.
        let probe = request.method == "HEAD" && (request.path == "/health" || request.path == "/")
        let method = probe ? "GET" : request.method.uppercased()
        for route in routes {
            guard route.method.uppercased() == method else { continue }
            if let params = match(pattern: route.pattern, path: request.path) {
                let response = await route.handler(request, params)
                if probe { return HTTPResponse(statusCode: response.statusCode, headers: response.headers) }
                return response
            }
        }
        return .notFound
    }

    private func match(pattern: String, path: String) -> [String: String]? {
        let patternParts = pattern.split(separator: "/").map(String.init)
        let pathParts = path.split(separator: "/").map(String.init)

        guard patternParts.count == pathParts.count else { return nil }

        var params: [String: String] = [:]
        for (p, v) in zip(patternParts, pathParts) {
            if p.hasPrefix(":") {
                let key = String(p.dropFirst())
                params[key] = v
            } else if p != v {
                return nil
            }
        }
        return params
    }
}

// MARK: - Server

public actor HTTPAPIServer {
    private let requestReadTimeout: TimeInterval
    private let maximumConnections: Int
    private var connections: [UUID: NWConnection] = [:]
    var listeningPort: UInt16? { listener?.port?.rawValue }
    var activeConnectionCount: Int { connections.count }
    private let port: UInt16
    private let router: HTTPRouter
    private var listener: NWListener?
    private let apiKey: String
    private let publicPathPrefixes: [String]
    private let publicExactPaths: Set<String>
    private let allowLANAccess: Bool
    private var isRunning = false

    /// - Parameters:
    ///   - publicPathPrefixes: paths under these prefixes bypass the shared
    ///     Bot-key check and must enforce their own authentication (e.g. session
    ///     cookies for the web dashboard). A prefix is matched with `hasPrefix`,
    ///     so never pass `"/"` here — use `publicExactPaths` for the root.
    ///   - publicExactPaths: paths that bypass the Bot-key check only on an
    ///     exact match (e.g. `"/"` for the landing page).
    ///
    ///   Both default to empty, so the only unauthenticated path remains
    ///   `/health` — behaviour is identical to before when the web dashboard is
    ///   not configured.
    public init(
        port: UInt16,
        apiKey: String,
        router: HTTPRouter,
        publicPathPrefixes: [String] = [],
        publicExactPaths: Set<String> = [],
        maximumConnections: Int = 128,
        requestReadTimeout: TimeInterval = 15,
        allowLANAccess: Bool = false
    ) {
        self.port = port
        self.maximumConnections = max(1, maximumConnections)
        self.requestReadTimeout = max(0.1, requestReadTimeout)
        self.apiKey = apiKey
        self.router = router
        self.publicPathPrefixes = publicPathPrefixes.filter { $0 != "/" }
        self.publicExactPaths = publicExactPaths
        self.allowLANAccess = allowLANAccess
    }

    public func start() async throws {
        guard !isRunning else { return }
        guard let nwPort = port == 0 ? NWEndpoint.Port.any : NWEndpoint.Port(rawValue: port) else {
            throw NSError(domain: "HTTPAPIServer", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid port"])
        }
        let parameters = NWParameters.tcp
        if let tcp = parameters.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.connectionTimeout = 5
        }
        if !allowLANAccess {
            parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: nwPort)
        }
        // A required endpoint already supplies the port. Passing on: as well
        // tries to override it and fails with EINVAL for the app's fixed port.
        let listener = try allowLANAccess
            ? NWListener(using: parameters, on: nwPort)
            : NWListener(using: parameters)
        self.listener = listener

        listener.newConnectionHandler = { [weak self] connection in
            guard let self = self else {
                connection.cancel()
                return
            }
            Task { await self.acceptConnection(connection) }
        }

        // Wait for the listener to actually bind (or fail) before returning so callers
        // know whether the port is live.
        let resumeOnce = ResumeOnce()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    resumeOnce.resume(continuation, with: .success(()))
                case .failed(let error):
                    resumeOnce.resume(continuation, with: .failure(error))
                case .cancelled:
                    resumeOnce.resume(continuation, with: .failure(NSError(domain: "HTTPAPIServer", code: 2, userInfo: [NSLocalizedDescriptionKey: "Listener cancelled before ready"])))
                default:
                    break
                }
            }
            listener.start(queue: .global())
        }

        // Replace the bind-time handler with a long-lived one that just logs.
        listener.stateUpdateHandler = { [port] state in
            switch state {
            case .failed(let error):
                print("[HTTPAPIServer] Listener failed after start: \(error)")
            case .cancelled:
                print("[HTTPAPIServer] Listener cancelled (port \(port))")
            default:
                break
            }
        }
        isRunning = true
        print("[HTTPAPIServer] Listening on port \(port)")
    }

    public func stop() {
        listener?.cancel()
        listener = nil
        isRunning = false
        for connection in connections.values { connection.cancel() }
        connections.removeAll()
    }

    private func acceptConnection(_ connection: NWConnection) async {
        guard isRunning, connections.count < maximumConnections else {
            connection.cancel()
            return
        }
        let id = UUID()
        connections[id] = connection
        defer { connections.removeValue(forKey: id); connection.cancel() }
        connection.start(queue: .global())
        await handleConnection(connection)
    }

    /// One deadline covers the complete request; receiving another byte cannot
    /// restart it. This prevents slow clients holding every connection slot.
    private nonisolated static func readRequest(_ connection: NWConnection) async throws -> HTTPRequestFrame? {
        var framer = HTTPRequestFramer()
        while true {
            try Task.checkCancellation()
            let data = try await receiveChunk(from: connection)
            if data.isEmpty { return nil }
            if let frame = try framer.append(data) { return frame }
        }
    }

    private func handleConnection(_ connection: NWConnection) async {
        do {
            if let frame = try await withRuntimeTimeout(operationName: "HTTP request read", seconds: requestReadTimeout, operation: {
                try await Self.readRequest(connection)
            }) {
                await processRequest(connection: connection, requestLine: frame.requestLine, headers: frame.headers, body: frame.body)
            }
        } catch HTTPRequestFramingError.headersTooLarge {
            await sendResponse(connection, .requestHeaderFieldsTooLarge)
        } catch HTTPRequestFramingError.bodyTooLarge {
            await sendResponse(connection, .payloadTooLarge)
        } catch HTTPRequestFramingError.invalidContentLength, HTTPRequestFramingError.malformedHeaders {
            await sendResponse(connection, .badRequest)
        } catch {
            connection.cancel()
        }
    }

    private nonisolated static func receiveChunk(from connection: NWConnection) async throws -> Data {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume(returning: data ?? Data())
                    }
                }
            }
        } onCancel: {
            connection.cancel()
        }
    }

    private func processRequest(connection: NWConnection, requestLine: String?, headers: [String: String], body: Data) async {
        defer { connection.cancel() }

        guard let requestLine = requestLine else {
            await sendResponse(connection, .badRequest)
            return
        }

        guard let request = Self.parseRequest(requestLine: requestLine, headers: headers, body: body,
                                              remoteAddress: Self.peerAddress(of: connection)) else {
            await sendResponse(connection, .badRequest)
            return
        }
        let path = request.path

        // Auth check for Bot endpoints. `/health` and any explicitly-registered
        // public prefix (web dashboard OAuth + session routes) bypass the shared
        // Bot-key gate; those routes authenticate themselves per-request.
        if !isPublicPath(path) {
            guard let auth = request.header("authorization"),
                  WebSecurity.constantTimeEquals(auth, "Bot \(apiKey)") else {
                await sendResponse(connection, .unauthorized)
                return
            }
        }

        let response = await router.handle(request)
        await sendResponse(connection, response)
    }

    /// Validate origin-form request targets before authentication or routing.
    static func parseRequest(requestLine: String, headers: [String: String], body: Data,
                             remoteAddress: String? = nil) -> HTTPRequest? {
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[2] == "HTTP/1.1" || parts[2] == "HTTP/1.0",
              !parts[0].isEmpty else { return nil }
        let target = parts[1]
        guard target.hasPrefix("/"), !target.hasPrefix("//"),
              !target.contains("#"), !target.contains("\\"),
              !target.unicodeScalars.contains(where: { $0.value <= 32 || $0.value == 127 }) else { return nil }
        let components = target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        var query: [String: String] = [:]
        if components.count == 2 {
            for pair in components[1].split(separator: "&") {
                let fields = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard let key = fields[0].removingPercentEncoding, !key.isEmpty else { return nil }
                let rawValue = fields.count == 2 ? String(fields[1]) : ""
                guard let value = rawValue.removingPercentEncoding else { return nil }
                query[key] = value
            }
        }
        return HTTPRequest(method: String(parts[0]), path: String(components[0]), headers: headers,
                           body: body, queryParams: query, remoteAddress: remoteAddress)
    }

    private static func peerAddress(of connection: NWConnection) -> String? {
        guard case .hostPort(let host, _) = connection.endpoint else { return nil }
        switch host {
        case .ipv4(let address): return "\(address)"
        case .ipv6(let address): return "\(address)"
        case .name(let name, _): return name
        @unknown default: return nil
        }
    }

    private func isPublicPath(_ path: String) -> Bool {
        Self.isPublicPath(path, prefixes: publicPathPrefixes, exactPaths: publicExactPaths)
    }

    public static func isPublicPath(_ path: String, prefixes: [String], exactPaths: Set<String>) -> Bool {
        if path == "/health" || path.hasPrefix("/health/") { return true }
        // Ruru's enhanced-monitoring status: counts and states only, never account data.
        if path == RuruMonitoringStatus.path { return true }
        if exactPaths.contains(path) { return true }
        for prefix in prefixes where path == prefix || path.hasPrefix(prefix + "/") {
            return true
        }
        return false
    }

    private func sendResponse(_ connection: NWConnection, _ response: HTTPResponse) async {
        let statusText = HTTPStatusText.forCode(response.statusCode)
        var httpString = "HTTP/1.1 \(response.statusCode) \(statusText)\r\n"
        for (key, value) in response.headers {
            httpString += "\(key): \(value)\r\n"
        }
        httpString += "Connection: close\r\n"
        httpString += "\r\n"

        var data = Data(httpString.utf8)
        data.append(response.body)

        let responseData = data
        try? await withRuntimeTimeout(operationName: "HTTP response write", seconds: 15) {
            await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    connection.send(content: responseData, completion: .contentProcessed { _ in continuation.resume() })
                }
            } onCancel: {
                connection.cancel()
            }
        }
    }
}

private enum HTTPStatusText {
    static func forCode(_ code: Int) -> String {
        switch code {
        case 200: return "OK"
        case 201: return "Created"
        case 204: return "No Content"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 409: return "Conflict"
        case 413: return "Payload Too Large"
        case 429: return "Too Many Requests"
        case 431: return "Request Header Fields Too Large"
        case 500: return "Internal Server Error"
        default: return "Unknown"
        }
    }
}

// MARK: - Resume-once helper

private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var resumed = false

    func resume(_ continuation: CheckedContinuation<Void, Error>, with result: Result<Void, Error>) {
        lock.lock()
        let alreadyResumed = resumed
        resumed = true
        lock.unlock()
        guard !alreadyResumed else { return }
        switch result {
        case .success: continuation.resume()
        case .failure(let error): continuation.resume(throwing: error)
        }
    }
}

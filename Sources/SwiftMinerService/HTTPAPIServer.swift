import Foundation
import Network
import os
import SwiftMinerCore

private func validFieldName(_ name: String) -> Bool {
    !name.isEmpty && name.utf8.allSatisfy {
        switch $0 {
        case 48...57, 65...90, 97...122: return true
        default: return "!#$%&'*+-.^_`~|".utf8.contains($0)
        }
    }
}

private func validFieldValue(_ value: String) -> Bool {
    value.utf8.allSatisfy { $0 == 9 || ($0 >= 32 && $0 != 127) }
}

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

    /// The router strips the body for HEAD probes, preserving GET's length.
    /// All other responses are framed from the actual bytes sent.
    func serialized(head: Bool = false) -> Data {
        let bodyAllowed = statusCode >= 200 && statusCode != 204 && statusCode != 304
        var lines = "HTTP/1.1 \(statusCode) \(HTTPStatusText.forCode(statusCode))\r\n"
        var length = body.count
        for (key, value) in headers where validFieldName(key) && validFieldValue(value) {
            switch key.lowercased() {
            case "content-length":
                if head, body.isEmpty, let parsed = Int(value), parsed >= 0 { length = parsed }
            case "transfer-encoding", "connection":
                continue
            default:
                lines += "\(key): \(value)\r\n"
            }
        }
        if bodyAllowed { lines += "Content-Length: \(length)\r\n" }
        lines += "Connection: close\r\n\r\n"
        var data = Data(lines.utf8)
        if bodyAllowed && !head { data.append(body) }
        return data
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
    private enum ChunkPhase {
        case size, payload(Int), trailers
    }
    private var chunkPhase: ChunkPhase?
    private var chunkCursor = 0
    private var decodedBody = Data()

    init(
        maximumHeaderBytes: Int = Self.defaultMaximumHeaderBytes,
        maximumBodyBytes: Int = Self.defaultMaximumBodyBytes
    ) {
        self.maximumHeaderBytes = max(1, maximumHeaderBytes)
        self.maximumBodyBytes = max(0, maximumBodyBytes)
    }

    mutating func append(_ data: Data) throws -> HTTPRequestFrame? {
        // A delimiter split between reads can start up to three bytes before this append.
        let headerSearchStart = max(0, buffer.count - 3)
        buffer.append(data)

        if bodyStart == nil {
            guard let headerRange = buffer.range(of: Data("\r\n\r\n".utf8), in: headerSearchStart..<buffer.count) else {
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
                let key = String(text[..<colonIndex]).lowercased()
                let value = String(text[text.index(after: colonIndex)...]).trimmingCharacters(in: .whitespaces)
                guard validFieldName(key), validFieldValue(value) else {
                    throw HTTPRequestFramingError.malformedHeaders
                }
                if key == "content-length", headers[key] != nil {
                    throw HTTPRequestFramingError.invalidContentLength
                }
                if headers[key] == nil {
                    headers[key] = value
                } else {
                    switch key {
                    case "host", "transfer-encoding", "authorization", "content-type", WebDashboardConfig.csrfHeaderName:
                        throw HTTPRequestFramingError.malformedHeaders
                    case "cookie":
                        headers[key]?.append("; " + value)
                    default:
                        headers[key]?.append(", " + value)
                    }
                }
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
                chunkCursor = headerRange.upperBound
                chunkPhase = .size
            }
        }

        if chunkPhase != nil, let bodyStart {
            guard let body = try decodeChunkedBody(from: bodyStart) else { return nil }
            var framedHeaders = headers
            framedHeaders["transfer-encoding"] = nil
            framedHeaders["content-length"] = String(body.count)
            return HTTPRequestFrame(requestLine: requestLine, headers: framedHeaders, body: body)
        }

        if bodyStart == nil {
            let contentLength: Int
            if let rawLength = headers["content-length"] {
                guard rawLength.utf8.allSatisfy({ (48...57).contains($0) }), let parsed = Int(rawLength) else {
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
    private mutating func decodeChunkedBody(from start: Int) throws -> Data? {
        let crlf = Data("\r\n".utf8)
        let maximumLineBytes = 1024
        // Chunk framing and trailers cost bytes the decoded size doesn't count;
        // cap the raw stream too so a trickle of tiny chunks can't grow it forever.
        guard buffer.count - start <= maximumBodyBytes * 2 + 64 * 1024 else {
            throw HTTPRequestFramingError.bodyTooLarge
        }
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

        // Keep completed chunks and trailers across reads. Only an incomplete,
        // bounded line can be scanned again, never the whole upload.
        while let phase = chunkPhase {
            switch phase {
            case .size:
                guard let sizeLine = try line(at: chunkCursor) else { return nil }
                let text = sizeLine.text.prefix(while: { $0 != ";" }).trimmingCharacters(in: .whitespaces)
                guard !text.isEmpty, text.count <= 8, text.allSatisfy(\.isHexDigit),
                      let size = Int(text, radix: 16) else {
                    throw HTTPRequestFramingError.malformedHeaders
                }
                guard decodedBody.count + size <= maximumBodyBytes else {
                    throw HTTPRequestFramingError.bodyTooLarge
                }
                chunkCursor = sizeLine.next
                chunkPhase = size == 0 ? .trailers : .payload(size)
            case .payload(let size):
                let end = chunkCursor + size
                guard buffer.count >= end + 2 else { return nil }
                guard buffer[end] == 13, buffer[end + 1] == 10 else {
                    throw HTTPRequestFramingError.malformedHeaders
                }
                decodedBody.append(buffer[chunkCursor..<end])
                chunkCursor = end + 2
                chunkPhase = .size
            case .trailers:
                guard let trailer = try line(at: chunkCursor) else { return nil }
                chunkCursor = trailer.next
                if trailer.text.isEmpty { return decodedBody }
            }
        }
        return nil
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
    private var pendingStart: CheckedContinuation<Void, Error>?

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
        if pendingStart != nil { throw POSIXError(.EINPROGRESS) }
        guard listener == nil else { return }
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

        // Bound queued tasks as well as active reads. Each listener owns its
        // slots so an old callback cannot debit a newly started server.
        let slots = OSAllocatedUnfairLock(initialState: maximumConnections)
        listener.newConnectionHandler = { [weak self, weak listener] connection in
            let admitted = slots.withLock { available in
                guard available > 0 else { return false }
                available -= 1
                return true
            }
            guard admitted, let self, let listener else {
                connection.cancel()
                return
            }
            Task {
                defer { slots.withLock { $0 += 1 } }
                await self.acceptConnection(connection, from: listener)
            }
        }

        // Keep one handler from bind to shutdown. Actor isolation serializes
        // continuation resumption with stop and terminal listener events.
        try await withCheckedThrowingContinuation { continuation in
            pendingStart = continuation
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                guard let self, let listener else { return }
                Task { await self.listenerChanged(listener, state: state) }
            }
            listener.start(queue: .global())
        }
    }

    private func listenerChanged(_ source: NWListener, state: NWListener.State) {
        guard source === listener else { return }
        switch state {
        case .ready:
            pendingStart?.resume()
            pendingStart = nil
        case .failed(let error):
            pendingStart?.resume(throwing: error)
            pendingStart = nil
            print("[HTTPAPIServer] Listener failed: \(error)")
            stop()
        case .cancelled:
            stop()
        default:
            break
        }
    }

    public func stop() {
        pendingStart?.resume(throwing: CancellationError())
        pendingStart = nil
        listener?.cancel()
        listener = nil
        for connection in connections.values { connection.cancel() }
        connections.removeAll()
    }

    private func acceptConnection(_ connection: NWConnection, from source: NWListener) async {
        guard source === listener else {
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
                await sendResponse(connection, .unauthorized, head: request.method == "HEAD")
                return
            }
        }

        let response = await router.handle(request)
        await sendResponse(connection, response, head: request.method == "HEAD")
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

    private func sendResponse(_ connection: NWConnection, _ response: HTTPResponse, head: Bool = false) async {
        let responseData = response.serialized(head: head)
        try? await withRuntimeTimeout(operationName: "HTTP response write", seconds: 15) {
            await withTaskCancellationHandler {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    connection.send(content: responseData, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in continuation.resume() })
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
        case 302: return "Found"
        case 303: return "See Other"
        case 304: return "Not Modified"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 409: return "Conflict"
        case 410: return "Gone"
        case 413: return "Payload Too Large"
        case 429: return "Too Many Requests"
        case 431: return "Request Header Fields Too Large"
        case 500: return "Internal Server Error"
        case 502: return "Bad Gateway"
        case 503: return "Service Unavailable"
        default: return "Unknown"
        }
    }
}

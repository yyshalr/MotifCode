import Darwin
import Foundation
import Network
import Security

public final class MotifMCPServer: @unchecked Sendable {
    private static let protocolVersion = "2025-03-26"
    private static let appName = "Motif Code"
    private static let headerLimit = 32 * 1024
    private static let bodyLimit = 8 * 1024 * 1024

    private let queue = DispatchQueue(label: "MotifMCPServer")
    private let queueKey = DispatchSpecificKey<UInt8>()
    private let callbackQueue = DispatchQueue(label: "MotifMCPServer.status")
    private let preferredPort: UInt16
    private let runtimeFileURL: URL?
    private let requireAuth: Bool
    private let onStatusChange: (@Sendable (MotifMCPServerStatus) -> Void)?

    // All mutable server state is confined to queue.
    private var listener: NWListener?
    private var handler: (any MotifMCPToolHandler)?
    private var tools: [MotifMCPToolDefinition] = []
    private var starters: [CheckedContinuation<MotifMCPRuntimeDescriptor, any Error>] = []
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var streams: [ObjectIdentifier: String] = [:]
    private var sessions: [String: MotifMCPSessionInfo] = [:]
    private var status: MotifMCPServerStatus = .off
    private var descriptor: MotifMCPRuntimeDescriptor?

    public init(
        preferredPort: UInt16 = 48215,
        runtimeFileURL: URL? = MotifMCPServer.defaultRuntimeFileURL(),
        requireAuth: Bool = true,
        onStatusChange: (@Sendable (MotifMCPServerStatus) -> Void)? = nil
    ) {
        self.preferredPort = preferredPort
        self.runtimeFileURL = runtimeFileURL
        self.requireAuth = requireAuth
        self.onStatusChange = onStatusChange
        queue.setSpecific(key: queueKey, value: 1)
    }

    deinit { stop() }

    public static func defaultRuntimeFileURL() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Application Support/MotifCode/mcp-runtime.json")
    }

    public var currentStatus: MotifMCPServerStatus { synchronized { status } }
    public var currentDescriptor: MotifMCPRuntimeDescriptor? { synchronized { descriptor } }

    public func start(handler: any MotifMCPToolHandler) async throws -> MotifMCPRuntimeDescriptor {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                if let descriptor = self.descriptor {
                    continuation.resume(returning: descriptor)
                    return
                }
                self.starters.append(continuation)
                guard self.starters.count == 1 else { return }
                self.handler = handler
                self.listen(on: self.preferredPort)
            }
        }
    }

    public func stop() {
        synchronized {
            tearDown(error: CancellationError())
            updateStatus(.off)
        }
    }

    private func synchronized<Value>(_ operation: () -> Value) -> Value {
        if DispatchQueue.getSpecific(key: queueKey) != nil { return operation() }
        return queue.sync(execute: operation)
    }

    private func listen(on port: UInt16) {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(
            host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port) ?? .any
        )
        do {
            let candidate = try NWListener(using: parameters)
            listener = candidate
            candidate.stateUpdateHandler = { [weak self, weak candidate] state in
                guard let self, let candidate, self.listener === candidate else { return }
                switch state {
                case .ready: self.preparePublication(for: candidate)
                case .waiting(let error) where self.descriptor == nil:
                    self.handleListenerError(error, port: port)
                case .failed(let error): self.handleListenerError(error, port: port)
                default: break
                }
            }
            candidate.newConnectionHandler = { [weak self, weak candidate] connection in
                guard let self, let candidate, self.listener === candidate else {
                    connection.cancel()
                    return
                }
                self.accept(connection)
            }
            candidate.start(queue: queue)
        } catch {
            handleListenerError(error, port: port)
        }
    }

    private func handleListenerError(_ error: any Error, port: UInt16) {
        if descriptor == nil, port != 0, (error as? NWError) == .posix(.EADDRINUSE) {
            listener?.cancel()
            listener = nil
            listen(on: 0)
        } else {
            fail(error)
        }
    }

    private func preparePublication(for listener: NWListener) {
        guard descriptor == nil, let handler else { return }
        Task { [weak self, weak listener] in
            let tools = await handler.listTools()
            guard let self, let listener else { return }
            self.queue.async {
                guard self.listener === listener else { return }
                self.publish(listener, tools: tools)
            }
        }
    }

    private func publish(_ listener: NWListener, tools: [MotifMCPToolDefinition]) {
        guard descriptor == nil else { return }
        do {
            guard let port = listener.port?.rawValue, port != 0 else { throw ServerError.missingPort }
            let value = MotifMCPRuntimeDescriptor(
                pid: getpid(),
                url: "http://127.0.0.1:\(port)/mcp",
                port: port,
                token: try Self.randomToken(),
                protocolVersion: Self.protocolVersion,
                startedAt: ISO8601DateFormatter().string(from: Date()),
                appName: Self.appName,
                appVersion: MotifCoreVersion.current,
                toolCount: tools.count
            )
            if let runtimeFileURL { try Self.writeRuntime(value, to: runtimeFileURL) }
            self.tools = tools
            descriptor = value
            refreshStatus()
            let continuations = starters
            starters.removeAll()
            for continuation in continuations { continuation.resume(returning: value) }
        } catch {
            fail(error)
        }
    }

    private func fail(_ error: any Error) {
        tearDown(error: error)
        updateStatus(.error(error.localizedDescription))
    }

    private func tearDown(error: any Error) {
        listener?.cancel()
        listener = nil
        for connection in connections.values { connection.cancel() }
        connections.removeAll()
        streams.removeAll()
        sessions.removeAll()
        handler = nil
        tools.removeAll()
        if let descriptor, let runtimeFileURL,
           let data = try? Data(contentsOf: runtimeFileURL),
           let published = try? JSONDecoder().decode(MotifMCPRuntimeDescriptor.self, from: data),
           published.token == descriptor.token {
            try? FileManager.default.removeItem(at: runtimeFileURL)
        }
        descriptor = nil
        let continuations = starters
        starters.removeAll()
        for continuation in continuations { continuation.resume(throwing: error) }
    }

    private func refreshStatus() {
        guard let descriptor else { return }
        let clients = sessions.values.sorted { $0.connectedAt < $1.connectedAt }
        updateStatus(clients.isEmpty
            ? .waiting(url: descriptor.url, port: descriptor.port)
            : .connected(url: descriptor.url, port: descriptor.port, sessions: clients))
    }

    private func updateStatus(_ value: MotifMCPServerStatus) {
        guard status != value else { return }
        status = value
        if let onStatusChange { callbackQueue.async { onStatusChange(value) } }
    }

    private static func randomToken() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let result = bytes.withUnsafeMutableBytes { buffer in
            SecRandomCopyBytes(kSecRandomDefault, buffer.count, buffer.baseAddress!)
        }
        guard result == errSecSuccess else { throw ServerError.randomToken(result) }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private static func writeRuntime(_ descriptor: MotifMCPRuntimeDescriptor, to url: URL) throws {
        let data = try JSONEncoder().encode(descriptor)
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        // mkstemp keeps the token private before the atomic rename.
        var temporaryPath = Array(directory.appending(path: ".mcp-runtime.XXXXXX").path.utf8CString)
        let fd = mkstemp(&temporaryPath)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer {
            try? handle.close()
            _ = unlink(temporaryPath)
        }
        guard fchmod(fd, 0o600) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        try handle.write(contentsOf: data)
        try handle.close()
        guard rename(temporaryPath, url.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private enum ServerError: LocalizedError {
        case missingPort
        case randomToken(OSStatus)

        var errorDescription: String? {
            switch self {
            case .missingPort: "MCP listener did not provide a port."
            case .randomToken(let code): "Could not generate an MCP authentication token (\(code))."
            }
        }
    }
}

private extension MotifMCPServer {
    struct HTTPRequest: Sendable {
        let method: String
        let path: String
        let headers: [String: String]
        let length: Int

        init?(_ data: Data) {
            guard let text = String(data: data, encoding: .ascii) else { return nil }
            let lines = text.components(separatedBy: "\r\n")
            let start = lines[0].split(separator: " ", omittingEmptySubsequences: false)
            guard start.count == 3, start[2] == "HTTP/1.1", start[1].hasPrefix("/") else { return nil }
            method = String(start[0])
            path = String(start[1])
            var fields: [String: String] = [:]
            for line in lines.dropFirst() {
                guard let colon = line.firstIndex(of: ":") else { return nil }
                let name = line[..<colon].lowercased()
                let field = line[line.index(after: colon)...]
                guard !name.isEmpty, name.utf8.allSatisfy({ byte in
                    (97...122).contains(byte) || (48...57).contains(byte) || "!#$%&'*+-.^`_|~".utf8.contains(byte)
                }), field.utf8.allSatisfy({ $0 == 9 || (32...126).contains($0) }) else { return nil }
                let value = field.trimmingCharacters(in: .whitespaces)
                if let previous = fields[name] {
                    guard !["host", "origin", "authorization", "content-length", "mcp-session-id"].contains(name) else {
                        return nil
                    }
                    fields[name] = previous + ", " + value
                } else {
                    fields[name] = value
                }
            }
            guard fields["transfer-encoding"] == nil else { return nil }
            if let rawLength = fields["content-length"] {
                guard !rawLength.isEmpty, rawLength.utf8.allSatisfy({ (48...57).contains($0) }),
                      let parsedLength = Int(rawLength) else { return nil }
                length = parsedLength
            } else {
                length = 0
            }
            headers = fields
        }

        var hasLocalHost: Bool {
            guard let parts = headers["host"]?.lowercased().split(separator: ":", omittingEmptySubsequences: false),
                  parts.count == 2, Self.isLocalName(parts[0]), !parts[1].isEmpty,
                  parts[1].utf8.allSatisfy({ (48...57).contains($0) }),
                  let port = UInt16(parts[1]), port != 0 else { return false }
            return true
        }

        func allowsOrigin(on port: UInt16) -> Bool {
            guard let origin = headers["origin"] else { return true }
            guard let url = URLComponents(string: origin), url.scheme == "http",
                  let host = url.host?.lowercased(), Self.isLocalName(host[...]),
                  (url.port ?? 80) == Int(port), url.user == nil, url.password == nil,
                  url.path.isEmpty, url.query == nil, url.fragment == nil else { return false }
            return true
        }

        private static func isLocalName(_ name: Substring) -> Bool {
            name == "127.0.0.1" || name == "localhost"
        }
    }

    enum HTTPStatus: String {
        case ok = "200 OK"
        case accepted = "202 Accepted"
        case noContent = "204 No Content"
        case badRequest = "400 Bad Request"
        case unauthorized = "401 Unauthorized"
        case forbidden = "403 Forbidden"
        case notFound = "404 Not Found"
        case methodNotAllowed = "405 Method Not Allowed"
        case payloadTooLarge = "413 Content Too Large"
        case headerTooLarge = "431 Request Header Fields Too Large"
        case internalError = "500 Internal Server Error"
    }

    func accept(_ connection: NWConnection) {
        let key = ObjectIdentifier(connection)
        connections[key] = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection else { return }
            switch state {
            case .ready: self.receive(connection)
            case .failed, .cancelled: self.close(connection)
            default: break
            }
        }
        connection.start(queue: queue)
    }

    func receive(_ connection: NWConnection, buffered: Data = Data(), request: HTTPRequest? = nil) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) {
            [weak self, weak connection] data, _, complete, error in
            guard let self, let connection, self.connections[ObjectIdentifier(connection)] != nil else { return }
            guard error == nil else {
                self.close(connection)
                return
            }
            var bytes = buffered
            if let data { bytes.append(data) }
            self.parse(connection, bytes: bytes, request: request, complete: complete)
        }
    }

    func parse(_ connection: NWConnection, bytes: Data, request: HTTPRequest?, complete: Bool) {
        if let request {
            if bytes.count >= request.length {
                route(request, body: Data(bytes.prefix(request.length)), to: connection)
            } else if complete {
                send(.badRequest, to: connection)
            } else {
                receive(connection, buffered: bytes, request: request)
            }
            return
        }

        guard let separator = bytes.range(of: Data([13, 10, 13, 10])) else {
            if bytes.count > Self.headerLimit { send(.headerTooLarge, to: connection) }
            else if complete { close(connection) }
            else { receive(connection, buffered: bytes) }
            return
        }
        guard separator.lowerBound <= Self.headerLimit else {
            send(.headerTooLarge, to: connection)
            return
        }
        guard let parsed = HTTPRequest(Data(bytes[..<separator.lowerBound])) else {
            send(.badRequest, to: connection)
            return
        }
        guard parsed.length <= Self.bodyLimit else {
            send(.payloadTooLarge, to: connection)
            return
        }
        parse(connection, bytes: Data(bytes[separator.upperBound...]), request: parsed, complete: complete)
    }

    func route(_ request: HTTPRequest, body: Data, to connection: NWConnection) {
        guard let descriptor else { close(connection); return }
        guard request.hasLocalHost, request.allowsOrigin(on: descriptor.port) else {
            send(.forbidden, to: connection)
            return
        }
        if request.path == "/health", request.method == "GET" {
            sendJSON([
                "ok": MotifJSONValue.bool(true),
                "app": .string(Self.appName),
                "protocolVersion": .string(Self.protocolVersion),
                "state": .string(sessions.isEmpty ? "waiting" : "connected"),
                "activeSessions": .number(Double(sessions.count))
            ], to: connection)
            return
        }
        guard request.path == "/mcp" else { send(.notFound, to: connection); return }
        var headers: [String: String] = [:]
        if let origin = request.headers["origin"] {
            headers["Access-Control-Allow-Origin"] = origin
            headers["Access-Control-Expose-Headers"] = "Mcp-Session-Id"
            headers["Vary"] = "Origin"
        }
        if request.method == "OPTIONS" {
            headers["Allow"] = "GET, POST, DELETE, OPTIONS"
            headers["Access-Control-Allow-Methods"] = headers["Allow"]
            headers["Access-Control-Allow-Headers"] = "Authorization, Content-Type, Mcp-Session-Id, MCP-Protocol-Version"
            send(.noContent, headers: headers, to: connection)
            return
        }
        guard !requireAuth || Self.authorized(request.headers["authorization"], token: descriptor.token) else {
            headers["WWW-Authenticate"] = "Bearer"
            send(.unauthorized, headers: headers, to: connection)
            return
        }
        let sessionID = request.headers["mcp-session-id"]
        if let sessionID {
            guard sessions[sessionID] != nil else { send(.notFound, headers: headers, to: connection); return }
            sessions[sessionID]?.lastActivityAt = Date()
            refreshStatus()
        }
        switch request.method {
        case "POST":
            post(body, sessionID: sessionID, headers: headers, to: connection)
        case "GET":
            stream(connection, sessionID: sessionID, headers: headers)
        case "DELETE":
            if let sessionID {
                sessions.removeValue(forKey: sessionID)
                for key in streams.filter({ $0.value == sessionID }).keys {
                    if let stream = connections[key] { close(stream) }
                }
                refreshStatus()
            }
            send(.noContent, headers: headers, to: connection)
        default:
            headers["Allow"] = "GET, POST, DELETE, OPTIONS"
            send(.methodNotAllowed, headers: headers, to: connection)
        }
    }

    static func authorized(_ header: String?, token: String) -> Bool {
        guard let header else { return false }
        let supplied = header.utf8
        let expected = "Bearer \(token)".utf8
        guard supplied.count == expected.count else { return false }
        return zip(supplied, expected).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    func stream(_ connection: NWConnection, sessionID: String?, headers: [String: String]) {
        if let sessionID { streams[ObjectIdentifier(connection)] = sessionID }
        var fields = headers
        fields["Content-Type"] = "text/event-stream"
        fields["Cache-Control"] = "no-cache"
        fields["Connection"] = "keep-alive"
        fields["Transfer-Encoding"] = "chunked"
        let event = ": connected\n\n"
        let body = "\(String(event.utf8.count, radix: 16))\r\n\(event)\r\n"
        connection.send(content: Self.head(.ok, fields) + Data(body.utf8), completion: .contentProcessed {
            [weak self, weak connection] error in
            guard let self, let connection else { return }
            if error != nil { self.close(connection); return }
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1024) { [weak self, weak connection] _, _, _, _ in
                if let connection { self?.close(connection) }
            }
        })
    }

    func sendJSON<Value: Encodable>(
        _ value: Value, status: HTTPStatus = .ok, headers: [String: String] = [:], to connection: NWConnection
    ) {
        var fields = headers
        fields["Content-Type"] = "application/json"
        do {
            send(status, headers: fields, body: try JSONEncoder().encode(value), to: connection)
        } catch {
            send(.internalError, headers: headers, to: connection)
        }
    }

    func send(
        _ status: HTTPStatus, headers: [String: String] = [:], body: Data = Data(), to connection: NWConnection
    ) {
        var fields = headers
        fields["Connection"] = "close"
        if status != .noContent { fields["Content-Length"] = String(body.count) }
        connection.send(content: Self.head(status, fields) + body, completion: .contentProcessed {
            [weak self, weak connection] _ in
            if let connection { self?.close(connection) }
        })
    }

    static func head(_ status: HTTPStatus, _ headers: [String: String]) -> Data {
        let lines = headers.map { "\($0.key): \($0.value)\r\n" }.joined()
        return Data("HTTP/1.1 \(status.rawValue)\r\n\(lines)\r\n".utf8)
    }

    func close(_ connection: NWConnection) {
        let key = ObjectIdentifier(connection)
        guard connections.removeValue(forKey: key) != nil else { return }
        streams.removeValue(forKey: key)
        connection.cancel()
    }
}

private extension MotifMCPServer {
    struct RPCResponse: Encodable, Sendable {
        struct Failure: Encodable, Sendable {
            let code: Int
            let message: String
        }

        enum Result: Encodable, Sendable {
            case value(MotifJSONValue)
            case tools([MotifMCPToolDefinition])
            case toolCall(MotifMCPToolCallResult)

            func encode(to encoder: Encoder) throws {
                var container = encoder.singleValueContainer()
                switch self {
                case .value(let value): try container.encode(value)
                case .tools(let tools): try container.encode(["tools": tools])
                case .toolCall(let result): try container.encode(result)
                }
            }
        }

        let jsonrpc = "2.0"
        let id: MotifJSONValue
        var result: Result?
        var error: Failure?
    }

    enum RPCWork: Sendable {
        case immediate(RPCResponse)
        case callTool(MotifJSONValue, String, [String: MotifJSONValue])

        func run(with handler: any MotifMCPToolHandler) async -> RPCResponse {
            switch self {
            case .immediate(let response): response
            case .callTool(let id, let name, let arguments):
                RPCResponse(id: id, result: .toolCall(await handler.callTool(name: name, arguments: arguments)))
            }
        }
    }

    func post(_ body: Data, sessionID: String?, headers: [String: String], to connection: NWConnection) {
        let payload: MotifJSONValue
        do {
            payload = try JSONDecoder().decode(MotifJSONValue.self, from: body)
        } catch {
            let validJSON = (try? JSONSerialization.jsonObject(with: body, options: .fragmentsAllowed)) != nil
            let failure = validJSON
                ? RPCResponse.Failure(code: -32600, message: "Invalid Request")
                : RPCResponse.Failure(code: -32700, message: "Parse error")
            sendJSON(RPCResponse(id: .null, error: failure), status: .badRequest, headers: headers, to: connection)
            return
        }
        guard let handler else { send(.internalError, headers: headers, to: connection); return }

        var activeSession = sessionID
        let work: [RPCWork]
        let isBatch: Bool
        if case .array(let messages) = payload, !messages.isEmpty {
            work = messages.compactMap { prepareRPC($0, sessionID: &activeSession) }
            isBatch = true
        } else {
            work = [prepareRPC(payload, sessionID: &activeSession)].compactMap { $0 }
            isBatch = false
        }
        var responseHeaders = headers
        if activeSession != sessionID { responseHeaders["Mcp-Session-Id"] = activeSession }
        guard !work.isEmpty else {
            send(.accepted, headers: responseHeaders, to: connection)
            return
        }

        let fields = responseHeaders
        Task { [weak self, weak connection] in
            var responses: [RPCResponse] = []
            for item in work { responses.append(await item.run(with: handler)) }
            guard let self, let connection else { return }
            let completed = responses
            self.queue.async {
                guard self.connections[ObjectIdentifier(connection)] != nil else { return }
                if isBatch {
                    self.sendJSON(completed, headers: fields, to: connection)
                } else if let response = completed.first {
                    self.sendJSON(response, headers: fields, to: connection)
                }
            }
        }
    }

    func prepareRPC(_ payload: MotifJSONValue, sessionID: inout String?) -> RPCWork? {
        let invalid = RPCWork.immediate(RPCResponse(
            id: .null, error: .init(code: -32600, message: "Invalid Request")
        ))
        guard case .object(let request) = payload, request["jsonrpc"] == .string("2.0") else { return invalid }
        let id = request["id"]
        switch id {
        case .some(.string), .some(.number), .some(.null), .none: break
        default: return invalid
        }
        guard case .string(let method) = request["method"] else {
            if request["method"] == nil, id != nil, (request["result"] != nil) != (request["error"] != nil) {
                return nil
            }
            return invalid
        }
        guard let id else { return nil }
        let invalidParams = RPCWork.immediate(RPCResponse(
            id: id, error: .init(code: -32602, message: "Invalid params")
        ))
        let params: [String: MotifJSONValue]
        switch request["params"] {
        case .object(let value): params = value
        case nil: params = [:]
        default: return invalidParams
        }

        switch method {
        case "initialize":
            if sessionID == nil {
                let client: [String: MotifJSONValue]
                if case .object(let info) = params["clientInfo"] { client = info }
                else { client = [:] }
                let clientName: String
                if case .string(let name) = client["name"] { clientName = name }
                else { clientName = "MCP client" }
                let clientVersion: String
                if case .string(let version) = client["version"] { clientVersion = version }
                else { clientVersion = "" }
                sessionID = registerSession(name: clientName, version: clientVersion)
            }
            return .immediate(RPCResponse(id: id, result: .value(.object([
                "protocolVersion": .string(Self.protocolVersion),
                "capabilities": .object(["tools": .object(["listChanged": .bool(false)])]),
                "serverInfo": .object(["name": .string("motif-code"), "version": .string(MotifCoreVersion.current)])
            ]))))
        case "ping":
            return .immediate(RPCResponse(id: id, result: .value(.object([:]))))
        case "tools/list":
            return .immediate(RPCResponse(id: id, result: .tools(tools)))
        case "tools/call":
            guard case .string(let name) = params["name"], !name.isEmpty else { return invalidParams }
            let arguments: [String: MotifJSONValue]
            switch params["arguments"] {
            case .object(let value): arguments = value
            case nil: arguments = [:]
            default: return invalidParams
            }
            if sessionID == nil { sessionID = registerSession(name: "MCP client", version: "") }
            return .callTool(id, name, arguments)
        default:
            return .immediate(RPCResponse(id: id, error: .init(code: -32601, message: "Method not found")))
        }
    }

    func registerSession(name: String, version: String) -> String {
        let id = UUID().uuidString
        let now = Date()
        sessions[id] = .init(id: id, clientName: name, clientVersion: version, connectedAt: now, lastActivityAt: now)
        refreshStatus()
        return id
    }
}

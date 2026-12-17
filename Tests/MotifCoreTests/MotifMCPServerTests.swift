import Foundation
import MotifCore
import Testing

@Suite("Native MCP Streamable HTTP", .timeLimit(.minutes(1)))
struct MotifMCPServerTests {
    private struct EchoHandler: MotifMCPToolHandler {
        func listTools() async -> [MotifMCPToolDefinition] {
            [.init(name: "echo", description: "Echo arguments", inputSchema: .object(["type": .string("object")]))]
        }

        func callTool(name: String, arguments: [String: MotifJSONValue]) async -> MotifMCPToolCallResult {
            name == "echo" ? .json(.object(arguments)) : .error("Unknown tool")
        }
    }

    private actor PausedHandler: MotifMCPToolHandler {
        private var resumeListing: CheckedContinuation<Void, Never>?
        private var reportListing: CheckedContinuation<Void, Never>?

        func listTools() async -> [MotifMCPToolDefinition] {
            await withCheckedContinuation { continuation in
                resumeListing = continuation
                reportListing?.resume()
                reportListing = nil
            }
            return []
        }

        func waitUntilListing() async {
            if resumeListing == nil {
                await withCheckedContinuation { reportListing = $0 }
            }
        }

        func releaseListing() {
            resumeListing?.resume()
            resumeListing = nil
        }

        func callTool(name: String, arguments: [String: MotifJSONValue]) async -> MotifMCPToolCallResult {
            .error("Unknown tool")
        }
    }

    @Test func stoppingWhileListingToolsDoesNotPublishAnOldDescriptor() async throws {
        let server = MotifMCPServer(preferredPort: 0, runtimeFileURL: nil)
        defer { server.stop() }
        let paused = PausedHandler()
        let firstStart = Task { try await server.start(handler: paused) }
        await paused.waitUntilListing()
        #expect(server.currentDescriptor == nil)
        server.stop()
        await paused.releaseListing()
        await #expect(throws: CancellationError.self) { try await firstStart.value }

        let handler = EchoHandler()
        let descriptor = try await server.start(handler: handler)
        #expect(descriptor.toolCount == (await handler.listTools()).count)
        #expect(server.currentDescriptor == descriptor)
    }

    @Test func authenticatesAndTracksTheHTTPLifecycle() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let runtime = folder.appending(path: "mcp-runtime.json")
        let server = MotifMCPServer(preferredPort: 0, runtimeFileURL: runtime)
        defer {
            server.stop()
            try? FileManager.default.removeItem(at: folder)
        }
        let handler = EchoHandler()
        let descriptor = try await server.start(handler: handler)
        let handlerToolCount = await handler.listTools().count
        #expect(MotifCoreVersion.current == "2.0.0-swift.5")
        #expect(descriptor.appVersion == MotifCoreVersion.current)
        #expect(descriptor.toolCount == handlerToolCount)
        var published = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: runtime)) as? [String: Any])
        #expect(published.removeValue(forKey: "toolCount") as? Int == handlerToolCount)
        let legacyData = try JSONSerialization.data(withJSONObject: published)
        let legacyDescriptor = try JSONDecoder().decode(MotifMCPRuntimeDescriptor.self, from: legacyData)
        #expect(legacyDescriptor.toolCount == 0)
        #expect(legacyDescriptor.appVersion == descriptor.appVersion)
        let endpoint = try #require(URL(string: descriptor.url))
        #expect(endpoint.host == "127.0.0.1")
        #expect(descriptor.port != 0)
        #expect(descriptor.token.count == 64)
        #expect(Data(descriptor.token.utf8).allSatisfy { (48...57).contains($0) || (97...102).contains($0) })
        #expect(server.currentDescriptor == descriptor)
        #expect(server.currentStatus == .waiting(url: descriptor.url, port: descriptor.port))
        let attributes = try FileManager.default.attributesOfItem(atPath: runtime.path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        #expect(try JSONDecoder().decode(MotifMCPRuntimeDescriptor.self, from: Data(contentsOf: runtime)) == descriptor)

        let health = endpoint.deletingLastPathComponent().appending(path: "health")
        let (healthResponse, healthJSON) = try await request(health)
        #expect(healthResponse.statusCode == 200)
        #expect(healthJSON?["ok"] as? Bool == true)
        #expect(healthJSON?["state"] as? String == "waiting")
        #expect(healthJSON?["activeSessions"] as? Int == 0)

        let ping = #"{"jsonrpc":"2.0","id":1,"method":"ping"}"#
        for token in [nil, "wrong-token"] {
            let (response, _) = try await request(endpoint, method: "POST", token: token, body: ping)
            #expect(response.statusCode == 401)
        }
        let (externalHost, _) = try await request(endpoint, headers: ["Host": "example.org:\(descriptor.port)"])
        #expect(externalHost.statusCode == 403)
        let (externalOrigin, _) = try await request(endpoint, headers: ["Origin": "https://example.org"])
        #expect(externalOrigin.statusCode == 403)
        let (options, _) = try await request(endpoint, method: "OPTIONS")
        #expect(options.statusCode == 204)

        let initialize = #"{"jsonrpc":"2.0","id":2,"method":"initialize","params":{"protocolVersion":"2025-03-26","clientInfo":{"name":"Swift Test","version":"1.2"},"capabilities":{}}}"#
        let (initialized, initializedJSON) = try await request(endpoint, method: "POST", token: descriptor.token, body: initialize)
        #expect(initialized.statusCode == 200)
        let session = try #require(initialized.value(forHTTPHeaderField: "Mcp-Session-Id"))
        let result = try #require(initializedJSON?["result"] as? [String: Any])
        #expect(result["protocolVersion"] as? String == "2025-03-26")
        #expect((result["serverInfo"] as? [String: String])?["name"] == "motif-code")
        #expect((result["serverInfo"] as? [String: String])?["version"] == MotifCoreVersion.current)
        if case .connected(let url, let port, let sessions) = server.currentStatus {
            #expect(url == descriptor.url)
            #expect(port == descriptor.port)
            #expect(sessions.map(\.id) == [session])
            #expect(sessions.first?.clientName == "Swift Test")
            #expect(sessions.first?.clientVersion == "1.2")
        } else {
            Issue.record("Server did not enter the connected state")
        }

        let sessionHeader = ["Mcp-Session-Id": session]
        let notification = #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#
        let (notified, notificationJSON) = try await request(
            endpoint, method: "POST", token: descriptor.token, headers: sessionHeader, body: notification
        )
        #expect(notified.statusCode == 202)
        #expect(notificationJSON == nil)

        let list = #"{"jsonrpc":"2.0","id":"list","method":"tools/list"}"#
        let (listed, listJSON) = try await request(
            endpoint, method: "POST", token: descriptor.token, headers: sessionHeader, body: list
        )
        #expect(listed.statusCode == 200)
        #expect(listJSON?["id"] as? String == "list")
        let tools = (listJSON?["result"] as? [String: Any])?["tools"] as? [[String: Any]]
        #expect(tools?.count == descriptor.toolCount)
        #expect(tools?.first?["name"] as? String == "echo")
        #expect((tools?.first?["inputSchema"] as? [String: String])?["type"] == "object")

        let call = #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"echo","arguments":{"value":"演" }}}"#
        let (called, callJSON) = try await request(
            endpoint, method: "POST", token: descriptor.token, headers: sessionHeader, body: call
        )
        #expect(called.statusCode == 200)
        let toolResult = callJSON?["result"] as? [String: Any]
        #expect(toolResult?["isError"] as? Bool == false)
        let blocks = toolResult?["content"] as? [[String: String]]
        #expect(blocks?.first?["type"] == "text")
        #expect(blocks?.first?["text"] == #"{"value":"演"}"#)

        let (deleted, _) = try await request(endpoint, method: "DELETE", token: descriptor.token, headers: sessionHeader)
        #expect(deleted.statusCode == 204)
        #expect(server.currentStatus == .waiting(url: descriptor.url, port: descriptor.port))
        let (expired, _) = try await request(
            endpoint, method: "POST", token: descriptor.token, headers: sessionHeader, body: call
        )
        #expect(expired.statusCode == 404)

        let (implicit, _) = try await request(endpoint, method: "POST", token: descriptor.token, body: call)
        #expect(implicit.statusCode == 200)
        #expect(implicit.value(forHTTPHeaderField: "Mcp-Session-Id") != nil)
        #expect(server.currentStatus.activeSessionCount == 1)

        server.stop()
        #expect(server.currentStatus == .off)
        #expect(server.currentDescriptor == nil)
        #expect(!FileManager.default.fileExists(atPath: runtime.path))
        do {
            _ = try await request(health)
            Issue.record("Listener still responds after stop")
        } catch let error as URLError {
            #expect(error.code == .cannotConnectToHost)
        }
    }

    @Test func fallsBackFromAnOccupiedPortAndClosesAnOpenEventStream() async throws {
        let first = MotifMCPServer(preferredPort: 0, runtimeFileURL: nil)
        defer { first.stop() }
        let firstDescriptor = try await first.start(handler: EchoHandler())
        let second = MotifMCPServer(preferredPort: firstDescriptor.port, runtimeFileURL: nil, requireAuth: false)
        defer { second.stop() }
        let descriptor = try await second.start(handler: EchoHandler())
        #expect(descriptor.port != firstDescriptor.port)
        let url = try #require(URL(string: descriptor.url))

        var streaming = URLRequest(url: url, timeoutInterval: 5)
        streaming.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        let (bytes, response) = try await URLSession.shared.bytes(for: streaming)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        #expect(response.mimeType == "text/event-stream")
        var iterator = bytes.lines.makeAsyncIterator()
        #expect(try await iterator.next() == ": connected")
        second.stop()
        do {
            while try await iterator.next() != nil {}
        } catch let error as URLError {
            #expect(error.code == .networkConnectionLost || error.code == .cancelled)
        }
    }

    @Test func readsFragmentedBodiesAndReturnsBatchResults() async throws {
        let server = MotifMCPServer(preferredPort: 0, runtimeFileURL: nil, requireAuth: false)
        defer { server.stop() }
        let descriptor = try await server.start(handler: EchoHandler())
        let endpoint = try #require(URL(string: descriptor.url))
        let value = String(repeating: "演", count: 35_000)
        let batch = [
            #"{"jsonrpc":"2.0","method":"notifications/cancelled"}"#,
            #"{"jsonrpc":"2.0","id":4,"method":"unknown"}"#,
            #"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"echo","arguments":{"value":"\#(value)"}}}"#
        ]
        var request = URLRequest(url: endpoint, timeoutInterval: 5)
        request.httpMethod = "POST"
        request.httpBody = Data(("[" + batch.joined(separator: ",") + "]").utf8)
        let (data, response) = try await URLSession.shared.data(for: request)
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        let results = try #require(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        #expect(results.count == 2)
        #expect(results.first?["id"] as? Int == 4)
        #expect((results.first?["error"] as? [String: Any])?["code"] as? Int == -32601)
        let result = results.last?["result"] as? [String: Any]
        let blocks = result?["content"] as? [[String: String]]
        #expect(blocks?.first?["text"] == #"{"value":"\#(value)"}"#)
    }

    @Test func stdioCarriesTheSessionAndReportsAnUnavailableServer() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let runtime = folder.appending(path: "mcp-runtime.json")
        let server = MotifMCPServer(preferredPort: 0, runtimeFileURL: runtime)
        defer {
            server.stop()
            try? FileManager.default.removeItem(at: folder)
        }
        let descriptor = try await server.start(handler: EchoHandler())
        let initialize = #"{"jsonrpc":"2.0","id":6,"method":"initialize","params":{"clientInfo":{"name":"stdio","version":"1"}}}"#
        let call = #"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"echo"}}"#
        let responses = try runStdio([initialize, call], runtime: runtime)
        #expect(responses.compactMap { $0["id"] as? Int } == [6, 7])
        #expect((responses.last?["result"] as? [String: Any])?["isError"] as? Bool == false)
        // EOF closes the initialized session. Losing its ID during the call would leave that session behind.
        #expect(server.currentStatus.activeSessionCount == 0)

        server.stop()
        for staleFile in [false, true] {
            if staleFile { try JSONEncoder().encode(descriptor).write(to: runtime) }
            let offline = try runStdio([call], runtime: runtime)
            #expect(offline.first?["id"] as? Int == 7)
            let error = offline.first?["error"] as? [String: Any]
            #expect((error?["message"] as? String)?.contains("top toolbar") == true)
        }
    }

    private func runStdio(_ messages: [String], runtime: URL) throws -> [[String: Any]] {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let process = Process()
        let input = Pipe()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["node", repository.appending(path: "Tools/motif-mcp-stdio.mjs").path]
        process.environment = ProcessInfo.processInfo.environment.merging(["MOTIF_MCP_RUNTIME_FILE": runtime.path]) {
            _, runtime in runtime
        }
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        try input.fileHandleForWriting.write(contentsOf: Data((messages.joined(separator: "\n") + "\n").utf8))
        try input.fileHandleForWriting.close()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
        return try data.split(separator: 10).map {
            try #require(JSONSerialization.jsonObject(with: Data($0)) as? [String: Any])
        }
    }

    private func request(
        _ url: URL,
        method: String = "GET",
        token: String? = nil,
        headers: [String: String] = [:],
        body: String? = nil
    ) async throws -> (HTTPURLResponse, [String: Any]?) {
        var request = URLRequest(url: url, timeoutInterval: 5)
        request.httpMethod = method
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data(body.utf8)
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        let http = try #require(response as? HTTPURLResponse)
        let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        return (http, json)
    }
}

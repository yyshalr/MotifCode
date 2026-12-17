import Foundation

public enum MotifMCPServerStatus: Sendable, Equatable {
    case off
    case waiting(url: String, port: UInt16)
    case connected(url: String, port: UInt16, sessions: [MotifMCPSessionInfo])
    case error(String)

    public var isRunning: Bool { endpointURL != nil }

    public var endpointURL: String? {
        switch self {
        case .waiting(let url, _), .connected(let url, _, _): url
        case .off, .error: nil
        }
    }

    public var activeSessionCount: Int {
        if case .connected(_, _, let sessions) = self { return sessions.count }
        return 0
    }

    public var displayLabel: String {
        switch self {
        case .off: "Off"
        case .waiting: "Waiting for connection"
        case .connected(_, _, let sessions):
            sessions.count == 1 ? "1 client connected" : "\(sessions.count) clients connected"
        case .error(let message): message
        }
    }
}

public struct MotifMCPSessionInfo: Sendable, Codable, Equatable, Identifiable {
    public let id: String
    public let clientName: String
    public let clientVersion: String
    public let connectedAt: Date
    public var lastActivityAt: Date
}

public struct MotifMCPToolDefinition: Sendable, Codable, Equatable {
    public let name: String
    public let description: String
    public let inputSchema: MotifJSONValue

    public init(name: String, description: String, inputSchema: MotifJSONValue) {
        self.name = name
        self.description = description
        self.inputSchema = inputSchema
    }
}

public struct MotifMCPContentBlock: Sendable, Codable, Equatable {
    public let type: String
    public let text: String

    public init(text: String) {
        self.type = "text"
        self.text = text
    }
}

public struct MotifMCPToolCallResult: Sendable, Codable, Equatable {
    public let content: [MotifMCPContentBlock]
    public let isError: Bool

    public init(content: [MotifMCPContentBlock], isError: Bool = false) {
        self.content = content
        self.isError = isError
    }

    public static func json(_ value: MotifJSONValue, isError: Bool = false) -> Self {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(value) else {
            return .error("Tool result could not be encoded as JSON.")
        }
        return .init(content: [.init(text: String(decoding: data, as: UTF8.self))], isError: isError)
    }

    public static func error(_ message: String) -> Self {
        .init(content: [.init(text: message)], isError: true)
    }
}

public struct MotifMCPRuntimeDescriptor: Sendable, Codable, Equatable {
    public let pid: Int32
    public let url: String
    public let port: UInt16
    public let token: String
    public let protocolVersion: String
    public let startedAt: String
    public let appName: String
    public let appVersion: String
    public let toolCount: Int

    public init(
        pid: Int32, url: String, port: UInt16, token: String, protocolVersion: String, startedAt: String,
        appName: String, appVersion: String, toolCount: Int = 0
    ) {
        self.pid = pid
        self.url = url
        self.port = port
        self.token = token
        self.protocolVersion = protocolVersion
        self.startedAt = startedAt
        self.appName = appName
        self.appVersion = appVersion
        self.toolCount = toolCount
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            pid: try values.decode(Int32.self, forKey: .pid),
            url: try values.decode(String.self, forKey: .url),
            port: try values.decode(UInt16.self, forKey: .port),
            token: try values.decode(String.self, forKey: .token),
            protocolVersion: try values.decode(String.self, forKey: .protocolVersion),
            startedAt: try values.decode(String.self, forKey: .startedAt),
            appName: try values.decode(String.self, forKey: .appName),
            appVersion: try values.decode(String.self, forKey: .appVersion),
            toolCount: try values.decodeIfPresent(Int.self, forKey: .toolCount) ?? 0
        )
    }
}

public protocol MotifMCPToolHandler: Sendable {
    func listTools() async -> [MotifMCPToolDefinition]
    func callTool(name: String, arguments: [String: MotifJSONValue]) async -> MotifMCPToolCallResult
}

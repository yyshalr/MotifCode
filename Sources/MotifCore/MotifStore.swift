import Darwin
import Foundation

public enum MotifJSONValue: Sendable, Codable, Equatable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([Self])
    case object([String: Self])

    public init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        if value.decodeNil() { self = .null }
        else if let bool = try? value.decode(Bool.self) { self = .bool(bool) }
        else if let number = try? value.decode(Double.self) { self = .number(number) }
        else if let string = try? value.decode(String.self) { self = .string(string) }
        else if let array = try? value.decode([Self].self) { self = .array(array) }
        else { self = .object(try value.decode([String: Self].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var value = encoder.singleValueContainer()
        switch self {
        case .null: try value.encodeNil()
        case .bool(let bool): try value.encode(bool)
        case .number(let number): try value.encode(number)
        case .string(let string): try value.encode(string)
        case .array(let array): try value.encode(array)
        case .object(let object): try value.encode(object)
        }
    }
}

public struct MotifStoreSnapshot: Sendable, Codable, Equatable {
    public var schemaVersion: Int
    public var project: [String: MotifJSONValue]
    public var identities: [String: MotifJSONValue]
    public var layers: [String: MotifJSONValue]
    public var history: [MotifJSONValue]
    public var state: [String: MotifJSONValue]

    public init(
        schemaVersion: Int = 1,
        project: [String: MotifJSONValue] = [:],
        identities: [String: MotifJSONValue] = [:],
        layers: [String: MotifJSONValue] = [:],
        history: [MotifJSONValue] = [],
        state: [String: MotifJSONValue] = [:]
    ) {
        self.schemaVersion = schemaVersion
        self.project = project
        self.identities = identities
        self.layers = layers
        self.history = history
        self.state = state
    }

    public func identityRegistry() -> PermanentIdentityRegistry {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let records = identities.compactMapValues { value in
            (try? encoder.encode(value)).flatMap { try? decoder.decode(PermanentIdentityRecord.self, from: $0) }
        }
        if case .string(let value) = project["identitySeed"], let seed = UUID(uuidString: value) {
            return PermanentIdentityRegistry(identities: records, projectSeed: seed)
        }
        return PermanentIdentityRegistry(identities: records)
    }

    public mutating func setIdentityRegistry(_ registry: PermanentIdentityRegistry) throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        project["identitySeed"] = .string(registry.projectSeed.uuidString)
        for (id, record) in registry.exportDictionary() {
            let encoded = try decoder.decode(MotifJSONValue.self, from: encoder.encode(record))
            if case .object(let previous) = identities[id], case .object(let updated) = encoded {
                identities[id] = .object(previous.merging(updated) { _, new in new })
            } else {
                identities[id] = encoded
            }
        }
    }

    fileprivate var fields: [(String, MotifJSONValue)] {
        [
            ("project", .object(project)), ("identities", .object(identities)),
            ("layers", .object(layers)), ("history", .array(history)), ("state", .object(state))
        ]
    }
}

public enum MotifStoreError: Error, Sendable, Codable, Equatable {
    case unsafePath(String)
    case invalidMetadata(String)
    case unknownCache(String)
}

public struct MotifStore: Sendable {
    public let projectRoot: URL
    public var metadataURL: URL { projectRoot.appending(path: ".motif", directoryHint: .isDirectory) }
    public var cacheURL: URL { metadataURL.appending(path: "cache", directoryHint: .isDirectory) }
    public private(set) var data = MotifStoreSnapshot()
    public private(set) var cache: [String: MotifJSONValue] = [:]

    private static let cacheNames = ["source-map", "shots", "deps"]

    public init(projectRoot: URL) {
        self.projectRoot = projectRoot.standardizedFileURL.resolvingSymlinksInPath()
    }

    @discardableResult
    public mutating func load() throws -> MotifStoreSnapshot {
        var snapshot = MotifStoreSnapshot()
        var records: [String: MotifJSONValue] = [:]
        if try availableDirectory(metadataURL) {
            snapshot.project = try readObject("project")
            snapshot.identities = try readObject("identities")
            snapshot.layers = try readObject("layers")
            snapshot.state = try readObject("state")
            if case .array(let history) = try readCompatible(metadataURL, "history", field: "history") {
                snapshot.history = history
            }
            if try availableDirectory(cacheURL) {
                for name in Self.cacheNames {
                    records[name] = try readCompatible(cacheURL, name, field: "data")
                }
            }
        }
        data = snapshot
        cache = records
        return snapshot
    }

    public mutating func savePersistent(_ snapshot: MotifStoreSnapshot) throws {
        guard snapshot.schemaVersion == 1 else { throw MotifStoreError.invalidMetadata("schemaVersion") }
        let updates = try snapshot.fields.map { name, value in
            (fileURL(metadataURL, name), try encodedEnvelope(field: name, value: value))
        }
        if try directory(metadataURL, create: false) {
            for (url, _) in updates {
                if let old = try read(url), decodeEnvelope(old)?["schemaVersion"] != .number(1) {
                    throw MotifStoreError.invalidMetadata(url.path)
                }
            }
        }
        _ = try directory(metadataURL, create: true)
        for (url, bytes) in updates { try write(bytes, to: url) }
        data = snapshot
    }

    public mutating func saveCache(_ name: String, data value: MotifJSONValue) throws {
        let key = name.hasSuffix(".json") ? String(name.dropLast(5)) : name
        guard Self.cacheNames.contains(key) else { throw MotifStoreError.unknownCache(name) }
        let bytes = try encodedEnvelope(field: "data", value: value)
        _ = try directory(cacheURL, create: true)
        try write(bytes, to: fileURL(cacheURL, key))
        cache[key] = value
    }

    public mutating func clearCache() throws {
        if try directory(cacheURL, create: false) { try FileManager.default.removeItem(at: cacheURL) }
        cache = [:]
    }

    private func readObject(_ field: String) throws -> [String: MotifJSONValue] {
        if case .object(let object) = try readCompatible(metadataURL, field, field: field) { return object }
        return [:]
    }

    private func readCompatible(_ directory: URL, _ name: String, field: String) throws -> MotifJSONValue? {
        do {
            guard let bytes = try read(fileURL(directory, name)), let envelope = decodeEnvelope(bytes),
                  envelope["schemaVersion"] == .number(1) else { return nil }
            return envelope[field]
        } catch MotifStoreError.unsafePath {
            return nil
        }
    }

    private func fileURL(_ directory: URL, _ name: String) -> URL {
        directory.appending(path: "\(name).json", directoryHint: .notDirectory)
    }

    private func decodeEnvelope(_ data: Data) -> [String: MotifJSONValue]? {
        try? JSONDecoder().decode([String: MotifJSONValue].self, from: data)
    }

    private func encodedEnvelope(field: String, value: MotifJSONValue) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(["schemaVersion": MotifJSONValue.number(1), field: value])
        data.append(0x0A)
        return data
    }

    private func availableDirectory(_ url: URL) throws -> Bool {
        do { return try directory(url, create: false) }
        catch MotifStoreError.unsafePath { return false }
    }

    private func directory(_ url: URL, create: Bool) throws -> Bool {
        guard projectRoot.resolvingSymlinksInPath().path == projectRoot.path else {
            throw MotifStoreError.unsafePath(projectRoot.path)
        }
        for folder in url == cacheURL ? [metadataURL, cacheURL] : [metadataURL] {
            if try check(folder, isDirectory: true) { continue }
            guard create else { return false }
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        }
        return true
    }

    private func check(_ url: URL, isDirectory: Bool) throws -> Bool {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            let code = errno
            if code == ENOENT { return false }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        let type = info.st_mode & S_IFMT
        guard isDirectory ? type == S_IFDIR : type == S_IFREG && info.st_nlink == 1 else {
            throw MotifStoreError.unsafePath(url.path)
        }
        return true
    }

    private func read(_ url: URL) throws -> Data? {
        guard try check(url, isDirectory: false) else { return nil }
        let descriptor = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else {
            let code = errno
            if code == ENOENT { return nil }
            if code == ELOOP { throw MotifStoreError.unsafePath(url.path) }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
            throw MotifStoreError.unsafePath(url.path)
        }
        return try handle.readToEnd()
    }

    private func write(_ bytes: Data, to url: URL) throws {
        guard try directory(url.deletingLastPathComponent(), create: false) else {
            throw MotifStoreError.unsafePath(url.path)
        }
        _ = try check(url, isDirectory: false)
        try bytes.write(to: url, options: .atomic)
    }
}

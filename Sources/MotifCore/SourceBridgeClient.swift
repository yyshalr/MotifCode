import CryptoKit
import Darwin
import Foundation

public enum SourceBridgeError: Error, LocalizedError, Sendable, Codable, Equatable {
    case bridgeNotFound
    case processStopped
    case invalidResponse
    case responseMismatch(expected: Int, received: Int?)
    case remote(code: String, message: String)

    public var errorDescription: String? {
        switch self {
        case .bridgeNotFound: "Could not find Tools/source-bridge/bridge.cjs."
        case .processStopped: "The Node source bridge closed its output."
        case .invalidResponse: "The Node source bridge returned an invalid response."
        case .responseMismatch(let expected, let received):
            "Expected bridge response \(expected), received \(received.map(String.init) ?? "no ID")."
        case .remote(let code, let message): "\(code): \(message)"
        }
    }
}

public struct BridgePingResult: Sendable, Codable, Equatable {
    public let ok: Bool
    public let engineRoot: String
    public let nodeVersion: String
}

public struct BridgeModelObject: Sendable, Codable, Equatable, Identifiable {
    public var id: String
    public var label: String
    public var kind: String
    public var selector: String?
    public var file: String?
    public var start: Int?
    public var end: Int?
    public var callsite: SourceLocation?
    public var definition: SourceLocation?

    public init(
        id: String, label: String? = nil, kind: String = "object", selector: String? = nil,
        file: String? = nil, start: Int? = nil, end: Int? = nil,
        callsite: SourceLocation? = nil, definition: SourceLocation? = nil
    ) {
        self.id = id
        self.label = label ?? id
        self.kind = kind
        self.selector = selector
        self.file = file
        self.start = start
        self.end = end
        self.callsite = callsite
        self.definition = definition
    }
}

public struct BridgeSourceCandidate: Sendable, Codable, Equatable {
    public var callsite: SourceLocation?
    public var definition: SourceLocation?
    public var animationLogic: SourceLocation?
    public var semanticRoles: [String]

    public init(
        callsite: SourceLocation? = nil, definition: SourceLocation? = nil,
        animationLogic: SourceLocation? = nil, semanticRoles: [String] = []
    ) {
        self.callsite = callsite
        self.definition = definition
        self.animationLogic = animationLogic
        self.semanticRoles = semanticRoles
    }
}

public struct BridgeSharedCallsite: Sendable, Codable, Equatable {
    public var ids: [String]
    public var inLoop: Bool
    public var computedId: Bool
    public var callsite: SourceLocation?

    public init(ids: [String], inLoop: Bool = false, computedId: Bool = false, callsite: SourceLocation? = nil) {
        self.ids = ids
        self.inLoop = inLoop
        self.computedId = computedId
        self.callsite = callsite
    }
}

public struct BridgeSourceGraphSummary: Sendable, Codable, Equatable {
    public var modeDefinitions: [String: SourceLocation]
    public var modeCandidates: [String: [SourceLocation]]
    public var patternDefinitions: [String: SourceLocation]
    public var patternCandidates: [String: [SourceLocation]]
    public var textLiterals: [String: SourceLocation]
    public var textCandidates: [String: [SourceLocation]]
    public var actorCandidates: [String: [BridgeSourceCandidate]]
    public var dynamicGenerators: [String: [SourceLocation]]
    public var sharedCallsites: [String: BridgeSharedCallsite]
    public var callsiteUses: [String: [String]]
    public var objectSemantics: [String: BridgeSourceCandidate]
    public var modeObjects: [String: [String: BridgeSourceCandidate]]

    public init(
        modeDefinitions: [String: SourceLocation] = [:], modeCandidates: [String: [SourceLocation]] = [:],
        patternDefinitions: [String: SourceLocation] = [:], patternCandidates: [String: [SourceLocation]] = [:],
        textLiterals: [String: SourceLocation] = [:], textCandidates: [String: [SourceLocation]] = [:],
        actorCandidates: [String: [BridgeSourceCandidate]] = [:], dynamicGenerators: [String: [SourceLocation]] = [:],
        sharedCallsites: [String: BridgeSharedCallsite] = [:], callsiteUses: [String: [String]] = [:],
        objectSemantics: [String: BridgeSourceCandidate] = [:], modeObjects: [String: [String: BridgeSourceCandidate]] = [:]
    ) {
        self.modeDefinitions = modeDefinitions
        self.modeCandidates = modeCandidates
        self.patternDefinitions = patternDefinitions
        self.patternCandidates = patternCandidates
        self.textLiterals = textLiterals
        self.textCandidates = textCandidates
        self.actorCandidates = actorCandidates
        self.dynamicGenerators = dynamicGenerators
        self.sharedCallsites = sharedCallsites
        self.callsiteUses = callsiteUses
        self.objectSemantics = objectSemantics
        self.modeObjects = modeObjects
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            modeDefinitions: try values.decode([String: SourceLocation].self, forKey: .modeDefinitions),
            modeCandidates: try values.decode([String: [SourceLocation]].self, forKey: .modeCandidates),
            patternDefinitions: try values.decode([String: SourceLocation].self, forKey: .patternDefinitions),
            patternCandidates: try values.decode([String: [SourceLocation]].self, forKey: .patternCandidates),
            textLiterals: try values.decode([String: SourceLocation].self, forKey: .textLiterals),
            textCandidates: try values.decode([String: [SourceLocation]].self, forKey: .textCandidates),
            actorCandidates: try values.decode([String: [BridgeSourceCandidate]].self, forKey: .actorCandidates),
            dynamicGenerators: try values.decode([String: [SourceLocation]].self, forKey: .dynamicGenerators),
            sharedCallsites: try values.decode([String: BridgeSharedCallsite].self, forKey: .sharedCallsites),
            callsiteUses: try values.decode([String: [String]].self, forKey: .callsiteUses),
            objectSemantics: try values.decodeIfPresent([String: BridgeSourceCandidate].self, forKey: .objectSemantics) ?? [:],
            modeObjects: try values.decodeIfPresent([String: [String: BridgeSourceCandidate]].self, forKey: .modeObjects) ?? [:]
        )
    }
}

public struct BridgeModelSummary: Sendable, Codable, Equatable {
    public let objects: [BridgeModelObject]
    public let properties: [EditableLiteralProperty]
    public let variables: [MotifJSONValue]
    public let keyframes: [MotifJSONValue]
    public let diagnostics: [MotifJSONValue]
}

public struct BridgeProjectIssue: Sendable, Codable, Equatable {
    public let code: String
    public let message: String
    public let file: String?
}

public struct BridgeFileTreeItem: Sendable, Codable, Equatable, Identifiable {
    public let path: String
    public let type: String
    public let children: [Self]?
    public let reason: String?
    public var id: String { path }
}

public struct BridgeWorkspaceVersion: Codable, Equatable, Sendable {
    public let documentId: String
    public let revision: String
    public let epoch: Int

    public init(documentId: String, revision: String, epoch: Int) {
        self.documentId = documentId
        self.revision = revision
        self.epoch = epoch
    }
}

/// A projection of one transaction revision. The editor keeps only pending
/// keystrokes outside it and never derives a new baseline from a save flag.
public struct BridgeWorkspaceSnapshot: Sendable, Codable, Equatable {
    public private(set) var media: [MediaPlacement]?
    public private(set) var three: ThreeProgram?
    public let documentId: String
    public let epoch: Int
    public var version: BridgeWorkspaceVersion { .init(documentId: documentId, revision: revision, epoch: epoch) }
    public let root: String
    public let entry: String
    public let entries: [String]
    public let files: [String: String]
    public let assetFiles: [String]
    public let resourceStamps: [String: String]
    public let pendingAssets: [String: Data]
    public let originAliases: [String: String]
    public let revision: String
    public let dirty: Bool
    public let dirtyFiles: [String]
    public let historyState: BridgeHistoryState
}

/// Offscreen WebKit observed a local path outside a provisional single-file
/// candidate. Retry against the same input with a private expanded snapshot.
public struct BridgeResourceRequests: Error, Sendable {
    public let files: Set<String>
    public init(_ files: Set<String>) { self.files = files }
}

public struct BridgeProjectOpenResult: Sendable, Codable, Equatable {
    public private(set) var media: [MediaPlacement]?
    public private(set) var three: ThreeProgram?
    public let single: Bool
    public let documentId: String
    public let epoch: Int
    public var version: BridgeWorkspaceVersion { .init(documentId: documentId, revision: revision, epoch: epoch) }
    public let resourceStamps: [String: String]
    public let root: String
    public let entry: String
    public let entries: [String]
    public let files: [String: String]
    public let instrumentedFiles: [String: String]
    public let originTable: [OriginEntry]
    public let assetFiles: [String]
    public let tree: [BridgeFileTreeItem]
    public let revision: String
    public let dirty: Bool
    public let dirtyFiles: [String]
    public let sourceGraph: BridgeSourceGraphSummary?
    public let model: BridgeModelSummary?
    public let error: BridgeProjectIssue?
}

public struct BridgeEntrySelectionResult: Sendable, Codable, Equatable {
    public private(set) var snapshot: BridgeWorkspaceSnapshot?
    public let entry: String
    public let revision: String
    public let instrumentedFiles: [String: String]
    public let originTable: [OriginEntry]
    public let sourceGraph: BridgeSourceGraphSummary?
    public let model: BridgeModelSummary?
    public let error: BridgeProjectIssue?
}

public struct BridgeCompilerImpact: Sendable, Codable, Equatable {
    public let changedFiles: [String]
    public let affectedDefinitions: [String]
    public let affectedInstances: [String]
    public let unaffectedInstances: [String]
    public let intervals: [BridgeValidationPlan.Window]
    public let fullInvalidation: Bool
}

public struct BridgeSetFileResult: Sendable, Codable, Equatable {
    public private(set) var snapshot: BridgeWorkspaceSnapshot?
    public let unchanged: Bool?
    public let historyState: BridgeHistoryState?
    public let revision: String
    public let dirty: Bool
    public let dirtyFiles: [String]
    public let instrumentedFile: String?
    public let originTable: [OriginEntry]?
    public let sourceGraph: BridgeSourceGraphSummary?
    public let model: BridgeModelSummary?
    public let error: BridgeProjectIssue?
    public let impact: BridgeCompilerImpact?
}

public struct BridgeHistoryState: Sendable, Codable, Equatable {
    public let canUndo: Bool
    public let canRedo: Bool
    public let count: Int
}

public struct BridgeRevertFileResult: Sendable, Codable, Equatable {
    public private(set) var snapshot: BridgeWorkspaceSnapshot?
    public let reverted: Bool
    public let file: String
    public let text: String
    public let revision: String
    public let dirty: Bool
    public let dirtyFiles: [String]
    public let instrumentedFile: String
    public let originTable: [OriginEntry]
    public let sourceGraph: BridgeSourceGraphSummary?
    public let model: BridgeModelSummary?
    public let error: BridgeProjectIssue?
    public let historyState: BridgeHistoryState
}

public struct BridgeExternalConflict: Sendable, Codable, Equatable {
    public let file: String
    public let kind: String
    public let baseHash: String?
    public let diskHash: String?
    public let draftHash: String?
    public let diskDiff: String
    public let draftDiff: String
    public let choices: [String]
}

public struct BridgeScanResult: Sendable, Codable, Equatable {
    public private(set) var snapshot: BridgeWorkspaceSnapshot?
    public let sourceGraph: BridgeSourceGraphSummary?
    public let model: BridgeModelSummary?
    public let error: BridgeProjectIssue?
    public let conflicts: [BridgeExternalConflict]
    public let dirty: Bool
    public let dirtyFiles: [String]
}

public struct AssetCatalog: Codable, Sendable, Equatable {
    public struct Use: Codable, Sendable, Equatable {
        public let file: String
        public let start, end: Int
        public let layerId: String?
        public let time: Double?
        public let args: [MotifJSONValue]?
        public let threeSource, symbol: String?
    }
    public struct Item: Codable, Sendable, Equatable, Identifiable {
        public let path, kind: String
        public let missing: Bool
        public let definition: String?
        public let firstParameter: String?
        public let parameters: [String]?
        public let uses: [Use]
        public var id: String { path + "\0" + (definition ?? "") }
        public var portable: Self {
            Self(path: path, kind: kind, missing: missing, definition: definition, firstParameter: firstParameter, parameters: parameters, uses: [])
        }
        public var name: String { definition ?? (path as NSString).lastPathComponent }
    }
    public let items: [Item]
}

public struct AssetPreview: Codable, Sendable {
    public let entry: String
    public let assetPath: String

    @concurrent public func audioEnvelope() async throws -> AudioWaveform {
        guard let bytes = assets[assetPath] else { throw SourceBridgeError.invalidResponse }
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            .appendingPathExtension((assetPath as NSString).pathExtension)
        try bytes.write(to: temp, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: temp) }
        return try AudioWaveformLoader.loadDisplayEnvelope(url: temp, bins: 240)
    }

    public let files: [String: String]
    public let assets: [String: Data]
}

public struct AssetTransfer: Codable, Sendable, Equatable {
    public let entry, page: String
    public let files: [String: Data]

    public var payload: MotifJSONValue {
        .object(["entry": .string(entry), "page": .string(page), "files": .object(files.mapValues { .string($0.base64EncodedString()) })])
    }
}

public struct AssetDetail: Decodable, Sendable {
    public let file, kind: String
    public let svg: String?
}

public struct BridgeEditResult: Sendable, Codable, Equatable {
    public private(set) var assetPath: String?
    public private(set) var timingChanges: [BridgeValidationPlan.Timing.Change]?
    public private(set) var decision: BridgeOperationOption?
    public private(set) var snapshot: BridgeWorkspaceSnapshot?
    public let applied: Bool
    public let needsScopeConfirmation: Bool?
    public let scopeInfo: EditScopeInfo?
    public let reason: String?
    public let revision: String?
    public let dirty: Bool?
    public let dirtyFiles: [String]?
    public let patchedFiles: [String: String]?
    public let instrumentedFiles: [String: String]?
    public let originTable: [OriginEntry]?
    public let sourceGraph: BridgeSourceGraphSummary?
    public let model: BridgeModelSummary?
    public let error: BridgeProjectIssue?
    public let diffs: [String: String]?
    public let historyState: BridgeHistoryState?

    public init(applied: Bool, reason: String? = nil, dirty: Bool? = nil, dirtyFiles: [String]? = nil,
                previewOnly: Bool? = nil, decision: BridgeOperationOption? = nil, layerId: String? = nil) {
        self.applied = applied
        self.decision = decision
        self.needsScopeConfirmation = decision?.needsScopeConfirmation
        self.scopeInfo = decision?.scopeInfo
        self.reason = reason
        self.revision = nil
        self.dirty = dirty
        self.dirtyFiles = dirtyFiles
        self.patchedFiles = nil
        self.instrumentedFiles = nil
        self.originTable = nil
        self.sourceGraph = nil
        self.model = nil
        self.error = nil
        self.diffs = nil
        self.historyState = nil
        self.previewOnly = previewOnly
        self.rolledBack = nil
        self.layerId = layerId
        self.createdLayerIds = nil
    }
    public let previewOnly: Bool?
    public let rolledBack: Bool?
    public let layerId: String?
    public let createdLayerIds: [String]?

    init(
        applied: Bool, needsScopeConfirmation: Bool?, scopeInfo: EditScopeInfo?, reason: String?,
        revision: String?, dirty: Bool?, dirtyFiles: [String]?,
        patchedFiles: [String: String]?, instrumentedFiles: [String: String]?,
        originTable: [OriginEntry]?, sourceGraph: BridgeSourceGraphSummary?, model: BridgeModelSummary?,
        error: BridgeProjectIssue?, diffs: [String: String]?, historyState: BridgeHistoryState?,
        previewOnly: Bool? = nil, rolledBack: Bool? = nil,
        layerId: String? = nil, createdLayerIds: [String]? = nil
    ) {
        self.applied = applied
        self.needsScopeConfirmation = needsScopeConfirmation
        self.scopeInfo = scopeInfo
        self.reason = reason
        self.revision = revision
        self.dirty = dirty
        self.dirtyFiles = dirtyFiles
        self.patchedFiles = patchedFiles
        self.instrumentedFiles = instrumentedFiles
        self.originTable = originTable
        self.sourceGraph = sourceGraph
        self.model = model
        self.error = error
        self.diffs = diffs
        self.historyState = historyState
        self.previewOnly = previewOnly
        self.rolledBack = rolledBack
        self.layerId = layerId
        self.createdLayerIds = createdLayerIds
    }
}

public typealias BridgeLayerOpResult = BridgeEditResult

public struct BridgeUndoRedoResult: Sendable, Codable, Equatable {
    public private(set) var snapshot: BridgeWorkspaceSnapshot?
    public let applied: Bool
    public let label: String?
    public let reason: String?
    public let revision: String?
    public let dirty: Bool?
    public let dirtyFiles: [String]?
    public let patchedFiles: [String: String]?
    public let instrumentedFiles: [String: String]?
    public let originTable: [OriginEntry]?
    public let sourceGraph: BridgeSourceGraphSummary?
    public let model: BridgeModelSummary?
    public let error: BridgeProjectIssue?
    public let historyState: BridgeHistoryState?
    public let audioAssetPath: String?
    public let pendingAssetPaths: [String]?
    public let restoredAssets: [String: Data]?
}

public struct BridgeDiffResult: Sendable, Codable, Equatable {
    public let dirty: Bool
    public let files: [FileDiffItem]

    private struct WireFile: Codable {
        let file: String
        let diff: String
    }

    private enum CodingKeys: String, CodingKey { case dirty, files }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        dirty = try container.decode(Bool.self, forKey: .dirty)
        files = try container.decode([WireFile].self, forKey: .files).map {
            FileDiffItem(id: $0.file, file: $0.file, unifiedDiff: $0.diff)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(dirty, forKey: .dirty)
        try container.encode(files.map { WireFile(file: $0.file, diff: $0.unifiedDiff) }, forKey: .files)
    }
}

public struct BridgeTraceDraft: Sendable, Decodable {
    public let documentId: String
    public let epoch: Int
    public var version: BridgeWorkspaceVersion { .init(documentId: documentId, revision: revision, epoch: epoch) }
    public let resourceStamps: [String: String]
    public let root: String
    public let entry: String
    public let revision: String
    public let attribute: String
    public let files: [String: String]
    public let pendingAssets: [String: Data]
    public let originTable: [OriginEntry]
    public let placements: [SourcePlacement]?
    public let projectionTiming: TimelineProjectionTiming?
    public let sceneProbe: Bool?
    public let sceneTable: String?

    public init(witness: BridgeValidationPlan.Timing, base: Self) {
        documentId = base.documentId
        epoch = base.epoch
        root = base.root
        entry = base.entry
        resourceStamps = base.resourceStamps
        pendingAssets = base.pendingAssets
        revision = witness.revision
        files = witness.files
        attribute = witness.attribute
        originTable = witness.originTable
        placements = witness.placements
        projectionTiming = nil
        sceneProbe = base.sceneProbe
        sceneTable = base.sceneTable
    }
}

public struct BridgeRuntimeOrigin: Sendable, Codable, Hashable {
    public let index: Int
    public let revision: String

    public let memberIndex: Int?
    public let memberCount: Int?
    public let callsiteIndices: [Int]?
    public let placementIndex: Int?
    public let iterationIndex: Int?
    public let keyAttribute: String?
    public let reusedMarkup: Bool?

    public init(index: Int, revision: String, memberIndex: Int? = nil, memberCount: Int? = nil,
                callsiteIndices: [Int]? = nil, iterationIndex: Int? = nil, keyAttribute: String? = nil,
                reusedMarkup: Bool? = nil, placementIndex: Int? = nil) {
        self.placementIndex = placementIndex
        self.memberIndex = memberIndex
        self.memberCount = memberCount
        self.callsiteIndices = callsiteIndices
        self.iterationIndex = iterationIndex
        self.keyAttribute = keyAttribute
        self.reusedMarkup = reusedMarkup
        self.index = index
        self.revision = revision
    }
}

public struct BridgeRenderCheck: Sendable, Codable, Equatable {
    public let id: String?
    public let time: Double
    public let tag: String?
    public let namespaceURI: String?
    public let effectProperty: String?
    public let effectTime: Double?
    public let elementPath: [Int]?
    public let values: [String: String]?
    public let worldMatrix: [Double]?
}

public struct BridgeValidationPlan: Sendable, Codable, Equatable {
    public struct Target: Sendable, Codable, Equatable {
        public let runtimeId: String?
        public let id: String?
        public let path: [Int]?
        public let tag: String
        public let origin: BridgeRuntimeOrigin?
        public let memberKey: String?
        public let approvedUses: [RuntimeSVGUse]?
    }
    public struct ClockPair: Sendable, Codable, Equatable {
        public let time: Double
        public let base: Double
    }
    public struct Timing: Sendable, Codable, Equatable {
        public struct Change: Sendable, Codable, Equatable {
            public let old: SourcePlacement
            public let windows: [SourcePlacement]
        }
        public let action: String
        public let changes: [Change]
        public let revision: String
        public let attribute: String
        public let files: [String: String]
        public let originTable: [OriginEntry]
        public let placements: [SourcePlacement]
    }
    public struct PaintOrder: Sendable, Codable, Equatable {
        public let path: [Int]
        public let destination: [Int]
    }
    public struct ThreeChange: Sendable, Codable, Equatable {
        public let key: String
        public let value: Double
        public let sources: [String]
        public let scene: String
        public let camera, localClone, projection, lookAt: Bool
        public struct Motion: Codable, Sendable, Equatable {
            public let source, newName: String?
            public let playheadValue: Double?
            public let interp: Int
            public let times, values: [Double]
            public let duration, origin, offset, rate: Double
        }
        public struct Insert: Codable, Sendable, Equatable {
            public let source, label, parent, root: String
            public let geometry, loaded: String?
            public let position: [Double]
            public let start, end: Double
        }
        public let insert: Insert?
        public let motion: Motion?
        public let target: [Double]?
    }
    public let three: ThreeChange?
    public let paintOrder: PaintOrder?
    public let timing: Timing?
    public let clockPairs: [ClockPair]
    public let keepOriginals: Bool
    public let containerPath: [Int]?
    public let observedAt: Double?
    public let selectorClass: String?
    public struct Window: Sendable, Codable, Equatable {
        public let start: Double
        public let end: Double
    }
    public struct Patch: Sendable, Codable, Equatable {
        public let file: String
        public let start: Int
        public let end: Int
        public let before: String
        public let after: String
    }
    public struct Motion: Sendable, Codable, Equatable {
        public let property: String
        public let kind: String
        public let action: String
        public let creating: Bool
        public let editableLength: Bool
        public let preserveMotion: Bool?
        public let component: String?
        public let name: String?
        public let id: String?
    }
    public let motion: Motion?
    public let operation: String
    public let baseRevision: String
    public let baseEpoch: Int
    public let baseAssets: [String]
    public let targets: [Target]
    public let checks: [BridgeRenderCheck]
    public let properties: [String]
    public let originals: [String: String]
    public let addedSources: [String]?
    public let structural: Bool
    public let createdId: String?
    public let compareAt: [Double]
    public let window: Window?
    public let ranges: [Patch]
}

public struct BridgeSaveCandidate: Sendable, Codable, Equatable {
    public private(set) var media: [MediaPlacement]?
    public private(set) var three: ThreeProgram?
    public let documentId: String
    public let epoch: Int
    public var version: BridgeWorkspaceVersion { .init(documentId: documentId, revision: revision, epoch: epoch) }
    public let resourceStamps: [String: String]
    public let revision: String
    public let validation: BridgeValidationPlan?
    public let root: String
    public let entry: String
    public let token: String
    public let checkpoints: [Double]
    public let requiresValidation: Bool
    public let originAliases: [String: String]?
    public let files: [String: String]
    public let pendingAssets: [String: Data]
}

public struct BridgeSaveResult: Sendable, Codable, Equatable {
    public private(set) var snapshot: BridgeWorkspaceSnapshot?
    public let sourceGraph: BridgeSourceGraphSummary?
    public let model: BridgeModelSummary?
    public let error: BridgeProjectIssue?
    public let saved: Bool
    public let files: [String]
    public let revision: String
    public let dirty: Bool
    public let result: MotifJSONValue?
}

public enum BridgeHTMLReviewMode: String, Sendable, Codable, Equatable {
    case singleFile = "single-file"
    case bundleDirectory = "bundle-dir"
}

public struct BridgeHTMLReviewResult: Sendable, Codable, Equatable {
    public let outputPath: String
    public let packageMode: BridgeHTMLReviewMode
    public let fileCount: Int
    public let totalBytes: Int64
    public let audioIncluded: Bool
    public let warnings: [String]
}

public struct BridgeVectorRepresentation: Sendable, Codable, Equatable {
    public let tag: String
    public let attrs: [String: String]
    public let dynamicAttrs: [String]

    public init(tag: String, attrs: [String: String], dynamicAttrs: [String] = []) {
        self.tag = tag
        self.attrs = attrs
        self.dynamicAttrs = dynamicAttrs
    }
}

public struct PropertyInspectResponse: Sendable, Codable, Equatable {
    public let layerId: String?
    public let properties: [LayerPropertyDescriptor]

    private enum CodingKeys: String, CodingKey { case layerId, properties }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        layerId = try values.decodeIfPresent(String.self, forKey: .layerId)
        properties = try values.decodeIfPresent([LayerPropertyDescriptor].self, forKey: .properties) ?? []
    }
}

public struct ExpressionEditResponse: Sendable, Codable, Equatable {
    public let editResult: BridgeEditResult
    public let property: LayerPropertyDescriptor?
    public var applied: Bool { editResult.applied }

    private enum CodingKeys: String, CodingKey { case property }

    public init(from decoder: any Decoder) throws {
        editResult = try BridgeEditResult(from: decoder)
        let values = try decoder.container(keyedBy: CodingKeys.self)
        property = try values.decodeIfPresent(LayerPropertyDescriptor.self, forKey: .property)
    }

    public func encode(to encoder: any Encoder) throws {
        try editResult.encode(to: encoder)
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encodeIfPresent(property, forKey: .property)
    }
}

public struct AnimationInspectResponse: Sendable, Codable, Equatable {
    public let tracks: [AnimationTrack]
    public let properties: [LayerPropertyDescriptor]

    private enum CodingKeys: String, CodingKey { case tracks, properties }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        tracks = try values.decodeIfPresent([AnimationTrack].self, forKey: .tracks) ?? []
        properties = try values.decodeIfPresent([LayerPropertyDescriptor].self, forKey: .properties) ?? []
    }
}

public struct AnimationKeyframeEditResponse: Sendable, Codable, Equatable {
    public let editResult: BridgeEditResult
    public let track: AnimationTrack?
    public let keyframe: AnimationKeyframe?
    public let selectionTimes: [Double]?
    public var applied: Bool { editResult.applied }

    private enum CodingKeys: String, CodingKey { case track, keyframe, selectionTimes }

    public init(from decoder: any Decoder) throws {
        editResult = try BridgeEditResult(from: decoder)
        let values = try decoder.container(keyedBy: CodingKeys.self)
        track = try values.decodeIfPresent(AnimationTrack.self, forKey: .track)
        keyframe = try values.decodeIfPresent(AnimationKeyframe.self, forKey: .keyframe)
        selectionTimes = try values.decodeIfPresent([Double].self, forKey: .selectionTimes)
    }

    public func encode(to encoder: any Encoder) throws {
        try editResult.encode(to: encoder)
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encodeIfPresent(track, forKey: .track)
        try values.encodeIfPresent(keyframe, forKey: .keyframe)
        try values.encodeIfPresent(selectionTimes, forKey: .selectionTimes)
    }
}

/// Binary contents are owned by editResult.snapshot.pendingAssets.
public struct AssetImportResponse: Sendable, Codable, Equatable {
    public let editResult: BridgeEditResult
    public let assetPath: String?
    public let fileName: String?
    public var applied: Bool { editResult.applied }
    public var layerId: String? { editResult.layerId }
    public var reason: String? { editResult.reason }

    public init(_ edit: BridgeEditResult, assetPath: String? = nil, fileName: String? = nil) {
        editResult = edit
        self.assetPath = assetPath
        self.fileName = fileName
    }

    private enum CodingKeys: String, CodingKey { case applied, reason, assetPath, fileName }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        if values.contains(.applied) {
            editResult = try BridgeEditResult(from: decoder)
        } else {
            editResult = BridgeEditResult(applied: false, reason: try values.decodeIfPresent(String.self, forKey: .reason))
        }
        assetPath = try values.decodeIfPresent(String.self, forKey: .assetPath)
        fileName = try values.decodeIfPresent(String.self, forKey: .fileName)
    }

    public func encode(to encoder: any Encoder) throws {
        try editResult.encode(to: encoder)
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encodeIfPresent(assetPath, forKey: .assetPath)
        try values.encodeIfPresent(fileName, forKey: .fileName)
    }
}

public struct ShotReorderResponse: Sendable, Codable, Equatable {
    public let editResult: BridgeEditResult
    public let shotIds: [String]
    public let shots: [AuthorCue]
    public var applied: Bool { editResult.applied }

    private enum CodingKeys: String, CodingKey { case shotIds, shots }

    public init(from decoder: any Decoder) throws {
        editResult = try BridgeEditResult(from: decoder)
        let values = try decoder.container(keyedBy: CodingKeys.self)
        shots = try values.decodeIfPresent([AuthorCue].self, forKey: .shots) ?? []
        shotIds = try values.decodeIfPresent([String].self, forKey: .shotIds) ?? shots.map(\.id)
    }

    public func encode(to encoder: any Encoder) throws {
        try editResult.encode(to: encoder)
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(shotIds, forKey: .shotIds)
        try values.encode(shots, forKey: .shots)
    }
}

public actor SourceBridgeClient {
    private let bridgeURL: URL?
    private let appDataURL: URL
    private let validate: (@MainActor @Sendable (BridgeSaveCandidate) async throws -> Void)?
    private var connection: BridgeConnection?
    private var closed = false
    private var nextID = 0
    private let version: (@MainActor @Sendable () -> BridgeWorkspaceVersion?)?
    private var frameIsCurrent: (@MainActor @Sendable ([String], [String]) async -> Bool)?

    public init(bridgeURL: URL? = nil, appDataURL: URL? = nil,
                version: (@MainActor @Sendable () -> BridgeWorkspaceVersion?)? = nil,
                validate: (@MainActor @Sendable (BridgeSaveCandidate) async throws -> Void)? = nil) {
        self.version = version
        self.validate = validate
        self.bridgeURL = bridgeURL
        self.appDataURL = appDataURL ?? URL.applicationSupportDirectory.appending(
            path: "MotifCode/SourceBridge", directoryHint: .isDirectory
        )
    }

    public func ping() async throws -> BridgePingResult {
        try await request("ping", params: EmptyParams())
    }

    /// A clean workspace must remain previewable even when the source backend cannot start.
    /// Only a published save lock or a journal (including one whose lock was lost) needs Node.
    public func recoverProjectIfNeeded(selection: URL) async throws {
        let directory = try selection.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
            ? selection : selection.deletingLastPathComponent()
        guard let resolved = realpath(directory.path, nil) else { throw CocoaError(.fileReadNoSuchFile) }
        let root = String(cString: resolved)
        free(resolved)
        let key = SHA256.hash(data: Data(root.utf8)).map { String(format: "%02x", $0) }.joined()
        let manifest = "save-transactions/\(key)/transaction.json"
        let environment = ProcessInfo.processInfo.environment
        let temporary = environment["TMPDIR"] ?? environment["TMP"] ?? environment["TEMP"] ?? "/tmp"
        let legacy = URL(fileURLWithPath: temporary, isDirectory: true).appending(path: "motif-code-swift-appdata")
        let evidence = [
            URL(fileURLWithPath: root, isDirectory: true).appending(path: ".shalr-motion-save.lock"),
            appDataURL.appending(path: manifest), legacy.appending(path: manifest)
        ]
        guard evidence.contains(where: { url in
            var info = stat()
            return lstat(url.path, &info) == 0
        }) else { return }
        let recovered: String = try await request("project.recover", params: ["path": root, "appData": appDataURL.path])
        guard recovered == root else { throw SourceBridgeError.invalidResponse }
    }

    public func openProject(path: String, entry: String? = nil, includeTrace: Bool = false,
                            originAliases: [String: String] = [:], deferAnalysis: Bool = false) async throws -> BridgeProjectOpenResult {
        struct Params: Encodable {
            let path: String
            let entry: String?
            let appData: String
            let includeTrace: Bool
            let deferAnalysis: Bool
            let originAliases: [String: String]
        }
        frameIsCurrent = nil
        return try await request("project.open", params: Params(path: path, entry: entry, appData: appDataURL.path, includeTrace: includeTrace, deferAnalysis: deferAnalysis, originAliases: originAliases))
    }

    public func analyzeProject() async throws -> BridgeEntrySelectionResult {
        try await request("project.analyze", params: EmptyParams())
    }

    public func workspaceSnapshot(expectedRevision: String) async throws -> BridgeWorkspaceSnapshot {
        try await request("project.snapshot", params: ["expectedRevision": expectedRevision])
    }

    public func selectEntry(_ entry: String) async throws -> BridgeEntrySelectionResult {
        try await request("project.selectEntry", params: ["entry": entry])
    }

    public func setAuthorCues(_ cues: [AuthorCue]) async throws {
        struct Params: Encodable { let cues: [AuthorCue] }
        let _: MotifJSONValue = try await request("project.setAuthorCues", params: Params(cues: cues))
    }

    public func setFile(file: String, text: String, expectedRevision: String? = nil,
                        expectedText: String? = nil) async throws -> BridgeSetFileResult {
        struct Params: Encodable {
            let file: String, text: String, expectedRevision: String?, expectedText: String?
            var requested = Set<String>()
        }
        var params = Params(file: file, text: text, expectedRevision: expectedRevision, expectedText: expectedText)
        while true {
            do { return try await request("source.setFile", params: params) }
            catch let missing as BridgeResourceRequests {
                // request() has rejected the previous validation token. Only
                // retry for an actual dependency that has not been tried yet.
                guard !missing.files.isSubset(of: params.requested) else {
                    throw SourceBridgeError.remote(code: "UNTRACKED", message: "无法解析新输入需要的本地资源")
                }
                params.requested.formUnion(missing.files)
            }
        }
    }

    public func requestResource(_ file: String) async throws -> BridgeScanResult {
        try await request("project.requestResource", params: ["file": file])
    }

    public func revertFile(_ file: String) async throws -> BridgeRevertFileResult {
        try await request("source.revertFile", params: ["file": file])
    }

    public func analyzeScope(
        objectId: String, operation: String = "transform", mapping: SourceMapping? = nil
    ) async throws -> EditScopeInfo {
        struct Params: Encodable {
            let objectId: String
            let operation: String
            let mapping: MappingPayload?
        }
        return try await request("edit.scope", checking: [objectId], params: Params(
            objectId: objectId, operation: operation, mapping: mapping.map(MappingPayload.init)
        ))
    }

    public func applyTransform(
        objectId: String, delta: TransformDelta, scope: EditScopeChoice? = nil, mapping: SourceMapping? = nil,
        tag: String? = nil, explicitId: String? = nil,
        parentWorldMatrix: [Double]? = nil, worldMatrix: [Double]? = nil,
        svgRepr: BridgeVectorRepresentation? = nil
    ) async throws -> BridgeEditResult {
        struct Params: Encodable {
            struct Delta: Encodable {
                let dx: Double
                let dy: Double
                let scaleX: Double
                let scaleY: Double
                let dRotDeg: Double
                let pivot: [String: Double]?
            }
            let objectId: String
            let delta: Delta
            let scope: EditScopeChoice?
            let mapping: MappingPayload?
            let tag: String?
            let explicitId: String?
            let parentWorldMatrix: [Double]?
            let worldMatrix: [Double]?
            let svgRepr: BridgeVectorRepresentation?
        }
        let pivot: [String: Double]? = if let x = delta.pivotX, let y = delta.pivotY { ["x": x, "y": y] } else { nil }
        return try await submit("edit.transform", checking: [objectId], params: Params(
            objectId: objectId,
            delta: Params.Delta(dx: delta.dx, dy: delta.dy, scaleX: delta.scaleX, scaleY: delta.scaleY,
                                dRotDeg: delta.rotation, pivot: pivot),
            scope: scope, mapping: mapping.map(MappingPayload.init),
            tag: tag, explicitId: explicitId,
            parentWorldMatrix: parentWorldMatrix, worldMatrix: worldMatrix, svgRepr: svgRepr
        ))
    }

    public func createVectorShape(
        file: String?, parentId: String?, layerId: String, label: String, tag: String,
        attributes: [String: String], textContent: String?, sourceOrigin: BridgeRuntimeOrigin? = nil
    ) async throws -> BridgeLayerOpResult {
        struct Params: Encodable {
            let file: String?
            let parentId: String?
            let layerId: String
            let label: String
            let tag: String
            let attributes: [String: String]
            let textContent: String?
            let sourceOrigin: BridgeRuntimeOrigin?
        }
        return try await submit("vector.createShape", checking: [parentId], params: Params(
            file: file, parentId: parentId, layerId: layerId, label: label, tag: tag,
            attributes: attributes, textContent: textContent, sourceOrigin: sourceOrigin
        ))
    }

    public func setVectorAppearance(objectId: String, appearance: VectorAppearance, scope: EditScopeChoice? = nil) async throws -> BridgeLayerOpResult {
        struct Params: Encodable {
            let objectId: String
            let appearance: VectorAppearance
            let scope: EditScopeChoice?
        }
        return try await submit("vector.setAppearance", checking: [objectId], params: Params(objectId: objectId, appearance: appearance, scope: scope))
    }

    public func applyBooleanOp(
        op: VectorBooleanOp, sourceIds: [String], resultId: String, resultLabel: String, resultPathD: String,
        appearance: VectorAppearance, keepOriginals: Bool
    ) async throws -> BridgeLayerOpResult {
        struct Params: Encodable {
            let op: VectorBooleanOp
            let sourceIds: [String]
            let resultId: String
            let resultLabel: String
            let resultPathD: String
            let appearance: VectorAppearance
            let keepOriginals: Bool
        }
        return try await submit("vector.booleanOp", checking: sourceIds, params: Params(
            op: op, sourceIds: sourceIds, resultId: resultId, resultLabel: resultLabel,
            resultPathD: resultPathD, appearance: appearance, keepOriginals: keepOriginals
        ))
    }

    public func importSVGMarkup(
        file: String?, parentId: String?, groupId: String, label: String, markup: String, defsMarkup: String?,
        createdLayerIds: [String], resources: [String: Data] = [:], sourceOrigin: BridgeRuntimeOrigin? = nil
    ) async throws -> BridgeLayerOpResult {
        struct Params: Encodable {
            let file: String?
            let parentId: String?
            let groupId: String
            let label: String
            let markup: String
            let defsMarkup: String?
            let createdLayerIds: [String]
            let resources: [String: Data]?
            let sourceOrigin: BridgeRuntimeOrigin?
        }
        return try await submit("vector.importSVG", checking: [parentId], params: Params(
            file: file, parentId: parentId, groupId: groupId, label: label, markup: markup,
            defsMarkup: defsMarkup, createdLayerIds: createdLayerIds, resources: resources.isEmpty ? nil : resources, sourceOrigin: sourceOrigin
        ))
    }

    public func replaceVectorPath(
        objectId: String, pathD: String, convertToPath: Bool, mapping: SourceMapping?, scope: EditScopeChoice?, pathBasis: String? = nil
    ) async throws -> BridgeEditResult {
        struct Params: Encodable {
            let objectId: String
            let pathD: String
            let convertToPath: Bool
            let pathBasis: String?
            let mapping: MappingPayload?
            let scope: EditScopeChoice?
        }
        return try await submit("vector.replacePath", checking: [objectId], params: Params(
            objectId: objectId, pathD: pathD, convertToPath: convertToPath, pathBasis: pathBasis,
            mapping: mapping.map(MappingPayload.init), scope: scope
        ))
    }

    public func applyLiteral(
        file: String, start: Int, end: Int, replacement: String, expected: String,
        scope: EditScopeChoice = .local, label: String = "Edit literal"
    ) async throws -> BridgeEditResult {
        struct Params: Encodable {
            let file: String
            let start: Int
            let end: Int
            let replacement: String
            let expected: String
            let scope: EditScopeChoice
            let label: String
        }
        return try await submit("edit.literal", checking: [], params: Params(
            file: file, start: start, end: end, replacement: replacement, expected: expected, scope: scope, label: label
        ))
    }

    public func bindFrame(_ layers: [MotifLayer], revision: String, timeTarget: EditTimeTarget = .instance, time: Double, duration: Double? = nil,
                          root: BridgeRuntimeOrigin? = nil, preview: Bool = false, previewProperties: [String]? = nil,
                          isCurrent: (@MainActor @Sendable ([String], [String]) async -> Bool)? = nil) async throws -> [String: SourceMapping] {
        struct Locations: Decodable {
            struct Instance: Decodable {
                let id: String
                let permanentId: String
                let callsite: SourceLocation
                let definition: SourceLocation
            }
            let instances: [Instance]
        }
        struct Node: Encodable {
            let id: String
            let permanentId: String
            let identityStability: IdentityStability
            let tag: String
            let namespaceURI: String?
            let origin: BridgeRuntimeOrigin?
            let domId: String?
            let elementPath: [Int]?
            let svgWorldMatrix: [Double]?
            let runtime: Bool
            let locked: Bool
            let runtimeAnimations: [RuntimeAnimation]
            let three: ThreeObject?
            let runtimeSMIL: [RuntimeSMIL]?
            let svgParentMatrix: [Double]?
            let computedStyles: [String: String]
            let matchedStyles: [String: String]
            let svgAttrs: [String: String]?
            let mapping: MappingPayload
        }
        struct Frame: Encodable {
            let revision: String
            let timeTarget: EditTimeTarget
            let time: Double
            let duration: Double?
            let nodes: [Node]
            let root: BridgeRuntimeOrigin?
            let preview: Bool
            let previewProperties: [String]?
        }
        var nodes: [Node] = []
        func collect(_ items: [MotifLayer]) {
            for layer in items {
                nodes.append(Node(id: layer.id, permanentId: layer.permanentId, identityStability: layer.stability, tag: layer.tag,
                                  namespaceURI: layer.namespaceURI, origin: layer.bindingOrigin, domId: layer.domId, elementPath: layer.elementPath,
                                  svgWorldMatrix: layer.svgWorldMatrix, runtime: layer.runtimeToken != nil && layer.visible, locked: layer.locked,
                                  runtimeAnimations: layer.runtimeAnimations, three: layer.three, runtimeSMIL: layer.runtimeSMIL,
                                  svgParentMatrix: layer.svgParentMatrix,
                                  computedStyles: layer.computedStyles,
                                  matchedStyles: layer.matchedStyles,
                                  svgAttrs: layer.svgAttrs, mapping: MappingPayload(layer.mapping)))
                collect(layer.children)
            }
        }
        collect(layers)
        let locations: Locations = try await request("project.bindFrame", params: Frame(revision: revision, timeTarget: timeTarget, time: time, duration: duration, nodes: nodes, root: root, preview: preview, previewProperties: previewProperties))
        frameIsCurrent = isCurrent
        let identities = Set(nodes.map { [$0.id, $0.permanentId] })
        var result: [String: SourceMapping] = [:]
        for link in locations.instances where identities.contains([link.id, link.permanentId]) {
            result[link.permanentId] = SourceMapping(
                status: .exact, precision: .exact, sourceKind: "runtime-trace", fallbackTier: .callsite,
                fallbackLabel: "Call site", locatable: true, callsite: link.callsite, definition: link.definition
            )
        }
        return result
    }

    public func setProperty(layerId: String, key: String, value: String, scope: EditScopeChoice? = nil, reviewed: String? = nil) async throws -> BridgeEditResult {
        var params = ["layerId": layerId, "key": key, "value": value]
        params["scope"] = scope?.rawValue
        return try await submit("property.set", checking: [layerId], reviewed: reviewed, params: params)
    }

    public func inspectProperties(
        layerId: String, svgAttrs: [String: String], computedStyles: [String: String], elementPath: [Int]? = nil,
        semanticRole: String? = nil, layerKind: String? = nil, dynamicCount: Int? = nil, mapping: SourceMapping? = nil
    ) async throws -> PropertyInspectResponse {
        struct Params: Encodable {
            let layerId: String
            let svgAttrs: [String: String]
            let computedStyles: [String: String]
            let elementPath: [Int]?
            let semanticRole: String?
            let layerKind: String?
            let dynamicCount: Int?
            let mapping: MappingPayload?
        }
        return try await request("property.inspect", checking: [layerId], params: Params(
            layerId: layerId, svgAttrs: svgAttrs, computedStyles: computedStyles, elementPath: elementPath,
            semanticRole: semanticRole, layerKind: layerKind, dynamicCount: dynamicCount, mapping: mapping.map(MappingPayload.init)
        ))
    }

    public func editExpression(
        file: String, start: Int, end: Int, replacement: String, layerId: String, propertyKey: String,
        scope: EditScopeChoice? = nil, permanentId: String? = nil, expected: String
    ) async throws -> ExpressionEditResponse {
        struct Params: Encodable {
            let file: String
            let start: Int
            let end: Int
            let replacement: String
            let layerId: String
            let propertyKey: String
            let scope: EditScopeChoice?
            let permanentId: String?
            let expected: String
        }
        return try await submit("property.editExpression", checking: [layerId], params: Params(
            file: file, start: start, end: end, replacement: replacement,
            layerId: layerId, propertyKey: propertyKey, scope: scope, permanentId: permanentId, expected: expected
        ))
    }

    public func sampleAnimation(_ track: AnimationTrack, at time: Double, observation: RuntimeDOMLayerInput) async throws -> AnimationTrack {
        struct Sample: Encodable {
            let layerId: String
            let permanentId: String
            let trackId: String
            let time: Double
            let observation: RuntimeDOMLayerInput
        }
        let sample = Sample(layerId: track.layerId, permanentId: track.objectPermanentId, trackId: track.id,
                            time: time, observation: observation)
        return try await request("animation.sample", checking: [track.layerId], params: sample)
    }

    public func inspectAnimations() async throws -> AnimationInspectResponse {
        try await request("animation.inspect", params: EmptyParams())
    }

    public func editAnimationKeyframe(payload: [String: MotifJSONValue], reviewed: String? = nil) async throws -> AnimationKeyframeEditResponse {
        guard case .string(let layerID) = payload["layerId"] else { throw SourceBridgeError.invalidResponse }
        return try await submit("animation.editKeyframe", checking: [layerID], reviewed: reviewed, params: payload)
    }

    private struct KeyframeOwner: Decodable { let layerId: String }

    public func editAnimationKeyframe(payload: some Encodable & Sendable) async throws -> AnimationKeyframeEditResponse {
        let layer = try JSONDecoder().decode(KeyframeOwner.self, from: JSONEncoder().encode(payload))
        return try await submit("animation.editKeyframe", checking: [layer.layerId], params: payload)
    }

    public func importImageAsset(
        sourcePath: String, x: Double, y: Double, width: Double, height: Double,
        label: String, parentGroupId: String? = nil, sourceOrigin: BridgeRuntimeOrigin? = nil,
        layerId: String? = nil, transform: String? = nil
    ) async throws -> AssetImportResponse {
        struct Params: Encodable {
            let sourcePath: String
            let x: Double
            let y: Double
            let width: Double
            let height: Double
            let label: String
            let parentGroupId: String?
            let sourceOrigin: BridgeRuntimeOrigin?
            let layerId: String?
            let transform: String?
        }
        return try await submit("asset.importImage", checking: [parentGroupId], params: Params(
            sourcePath: sourcePath, x: x, y: y, width: width, height: height, label: label,
            parentGroupId: parentGroupId, sourceOrigin: sourceOrigin, layerId: layerId, transform: transform
        ))
    }

    public func importAudioAsset(sourcePath: String) async throws -> AssetImportResponse {
        try await submit("asset.importAudio", params: ["sourcePath": sourcePath])
    }

    public func assetCatalog() async throws -> AssetCatalog {
        try await request("asset.catalog", params: [String: String]())
    }

    public func assetPreview(_ params: [String: MotifJSONValue]) async throws -> AssetPreview {
        try await request("asset.preview", params: params)
    }

    public func assetDetail(_ params: [String: MotifJSONValue]) async throws -> AssetDetail {
        try await request("asset.detail", params: params)
    }

    public func extractAsset(_ name: String) async throws -> AssetTransfer {
        try await request("asset.extract", params: ["assetPath": name])
    }

    public func changeAsset(_ method: String, _ params: [String: MotifJSONValue], reviewed: String? = nil) async throws -> BridgeEditResult {
        guard ["asset.add", "asset.place", "asset.configure"].contains(method) else { throw SourceBridgeError.invalidResponse }
        return try await submit(method, checking: method == "asset.add" ? nil : [], reviewed: reviewed, params: params)
    }

    public func editTimeline(_ params: [String: MotifJSONValue], reviewed: String? = nil) async throws -> BridgeEditResult {
        try await submit("timeline.edit", checking: [], reviewed: reviewed, params: params)
    }

    public func reorderShots(shotIds: [String]) async throws -> ShotReorderResponse {
        try await submit("timeline.reorderShots", params: ["shotIds": shotIds])
    }

    public func createLayer(
        file: String?, parentId: String?, layerId: String, label: String, tag: String, attributes: [String: String],
        sourceOrigin: BridgeRuntimeOrigin? = nil, viewBox: StageViewBox? = nil, parentWorldMatrix: [Double]? = nil
    ) async throws -> BridgeEditResult {
        struct Params: Encodable {
            let file: String?
            let parentId: String?
            let layerId: String
            let label: String
            let tag: String
            let attributes: [String: String]
            let sourceOrigin: BridgeRuntimeOrigin?
            let viewBox: StageViewBox?
            let parentWorldMatrix: [Double]?
        }
        return try await submit("layer.create", checking: [parentId], params: Params(
            file: file, parentId: parentId, layerId: layerId, label: label, tag: tag, attributes: attributes,
            sourceOrigin: sourceOrigin, viewBox: viewBox, parentWorldMatrix: parentWorldMatrix
        ))
    }

    public func deleteLayers(layerIds: [String]) async throws -> BridgeEditResult {
        try await submit("layer.delete", checking: layerIds, params: ["layerIds": layerIds])
    }

    public func duplicateLayers(layerIds: [String]) async throws -> BridgeEditResult {
        try await submit("layer.duplicate", checking: layerIds, params: ["layerIds": layerIds])
    }

    public func renameLayer(layerId: String, newLabel: String, sourceOrigin: BridgeRuntimeOrigin? = nil) async throws -> BridgeEditResult {
        struct Params: Encodable {
            let layerId: String
            let newLabel: String
            let sourceOrigin: BridgeRuntimeOrigin?
        }
        return try await submit("layer.rename", checking: [layerId], params: Params(layerId: layerId, newLabel: newLabel, sourceOrigin: sourceOrigin))
    }

    public func reorderLayer(
        layerId: String, direction: String, targetParentId: String?, targetIndex: Int?
    ) async throws -> BridgeEditResult {
        struct Params: Encodable {
            let layerId: String
            let direction: String
            let targetParentId: String?
            let targetIndex: Int?
        }
        return try await submit("layer.reorder", checking: [layerId, targetParentId], params: Params(
            layerId: layerId, direction: direction, targetParentId: targetParentId, targetIndex: targetIndex
        ))
    }

    public func groupLayers(layerIds: [String], groupId: String, groupLabel: String) async throws -> BridgeEditResult {
        struct Params: Encodable {
            let layerIds: [String]
            let groupId: String
            let groupLabel: String
        }
        return try await submit("layer.group", checking: layerIds, params: Params(
            layerIds: layerIds, groupId: groupId, groupLabel: groupLabel
        ))
    }

    public func ungroupLayer(groupId: String) async throws -> BridgeEditResult {
        try await submit("layer.ungroup", checking: [groupId], params: ["groupId": groupId])
    }

    public func setLayerCompositing(
        layerId: String, opacity: Double?, blendMode: LayerBlendMode?, maskRef: String?, clipPathRef: String?, sourceOrigin: BridgeRuntimeOrigin? = nil,
        scope: EditScopeChoice? = nil
    ) async throws -> BridgeEditResult {
        struct Params: Encodable {
            let layerId: String
            let opacity: Double?
            let blendMode: String?
            let maskRef: String?
            let clipPathRef: String?
            let sourceOrigin: BridgeRuntimeOrigin?
            let scope: EditScopeChoice?
        }
        // The bridge uses a distinct token to remove group isolation.
        let mode = blendMode.map { $0 == .passThrough ? $0.rawValue : $0.cssValue }
        return try await submit("layer.compositing", checking: [layerId], params: Params(
            layerId: layerId, opacity: opacity, blendMode: mode, maskRef: maskRef, clipPathRef: clipPathRef, sourceOrigin: sourceOrigin, scope: scope
        ))
    }

    public func undo() async throws -> BridgeUndoRedoResult {
        try await request("history.undo", params: EmptyParams())
    }

    public func redo() async throws -> BridgeUndoRedoResult {
        try await request("history.redo", params: EmptyParams())
    }

    public func diff() async throws -> BridgeDiffResult {
        try await request("project.diff", params: EmptyParams())
    }

    public func traceDraft(duration: Double? = nil, sceneTable: String? = nil, attribute: String? = nil) async throws -> BridgeTraceDraft {
        struct Params: Encodable {
            let duration: Double?
            let sceneTable: String?
            let attribute: String?
        }
        return try await request("project.traceDraft", params: Params(duration: duration, sceneTable: sceneTable, attribute: attribute))
    }

    public func prepareSave() async throws -> BridgeSaveCandidate {
        try await request("project.prepareSave", params: EmptyParams())
    }

    public func save(_ candidate: BridgeSaveCandidate) async throws -> BridgeSaveResult {
        try await request("project.save", saveVersion: candidate.version, params: ["validationToken": candidate.token])
    }

    public func scanExternalChanges() async throws -> BridgeScanResult {
        try await request("project.scan", params: EmptyParams())
    }

    public func closeProject() async throws {
        let _: MotifJSONValue = try await request("project.close", params: EmptyParams())
    }

    public func exportHtmlReview(
        outputPath: String, mode: BridgeHTMLReviewMode = .singleFile, title: String? = nil,
        inTime: Double? = nil, outTime: Double? = nil, fps: Double = 24, overwrite: Bool = false,
        expectedRevision: String? = nil, audioPath: String? = nil, audioOffsetSeconds: Double = 0, includeAudio: Bool = true,
        mixedAudio: Data? = nil, duration: Double? = nil, rangeFrameCount: Int? = nil, requestedData: Set<String> = [], requestedModules: Set<String> = []
    ) async throws -> BridgeHTMLReviewResult {
        struct Params: Encodable {
            let outputPath: String
            let mode: BridgeHTMLReviewMode
            let title: String?
            let inTime: Double?
            let outTime: Double?
            let fps: Double
            let overwrite: Bool
            let expectedRevision: String?
            let audioPath: String?
            let audioOffsetSeconds: Double
            let includeAudio: Bool
            let mixedAudio: Data?
            let duration: Double?
            let rangeFrameCount: Int?
            let requestedData: Set<String>
            let requestedModules: Set<String>
        }
        return try await request("export.htmlReview", params: Params(
            outputPath: outputPath, mode: mode, title: title, inTime: inTime, outTime: outTime,
            fps: fps, overwrite: overwrite, expectedRevision: expectedRevision,
            audioPath: audioPath, audioOffsetSeconds: audioOffsetSeconds, includeAudio: includeAudio, mixedAudio: mixedAudio, duration: duration,
            rangeFrameCount: rangeFrameCount, requestedData: requestedData, requestedModules: requestedModules
        ))
    }

    public func shutdown() async {
        closed = true
        frameIsCurrent = nil
        let active = connection
        connection = nil
        await active?.stop()
    }

    public func inspectOperation(_ method: String, params: [String: MotifJSONValue]) async throws -> BridgeOperationOption {
        let intent = BridgeIntent(method: method, params: params)
        let option: BridgeOperationOption = try await request("operation.inspect", params: intent)
        if let frameIsCurrent, !(await frameIsCurrent(option.targets, option.properties ?? [])) {
            throw SourceBridgeError.remote(code: "STALE_MAPPING", message: "当前画面或属性锁已变化")
        }
        return option
    }

    public func calculateExpression(layerId: String, propertyKey: String, expected: String,
                                    values: [String: Double]) async throws -> ExpressionCalculation {
        struct Params: Encodable {
            let layerId: String
            let propertyKey: String
            let expected: String
            let values: [String: Double]
        }
        return try await request("property.calculate", params: Params(layerId: layerId, propertyKey: propertyKey,
                                                                    expected: expected, values: values))
    }

    public func timelinePreview(_ params: [String: MotifJSONValue], version: BridgeWorkspaceVersion) async throws -> [String: String] {
        struct Preview: Decodable {
            let version: BridgeWorkspaceVersion?
            let files: [String: String]?
            let reason: String?
        }
        let result: Preview = try await request("timeline.preview", params: params)
        guard result.version == version, let files = result.files else {
            throw SourceBridgeError.remote(code: "PREVIEW_UNAVAILABLE", message: result.reason ?? "片段已变化")
        }
        return files
    }

    private func submit<Params: Encodable, Result: Decodable>(
        _ method: String, checking targets: [String?]? = nil, reviewed: String? = nil, params: Params
    ) async throws -> Result {
        let intent = BridgeIntent(method: method, params: params)
        let option: BridgeOperationOption = try await request("operation.inspect", params: intent)
        guard reviewed == nil || reviewed == option.digest else {
            throw SourceBridgeError.remote(code: "STALE_MAPPING", message: "编辑目标、修订或范围已变化，请重新检查")
        }
        var resolved = targets
        if !option.targets.isEmpty { resolved = option.targets }
        return try await request(method, checking: resolved, properties: option.properties ?? [],
                                 planDigest: option.digest, params: params)
    }

    private func request<Params: Encodable, Result: Decodable>(
        _ method: String, checking targets: [String?]? = nil, properties: [String] = [],
        planDigest: String? = nil, saveVersion: BridgeWorkspaceVersion? = nil, params: Params
    ) async throws -> Result {
        guard !closed else { throw SourceBridgeError.processStopped }
        if method != "transaction.resolve" { try Task.checkCancellation() }
        let checkFrame = targets == nil ? nil : frameIsCurrent
        let ids = targets?.compactMap { $0 } ?? []
        if let checkFrame, !(await checkFrame(ids, properties)) {
            throw SourceBridgeError.remote(code: "STALE_MAPPING", message: "目标或画面已变化，请重新选择")
        }
        // A clean prepareSave may have adopted new disk bytes. Save exactly
        // that reviewed publication, including its document ID and epoch.
        let baseVersion: BridgeWorkspaceVersion?
        if let saveVersion { baseVersion = saveVersion }
        else { baseVersion = method == "transaction.resolve" ? nil : await version?() }
        // Either awaited check can outlive a project switch. Shutdown is final
        // for this client, even when no subprocess has been started yet.
        guard !closed else { throw SourceBridgeError.processStopped }
        nextID += 1
        let id = nextID
        var request = try JSONEncoder().encode(BridgeRequest(id: id, method: method, params: params,
            planDigest: planDigest, expectedRevision: baseVersion?.revision, expectedEpoch: baseVersion?.epoch, expectedDocumentId: baseVersion?.documentId))
        request.append(0x0a)
        let active: BridgeConnection
        if let connection {
            active = connection
        } else {
            active = try BridgeConnection(bridgeURL: Self.resolveBridge(bridgeURL))
            connection = active
        }
        let line: Data
        do {
            line = try await active.exchange(request)
        } catch {
            if connection === active { connection = nil }
            await active.stop()
            throw error
        }
        let response: BridgeResponse<Result>
        do {
            response = try JSONDecoder().decode(BridgeResponse<Result>.self, from: line)
            guard response.id == id else { throw SourceBridgeError.responseMismatch(expected: id, received: response.id) }
            if let error = response.error { throw SourceBridgeError.remote(code: error.code, message: error.message) }
            guard response.result != nil else { throw SourceBridgeError.invalidResponse }
        } catch {
            // A mismatched result schema must not strand an unconfirmed candidate on the server.
            if let envelope = try? JSONDecoder().decode(CandidateEnvelope.self, from: line),
               envelope.id == id, let token = envelope.candidate?.token {
                try await resolve(token, accept: false, on: active)
            }
            throw error
        }
        if let candidate = response.candidate {
            do {
                guard let validate, let plan = candidate.validation else { throw SourceBridgeError.invalidResponse }
                if let baseVersion {
                    guard candidate.documentId == baseVersion.documentId,
                          plan.baseEpoch == baseVersion.epoch, plan.baseRevision == baseVersion.revision else {
                        throw SourceBridgeError.remote(code: "STALE_MAPPING", message: "候选不属于当前工作区")
                    }
                }
                try await validate(candidate)
                if let baseVersion, await version?() != baseVersion {
                    throw SourceBridgeError.remote(code: "STALE_MAPPING", message: "验证期间工作区修订已改变")
                }
                let validatedIDs = Array(Set(ids + plan.targets.compactMap(\.runtimeId))).sorted()
                if let checkFrame, !(await checkFrame(validatedIDs, properties)) {
                    throw SourceBridgeError.remote(code: "STALE_MAPPING", message: "验证期间画面已变化，已撤销本次操作")
                }
                try Task.checkCancellation()
            } catch {
                try await resolve(candidate.token, accept: false, on: active)
                throw error
            }
            try await resolve(candidate.token, accept: true, on: active)
        }
        guard let result = response.result else { throw SourceBridgeError.invalidResponse }
        return result
    }

    private func resolve(_ token: String, accept: Bool, on active: BridgeConnection) async throws {
        guard connection === active else { throw SourceBridgeError.processStopped }
        struct Resolution: Encodable { let token: String; let accept: Bool }
        let _: MotifJSONValue = try await request("transaction.resolve", params: Resolution(token: token, accept: accept))
    }

    public static func threeObserverScript() throws -> String {
        let root = try resolveBridge(nil).deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("runtime/engine/three-observer.js"), encoding: .utf8)
    }

    public static func sceneClockScript() throws -> String {
        let root = try resolveBridge(nil).deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent("runtime/engine/scene-clock.js"), encoding: .utf8)
    }

    private static func resolveBridge(_ bridgeURL: URL?) throws -> URL {
        let files = FileManager.default
        if let bridgeURL {
            guard bridgeURL.isFileURL, files.isReadableFile(atPath: bridgeURL.path) else {
                throw SourceBridgeError.bridgeNotFound
            }
            return bridgeURL
        }
        if Bundle.main.bundleURL.pathExtension == "app" {
            guard let bundled = Bundle.main.resourceURL?.appendingPathComponent("source-bridge/bridge.cjs"),
                  files.isReadableFile(atPath: bundled.path) else { throw SourceBridgeError.bridgeNotFound }
            return bundled
        }
        let starts = [
            URL(fileURLWithPath: #filePath).deletingLastPathComponent(),
            URL(fileURLWithPath: files.currentDirectoryPath, isDirectory: true)
        ]
        for start in starts {
            var directory = start.standardizedFileURL
            while true {
                let candidate = directory.appendingPathComponent("Tools/source-bridge/bridge.cjs")
                if files.isReadableFile(atPath: candidate.path) { return candidate }
                let parent = directory.deletingLastPathComponent()
                if parent.path == directory.path { break }
                directory = parent
            }
        }
        throw SourceBridgeError.bridgeNotFound
    }
}

private struct EmptyParams: Encodable {}

private struct BridgeIntent<Params: Encodable>: Encodable {
    let method: String
    let params: Params
}

public struct BridgeOperationOption: Codable, Equatable, Sendable {
    public let operation: String
    public let digest: String
    public let targets: [String]
    public let properties: [String]?
    public let ok: Bool
    public let reason: String?
    public let scopeInfo: EditScopeInfo?
    public let needsScopeConfirmation: Bool?
    public let previewOnly: Bool
    public let version: BridgeWorkspaceVersion?
    public let identity: [MotifJSONValue]?
    public let ranges: [MotifJSONValue]?
    public let timing: MotifJSONValue?
    public let resources: [MotifJSONValue]?
    public let observedAt: Double?
}

private struct BridgeRequest<Params: Encodable>: Encodable {
    let id: Int
    let method: String
    let params: Params
    let planDigest: String?
    let expectedRevision: String?
    let expectedEpoch: Int?
    let expectedDocumentId: String?
}

private struct CandidateEnvelope: Decodable {
    struct Pending: Decodable { let token: String }
    let id: Int?
    let candidate: Pending?
}

private struct BridgeResponse<Result: Decodable>: Decodable {
    struct Failure: Decodable {
        let code: String
        let message: String
    }

    let id: Int?
    let result: Result?
    let candidate: BridgeSaveCandidate?
    let error: Failure?
}

private struct MappingPayload: Encodable {
    let status: String
    let precision: MappingPrecision
    let sourceKind: String?
    let callsite: SourceLocation?
    let definition: SourceLocation?
    let file: String?
    let start: Int?
    let end: Int?

    init(_ mapping: SourceMapping) {
        switch mapping.status {
        case .exact: status = "exact"
        case .callsiteOnly: status = "callsite-only"
        case .definitionOnly: status = "definition-only"
        case .dynamicParent: status = "dynamic-parent"
        case .unmapped: status = "unmapped"
        }
        precision = mapping.precision
        sourceKind = mapping.sourceKind
        callsite = mapping.callsite
        definition = mapping.definition
        let location = callsite ?? definition
        file = location?.file
        start = location?.start
        end = location?.end
    }
}

private final class BridgeConnection: Sendable {
    private let process: Process
    private let input: FileHandle
    private let output: FileHandle
    private let queue = DispatchQueue(label: "MotifCore.SourceBridge")
    private let exited = DispatchGroup()

    init(bridgeURL: URL) throws {
        process = Process()
        let stdin = Pipe()
        let stdout = Pipe()
        input = stdin.fileHandleForWriting
        output = stdout.fileHandleForReading

        let arguments = [bridgeURL.path]
        if let node = ["/opt/homebrew/bin/node", "/usr/local/bin/node"]
            .first(where: { FileManager.default.isExecutableFile(atPath: $0) }) {
            process.executableURL = URL(fileURLWithPath: node)
            process.arguments = arguments
        } else {
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = ["node"] + arguments
        }
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.standardError
        // Surface a dead child as an I/O error even if it exits just before a write.
        _ = fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1)
        exited.enter()
        process.terminationHandler = { [exited] _ in exited.leave() }
        do { try process.run() } catch { exited.leave(); throw error }
    }

    deinit {
        try? input.close()
        try? output.close()
    }

    func exchange(_ request: Data) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result { try self.exchangeOnQueue(request) })
            }
        }
    }

    func stop() async {
        // A hung request must not prevent explicit shutdown from reaching the process.
        let deadline = DispatchWorkItem {
            if self.process.isRunning { _ = kill(self.process.processIdentifier, SIGKILL) }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 1, execute: deadline)
        try? input.close()
        await withCheckedContinuation { continuation in
            // Installing the exit notification before run also covers a child
            // that has already exited when the last request returns.
            exited.notify(queue: .global()) { continuation.resume() }
        }
        deadline.cancel()
    }

    private func exchangeOnQueue(_ request: Data) throws -> Data {
        // Only one RPC is in flight because bridge mutations share one Node session.
        guard process.isRunning else { throw SourceBridgeError.processStopped }
        try input.write(contentsOf: request)
        var line = Data()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        var descriptor = pollfd(fd: output.fileDescriptor, events: Int16(POLLIN), revents: 0)
        while true {
            let ready = poll(&descriptor, 1, 250)
            if ready == 0 {
                guard process.isRunning else { throw SourceBridgeError.processStopped }
                continue
            }
            if ready < 0 {
                if errno == EINTR { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            let count = buffer.withUnsafeMutableBytes {
                Darwin.read(output.fileDescriptor, $0.baseAddress, $0.count)
            }
            if count == 0 { throw SourceBridgeError.processStopped }
            if count < 0 {
                if errno == EINTR { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            line.append(contentsOf: buffer.prefix(count))
            if line.last == 0x0a { return line }
        }
    }
}

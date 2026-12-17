import AppKit
import AVFoundation
import Foundation
import MotifCore
import Observation
import SwiftUI
import UniformTypeIdentifiers

public enum WorkspaceMode: String, CaseIterable, Identifiable {
    case edit = "编辑"
    case export = "导出"
    public var id: String { rawValue }
}

public enum ABCompareMode: String, CaseIterable, Identifiable {
    case single = "单画面"
    case toggle = "A/B 切换"
    case split = "分割对比"
    case sideBySide = "双屏对照"
    case onion = "洋葱皮"
    public var id: String { rawValue }
}

public struct PendingScopePrompt: Identifiable, Sendable {
    public let id = UUID()
    public let objectId: String
    public let permanentId: String
    public let runtimeToken: String
    public let generation: Int
    public let scopeInfo: EditScopeInfo
    enum Action: Sendable {
        case transform(TransformDelta)
        case property(String, String)
        case compositing(WorkbenchStore.CompositingChange)
        case appearance(VectorAppearance)
        case path(session: UUID, base: VectorPath, proposed: VectorPath, subpath: Int, anchor: Int)
    }
    let action: Action
    let version: BridgeWorkspaceVersion?
}

public struct QAFilmstripFrame: Identifiable {
    public let id = UUID()
    public let frameIndex: Int
    public let time: Double
    public let image: NSImage
    public let status: String
}

public struct CanvasHitCandidate: Sendable, Codable, Equatable {
    public let elementPath: [Int]
    public let runtimeToken: String
}

public struct CanvasHitResult: Sendable, Codable, Equatable {
    public let selectedLayerId: String?
    public let selectedPermanentId: String?
    public let matchedLayerIds: [String]
    public let skippedHiddenIds: [String]
    public let skippedLockedIds: [String]
    public let expandedAncestors: [String]
}

public struct RuntimeDOMInspectRequest: Sendable, Codable, Equatable {
    public let id: String
    public let runtimeToken: String?
}

public struct RuntimeDOMRect: Sendable, Codable, Equatable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double
}

public struct RuntimeDOMNodeState: Sendable, Codable, Equatable {
    public let id: String?
    public let found: Bool
    public let tag: String?
    public let elementPath: [Int]?
    public let computedVisibility: String?
    public let computedOpacity: Double?
    public let computedDisplay: String?
    public let computedPointerEvents: String?
    public let renderedVisible: Bool
    public let transformAttr: String?
    public let rect: RuntimeDOMRect?
}

public struct RuntimeDOMInspectionReport: Sendable, Codable, Equatable {
    public let ok: Bool
    public let hasSvg: Bool
    public let time: Double?
    public let observation: Int?
    public let nodes: [RuntimeDOMNodeState]
}

public enum UnsavedGuardContext: Sendable, Equatable {
    case closeWindow
    case quitApp
    case switchProject
    case closeProject
    case closeTab(file: String)

    public var title: String {
        switch self {
        case .closeWindow: "关闭窗口前是否保存修改？"
        case .quitApp: "退出 Motif Code 前是否保存修改？"
        case .switchProject: "切换工程前是否保存修改？"
        case .closeProject: "关闭工程前是否保存修改？"
        case .closeTab(let file): "关闭 \((file as NSString).lastPathComponent) 前是否保存修改？"
        }
    }
}

public enum UnsavedGuardChoice: String, Sendable, Codable, Equatable {
    case save
    case discard
    case cancel
}

public struct UnsavedGuardOutcome: Sendable, Codable, Equatable {
    public let proceed: Bool
    public let choice: UnsavedGuardChoice
    public let saved: Bool
    public let dirtyFiles: [String]
    public let error: String?
}

extension AnimationTrack {
    // Both source planners store stop times to one microsecond.
    func stop(at seconds: Double) -> AnimationKeyframe? {
        let time = (sourceSeconds(at: seconds) * 1e6).rounded()
        let matches = keyframes.filter { ($0.time.seconds * 1e6).rounded() == time }
        return matches.count == 1 ? matches[0] : nil
    }
}

public struct StagePathSnapshot: Sendable, Codable, Equatable {
    public var renderedD: String? = nil
    public let tag: String
    public let d: String?
    public let attrs: [String: String]
    public let worldMatrix: [Double]?
    public let parentMatrix: [Double]?
    public let viewBox: StageViewBox?
    public let elementPath: [Int]?

    public var affineWorldMatrix: AffineMatrix2D? {
        guard let m = worldMatrix, m.count == 6 else { return nil }
        return AffineMatrix2D(a: m[0], b: m[1], c: m[2], d: m[3], tx: m[4], ty: m[5])
    }
}

public struct MotifDiagnosticLogEntry: Sendable, Codable, Equatable, Identifiable {
    public let id: UUID
    public let timestamp: String
    public let level: String
    public let source: String
    public let message: String
}

public struct StageDefsCatalog: Sendable, Equatable {
    public var masks: [String]
    public var clipPaths: [String]
    public var gradients: [String]
    public var patterns: [String]
    public var filters: [String]

    public init(masks: [String] = [], clipPaths: [String] = [], gradients: [String] = [], patterns: [String] = [], filters: [String] = []) {
        self.masks = masks
        self.clipPaths = clipPaths
        self.gradients = gradients
        self.patterns = patterns
        self.filters = filters
    }
}

public enum CurveGraphMode: String, Sendable, CaseIterable {
    case value = "数值曲线"
    case speed = "速度曲线"
}

@MainActor
@Observable
public final class WorkbenchStore {
    // Mode & layout toggles
    #if DEBUG
    public let isPreviewMock: Bool
    #else
    public var isPreviewMock: Bool { false }
    #endif
    public var workspaceMode: WorkspaceMode = .edit {
        didSet { if oldValue != workspaceMode { refreshExportPreflight() } }
    }
    public var showLibraryPanel: Bool = true
    // Keep both requests through resizing. In a narrow window the last pane
    // explicitly opened wins, including when its toolbar button is toggled.
    private enum RightPane { case inspector, source }
    private var openRightPanes: [RightPane] = [.source, .inspector]
    var canSplitRightPanes = true
    private func isVisible(_ pane: RightPane) -> Bool {
        canSplitRightPanes ? openRightPanes.contains(pane) : openRightPanes.last == pane
    }
    private func setPane(_ pane: RightPane, visible: Bool) {
        openRightPanes.removeAll { $0 == pane }
        if visible { openRightPanes.append(pane) }
    }
    public var showInspectorPanel: Bool {
        get { isVisible(.inspector) }
        set { setPane(.inspector, visible: newValue) }
    }
    public var showSourceDrawer: Bool {
        get { isVisible(.source) }
        set { setPane(.source, visible: newValue) }
    }
    public var showTimelineDock: Bool = true
    public var showCurveEditor: Bool = false
    public var showDiffSheet: Bool = false
    public var showQASheet: Bool = false
    public var showSelectionBounds: Bool = true
    public var libraryPanelWidth: CGFloat = 252
    public var inspectorPanelWidth: CGFloat = 304
    public var sourcePanelWidth: CGFloat = 420
    // Allow one complete layer row even with non-overlay scroll bars.
    static let timelineHeightWithControls: CGFloat = 112
    private(set) var timelineDockFraction: CGFloat = 0.5

    private var heightWithCurves: CGFloat {
        guard showCurveEditor else { return 0 }
        return Self.timelineHeightWithControls + (animationTracks.isEmpty ? 50 : 190)
    }

    func timelineHeight(in availableHeight: CGFloat) -> CGFloat {
        // Opening curves can borrow space temporarily. Closing them restores
        // the chosen split unless the user has moved the divider since.
        min(availableHeight * 0.7, max(heightWithCurves, availableHeight * timelineDockFraction))
    }

    func resizeTimelineDock(by delta: CGFloat, availableHeight: CGFloat) {
        guard availableHeight > 0, delta != 0 else { return }
        let height = timelineHeight(in: availableHeight) - delta
        if showCurveEditor && height < heightWithCurves { showCurveEditor = false }
        timelineDockFraction = min(0.7, max(0.1, height / availableHeight))
    }

    public var stageViewBox: StageViewBox = StageViewBox(x: 0, y: 0, w: 1920, h: 1080)
    public var stageZoom: CGFloat = 1.0
    public var stagePanOffset: CGSize = .zero
    public var editorFontSize: Double = 12.0
    public var editorWordWrap: Bool = true
    public var isAudioMuted: Bool = false
    public var recentProjects: [String] = []

    public func resetStageViewport() {
        stageZoom = 1.0
        stagePanOffset = .zero
    }

    // MCP Server state (default OFF per spec; strictly on-demand)
    public var mcpStatus: MotifMCPServerStatus = .off
    public var mcpDescriptor: MotifMCPRuntimeDescriptor?
    public var diagnosticLogs: [MotifDiagnosticLogEntry] = []

    // Project & source state
    var draft = ProjectDraft()
    @ObservationIgnored let editorActions = EditorActions()
    @ObservationIgnored private var sourceWriter: Task<Void, Never>?
    public var projectRoot: URL? { draft.root }
    public var projectName: String = "未打开工程"
    public var entry: String { draft.entry }
    public var entries: [String] { draft.entries }
    public var files: [String: String] { draft.files }
    public var assetFiles: [String] { draft.assetFiles }
    public var dirty: Bool {
        !draft.textQueue.isEmpty || draft.dirty || draft.metadataPending || draft.savedAudio.map { $0 != audioSelection } == true
    }
    public var dirtyFiles: Set<String> { draft.dirtyFiles.union(draft.textQueue.map { $0.file }) }
    public var autoUpdate: Bool = true
    public var statusMessage: String = "就绪"
    public var errorBanner: String?
    /// True persistent syntax/parse error in the current source workspace (only this blocks saving).
    public var sourceSyntaxError: String?
    public var canUndo: Bool { draft.canUndo || draft.rejectedInput != nil }
    public var canRedo: Bool { draft.canRedo }

    // Source tabs & selection highlight
    public var openTabs: [String] = []
    public var activeTab: String = ""
    public var highlightedLocation: SourceLocation?
    public var findQuery: String = ""
    public var showFindBar: Bool = false

    // Timeline, playback & audio
    public var currentTime: Double = 0
    public var currentTick: MediaTick {
        get { MediaTick.fromSeconds(currentTime) }
        set { currentTime = newValue.seconds }
    }
    public var duration: Double {
        get { draft.measuredDuration ?? 90 }
        set { draft.measuredDuration = newValue }
    }
    private var hasExplicitExportMarks = false
    public var fps: RationalFPS = .fps24 {
        didSet {
            guard oldValue != fps else { return }
            timelineSurvey.reset()
            timelineView.resetObservations()
            if let proof = inspectedProof, let viewport = documentViewport {
                timelineSurvey.update(self, draft: proof, viewport: viewport)
                timelineView.observe(layers, at: currentTime, bindings: motion.livePlacements)
            }
        }
    }
    public private(set) var isPlaying = false
    public var inTime: Double = 0
    public var outTime: Double = 5.0
    private(set) var authorCues: [AuthorCue] = []
    private(set) var editTimeTarget = EditTimeTarget.instance
    public var markers: [TimelineMarker] = []
    public var waveformPeaks: [Float] = []
    public var audioURL: URL?
    private var stagedAudio: StagedAudio?
    var stagedAudioPath: String? { stagedAudio?.path }
    public var audioTrack: AudioTrackState = AudioTrackState()
    var timelineView = TimelineProjection()
    let timelineSurvey = TimelineSurvey()
    @ObservationIgnored var timelineDropAreas: [TimelineDropArea] = []
    let library = AssetLibrary()

    var motion = MotionSession()
    let timelinePreview = TimelineEditPreview()
    var placements: [SourcePlacement] {
        motion.placementVersion == draft.version ? motion.placements : []
    }

    func livePlacementID(for layer: MotifLayer) -> String? {
        guard motion.placementVersion == draft.version, hasCurrentRuntimeFrame else { return nil }
        return motion.livePlacements[layer.permanentId]
    }

    func placement(for layer: MotifLayer) -> SourcePlacement? {
        guard let id = livePlacementID(for: layer) else { return nil }
        return placements.first { $0.id == id }
    }
    public private(set) var animationTracks: [AnimationTrack] {
        get { motion.tracks }
        set { motion.tracks = newValue }
    }
    private var propertyPlans: [LayerPropertyDescriptor] = []
    public var layerProperties: [LayerPropertyDescriptor] {
        get {
            guard let layer = selectedLayer else { return propertyPlans }
            let needsPreview = !isPreviewMock && hasCurrentRuntimeFrame && (frameSource == nil || propertyPlans.isEmpty)
            if !needsPreview { return layer.applyingLocks(to: propertyPlans) }
            let bound = frameSource == nil ? [] : (motion.plans[layer.permanentId] ?? []).filter { $0.instanceId == layer.id }
            let keys = Set(bound.map(\.propertyKey))
            let runtime = previewDescriptors(for: layer).filter { !keys.contains($0.propertyKey) }
            return layer.applyingLocks(to: bound + runtime)
        }
        set { propertyPlans = newValue }
    }
    public var selectedTrackId: String? {
        get { motion.selectedID }
        set {
            guard motion.selectedID != newValue else { return }
            motion.selectedID = newValue
            guard let layer = selectedLayer else { return }
            if let binding = vectorBinding, inspectorTrack(for: layer, key: "d") != binding.track {
                exitVectorEditMode()
            }
            if opacityDrag != nil, tracks(for: layer, key: "opacity").count > 1 {
                cancelOpacityDrag()
            }
        }
    }
    public var selectedKeyframeIds: Set<String> {
        get { motion.selectedKeys }
        set { motion.selectedKeys = newValue }
    }
    public var curveGraphMode: CurveGraphMode = .value
    public var timelineSnapEnabled: Bool = true
    static let timelineZoomRange = 1.0...24.0
    public var timelineZoom: Double = 1.0

    func setTimelineZoom(_ value: Double) {
        guard value.isFinite else { return }
        timelineZoom = min(Self.timelineZoomRange.upperBound, max(Self.timelineZoomRange.lowerBound, value))
    }
    public var activeExpressionDescriptor: LayerPropertyDescriptor?
    public var memoryBinaryAssets: [String: Data] { draft.pendingAssets }

    // Layers, multi-selection, mapping, compositing & inspector
    public var layers: [MotifLayer] = []
    let threeView = ThreeMonitor()
    public var layerSelection = LayerSelectionState() {
        didSet { threeView.select(selectedLayer, among: layers) }
    }
    public var expandedLayerIds: Set<String> {
        get { timelineView.expanded }
        set { timelineView.expanded = newValue }
    }
    public var scrollToLayerId: String?
    public var scrollToLayerToken: Int = 0
    private var selectedPermanentId: String?
    public var selectedLayerId: String? {
        get { layerSelection.primaryId }
        set {
            motion.selectedPlacements.removeAll()
            if newValue != layerSelection.primaryId {
                if vectorBinding != nil || vectorEditMode { exitVectorEditMode() }
                cancelOpacityDrag()
                if let track = motion.track(selectedTrackId), track.layerId != newValue {
                    selectedTrackId = nil
                }
                motion.pending = nil
                layerProperties = []
            }
            if let id = newValue {
                layerSelection.selectSingle(id)
                selectedPermanentId = findLayer(id: id, in: layers)?.permanentId
            } else {
                layerSelection.clear()
                selectedPermanentId = nil
            }
        }
    }
    public var selectedLayerIds: Set<String> { layerSelection.selectedIds }
    public var hoveredLayerId: String?
    public var visibilityOverrides: [String: Bool] = [:]
    public var granularLocksOverrides: [String: LayerLocks] = [:]
    public var labelColorOverrides: [String: LayerLabelColor] = [:]
    private var opacityDrag: (id: String, token: String, generation: Int, sequence: UUID)?
    public var previewCompositingOverrides: [String: LayerCompositing] = [:]
    public var soloLayerId: String?
    public var availableDefsMasks: [String] = []
    public var availableDefsClipPaths: [String] = []
    public var availableDefsGradients: [String] = []
    public var availableDefsPatterns: [String] = []
    public var availableDefsFilters: [String] = []
    public var literals: [EditableLiteralProperty] = []
    public var modelObjects: [BridgeModelObject] = []
    public var graphSummary: BridgeSourceGraphSummary?

    // Edit tools, Stage 2 vector authoring, path editing & scope
    public var activeTool: DrawingToolKind = .select
    public var activeAppearance: VectorAppearance = .defaultShape
    public var shapeCornerRadius: Double = 12.0
    public var polygonSides: Int = 6
    public var starPoints: Int = 5
    public var starInnerRatio: Double = 0.45
    public var booleanKeepOriginals: Bool = false
    public var penSession = PenToolSession()
    private struct PenScope: Equatable {
        let project: UUID
        let entry: String
        let container: String?
        let frame: Int
        let target: EditTimeTarget
    }
    private var penScope: PenScope?
    private var unfinishedPress: PenToolSession?
    private var penCommit: UUID?
    private var drawingScope: PenScope {
        PenScope(project: projectLoadID, entry: entry, container: selectedLayer?.permanentId,
                 frame: frameGeneration, target: editTimeTarget)
    }
    var penScopeIsCurrent: Bool { penScope == nil || penScope == drawingScope }
    public var penDraftRevision: Int = 0
    private struct VectorBinding {
        let session = UUID()
        let project: UUID
        let generation: Int
        let permanentId: String
        let token: String
        let track: AnimationTrack?
    }
    private var vectorBinding: VectorBinding?
    private let mockVectorSession = UUID()
    public var vectorSessionID: UUID? {
        if isPreviewMock && vectorEditMode { return mockVectorSession }
        guard let binding = vectorBinding, binding.project == projectLoadID, binding.generation == frameGeneration,
              hasCurrentRuntimeFrame, let layer = selectedLayer, layer.permanentId == binding.permanentId,
              layer.runtimeToken == binding.token, layer.canOperate("d"),
              inspectorTrack(for: layer, key: "d") == binding.track else { return nil }
        return binding.session
    }
    public var vectorEditMode: Bool = false
    public var activeVectorPath: VectorPath?
    public var vectorPathWorldMatrix: AffineMatrix2D?
    public var vectorPathSourceTag: String = "path"
    public var vectorPathElementPath: [Int]?
    public var selectedSubpathIndex: Int = 0
    public var vectorOriginalPath: String?
    public var selectedAnchorIndex: Int?
    public var pendingScopePrompt: PendingScopePrompt?
    public var vectorSessionBanner: String?
    public var liveDragDelta: TransformDelta = TransformDelta(dx: 0, dy: 0, scaleX: 1, scaleY: 1, rotation: 0)

    // Compare, QA & Diff
    public var abMode: ABCompareMode = .single
    public var abSplitPosition: Double = 0.5
    public var abShowBaseline: Bool = false
    public var baselineSnapshot: NSImage?
    public var diffItems: [FileDiffItem] = []
    public var qaFrames: [QAFilmstripFrame] = []
    public var isRunningQA: Bool = false

    // Resource lifecycle & stats
    public var resourceManager = ResourceManager()

    // Export Workspace state
    public var exportFormat: ExportFormat = .mp4H264
    public var exportWidth: Int = 1920
    public var exportHeight: Int = 1080
    public var exportFPS: RationalFPS = .fps24
    public var exportRangeMode: ExportRangeMode = .inOut
    public var exportIncludeAlpha: Bool = false
    public var exportKeepFrames: Bool = false
    public var exportConcurrency: Int = 2
    public var exportCustomFFmpegPath: String = ""
    public var exportExistingFramesDir: URL?
    public private(set) var exportPreflight: ExportPreflightReport?
    @ObservationIgnored private var passivePreflight: Task<Void, Never>?
    @ObservationIgnored private var preflightID = UUID()
    @ObservationIgnored private var exportJob: Task<ExportJobResult, Error>?
    public var exportProgress: ExportProgress?
    public var exportVerification: FFprobeVerification?
    public var exportLastOutputURL: URL?
    public var isExporting: Bool = false
    public var exportShowCheckerboard: Bool = true
    public var exportShowSafeGuides: Bool = true

    // Live WebView hooks (wired by MotifStageWebView when live)
    public var stageVersion: Int = 0
    public var stageReadyGeneration: Int = 0
    public var onStageSeek: ((Double) async throws -> Void)?
    var onStageRequests: ((String) -> DocumentRequests)?
    @ObservationIgnored private var resourceWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private var startingSingleEntry = false
    public var onStageInspectLayers: (() async -> RuntimeFrameInput?)?
    private(set) var frameGeneration = 0
    // The last inspected tree can stay visible during playback. Its node tokens
    // are usable only while both the displayed document and seek still match.
    private struct InspectedFrame {
        let version: Int
        let generation: Int
        let time: Double
        let timeTarget: EditTimeTarget
        let sourceBound: Bool
        let proof: BridgeTraceDraft?
    }
    private var inspectedFrame: InspectedFrame?
    var inspectedProof: BridgeTraceDraft? { frameSource != nil ? inspectedFrame?.proof : nil }
    var inspectedTime: Double? { isPreviewMock ? currentTime : inspectedFrame?.time }
    var hasCurrentRuntimeFrame: Bool {
        if isPreviewMock { return true }
        guard !isPlaying, draft.textQueue.isEmpty, let frame = inspectedFrame else { return false }
        return frame.version == stageVersion && frame.generation == frameGeneration && frame.time == currentTime && frame.timeTarget == editTimeTarget
    }
    private(set) var previewProperties: Set<String> = []
    var frameSource: SourceBridgeClient? {
        // With manual refresh the old page may still accept verified previews.
        // Only the page bound to this exact publication may authorize a patch.
        guard hasCurrentRuntimeFrame, !draft.needsReload, inspectedFrame?.sourceBound == true,
              inspectedFrame?.proof?.version == draft.version else { return nil }
        return bridge
    }
    private var rootOrigin: BridgeRuntimeOrigin?
    private(set) var stageProjection: StageProjection?
    var documentViewport: StageViewBox? { stageProjection?.viewport }
    public var onStagePreviewStructure: ((RuntimeStructurePreview) async -> (ok: Bool, reason: String?))?
    public var onStagePreviewProperties: ((String, [String: String]) async -> Bool)?
    public var onStageLiveTransform: ((String, TransformDelta?, String?) async -> Bool)?
    public var onStageApplyVisibilityPlan: ((LayerVisibilityRenderPlan) async throws -> Void)?
    public var onStageHitTestStack: ((Double, Double) async -> [CanvasHitCandidate])?
    public var onStageInspectRuntimeNodes: (([RuntimeDOMInspectRequest]) async -> RuntimeDOMInspectionReport?)?
    public var onStagePreviewCompositing: ((String, LayerCompositing?, String?) async -> Bool)?
    public var onStageInspectDefs: (() async -> StageDefsCatalog)?
    public var onStageReadLayerStyle: ((String, String?) async -> (attrs: [String: String], computed: [String: String])?)?
    public var onStageReadPath: ((String, String?) async -> StagePathSnapshot?)?
    public var onStagePreviewPath: ((String, String, String?) async -> Bool)?
    public var onStageClearPathPreview: ((String) async -> Void)?
    public var onStageCaptureSnapshot: (() async -> NSImage?)?
    public var unsavedPromptOverride: ((UnsavedGuardContext, [String]) -> UnsavedGuardChoice)?

    // Native Core engines (not started in previewMock!)
    internal var bridge: SourceBridgeClient?
    private var projectLoadID = UUID()
    internal var layerEngine = LayerEngine()
    internal var motifStore: MotifStore?
    private let ffmpegEngine = FFmpegExportEngine()
    private var offscreenRenderer: OffscreenWKRenderer?
    private var playbackTask: Task<Void, Never>?
    private var pendingFrame: Task<Void, Never>?
    internal var audioPlayer: AVAudioPlayer?
    @ObservationIgnored private var monitorTask: Task<Void, Never>?
    private var monitoredVersion: BridgeWorkspaceVersion?
    private var monitor: StagedAudio?
    private var mcpServer: MotifMCPServer?
    private static let recentProjectsKey = "MotifCode.recentProjects"

    public init() {
        #if DEBUG
        isPreviewMock = false
        #endif
        recentProjects = UserDefaults.standard.stringArray(forKey: Self.recentProjectsKey) ?? []
    }

    public func recordDiagnostic(level: String, source: String, message: String) {
        let entry = MotifDiagnosticLogEntry(
            id: UUID(),
            timestamp: ISO8601DateFormatter().string(from: Date()),
            level: level,
            source: source,
            message: message
        )
        diagnosticLogs.append(entry)
        if diagnosticLogs.count > 200 {
            diagnosticLogs.removeFirst(diagnosticLogs.count - 200)
        }
    }

    // MARK: - MCP Server Lifecycle (Default OFF, Strictly Localhost On-Demand)

    public func toggleMCP() {
        if mcpStatus.isRunning {
            stopMCP()
        } else {
            Task { _ = await startMCP() }
        }
    }

    @discardableResult
    public func startMCP(preferredPort: UInt16 = 48215) async -> MotifMCPRuntimeDescriptor? {
        guard !isPreviewMock else {
            mcpStatus = .waiting(url: "http://127.0.0.1:48215/mcp", port: 48215)
            return nil
        }
        if let existing = mcpDescriptor, mcpStatus.isRunning {
            return existing
        }
        let server = MotifMCPServer(preferredPort: preferredPort) { [weak self] newStatus in
            Task { @MainActor in
                self?.mcpStatus = newStatus
                if !newStatus.isRunning {
                    self?.mcpDescriptor = nil
                }
            }
        }
        self.mcpServer = server
        let handler = MCPWorkbenchBridge(store: self)
        do {
            let desc = try await server.start(handler: handler)
            self.mcpDescriptor = desc
            self.mcpStatus = server.currentStatus
            recordDiagnostic(level: "info", source: "mcp", message: "MCP 服务已启动：\(desc.url)")
            statusMessage = "MCP 已开启 · 等待连接 (\(desc.port))"
            return desc
        } catch {
            self.mcpStatus = .error(error.localizedDescription)
            self.mcpDescriptor = nil
            recordDiagnostic(level: "error", source: "mcp", message: "MCP 启动失败：\(error.localizedDescription)")
            errorBanner = "MCP 启动失败：\(error.localizedDescription)"
            return nil
        }
    }

    public func stopMCP() {
        mcpServer?.stop()
        mcpServer = nil
        mcpDescriptor = nil
        mcpStatus = .off
        recordDiagnostic(level: "info", source: "mcp", message: "MCP 服务已关闭并断开所有会话")
        if !isPreviewMock {
            statusMessage = "MCP 已关闭"
        }
    }

    #if DEBUG
    private init(isPreviewMock: Bool) {
        self.isPreviewMock = isPreviewMock
    }

    public static func previewMock(mode: WorkspaceMode = .edit) -> WorkbenchStore {
        let store = WorkbenchStore(isPreviewMock: true)
        store.workspaceMode = mode
        store.projectName = "platinum-disco-motif"
        store.draft.entry = "src/shots-full-v2.js"
        store.draft.entries = ["src/shots-full-v2.js", "src/shots-30s-v2.js"]
        store.draft.files = MotifMockData.sampleFiles
        store.openTabs = ["src/full-v2-stage-night.js", "src/v2-opening.js", "src/character-xiaot.js"]
        store.activeTab = "src/full-v2-stage-night.js"
        store.draft.dirty = true
        store.draft.dirtyFiles = ["src/full-v2-stage-night.js"]
        store.draft.canUndo = true
        store.layers = MotifMockData.sampleLayers
        store.selectedLayerId = "duet-0"
        store.expandedLayerIds = ["v02-orb", "v02-stars"]
        store.availableDefsMasks = ["fade-mask"]
        store.availableDefsClipPaths = ["stage-clip"]
        store.authorCues = MotifMockData.sampleCues
        store.markers = MotifMockData.sampleMarkers
        store.waveformPeaks = MotifMockData.sampleWaveform
        store.audioTrack = AudioTrackState(
            fileName: "platinum-disco.flac",
            durationTicks: .fromSeconds(90.0),
            offsetTicks: .zero,
            inTick: .zero,
            outTick: .fromSeconds(90.0),
            muted: false,
            waveformPeaks: MotifMockData.sampleWaveform
        )
        store.literals = MotifMockData.sampleLiterals
        store.animationTracks = MotifMockData.sampleAnimationTracks
        store.selectedTrackId = MotifMockData.sampleAnimationTracks.first?.id
        store.layerProperties = MotifMockData.sampleLayerProperties
        store.diffItems = MotifMockData.sampleDiffs
        store.currentTime = 56.25
        store.duration = 90.0
        store.inTime = 18.0
        store.outTime = 23.0
        store.exportVerification = MotifMockData.sampleVerification
        store.exportPreflight = ExportPreflightReport(
            ok: true,
            ffmpegPath: "dist/ffmpeg/bin/ffmpeg",
            ffprobePath: "dist/ffmpeg/bin/ffprobe",
            totalFrames: 120,
            estimatedDuration: 5.0,
            issues: []
        )
        store.statusMessage = "已加载 178 个对象"
        return store
    }
    #endif

    // MARK: - Computed Helpers

    public var selectedLayer: MotifLayer? {
        guard let id = selectedLayerId else { return nil }
        return findLayer(id: id, in: layers)
    }

    var activeCues: [AuthorCue] { authorCues.filter { $0.start <= currentTime && currentTime < $0.end } }
    var navigationCue: AuthorCue? {
        let hits = activeCues
        return hits.count == 1 ? hits.first : nil
    }

    func setEditTimeTarget(_ target: EditTimeTarget) async {
        guard target != editTimeTarget else { return }
        stopPlayback()
        cancelPenDraft()
        editTimeTarget = target
        await refreshRuntimeLayers()
    }

    public var currentFrame: Int {
        TimelineEngine(cues: authorCues, markers: markers, fps: fps, duration: duration).frameIndex(at: currentTime)
    }

    public func findLayer(id: String, in list: [MotifLayer]) -> MotifLayer? {
        var identity: MotifLayer?
        var alias: MotifLayer?
        var ambiguous = false
        func visit(_ items: [MotifLayer]) {
            for item in items {
                if item.id == id || item.permanentId == id { identity = item; return }
                if item.domId == id {
                    if alias != nil { ambiguous = true }
                    alias = item
                }
                if !item.children.isEmpty { visit(item.children) }
                if identity != nil { return }
            }
        }
        visit(list)
        return identity ?? (ambiguous ? nil : alias)
    }

    public func findLayer(elementPath: [Int], in list: [MotifLayer]) -> MotifLayer? {
        for item in list {
            if item.elementPath == elementPath { return item }
            if let hit = findLayer(elementPath: elementPath, in: item.children) { return hit }
        }
        return nil
    }

    public func ancestorIds(of targetId: String, in list: [MotifLayer]) -> [String] {
        var path: [String] = []
        func dfs(_ items: [MotifLayer]) -> Bool {
            for item in items {
                if item.id == targetId || item.permanentId == targetId {
                    return true
                }
                path.append(item.id)
                if dfs(item.children) { return true }
                path.removeLast()
            }
            return false
        }
        return dfs(list) ? path : []
    }

    private func recordRecentProject(_ path: String) {
        guard !isPreviewMock else { return }
        var updated = recentProjects.filter { $0 != path }
        updated.insert(path, at: 0)
        if updated.count > 10 { updated = Array(updated.prefix(10)) }
        recentProjects = updated
        UserDefaults.standard.set(updated, forKey: Self.recentProjectsKey)
    }

    // MARK: - Unsaved Modification Protection

    var projectInUse: Bool { editorActions.busy || isExporting }

    private func mayReplaceProject() -> Bool {
        guard projectInUse else { return true }
        statusMessage = isExporting ? "请等待导出完成或先取消导出" : "请等待当前操作完成"
        return false
    }

    public func runUnsavedGuard(
        context: UnsavedGuardContext,
        overrideChoice: UnsavedGuardChoice? = nil
    ) async -> UnsavedGuardOutcome {
        let owner = projectLoadID
        _ = await flushSourceText()
        let allowed: Bool
        if case .closeTab = context { allowed = !editorActions.busy }
        else { allowed = mayReplaceProject() }
        guard owner == projectLoadID, allowed else {
            return UnsavedGuardOutcome(proceed: false, choice: .cancel, saved: false,
                                       dirtyFiles: dirtyFiles.sorted(), error: "工作区已切换或当前操作尚未完成")
        }
        let relevantDirty: [String]
        switch context {
        case .closeTab(let file):
            relevantDirty = dirtyFiles.contains(file) ? [file] : []
        default:
            relevantDirty = dirty ? (dirtyFiles.isEmpty ? ["(未保存草稿)"] : dirtyFiles.sorted()) : []
        }

        guard !relevantDirty.isEmpty else {
            return UnsavedGuardOutcome(proceed: true, choice: .discard, saved: false, dirtyFiles: [], error: nil)
        }

        let choice: UnsavedGuardChoice
        if let overrideChoice {
            choice = overrideChoice
        } else if let hook = unsavedPromptOverride {
            choice = hook(context, relevantDirty)
        } else {
            choice = presentUnsavedAlert(context: context, files: relevantDirty)
        }

        switch choice {
        case .cancel:
            statusMessage = "已取消操作，保留当前编辑状态"
            return UnsavedGuardOutcome(proceed: false, choice: .cancel, saved: false, dirtyFiles: relevantDirty, error: nil)
        case .save:
            let ok = await saveProject()
            if ok {
                return UnsavedGuardOutcome(proceed: true, choice: .save, saved: true, dirtyFiles: [], error: nil)
            }
            let errMsg = errorBanner ?? "保存失败，已阻止关闭"
            recordDiagnostic(level: "error", source: "unsaved-guard", message: "保存失败阻止离开：\(errMsg)")
            return UnsavedGuardOutcome(proceed: false, choice: .save, saved: false, dirtyFiles: dirtyFiles.sorted(), error: errMsg)
        case .discard:
            if case .closeTab(let file) = context, !isPreviewMock, let bridge {
                do {
                    if files[file] == nil {
                        // A removed file may still have unaccepted text to copy.
                        discardEditorInput(file)
                    } else {
                        _ = try await editorActions.perform(self, on: bridge, discarding: file) {
                            try await bridge.revertFile(file)
                        }
                        guard draft.pendingText(for: file) == nil else {
                            throw SourceBridgeError.remote(code: "STALE_MAPPING", message: "输入已更新，已保留标签页")
                        }
                    }
                    statusMessage = "已放弃 \(file) 的本地修改"
                } catch {
                    statusMessage = "无法放弃 \(file) 的本地修改"
                    errorBanner = error.localizedDescription
                    return UnsavedGuardOutcome(proceed: false, choice: .discard, saved: false, dirtyFiles: dirtyFiles.sorted(), error: error.localizedDescription)
                }
            } else if case .closeTab(let file) = context, isPreviewMock {
                draft.dirtyFiles.remove(file)
                draft.dirty = !dirtyFiles.isEmpty || !memoryBinaryAssets.isEmpty
            }
            return UnsavedGuardOutcome(proceed: true, choice: .discard, saved: false, dirtyFiles: [], error: nil)
        }
    }

    private func presentUnsavedAlert(context: UnsavedGuardContext, files: [String]) -> UnsavedGuardChoice {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = context.title
        let preview = files.prefix(5).joined(separator: "\n")
        let more = files.count > 5 ? "\n…等共 \(files.count) 个文件" : ""
        alert.informativeText = "以下文件包含未保存的内存修改：\n\(preview)\(more)"
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "不保存")
        alert.addButton(withTitle: "取消")
        let response = alert.runModal()
        switch response {
        case .alertFirstButtonReturn: return .save
        case .alertSecondButtonReturn: return .discard
        default: return .cancel
        }
    }

    // MARK: - Project Lifecycle

    // Project Lifecycle: Create New Standard Project

    public func createNewProjectPanel() {
        Task {
            let guardOutcome = await runUnsavedGuard(context: .switchProject)
            guard guardOutcome.proceed else { return }
            let panel = NSSavePanel()
            panel.title = "新建 Motif Code 标准动画工程"
            panel.nameFieldStringValue = "my-motif-animation"
            panel.prompt = "创建工程"
            panel.canCreateDirectories = true
            if panel.runModal() == .OK, let url = panel.url {
                _ = await createStandardProject(at: url)
            }
        }
    }

    @discardableResult
    public func createStandardProject(at directoryURL: URL, title: String? = nil) async -> Bool {
        let fm = FileManager.default
        let projectTitle = title ?? directoryURL.lastPathComponent
        let srcDir = directoryURL.appendingPathComponent("src", isDirectory: true)
        let assetsDir = directoryURL.appendingPathComponent("assets", isDirectory: true)
        do {
            try fm.createDirectory(at: srcDir, withIntermediateDirectories: true)
            try fm.createDirectory(at: assetsDir, withIntermediateDirectories: true)
            let sceneJS = """
            // \(projectTitle) — Motif Code Standard Source Animation
            export const duration = 6.0;

            const bgColor = '#F7F7FC';
            const primaryAccent = '#7966E9';
            const warmAccent = '#E0933B';

            export function frameSVG(t) {
              const floatY = (Math.sin(t * 2.2) * 14).toFixed(2);
              return `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1920 1080" width="1920" height="1080">
              <defs>
                <clipPath id="stage-clip"><rect x="80" y="60" width="1760" height="960" rx="32"/></clipPath>
              </defs>
              <rect id="stage-bg" data-layer="stage-bg" data-label="画布背景" width="1920" height="1080" fill="${bgColor}"/>
              <g id="hero-group" data-group="hero-group" data-label="主视觉编组" transform="translate(960 540)">
                <circle id="hero-halo" data-layer="hero-halo" data-label="柔和光环" cx="0" cy="0" r="210" fill="${primaryAccent}" opacity="0.14"/>
                <rect id="hero-card" data-layer="hero-card" data-label="核心卡片" x="-140" y="-140" width="280" height="280" rx="48" fill="${primaryAccent}" opacity="0.92" transform="translate(0 ${floatY})"/>
                <circle id="hero-dot" data-layer="hero-dot" data-label="暖色点缀" cx="150" cy="-120" r="34" fill="${warmAccent}" opacity="0.95"/>
              </g>
              <text id="hero-title" data-layer="hero-title" data-label="标题文字" x="960" y="180" text-anchor="middle" font-size="48" font-weight="700" fill="#21212E">\(projectTitle)</text>
            </svg>`;
            }
            """ + "\n"
            try sceneJS.write(to: srcDir.appendingPathComponent("scene.js"), atomically: true, encoding: .utf8)
            await openProject(url: directoryURL, entry: "src/scene.js")
            return projectRoot != nil && sourceSyntaxError == nil
        } catch {
            errorBanner = "创建工程失败：\(error.localizedDescription)"
            return false
        }
    }

    public func openProjectPanel() {
        Task {
            let guardOutcome = await runUnsavedGuard(context: .switchProject)
            guard guardOutcome.proceed else { return }
            let panel = NSOpenPanel()
            panel.title = "打开 Motif Code 动画工程文件夹或 HTML"
            panel.canChooseDirectories = true
            panel.canChooseFiles = true
            panel.allowsMultipleSelection = false
            if panel.runModal() == .OK, let url = panel.url {
                await openProject(url: url)
            }
        }
    }

    public func openProjectWithGuard(url: URL, entry forcedEntry: String? = nil, discardUnsaved: Bool = false) async -> Bool {
        if !discardUnsaved && projectRoot != nil {
            let outcome = await runUnsavedGuard(context: .switchProject)
            guard outcome.proceed else { return false }
        }
        return await openProject(url: url, entry: forcedEntry)
    }

    private func clearProjectSession() {
        timelinePreview.stop()
        invalidatePreflight()
        exportProgress = nil
        exportLastOutputURL = nil
        exportVerification = nil
        isPlaying = false
        suspendClock()
        frameGeneration += 1
        pendingFrame?.cancel()
        pendingFrame = nil
        dragSequence = nil
        opacityDrag = nil
        exitVectorEditMode()
        sourceWriter?.cancel()
        sourceWriter = nil
        stagedAudio = nil
        let closingBridge = bridge
        bridge = nil
        finishResourceStartup()
        if let closingBridge { Task { await closingBridge.shutdown() } }
        rootOrigin = nil
        stageProjection = nil
        inspectedFrame = nil
        previewProperties = []
        modelObjects = []
        literals = []
        graphSummary = nil
        errorBanner = nil
        sourceSyntaxError = nil
        highlightedLocation = nil
        visibilityOverrides = [:]
        granularLocksOverrides = [:]
        labelColorOverrides = [:]
        previewCompositingOverrides = [:]
        soloLayerId = nil
        layers = []
        authorCues = []
        editTimeTarget = .instance
        markers = []
        currentTime = 0
        hasExplicitExportMarks = false
        inTime = 0
        outTime = 5
        resourceManager = ResourceManager()
        layerEngine = LayerEngine()
        activeTool = .select
        timelineSurvey.reset()
        timelineView = TimelineProjection()
        timelineDropAreas = []
        scrollToLayerId = nil
        hoveredLayerId = nil
        showCurveEditor = false
        availableDefsMasks = []
        availableDefsClipPaths = []
        availableDefsGradients = []
        availableDefsPatterns = []
        availableDefsFilters = []
        motion = MotionSession()
        cancelPenDraft()
        layerProperties = []
        selectedTrackId = nil
        selectedKeyframeIds = []
        activeExpressionDescriptor = nil
        audioTrack = AudioTrackState()
        layerSelection.clear()
        selectedPermanentId = nil
        baselineSnapshot = nil
        pendingScopePrompt = nil
        showDiffSheet = false
        diffItems = []
        showQASheet = false
        qaFrames = []
        isRunningQA = false
        waveformPeaks = []
        audioURL = nil
        audioPlayer = nil
        monitorTask?.cancel()
        monitorTask = nil
        monitor = nil
        monitoredVersion = nil
        motifStore = nil
        resetStageViewport()
        stageViewBox = StageViewBox(x: 0, y: 0, w: 1920, h: 1080)
    }

    public func closeProject(discardUnsaved: Bool = false) async -> Bool {
        if !discardUnsaved {
            let outcome = await runUnsavedGuard(context: .closeProject)
            guard outcome.proceed else { return false }
        }
        guard mayReplaceProject() else { return false }
        projectLoadID = UUID()
        clearProjectSession()
        draft = ProjectDraft()
        library.reset()
        stageVersion += 1
        projectName = "未打开工程"
        openTabs = []
        activeTab = ""
        statusMessage = "已关闭工程"
        return true
    }

    @discardableResult
    public func openProject(url: URL, entry forcedEntry: String? = nil) async -> Bool {
        guard !isPreviewMock, mayReplaceProject() else { return false }
        let prior = draft
        let priorAudio = audioSelection
        let loadID = UUID()
        projectLoadID = loadID
        let client = makeSourceClient()
        let workspace: ProjectWorkspace
        let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        var store = MotifStore(projectRoot: isDirectory ? url : url.deletingLastPathComponent())
        var metadata: MotifStoreSnapshot?
        do {
            try await client.recoverProjectIfNeeded(selection: url)
            metadata = try? store.load()
            var aliases: [String: String] = [:]
            if case .object(let saved) = metadata?.state["sourceAnchors"] {
                aliases = saved.compactMapValues { if case .string(let key) = $0 { return key } else { return nil } }
            }
            do {
                let opened = try await client.openProject(path: url.path, entry: forcedEntry,
                                                          originAliases: aliases, deferAnalysis: true)
                workspace = ProjectWorkspace(opened)
            } catch {
                if case SourceBridgeError.remote(let code, _) = error, code != "NO_ENTRY" { throw error }
                // A native-only preview never shares an editable client with a
                // different file list (including oversized, unanalysed entries).
                workspace = try await Task.detached(priority: .userInitiated) {
                    try ProjectWorkspace(selection: url, entry: forcedEntry)
                }.value
            }
        } catch {
            await client.shutdown()
            guard projectLoadID == loadID else { return false }
            errorBanner = error.localizedDescription
            recordDiagnostic(level: "error", source: "project", message: "打开工程失败：\(error.localizedDescription)")
            return false
        }

        guard projectLoadID == loadID else { await client.shutdown(); return false }
        // The old editor remains interactive while the new project is being read.
        guard mayReplaceProject(), prior.version == draft.version, priorAudio == audioSelection,
              prior.textQueue.elementsEqual(draft.textQueue, by: { a, b in
                  a.file == b.file && a.text.utf8.elementsEqual(b.text.utf8)
              }) else {
            statusMessage = "打开期间当前工作区有新操作，已保留当前工程"
            await client.shutdown()
            return false
        }
        clearProjectSession()

        let rootURL = workspace.root
        self.draft = ProjectDraft(workspace)
        library.reset(metadata?.state["libraryHidden"])
        startingSingleEntry = workspace.single
        defer { if projectLoadID == loadID { finishResourceStartup() } }
        self.projectName = rootURL.lastPathComponent
        self.openTabs = [workspace.entry]
        self.activeTab = workspace.entry

        // Load persisted .motif/ identities & audio state if present
        var restoredAudioPath: String?
        var audioDeselected = false
        var restoredAudioOffset: Double = 0
        var restoredAudioMuted: Bool = false
        var restoredAudioIn: Double? = nil
        var restoredAudioOut: Double? = nil
        if let snapshot = metadata {
            self.layerEngine = LayerEngine(identityRegistry: snapshot.identityRegistry())
            if case .object(let audioObj) = snapshot.state["audio"] {
                audioDeselected = audioObj["assetPath"] == .null
                if case .string(let path) = audioObj["assetPath"] { restoredAudioPath = path }
                if case .number(let off) = audioObj["offsetSeconds"] {
                    restoredAudioOffset = off
                }
                if case .bool(let m) = audioObj["muted"] {
                    restoredAudioMuted = m
                }
                if case .number(let i) = audioObj["inSeconds"] {
                    restoredAudioIn = i
                }
                if case .number(let o) = audioObj["outSeconds"] {
                    restoredAudioOut = o
                }
            }
        }
        self.motifStore = store
        self.isAudioMuted = restoredAudioMuted
        self.audioTrack.offsetTicks = MediaTick.fromSeconds(restoredAudioOffset)
        self.audioTrack.muted = restoredAudioMuted
        recordRecentProject(rootURL.path)

        self.stageVersion += 1
        self.refreshExportPreflight()
        statusMessage = "已打开 \(projectName) · 正在分析源码"
        recordDiagnostic(level: "info", source: "project", message: "打开工程 \(projectName) (\(workspace.entry))")

        // Runtime is already loading the originals. Source analysis can finish independently.
        let assets = restoredAudioPath.map { path in workspace.assets.filter { $0 == path } }
            ?? (audioDeselected ? [] : workspace.assets.filter { file in
                // File discovery is only a legacy soundtrack fallback. A
                // content-addressed library copy is silent until placed or
                // explicitly assigned. An explicit saved selection wins.
                file.range(of: #"^assets/[\w-]+-[0-9a-f]{16}\.[^.]+$"#, options: .regularExpression) == nil &&
                !workspace.media.contains(where: { $0.file == file })
            })
        loadProjectAudio(rootURL: rootURL, assets: assets)
        guard projectLoadID == loadID else { await client.shutdown(); return false }
        if let restoredIn = restoredAudioIn {
            self.audioTrack.inTick = MediaTick.fromSeconds(max(0, restoredIn))
        }
        if let restoredOut = restoredAudioOut, restoredOut > 0 {
            self.audioTrack.outTick = MediaTick.fromSeconds(restoredOut)
        }
        draft.savedAudio = audioSelection

        guard workspace.revision != nil else {
            await client.shutdown()
            statusMessage = "仅运行预览 · 源码工作区不可用"
            return true
        }
        do {
            let result = try await client.analyzeProject()
            guard projectLoadID == loadID, entry == workspace.entry, result.revision == workspace.revision else {
                await client.shutdown()
                return false
            }
            bridge = client
            finishResourceStartup()
            applyProjectAnalysis(result.model, graph: result.sourceGraph, issue: result.error)
            await finishProjectAnalysis(loadID: loadID)
            startSourceWriter()
        } catch {
            await client.shutdown()
            guard projectLoadID == loadID else { return false }
            statusMessage = "已打开运行预览 · 源码分析暂不可用"
            recordDiagnostic(level: "warn", source: "project", message: "源码分析不可用：\(error.localizedDescription)")
        }
        return projectLoadID == loadID
    }

    private func finishResourceStartup() {
        startingSingleEntry = false
        let waiting = resourceWaiters
        resourceWaiters.removeAll()
        for waiter in waiting { waiter.resume() }
    }

    // Called only by the live page's scheme handler. This publishes a wider
    // index, never a new edit. The current WKWebView is already consuming the
    // same bytes, so restarting it would lose the outstanding request.
    func requestStageResource(_ path: String, stage: Int, revision: String) async -> BridgeWorkspaceSnapshot? {
        if startingSingleEntry {
            await withCheckedContinuation { resourceWaiters.append($0) }
        }
        guard !Task.isCancelled, stage == stageVersion, draft.single, draft.revision == revision,
              let bridge, editorActions.begin() else { return nil }
        defer { editorActions.end(self) }
        do {
            let result = try await bridge.requestResource(path)
            let reload = draft.needsReload, measured = draft.measuredDuration, requests = draft.validatedRequests
            guard self.bridge === bridge, let snapshot = result.snapshot,
                  draft.revision == revision, draft.adopt(snapshot) else { return nil }
            draft.needsReload = reload
            draft.measuredDuration = measured
            draft.validatedRequests = requests
            applyProjectAnalysis(result.model, graph: result.sourceGraph, issue: result.error)
            return snapshot
        } catch {
            recordDiagnostic(level: "warn", source: "resource", message: "\(path) · \(error.localizedDescription)")
            return nil
        }
    }

    private func makeSourceClient() -> SourceBridgeClient {
        SourceBridgeClient(version: { [weak self] in self?.draft.version }) { [weak self] candidate in
            guard let self, self.projectRoot?.path == candidate.root, self.entry == candidate.entry else {
                throw CocoaError(.userCancelled)
            }
            try await self.editorActions.validateMedia(in: candidate)
            let times = candidate.checkpoints
            let root = URL(fileURLWithPath: candidate.root)
            var missing = Set<String>()
            let playback: (duration: Double, requests: DocumentRequests)
            do {
                playback = try await OffscreenWKRenderer.validate(
                    projectRoot: root, files: candidate.files,
                    binaryAssets: candidate.pendingAssets, resourceStamps: candidate.resourceStamps,
                    entry: candidate.entry, times: [self.currentTime] + times,
                    plan: candidate.validation, proof: self.inspectedFrame?.proof, viewport: self.documentViewport,
                    originalThree: self.draft.three, proposedThree: candidate.three
                ) { path in
                    guard self.draft.single, candidate.validation?.operation == "source.setFile",
                          let (file, _) = ProjectWorkspace.openFile(path, in: root) else { return }
                    try? file.close()
                    missing.insert(path)
                }
            } catch {
                if !missing.isEmpty { throw BridgeResourceRequests(missing) }
                throw error
            }
            if !missing.isEmpty { throw BridgeResourceRequests(missing) }
            guard self.editorActions.discardIsCurrent(self.draft) else {
                throw SourceBridgeError.remote(code: "STALE_MAPPING", message: "放弃修改期间收到了新输入，已保留标签页")
            }
            self.editorActions.proposedPlayback = (candidate.version, playback.duration, playback.requests)
        }
    }

    func applyProjectAnalysis(_ model: BridgeModelSummary?, graph: BridgeSourceGraphSummary?, issue: BridgeProjectIssue?) {
        modelObjects = model?.objects ?? []
        literals = model?.properties ?? []
        graphSummary = graph
        sourceSyntaxError = issue?.message
        if let issue {
            recordDiagnostic(level: "warn", source: "project", message: issue.message)
        }
    }

    private func finishProjectAnalysis(loadID: UUID) async {
        guard projectLoadID == loadID, let bridge else { return }
        if !authorCues.isEmpty { try? await bridge.setAuthorCues(authorCues) }
        guard projectLoadID == loadID else { return }
        await refreshRuntimeLayers(reapplyStageState: true)
        refreshExportPreflight()
        statusMessage = "已打开 \(projectName) · \(files.count) 源码文件 · \(modelObjects.count) 注册对象"
    }

    public func selectEntry(_ newEntry: String) async {
        guard !isPreviewMock, let rootURL = projectRoot, entries.contains(newEntry),
              newEntry != entry, await flushSourceText() else { return }
        stopPlayback()

        if let bridge {
            guard editorActions.begin() else { return }
            defer { editorActions.end(self) }
            do {
                let result = try await bridge.selectEntry(newEntry)
                guard projectRoot == rootURL, self.bridge === bridge else { return }
                guard let snapshot = result.snapshot else { throw SourceBridgeError.invalidResponse }
                draft.adopt(snapshot)
                editTimeTarget = .instance
                errorBanner = nil
                applyProjectAnalysis(result.model, graph: result.sourceGraph, issue: result.error)
                stageVersion += 1
                openFileTab(newEntry)
                await finishProjectAnalysis(loadID: projectLoadID)
                return
            } catch {
                if dirty {
                    statusMessage = "切换入口失败 · 请先保存或还原当前草稿"
                    recordDiagnostic(level: "warn", source: "project", message: error.localizedDescription)
                    return
                }
            }
        }

        _ = await openProject(url: rootURL, entry: newEntry)
    }

    public func manualRefreshStage() async {
        guard !isPreviewMock, projectRoot != nil, await flushSourceText() else { return }
        stageVersion += 1
        statusMessage = "已手动刷新预览"
    }

    private func loadProjectAudio(rootURL: URL, assets: [String]) {
        let exts = Set(["flac", "wav", "m4a", "mp3", "aac", "aiff", "aif"])
        guard let rel = assets.first(where: { exts.contains(($0 as NSString).pathExtension.lowercased()) }) else {
            self.audioURL = nil
            self.waveformPeaks = []
            self.audioPlayer = nil
            return
        }
        let url = rootURL.appendingPathComponent(rel)
        configureAudioPlayer(from: url, fileName: url.lastPathComponent)
    }

    public func configureAudioPlayer(from url: URL, fileName: String) {
        let player = try? AVAudioPlayer(contentsOf: url)
        player?.prepareToPlay()
        configureAudioPlayer(player, from: url, fileName: fileName)
    }

    private func configureAudioPlayer(_ player: AVAudioPlayer?, from url: URL, fileName: String) {
        self.audioURL = url
        self.waveformPeaks = []
        player?.volume = isAudioMuted ? 0 : 1
        self.audioPlayer = player
        let durSec = player?.duration ?? 0
        self.audioTrack = AudioTrackState(
            urlPath: url.path,
            fileName: fileName,
            durationTicks: MediaTick.fromSeconds(durSec),
            offsetTicks: audioTrack.offsetTicks,
            inTick: .zero,
            outTick: MediaTick.fromSeconds(durSec),
            muted: isAudioMuted,
            waveformPeaks: []
        )
        Task.detached(priority: .utility) {
            let wave = (try? AudioWaveformLoader.loadDisplayEnvelope(url: url, bins: 480))
                ?? (try? AudioWaveformLoader.load(url: url, bins: 480))
            if let wave {
                await MainActor.run {
                    guard self.audioURL == url else { return }
                    self.waveformPeaks = wave.peaks
                    self.audioTrack.waveformPeaks = wave.peaks
                    if wave.duration > 0 {
                        let dTicks = MediaTick.fromSeconds(wave.duration)
                        self.audioTrack.durationTicks = dTicks
                        if self.audioTrack.outTick == .zero {
                            self.audioTrack.outTick = dTicks
                        }
                    }
                }
            }
        }
    }

    public func toggleAudioMute() {
        isAudioMuted.toggle()
        audioTrack.muted = isAudioMuted
        audioPlayer?.volume = isAudioMuted ? 0 : 1
        if isAudioMuted { monitor?.player.pause() }
        else if isPlaying { prepareMonitor() }
    }

    // MARK: - Stage Ready, Seeking & Playback

    public func handleStageReady(
        duration: Double,
        cuts: [AuthorCue],
        markers: [TimelineMarker],
        viewBox: StageViewBox? = nil
    ) async {
        let version = stageVersion, load = projectLoadID, accepted = draft.version
        func valid() -> Bool {
            stageVersion == version && projectLoadID == load && draft.version == accepted
        }
        if let vb = viewBox, vb.w > 0, vb.h > 0 {
            self.stageViewBox = vb
        }
        acceptDuration(duration)
        authorCues = cuts
        self.markers = markers
        if let accepted { resourceManager.activate(accepted) }
        if !isPreviewMock, let bridge {
            try? await bridge.setAuthorCues(cuts)
        }
        guard valid() else { return }
        draft.needsReload = false
        // Preserve currentTime across recompiles before inspecting layers & restoring view aids
        if currentTime > 0 && !isPreviewMock {
            guard await renderStage(at: currentTime) else { return }
        }
        guard valid() else { return }
        await refreshRuntimeLayers(reapplyStageState: true)
        guard valid() else { return }
        if baselineSnapshot == nil {
            let snapshot = await onStageCaptureSnapshot?()
            guard valid() else { return }
            baselineSnapshot = snapshot
        }
        stageReadyGeneration += 1
        refreshExportPreflight()
    }

    private func renderStage(at time: Double) async -> Bool {
        if isPreviewMock { return true }
        guard let onStageSeek else { return false }
        let generation = frameGeneration, version = stageVersion
        do {
            try await onStageSeek(time)
            return true
        } catch {
            if generation == frameGeneration, version == stageVersion, !Task.isCancelled {
                errorBanner = "寻帧失败 \(time)s · \(error.localizedDescription)"
                recordDiagnostic(level: "error", source: "runtime", message: error.localizedDescription)
            }
            return false
        }
    }

    public func seek(to time: Double) async {
        // A scrub suspends the clock. Only an explicit pause changes the user's
        // playback intent while multiple WebKit requests are in flight.
        if isPlaying { suspendClock() }
        let clamped = max(0, min(duration, time))
        frameGeneration += 1
        opacityDrag = nil
        previewCompositingOverrides.removeAll()
        currentTime = clamped
        let generation = frameGeneration
        let version = stageVersion, load = projectLoadID
        let frame = Task { @MainActor in
            guard generation == frameGeneration else { return }
            guard version == stageVersion, load == projectLoadID else {
                isPlaying = false
                return
            }
            let rendered = await renderStage(at: clamped)
            guard generation == frameGeneration, currentTime == clamped else { return }
            guard rendered, version == stageVersion, load == projectLoadID else {
                isPlaying = false
                return
            }
            if isPlaying { startClock() }
            else { await refreshRuntimeLayers(reapplyStageState: true) }
        }
        pendingFrame = frame
        await frame.value
    }

    public func stepFrames(_ delta: Int) async {
        stopPlayback()
        let timeline = TimelineEngine(cues: authorCues, markers: markers, fps: fps, duration: duration)
        let delta = min(timeline.frameIndex(at: duration), delta)
        let t = timeline.time(atFrame: max(0, currentFrame + delta))
        await seek(to: t)
    }

    public func togglePlayback() {
        if isPlaying {
            stopPlayback()
        } else {
            startPlayback()
        }
    }

    public func startPlayback() {
        guard !isPlaying, isPreviewMock || projectRoot != nil else { return }
        startClock()
    }

    // Prepare from the same versioned files and mixer used for export. An
    // asynchronously completed stem must never start over a different draft.
    private func prepareMonitor() {
        guard !isAudioMuted, isPlaying, !draft.media.isEmpty, let client = bridge, let version = draft.version else {
            monitor?.player.pause()
            return
        }
        if version == monitoredVersion {
            if let player = monitor?.player, currentTime < player.duration {
                player.currentTime = currentTime
                player.play()
            }
            return
        }
        monitorTask?.cancel()
        monitor = nil
        monitoredVersion = nil
        let end = duration
        monitorTask = Task { [weak self] in
            do {
                let snapshot = try await client.workspaceSnapshot(expectedRevision: version.revision)
                guard snapshot.version == version, let media = snapshot.media else { return }
                let root = try await ProjectWorkspace.freezeResources(snapshot, render: false, audio: nil)
                defer { try? FileManager.default.removeItem(at: root) }
                let mix = root.appending(path: ".listen-\(UUID().uuidString).wav")
                guard try await TimelineAudio.mix(media, in: root, start: 0, end: end, output: mix) else { return }
                try Task.checkCancellation()
                guard let self, self.draft.version == version, self.bridge === client else { return }
                let prepared = try StagedAudio(path: "monitor.wav", data: Data(contentsOf: mix, options: .mappedIfSafe))
                self.monitor = prepared
                self.monitoredVersion = version
                if self.isPlaying && !self.isAudioMuted {
                    prepared.player.currentTime = self.currentTime
                    prepared.player.play()
                }
            } catch {
                guard let self, self.draft.version == version, !Task.isCancelled else { return }
                self.statusMessage = "媒体监听不可用 · " + error.localizedDescription
            }
        }
    }

    private func startClock() {
        frameGeneration += 1
        opacityDrag = nil
        previewCompositingOverrides.removeAll()
        isPlaying = true
        resourceManager.setPlaying(true)
        prepareMonitor()
        if let player = audioPlayer {
            player.volume = isAudioMuted ? 0 : 1
            if let audioTime = audioTrack.audioTime(forTimelineTick: MediaTick.fromSeconds(currentTime)) {
                player.currentTime = audioTime
                player.play()
            }
        }
        let startWall = CFAbsoluteTimeGetCurrent()
        let startOrigin = currentTime
        let version = stageVersion
        playbackTask = Task { @MainActor [weak self] in
            // Evidence is scoped to this playback and this accepted document. Keep a single
            // instrumented WebView while a temporary visibility override needs it.
            let witness = OffscreenWKRenderer()
            var proof: BridgeTraceDraft?
            defer { witness.teardown() }
            while let self, self.isPlaying, !Task.isCancelled {
                guard self.stageVersion == version else { self.stopPlayback(); break }
                let tick = CFAbsoluteTimeGetCurrent()
                let elapsed = CFAbsoluteTimeGetCurrent() - startWall
                let nextT = startOrigin + elapsed
                if nextT >= self.duration {
                    // This task finishes by seeking to zero. Cancelling it here would
                    // discard the new tree even though the WebView has rewound.
                    self.playbackTask = nil
                    self.isPlaying = false
                    self.suspendClock()
                    await self.seek(to: 0)
                    return
                }
                self.currentTime = nextT
                if !self.isPreviewMock {
                    guard await self.renderStage(at: nextT) else {
                        if !Task.isCancelled {
                            self.isPlaying = false
                            self.suspendClock()
                        }
                        return
                    }
                    if !Task.isCancelled, self.isPlaying, self.stageVersion == version,
                       self.soloLayerId != nil || self.visibilityOverrides.values.contains(false) {
                        if proof == nil && !self.draft.needsReload {
                            proof = try? await self.bridge?.traceDraft(duration: self.duration)
                        }
                        guard !Task.isCancelled, self.isPlaying, self.stageVersion == version else { break }
                        await self.collectRuntimeFrame(reapplyStageState: true, playback: witness, proof: proof)
                    }
                }
                let remaining = 1 / max(12.0, min(60.0, self.fps.value)) - (CFAbsoluteTimeGetCurrent() - tick)
                if remaining > 0 { try? await Task.sleep(for: .seconds(remaining)) }
            }
        }
    }

    @discardableResult
    private func suspendClock() -> Task<Void, Never>? {
        let prior = playbackTask
        prior?.cancel()
        playbackTask = nil
        audioPlayer?.pause()
        monitor?.player.pause()
        monitorTask?.cancel()
        resourceManager.setPlaying(false)
        return prior
    }

    public func stopPlayback() {
        guard isPlaying else { return }
        isPlaying = false
        // A pending scrub already owns the final render and will publish it.
        guard let prior = suspendClock(), !isPreviewMock else { return }
        let generation = frameGeneration, version = stageVersion, load = projectLoadID
        pendingFrame = Task { @MainActor in
            await prior.value
            guard !isPlaying, version == stageVersion, generation == frameGeneration, load == projectLoadID else { return }
            await refreshRuntimeLayers(reapplyStageState: true)
        }
    }

    func pauseForInteraction() async -> Bool {
        if hasCurrentRuntimeFrame { return true }
        let version = stageVersion, load = projectLoadID
        stopPlayback()
        await pendingFrame?.value
        return version == stageVersion && load == projectLoadID && hasCurrentRuntimeFrame
    }

    // Re-resolve only that identity when the final playback frame is bound.
    func withCurrentLayer(_ permanentId: String, _ action: @escaping @MainActor (MotifLayer) async -> Void) {
        let load = projectLoadID
        Task {
            guard load == projectLoadID, await pauseForInteraction(),
                  let live = findLayer(id: permanentId, in: layers), live.permanentId == permanentId else {
                if load == projectLoadID { statusMessage = "此图层不在当前画面中" }
                return
            }
            await action(live)
        }
    }

    public func refreshRuntimeLayers(reapplyStageState: Bool = false) async {
        await collectRuntimeFrame(reapplyStageState: reapplyStageState, playback: nil, proof: nil)
    }

    private func collectRuntimeFrame(reapplyStageState: Bool, playback: OffscreenWKRenderer?, proof: BridgeTraceDraft?) async {
        guard !isPreviewMock, projectRoot != nil, let inspect = onStageInspectLayers, isPlaying == (playback != nil) else { return }
        frameGeneration += 1
        let generation = frameGeneration
        let time = currentTime, version = stageVersion, client = bridge
        func valid() -> Bool {
            generation == frameGeneration && time == currentTime && version == stageVersion &&
                bridge === client && isPlaying == (playback != nil) && !Task.isCancelled
        }
        guard valid() else { return }
        guard let frame = await inspect(), valid(), abs(frame.time - time) < 0.0001 else { return }
        var inputs = frame.inputs
        var root: BridgeRuntimeOrigin?
        var draft = proof
        if playback == nil, !self.draft.needsReload { draft = try? await client?.traceDraft(duration: duration) }
        if let initial = draft, initial.version == self.draft.version, valid(), !initial.originTable.isEmpty {
            do {
                do {
                    (inputs, root) = try await OffscreenWKRenderer.bindingInputs(draft: initial, time: time, frame: frame, playback: playback)
                } catch let update as OffscreenWKRenderer.UpdatedSceneTable {
                    guard valid(), let fresh = try await client?.traceDraft(duration: duration, sceneTable: update.json,
                                                                           attribute: initial.attribute),
                          fresh.version == initial.version, valid() else { return }
                    draft = fresh
                    (inputs, root) = try await OffscreenWKRenderer.bindingInputs(draft: fresh, time: time, frame: frame, playback: playback)
                }
            } catch {
                recordDiagnostic(level: "warn", source: "binding", message: error.localizedDescription)
            }
        }
        guard valid() else { return }
        let built = layerEngine.buildLayerTree(
            navigationHint: navigationCue?.id,
            inputs: inputs,
            originTable: draft?.originTable ?? [],
            traceRevision: draft?.revision,
            modelObjects: modelObjects,
            graphSummary: graphSummary,
            visibilityOverrides: visibilityOverrides,
            soloId: soloLayerId, spatial: frame.three ?? [], program: self.draft.three
        )
        if playback != nil {
            // Playback never publishes a writable frame or reuses a former node token.
            let plan = LayerEngine.buildVisibilityRenderPlan(layers: built, soloId: soloLayerId)
            do { try await onStageApplyVisibilityPlan?(plan) }
            catch { if valid() { statusMessage = "无法隔离当前帧中的图层 · " + error.localizedDescription } }
            return
        }
        let defs = await onStageInspectDefs?()
        guard valid() else { return }
        var locations: [String: SourceMapping] = [:]
        var sourceBound = false
        var animation: AnimationInspectResponse?
        if let draft, draft.version == self.draft.version, let client {
            let locks = granularLocksOverrides
            let bound = built
            do {
                locations = try await client.bindFrame(
                    bound, revision: draft.revision, timeTarget: editTimeTarget, time: time, duration: duration, root: root,
                    preview: frame.hasStructurePreview, previewProperties: frame.previewProperties
                ) { [weak self] ids, keys in
                    guard let self, let inspect = self.onStageInspectRuntimeNodes else { return false }
                    @MainActor func valid() -> Bool {
                        self.draft.textQueue.isEmpty && !self.draft.needsReload && self.draft.version == draft.version &&
                            self.frameGeneration == generation && self.stageVersion == version &&
                            self.currentTime == time && !self.isPlaying && !Task.isCancelled
                    }
                    guard valid(), let rootToken = frame.rootToken,
                          !keys.contains("timing") || locks == self.granularLocksOverrides else { return false }
                    var requests = [RuntimeDOMInspectRequest(id: "root", runtimeToken: rootToken)]
                    var paths: [[Int]?] = [nil]
                    for id in ids {
                        guard let owner = self.findLayer(id: id, in: bound),
                              let live = self.findLayer(id: owner.permanentId, in: self.layers),
                              owner.permanentId == live.permanentId, let token = owner.runtimeToken,
                              live.runtimeToken == token, owner.locked == live.locked, owner.visible == live.visible,
                              keys.allSatisfy({ !live.isLocked(for: $0) }),
                              !keys.contains("children") || !live.hasLockedDescendant,
                              owner.elementPath != nil || owner.three != nil else { return false }
                        let path = owner.elementPath
                        requests.append(RuntimeDOMInspectRequest(id: live.id, runtimeToken: token))
                        paths.append(path)
                    }
                    guard let report = await inspect(requests), valid(), report.ok, let observed = report.time,
                          let observation = frame.observation, observation == report.observation,
                          abs(observed - time) < 0.0001, report.nodes.count == requests.count else { return false }
                    return report.nodes.indices.allSatisfy { index in
                        let node = report.nodes[index]
                        return node.found && node.id == requests[index].id && node.elementPath == paths[index]
                    }
                }
                guard valid() else { return }
                sourceBound = true
                animation = try await client.inspectAnimations()
            } catch {
                guard valid() else { return }
                recordDiagnostic(level: "warn", source: sourceBound ? "animation" : "binding", message: error.localizedDescription)
            }
        }
        guard valid() else { return }
        availableDefsMasks = defs?.masks ?? []
        availableDefsClipPaths = defs?.clipPaths ?? []
        availableDefsGradients = defs?.gradients ?? []
        availableDefsPatterns = defs?.patterns ?? []
        availableDefsFilters = defs?.filters ?? []
        previewProperties = Set(frame.previewProperties ?? [])
        if let box = frame.viewBox, box.w > 0, box.h > 0 { stageViewBox = box }
        stageProjection = frame.projection
        rootOrigin = root
        let selection = layerSelection.selectedIds.compactMap { findLayer(id: $0, in: layers)?.permanentId }
        let live = applyLocalLayerMetadata(built, locations: locations)
        self.layers = live
        motion.livePlacements.removeAll()
        if let draft, sourceBound {
            if draft.version != motion.placementVersion {
                motion.placementOwners.removeAll()
                motion.selectedPlacements.formIntersection((draft.placements ?? []).map(\.id))
            }
            motion.placementVersion = draft.version
            motion.placements = draft.placements ?? []
            motion.observedLocks = granularLocksOverrides
            var dependencies: [String: Set<String>] = [:]
            let slots = Dictionary(uniqueKeysWithValues: motion.placements.map { ($0.originIndex, $0) })
            let spatial = Dictionary(grouping: motion.placements.compactMap { p in
                p.threeSource.map { ($0, p) }
            }, by: { $0.0 }).compactMapValues { $0.count == 1 ? $0[0].1 : nil }
            var pending = live.map { ($0, Optional<SourcePlacement>.none, [String]()) }
            while let (layer, parent, ancestors) = pending.popLast() {
                let files = [layer.mapping.callsite?.file, layer.mapping.definition?.file]
                dependencies[layer.permanentId] = Set(files.compactMap { $0 })
                let own = layer.three?.source.flatMap { spatial[$0] } ?? layer.bindingOrigin.flatMap { origin in
                    origin.revision == draft.revision ? origin.placementIndex.flatMap { slots[$0] } : nil
                }
                if let placement = own ?? parent {
                    dependencies[layer.permanentId]?.formUnion([placement.source.file, placement.consumer.file])
                    motion.livePlacements[layer.permanentId] = placement.id
                    // Locks on a persistent parent also apply between visits to a child.
                    if own != nil { motion.placementOwners[placement.id, default: []].formUnion(ancestors) }
                    motion.placementOwners[placement.id, default: []].insert(layer.permanentId)
                }
                if !layer.children.isEmpty {
                    let path = ancestors + [layer.permanentId]
                    pending.append(contentsOf: layer.children.map { ($0, own ?? parent, path) })
                }
            }
            resourceManager.activate(draft.version)
            resourceManager.observe(dependencies, version: draft.version)
        }
        publishAnimationTracks(animation?.tracks ?? [], properties: animation?.properties ?? [])
        inspectedFrame = InspectedFrame(version: version, generation: generation, time: time, timeTarget: editTimeTarget, sourceBound: sourceBound, proof: sourceBound ? draft : nil)
        if sourceBound, let draft, !frame.hasStructurePreview {
            timelineSurvey.update(self, draft: draft, viewport: frame.projection.viewport)
            timelineView.observe(live, at: time, bindings: motion.livePlacements)
        }

        if let perm = selectedPermanentId {
            if let restored = findLayer(id: perm, in: live), restored.permanentId == perm {
                let restoredIds = selection.compactMap { key -> String? in
                    guard let layer = findLayer(id: key, in: live), layer.permanentId == key else { return nil }
                    return layer.id
                }
                layerSelection = LayerSelectionState(primaryId: restored.id, selectedIds: Set(restoredIds))
            } else {
                layerSelection.clear()
                exitVectorEditMode()
                layerProperties = []
            }
        } else if let id = selectedLayerId {
            selectedPermanentId = findLayer(id: id, in: live)?.permanentId
            if selectedPermanentId == nil { layerSelection.clear() }
        }

        if sourceBound, !motion.selectedPlacements.isEmpty, !isPlaying {
            let roots = livePlacementRoots(motion.selectedPlacements)
            if let primary = roots.values.first(where: { $0.permanentId == selectedPermanentId }) ??
                roots.values.sorted(by: { $0.id < $1.id }).first {
                layerSelection = LayerSelectionState(primaryId: primary.id, selectedIds: Set(roots.values.map(\.id)))
                selectedPermanentId = primary.permanentId
            }
        }
        threeView.select(selectedLayer, among: layers)
        // A new frame cannot inherit the previous frame's first-key values.
        propertyPlans = []
        if reapplyStageState {
            do { try await syncStageViewAids() }
            catch {
                if valid() { statusMessage = "无法恢复当前帧中的视图设置 · " + error.localizedDescription }
            }
        }

        guard valid() else { return }
        if vectorEditMode, let selected = selectedLayer {
            await enterVectorEditMode(for: selected)
        }
        guard valid() else { return }
        await refreshSelectedLayerProperties()
    }

    private func syncStageViewAids() async throws {
        guard !isPreviewMock else { return }
        guard let apply = onStageApplyVisibilityPlan else { throw CancellationError() }
        let plan = LayerEngine.buildVisibilityRenderPlan(layers: layers, soloId: soloLayerId)
        try await apply(plan)
        threeView.refresh()
        for (key, comp) in previewCompositingOverrides {
            if let layer = findLayer(id: key, in: layers), layer.permanentId == key, layer.runtimeOperable {
                _ = await onStagePreviewCompositing?(layer.id, comp, layer.runtimeToken)
            }
        }
    }

    private func applyLocalLayerMetadata(_ items: [MotifLayer], locations: [String: SourceMapping] = [:],
                                         inherited: LayerLocks = LayerLocks()) -> [MotifLayer] {
        items.map { item in
            var copy = item
            if let site = locations[item.permanentId] {
                copy.mapping = site
                if site.callsite?.file != site.definition?.file && item.kind == .group {
                    copy.semanticRole = .definitionInstance
                }
            }
            let own = granularLocksOverrides[item.permanentId] ?? item.locks.union(LayerLocks(all: item.selfLocked))
            copy.locks = own
            copy.inheritedLocks = inherited.any ? inherited : nil
            copy.selfLocked = own.all
            copy.locked = inherited.all || own.all
            if let col = labelColorOverrides[item.permanentId] {
                copy.labelColor = col
            }
            if let comp = previewCompositingOverrides[item.permanentId] {
                copy.compositing = comp
            }
            copy.children = applyLocalLayerMetadata(item.children, locations: locations, inherited: inherited.union(own))
            return copy
        }
    }

    // MARK: - Stage 1 Multi-Selection & Layer Management Operations

    private func refreshPrimarySelection() {
        motion.selectedPlacements.removeAll()
        if selectedPermanentId != selectedLayer?.permanentId {
            exitVectorEditMode()
            cancelOpacityDrag()
            selectedTrackId = nil
            motion.pending = nil
            layerProperties = []
            if !isPreviewMock { Task { await refreshSelectedLayerProperties() } }
        }
        selectedPermanentId = selectedLayer?.permanentId
    }

    public func toggleLayerSelection(_ id: String, jumpToSource: Bool? = nil) {
        layerSelection.toggle(id)
        refreshPrimarySelection()
        followSelection(selectedLayer, jumpToSource: jumpToSource)
    }

    public func rangeSelectLayer(_ id: String) {
        let order = timelineRows.compactMap(\.layer?.id)
        layerSelection.selectRange(to: id, displayOrder: order)
        refreshPrimarySelection()
    }

    func sourceOrigin(for id: String?) -> BridgeRuntimeOrigin? {
        guard let id else { return rootOrigin }
        return findLayer(id: id, in: layers)?.bindingOrigin
    }

    // Geometry given by the canvas or MCP is in the root SVG's current user space.
    func insertionTarget(parentId: String?) -> (parent: MotifLayer?, local: AffineMatrix2D)? {
        guard frameSource != nil || isPreviewMock else { return nil }
        guard let parentId, !isPreviewMock else { return (nil, .identity) }
        guard let parent = findLayer(id: parentId, in: layers), !parent.isHTML, parent.canOperate("children"),
              ["svg", "g", "a"].contains(parent.tag),
              let m = parent.svgWorldMatrix, m.count == 6,
              let inverse = AffineMatrix2D(a: m[0], b: m[1], c: m[2], d: m[3], tx: m[4], ty: m[5]).inverted() else { return nil }
        return (parent, inverse)
    }

    @discardableResult
    public func createNewLayer(tag: String, label: String, parentId: String? = nil) async -> BridgeEditResult? {
        let safeId = nextUniqueLayerId(prefix: "layer-\(tag)")
        if isPreviewMock {
            var reg = layerEngine.identityRegistry
            if let created = try? LayerTreeOperations.createLayer(
                in: &layers, label: label, id: safeId,
                parentId: parentId, kind: tag == "g" ? .group : .standalone, registry: &reg
            ) {
                layerEngine.identityRegistry = reg
                selectedLayerId = created.id
                if let p = parentId { expandedLayerIds.insert(p) }
                draft.dirty = true; draft.canUndo = true
                statusMessage = "已新建图层 \(label)"
            }
            return nil
        }
        guard let bridge else { return nil }
        do {
            guard let target = insertionTarget(parentId: parentId) else {
                statusMessage = "当前父层未就绪、已锁定或坐标不可逆"
                return nil
            }
            let parent = target.parent
            let previous = stageReadyGeneration
            let res = try await editorActions.perform(self, on: bridge) {
                try await bridge.createLayer(
                    file: nil, parentId: parent?.id, layerId: safeId, label: label, tag: tag, attributes: [:],
                    sourceOrigin: sourceOrigin(for: parent?.id), viewBox: stageViewBox, parentWorldMatrix: parent?.svgWorldMatrix
                )
            }
            guard self.bridge === bridge else { return nil }
            if res.applied {
                if let parent { expandedLayerIds.insert(parent.id) }
                await acceptCreatedLayer(res, after: previous, message: "已新建图层 \(label)")
            } else {
                statusMessage = res.reason ?? "无法新建图层"
            }
            return res
        } catch {
            errorBanner = error.localizedDescription
            return BridgeEditResult(applied: false, reason: error.localizedDescription)
        }
    }

    private func performStructure(_ action: RuntimeStructurePreview.Action, targets: [MotifLayer], message: String,
                                  label: String? = nil, direction: String? = nil, parentId: String? = nil,
                                  targetIndex: Int? = nil,
                                  submit: (SourceBridgeClient) async throws -> BridgeEditResult) async -> BridgeEditResult {
        let tokens = targets.compactMap(\.runtimeToken)
        let parent = parentId.flatMap { findLayer(id: $0, in: layers) }
        guard tokens.count == targets.count,
              parentId == nil || parent?.canOperate("children") == true else {
            statusMessage = "请选择未锁定的真实节点。集合操作请先展开并选择成员。"
            return BridgeEditResult(applied: false, reason: statusMessage)
        }
        let generation = frameGeneration
        let stale = BridgeEditResult(applied: false, reason: "结构目标已变化，请重新选择")
        var sourceReason: String?
        var decision: BridgeOperationOption?
        if let bridge = frameSource {
            do {
                let result = try await editorActions.perform(self, on: bridge) { try await submit(bridge) }
                guard self.bridge === bridge else { return stale }
                decision = result.decision
                sourceReason = result.reason
                if result.previewOnly != true {
                    handleLayerBridgeResult(result, successMessage: message)
                    return result
                }
            } catch SourceBridgeError.remote(code: "UNBOUND_STRUCTURE", message: let reason) {
                sourceReason = reason
            } catch {
                errorBanner = error.localizedDescription
                return BridgeEditResult(applied: false, reason: error.localizedDescription)
            }
        }
        let preview = RuntimeStructurePreview(action: action, tokens: tokens, label: label,
                                              direction: direction, parentToken: parent?.runtimeToken, targetIndex: targetIndex)
        guard generation == frameGeneration, hasCurrentRuntimeFrame else { return stale }
        let result = await onStagePreviewStructure?(preview)
        guard generation == frameGeneration, hasCurrentRuntimeFrame else { return stale }
        guard result?.ok == true else {
            statusMessage = result?.reason ?? "当前节点不能安全执行该结构操作"
            return BridgeEditResult(applied: false, reason: statusMessage, decision: decision)
        }
        await refreshRuntimeLayers(reapplyStageState: true)
        statusMessage = "仅当前帧预览 · 未写入草稿，寻帧后恢复" + (sourceReason.map { " · \($0)" } ?? "")
        return BridgeEditResult(applied: false, reason: statusMessage, previewOnly: true, decision: decision)
    }

    @discardableResult
    public func deleteSelectedLayers(requestedIDs: [String]? = nil) async -> BridgeEditResult? {
        guard let targets = editorActions.resolve(requestedIDs, in: self, key: "children") else { return nil }
        let roots = targets.map(\.id)
        if isPreviewMock {
            _ = try? LayerTreeOperations.deleteLayers(in: &layers, ids: roots)
            layerSelection.clear()
            draft.dirty = true; draft.canUndo = true
            statusMessage = "已删除 \(roots.count) 个图层"
            return nil
        }
        let receipt = await performStructure(.delete, targets: targets, message: "已删除 \(roots.count) 个图层") {
            try await $0.deleteLayers(layerIds: roots)
        }
        if receipt.applied { selectedLayerId = nil }
        return receipt
    }

    @discardableResult
    public func duplicateSelectedLayers(requestedIDs: [String]? = nil) async -> BridgeEditResult? {
        guard let targets = editorActions.resolve(requestedIDs, in: self, key: "children") else { return nil }
        let roots = targets.map(\.id)
        if isPreviewMock {
            var reg = layerEngine.identityRegistry
            if let duped = try? LayerTreeOperations.duplicateLayers(in: &layers, ids: roots, registry: &reg) {
                layerEngine.identityRegistry = reg
                if let first = duped.first { selectedLayerId = first.id }
                draft.dirty = true; draft.canUndo = true
                statusMessage = "已复制 \(duped.count) 个图层（新 SHA-256 身份）"
            }
            return nil
        }
        return await performStructure(.duplicate, targets: targets, message: "已复制 \(roots.count) 个图层") {
            try await $0.duplicateLayers(layerIds: roots)
        }
    }

    @discardableResult
    public func renameLayer(id: String, newLabel: String) async -> BridgeEditResult? {
        let trimmed = newLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if isPreviewMock {
            try? LayerTreeOperations.renameLayer(in: &layers, id: id, newLabel: trimmed)
            draft.dirty = true; draft.canUndo = true
            statusMessage = "已重命名为 \(trimmed)"
            return nil
        }
        guard let targets = editorActions.resolve([id], in: self, key: "children"), let id = targets.first?.id else { return nil }
        return await performStructure(.rename, targets: targets, message: "已重命名为 \(trimmed)", label: trimmed) {
            try await $0.renameLayer(layerId: id, newLabel: trimmed, sourceOrigin: sourceOrigin(for: id))
        }
    }

    @discardableResult
    public func reorderSelectedLayer(direction: String, targetParentId: String? = nil, targetIndex: Int? = nil, layerId: String? = nil) async -> BridgeEditResult? {
        guard let id = layerId ?? selectedLayerId else { return nil }
        if isPreviewMock {
            let idx = LayerTreeIndex(layers: layers)
            if let path = idx.path(for: id), let currentIdx = path.last {
                let parent = targetParentId ?? idx.parent(of: id)
                let nextIdx = targetIndex ?? (direction == "up" ? currentIdx + 1 : max(0, currentIdx - 1))
                try? LayerTreeOperations.reorderLayers(in: &layers, ids: [id], targetParentId: parent, targetIndex: nextIdx)
                draft.dirty = true; draft.canUndo = true
                statusMessage = "已调整图层顺序"
            }
            return nil
        }
        guard let targets = editorActions.resolve([id], in: self, key: "children"), let id = targets.first?.id else { return nil }
        let parent = targetParentId.flatMap { findLayer(id: $0, in: layers)?.id }
        guard targetParentId == nil || parent != nil else { return nil }
        return await performStructure(.reorder, targets: targets, message: "已更新图层顺序", direction: direction,
                                   parentId: parent, targetIndex: targetIndex) {
            try await $0.reorderLayer(layerId: id, direction: direction, targetParentId: parent, targetIndex: targetIndex)
        }
    }

    @discardableResult
    public func groupSelectedLayers(label: String = "新建编组", requestedIDs: [String]? = nil) async -> BridgeEditResult? {
        guard let targets = editorActions.resolve(requestedIDs, in: self, key: "children") else { return nil }
        let roots = targets.map(\.id)
        let groupId = nextUniqueLayerId(prefix: "group")
        if isPreviewMock {
            var reg = layerEngine.identityRegistry
            if let grp = try? LayerTreeOperations.groupLayers(in: &layers, ids: roots, groupId: groupId, groupLabel: label, registry: &reg) {
                layerEngine.identityRegistry = reg
                expandedLayerIds.insert(grp.id)
                selectedLayerId = grp.id
                draft.dirty = true; draft.canUndo = true
                statusMessage = "已编组 \(roots.count) 个图层 → \(grp.label)"
            }
            return nil
        }
        let receipt = await performStructure(.group, targets: targets, message: "已编组 \(roots.count) 个图层", label: label) {
            try await $0.groupLayers(layerIds: roots, groupId: groupId, groupLabel: label)
        }
        if receipt.applied { expandedLayerIds.insert(groupId) }
        return receipt
    }

    @discardableResult
    public func ungroupLayer(groupId: String) async -> BridgeEditResult? {
        if isPreviewMock {
            if let lifted = try? LayerTreeOperations.ungroupLayer(in: &layers, groupId: groupId) {
                layerSelection.selectedIds = Set(lifted)
                layerSelection.primaryId = lifted.first
                draft.dirty = true; draft.canUndo = true
                statusMessage = "已解除编组 \(groupId)"
            }
            return nil
        }
        guard let targets = editorActions.resolve([groupId], in: self, key: "children"), let groupId = targets.first?.id else { return nil }
        return await performStructure(.ungroup, targets: targets, message: "已解除编组 \(groupId)") {
            try await $0.ungroupLayer(groupId: groupId)
        }
    }

    public func previewLayerCompositingLive(layerId: String, opacity: Double) {
        guard hasCurrentRuntimeFrame, let layer = findLayer(id: layerId, in: layers), layer.canOperate("opacity"),
              let token = layer.runtimeToken else { return }
        var comp = layer.compositing
        comp.opacity = min(1, max(0, opacity))
        let sequence = UUID()
        opacityDrag = (layer.id, token, frameGeneration, sequence)
        Task {
            guard hasCurrentRuntimeFrame, opacityDrag?.sequence == sequence, opacityDrag?.generation == frameGeneration else { return }
            _ = await onStagePreviewCompositing?(layer.id, comp, token)
        }
    }

    private func cancelOpacityDrag() {
        guard let drag = opacityDrag else { return }
        opacityDrag = nil
        Task { _ = await onStagePreviewCompositing?(drag.id, nil, drag.token) }
    }

    func finishOpacityDrag(for layer: MotifLayer) async -> Bool {
        guard let drag = opacityDrag, drag.id == layer.id else { return true }
        opacityDrag = nil
        _ = await onStagePreviewCompositing?(drag.id, previewCompositingOverrides[layer.permanentId], drag.token)
        return drag.generation == frameGeneration && drag.token == layer.runtimeToken && hasCurrentRuntimeFrame
    }

    struct CompositingChange: Sendable {
        var opacity: Double?
        var blendMode: LayerBlendMode?
        var maskRef: String??
        var clipPathRef: String??

        var properties: [String: String] {
            func reference(_ ref: String?) -> String { ref.map { "url(#\($0))" } ?? "none" }
            return [
                "opacity": opacity.map { String($0) },
                "mix-blend-mode": blendMode.map { $0 == .passThrough ? $0.rawValue : $0.cssValue },
                "mask": maskRef.map(reference),
                "clip-path": clipPathRef.map(reference)
            ].compactMapValues { $0 }
        }

        func allowed(on layer: MotifLayer) -> Bool {
            let keys = properties.keys
            return !keys.isEmpty && keys.allSatisfy { layer.canOperate($0) }
        }
    }

    @discardableResult
    public func updateLayerCompositing(
        layerId: String,
        opacity: Double? = nil,
        blendMode: LayerBlendMode? = nil,
        maskRef: String?? = nil,
        clipPathRef: String?? = nil,
        confirmShared: Bool? = nil
    ) async -> Bool {
        let edit = CompositingChange(opacity: opacity, blendMode: blendMode, maskRef: maskRef, clipPathRef: clipPathRef)
        return await changeCompositing(layerId: layerId, edit: edit, confirmShared: confirmShared, target: .inspector).applied
    }

    func changeCompositing(layerId: String, edit: CompositingChange, confirmShared: Bool?,
                           target: PropertyTrackTarget, scope: EditScopeChoice? = nil) async -> BridgeEditResult {
        guard hasCurrentRuntimeFrame, let layer = findLayer(id: layerId, in: layers), isPreviewMock || edit.allowed(on: layer) else {
            statusMessage = "合成操作需要当前画面中的可操作节点"
            return BridgeEditResult(applied: false, reason: statusMessage)
        }
        if isPreviewMock {
            try? LayerTreeOperations.setCompositing(in: &layers, ids: [layerId], opacity: edit.opacity,
                                                    blendMode: edit.blendMode, maskRef: edit.maskRef, clipPathRef: edit.clipPathRef)
            draft.dirty = true
            draft.canUndo = true
            return BridgeEditResult(applied: true)
        }

        let properties = edit.properties
        if properties.keys.contains(where: { !tracks(for: layer, key: $0).isEmpty }) {
            guard properties.count == 1, let item = properties.first else {
                _ = await finishOpacityDrag(for: layer)
                statusMessage = "请单独修改动画轨道上的合成属性"
                return BridgeEditResult(applied: false, reason: statusMessage)
            }
            return await changeProperty(layerId: layer.id, key: item.key, value: item.value,
                                        confirmShared: confirmShared, target: target, scope: scope)
        }
        if case .requested(.some) = target {
            return BridgeEditResult(applied: false, reason: "指定轨道不属于当前合成属性")
        }

        let generation = frameGeneration
        let stale = BridgeEditResult(applied: false, reason: "当前目标已失效")
        guard await finishOpacityDrag(for: layer), generation == frameGeneration,
              let live = findLayer(id: layer.permanentId, in: layers), live.permanentId == layer.permanentId,
              live.runtimeToken == layer.runtimeToken, edit.allowed(on: live) else { return stale }
        do {
            var decision: BridgeOperationOption?
            if let bridge = frameSource {
                let res = try await editorActions.perform(self, on: bridge) {
                    try await bridge.setLayerCompositing(
                        layerId: layer.id, opacity: edit.opacity, blendMode: edit.blendMode,
                        maskRef: edit.maskRef.map { $0 ?? "" }, clipPathRef: edit.clipPathRef.map { $0 ?? "" },
                        sourceOrigin: sourceOrigin(for: layer.id), scope: scope
                    )
                }
                guard self.bridge === bridge else { return stale }
                if res.needsScopeConfirmation == true {
                    if confirmShared == nil { requestScope(for: res, layer: layer, action: .compositing(edit)) }
                    return res
                }
                if res.applied {
                    previewCompositingOverrides.removeValue(forKey: layer.permanentId)
                    handleLayerBridgeResult(res, successMessage: "已修改图层合成草稿")
                    return res
                }
                decision = res.decision
                if res.previewOnly != true {
                    statusMessage = res.reason ?? "未应用合成属性修改"
                    return res
                }
            }
            var updated = live.compositing
            if let opacity = edit.opacity { updated.opacity = opacity }
            if let blendMode = edit.blendMode { updated.blendMode = blendMode }
            if let maskRef = edit.maskRef { updated.maskRef = maskRef }
            if let clipPathRef = edit.clipPathRef { updated.clipPathRef = clipPathRef }
            return await previewCompositing(updated, on: live, keys: Array(properties.keys), generation: generation, decision: decision)
        } catch {
            errorBanner = error.localizedDescription
            return BridgeEditResult(applied: false, reason: error.localizedDescription)
        }
    }

    func previewCompositing(_ composition: LayerCompositing, on layer: MotifLayer, keys: [String],
                            generation: Int, decision: BridgeOperationOption? = nil) async -> BridgeEditResult {
        func isCurrent() -> Bool {
            guard generation == frameGeneration, hasCurrentRuntimeFrame,
                  let live = findLayer(id: layer.permanentId, in: layers) else { return false }
            return live.permanentId == layer.permanentId && live.runtimeToken == layer.runtimeToken &&
                keys.allSatisfy { live.canOperate($0) }
        }
        var updated = composition
        updated.sourceBacked = false
        guard isCurrent(), await onStagePreviewCompositing?(layer.id, updated, layer.runtimeToken) == true,
              isCurrent() else {
            statusMessage = "当前合成目标已失效"
            return BridgeEditResult(applied: false, reason: statusMessage)
        }
        previewCompositingOverrides[layer.permanentId] = updated
        layers = applyLocalLayerMetadata(layers)
        statusMessage = "仅当前帧预览 · 未写入合成草稿，寻帧后恢复"
        return BridgeEditResult(applied: false, reason: statusMessage, previewOnly: true, decision: decision)
    }

    public func setLayerLabelColor(ids: [String], color: LayerLabelColor) {
        guard hasCurrentRuntimeFrame else { return }
        let targets = ids.compactMap { findLayer(id: $0, in: layers) }
        guard targets.count == ids.count else { return }
        for layer in targets { labelColorOverrides[layer.permanentId] = color }
        try? LayerTreeOperations.setLabelColor(in: &layers, ids: targets.map(\.id), color: color)
    }

    public func setLayerLocks(ids: [String], locks: LayerLocks) {
        guard hasCurrentRuntimeFrame else { return }
        let targets = ids.compactMap { findLayer(id: $0, in: layers) }
        guard targets.count == ids.count else { return }
        for layer in targets { granularLocksOverrides[layer.permanentId] = locks }
        layers = applyLocalLayerMetadata(layers)
        if let selectedLayer {
            if selectedLayer.isLocked(for: "transform"), dragSequence != nil { cancelLiveDrag(canvasBinding) }
            if selectedLayer.isLocked(for: "opacity") { cancelOpacityDrag() }
            if selectedLayer.isLocked(for: "d"), vectorEditMode { exitVectorEditMode() }
        }
    }

    func handleLayerBridgeResult(_ res: BridgeEditResult, successMessage: String) {
        if res.applied {
            statusMessage = successMessage
            MotifHaptics.snap()
        } else if res.previewOnly == true {
            statusMessage = "临时预览受限：\(res.reason ?? "无法验证修改范围")"
        } else {
            statusMessage = res.reason ?? "图层操作未应用"
        }
    }

    // MARK: - Selection, Canvas Hit-Test, Visibility & Source Location

    public func traceSelectedSource(layerId: String) async {
        guard let current = findLayer(id: layerId, in: layers), !isPlaying else { return }
        let project = projectLoadID
        await refreshRuntimeLayers()
        guard projectLoadID == project else { return }
        guard let rebound = findLayer(id: current.permanentId, in: layers), rebound.permanentId == current.permanentId,
              let location = rebound.mapping.callsite ?? rebound.mapping.definition else {
            statusMessage = "本帧尚未取得可验证的源码位置"
            return
        }
        jumpToLocation(location)
    }

    public func selectLayer(_ id: String?, jumpToSource: Bool? = nil, expandAndScroll: Bool = true) {
        guard let id else {
            selectedLayerId = nil
            vectorEditMode = false
            vectorSessionBanner = nil
            return
        }
        let resolved = findLayer(id: id, in: layers)
        let targetId = resolved?.id ?? id
        let wasDirectSelect = (activeTool == .directSelect)
        selectedLayerId = targetId
        selectedPermanentId = resolved?.permanentId
        if !wasDirectSelect {
            vectorEditMode = false
            vectorSessionBanner = nil
        }

        if expandAndScroll {
            for anc in ancestorIds(of: targetId, in: layers) {
                expandedLayerIds.insert(anc)
            }
            scrollToLayerId = targetId
            scrollToLayerToken += 1
        }

        followSelection(resolved, jumpToSource: jumpToSource)
        if wasDirectSelect {
            Task {
                if let resolved {
                    await self.enterVectorEditMode(for: resolved)
                } else {
                    self.exitVectorEditMode()
                }
            }
        }
        if !isPreviewMock {
            Task { await self.refreshSelectedLayerProperties() }
        }
    }

    @discardableResult
    public func handleCanvasHit(candidates: [CanvasHitCandidate], altKey: Bool = false, select: Bool = true) -> CanvasHitResult {
        var matched: [MotifLayer] = []
        var skippedHidden: [String] = []
        var skippedLocked: [String] = []
        var seenLayerIds = Set<String>()

        for cand in candidates {
            guard hasCurrentRuntimeFrame, let hit = findLayer(elementPath: cand.elementPath, in: layers) else { continue }
            let layer: MotifLayer
            if cand.runtimeToken.hasPrefix("three-"), hit.tag.lowercased() == "canvas" {
                var items = hit.children
                var target: MotifLayer?
                while let item = items.popLast() {
                    if item.three?.token == cand.runtimeToken { target = item; break }
                    items += item.children
                }
                guard let target else { continue }
                layer = target
            } else {
                guard hit.runtimeToken == cand.runtimeToken else { continue }
                layer = hit
            }
            guard seenLayerIds.insert(layer.id).inserted else { continue }
            if !layer.visible {
                skippedHidden.append(layer.id)
                continue
            }
            if layer.locked {
                skippedLocked.append(layer.id)
                continue
            }
            matched.append(layer)
        }

        guard !matched.isEmpty else {
            return CanvasHitResult(
                selectedLayerId: nil,
                selectedPermanentId: nil,
                matchedLayerIds: [],
                skippedHiddenIds: skippedHidden,
                skippedLockedIds: skippedLocked,
                expandedAncestors: []
            )
        }

        let chosen: MotifLayer
        if altKey, let cur = selectedLayerId, let curIdx = matched.firstIndex(where: { $0.id == cur }), matched.count > 1 {
            chosen = matched[(curIdx + 1) % matched.count]
        } else {
            chosen = matched[0]
        }

        let ancestors = ancestorIds(of: chosen.id, in: layers)
        if select {
            selectLayer(chosen.id)
        }
        return CanvasHitResult(
            selectedLayerId: chosen.id,
            selectedPermanentId: chosen.permanentId,
            matchedLayerIds: matched.map(\.id),
            skippedHiddenIds: skippedHidden,
            skippedLockedIds: skippedLocked,
            expandedAncestors: ancestors
        )
    }

    public func hitTestCanvas(normX: Double, normY: Double, altKey: Bool = false, select: Bool = true) async -> CanvasHitResult {
        if isPreviewMock {
            return CanvasHitResult(
                selectedLayerId: selectedLayerId,
                selectedPermanentId: selectedPermanentId,
                matchedLayerIds: selectedLayerId.map { [$0] } ?? [],
                skippedHiddenIds: [],
                skippedLockedIds: [],
                expandedAncestors: []
            )
        }
        guard let hitFn = onStageHitTestStack else {
            return CanvasHitResult(selectedLayerId: nil, selectedPermanentId: nil, matchedLayerIds: [], skippedHiddenIds: [], skippedLockedIds: [], expandedAncestors: [])
        }
        let binding = canvasBinding
        let candidates = await hitFn(normX, normY)
        guard binding == canvasBinding, hasCurrentRuntimeFrame else {
            return CanvasHitResult(selectedLayerId: nil, selectedPermanentId: nil, matchedLayerIds: [],
                                   skippedHiddenIds: [], skippedLockedIds: [], expandedAncestors: [])
        }
        let base = handleCanvasHit(candidates: candidates, altKey: altKey, select: select)
        // Because hidden layers carry `pointer-events: none !important`, elementsFromPoint omits them;
        // also inspect hidden layers whose viewBox rect covers the clicked point for full hit diagnostics.
        let stageX = stageViewBox.x + normX * stageViewBox.w
        let stageY = stageViewBox.y + normY * stageViewBox.h
        var hiddenAtPoint = Set(base.skippedHiddenIds)
        func collectHidden(_ list: [MotifLayer]) {
            for item in list {
                if !item.visible, let r = item.rect,
                   stageX >= r.x && stageX <= r.x + r.width && stageY >= r.y && stageY <= r.y + r.height {
                    hiddenAtPoint.insert(item.id)
                }
                collectHidden(item.children)
            }
        }
        collectHidden(layers)
        return CanvasHitResult(
            selectedLayerId: base.selectedLayerId,
            selectedPermanentId: base.selectedPermanentId,
            matchedLayerIds: base.matchedLayerIds,
            skippedHiddenIds: hiddenAtPoint.sorted(),
            skippedLockedIds: base.skippedLockedIds,
            expandedAncestors: base.expandedAncestors
        )
    }

    // Without an explicit jump request, follow even indirect locations but
    // leave a dismissed editor closed and the compact inspector in place.
    private func followSelection(_ layer: MotifLayer?, jumpToSource: Bool?) {
        guard jumpToSource != false, let layer, layer.mapping.locatable,
              let loc = layer.mapping.callsite ?? layer.mapping.definition else { return }
        if jumpToSource == true { jumpToLocation(loc) }
        else { followLocation(loc) }
    }

    private func followLocation(_ loc: SourceLocation) {
        openFileTab(loc.file)
        highlightedLocation = loc
    }

    public func jumpToLocation(_ loc: SourceLocation) {
        followLocation(loc)
        showSourceDrawer = true
        statusMessage = "已定位 \(loc.file)" + (loc.line.map { ":\($0)" } ?? "")
    }

    public func openFileTab(_ file: String) {
        guard files[file] != nil || draft.pendingText(for: file) != nil || isPreviewMock else { return }
        if !openTabs.contains(file) {
            openTabs.append(file)
        }
        activeTab = file
    }

    public func closeFileTab(_ file: String) {
        Task { _ = await requestCloseFileTab(file) }
    }

    public func requestCloseFileTab(_ file: String, overrideChoice: UnsavedGuardChoice? = nil) async -> UnsavedGuardOutcome {
        let outcome = await runUnsavedGuard(context: .closeTab(file: file), overrideChoice: overrideChoice)
        guard outcome.proceed else { return outcome }
        openTabs.removeAll { $0 == file }
        if activeTab == file {
            activeTab = openTabs.last ?? ""
        }
        return outcome
    }

    public func toggleLayerVisibility(_ id: String) {
        guard hasCurrentRuntimeFrame, let layer = findLayer(id: id, in: layers) else { return }
        #if DEBUG
        if isPreviewMock {
            visibilityOverrides[layer.permanentId] = !layer.selfVisible
            layers = recomputeMockTree(layers, ancestorVisible: true, ancestorLocked: false, soloTarget: soloLayerId)
            return
        }
        #endif
        Task { await setLayerVisibilityAsync(layer.permanentId, visible: !layer.selfVisible) }
    }

    @discardableResult
    public func setLayerVisibilityAsync(_ id: String, visible: Bool) async -> Bool {
        guard hasCurrentRuntimeFrame, let layer = findLayer(id: id, in: layers) else { return false }
        var next = visibilityOverrides
        next[layer.permanentId] = visible
        return await applyVisibilityOverridesAsync(next, solo: soloLayerId)
    }

    public func toggleLayerLock(_ id: String) {
        guard let layer = findLayer(id: id, in: layers) else { return }
        setLayerLocks(ids: [layer.permanentId], locks: LayerLocks(all: !layer.locks.any && !layer.selfLocked))
    }

    public func toggleLayerSolo(_ id: String) {
        guard hasCurrentRuntimeFrame, let layer = findLayer(id: id, in: layers) else { return }
        let target = soloLayerId == layer.permanentId ? nil : layer.permanentId
        Task { await setLayerSoloAsync(target) }
    }

    @discardableResult
    public func setLayerSoloAsync(_ targetId: String?) async -> Bool {
        guard hasCurrentRuntimeFrame else { return false }
        var solo: String?
        if let targetId {
            guard let layer = findLayer(id: targetId, in: layers) else { return false }
            solo = layer.permanentId
        }
        return await applyVisibilityOverridesAsync(visibilityOverrides, solo: solo)
    }

    private func applyVisibilityOverridesAsync(_ next: [String:Bool], solo: String?) async -> Bool {
        #if DEBUG
        if isPreviewMock {
            visibilityOverrides = next
            soloLayerId = solo
            layers = recomputeMockTree(layers, ancestorVisible: true, ancestorLocked: false, soloTarget: soloLayerId)
            return true
        }
        #endif
        guard let apply = onStageApplyVisibilityPlan else { return false }
        let binding = canvasBinding
        let proposal = LayerEngine.buildVisibilityRenderPlan(layers: layers, soloId: solo, proposed: next)
        do {
            try await apply(proposal)
        } catch {
            guard binding == canvasBinding else { return false }
            let reason = error.localizedDescription
            do { try await syncStageViewAids() }
            catch { recordDiagnostic(level: "warn", source: "visibility", message: error.localizedDescription) }
            statusMessage = "无法隔离图层 · " + reason
            return false
        }
        guard binding == canvasBinding, hasCurrentRuntimeFrame else { return false }
        visibilityOverrides = next
        soloLayerId = solo
        threeView.refresh()
        // Read back visibility and renew the frame binding only after
        // WebKit has accepted all of the DOM and Three view changes.
        await refreshRuntimeLayers()
        return hasCurrentRuntimeFrame && next == visibilityOverrides && solo == soloLayerId
    }

    #if DEBUG
    private func recomputeMockTree(_ items: [MotifLayer], ancestorVisible: Bool, ancestorLocked: Bool, soloTarget: String?) -> [MotifLayer] {
        func containsSolo(_ node: MotifLayer) -> Bool {
            guard let soloTarget else { return false }
            if node.id == soloTarget || node.permanentId == soloTarget { return true }
            return node.children.contains(where: containsSolo)
        }
        func walk(_ list: [MotifLayer], parentVis: Bool, parentLocked: Bool, insideSolo: Bool) -> [MotifLayer] {
            list.map { item in
                var copy = item
                let isSolo = soloTarget != nil && (item.id == soloTarget || item.permanentId == soloTarget)
                let nowInsideSolo = insideSolo || isSolo
                let allowed = (soloTarget == nil) || nowInsideSolo || containsSolo(item)
                let selfVis = visibilityOverrides[item.permanentId] ?? item.selfVisible
                let selfLock = item.selfLocked
                copy.selfVisible = selfVis
                copy.visible = allowed && parentVis && selfVis
                copy.solo = isSolo
                copy.selfLocked = selfLock
                copy.locked = parentLocked || selfLock || copy.locks.all
                copy.children = walk(item.children, parentVis: copy.visible, parentLocked: copy.locked, insideSolo: nowInsideSolo)
                return copy
            }
        }
        return walk(items, parentVis: ancestorVisible, parentLocked: ancestorLocked, insideSolo: false)
    }
    #endif

    // MARK: - Live Transform Drag & Commit

    struct CanvasBinding: Hashable {
        let project: UUID
        let generation: Int
        let version: Int
        let tool: DrawingToolKind
        let layer: String?
        let owner: String?
        let token: String?
    }

    var canvasBinding: CanvasBinding {
        let layer = selectedLayer
        return CanvasBinding(project: projectLoadID, generation: frameGeneration, version: stageVersion,
                             tool: activeTool, layer: layer?.id, owner: layer?.permanentId, token: layer?.runtimeToken)
    }

    private var dragSequence: UUID?
    func cancelLiveDrag(_ binding: CanvasBinding) {
        dragSequence = nil
        guard let id = binding.layer, let token = binding.token, binding.project == projectLoadID else { return }
        Task {
            guard binding.project == projectLoadID, dragSequence == nil else { return }
            _ = await onStageLiveTransform?(id, nil, token)
        }
    }

    public func previewLiveDrag(objectId: String, delta: TransformDelta) {
        liveDragDelta = delta
        guard !isPreviewMock else { return }
        guard hasCurrentRuntimeFrame, let layer = findLayer(id: objectId, in: layers), layer.canOperate("transform") else { return }
        let binding = canvasBinding
        guard binding.owner == layer.permanentId else { return }
        let sequence = UUID()
        dragSequence = sequence
        Task {
            guard dragSequence == sequence, binding == canvasBinding, hasCurrentRuntimeFrame else { return }
            _ = await onStageLiveTransform?(layer.id, delta, binding.token)
        }
    }

    @discardableResult
    public func commitTransform(objectId: String, delta: TransformDelta, scope: EditScopeChoice? = nil) async -> BridgeEditResult? {
        dragSequence = nil
        liveDragDelta = TransformDelta(dx: 0, dy: 0, scaleX: 1, scaleY: 1, rotation: 0)
        if isPreviewMock {
            draft.dirty = true
            draft.canUndo = true
            statusMessage = "已应用相对变换 \(objectId) (Δx=\(Int(delta.dx)), Δy=\(Int(delta.dy)))"
            MotifHaptics.snap()
            return nil
        }
        guard let layer = findLayer(id: objectId, in: layers), let token = layer.runtimeToken,
              layer.canOperate("transform"), hasCurrentRuntimeFrame else {
            return BridgeEditResult(applied: false, reason: "当前画面未绑定可操作节点")
        }
        let canonicalObjectId = layer.id
        let generation = frameGeneration
        func preview(_ decision: BridgeOperationOption? = nil) async -> BridgeEditResult {
            let shown = await onStageLiveTransform?(layer.id, delta, token) == true && generation == frameGeneration
            statusMessage = shown ? "仅当前帧预览 · 未写入变换草稿" : "当前变换目标已失效或坐标不可逆"
            return BridgeEditResult(applied: false, reason: statusMessage, previewOnly: shown, decision: decision)
        }
        guard let bridge = frameSource else { return await preview() }
        do {
            let res = try await editorActions.perform(self, on: bridge) {
                try await bridge.applyTransform(
                    objectId: layer.id, delta: delta, scope: scope, mapping: layer.mapping,
                    tag: layer.tag,
                    parentWorldMatrix: layer.svgParentMatrix, worldMatrix: layer.svgWorldMatrix
                )
            }
            guard self.bridge === bridge else { return nil }
            if res.needsScopeConfirmation == true, generation == frameGeneration {
                if scope == nil { requestScope(for: res, layer: layer, action: .transform(delta)) }
                _ = await onStageLiveTransform?(canonicalObjectId, nil, token)
                return res
            }
            if res.previewOnly == true, generation == frameGeneration {
                return await preview(res.decision)
            }
            if res.applied {
                if !autoUpdate { _ = await onStageLiveTransform?(canonicalObjectId, nil, token) }
                statusMessage = "已写回 \(canonicalObjectId) 相对变换"
                MotifHaptics.snap()
            } else {
                _ = await onStageLiveTransform?(canonicalObjectId, nil, token)
                let msg = res.reason ?? "该对象不支持直接变换写回"
                statusMessage = msg
                recordDiagnostic(level: "warn", source: "transform", message: "\(canonicalObjectId): \(msg)")
            }
            return res
        } catch {
            _ = await onStageLiveTransform?(canonicalObjectId, nil, token)
            errorBanner = error.localizedDescription
            recordDiagnostic(level: "error", source: "transform", message: "\(canonicalObjectId): \(error.localizedDescription)")
            return nil
        }
    }

    // MARK: - Stage 2 Vector Tools, Path Editing, Appearance, Boolean & SVG Import

    public func allLayerIds() -> Set<String> {
        var ids = Set<String>()
        func walk(_ list: [MotifLayer]) {
            for item in list {
                ids.insert(item.id)
                if let dom = item.domId { ids.insert(dom) }
                walk(item.children)
            }
        }
        walk(layers)
        return ids
    }

    public func nextUniqueLayerId(prefix: String) -> String {
        let taken = allLayerIds()
        var index = 1
        while taken.contains("\(prefix)-\(index)") {
            index += 1
        }
        return "\(prefix)-\(index)"
    }

    func beginPenPress(at point: VectorPoint2D, altKey: Bool) -> Bool {
        guard penScopeIsCurrent, !isPlaying, penCommit == nil, unfinishedPress == nil else { return false }
        penScope = drawingScope
        unfinishedPress = penSession
        penSession.pointerDown(at: point, altKey: altKey)
        penDraftRevision += 1
        return true
    }

    func finishPenPress(at point: VectorPoint2D) -> Bool {
        guard unfinishedPress != nil, penScopeIsCurrent else { return false }
        let shouldClose = penSession.isClosingOnFirstAnchor
        penSession.pointerUp(at: point)
        unfinishedPress = nil
        penDraftRevision += 1
        return shouldClose
    }

    func cancelPenPress() {
        guard let previous = unfinishedPress else { return }
        unfinishedPress = nil
        penSession = previous
        if penSession.draft.anchors.isEmpty { penScope = nil }
        penDraftRevision += 1
    }

    func cancelPenDraft() {
        penSession.cancel()
        unfinishedPress = nil
        penCommit = nil
        penScope = nil
        penDraftRevision += 1
    }

    public func selectTool(_ tool: DrawingToolKind) {
        if activeTool == .pen && tool != .pen { cancelPenDraft() }
        activeTool = tool
        if tool == .directSelect {
            Task { await enterVectorEditMode(for: selectedLayer) }
        } else if vectorEditMode {
            exitVectorEditMode()
        }
    }

    public func exitVectorEditMode() {
        if let token = vectorBinding?.token {
            Task { await onStageClearPathPreview?(token) }
        }
        vectorBinding = nil
        vectorOriginalPath = nil
        vectorEditMode = false
        activeVectorPath = nil
        vectorPathWorldMatrix = nil
        vectorPathElementPath = nil
        selectedAnchorIndex = nil
        selectedSubpathIndex = 0
        vectorSessionBanner = nil
    }

    public func toggleVectorMode() async {
        if vectorEditMode {
            exitVectorEditMode()
            if activeTool == .directSelect { activeTool = .select }
            return
        }
        await enterVectorEditMode(for: selectedLayer)
    }

    public func enterVectorEditMode(for layer: MotifLayer?) async {
        guard let layer else {
            statusMessage = "请先选择一个矢量图层以编辑锚点"
            return
        }
        #if DEBUG
        if isPreviewMock {
            let path = VectorPathEngine.fromLegacyAnchors(MotifMockData.sampleAnchors)
            activeVectorPath = path
            vectorPathWorldMatrix = .identity
            vectorPathSourceTag = "path"
            vectorOriginalPath = path.sourcePathData
            vectorEditMode = true
            activeTool = .directSelect
            selectedSubpathIndex = 0
            selectedAnchorIndex = 0
            vectorSessionBanner = "公共定义 · src/character-xiaot.js（会话内已授权）"
            return
        }
        #endif
        guard let selected = selectedLayer, layer.permanentId == selected.permanentId,
              let token = layer.runtimeToken, selected.runtimeToken == token, layer.canOperate("d"), hasCurrentRuntimeFrame else { return }
        if vectorSessionID != nil { return }
        exitVectorEditMode()
        let binding = VectorBinding(project: projectLoadID, generation: frameGeneration, permanentId: layer.permanentId,
                                    token: token, track: inspectorTrack(for: layer, key: "d"))
        vectorBinding = binding
        let snapshot = await onStageReadPath?(layer.id, token)
        guard vectorSessionID == binding.session else { return }
        guard let snap = snapshot else {
            vectorBinding = nil
            statusMessage = "当前选中图层不含可编辑矢量路径"
            return
        }
        guard let path = resolvePath(snap, layer: layer, track: binding.track), !path.subpaths.isEmpty else {
            vectorBinding = nil
            statusMessage = binding.track == nil && tracks(for: layer, key: "d").count > 1
                ? "有多条路径形变轨道，无法直接读取合成轮廓，请先选择轨道"
                : "当前图层几何无法解析为贝塞尔路径"
            return
        }
        activateVector(path, snapshot: snap, layer: layer, binding: binding)
    }

    private func resolvePath(_ snap: StagePathSnapshot, layer: MotifLayer, track dTrack: AnimationTrack?) -> VectorPath? {
        let multipleTracks = tracks(for: layer, key: "d").count > 1
        // A composite WebKit sample cannot be attributed to one of several effects.
        if !multipleTracks || dTrack == nil, let rendered = snap.renderedD,
           let path = try? VectorPathEngine.parse(rendered) { return path }
        if multipleTracks && dTrack == nil { return nil }
        if let dTrack {
            if let sample = liveSample(of: dTrack, at: currentTime),
               let path = try? VectorPathEngine.parse(sample.value) { return path }
            if let kf = dTrack.stop(at: currentTime),
               case .path(let vp) = kf.value {
                return vp
            }
            let phase = MediaTick.fromSeconds(dTrack.sourceSeconds(at: currentTime))
            if let morph = KeyframeEvaluator.evaluatePathMorph(keys: dTrack.keyframes, at: phase) {
                return morph.path
            }
            if case .path(let vp) = KeyframeEvaluator.evaluate(keys: dTrack.keyframes, at: phase) {
                return vp
            }
            if multipleTracks { return nil }
        }
        if snap.tag == "path", let d = snap.d, !d.isEmpty {
            return try? VectorPathEngine.parse(d)
        }
        return VectorPathEngine.fromSVGElement(tag: snap.tag, attrs: snap.attrs)
    }

    // Explicit commands may name a different node from the inspector. Read it
    // without moving focus, then bind only a valid edit on the observed frame.
    func applyVectorIntent(_ intent: VectorEditIntent, to layer: MotifLayer, track: AnimationTrack?,
                           scope: EditScopeChoice) async -> BridgeEditResult? {
        let invalid = BridgeEditResult(applied: false, reason: "路径、锚点或控制柄无效，或操作没有改变几何")
        guard !editorActions.busy, hasCurrentRuntimeFrame, let token = layer.runtimeToken, layer.canOperate("d") else {
            return BridgeEditResult(applied: false, reason: "当前帧尚未就绪或路径已锁定")
        }
        if vectorSessionID != nil, vectorBinding?.token == token, vectorBinding?.track == track {
            return await applyVectorIntent(intent, scope: scope)
        }
        let binding = VectorBinding(project: projectLoadID, generation: frameGeneration, permanentId: layer.permanentId,
                                    token: token, track: track)
        let selection = selectedLayerIds, selected = selectedTrackId, session = vectorSessionID, version = draft.version
        guard let snap = await onStageReadPath?(layer.id, token), hasCurrentRuntimeFrame, binding.project == projectLoadID,
              binding.generation == frameGeneration, selectedLayerIds == selection, selectedTrackId == selected,
              session == vectorSessionID, draft.version == version, !editorActions.busy,
              let live = findLayer(id: layer.id, in: layers), live.runtimeToken == token, live.permanentId == binding.permanentId,
              live.canOperate("d"), inspectorTrack(for: live, key: "d", target: .requested(track?.id)) == track,
              let path = resolvePath(snap, layer: live, track: track),
              let proposal = intent.resolve(path, matrix: snap.affineWorldMatrix) else { return invalid }
        if selectedLayerId != live.id { selectedLayerId = live.id }
        if inspectorTrack(for: live, key: "d") != track { selectedTrackId = track?.id }
        exitVectorEditMode()
        activateVector(path, snapshot: snap, layer: live, binding: binding)
        return await applyVectorChange(proposal.path, subpath: proposal.subpath, anchor: proposal.anchor, scope: scope)
    }

    private func activateVector(_ path: VectorPath, snapshot snap: StagePathSnapshot, layer: MotifLayer, binding: VectorBinding) {
        let dTrack = binding.track
        let multipleTracks = tracks(for: layer, key: "d").count > 1
        vectorBinding = binding
        activeVectorPath = path
        vectorPathWorldMatrix = snap.affineWorldMatrix
        vectorPathSourceTag = snap.tag
        vectorPathElementPath = snap.elementPath ?? layer.elementPath
        vectorOriginalPath = dTrack != nil ? path.sourcePathData : (snap.d ?? path.sourcePathData)
        vectorEditMode = true
        activeTool = .directSelect
        selectedSubpathIndex = 0
        if selectedAnchorIndex == nil || (selectedAnchorIndex ?? 0) >= (path.subpaths.first?.anchors.count ?? 0) {
            selectedAnchorIndex = 0
        }
        if let dTrack {
            updateMorphSessionBanner(for: dTrack, at: currentTime)
        } else if multipleTracks {
            vectorSessionBanner = "多条形变轨道 · 未选定时仅预览当前帧"
        } else {
            vectorSessionBanner = snap.tag == "path" ? "局部路径编辑 · CTM 坐标映射" : "基础图形 <\(snap.tag)>（编辑锚点将转换为 <path>）"
        }
    }

    private func updateMorphSessionBanner(for dTrack: AnimationTrack, at time: Double) {
        if let kf = dTrack.stop(at: time) {
            vectorSessionBanner = "路径形变关键帧 · \(String(format: "%.2fs", kf.time.seconds))（修改将直接写回该关键帧）"
        } else {
            vectorSessionBanner = "路径形变 · \(String(format: "%.2fs", time))（修改将在当前时刻插入路径关键帧）"
        }
    }

    /// Inserts or updates a real keyframe on an existing track at the given time (defaults to currentTime),
    /// sampling the track's live evaluated value so users can easily add 2nd/3rd keyframes from any panel.
    @discardableResult
    public func insertKeyframeOnTrack(_ track: AnimationTrack, at time: Double? = nil) async -> Bool {
        let targetTime = max(0, min(duration, time ?? currentTime))
        if !isPreviewMock {
            guard !isPlaying, canEditTrack(track) else { return false }
            let project = projectLoadID
            if abs(currentTime - targetTime) > 0.000001 { await seek(to: targetTime) }
            guard project == projectLoadID, abs(currentTime - targetTime) < 0.000001,
                  canEditTrack(track) else {
                statusMessage = "目标轨道在此帧尚未绑定"
                return false
            }
        }
        let res = await editAnimationKeyframe(
            action: "upsert",
            layerId: track.layerId,
            propertyKey: track.propertyKey,
            mechanism: track.mechanism,
            time: targetTime,
            valueType: track.valueType,
            expectedTrack: track
        )
        if res.applied {
            selectedTrackId = res.track?.id ?? track.id
            showTimelineDock = true
        }
        return res.applied
    }

    public func previewActiveVectorPath() {
        guard let session = vectorSessionID, let layer = selectedLayer, let path = activeVectorPath else { return }
        let d = path.sourcePathData
        Task {
            guard vectorSessionID == session, activeVectorPath == path else { return }
            _ = await onStagePreviewPath?(layer.id, d, layer.runtimeToken)
        }
    }

    @discardableResult
    private func commitActiveVectorPath(from base: VectorPath, scope: EditScopeChoice?) async -> BridgeEditResult? {
        guard let layer = selectedLayer, let path = activeVectorPath else { return nil }
        let newPath = path.sourcePathData
        if isPreviewMock {
            vectorOriginalPath = newPath
            draft.dirty = true
            draft.canUndo = true
            statusMessage = "已更新矢量路径"
            return nil
        }
        guard let session = vectorSessionID, layer.canOperate("d") else {
            return BridgeEditResult(applied: false, reason: "矢量目标已切换，请重新选择")
        }
        func preview(_ decision: BridgeOperationOption? = nil) async -> BridgeEditResult {
            let shown = await onStagePreviewPath?(layer.id, newPath, layer.runtimeToken) == true && session == vectorSessionID
            statusMessage = shown ? "仅当前帧预览 · 未写入矢量草稿" : "无法验证当前矢量目标"
            return BridgeEditResult(applied: false, reason: statusMessage, previewOnly: shown, decision: decision)
        }
        guard let bridge = frameSource else { return await preview() }
        // If this path is driven by a real path-morph keyframe track (SMIL <animate attributeName="d"> or JS d track),
        // write the edited geometry to the active/current keyframe instead of silently mutating the static base `d`.
        let dTrack = vectorBinding?.track
        if dTrack == nil, !tracks(for: layer, key: "d").isEmpty { return await preview() }
        if let dTrack {
            let matchedKf = dTrack.stop(at: currentTime)
            let targetTime = matchedKf?.time.seconds ?? currentTime
            let kfRes = await editAnimationKeyframe(
                action: matchedKf != nil ? "update" : "upsert",
                layerId: layer.id,
                propertyKey: "d",
                mechanism: dTrack.mechanism,
                time: targetTime,
                value: newPath,
                valueType: "path",
                keyframeId: matchedKf?.id,
                confirmShared: scope.map { $0 == .global },
                expectedTrack: dTrack
            )
            if kfRes.applied {
                guard session == vectorSessionID else { return kfRes.receipt }
                if !autoUpdate, let token = layer.runtimeToken { await onStageClearPathPreview?(token) }
                vectorOriginalPath = newPath
                vectorPathSourceTag = "path"
                if let refreshed = tracks(for: layer, key: "d").first(where: { $0.id == dTrack.id }) {
                    updateMorphSessionBanner(for: refreshed, at: targetTime)
                }
                statusMessage = "已写回路径形变关键帧 (\(layer.id) @ \(String(format: "%.2fs", targetTime)))"
                MotifHaptics.snap()
                return kfRes.receipt
            } else {
                let reason = kfRes.reason ?? "路径形变关键帧写回失败"
                statusMessage = reason
                return kfRes.receipt
            }
        }
        let shouldConvert = vectorPathSourceTag != "path"
        do {
            let res = try await editorActions.perform(self, on: bridge) {
                try await bridge.replaceVectorPath(
                    objectId: layer.id, pathD: newPath, convertToPath: shouldConvert,
                    mapping: layer.mapping, scope: scope, pathBasis: vectorOriginalPath
                )
            }
            guard self.bridge === bridge else { return nil }

            guard vectorSessionID == session else { return res }
            if res.needsScopeConfirmation == true {
                if scope == nil {
                    requestScope(for: res, layer: layer, action: .path(session: session, base: base, proposed: path,
                                                                       subpath: selectedSubpathIndex, anchor: selectedAnchorIndex ?? 0))
                }
                return res
            }
            if res.applied {
                if !autoUpdate, let token = layer.runtimeToken { await onStageClearPathPreview?(token) }
                vectorOriginalPath = newPath
                vectorPathSourceTag = "path"
                statusMessage = "已写回矢量路径 (\(layer.id))"
                MotifHaptics.snap()
            } else {
                if res.previewOnly == true { return await preview(res.decision) }
                statusMessage = res.reason ?? "矢量修改未生效"
            }
            return res
        } catch {
            errorBanner = error.localizedDescription
            return nil
        }
    }

    @discardableResult
    public func moveVectorAnchor(index: Int, dx: Double, dy: Double) async -> BridgeEditResult? {
        return await moveVectorAnchor(subpath: selectedSubpathIndex, anchor: index, stageDx: dx, stageDy: dy, alreadyLocal: true)
    }

    @discardableResult
    public func moveVectorAnchor(subpath: Int, anchor: Int, stageDx: Double, stageDy: Double, alreadyLocal: Bool = false, scope: EditScopeChoice? = nil) async -> BridgeEditResult? {
        let move = VectorEditIntent.Action.move(delta: .init(x: stageDx, y: stageDy), local: alreadyLocal)
        return await applyVectorIntent(.init(action: move, subpath: subpath, anchor: anchor), scope: scope)
    }

    @discardableResult
    public func moveVectorHandle(subpath: Int, anchor: Int, isOutgoing: Bool, stagePoint: VectorPoint2D,
                                 breakSymmetry: Bool = false, alreadyLocal: Bool = false,
                                 scope: EditScopeChoice? = nil) async -> BridgeEditResult? {
        let handle = VectorEditIntent.Action.handle(outgoing: isOutgoing, point: stagePoint,
                                                    breakSymmetry: breakSymmetry, local: alreadyLocal)
        return await applyVectorIntent(.init(action: handle, subpath: subpath, anchor: anchor), scope: scope)
    }

    @discardableResult
    public func performPathOperation(
        _ op: VectorPathOperation, subpath: Int? = nil, anchor: Int? = nil, segmentIndex: Int? = nil,
        t: Double = 0.5, secondSubpath: Int? = nil, kind: VectorAnchorKind? = nil, scope: EditScopeChoice? = nil
    ) async -> BridgeEditResult? {
        if activeVectorPath == nil { await enterVectorEditMode(for: selectedLayer) }
        let operation = VectorEditIntent.Action.path(op, segment: segmentIndex, t: t, second: secondSubpath, kind: kind)
        let intent = VectorEditIntent(action: operation, subpath: subpath ?? selectedSubpathIndex,
                                      anchor: anchor ?? selectedAnchorIndex ?? 0)
        return await applyVectorIntent(intent, scope: scope)
    }

    private func applyVectorIntent(_ intent: VectorEditIntent, scope: EditScopeChoice?) async -> BridgeEditResult? {
        guard let current = activeVectorPath, let proposal = intent.resolve(current, matrix: vectorPathWorldMatrix) else {
            return BridgeEditResult(applied: false, reason: "路径、锚点或控制柄无效，或操作没有改变几何")
        }
        return await applyVectorChange(proposal.path, subpath: proposal.subpath, anchor: proposal.anchor, scope: scope)
    }

    @discardableResult
    func applyVectorChange(_ updated: VectorPath, subpath: Int, anchor: Int,
                           scope: EditScopeChoice?, dragBase: VectorPath? = nil) async -> BridgeEditResult? {
        guard let session = vectorSessionID, let current = dragBase ?? activeVectorPath, current != updated,
              dragBase == nil || activeVectorPath == updated,
              updated.subpaths.indices.contains(subpath) else {
            return BridgeEditResult(applied: false, reason: "路径目标已变化或操作没有改变几何")
        }
        let previous = (selectedSubpathIndex, selectedAnchorIndex)
        activeVectorPath = updated
        selectedSubpathIndex = subpath
        let count = updated.subpaths[subpath].anchors.count
        selectedAnchorIndex = count == 0 ? nil : min(max(0, anchor), count - 1)
        let res = await commitActiveVectorPath(from: current, scope: scope)
        // A proposed shared change belongs to the prompt, never to the next gesture.
        if session == vectorSessionID, activeVectorPath == updated, !isPreviewMock, res?.applied != true,
           res?.previewOnly != true || res?.needsScopeConfirmation == true {
            activeVectorPath = current
            (selectedSubpathIndex, selectedAnchorIndex) = previous
            if dragBase != nil, let token = vectorBinding?.token {
                if current.sourcePathData == vectorOriginalPath { await onStageClearPathPreview?(token) }
                else { previewActiveVectorPath() }
            }
        }
        return res
    }

    func acceptCreatedLayer(_ result: BridgeEditResult, after previous: Int, message: String, expand: Bool = false) async {
        let project = projectLoadID
        let time = currentTime
        guard autoUpdate else {
            statusMessage = message + " · 草稿待刷新"
            return
        }
        let reloaded = await waitForStageReload(previousGeneration: previous, timeoutSeconds: 4)
        guard projectLoadID == project else { return }
        guard reloaded, !isPlaying, currentTime == time, let id = result.layerId,
              let live = findLayer(id: id, in: layers), live.domId == id else {
            statusMessage = message + " · 已验证草稿，舞台绑定尚未完成"
            return
        }
        if expand { expandedLayerIds.insert(live.id) }
        selectLayer(live.id, jumpToSource: false)
        statusMessage = message
        MotifHaptics.snap()
    }

    @discardableResult
    public func createVectorShape(
        kind: DrawingToolKind,
        rect: LayerRect? = nil,
        points: [VectorPoint2D]? = nil,
        pathD: String? = nil,
        cornerRadius: Double? = nil,
        sides: Int? = nil,
        starPoints: Int? = nil,
        starInnerRatio: Double? = nil,
        text: String? = nil,
        label: String? = nil,
        appearance: VectorAppearance? = nil,
        parentId: String? = nil
    ) async -> BridgeLayerOpResult? {
        let style = appearance ?? (kind == .line || kind == .pencil ? .defaultStroke : activeAppearance)
        guard let target = insertionTarget(parentId: parentId) else {
            return BridgeEditResult(applied: false, reason: "当前父层未就绪、已锁定或坐标不可逆")
        }
        let box = rect ?? stageViewBox.insertionRect()
        guard [box.x, box.y, box.width, box.height].allSatisfy(\.isFinite),
              ![.rectangle, .ellipse, .polygon, .star].contains(kind) || (box.width > 0 && box.height > 0) else {
            return BridgeEditResult(applied: false, reason: "图形需要有效的坐标和尺寸")
        }
        var attrs = [String: String]()
        if target.local != .identity { attrs["transform"] = SVGImportEngine.matrixString(target.local) }
        if let fill = style.fill, !fill.isEmpty { attrs["fill"] = fill }
        if let stroke = style.stroke, !stroke.isEmpty { attrs["stroke"] = stroke }
        if let sw = style.strokeWidth { attrs["stroke-width"] = Self.formatSVGNumber(sw) }
        if let fo = style.fillOpacity { attrs["fill-opacity"] = Self.formatSVGNumber(fo) }
        if let so = style.strokeOpacity { attrs["stroke-opacity"] = Self.formatSVGNumber(so) }
        if let lc = style.strokeLineCap { attrs["stroke-linecap"] = lc }
        if let lj = style.strokeLineJoin { attrs["stroke-linejoin"] = lj }
        if let da = style.strokeDashArray, !da.isEmpty { attrs["stroke-dasharray"] = da }
        if let fr = style.fillRule { attrs["fill-rule"] = fr }
        if let op = style.opacity { attrs["opacity"] = Self.formatSVGNumber(op) }

        let tag: String
        let prefix: String
        let defaultLabel: String
        var textBody: String? = nil

        switch kind {
        case .rectangle:
            let cr = cornerRadius ?? shapeCornerRadius
            let vp = VectorPathEngine.makeRectangle(x: box.x, y: box.y, width: box.width, height: box.height, cornerRadius: cr)
            tag = "path"
            attrs["d"] = vp.toSVGPathData(precision: 2)
            prefix = "rect"
            defaultLabel = cr > 0 ? "圆角矩形" : "矩形"
        case .ellipse:
            let vp = VectorPathEngine.makeEllipse(cx: box.x + box.width / 2, cy: box.y + box.height / 2, rx: box.width / 2, ry: box.height / 2)
            tag = "path"
            attrs["d"] = vp.toSVGPathData(precision: 2)
            prefix = "ellipse"
            defaultLabel = "椭圆"
        case .line:
            let p0 = points?.first ?? VectorPoint2D(x: box.x, y: box.y)
            let p1 = points?.last ?? VectorPoint2D(x: box.x + box.width, y: box.y + box.height)
            let vp = VectorPathEngine.makeLine(from: p0, to: p1)
            tag = "path"
            attrs["d"] = vp.toSVGPathData(precision: 2)
            attrs["fill"] = "none"
            if attrs["stroke"] == nil || attrs["stroke"] == "none" { attrs["stroke"] = "#4E3DC8" }
            if attrs["stroke-width"] == nil { attrs["stroke-width"] = "3" }
            prefix = "line"
            defaultLabel = "直线"
        case .polygon:
            let r = min(box.width, box.height) / 2
            let vp = VectorPathEngine.makePolygon(cx: box.x + box.width / 2, cy: box.y + box.height / 2, radius: r, sides: sides ?? polygonSides)
            tag = "path"
            attrs["d"] = vp.toSVGPathData(precision: 2)
            prefix = "polygon"
            defaultLabel = "\(sides ?? polygonSides) 边形"
        case .star:
            let outerR = min(box.width, box.height) / 2
            let ratio = min(0.92, max(0.15, starInnerRatio ?? self.starInnerRatio))
            let vp = VectorPathEngine.makeStar(cx: box.x + box.width / 2, cy: box.y + box.height / 2, outerRadius: outerR, innerRadius: outerR * ratio, points: starPoints ?? self.starPoints)
            tag = "path"
            attrs["d"] = vp.toSVGPathData(precision: 2)
            prefix = "star"
            defaultLabel = "\(starPoints ?? self.starPoints) 角星"
        case .pencil:
            let pts = points ?? []
            let vp = VectorPathEngine.makeFreehandPath(points: pts, tolerance: 2.5, smooth: true)
            let d = pathD ?? vp.toSVGPathData(precision: 2)
            guard !d.isEmpty else { return nil }
            tag = "path"
            attrs["d"] = d
            attrs["fill"] = style.fill ?? "none"
            if attrs["stroke"] == nil || attrs["stroke"] == "none" { attrs["stroke"] = "#4E3DC8" }
            if attrs["stroke-width"] == nil { attrs["stroke-width"] = "3" }
            prefix = "stroke"
            defaultLabel = "自由路径"
        case .pen:
            guard let d = pathD, !d.isEmpty else { return nil }
            tag = "path"
            attrs["d"] = d
            prefix = "path"
            defaultLabel = "钢笔路径"
        case .text:
            tag = "text"
            attrs["x"] = Self.formatSVGNumber(box.x)
            let size = min(42, stageViewBox.h * 0.1, stageViewBox.w / Double(max(1, (text ?? "Motif Text").count)) * 0.6)
            attrs["y"] = Self.formatSVGNumber(box.y + size)
            attrs["font-size"] = Self.formatSVGNumber(size)
            attrs["font-weight"] = "600"
            attrs["font-family"] = "SF Pro Display, -apple-system, sans-serif"
            attrs["fill"] = style.fill ?? "#262140"
            attrs.removeValue(forKey: "stroke")
            attrs.removeValue(forKey: "stroke-width")
            textBody = (text?.isEmpty == false ? text : nil) ?? "Motif Text"
            prefix = "text"
            defaultLabel = textBody ?? "文字"
        case .select, .directSelect:
            guard let d = pathD, !d.isEmpty else { return nil }
            tag = "path"
            attrs["d"] = d
            prefix = "path"
            defaultLabel = "矢量路径"
        }

        let newId = nextUniqueLayerId(prefix: prefix)
        let finalLabel = label ?? defaultLabel
        if isPreviewMock {
            let newLayer = MotifLayer(
                id: newId,
                permanentId: "sha256:mock-\(newId)",
                hierarchyAddress: "01-\(String(format: "%02d", layers.count + 1))",
                domId: newId,
                label: finalLabel,
                kind: .standalone,
                stability: .explicit,
                rect: box,
                visible: true,
                locked: false,
                mapping: SourceMapping(status: .exact, precision: .exact, fallbackLabel: "精确映射", locatable: true),
                semanticRole: .independent,
                tag: tag,
                selfVisible: true,
                selfLocked: false,
                svgAttrs: attrs
            )
            layers.append(newLayer)
            selectLayer(newId)
            draft.dirty = true
            draft.canUndo = true
            statusMessage = "已创建矢量图层 \(finalLabel)"
            return nil
        }

        guard let bridge else { return nil }
        do {
            let prevGen = stageReadyGeneration
            let res = try await editorActions.perform(self, on: bridge) {
                try await bridge.createVectorShape(
                    file: nil,
                    parentId: target.parent?.id,
                    layerId: newId,
                    label: finalLabel,
                    tag: tag,
                    attributes: attrs,
                    textContent: textBody,
                    sourceOrigin: sourceOrigin(for: target.parent?.id)
                )
            }
            guard self.bridge === bridge else { return nil }
            if res.applied {
                await acceptCreatedLayer(res, after: prevGen, message: "已创建矢量图形 \(finalLabel)")
            } else {
                statusMessage = res.reason ?? "无法写入矢量图形"
            }
            return res
        } catch {
            errorBanner = error.localizedDescription
            return nil
        }
    }

    @discardableResult
    public func commitPenSession(close: Bool) async -> BridgeLayerOpResult? {
        guard penScope == drawingScope, !isPlaying, unfinishedPress == nil, penCommit == nil else { return nil }
        let request = UUID()
        penCommit = request
        defer { if penCommit == request { penCommit = nil } }
        var candidate = penSession
        let path = close ? candidate.closeAndFinish() : candidate.finishOpen()
        guard let path else { return nil }
        let d = path.sourcePathData
        guard !d.isEmpty else { return nil }
        var style = activeAppearance
        if !close && (style.stroke == nil || style.stroke == "none") {
            style.stroke = "#4E3DC8"
            style.strokeWidth = style.strokeWidth ?? 3
        }
        if !close { style.fill = "none" }
        let res = await createVectorShape(kind: .pen, pathD: d, label: close ? "闭合路径" : "开放路径", appearance: style)
        if res?.applied == true, penCommit == request {
            let sameScene = penScopeIsCurrent
            cancelPenDraft()
            if sameScene, autoUpdate, selectedLayer?.id == res?.layerId {
                activeTool = .directSelect
                await enterVectorEditMode(for: selectedLayer)
            }
        }
        return res
    }

    @discardableResult
    public func setVectorAppearance(objectId: String, appearance: VectorAppearance, confirmShared: Bool? = nil, scope: EditScopeChoice? = nil) async -> BridgeLayerOpResult? {
        if isPreviewMock {
            activeAppearance = appearance
            draft.dirty = true
            draft.canUndo = true
            statusMessage = "已更新 \(objectId) 外观"
            return nil
        }
        guard let layer = findLayer(id: objectId, in: layers), layer.canOperate("fill"), hasCurrentRuntimeFrame else {
            return BridgeEditResult(applied: false, reason: "当前帧没有可操作的矢量对象")
        }
        let values: [String: String] = [
            "fill": appearance.fill, "stroke": appearance.stroke,
            "stroke-width": appearance.strokeWidth.map { String($0) },
            "fill-opacity": appearance.fillOpacity.map { String($0) },
            "stroke-opacity": appearance.strokeOpacity.map { String($0) },
            "stroke-linecap": appearance.strokeLineCap, "stroke-linejoin": appearance.strokeLineJoin,
            "stroke-dasharray": appearance.strokeDashArray, "fill-rule": appearance.fillRule,
            "opacity": appearance.opacity.map { String($0) }
        ].compactMapValues { $0 }
        guard !values.isEmpty else { return BridgeEditResult(applied: false, reason: "未提供外观属性") }
        if values.count == 1, let item = values.first {
            let result = await changeProperty(layerId: layer.id, key: item.key, value: item.value,
                                              confirmShared: confirmShared, target: .requested(nil), scope: scope)
            return result
        }
        guard values.keys.allSatisfy({ tracks(for: layer, key: $0).isEmpty }) else {
            return BridgeEditResult(applied: false, reason: "请单独修改动画轨道属性，已保留其余外观")
        }
        let generation = frameGeneration
        if values["opacity"] != nil, !(await finishOpacityDrag(for: layer)) {
            return BridgeEditResult(applied: false, reason: "当前目标已失效")
        }
        func preview(_ decision: BridgeOperationOption? = nil) async -> BridgeEditResult {
            await previewProperties(values, on: layer, generation: generation, decision: decision)
        }
        guard let bridge = frameSource else { return await preview() }
        do {
            let res = try await editorActions.perform(self, on: bridge) {
                try await bridge.setVectorAppearance(objectId: layer.id, appearance: appearance, scope: scope)
            }
            guard self.bridge === bridge else { return BridgeEditResult(applied: false, reason: "工程已更换") }
            if res.needsScopeConfirmation == true {
                if confirmShared == nil { requestScope(for: res, layer: layer, action: .appearance(appearance)) }
                return res
            }
            if res.previewOnly == true { return await preview(res.decision) }
            handleLayerBridgeResult(res, successMessage: "已写回 \(objectId) 填充与描边")
            return res
        } catch {
            errorBanner = error.localizedDescription
            return nil
        }
    }

    @discardableResult
    public func performBooleanOperation(
        _ op: VectorBooleanOp,
        sourceIds: [String]? = nil,
        keepOriginals: Bool? = nil
    ) async -> BridgeLayerOpResult? {
        let generation = frameGeneration
        guard let operands = editorActions.resolve(sourceIds, in: self, key: "d") else { return nil }
        guard operands.count >= 2 else {
            statusMessage = "布尔运算需要至少选择 2 个矢量图层"
            return nil
        }

        let targets = operands.map(\.id)
        var worldPaths: [VectorPath] = []
        var insertionInverse = AffineMatrix2D.identity
        var inheritedAppearance = activeAppearance
        for (idx, id) in targets.enumerated() {
            let layer = findLayer(id: id, in: layers)
            let path: VectorPath?
            let worldMatrix: AffineMatrix2D?
            if isPreviewMock {
                let r = layer?.rect ?? LayerRect(x: 700 + Double(idx * 100), y: 400, width: 240, height: 240, pivotX: 820, pivotY: 520)
                path = VectorPathEngine.makeRectangle(x: r.x, y: r.y, width: r.width, height: r.height)
                worldMatrix = .identity
            } else if let snap = await onStageReadPath?(id, layer?.runtimeToken) {
                guard generation == frameGeneration, layer?.runtimeToken == operands[idx].runtimeToken,
                      snap.affineWorldMatrix != nil else {
                    statusMessage = "布尔目标或坐标系已变化，请重新选择"
                    return nil
                }
                if idx == targets.count - 1 {
                    guard let m = snap.parentMatrix, m.count == 6,
                          let inverse = AffineMatrix2D(a: m[0], b: m[1], c: m[2], d: m[3], tx: m[4], ty: m[5]).inverted() else {
                        statusMessage = "无法反算布尔结果的父级坐标系"
                        return nil
                    }
                    insertionInverse = inverse
                }
                if idx == 0 {
                    inheritedAppearance = VectorAppearance(
                        fill: snap.attrs["fill"] ?? activeAppearance.fill,
                        stroke: snap.attrs["stroke"] ?? activeAppearance.stroke,
                        strokeWidth: snap.attrs["stroke-width"].flatMap(Double.init) ?? activeAppearance.strokeWidth,
                        opacity: snap.attrs["opacity"].flatMap(Double.init) ?? activeAppearance.opacity
                    )
                }
                if snap.tag == "path", let d = snap.d, !d.isEmpty {
                    path = try? VectorPathEngine.parse(d)
                } else {
                    path = VectorPathEngine.fromSVGElement(tag: snap.tag, attrs: snap.attrs)
                }
                worldMatrix = snap.affineWorldMatrix
            } else {
                path = nil
                worldMatrix = nil
            }
            guard let localPath = path, !localPath.subpaths.isEmpty else {
                statusMessage = "图层 \(id) 不含可用于布尔运算的矢量几何"
                return nil
            }
            let transformed = worldMatrix.map { VectorPathEngine.transformed(localPath, by: $0) } ?? localPath
            worldPaths.append(transformed)
        }

        let worldResult = VectorBooleanEngine.perform(op, paths: worldPaths, flattenTolerance: 0.5)
        let resultPath = VectorPathEngine.transformed(worldResult, by: insertionInverse)
        let resultD = resultPath.toSVGPathData(precision: 4)
        guard !resultPath.subpaths.isEmpty, !resultD.isEmpty else {
            statusMessage = "布尔运算（\(op.displayName)）结果为空，未修改源码"
            return nil
        }

        let resultId = nextUniqueLayerId(prefix: "bool-\(op.rawValue)")
        let resultLabel = "布尔·\(op.displayName)"
        if isPreviewMock {
            draft.dirty = true
            draft.canUndo = true
            statusMessage = "已执行布尔运算 \(op.displayName)"
            return nil
        }
        guard let bridge else {
            statusMessage = "源码分析尚未就绪，无法执行布尔运算"
            return nil
        }
        do {
            let prevGen = stageReadyGeneration
            let res = try await editorActions.perform(self, on: bridge) {
                try await bridge.applyBooleanOp(
                    op: op,
                    sourceIds: targets,
                    resultId: resultId,
                    resultLabel: resultLabel,
                    resultPathD: resultD,
                    appearance: inheritedAppearance,
                    keepOriginals: keepOriginals ?? booleanKeepOriginals
                )
            }
            guard self.bridge === bridge else {
                return BridgeLayerOpResult(applied: false, reason: "工作区已更换，布尔运算结果已过期")
            }
            if res.applied {
                await acceptCreatedLayer(res, after: prevGen, message: "布尔运算 \(op.displayName) 完成")
            } else {
                statusMessage = res.reason ?? "布尔运算写回失败"
            }
            return res
        } catch {
            guard self.bridge === bridge else { return BridgeLayerOpResult(applied: false, reason: error.localizedDescription) }
            statusMessage = error.localizedDescription
            errorBanner = statusMessage
            return nil
        }
    }

    @discardableResult
    public func importSVGString(
        _ svgContent: String,
        name: String = "svg-import",
        parentId: String? = nil,
        fitToCanvas: Bool = true, sourceURL: URL? = nil
    ) async -> BridgeLayerOpResult? {
        do {
            guard let target = insertionTarget(parentId: parentId) else {
                return BridgeEditResult(applied: false, reason: "当前父层未就绪、已锁定或坐标不可逆")
            }
            let safePrefix = name.replacingOccurrences(of: "[^a-zA-Z0-9_-]", with: "-", options: .regularExpression)
            var resources: [String: Data] = [:]
            var relocated: [String: String] = [:]
            var unresolved: String?
            let documentDepth = ["html", "htm", "svg"].contains((entry as NSString).pathExtension.lowercased())
                ? max(0, entry.split(separator: "/").count - 1) : 0
            let prefix = documentDepth == 0 ? "./" : String(repeating: "../", count: documentDepth)
            let doc = try SVGImportEngine.parse(svgContent, idPrefix: safePrefix.isEmpty ? "svg" : safePrefix) { value in
                guard let sourceURL else { return value }
                if let resolved = relocated[value] { return resolved }
                guard let parts = URLComponents(string: value), !parts.path.isEmpty else { unresolved = value; return nil }
                let directory = sourceURL.deletingLastPathComponent()
                let target = directory.appendingPathComponent(parts.path).standardizedFileURL
                let suffix = String(value.drop(while: { $0 != "?" && $0 != "#" }))
                if let root = self.projectRoot, target.path.hasPrefix(root.path + "/") {
                    let relative = String(target.path.dropFirst(root.path.count + 1))
                    if let (file, _) = ProjectWorkspace.openFile(relative, in: root) {
                        try? file.close()
                        return prefix + (relative.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? relative) + suffix
                    }
                }
                let ext = target.pathExtension.lowercased()
                guard ["png", "jpeg", "jpg", "webp", "gif"].contains(ext),
                      let (file, _) = ProjectWorkspace.openFile(parts.path, in: directory) else {
                    unresolved = value
                    return nil
                }
                defer { try? file.close() }
                guard let bytes = try? file.readToEnd(), NSImage(data: bytes) != nil else {
                    unresolved = value
                    return nil
                }
                let path = "assets/svg-\(UUID().uuidString).\(ext)"
                resources[path] = bytes
                relocated[value] = prefix + path + suffix
                return relocated[value]
            }
            if let unresolved {
                errorBanner = "无法安全导入 SVG 引用的资源 \(unresolved)，未修改工程"
                return nil
            }
            let groupId = nextUniqueLayerId(prefix: safePrefix.isEmpty ? "svg-import" : safePrefix)
            let generated = SVGImportEngine.generateSourceMarkup(
                document: doc,
                groupId: groupId,
                label: name,
                existingIds: allLayerIds(),
                fitToCanvas: fitToCanvas ? (width: stageViewBox.w, height: stageViewBox.h) : nil,
                canvasToParent: target.local.multiplied(by: .translation(dx: stageViewBox.x, dy: stageViewBox.y))
            )
            if isPreviewMock {
                draft.dirty = true
                draft.canUndo = true
                statusMessage = "已导入 SVG：\(name)（\(generated.layerCount) 层）"
                return nil
            }
            guard let bridge else { return nil }
            let prevGen = stageReadyGeneration
            let res = try await editorActions.perform(self, on: bridge) {
                try await bridge.importSVGMarkup(
                    file: nil,
                    parentId: target.parent?.id,
                    groupId: generated.groupId,
                    label: name,
                    markup: generated.markup,
                    defsMarkup: generated.defsMarkup,
                    createdLayerIds: generated.createdLayerIds, resources: resources,
                    sourceOrigin: sourceOrigin(for: target.parent?.id)
                )
            }
            guard self.bridge === bridge else { return nil }
            if res.applied {
                await acceptCreatedLayer(res, after: prevGen,
                    message: "已导入 SVG 编组 \(generated.groupId)（保留 \(generated.layerCount) 子图层）", expand: true)
            } else {
                statusMessage = res.reason ?? "SVG 导入失败"
            }
            return res
        } catch {
            errorBanner = "SVG 解析失败：\(error.localizedDescription)"
            return nil
        }
    }

    public func importSVGFilePanel() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.svg]
        panel.prompt = "导入 SVG"
        panel.message = "选择 SVG 矢量文件导入到当前动画画布（保留完整图层编组结构）"
        if panel.runModal() == .OK, let url = panel.url {
            if let text = try? String(contentsOf: url, encoding: .utf8) {
                let name = url.deletingPathExtension().lastPathComponent
                Task { _ = await importSVGString(text, name: name, sourceURL: url) }
            }
        }
    }

    private static func formatSVGNumber(_ value: Double) -> String {
        if !value.isFinite { return "0" }
        let rounded = (value * 1000).rounded() / 1000
        if rounded == 0 { return "0" }
        if rounded.rounded() == rounded { return String(Int(rounded)) }
        return String(rounded)
    }

    func requestScope(for result: BridgeEditResult, layer: MotifLayer, action: PendingScopePrompt.Action) {
        guard let info = result.scopeInfo, let token = layer.runtimeToken,
              hasCurrentRuntimeFrame, result.decision?.version == draft.version else { return }
        pendingScopePrompt = PendingScopePrompt(
            objectId: layer.id, permanentId: layer.permanentId, runtimeToken: token,
            generation: frameGeneration, scopeInfo: info, action: action, version: draft.version
        )
    }

    public func confirmPendingScope(_ choice: EditScopeChoice) async {
        guard let prompt = pendingScopePrompt else { return }
        pendingScopePrompt = nil
        guard draft.version == prompt.version, frameGeneration == prompt.generation, let live = findLayer(id: prompt.objectId, in: layers),
              live.permanentId == prompt.permanentId, live.runtimeToken == prompt.runtimeToken else {
            statusMessage = "确认期间目标已变化，请重新选择"
            return
        }
        switch prompt.action {
        case .transform(let delta):
            await commitTransform(objectId: live.id, delta: delta, scope: choice)
        case .property(let key, let value):
            _ = await changeProperty(layerId: live.id, key: key, value: value, confirmShared: true, target: .requested(nil), scope: choice)
        case .compositing(let edit):
            _ = await changeCompositing(layerId: live.id, edit: edit, confirmShared: true, target: .requested(nil), scope: choice)
        case .appearance(let style):
            _ = await setVectorAppearance(objectId: live.id, appearance: style, confirmShared: true, scope: choice)
        case .path(let session, let base, let proposed, let subpath, let anchor):
            guard session == vectorSessionID, live.id == selectedLayerId, activeVectorPath == base else {
                statusMessage = "路径已经变化，请重新确认"
                return
            }
            await applyVectorChange(proposed, subpath: subpath, anchor: anchor, scope: choice)
        }
    }

    // MARK: - Source Editing, Literals, Undo/Redo, Diff, Save

    public func editorText(for file: String) -> String {
        draft.pendingText(for: file) ?? files[file] ?? ""
    }

    private func discardEditorInput(_ file: String) {
        draft.dropInput(for: file)
        errorBanner = nil
        if files[file] == nil {
            openTabs.removeAll { $0 == file }
            if activeTab == file { activeTab = openTabs.last ?? entry }
        }
    }

    // NSTextView must publish the last keystroke synchronously. The stage continues to
    // render only revisions accepted by the transaction manager.
    public func enqueueSourceText(file: String, newText: String, basedOn displayed: String? = nil) {
        guard files[file] != nil || displayed != nil,
              !editorText(for: file).utf8.elementsEqual(newText.utf8) else { return }
        if isPreviewMock {
            draft.files[file] = newText
            draft.dirty = true
            draft.dirtyFiles.insert(file)
            draft.canUndo = true
            return
        }
        if draft.rejectedInput == file {
            draft.rejectedInput = nil
            errorBanner = nil
        }
        draft.stageText(newText, for: file, basedOn: displayed ?? editorText(for: file))
        if files[file] == nil { openFileTab(file) }
        startSourceWriter()
    }

    func startSourceWriter() {
        guard !editorActions.busy, sourceWriter == nil, !draft.textQueue.isEmpty, draft.rejectedInput == nil, let client = bridge else { return }
        sourceWriter = Task { @MainActor [weak self] in
            guard let self, self.bridge === client else { return }
            defer { if self.bridge === client { sourceWriter = nil } }
            var changed = false
            while !Task.isCancelled, let input = draft.textQueue.first {
                if draft.files[input.file]?.utf8.elementsEqual(input.text.utf8) == true {
                    draft.textQueue.removeFirst()
                    statusMessage = "已恢复 \(input.file) 的当前内容"
                    continue
                }
                guard draft.files[input.file]?.utf8.elementsEqual(input.base.utf8) == true else {
                    draft.rejectedInput = input.file
                    statusMessage = "底稿已变更，未接受 \(input.file) 的输入"
                    errorBanner = "\(statusMessage)。请先复制需要保留的内容，再撤销输入以查看最新源码。"
                    break
                }
                do {
                    let version = draft.revision
                    _ = try await editorActions.perform(self, on: client, input: (input.file, input.text)) {
                        try await client.setFile(file: input.file, text: input.text, expectedRevision: version, expectedText: input.base)
                    }
                    changed = true
                    statusMessage = "已更新 \(input.file) 的草稿"
                } catch {
                    guard self.bridge === client else { return }
                    // Validation can fail after a newer text event has arrived.
                    // Always try the newer input against the last accepted bytes.
                    guard draft.textQueue.first?.file == input.file,
                          draft.textQueue.first?.text.utf8.elementsEqual(input.text.utf8) == true else { continue }
                    draft.rejectedInput = input.file
                    statusMessage = "未接受 \(input.file) 的输入，保留上一版预览"
                    errorBanner = "\(statusMessage)。\(error.localizedDescription)"
                    break
                }
            }
            if changed && autoUpdate && sourceSyntaxError == nil { stageVersion += 1 }
        }
    }

    @discardableResult
    public func flushSourceText() async -> Bool {
        let owner = projectLoadID
        startSourceWriter()
        while let writer = sourceWriter {
            await writer.value
            guard projectLoadID == owner else { return false }
        }
        if !draft.textQueue.isEmpty && bridge == nil { errorBanner = "源码工作区尚未就绪，输入仍保留在编辑器中" }
        return draft.textQueue.isEmpty && !editorActions.busy
    }

    public func editLiteral(_ prop: EditableLiteralProperty, newRawValue: String, scope: EditScopeChoice = .local) async {
        guard prop.editable, await flushSourceText() else { return }
        if isPreviewMock {
            if let idx = literals.firstIndex(where: { $0.id == prop.id }) {
                literals[idx].value = newRawValue.trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
                literals[idx].raw = newRawValue
            }
            draft.dirty = true
            draft.canUndo = true
            return
        }
        guard let bridge else { return }
        do {
            let res = try await editorActions.perform(self, on: bridge) {
                try await bridge.applyLiteral(
                    file: prop.file,
                    start: prop.start,
                    end: prop.end,
                    replacement: newRawValue,
                    expected: prop.raw,
                    scope: scope,
                    label: "Edit \(prop.name)"
                )
            }
            guard self.bridge === bridge else { return }
            if res.applied {
                errorBanner = nil
            } else {
                errorBanner = res.reason
            }
        } catch {
            errorBanner = error.localizedDescription
        }
    }

    public struct HistoryOutcome: Sendable {
        public let applied: Bool
        public let discardedInput: Bool
        public let reason: String?

        init(applied: Bool = false, discardedInput: Bool = false, reason: String? = nil) {
            self.applied = applied
            self.discardedInput = discardedInput
            self.reason = reason
        }
    }

    @discardableResult public func undo() async -> HistoryOutcome { await applyHistory(redo: false) }
    @discardableResult public func redo() async -> HistoryOutcome { await applyHistory(redo: true) }

    private func applyHistory(redo: Bool) async -> HistoryOutcome {
        let owner = projectLoadID
        guard await flushSourceText() else {
            guard owner == projectLoadID, !editorActions.busy, !redo, let file = draft.rejectedInput else {
                return HistoryOutcome(reason: errorBanner ?? "当前输入尚未处理")
            }
            discardEditorInput(file)
            statusMessage = "已放弃未通过验证的输入"
            startSourceWriter()
            return HistoryOutcome(discardedInput: true)
        }
        let message = redo ? "已重做" : "已撤销"
        if isPreviewMock {
            draft.canRedo = !redo
            statusMessage = message
            return HistoryOutcome(applied: true)
        }
        guard let bridge else { return HistoryOutcome(reason: "当前工作区不可编辑") }
        do {
            let result = try await editorActions.perform(self, on: bridge) {
                if redo { return try await bridge.redo() }
                return try await bridge.undo()
            }
            guard result.applied, self.bridge === bridge else {
                return HistoryOutcome(reason: result.reason ?? (redo ? "没有可以重做的操作" : "没有可以撤销的操作"))
            }
            applyAssetHistory(result, redo: redo)
            statusMessage = message
            return HistoryOutcome(applied: true)
        } catch {
            errorBanner = error.localizedDescription
            return HistoryOutcome(reason: error.localizedDescription)
        }
    }

    var audioSelection: AudioSelection {
        let path = stagedAudioPath ?? audioURL.flatMap { url in
            assetFiles.first { projectRoot?.appendingPathComponent($0).path == url.path }
        }
        return AudioSelection(path: path, offset: audioTrack.offsetTicks, start: audioTrack.inTick,
                              end: audioTrack.outTick, muted: isAudioMuted)
    }

    private func applyAssetHistory(_ result: BridgeUndoRedoResult, redo: Bool) {
        let prior = result.audioAssetPath == nil ? nil : audioSelection
        guard let imported = result.audioAssetPath, let root = projectRoot,
              let selection = redo ? draft.nextAudio[imported] : draft.priorAudio[imported] else { return }
        if redo { draft.priorAudio[imported] = prior }
        else { draft.nextAudio[imported] = prior }
        isAudioMuted = selection.muted
        stagedAudio = nil
        audioTrack = AudioTrackState()
        audioTrack.offsetTicks = selection.offset
        audioTrack.muted = selection.muted
        do {
            if let path = selection.path, let data = memoryBinaryAssets[path] {
                installAudio(try StagedAudio(path: path, data: data))
            } else {
                loadProjectAudio(rootURL: root, assets: selection.path.map { [$0] } ?? [])
            }
        } catch {
            errorBanner = error.localizedDescription
            recordDiagnostic(level: "error", source: "audio", message: error.localizedDescription)
        }
        audioTrack.inTick = selection.start
        audioTrack.outTick = selection.end
        refreshExportPreflight()
    }

    func installAudio(_ prepared: StagedAudio) {
        stagedAudio = prepared
        configureAudioPlayer(prepared.player, from: prepared.url, fileName: prepared.url.lastPathComponent)
    }

    public func loadDiffs() async {
        guard await flushSourceText() else { return }
        #if DEBUG
        if isPreviewMock {
            diffItems = MotifMockData.sampleDiffs
            showDiffSheet = true
            return
        }
        #endif
        guard let bridge else { return }
        do {
            let res = try await bridge.diff()
            guard self.bridge === bridge else { return }
            diffItems = res.files
            showDiffSheet = true
        } catch {
            guard self.bridge === bridge else { return }
            errorBanner = error.localizedDescription
        }
    }

    @discardableResult
    public func saveProject() async -> Bool {
        let owner = projectLoadID
        guard await flushSourceText() else {
            if owner == projectLoadID, let file = draft.rejectedInput {
                statusMessage = "未接受 \(file) 的输入，无法保存"
            }
            return false
        }
        if isPreviewMock {
            draft.dirty = false
            draft.dirtyFiles = []
            statusMessage = "已保存（预览模拟）"
            MotifHaptics.generic()
            return true
        }
        guard let bridge, editorActions.begin() else { return false }
        defer { editorActions.end(self) }
        do {
            let candidate = try await bridge.prepareSave()
            guard self.bridge === bridge else { return false }
            // A clean prepare may publish changed disk files. Adopt them before
            // handling later input, even if this particular save cannot proceed.
            if draft.version != candidate.version {
                _ = try await installDiskProjection(from: bridge)
                guard draft.version == candidate.version else {
                    statusMessage = "保存期间磁盘内容再次更新，请重新保存"
                    return false
                }
            }
            let inputVersion = draft.version
            let root = URL(fileURLWithPath: candidate.root, isDirectory: true)
            let localTime = currentTime
            let checkpoints = [localTime] + candidate.checkpoints
            var acceptedDuration = draft.measuredDuration
            var requests = draft.validatedRequests
            if candidate.requiresValidation {
                (acceptedDuration, requests) = try await OffscreenWKRenderer.validate(
                    projectRoot: root, files: candidate.files, binaryAssets: candidate.pendingAssets,
                    resourceStamps: candidate.resourceStamps, entry: candidate.entry, times: checkpoints, viewport: documentViewport
                )
            }
            guard self.bridge === bridge, draft.textQueue.isEmpty, draft.version == inputVersion else {
                statusMessage = "保存期间有新的输入，请重新保存"
                return false
            }
            let res = try await bridge.save(candidate)
            guard self.bridge === bridge else { return false }
            guard draft.version == inputVersion else {
                statusMessage = "保存期间有更新的草稿，请重新保存"
                return false
            }
            guard let snapshot = res.snapshot, snapshot.revision == res.revision else { throw SourceBridgeError.invalidResponse }
            adoptWorkspace(snapshot, model: res.model, graph: res.sourceGraph, issue: res.error)
            if let acceptedDuration { acceptDuration(acceptedDuration) }
            draft.validatedRequests = requests
            if !res.dirty {
                self.errorBanner = nil
                if let path = stagedAudioPath {
                    let url = root.appendingPathComponent(path)
                    stagedAudio = nil
                    audioURL = url
                    audioTrack.urlPath = url.path
                }
                draft.metadataPending = true
                do {
                    var store = motifStore ?? MotifStore(projectRoot: root)
                    var snap = store.data
                    try snap.setIdentityRegistry(layerEngine.identityRegistry)
                    snap.state["libraryHidden"] = library.hidden.isEmpty ? nil : .array(library.hidden.sorted().map(MotifJSONValue.string))
                    snap.state["sourceAnchors"] = .object(snapshot.originAliases.mapValues { .string($0) })
                    var audioMeta: [String: MotifJSONValue] = [
                        "offsetSeconds": .number(audioTrack.offsetTicks.seconds),
                        "muted": .bool(isAudioMuted),
                        "inSeconds": .number(audioTrack.inTick.seconds),
                        "outSeconds": .number(audioTrack.outTick.seconds)
                    ]
                    if let fileName = audioURL?.lastPathComponent ?? audioTrack.fileName {
                        audioMeta["fileName"] = .string(fileName)
                    }
                    let selection = audioSelection
                    audioMeta["assetPath"] = selection.path.map(MotifJSONValue.string) ?? .null
                    snap.state["audio"] = .object(audioMeta)
                    try store.savePersistent(snap)
                    self.motifStore = store
                    draft.savedAudio = selection
                    draft.metadataPending = false
                } catch {
                    let message = "作品源码已保存，身份和音频元数据写入失败，请重试保存。\(error.localizedDescription)"
                    errorBanner = message
                    statusMessage = message
                    recordDiagnostic(level: "warn", source: "save", message: message)
                    return false
                }
                if snapshot.version != inputVersion && !draft.needsReload && !isPlaying {
                    await refreshRuntimeLayers()
                    guard self.bridge === bridge, draft.version == snapshot.version else { return false }
                }
                guard !dirty else { statusMessage = "仍有新的输入待保存"; return false }
                statusMessage = "已原子保存 \(res.files.count) 个文件"
                recordDiagnostic(level: "info", source: "save", message: "原子保存 \(res.files.count) 个文件")
                MotifHaptics.generic()
                return true
            }
            return false
        } catch {
            guard self.bridge === bridge else { return false }
            // A reload can also have published files that fail to parse. Never
            // leave the client sending the old epoch after a failed save.
            if !draft.dirty { _ = try? await installDiskProjection(from: bridge) }
            guard self.bridge === bridge else { return false }
            statusMessage = "保存失败，已保留当前编辑"
            errorBanner = error.localizedDescription
            recordDiagnostic(level: "error", source: "save", message: "保存失败：\(error.localizedDescription)")
            return false
        }
    }

    private func installDiskProjection(from client: SourceBridgeClient) async throws -> BridgeScanResult {
        let scan = try await client.scanExternalChanges()
        guard bridge === client, let snapshot = scan.snapshot else { throw SourceBridgeError.invalidResponse }
        adoptWorkspace(snapshot, model: scan.model, graph: scan.sourceGraph, issue: scan.error)
        return scan
    }

    public func scanExternalChanges() async -> BridgeScanResult? {
        guard !isPreviewMock, let bridge else { return nil }
        do {
            guard draft.textQueue.isEmpty, editorActions.begin() else { return nil }
            defer { editorActions.end(self) }
            let scan = try await installDiskProjection(from: bridge)
            if !scan.conflicts.isEmpty {
                recordDiagnostic(level: "warn", source: "scan", message: "检测到 \(scan.conflicts.count) 项外部磁盘变更冲突")
            }
            return scan
        } catch {
            recordDiagnostic(level: "error", source: "scan", message: error.localizedDescription)
            return nil
        }
    }

    public func inspectRuntimeNodes(layerIds: [String]?) async -> RuntimeDOMInspectionReport? {
        guard !isPreviewMock, hasCurrentRuntimeFrame, let fn = onStageInspectRuntimeNodes else { return nil }
        let generation = frameGeneration
        var requests: [RuntimeDOMInspectRequest] = []
        func collect(_ layer: MotifLayer, includeChildren: Bool) {
            let collection = layer.kind == .dynamic && layer.runtimeToken == nil
            if !collection {
                requests.append(RuntimeDOMInspectRequest(id: layer.id, runtimeToken: layer.runtimeToken))
            }
            if collection || includeChildren {
                for child in layer.children { collect(child, includeChildren: includeChildren) }
            }
        }
        if let layerIds, !layerIds.isEmpty {
            for id in layerIds {
                if let layer = findLayer(id: id, in: layers) {
                    collect(layer, includeChildren: false)
                } else {
                    requests.append(RuntimeDOMInspectRequest(id: id, runtimeToken: nil))
                }
            }
        } else {
            for root in layers { collect(root, includeChildren: true) }
        }
        let report = await fn(requests)
        guard hasCurrentRuntimeFrame, generation == frameGeneration else { return nil }
        return report
    }

    public func waitForStageReload(previousGeneration: Int, timeoutSeconds: Double = 6.0) async -> Bool {
        let deadline = CFAbsoluteTimeGetCurrent() + timeoutSeconds
        while stageReadyGeneration <= previousGeneration && CFAbsoluteTimeGetCurrent() < deadline {
            try? await Task.sleep(for: .milliseconds(25))
        }
        return stageReadyGeneration > previousGeneration
    }

    public func getDiffsWithoutSheet() async -> [FileDiffItem] {
        #if DEBUG
        if isPreviewMock { return MotifMockData.sampleDiffs }
        #endif
        guard let bridge else { return [] }
        return (try? await bridge.diff().files) ?? []
    }

    public func runQAFilmstrip() async {
        guard !isRunningQA, await pauseForInteraction() else { return }
        let load = projectLoadID, version = stageVersion
        isRunningQA = true
        defer { if projectLoadID == load { isRunningQA = false } }
        showQASheet = true
        qaFrames = []
        let step = max(0.25, duration / 7.0)
        if isPreviewMock {
            let img = NSImage(size: NSSize(width: 320, height: 180))
            qaFrames = (0..<7).map { i in
                QAFilmstripFrame(frameIndex: i * 12, time: Double(i) * step, image: img, status: "示例")
            }
            return
        }
        let savedTime = currentTime
        frameGeneration += 1
        let generation = frameGeneration
        func current() -> Bool {
            load == projectLoadID && version == stageVersion && generation == frameGeneration
        }
        for i in 0..<7 {
            let t = min(duration, Double(i) * step)
            guard await renderStage(at: t), current() else { break }
            let snap = await onStageCaptureSnapshot?()
            guard current() else { return }
            if let snap {
                qaFrames.append(QAFilmstripFrame(frameIndex: Int((t * fps.value).rounded()), time: t, image: snap, status: "已截帧"))
            }
            if !showQASheet { break }
        }
        if current() { await seek(to: savedTime) }
    }

    private func adoptWorkspace(_ snapshot: BridgeWorkspaceSnapshot, model: BridgeModelSummary?,
                                graph: BridgeSourceGraphSummary?, issue: BridgeProjectIssue?) {
        let changed = draft.revision != snapshot.revision || draft.resourceStamps != snapshot.resourceStamps
        guard draft.adopt(snapshot), changed else { return }
        reconcileSourceTabs()
        applyProjectAnalysis(model, graph: graph, issue: issue)
        if issue == nil { stageVersion += 1 }
    }

    func reconcileSourceTabs() {
        openTabs.removeAll { files[$0] == nil && draft.pendingText(for: $0) == nil && $0 != entry }
        if !activeTab.isEmpty && !openTabs.contains(activeTab) { openFileTab(entry) }
    }

    // MARK: - Export Workspace Actions

    func acceptDuration(_ seconds: Double) {
        guard seconds.isFinite, seconds > 0 else { return }
        duration = seconds
        if !hasExplicitExportMarks {
            inTime = 0
            outTime = seconds
        }
    }

    /// A single marker can be moved past the other while setting up a new range.
    /// Keep the requested times and let preflight reject an unfinished selection.
    @discardableResult
    func setExportMarks(start: Double? = nil, end: Double? = nil) -> Bool {
        guard start != nil || end != nil,
              [start, end].compactMap({ $0 }).allSatisfy({ $0.isFinite && $0 >= 0 && $0 <= duration })
        else { return false }
        if let start, let end, end <= start { return false }
        hasExplicitExportMarks = true
        if let start { inTime = start }
        if let end { outTime = end }
        refreshExportPreflight()
        return true
    }

    public func currentExportRange() -> (Double, Double) {
        switch exportRangeMode {
        case .full:
            return (0, duration)
        case .inOut:
            return (inTime, outTime)
        }
    }

    public func buildExportRequest(outputURL: URL, overwrite: Bool = false) -> ExportRequest {
        let (t0, t1) = currentExportRange()
        return ExportRequest(
            format: exportFormat,
            width: exportWidth,
            height: exportHeight,
            fps: exportFPS,
            rangeMode: exportRangeMode,
            inTime: t0,
            outTime: t1,
            outputURL: outputURL,
            includeAlpha: exportIncludeAlpha && exportFormat.supportsAlpha,
            concurrency: exportConcurrency,
            keepFrames: exportKeepFrames,
            existingFramesDir: exportFormat.isHTML || exportFormat == .pngSequence ? nil : exportExistingFramesDir,
            audioURL: isAudioMuted ? nil : audioURL,
            audioOffsetSeconds: audioTrack.offsetTicks.seconds,
            overwrite: overwrite,
            customFFmpegPath: exportCustomFFmpegPath.isEmpty ? nil : exportCustomFFmpegPath
        )
    }

    private struct ExportInput: Equatable {
        let project: UUID
        let version: BridgeWorkspaceVersion?
        let duration: Double
        let audio: AudioSelection
        let request: ExportRequest

        // Enumerating encoders can block on the external tool. Never wait
        // for its pipe on the main actor, even for an explicit MCP request.
        @concurrent func inspect(using engine: FFmpegExportEngine) async -> ExportPreflightReport {
            engine.preflight(request: request)
        }
    }

    private func exportInput(to destination: URL?, overwrite: Bool = false) -> ExportInput {
        let url = destination ?? FileManager.default.temporaryDirectory.appendingPathComponent("motif-export-\(UUID())")
        return ExportInput(project: projectLoadID, version: draft.version, duration: duration, audio: audioSelection,
                           request: buildExportRequest(outputURL: url, overwrite: overwrite))
    }

    private func checkExport(_ input: ExportInput) async throws -> ExportPreflightReport {
        let request = input.request
        var report = await input.inspect(using: ffmpegEngine)
        try Task.checkCancellation()
        guard input == exportInput(to: request.outputURL, overwrite: request.overwrite) else {
            throw SourceBridgeError.remote(code: "STALE_MAPPING", message: "预检期间工程、音轨或导出设置已改变")
        }
        if request.existingFramesDir == nil && draft.measuredDuration == nil && !isPreviewMock {
            report.issues.append(.init(code: "CLOCK_UNAVAILABLE", message: "请等待当前修订的时长确认", blocking: true))
            report.ok = false
        }
        if request.rangeMode == .inOut && request.outTime > duration {
            report.issues.append(.init(code: "INVALID_RANGE", message: "出点超出作品时长", blocking: true))
            report.ok = false
        }
        let usesSoundtrack = request.format != .pngSequence && request.audioURL != nil
        if (request.existingFramesDir == nil || usesSoundtrack) &&
            (bridge == nil || draft.version == nil || !draft.textQueue.isEmpty) {
            report.issues.append(.init(code: "WORKSPACE_UNAVAILABLE", message: "请等待工程修订确认后再导出", blocking: true))
            report.ok = false
        }
        if usesSoundtrack && audioSelection.path == nil {
            report.issues.append(.init(code: "AUDIO_NOT_IN_WORKSPACE", message: "音轨不在当前工程中，请先导入资源", blocking: true))
            report.ok = false
        }
        guard let root = projectRoot else { return report }
        let output = request.outputURL.standardizedFileURL.resolvingSymlinksInPath()
        let directory = root.standardizedFileURL.resolvingSymlinksInPath().path
        let prefix = directory.hasSuffix("/") ? directory : directory + "/"
        let relative = output.path.hasPrefix(prefix) ? String(output.path.dropFirst(prefix.count)) : nil
        if output.path == directory || directory.hasPrefix(output.path + "/") ||
            relative.map({ files[$0] != nil || assetFiles.contains($0) ||
                $0.split(separator: "/").contains(".motif") || FileManager.default.fileExists(atPath: output.path) }) == true {
            report.issues.append(.init(code: "INVALID_OUTPUT", message: "不能覆盖工程文件或目录，请另选输出位置", blocking: true))
            report.ok = false
        }
        return report
    }

    private func invalidatePreflight() {
        preflightID = UUID()
        passivePreflight?.cancel()
        passivePreflight = nil
        exportPreflight = nil
    }

    // Editing and opening a project do not require an encoder. Refresh the
    // panel only while it is visible and coalesce intermediate field changes.
    public func refreshExportPreflight() {
        guard !isExporting, !isPreviewMock else { return }
        invalidatePreflight()
        guard workspaceMode == .export else { return }
        passivePreflight = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(80))
                guard let self, self.workspaceMode == .export else { return }
                let report = try await self.checkExport(self.exportInput(to: nil))
                guard !Task.isCancelled, self.workspaceMode == .export else { return }
                self.exportPreflight = report
            } catch {
                // A superseded check has no authority to update the panel.
                if !Task.isCancelled { self?.refreshExportPreflight() }
            }
        }
    }

    func requestExportPreflight(outputURL: URL?) async throws -> ExportPreflightReport {
        guard !isExporting else { throw SourceBridgeError.remote(code: "BUSY", message: "正在导出") }
        invalidatePreflight()
        let id = preflightID
        let report = try await checkExport(exportInput(to: outputURL))
        if preflightID == id { exportPreflight = report }
        return report
    }

    public func startExportInteractive() {
        let panel = NSSavePanel()
        panel.title = "导出 \(exportFormat.displayName)"
        panel.nameFieldStringValue = exportFormat.fileExtension.isEmpty
            ? "\(projectName)-export"
            : "\(projectName)-export.\(exportFormat.fileExtension)"
        if panel.runModal() == .OK, let outURL = panel.url {
            // NSSavePanel confirms replacement of an existing regular file.
            // Never replace a whole review directory.
            let overwrite = exportFormat != .htmlReviewDir && FileManager.default.fileExists(atPath: outURL.path)
            Task {
                do { _ = try await runExport(to: outURL, overwrite: overwrite) }
                catch is CancellationError { statusMessage = "已取消导出" }
                catch { errorBanner = error.localizedDescription; statusMessage = "导出未完成" }
            }
        }
    }

    public func runExport(to outputURL: URL, overwrite: Bool = false) async throws -> ExportJobResult {
        guard !isExporting, await flushSourceText(), !isExporting else {
            throw NSError(domain: "MotifExport", code: 409, userInfo: [NSLocalizedDescriptionKey: errorBanner ?? "仍有未提交的输入"])
        }
        invalidatePreflight()
        isExporting = true
        exportVerification = nil
        exportProgress = nil
        let input = exportInput(to: outputURL, overwrite: overwrite)
        let job = Task { try await performExport(input) }
        exportJob = job
        defer {
            isExporting = false
            exportJob = nil
            offscreenRenderer = nil
            if exportPreflight == nil || input != exportInput(to: outputURL, overwrite: overwrite) {
                refreshExportPreflight()
            }
        }
        return try await withTaskCancellationHandler {
            try await job.value
        } onCancel: { job.cancel() }
    }

    private func performExport(_ input: ExportInput) async throws -> ExportJobResult {
        try Task.checkCancellation()
        var req = input.request
        let outputURL = req.outputURL
        let renderInput: BridgeWorkspaceSnapshot?
        let audio = input.audio
        let renderDuration = input.duration
        if req.existingFramesDir != nil && req.audioURL == nil && (draft.media.isEmpty || audio.muted) {
            renderInput = nil
        } else if let bridge, let revision = draft.revision {
            renderInput = try await bridge.workspaceSnapshot(expectedRevision: revision)
            guard self.bridge === bridge, revision == draft.revision,
                  renderInput?.version == draft.version, draft.textQueue.isEmpty else {
                throw SourceBridgeError.remote(code: "STALE_MAPPING", message: "导出前工作区已改变")
            }
        } else {
            renderInput = nil
        }
        let preflight = try await checkExport(input)
        exportPreflight = preflight
        exportProgress = ExportProgress(phase: "preflight", completedFrames: 0, totalFrames: preflight.totalFrames, fps: 0, etaSeconds: nil, fraction: 0)
        if !preflight.ok {
            let msg = preflight.issues.filter(\.blocking).map(\.message).joined(separator: "; ")
            throw NSError(domain: "MotifExport", code: 400, userInfo: [NSLocalizedDescriptionKey: msg])
        }

        let frozenRoot: URL?
        if let renderInput, !req.format.isHTML || !audio.muted && renderInput.media?.isEmpty == false {
            let soundtrack = req.format != .pngSequence && req.audioURL != nil ? audio.path : nil
            let root = try await ProjectWorkspace.freezeResources(renderInput, render: !req.format.isHTML && req.existingFramesDir == nil, audio: soundtrack)
            frozenRoot = root
            if let soundtrack { req.audioURL = root.appendingPathComponent(soundtrack) }
            if req.format != .pngSequence, !audio.muted, var media = renderInput.media, !media.isEmpty {
                if let soundtrack {
                    media.append(MediaPlacement(file: soundtrack, kind: "audio",
                        start: audio.offset.seconds + audio.start.seconds,
                        end: audio.end > audio.start ? audio.offset.seconds + audio.end.seconds : req.outTime,
                        offset: audio.start.seconds, rate: 1, volume: 1))
                }
                let mix = root.appending(path: ".mix-\(UUID().uuidString).wav")
                do {
                    let included = try await TimelineAudio.mix(media, in: root, start: req.inTime, end: req.outTime, output: mix)
                    req.audioURL = included ? mix : nil
                    req.audioOffsetSeconds = req.inTime
                } catch {
                    try? FileManager.default.removeItem(at: root)
                    throw error
                }
            }
        } else {
            frozenRoot = nil
        }
        defer { if let frozenRoot { try? FileManager.default.removeItem(at: frozenRoot) } }

        try Task.checkCancellation()
        // 1. Offline HTML Review
        if req.format.isHTML {
            guard let bridge, let renderInput else {
                throw NSError(domain: "MotifExport", code: 401, userInfo: [NSLocalizedDescriptionKey: "SourceBridge unavailable"])
            }
            let mixedAudio = try frozenRoot.flatMap { _ in try req.audioURL.map { try Data(contentsOf: $0, options: .mappedIfSafe) } }
            guard draft.version == renderInput.version else { throw SourceBridgeError.invalidResponse }
            let mode: BridgeHTMLReviewMode = (req.format == .htmlReviewSingle) ? .singleFile : .bundleDirectory
            let live = onStageRequests?(renderInput.revision) ?? DocumentRequests()
            let review = try await bridge.exportHtmlReview(
                outputPath: outputURL.path,
                mode: mode,
                title: projectName,
                inTime: req.inTime,
                outTime: req.outTime,
                fps: req.fps.value, overwrite: req.overwrite, expectedRevision: renderInput.revision,
                audioPath: mixedAudio == nil ? audio.path : nil, audioOffsetSeconds: req.audioOffsetSeconds,
                includeAudio: !audio.muted, mixedAudio: mixedAudio,
                duration: renderDuration, rangeFrameCount: preflight.totalFrames,
                requestedData: draft.validatedRequests.data.union(live.data),
                requestedModules: draft.validatedRequests.modules.union(live.modules)
            )
            exportProgress = ExportProgress(phase: "completed", completedFrames: preflight.totalFrames, totalFrames: preflight.totalFrames, fps: 0, etaSeconds: 0, fraction: 1)
            exportLastOutputURL = outputURL
            for warning in review.warnings {
                recordDiagnostic(level: "warn", source: "export", message: warning)
            }
            statusMessage = review.warnings.first.map { "已导出离线 HTML 审片台 · \($0)" } ?? "已导出离线 HTML 审片台"
            return ExportJobResult(status: "completed", outputURL: outputURL, totalFrames: preflight.totalFrames, renderDurationMs: 0, encodeDurationMs: 0,
                                   revision: renderInput.revision, warnings: review.warnings)
        }

        // 2. Render PNG sequence (or reuse existingFramesDir)
        let framesDir: URL
        let tempFrames: Bool
        if let existing = req.existingFramesDir {
            framesDir = existing
            tempFrames = false
        } else if req.format == .pngSequence {
            framesDir = outputURL
            if !req.overwrite {
                let manager = FileManager.default
                try manager.createDirectory(at: framesDir.deletingLastPathComponent(), withIntermediateDirectories: true)
                try manager.createDirectory(at: framesDir, withIntermediateDirectories: false)
            }
            tempFrames = false
        } else {
            framesDir = FileManager.default.temporaryDirectory.appendingPathComponent("motif-frames-\(UUID().uuidString)")
            tempFrames = !req.keepFrames
        }

        var renderMs = 0.0
        var totalFrames = preflight.totalFrames
        if req.existingFramesDir == nil {
            guard let renderInput, let frozenRoot else {
                throw NSError(domain: "MotifExport", code: 402, userInfo: [NSLocalizedDescriptionKey: "No project open"])
            }
            let renderer = OffscreenWKRenderer()
            self.offscreenRenderer = renderer
            let (manifest, elapsed) = try await renderer.renderSequence(
                projectRoot: URL(fileURLWithPath: renderInput.root, isDirectory: true),
                files: renderInput.files,
                binaryAssets: renderInput.pendingAssets,
                resourceStamps: renderInput.resourceStamps,
                entry: renderInput.entry,
                request: req,
                framesDir: framesDir,
                frozenRoot: frozenRoot
            ) { [weak self] progress in
                Task { @MainActor in self?.exportProgress = progress }
            }
            renderMs = elapsed
            totalFrames = manifest.totalFrames
            self.offscreenRenderer = nil
        }

        if req.format == .pngSequence {
            exportProgress = ExportProgress(phase: "completed", completedFrames: totalFrames, totalFrames: totalFrames, fps: 0, etaSeconds: 0, fraction: 1)
            exportLastOutputURL = framesDir
            statusMessage = "已导出 \(totalFrames) 帧 PNG 序列"
            return ExportJobResult(status: "completed", outputURL: framesDir, totalFrames: totalFrames, renderDurationMs: renderMs, encodeDurationMs: 0,
                                   framesDirectory: framesDir, revision: renderInput?.revision)
        }

        // 3. Encode via native LGPL FFmpeg + verify via FFprobe
        let tEnc0 = CFAbsoluteTimeGetCurrent()
        let (encodedURL, verification) = try await ffmpegEngine.encodeSequence(framesDir: framesDir, request: req) { [weak self] progress in
            Task { @MainActor in self?.exportProgress = progress }
        }
        let encodeMs = (CFAbsoluteTimeGetCurrent() - tEnc0) * 1000.0
        exportVerification = verification
        exportLastOutputURL = encodedURL

        if tempFrames {
            try? FileManager.default.removeItem(at: framesDir)
        }
        exportProgress = ExportProgress(phase: "completed", completedFrames: totalFrames, totalFrames: totalFrames, fps: 0, etaSeconds: 0, fraction: 1)
        statusMessage = verification.valid ? "导出并通过 ffprobe 核验" : "导出完成（存在核验告警）"
        return ExportJobResult(
            status: "completed",
            outputURL: encodedURL,
            totalFrames: totalFrames,
            renderDurationMs: renderMs,
            encodeDurationMs: encodeMs,
            verification: verification,
            framesDirectory: tempFrames ? nil : framesDir,
            revision: req.existingFramesDir == nil ? renderInput?.revision : nil
        )
    }

    public func cancelExport() {
        guard isExporting else { return }
        exportJob?.cancel()
        offscreenRenderer?.cancel()
        statusMessage = "已请求取消导出（已完成帧已保留断点）"
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

extension WorkbenchStore {
    @discardableResult
    public func reorderShots(_ shotIds: [String]) async -> (applied: Bool, reason: String?) {
        guard await flushSourceText(), let bridge = frameSource else { return (false, "请等待当前时间线重新绑定") }
        guard shotIds.count == authorCues.count, Set(shotIds).count == shotIds.count,
              Set(shotIds) == Set(authorCues.map(\.id)) else { return (false, "请提供当前分镜的完整排列") }
        do {
            let res = try await editorActions.perform(self, on: bridge) { try await bridge.reorderShots(shotIds: shotIds) }
            guard self.bridge === bridge else { return (false, "工程已切换") }
            if res.applied {
                statusMessage = "已更新分镜顺序"
                return (true, nil)
            }
            return (false, res.editResult.reason)
        } catch {
            return (false, error.localizedDescription)
        }
    }
}

import Foundation
import MotifCore
import Observation

/// A survey only publishes navigation evidence. It never binds the editor's
/// current frame or changes its playhead, source, or permanent registry.
@MainActor @Observable
final class TimelineSurvey {
    struct Context: Equatable, Sendable {
        let version: BridgeWorkspaceVersion
        let viewport: StageViewBox
        let duration: Double
        let fps: RationalFPS
    }

    private(set) var progress: Double?
    private(set) var incomplete = false
    @ObservationIgnored private var context: Context?
    @ObservationIgnored private var task: Task<Void, Never>?

    func reset() {
        task?.cancel()
        task = nil
        context = nil
        progress = nil
        incomplete = false
    }

    func update(_ store: WorkbenchStore, draft: BridgeTraceDraft, viewport: StageViewBox) {
        let next = Context(version: draft.version, viewport: viewport, duration: store.duration, fps: store.fps)
        guard context != next else { return }
        reset()
        context = next
        store.timelineView.resetObservations(version: next.version)
        guard (!draft.originTable.isEmpty || store.draft.three != nil), next.duration.isFinite, next.duration > 0 else {
            incomplete = true
            return
        }
        if let timing = draft.projectionTiming, timing.constantBetween, timing.boundaries.isEmpty {
            var inventory = TimelineInventory(version: next.version)
            inventory.record(store.layers, during: .init(start: 0, end: next.duration, evidence: .source),
                             bindings: store.motion.livePlacements)
            store.timelineView.install(inventory)
            return
        }

        // Authored events are hints for extra observations only. They are
        // neither identities nor bounds; overlap and empty regions are legal.
        let hints = store.authorCues.flatMap { [$0.start, $0.end] } +
            store.markers.flatMap { [$0.time, $0.endTime].compactMap { $0 } }
        let worker = TimelineSurveyWorker(draft: draft, context: next, registry: store.layerEngine.identityRegistry,
                                          model: store.modelObjects, program: store.draft.three)
        let program = store.draft.three
        progress = 0
        task = Task(priority: .utility) { @MainActor [weak self, weak store] in
            @MainActor func current() -> Bool {
                !Task.isCancelled && self?.context == next && store?.draft.version == next.version &&
                    store?.documentViewport == next.viewport && store?.duration == next.duration && store?.fps == next.fps
            }
            let renderer = OffscreenWKRenderer()
            defer {
                renderer.teardown()
                if !Task.isCancelled && self?.context == next {
                    self?.progress = nil
                    self?.task = nil
                }
            }
            do {
                let passes = await worker.passes(hints: hints)
                guard current() else { return }
                try await renderer.setupOffscreenWebView(projectRoot: URL(fileURLWithPath: draft.root),
                    files: draft.files, binaryAssets: draft.pendingAssets, resourceStamps: draft.resourceStamps,
                    entry: draft.entry, width: 960, height: 540, transparent: false, viewport: viewport,
                    traceAttribute: draft.attribute, three: program)
                let count = passes.reduce(0.0) { $0 + $1.total }
                var done = 0.0
                for var pass in passes {
                    // Replace the overview with verified runs progressively.
                    // A later failure leaves the checked prefix and isolated
                    // points elsewhere. Never extend a run past this batch.
                    var checkpoint = 96.0
                    while pass.nextTime < next.duration {
                        guard current() else { return }
                        let times = pass.takeBatch()
                        let json = try await renderer.timelineFrames(times, attribute: draft.attribute)
                        let warning = try await worker.append(json, times: times, end: pass.nextTime, evidence: pass.evidence)
                        guard current() else { return }
                        if let warning, self?.incomplete == false {
                            self?.incomplete = true
                            store?.recordDiagnostic(level: "warn", source: "timeline", message: warning)
                        }
                        self?.progress = (done + pass.consumed) / count
                        if pass.evidence == .frames && pass.total > 512 &&
                            pass.consumed >= checkpoint && pass.nextTime < next.duration {
                            let prefix = await worker.inventory
                            guard current() else { return }
                            store?.timelineView.install(prefix, continuing: true)
                            checkpoint = pass.consumed + max(96, min(2_400, pass.total / 8))
                        }
                    }
                    done += pass.total
                    let inventory = await worker.takeInventory()
                    guard current() else { return }
                    store?.timelineView.install(inventory)
                    if pass.evidence == .point && passes.count == 1 { self?.incomplete = true }
                }
            } catch {
                let prefix = await worker.inventory
                if current() {
                    store?.timelineView.install(prefix, continuing: true)
                    self?.incomplete = true
                    store?.recordDiagnostic(level: "warn", source: "timeline", message: error.localizedDescription)
                }
            }
        }
    }
}

/// Merge sorted source hints with the rational project clock on demand.
/// The next unvisited time is the exclusive end of the current batch.
struct TimelineProbeTimes: Sendable {
    let evidence: TimelineAppearance.Evidence
    private let marks: [Double]
    private let duration: Double
    private let fps: RationalFPS
    private let count: Int
    private var mark = 0
    private var frame = 0

    init(marks: Set<Double>, duration: Double, fps: RationalFPS, evidence: TimelineAppearance.Evidence) {
        self.duration = duration
        self.fps = fps
        self.marks = marks.filter { $0 >= 0 && $0 < duration }.sorted()
        let frames = (duration * Double(fps.num) / Double(fps.den)).rounded(.up)
        count = evidence == .frames && fps.num > 0 && fps.den > 0 ? Int(exactly: frames) ?? 0 : 0
        self.evidence = evidence == .frames && count <= 1 ? .point : evidence
    }

    var total: Double { Double(count) + Double(marks.count) }
    var consumed: Double { Double(frame) + Double(mark) }
    private var gridTime: Double { frame < count ? fps.frameTime(index: frame) : duration }
    var nextTime: Double { min(gridTime, mark < marks.count ? marks[mark] : duration) }

    mutating func takeBatch() -> [Double] {
        var times: [Double] = []
        while times.count < 24 && nextTime < duration {
            let t = nextTime
            if mark < marks.count && marks[mark] == t { mark += 1 }
            if gridTime == t { frame += 1 }
            times.append(t)
        }
        return times
    }
}

/// Decoding, provenance matching, registry hashing and frame-run assembly
/// stay off the main actor. No WebKit objects or editor selections cross over.
private actor TimelineSurveyWorker {
    let draft: BridgeTraceDraft
    let context: TimelineSurvey.Context
    let model: [BridgeModelObject]
    let program: ThreeProgram?
    var engine: LayerEngine
    var inventory = TimelineInventory()
    let slots: [Int: String]
    let spatial: [String: String]

    init(draft: BridgeTraceDraft, context: TimelineSurvey.Context, registry: PermanentIdentityRegistry,
         model: [BridgeModelObject], program: ThreeProgram?) {
        self.draft = draft
        self.context = context
        self.model = model
        self.program = program
        engine = LayerEngine(identityRegistry: registry)
        let placements = draft.placements ?? []
        slots = Dictionary(uniqueKeysWithValues: placements.map { ($0.originIndex, $0.id) })
        spatial = Dictionary(grouping: placements.compactMap { p in p.threeSource.map { ($0, p.id) } },
                             by: { $0.0 }).compactMapValues { $0.count == 1 ? $0[0].1 : nil }
    }

    func passes(hints: [Double]) -> [TimelineProbeTimes] {
        let duration = context.duration, fps = context.fps
        var points: Set<Double> = [0]
        let timing = draft.projectionTiming
        for t in timing?.boundaries ?? [] where t > 0 && t < duration {
            points.insert(t)
            if timing?.constantBetween != true && t.nextUp < duration { points.insert(t.nextUp) }
        }
        if timing?.constantBetween == true {
            return [TimelineProbeTimes(marks: points, duration: duration, fps: fps, evidence: .source)]
        }
        let events = Set(hints.filter { $0.isFinite && $0 >= 0 && $0 <= duration })
        for t in events {
            if t < duration { points.insert(t) }
            for offset in timing?.offsets ?? [] {
                let edge = t + offset
                if edge > 0 && edge < duration { points.insert(edge) }
            }
        }
        for p in draft.placements ?? [] {
            for t in [p.start, p.end, p.start + (p.end - p.start) / 2] where t > 0 && t < duration {
                points.insert(t)
            }
        }
        let full = TimelineProbeTimes(marks: points, duration: duration, fps: fps, evidence: .frames)
        guard full.evidence == .frames && full.total > 512 else { return [full] }
        // Start with navigable points across the work. Sample actual frame
        // starts so a complete sweep revisits the overview at exactly the same times.
        let firstPass = Set((0..<256).map { i -> Double in
            let seconds = duration * (Double(i) / 256)
            guard let frame = Int(exactly: (seconds * fps.value).rounded(.down)) else { return seconds }
            return fps.frameTime(index: frame)
        })
        let preview = TimelineProbeTimes(marks: firstPass, duration: duration, fps: fps, evidence: .point)
        return [preview, full]
    }

    private struct Change: Decodable {
        let offset: Int
        let hits: [OffscreenWKRenderer.TraceHit]
        let three: [ThreePresentation]?
        let error: String?
    }

    func append(_ json: String, times: [Double], end: Double, evidence: TimelineAppearance.Evidence) throws -> String? {
        var warning: String?
        if times.first == 0 { inventory = TimelineInventory(version: context.version, overview: evidence == .point) }
        let changes = try JSONDecoder().decode([Change].self, from: Data(json.utf8))
        guard changes.first?.offset == 0 else { throw SourceBridgeError.invalidResponse }
        for (i, frame) in changes.enumerated() {
            try Task.checkCancellation()
            let start = frame.offset
            let stop = i + 1 < changes.count ? changes[i + 1].offset : times.count
            guard start >= 0, start < stop, stop <= times.count else {
                throw SourceBridgeError.invalidResponse
            }
            if let error = frame.error {
                if warning == nil { warning = "\(times[start])s 未取得图层证据 · \(error)" }
                continue
            }
            let (layers, bindings) = tree(frame)
            if evidence == .point {
                for t in times[start..<stop] { inventory.record(layers, during: .init(start: t), bindings: bindings) }
            } else {
                let until = stop == times.count ? end : times[stop]
                inventory.record(layers, during: .init(start: times[start], end: until, evidence: evidence),
                                 bindings: bindings)
            }
        }
        return warning
    }

    private func tree(_ frame: Change) -> ([MotifLayer], [String: String]) {
        var children: [[Int]: [RuntimeDOMLayerInput]] = [:], used = Set<Int>()
        for hit in frame.hits.reversed() where !hit.path.isEmpty {
            let fields = hit.attrs ?? [:]
            let origin = hit.origin(in: draft)
            used.formUnion(hit.chain)
            if let p = origin?.placementIndex { used.insert(p) }
            let label = fields["aria-label"] ?? fields["data-label"] ?? hit.name ?? hit.text ?? hit.tag
            let input = RuntimeDOMLayerInput(domId: hit.id, tag: hit.tag, label: label,
                motifId: fields["data-motif-id"], dataLayer: fields["data-layer"], dataGroup: fields["data-group"],
                dataCharacter: fields["data-character"], dataCamera: fields["data-camera"],
                originIndex: origin?.index, children: (children.removeValue(forKey: hit.path) ?? []).reversed(),
                svgAttrs: fields, dataMotionId: fields["data-motion-id"], dataTrack: fields["data-track"],
                namespaceURI: hit.namespaceURI, runtimeToken: hit.canvas, bindingOrigin: origin)
            children[Array(hit.path.dropLast()), default: []].append(input)
        }
        let origins = used.compactMap { draft.originTable.indices.contains($0) ? draft.originTable[$0] : nil }
        let layers = engine.buildLayerTree(inputs: (children[[]] ?? []).reversed(), originTable: origins,
            traceRevision: draft.revision, modelObjects: model, spatial: frame.three ?? [], program: program)
        var bindings: [String: String] = [:]
        var queue = layers
        while let layer = queue.popLast() {
            let slot = layer.bindingOrigin?.placementIndex.flatMap { slots[$0] } ?? layer.three?.source.flatMap { spatial[$0] }
            bindings[layer.permanentId] = slot
            queue.append(contentsOf: layer.children)
        }
        return (layers, bindings)
    }

    func takeInventory() -> TimelineInventory {
        defer { inventory = TimelineInventory() }
        return inventory
    }
}

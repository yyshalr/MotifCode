import AppKit
import MotifCore
import SwiftUI

/// Coalesce pointer input while a disposable WebKit view draws the last
/// requested pose. The accepted document and its playhead never move.
@Observable @MainActor
final class TimelineEditPreview {
    private(set) var image: NSImage?
    @ObservationIgnored private var pending: [String: MotifJSONValue]?
    @ObservationIgnored private var worker: Task<Void, Never>?
    private var version: BridgeWorkspaceVersion?
    private var time: Double?

    func isCurrent(_ store: WorkbenchStore) -> Bool {
        store.draft.version == version && store.currentTime == time && store.hasCurrentRuntimeFrame &&
        store.abMode == .single && store.soloLayerId == nil && !store.visibilityOverrides.values.contains(false)
    }

    func stop() {
        worker?.cancel()
        worker = nil
        pending = nil
        image = nil
        version = nil
        time = nil
    }

    func update(_ intent: [String: MotifJSONValue], store: WorkbenchStore) {
        if !isCurrent(store) { stop() }
        version = store.draft.version
        time = store.currentTime
        guard isCurrent(store), let version, let time, let client = store.frameSource else { return }
        pending = intent
        guard worker == nil else { return }
        worker = Task { [weak store] in
            defer { if !Task.isCancelled { worker = nil } }
            while !Task.isCancelled, pending != nil {
                try? await Task.sleep(for: .milliseconds(45))
                guard !Task.isCancelled, let store, isCurrent(store), let next = pending else { return }
                pending = nil
                do {
                    let changed = try await client.timelinePreview(next, version: version)
                    guard !Task.isCancelled, isCurrent(store) else { return }
                    let renderer = OffscreenWKRenderer()
                    defer { renderer.teardown() }
                    let snapshot = try await renderer.timingPreview(draft: store.draft, changed: changed, time: time,
                        viewport: store.documentViewport, bounds: store.stageViewBox)
                    guard !Task.isCancelled, isCurrent(store) else { return }
                    image = snapshot
                } catch {
                    if !Task.isCancelled { image = nil }
                }
            }
        }
    }
}

/// Track on one surface so that a moving edge cannot hand the gesture to
/// the body of the clip. Use window points, independent of the new bounds.
struct TimelineClipSurface: NSViewRepresentable {
    let select: (Bool) -> Void
    let update: (CGFloat, TimelineEngine.DragEdge, NSEvent.ModifierFlags) -> Void
    let finish: (Bool) -> Void

    func makeNSView(context: Context) -> Handle { Handle() }
    func updateNSView(_ view: Handle, context: Context) { view.surface = self }

    final class Handle: NSView {
        var surface: TimelineClipSurface?
        private var press: (x: CGFloat, edge: TimelineEngine.DragEdge, flags: NSEvent.ModifierFlags)?
        private var dragging = false
        private var inset: CGFloat { min(8, bounds.width * 0.26) }
        override var acceptsFirstResponder: Bool { true }

        override func resetCursorRects() {
            addCursorRect(bounds.insetBy(dx: inset, dy: 0), cursor: .openHand)
            for x in [CGFloat.zero, bounds.width - inset] {
                addCursorRect(.init(x: x, y: 0, width: inset, height: bounds.height), cursor: .resizeLeftRight)
            }
        }

        override func mouseDown(with event: NSEvent) {
            let x = convert(event.locationInWindow, from: nil).x
            let edge: TimelineEngine.DragEdge = x < inset ? .trimStart : x >= bounds.width - inset ? .trimEnd : .move
            press = (event.locationInWindow.x, edge, event.modifierFlags)
            dragging = false
        }

        override func mouseDragged(with event: NSEvent) {
            guard let press else { return }
            let distance = event.locationInWindow.x - press.x
            guard dragging || abs(distance) >= 2 else { return }
            if !dragging { window?.makeFirstResponder(self) }
            dragging = true
            surface?.update(distance, press.edge, press.flags)
        }

        override func mouseUp(with event: NSEvent) {
            guard let press else { return }
            self.press = nil
            if dragging {
                surface?.update(event.locationInWindow.x - press.x, press.edge, press.flags)
                surface?.finish(true)
            } else {
                surface?.select(!press.flags.intersection([.command, .shift]).isEmpty)
            }
            dragging = false
        }

        override func cancelOperation(_ sender: Any?) {
            press = nil
            if dragging { surface?.finish(false) }
            dragging = false
        }

        override func keyDown(with event: NSEvent) {
            if press != nil && event.keyCode == 53 { cancelOperation(self) }
            else { super.keyDown(with: event) }
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow == nil { cancelOperation(nil) }
            super.viewWillMove(toWindow: newWindow)
        }
    }
}

extension WorkbenchStore {
    var canSplitSelectedPlacements: Bool {
        let ids = selectedPlacementIDs
        guard hasCurrentRuntimeFrame, !ids.isEmpty, ids.isDisjoint(with: lockedPlacementIDs) else { return false }
        let selected = placements.filter { ids.contains($0.id) }
        return selected.count == ids.count && selected.allSatisfy {
            $0.reason == nil && $0.type != "three" && $0.start < currentTime && currentTime < $0.end
        }
    }

    func splitSelectedPlacements() {
        guard canSplitSelectedPlacements else { return }
        let version = draft.version
        let intent = placementIntent("split", selectedPlacementIDs.sorted(), at: currentTime)
        Task { await performTimelineGesture(intent, version: version) }
    }

    var timelineRows: [TimelineLane] {
        let current = hasCurrentRuntimeFrame
        var view = timelineView
        if motion.placementVersion != draft.version { view.resetObservations() }
        return view.rows(layers: current ? layers : [], placements: placements,
                         bindings: current ? motion.livePlacements : [:],
                         time: currentTime, selected: selectedLayerIds, boundFrame: current)
    }

    var selectedPlacementIDs: Set<String> {
        if !motion.selectedPlacements.isEmpty { return motion.selectedPlacements }
        return Set(selectedLayerIds.compactMap { id in
            findLayer(id: id, in: layers).flatMap { motion.livePlacements[$0.permanentId] }
        })
    }

    func revealInTimeline(_ layer: MotifLayer) {
        showTimelineDock = true
        if !timelineRows.contains(where: { $0.layer?.permanentId == layer.permanentId }) {
            timelineView.query = ""
            timelineView.role = nil
        }
        expandedLayerIds.formUnion(ancestorIds(of: layer.id, in: layers))
        scrollToLayerId = layer.id
        scrollToLayerToken += 1
    }

    func selectRow(_ layer: MotifLayer, flags: NSEvent.ModifierFlags) {
        withCurrentLayer(layer.permanentId) { current in
            if flags.contains(.command) { self.toggleLayerSelection(current.id) }
            else if flags.contains(.shift) { self.rangeSelectLayer(current.id) }
            else { self.selectLayer(current.id, jumpToSource: false, expandAndScroll: false) }
        }
    }

    @discardableResult
    func selectPlacement(_ clip: SourcePlacement, additive: Bool = false) async -> Bool {
        let version = draft.version
        let previous = additive ? selectedPlacementIDs : []
        guard await pauseForInteraction(), draft.version == version, placements.contains(clip) else { return false }
        var ids = previous
        let added = ids.insert(clip.id).inserted
        if !added { ids.remove(clip.id) }
        if added && !clip.contains(currentTime) {
            let t = max(0, clip.start) + (min(duration, clip.end) - max(0, clip.start)) / 2
            if clip.contains(t) { await seek(to: t) }
        }
        guard hasCurrentRuntimeFrame, version == draft.version, placements.contains(clip) else { return false }
        let unique = livePlacementRoots(ids)
        let current = added ? unique[clip.id] : unique.values.sorted { $0.id < $1.id }.first
        selectLayer(current?.id, jumpToSource: false)
        if current != nil { layerSelection.selectedIds = Set(unique.values.map(\.id)) }
        motion.selectedPlacements = ids
        if added && current == nil { statusMessage = "已选时间片段 \(clip.label)，此时没有唯一的图层根节点" }
        return true
    }

    func livePlacementRoots(_ ids: Set<String>) -> [String: MotifLayer] {
        // Bind only top-level consumers with exactly one observed root.
        // A multi-root placement can be timed but never implies a member selection.
        var roots: [String: [MotifLayer]] = [:]
        func visit(_ layer: MotifLayer, parent: String?) {
            let id = motion.livePlacements[layer.permanentId]
            if let id, id != parent, ids.contains(id) { roots[id, default: []].append(layer) }
            for child in layer.children { visit(child, parent: id) }
        }
        for layer in layers { visit(layer, parent: nil) }
        return roots.compactMapValues { $0.count == 1 ? $0[0] : nil }
    }

    @discardableResult
    func revisit(_ observation: TimelineLane.Observation, at start: Double? = nil) async -> Bool {
        let version = draft.version
        guard observation.version == version, motion.placementVersion == version,
              await pauseForInteraction(), version == draft.version,
              frameSource != nil, let member = timelineView.observation(for: observation.identity),
              member.source == observation.source else { return false }
        // Navigate to a witnessed instant in the requested appearance. A
        // guessed midpoint can land in an unobserved hole or another instance.
        let target = start ?? observation.time
        guard (start == nil || observation.appearances.contains { $0.start == target }),
              member.appearances.contains(where: { $0.contains(target) }) else { return false }
        if target != currentTime { await seek(to: target) }
        guard version == draft.version, frameSource != nil, currentTime == target,
              let layer = findLayer(id: observation.identity, in: layers),
              layer.persistentIdentity == observation.identity else {
            statusMessage = "未重新观察到原对象，保留当前画面"
            return false
        }
        selectLayer(layer.id, jumpToSource: false)
        return selectedLayer?.permanentId == observation.identity
    }

    func toggleTimelinePin(_ key: String) {
        if !timelineView.pinned.insert(key).inserted { timelineView.pinned.remove(key) }
    }

    func performTimelineGesture(_ intent: [String: MotifJSONValue], version: BridgeWorkspaceVersion?,
                                selecting ids: Set<String>? = nil) async {
        guard version != nil, draft.version == version, await pauseForInteraction(), draft.version == version else {
            statusMessage = "时间轴已变化，请重新选取片段"
            return
        }
        do {
            let option = try await planTimelineEdit(intent)
            guard option.ok, option.version == draft.version, version == draft.version else {
                statusMessage = option.reason ?? "操作来源已失效"
                return
            }
            let previous = selectedPlacementIDs
            let receipt = await editTimeline(intent, reviewed: option.digest)
            if !receipt.applied {
                statusMessage = receipt.reason ?? "时间修改没有生效"
            } else if let ids, selectedPlacementIDs == previous,
                      ids == Set(receipt.timingChanges?.map(\.old.id) ?? []) {
                motion.selectedPlacements = ids
            }
        } catch { statusMessage = error.localizedDescription }
    }

    /// Convert the explicit drop target to its physical sibling index.
    /// Never infer an index from the visible, filtered, or reused lane list.
    func dropLayer(_ permanent: String, on target: MotifLayer, in binding: CanvasBinding) async {
        guard binding == canvasBinding, hasCurrentRuntimeFrame,
              let layer = findLayer(id: permanent, in: layers), layer.permanentId == permanent,
              let other = findLayer(id: target.permanentId, in: layers), other.runtimeToken == target.runtimeToken,
              let path = layer.elementPath, let end = other.elementPath, path != end,
              !path.isEmpty, path.dropLast() == end.dropLast() else {
            statusMessage = "请选择同一父级下两个不同的实际图层"
            return
        }
        var pending = layers, peers: [[Int]] = []
        while let item = pending.popLast() {
            if let p = item.elementPath, p.count == path.count, p.dropLast() == path.dropLast() { peers.append(p) }
            pending.append(contentsOf: item.children)
        }
        let order = peers.sorted { $0.lexicographicallyPrecedes($1) }
        guard let index = order.firstIndex(of: end) else { return }
        let result = await reorderSelectedLayer(direction: path.lexicographicallyPrecedes(end) ? "up" : "down",
                                                targetIndex: index, layerId: layer.id)
        if let reason = result?.reason, result?.applied == false { statusMessage = reason }
    }
}

// Both drags stay in the workbench. A document-scoped handle has no meaning
// in another application and must never enter a system pasteboard session.
struct TimelineDropArea: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case viewport(column: CGFloat)
        case ruler
        case lane(String?)
    }
    enum Hit: Equatable {
        case header(String)
        case time(Double, String?)
    }

    let kind: Kind
    let frame: CGRect

    static func hit(_ point: CGPoint, in areas: [Self]) -> Hit? {
        guard let viewport = areas.first(where: { if case .viewport = $0.kind { true } else { false } }),
              case .viewport(let column) = viewport.kind, viewport.frame.contains(point) else { return nil }
        let overHeader = point.x < viewport.frame.minX + column
        // Content frames contain the real zoom and scroll transforms. The
        // ruler and frozen header can occlude a partially visible lane.
        let area: TimelineDropArea
        let parent: String?
        if let ruler = areas.first(where: { $0.kind == .ruler }), point.y < ruler.frame.maxY {
            guard !overHeader else { return nil }
            area = ruler
            parent = nil
        } else {
            guard let lane = areas.first(where: {
                if case .lane = $0.kind { return $0.frame.minY <= point.y && point.y < $0.frame.maxY }
                return false
            }), case .lane(let id) = lane.kind else { return nil }
            if overHeader { return id.map(Hit.header) }
            area = lane
            parent = id
        }
        guard area.frame.width > 0, area.frame.contains(point) else { return nil }
        return .time((point.x - area.frame.minX) / area.frame.width, parent)
    }
}

struct TimelineDropAreas: PreferenceKey {
    static let defaultValue: [TimelineDropArea] = []
    static func reduce(value: inout [TimelineDropArea], nextValue: () -> [TimelineDropArea]) {
        value.append(contentsOf: nextValue())
    }
}

extension View {
    func timelineDropArea(_ kind: TimelineDropArea.Kind) -> some View {
        background {
            GeometryReader { geo in
                Color.clear.preference(key: TimelineDropAreas.self, value: [
                    TimelineDropArea(kind: kind, frame: geo.frame(in: .named("timelineWorkspace")))
                ])
            }.allowsHitTesting(false)
        }
    }
}

struct TimelineDragPreview: PreferenceKey, Equatable {
    let title: String
    let point: CGPoint
    static let defaultValue: Self? = nil
    static func reduce(value: inout Self?, nextValue: () -> Self?) {
        if let candidate = nextValue() { value = candidate }
    }
}

struct TimelineDragSource: ViewModifier {
    enum Item: Equatable {
        case asset(UUID)
        case layer(String)
    }

    private struct Session {
        let item: Item
        let frame: WorkbenchStore.CanvasBinding
    }

    let store: WorkbenchStore
    let item: Item
    let title: String
    // The gesture's location can reset before onEnded is called. Keep the
    // original item and frame through release, and discard them on cancel.
    @GestureState private var point: CGPoint?
    @State private var session: Session?

    func body(content: Content) -> some View {
        content
            .gesture(DragGesture(minimumDistance: 4, coordinateSpace: .named("timelineWorkspace"))
                .updating($point) { event, point, _ in point = event.location }
                .onChanged { _ in
                    if session == nil { session = Session(item: item, frame: store.canvasBinding) }
                }
                .onEnded { value in
                    defer { session = nil }
                    guard let drag = session, item == drag.item, store.showTimelineDock,
                          let target = TimelineDropArea.hit(value.location, in: store.timelineDropAreas) else { return }
                    switch (drag.item, target) {
                    case let (.asset(key), .time(fraction, id)):
                        let layer = id.flatMap { store.findLayer(id: $0, in: store.layers) }
                        guard id == layer?.permanentId else { return }
                        store.library.drop(key, in: store, at: fraction * store.duration, on: layer)
                    case let (.layer(key), .header(id)):
                        guard let layer = store.findLayer(id: id, in: store.layers), layer.permanentId == id else { return }
                        Task { await store.dropLayer(key, on: layer, in: drag.frame) }
                    default: break
                    }
                })
            .onChange(of: point == nil) { _, ended in
                if ended { session = nil }
            }
            .preference(key: TimelineDragPreview.self, value: point.map { .init(title: title, point: $0) })
    }
}

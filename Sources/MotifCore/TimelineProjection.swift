import Foundation

/// Only a closed set of source branches can certify constant membership.
/// Other boundaries are additional probe times, including sub-frame ones.
public struct TimelineProjectionTiming: Decodable, Sendable {
    public let constantBetween: Bool
    public let boundaries: [Double]
    public let offsets: [Double]?
}

/// A navigation witness, never a source edit target. A frame run accounts
/// for every project frame in the interval, not arbitrary sub-frame values.
public struct TimelineAppearance: Sendable, Codable, Equatable {
    public enum Evidence: String, Sendable, Codable { case source, frames, point }
    public let start: Double
    public private(set) var end: Double?
    public let evidence: Evidence

    public init(start: Double, end: Double? = nil, evidence: Evidence = .point) {
        self.start = start
        self.end = end
        self.evidence = evidence
    }

    public func contains(_ time: Double) -> Bool {
        start == time || (time > start && end.map { time < $0 } == true)
    }

    fileprivate mutating func extend(through other: Self) {
        end = other.end
    }
}

/// A display row is disposable. Only the live node and individual source
/// placements may be used for edits. Observations contain no runtime handles.
public struct TimelineLane: Sendable, Identifiable {
    public let id: String
    public let depth: Int
    public let layer: MotifLayer?
    public let clips: [SourcePlacement]
    public let observations: [Observation]
    public let hasChildren: Bool
    public let observation: Observation?
    public var label: String {
        if let layer {
            if layer.label == layer.tag, let member = observations.first(where: { $0.identity == layer.permanentId }) {
                return member.label
            }
            return layer.label
        }
        return observation?.label ?? clips.first?.label ?? "临时节点"
    }
    /// A disclosure for unverified runtime nodes, never a synthetic object.
    public fileprivate(set) var temporaryCount: Int? = nil

    public struct Observation: Sendable, Identifiable {
        public var id: String { identity }
        public let identity: String
        public let version: BridgeWorkspaceVersion?
        public let layerID: String
        public let label: String
        public let role: LayerSemanticRole
        public let source: SourceLocation?
        public fileprivate(set) var time: Double
        public fileprivate(set) var appearances: [TimelineAppearance]
        fileprivate let tag: String
        fileprivate let parent: String

        fileprivate mutating func addPoint(_ time: Double) {
            if let last = appearances.last, last.start < time {
                if !last.contains(time) { appearances.append(.init(start: time)) }
            } else if !appearances.contains(where: { $0.contains(time) }) {
                let i = appearances.firstIndex { $0.start > time } ?? appearances.endIndex
                appearances.insert(.init(start: time), at: i)
            }
        }
    }

    public func visibleClips(in window: Range<Double>) -> ArraySlice<SourcePlacement> {
        var lower = 0, upper = clips.count
        while lower < upper {
            let mid = (lower + upper) / 2
            if clips[mid].end <= window.lowerBound { lower = mid + 1 }
            else { upper = mid }
        }
        return clips[lower...].prefix { $0.start < window.upperBound }
    }
}

/// Per accepted document, built from a copy of the identity registry. The
/// order remembers first presentation within each parent, including groups
/// that are currently collapsed or entirely absent.
public struct TimelineInventory: Sendable {
    fileprivate var members: [String: TimelineLane.Observation] = [:]
    fileprivate var children: [String: [String]] = [:]
    fileprivate var owners: [String: Set<String>] = [:]

    fileprivate var temporaryParents = Set<String>()
    fileprivate var overview: Bool
    fileprivate let version: BridgeWorkspaceVersion?

    public init(version: BridgeWorkspaceVersion? = nil, overview: Bool = false) {
        self.version = version
        self.overview = overview
    }

    public mutating func record(_ layers: [MotifLayer], during span: TimelineAppearance,
                                bindings: [String: String] = [:]) {
        guard span.start.isFinite, span.start >= 0 else { return }
        func visit(_ layer: MotifLayer, parent: String, inherited: String?) {
            let placement = bindings[layer.permanentId] ?? inherited
            var next = parent
            if layer.stability == .semantic, let key = layer.persistentIdentity {
                if let placement, placement != inherited { owners[placement, default: []].insert(key) }
                if members[key] == nil {
                    children[parent, default: []].append(key)
                    members[key] = .init(identity: key, version: version, layerID: layer.id, label: layer.label, role: layer.semanticRole,
                                         source: layer.mapping.callsite ?? layer.mapping.definition, time: span.start,
                                         appearances: [span], tag: layer.tag, parent: parent)
                } else if span.evidence == .point {
                    // A manual seek is not a scan of the interval since the previous seek.
                    members[key]?.addPoint(span.start)
                    if !overview { members[key]?.time = span.start }
                } else if let last = members[key]?.appearances.last, last.end == span.start,
                          last.evidence == span.evidence {
                    let i = members[key]!.appearances.count - 1
                    members[key]?.appearances[i].extend(through: span)
                } else {
                    members[key]?.appearances.append(span)
                }
                next = key
            } else if span.evidence != .point || overview {
                temporaryParents.insert(parent)
            }
            for child in layer.children.reversed() { visit(child, parent: next, inherited: placement) }
        }
        for layer in layers.reversed() { visit(layer, parent: "", inherited: nil) }
    }
}

public struct TimelineProjection: Sendable {
    public var query = ""
    public var role: LayerSemanticRole?
    public var activeOnly = false
    public var expanded = Set<String>()
    public var pinned = Set<String>()
    public var collapsedProperties = Set<String>()
    public private(set) var initialized = false
    private var inventory = TimelineInventory()

    public init() {}

    public mutating func resetObservations(version: BridgeWorkspaceVersion? = nil) {
        inventory = TimelineInventory(version: version)
    }

    public func observation(for identity: String) -> TimelineLane.Observation? { inventory.members[identity] }

    public mutating func install(_ result: TimelineInventory, continuing: Bool = false) {
        // Keep discoveries at manually visited sub-frame times that were
        // absent from the background pass. Do not carry data across revisions.
        guard result.version == inventory.version else { return }
        var merged = result
        if continuing {
            merged.overview = true
            merged.temporaryParents.formUnion(inventory.temporaryParents)
        }
        for (parent, keys) in inventory.children {
            for key in keys {
                if result.members[key] == nil {
                    merged.children[parent, default: []].append(key)
                    merged.members[key] = inventory.members[key]
                } else if let prior = inventory.members[key] {
                    for span in prior.appearances where span.evidence == .point {
                        merged.members[key]?.addPoint(span.start)
                    }
                }
            }
        }
        for (key, values) in inventory.owners { merged.owners[key, default: []].formUnion(values) }
        inventory = merged
    }

    public mutating func observe(_ layers: [MotifLayer], at time: Double, bindings: [String: String] = [:]) {
        if !initialized && !layers.isEmpty {
            for layer in layers where layer.kind == .group && layer.children.count <= 24 {
                expanded.insert(layer.id)
            }
            initialized = true
        }
        inventory.record(layers, during: .init(start: time), bindings: bindings)
    }

    public func rows(layers: [MotifLayer], placements: [SourcePlacement] = [], bindings: [String: String] = [:],
                     time: Double, selected: Set<String> = [], boundFrame: Bool = true) -> [TimelineLane] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtering = role != nil || !term.isEmpty
        func matches(_ fields: String...) -> Bool {
            term.isEmpty || fields.contains { $0.localizedCaseInsensitiveContains(term) }
        }
        var live: [String: MotifLayer] = [:], additions: [String: [String]] = [:]
        var owners = inventory.owners, liveParents = [String: String]()
        func index(_ layer: MotifLayer, parent: String, inherited: String?) {
            let key = layer.permanentId
            live[key] = layer
            liveParents[key] = parent
            if inventory.members[key] == nil { additions[parent, default: []].append(key) }
            let clipID = bindings[key] ?? inherited
            if let clipID, clipID != inherited { owners[clipID, default: []].insert(key) }
            for child in layer.children.reversed() { index(child, parent: key, inherited: clipID) }
        }
        for layer in layers.reversed() { index(layer, parent: "", inherited: nil) }
        func children(_ parent: String) -> [String] {
            (inventory.children[parent] ?? []) + (additions[parent] ?? [])
        }
        let byID = Dictionary(uniqueKeysWithValues: placements.map { ($0.id, $0) })
        var clipForKey: [String: String] = [:], ambiguous = Set<String>()
        for (id, group) in owners where group.count == 1 {
            guard let key = group.first, let clip = byID[id] else { continue }
            // A placement describes the consumer. Even a single root can
            // disappear inside it or participate in several source windows.
            // In that case keep the editable placement on a separate row.
            if !inventory.overview, let spans = inventory.members[key]?.appearances {
                let runs = spans.filter { $0.end != nil }
                if !runs.isEmpty && (runs.count != 1 || runs[0].start != clip.start || runs[0].end != clip.end ||
                    spans.contains(where: { $0.start < clip.start || $0.start > clip.end })) { continue }
            }
            if clipForKey.updateValue(id, forKey: key) != nil { ambiguous.insert(key) }
        }
        for key in ambiguous { clipForKey.removeValue(forKey: key) }
        var matched = Set<String>(), ancestors = Set<String>()
        func match(_ key: String) -> Bool {
            let layer = live[key], info = inventory.members[key]
            let clip = (bindings[key] ?? clipForKey[key]).flatMap { byID[$0] }
            let active = boundFrame ? layer != nil : info?.appearances.contains(where: { $0.contains(time) }) == true
            let allowed = !activeOnly || (active && clip?.contains(time) != false)
            let own = allowed && (role == nil || (layer?.semanticRole ?? info?.role) == role) &&
                matches(layer?.label ?? "", info?.label ?? "", layer?.id ?? info?.layerID ?? "", key,
                        layer?.domId ?? "", layer?.tag ?? info?.tag ?? "", layer?.hierarchyAddress ?? "",
                        clip?.id ?? "", clip?.label ?? "", info?.source?.file ?? "")
            var include = own
            for child in children(key) where match(child) { include = true }
            if include { matched.insert(key) }
            return include
        }
        if filtering || activeOnly {
            for key in children("") { _ = match(key) }
        }
        func included(_ key: String) -> Bool { (!filtering && !activeOnly) || matched.contains(key) }
        func parent(of key: String) -> String? { inventory.members[key]?.parent ?? liveParents[key] }
        var fixed = pinned.union(pinned.compactMap { bindings[$0] ?? clipForKey[$0] })
        for (key, id) in clipForKey where fixed.contains(id) { fixed.insert(key) }
        if !fixed.isEmpty {
            for id in fixed {
                var p = parent(of: id)
                while let key = p, !key.isEmpty, ancestors.insert(key).inserted { p = parent(of: key) }
            }
        }

        // Do not assign a placement to any one of several roots. Do not
        // infer a child's own duration from a containing placement.
        let visible = placements.filter { p in
            if activeOnly && !p.contains(time) { return false }
            if owners[p.id]?.contains(where: included) == true { return true }
            return role == nil && matches(p.label, p.id, p.consumer.file, p.source.file)
        }
        // A reused row belongs to one visible parent. An unrelated group
        // must not expose the contents of a collapsed branch.
        let siblings = Dictionary(grouping: visible) { clip in
            guard let key = owners[clip.id]?.first, clipForKey[key] == clip.id else { return "" }
            return parent(of: key) ?? ""
        }
        let slots = siblings.keys.sorted().flatMap { parent in
            Self.partition(siblings[parent] ?? [], start: \.start, end: \.end, fixed: { fixed.contains($0.id) })
        }
        var laneForOwner = [String: Int]()
        var assigned = Set<String>()
        for (slot, clips) in slots.enumerated() {
            for p in clips {
                guard let keys = owners[p.id], keys.count == 1, let key = keys.first,
                      included(key), clipForKey[key] == p.id else { continue }
                laneForOwner[key] = slot
                assigned.insert(p.id)
            }
        }

        var result = [TimelineLane](), represented = Set<Int>()
        func isExpanded(_ key: String) -> Bool {
            expanded.contains(key) || expanded.contains(live[key]?.id ?? inventory.members[key]?.layerID ?? key)
        }
        func emit(_ parent: String, depth: Int, pinnedOnly: Bool = false) {
            var keys = children(parent).filter(included)
            if (live[parent]?.kind == .dynamic || inventory.members[parent]?.role == .dynamicCollection) && !selected.isEmpty {
                let first = keys.filter { selected.contains(live[$0]?.id ?? "") }
                keys = first + keys.filter { !selected.contains(live[$0]?.id ?? "") }
            }
            // Keep nodes without proven identities reachable without filling
            // the work-wide list with fresh tokens on every seek. There is no
            // cross-frame association between members of this disclosure.
            let temporaryID = "temporary/" + parent
            let fold = !filtering && !activeOnly && !pinnedOnly
            let temporary = fold ? keys.filter { live[$0]?.stability == .structural && laneForOwner[$0] == nil } : []
            let temporaryKeys = Set(temporary)
            if fold && (!temporary.isEmpty || inventory.temporaryParents.contains(parent)) {
                keys.removeAll(where: temporaryKeys.contains)
            }
            // Only disjoint extents can share a row. Sparse overview marks
            // remain points and are never joined into a continuous interval.
            let reusable = keys.filter { key in
                guard !pinnedOnly, !fixed.contains(key), !isExpanded(key), laneForOwner[key] == nil,
                      !filtering || children(key).isEmpty,
                      let info = inventory.members[key], !info.appearances.isEmpty,
                      inventory.overview || info.appearances.contains(where: { $0.end != nil }) else { return false }
                return true
            }
            var groups: [String: [String]] = [:], consumed = Set<String>()
            if reusable.count > 1 {
                let lanes = Self.partition(reusable, start: { inventory.members[$0]!.appearances.first!.start },
                                           end: { key in
                                               let last = inventory.members[key]!.appearances.last!
                                               return last.end ?? last.start.nextUp
                                           }, fixed: { _ in false })
                for lane in lanes where lane.count > 1 && lane.lazy.compactMap({ live[$0] }).prefix(2).count < 2 {
                    for key in lane { groups[key] = lane }
                }
            }
            func emitKey(_ key: String, depth: Int) {
                let pinnedHere = fixed.contains(key) || clipForKey[key].map(fixed.contains) == true
                let show = !pinnedOnly || pinnedHere
                let slot = laneForOwner[key]
                let group = groups[key] ?? [key]
                let first = group[0]
                if show && consumed.insert(first).inserted && (slot.map { represented.insert($0).inserted } ?? true) {
                    let clips = slot.map { slots[$0] } ?? []
                    let peers = clips.isEmpty ? group : clips.compactMap { clip -> String? in
                        guard let root = owners[clip.id]?.first, clipForKey[root] == clip.id else { return nil }
                        return root
                    }
                    let fresh = peers.lazy.compactMap { live[$0] }.first
                    let info = peers.compactMap { inventory.members[$0] }
                    let primary = fresh == nil ? info.first { $0.appearances.contains { $0.contains(time) } } ?? info.first : nil
                    let owner = fresh?.permanentId ?? primary?.identity ?? key
                    result.append(.init(id: clips.first.map { "time/" + $0.id } ?? "node/" + first,
                                        depth: depth, layer: fresh, clips: clips, observations: info,
                                        hasChildren: !children(owner).isEmpty || inventory.temporaryParents.contains(owner),
                                        observation: primary))
                }
                let descend = show && (isExpanded(key) || filtering)
                if descend || ancestors.contains(key) {
                    emit(key, depth: depth + (show ? 1 : 0), pinnedOnly: !descend)
                }
            }
            for key in keys { emitKey(key, depth: depth) }
            if fold && (!temporary.isEmpty || inventory.temporaryParents.contains(parent)) {
                result.append(.init(id: temporaryID, depth: depth, layer: nil, clips: [], observations: [],
                                    hasChildren: !temporary.isEmpty, observation: nil, temporaryCount: temporary.count))
                for key in temporary where expanded.contains(temporaryID) || isExpanded(key) ||
                    fixed.contains(key) || ancestors.contains(key) || selected.contains(live[key]?.id ?? "") {
                    emitKey(key, depth: depth + 1)
                }
            }
        }
        emit("", depth: 0)
        for (slot, clips) in slots.enumerated() where !represented.contains(slot) {
            let remaining = clips.filter { !assigned.contains($0.id) }
            guard !remaining.isEmpty else { continue }
            result.append(.init(id: "time/" + clips[0].id, depth: 0, layer: nil, clips: remaining,
                                observations: [], hasChildren: false, observation: nil))
        }
        return result
    }

    /// Partition by the earliest ending display lane. Tie-breaking follows
    /// source order, independent of the playhead and the runtime token.
    private static func partition<T>(_ entries: [T], start: (T) -> Double, end: (T) -> Double,
                                     fixed: (T) -> Bool) -> [[T]] {
        var rows: [[T]] = []
        var ends: [(Double, Int)] = []
        for entry in entries.sorted(by: { start($0) < start($1) }) {
            if fixed(entry) { rows.append([entry]); continue }
            let finish = end(entry)
            if let (last, slot) = ends.first, last <= start(entry) {
                rows[slot].append(entry)
                ends[0] = (finish, slot)
                var i = 0
                while 2 * i + 1 < ends.count {
                    var j = 2 * i + 1
                    if j + 1 < ends.count && ends[j + 1] < ends[j] { j += 1 }
                    guard ends[j] < ends[i] else { break }
                    ends.swapAt(i, j)
                    i = j
                }
            } else {
                ends.append((finish, rows.count))
                rows.append([entry])
                var i = ends.count - 1
                while i > 0 && ends[i] < ends[(i - 1) / 2] {
                    ends.swapAt(i, (i - 1) / 2)
                    i = (i - 1) / 2
                }
            }
        }
        return rows
    }
}

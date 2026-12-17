import CryptoKit
import Foundation

public struct PermanentIdentityRecord: Sendable, Codable, Hashable, Identifiable {
    public let permanentId: String
    public let seed: String
    public let role: String
    /// Read-only provenance for old .motif records. Never part of a current lookup.
    public let shot: String?
    public let key: String?
    public let keys: [String]?
    public let createdAt: String?
    public var id: String { permanentId }

    public init(permanentId: String, seed: String, role: String, shot: String? = nil,
                key: String? = nil, keys: [String]? = nil, createdAt: String? = nil) {
        self.permanentId = permanentId
        self.seed = seed
        self.role = role
        self.shot = shot
        self.key = key
        self.keys = keys
        self.createdAt = createdAt
    }
}

public struct PermanentIdentityRegistry: Sendable {
    private struct LookupKey: Hashable, Sendable {
        let key: String
        let isDefinition: Bool
    }

    private var identities: [String: PermanentIdentityRecord] = [:]
    private var lookup: [LookupKey: String] = [:]

    // Save one project seed even if none of the future instances has been visited.
    // Runtime-only nodes never enter this registry.
    let projectSeed: UUID

    public init(identities: [String: PermanentIdentityRecord] = [:], projectSeed: UUID = UUID()) {
        self.projectSeed = projectSeed
        importDictionary(identities)
    }

    public mutating func register(key: String, initialRepresentation: String, isDefinition: Bool = false) -> String {
        register(key: key, representation: initialRepresentation, role: isDefinition ? "definition" : "instance")
    }

    public mutating func clone(from existingPermanentId: String, newRepresentation: String) -> String {
        let source = identities[existingPermanentId]
        return insert(representation: newRepresentation, role: source?.role ?? "instance", key: nil)
    }

    mutating func registerLayer(id: String, label: String, kind: LayerKind) -> String {
        let role = kind == .group || kind == .dynamic ? "group" : "instance"
        return register(key: signature("explicit", id), representation: signature(kind.rawValue, label), role: role)
    }

    public func exportDictionary() -> [String: PermanentIdentityRecord] { identities }

    public mutating func importDictionary(_ records: [String: PermanentIdentityRecord]) {
        identities = records.filter { id, record in
            id == record.permanentId && id.utf8.count == 64 && id.utf8.allSatisfy {
                (48...57).contains($0) || (97...102).contains($0)
            }
        }
        lookup = [:]
        // Preserve conflicting historical records. A later unscoped registration
        // is authoritative only when it is itself unique.
        var legacy: [LookupKey: Set<String>] = [:]
        var current: [LookupKey: Set<String>] = [:]
        for record in identities.values {
            let keys = record.keys ?? record.key.map { [$0] } ?? []
            for key in keys where !key.isEmpty {
                let index = LookupKey(key: key, isDefinition: record.role == "definition")
                if record.shot == nil { current[index, default: []].insert(record.permanentId) }
                else { legacy[index, default: []].insert(record.permanentId) }
            }
        }
        for (key, ids) in legacy.merging(current, uniquingKeysWith: { _, new in new }) where ids.count == 1 {
            lookup[key] = ids.first
        }
    }

    fileprivate mutating func register(key: String, representation: String, role: String) -> String {
        let index = LookupKey(key: key, isDefinition: role == "definition")
        if let id = lookup[index] { return id }
        let id = insert(representation: representation, role: role, key: key)
        lookup[index] = id
        return id
    }

    private mutating func insert(representation: String, role: String, key: String?) -> String {
        // Only a proven key can be registered in a reproducible order. A clone
        // has no source key yet and must always receive a fresh seed.
        var attempt = 0
        var seed: String
        var id: String
        repeat {
            if let key {
                let domain = role == "definition" ? "definition" : "instance"
                let material = signature(projectSeed.uuidString, domain, key, String(attempt))
                seed = SHA256.hash(data: Data(material.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
            } else {
                seed = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
            }
            id = SHA256.hash(data: Data((representation + seed).utf8)).map { String(format: "%02x", $0) }.joined()
            attempt += 1
        } while identities[id] != nil
        identities[id] = PermanentIdentityRecord(permanentId: id, seed: seed, role: role,
                                                  key: key, keys: key.map { [$0] } ?? [], createdAt: Date().ISO8601Format())
        return id
    }
}

public struct LayerEngine: Sendable {
    public var identityRegistry: PermanentIdentityRegistry
    private var activeNodes: [String: String] = [:]
    private var rootHues: [String: Double] = [:]

    public init(identityRegistry: PermanentIdentityRegistry = PermanentIdentityRegistry()) {
        self.identityRegistry = identityRegistry
    }

    public mutating func buildLayerTree(
        navigationHint: String? = nil,
        inputs: [RuntimeDOMLayerInput],
        originTable: [OriginEntry] = [],
        traceRevision: String? = nil,
        modelObjects: [BridgeModelObject] = [],
        graphSummary: BridgeSourceGraphSummary? = nil,
        visibilityOverrides: [String: Bool] = [:],
        lockOverrides: [String: Bool] = [:],
        soloId: String? = nil,
        spatial: [ThreePresentation] = [], program: ThreeProgram? = nil
    ) -> [MotifLayer] {
        let frame = LayerFrame(navigationHint: navigationHint, inputs: inputs, originTable: originTable, revision: traceRevision,
                               modelObjects: modelObjects, graph: graphSummary)
        return frame.build(registry: &identityRegistry, activeNodes: &activeNodes, rootHues: &rootHues,
                           visibility: visibilityOverrides, locks: lockOverrides, soloId: soloId, spatial: spatial, program: program)
    }

    fileprivate static func resolveView(_ layers: inout [MotifLayer], parents: [Int?], soloId: String?,
                                        visibility: [String: Bool], locks: [String: Bool]? = nil) {
        let solo = soloId.flatMap { id in layers.firstIndex { $0.matches(id: id) } }
        var soloPath = Set<Int>()
        var ancestor = solo
        while let index = ancestor {
            soloPath.insert(index)
            ancestor = parents[index]
        }
        var insideSolo = Array(repeating: false, count: layers.count)
        for index in layers.indices {
            var layer = layers[index]
            let parent = parents[index]
            layer.solo = solo == index
            insideSolo[index] = layer.solo || parent.map { insideSolo[$0] } == true
            let allowed = solo == nil || insideSolo[index] || soloPath.contains(index)
            func storedOverride(_ values: [String: Bool]) -> Bool? {
                if let value = values[layer.permanentId] { return value }
                guard layer.bindingOrigin == nil else { return nil }
                return values[layer.id] ?? layer.domId.flatMap { values[$0] }
            }
            layer.selfVisible = storedOverride(visibility) ?? true
            layer.visible = allowed && (parent.map { layers[$0].visible } ?? true) &&
                layer.selfVisible && (layer.three?.visible ?? true)
            if layer.three != nil { layer.renderedVisible = layer.visible }
            if let locks {
                layer.selfLocked = storedOverride(locks) ?? false
                layer.locked = layer.selfLocked || layer.locks.all || parent.map { layers[$0].locked } == true
            }
            layers[index] = layer
        }
    }

    public static func buildVisibilityRenderPlan(layers: [MotifLayer], soloId: String?,
                                                 proposed: [String: Bool]? = nil) -> LayerVisibilityRenderPlan {
        var flat: [MotifLayer] = []
        var parents: [Int?] = []
        var pending = layers.reversed().map { ($0, Optional<Int>.none) }
        while let (layer, parent) = pending.popLast() {
            let index = flat.count
            parents.append(parent)
            flat.append(layer)
            pending.append(contentsOf: layer.children.reversed().map { ($0, index) })
        }
        if let proposed { resolveView(&flat, parents: parents, soloId: soloId, visibility: proposed) }
        var plan = LayerVisibilityRenderPlan(effectiveVisibleById: [:])
        var seenTokens = Set<String>()
        var soloLayer: MotifLayer?
        for layer in flat {
            plan.effectiveVisibleById[layer.id] = layer.visible
            if !layer.selfVisible {
                plan.hiddenTokens.append(contentsOf: layer.renderTokens.filter { seenTokens.insert($0).inserted })
            }
            if let soloId, layer.matches(id: soloId), soloLayer == nil || layer.solo {
                soloLayer = layer
            }
        }
        plan.soloTokens = soloLayer?.renderTokens ?? []
        return plan
    }
}

func layerHierarchyAddress(prefix: String, ordinal: Int, dynamicParent: Bool) -> String {
    if prefix.isEmpty { return ordinal < 10 ? "0\(ordinal)" : String(ordinal) }
    return dynamicParent ? "\(prefix)#\(ordinal)" : "\(prefix)-\(ordinal < 10 ? "0" : "")\(ordinal)"
}

public extension MotifLayer {
    var colorLightness: Double {
        guard parentId != nil else { return 58 }
        let ordinals = hierarchyAddress.split(whereSeparator: { $0 == "-" || $0 == "#" })
            .reversed().prefix { Int($0) != nil }
        let depth = max(0, ordinals.count - 1)
        return 58 + Double(min(depth * 7, 28))
    }
}

private extension MotifLayer {
    func matches(id: String) -> Bool {
        self.id == id || permanentId == id || domId == id
    }

    var renderTokens: [String] {
        if let runtimeToken { return [runtimeToken] }
        return kind == .dynamic ? children.flatMap(\.renderTokens) : []
    }
}

private struct LayerFrame {
    let navigationHint: String?
    let nodes: [RuntimeDOMLayerInput]
    let children: [Int?: [Int]]
    let names: [String: Int]
    let origins: [Int: OriginEntry]
    let originUses: [String: Int]
    let traceKeys: [String?]
    let anchored: Set<Int>
    let runtimeNodes: [Bool]
    let generatorKeys: [String?]
    let generatorUses: [String: Int]
    let models: [String: BridgeModelObject]
    let graph: BridgeSourceGraphSummary?

    private static let groups: Set<String> = ["g", "svg", "a", "switch"]
    private static let shapes: Set<String> = ["path", "circle", "ellipse", "rect", "line", "polyline", "polygon", "image", "use", "text"]
    private static let palette: [Double] = [265, 174, 12, 39, 200, 148, 335, 230]

    init(navigationHint: String?, inputs: [RuntimeDOMLayerInput], originTable: [OriginEntry], revision: String?,
         modelObjects: [BridgeModelObject], graph: BridgeSourceGraphSummary?) {
        self.navigationHint = navigationHint
        self.graph = graph
        var nodes: [RuntimeDOMLayerInput] = []
        var parents: [Int?] = []
        var pending: [(input: RuntimeDOMLayerInput, parent: Int?)] = inputs.reversed().map { ($0, nil) }
        while let (input, parent) = pending.popLast() {
            let index = nodes.count
            nodes.append(input)
            parents.append(parent)
            pending.append(contentsOf: input.children.reversed().map { ($0, index) })
        }
        let domIDs = Self.uniqueIndex(nodes.indices.compactMap { index in
            nodes[index].domId.map { ($0, index) }
        })
        for index in nodes.indices where parents[index] == nil {
            parents[index] = nodes[index].parentDomId.flatMap { domIDs[$0] }
        }
        var checked = Set<Int>()
        for index in nodes.indices where !checked.contains(index) {
            var path = Set<Int>()
            var cursor: Int? = index
            while let current = cursor, !checked.contains(current) {
                guard path.insert(current).inserted else {
                    parents[current] = nil
                    break
                }
                cursor = parents[current]
            }
            checked.formUnion(path)
        }
        children = Dictionary(grouping: nodes.indices) { parents[$0] }
        names = Self.counts(nodes.flatMap { Set($0.authoredNames) })
        let origins = Self.uniqueIndex(originTable.map { ($0.index, $0) })
        self.origins = origins
        runtimeNodes = nodes.map { $0.runtimeToken != nil || $0.bindingOrigin != nil }
        var calledDefinitions: [String: Set<Int>] = [:]
        for model in modelObjects {
            guard let definition = model.definition, let site = model.callsite else { continue }
            // A tag's own authored literal can be reported as a callsite inside the
            // enclosing render function. Only an external use establishes a caller.
            if site.file == definition.file && site.start >= definition.start && site.end <= definition.end { continue }
            calledDefinitions[definition.file, default: []].insert(definition.start)
        }
        var instanceKeys: [String?] = [], collections: [String?] = []
        var completeAnchors = Set<Int>()
        for i in nodes.indices {
            let input = nodes[i]
            let evidence = input.bindingOrigin
            let indices = ((input.originIndex ?? evidence?.index).map { [$0] } ?? []) + (evidence?.callsiteIndices ?? [])
            let chain = indices.compactMap { origins[$0] }
            guard let source = chain.first, chain.count == indices.count,
                  source.tag == nil || source.tag?.lowercased() == input.tag.lowercased(),
                  evidence == nil || (evidence?.revision == revision && source.index == evidence?.index) else {
                nodes[i].originIndex = nil
                nodes[i].bindingOrigin = nil
                instanceKeys.append(nil)
                collections.append(nil)
                continue
            }
            nodes[i].originIndex = source.index
            // A copied declaration cannot identify the surviving DOM object.
            if evidence?.reusedMarkup == true {
                instanceKeys.append(nil)
                collections.append(nil)
                continue
            }
            // A shared definition is not an instance if we missed its invocation.
            if evidence != nil, chain.count == 1, let start = source.fnStart,
               calledDefinitions[source.file]?.contains(start) == true {
                instanceKeys.append(nil)
                collections.append(nil)
                continue
            }
            // Bare positions may locate a declaration within this revision only.
            if chain.allSatisfy({ $0.stableKey?.isEmpty == false }) { completeAnchors.insert(i) }
            let keys = chain.compactMap { Self.traceKey($0, revision: revision) }
            let generator = chain.firstIndex { $0.inLoop == true || $0.generatorKey != nil }
            if let generator, keys.count == chain.count {
                let group = chain[generator].generatorKey ?? keys[generator]
                let callers = chain.indices.filter { $0 > generator && chain[$0].generatorKey == nil }
                collections.append(signature([group] + callers.map { keys[$0] }))
            } else {
                collections.append(nil)
            }
            // A repeated hit's DOM ordinal cannot identify a specific iteration after filtering or sorting.
            if let slot = evidence?.placementIndex, let placement = origins[slot],
               placement.tag == nil, let key = placement.stableKey, generator != nil,
               keys.count == chain.count, chain.filter({ $0.inLoop == true }).count == 1,
               evidence?.iterationIndex == nil {
                instanceKeys.append(signature(keys + ["record", key]))
            } else if let name = evidence?.keyAttribute, let value = input.svgAttrs?[name], !value.isEmpty,
               generator != nil, keys.count == chain.count, evidence?.iterationIndex == nil {
                instanceKeys.append(signature(keys + ["argument", name, value]))
            } else if let peer = evidence?.iterationIndex, peer >= 0, generator != nil, keys.count == chain.count {
                instanceKeys.append(signature(keys + ["iteration", String(peer)]))
            } else if generator == nil, evidence?.memberCount == nil, evidence?.iterationIndex == nil,
                      evidence != nil || input.runtimeToken == nil, keys.count == chain.count {
                instanceKeys.append(signature(keys))
            } else {
                instanceKeys.append(nil)
            }
        }
        self.nodes = nodes
        traceKeys = instanceKeys
        anchored = completeAnchors
        generatorKeys = collections
        generatorUses = Self.counts(collections.compactMap { $0 })
        originUses = Self.counts(instanceKeys.compactMap { $0 })
        models = Self.uniqueIndex(modelObjects.map { ($0.id, $0) })
    }

    private static func counts<Key: Hashable>(_ keys: [Key]) -> [Key: Int] {
        keys.reduce(into: [:]) { $0[$1, default: 0] += 1 }
    }

    private static func uniqueIndex<Key: Hashable, Value>(_ entries: [(Key, Value)]) -> [Key: Value] {
        let groups = Dictionary(grouping: entries, by: { $0.0 })
        return groups.compactMapValues { $0.count == 1 ? $0[0].1 : nil }
    }

    private static func traceKey(_ entry: OriginEntry, revision: String?) -> String? {
        guard !entry.file.isEmpty, entry.start >= 0, entry.end > entry.start else { return nil }
        if let key = entry.stableKey, !key.isEmpty { return signature("runtime-trace", entry.file, key) }
        // A source offset is meaningful only inside the revision that produced it.
        return signature("source-span", entry.file, revision ?? "", String(entry.start), String(entry.end))
    }

    func build(registry: inout PermanentIdentityRegistry, activeNodes: inout [String: String], rootHues: inout [String: Double],
               visibility: [String: Bool], locks: [String: Bool], soloId: String?,
               spatial: [ThreePresentation], program: ThreeProgram?) -> [MotifLayer] {
        var nextNodes: [String: String] = [:]
        var layers: [MotifLayer] = []
        var parents: [Int?] = []
        var layerChildren: [Int?: [Int]] = [:]
        var pending: [(indices: [Int], parent: Int?, trace: OriginEntry?)] = [(children[nil] ?? [], nil, nil)]
        while let (indices, parent, trace) = pending.popLast() {
            let siblings = makeSiblings(indices, parent: parent.map { layers[$0] }, trace: trace,
                                        registry: &registry, active: activeNodes, next: &nextNodes, rootHues: &rootHues)
            let newIndices = Array(layers.count..<(layers.count + siblings.count))
            layers.append(contentsOf: siblings.map(\.layer))
            parents.append(contentsOf: repeatElement(parent, count: siblings.count))
            layerChildren[parent] = newIndices
            for (index, sibling) in zip(newIndices, siblings).reversed() where !sibling.children.isEmpty {
                pending.append((sibling.children, index, sibling.trace))
            }
        }

        activeNodes = nextNodes
        if let program, !spatial.isEmpty {
            LayerEngine.integrate(spatial, program: program, layers: &layers, parents: &parents,
                                  children: &layerChildren, registry: &registry)
        }
        LayerEngine.resolveView(&layers, parents: parents, soloId: soloId, visibility: visibility, locks: locks)

        // Assemble children after their descendants without putting SVG depth on the call stack.
        for index in layers.indices.reversed() {
            let nested = (layerChildren[index] ?? []).map { layers[$0] }
            layers[index].children = nested
            if layers[index].kind == .dynamic, layers[index].rect == nil {
                layers[index].rect = union(nested.compactMap(\.rect))
            }
        }
        return (layerChildren[nil] ?? []).map { layers[$0] }
    }

    private func makeSiblings(_ siblings: [Int], parent: MotifLayer?, trace: OriginEntry?,
                              registry: inout PermanentIdentityRegistry,
                              active: [String: String], next: inout [String: String], rootHues: inout [String: Double])
        -> [(layer: MotifLayer, children: [Int], trace: OriginEntry?)] {
        var layers: [(layer: MotifLayer, children: [Int], trace: OriginEntry?)] = []
        let generators = Dictionary(grouping: siblings.indices.compactMap { index in
            generatorKeys[siblings[index]].map { ($0, index) }
        }, by: { $0.0 })
        var index = 0
        while index < siblings.count {
            let nodeIndex = siblings[index]
            let node = nodes[nodeIndex]
            let directTrace = node.originIndex.flatMap { origins[$0] }
            let nearestTrace = directTrace ?? trace
            // Only group siblings whose trace reaches the same loop and caller. Disjoint
            // runs stay separate so the virtual parent never changes paint order.
            let generator = generatorKeys[nodeIndex]
            var dynamicMembers: [Int]?
            if parent?.kind != .dynamic, let generator, let run = generators[generator],
               run.count > 1, run.first?.1 == index, run.last?.1 == index + run.count - 1 {
                let members = run.map { siblings[$0.1] }
                // Two consumers can present adjacent runs of the same loop.
                // Neither an output ordinal nor a shared source offset proves
                // which run owns an anonymous member.
                var seen = Set<String>()
                let proven = members.allSatisfy { index in
                    guard runtimeNodes[index] else { return true }
                    guard anchored.contains(index), let origin = nodes[index].bindingOrigin,
                          let key = traceKeys[index], originUses[key] == 1 else { return false }
                    if let iteration = origin.iterationIndex { return seen.insert("index:\(iteration)").inserted }
                    if let name = origin.keyAttribute, let value = nodes[index].svgAttrs?[name] {
                        return seen.insert(signature("argument", name, value)).inserted
                    }
                    return false
                }
                if proven { dynamicMembers = members }
            }
            let explicitName = dynamicMembers == nil ? node.authoredNames.first { names[$0] == 1 } : nil
            let kind: LayerKind
            if dynamicMembers != nil || (node.runtimeToken == nil && node.dynamicCount != nil) { kind = .dynamic }
            else if !node.children.isEmpty || children[nodeIndex] != nil || node.dataGroup != nil ||
                        node.dataCharacter != nil || node.dataCamera != nil || node.isCameraWrapper ||
                        Self.groups.contains(node.tag.lowercased()) { kind = .group }
            else if node.namespaceURI == "http://www.w3.org/1999/xhtml" { kind = .standalone }
            else { kind = Self.shapes.contains(node.tag.lowercased()) ? .standalone : .unverified }
            // An authored name is a lookup handle, not proof that a new DOM node
            // represents the same invocation as the previous frame.
            let uniqueTrace = traceKeys[nodeIndex].flatMap { originUses[$0] == 1 ? $0 : nil }
            let key: String?
            let stability: IdentityStability
            if dynamicMembers != nil, let generator {
                let scope = generatorUses[generator] == dynamicMembers?.count ? "" : parent?.permanentId ?? ""
                key = signature("generator", scope, generator)
                stability = .semantic
            } else if let uniqueTrace, anchored.contains(nodeIndex) {
                key = uniqueTrace
                stability = .semantic
            } else if !runtimeNodes[nodeIndex], let explicitName {
                key = signature("explicit", explicitName)
                stability = .explicit
            } else {
                key = nil
                stability = .structural
            }
            let role = kind == .dynamic || kind == .group ? "group" : parent?.kind == .dynamic ? "dynamic-member" : "instance"
            let permanentID: String
            if let key {
                // Labels can contain sampled text. The same late consumer may
                // first appear at a different playhead after reopening.
                let initial = signature(dynamicMembers == nil ? node.tag : "collection", key)
                permanentID = registry.register(key: key, representation: initial, role: role)
            } else {
                // Unproven identities live only as long as this specific WebKit node.
                // They never steal a neighbour's persistent registry key.
                let token = node.runtimeToken ?? UUID().uuidString
                var transient = PermanentIdentityRegistry()
                permanentID = active[token] ?? transient.register(key: token, initialRepresentation: signature(node.tag, node.label))
                next[token] = permanentID
            }
            let id = explicitName ?? (dynamicMembers == nil ? "layer:\(permanentID)" : "dynamic:\(permanentID)")
            let ordinal = layers.count + 1
            let prefix = parent?.hierarchyAddress ?? ""
            let address = layerHierarchyAddress(prefix: prefix, ordinal: ordinal, dynamicParent: parent?.kind == .dynamic)
            let hue: Double
            if let parent { hue = parent.colorHue }
            else if key == nil { hue = Self.palette[(ordinal - 1) % Self.palette.count] }
            else if let savedHue = rootHues[permanentID] { hue = savedHue }
            else {
                hue = Self.palette[rootHues.count % Self.palette.count]
                rootHues[permanentID] = hue
            }
            let mapping = sourceMapping(node, explicitName: explicitName, directTrace: directTrace, trace: nearestTrace,
                                        runtime: runtimeNodes[nodeIndex], uniqueTrace: uniqueTrace != nil,
                                        preferGenerator: kind == .dynamic || (parent?.kind == .dynamic && node.bindingOrigin == nil))
            let hasCrossFileDefinition = mapping.definition != nil && mapping.callsite != nil && mapping.definition?.file != mapping.callsite?.file
            let semanticRole: LayerSemanticRole
            if dynamicMembers != nil {
                semanticRole = .dynamicCollection
            } else if node.dataCharacter != nil || hasCrossFileDefinition {
                semanticRole = .definitionInstance
            } else if kind == .dynamic { semanticRole = .dynamicCollection }
            else if kind == .group { semanticRole = .compositeGroup }
            else if kind == .standalone && parent != nil { semanticRole = .groupChild }
            else { semanticRole = .independent }
            let compositing: LayerCompositing
            if dynamicMembers == nil {
                compositing = LayerCompositing(opacity: node.opacity ?? 1, blendMode: .parse(node.blendMode),
                                               maskRef: node.maskRef, clipPathRef: node.clipPathRef,
                                               sourceBacked: node.opacity != nil || node.blendMode != nil || node.maskRef != nil || node.clipPathRef != nil)
            } else {
                // The inferred collection has no SVG wrapper of its own.
                compositing = LayerCompositing(blendMode: .passThrough, sourceBacked: false)
            }
            let count = dynamicMembers?.count ?? node.dynamicCount
            let collectionTags = Set((dynamicMembers ?? []).map { nodes[$0].tag })
            let collectionName = collectionTags.count == 1 ? "Dynamic \(node.tag)" : "Dynamic " + collectionTags.sorted().joined(separator: " / ")
            let layer = MotifLayer(id: id, permanentId: permanentID, hierarchyAddress: address,
                                   domId: dynamicMembers == nil ? node.domId : nil,
                                   label: dynamicMembers == nil ? node.label : collectionName,
                                   kind: kind, stability: stability, parentId: parent?.id, children: [], dynamicCount: count,
                                   rect: dynamicMembers == nil ? node.rect : nil, colorHue: hue, mapping: mapping,
                                   semanticRole: semanticRole, compositing: compositing, tag: dynamicMembers == nil ? node.tag : "collection",
                                   elementPath: dynamicMembers == nil ? node.elementPath : nil,
                                   svgWorldMatrix: dynamicMembers == nil ? node.svgWorldMatrix : nil,
                                   svgParentMatrix: dynamicMembers == nil ? node.svgParentMatrix : nil,
                                   svgAttrs: dynamicMembers == nil ? node.svgAttrs : nil,
                                   renderedVisible: dynamicMembers == nil ? node.renderedVisible : nil,
                                   namespaceURI: dynamicMembers == nil ? node.namespaceURI : nil,
                                   runtimeToken: dynamicMembers == nil ? node.runtimeToken : nil,
                                   bindingOrigin: dynamicMembers == nil ? node.bindingOrigin : nil,
                                   computedStyles: dynamicMembers == nil ? node.computedStyles : [:],
                                   matchedStyles: dynamicMembers == nil ? node.matchedStyles : [:],
                                   runtimeAnimations: dynamicMembers == nil ? node.runtimeAnimations : [],
                                   runtimeSMIL: dynamicMembers == nil ? node.runtimeSMIL : nil)
            let childIndices = dynamicMembers ?? children[nodeIndex] ?? []
            layers.append((layer, childIndices, dynamicMembers == nil ? nearestTrace : trace))
            index += dynamicMembers?.count ?? 1
        }
        return layers
    }

    private func sourceMapping(_ node: RuntimeDOMLayerInput, explicitName: String?, directTrace: OriginEntry?,
                               trace: OriginEntry?, runtime: Bool, uniqueTrace: Bool, preferGenerator: Bool) -> SourceMapping {
        let sceneCandidate = select(navigationHint.flatMap { graph?.modeCandidates[$0] }, preferred: [trace?.file], by: \.file)
        let scene = valid(navigationHint.flatMap { graph?.modeDefinitions[$0] }) ?? valid(sceneCandidate)
        let directTag = directTrace.flatMap(originSpan)
        let traceFunction = trace.flatMap(functionSpan)
        let preferred = [directTrace?.file, scene?.file, trace?.file]
        let modeObj = navigationHint.flatMap { graph?.modeObjects[$0] }.flatMap { table in explicitName.flatMap { table[$0] } }
        let semObj = explicitName.flatMap { graph?.objectSemantics[$0] }
        let model = explicitName.flatMap { name in
            models[name] ?? node.authoredNames.lazy.filter { names[$0] == 1 }.compactMap { models[$0] }.first
        }
        let actor = explicitName.flatMap { name in
            select(graph?.actorCandidates[name], preferred: preferred, by: { $0.callsite?.file ?? $0.definition?.file })
        }
        let callsite = valid(modeObj?.callsite) ?? valid(model?.callsite) ?? valid(semObj?.callsite) ?? valid(actor?.callsite)
        let definition = valid(modeObj?.definition) ?? valid(model?.definition)
            ?? valid(semObj?.definition) ?? valid(actor?.definition)
        if runtime {
            // These are navigation spans. Only operation planners can attest to a
            // property, animation or structural edit on the bound instance.
            if let evidence = node.bindingOrigin, let directTag, uniqueTrace, !preferGenerator {
                let calls = (evidence.callsiteIndices ?? []).compactMap { origins[$0].flatMap(originSpan) }
                let verified = callsite.flatMap { site in
                    calls.contains { $0.file == site.file && $0.start == site.start && $0.end == site.end } ? site : nil
                }
                if let site = verified ?? (calls.count == 1 ? calls.first : nil) {
                    return mapping(.exact, tier: .callsite, kind: "runtime-trace", callsite: site,
                                   definition: traceFunction ?? directTag)
                }
                return mapping(.exact, tier: .tagOrExpression, kind: "runtime-trace", callsite: directTag)
            }
            if let target = traceFunction ?? trace.flatMap(originSpan) {
                return mapping(.dynamicParent, tier: .definitionOrGenerator, kind: "runtime-trace",
                               definition: target)
            }
            if let scene {
                return mapping(.dynamicParent, tier: .shotFunction, kind: "static", definition: scene)
            }
            return SourceMapping(status: .unmapped, precision: .unmapped)
        }
        if explicitName != nil, let callsite {
            return mapping(definition == nil ? .callsiteOnly : .exact, tier: .callsite, kind: "active",
                           callsite: callsite, definition: definition)
        }
        let matchingTag = directTrace?.tag.map { $0.lowercased() == node.tag.lowercased() } ?? true
        let matchingName = directTrace?.idAttr.map { node.authoredNames.contains($0) } ?? true
        if let directTag, let directTrace, matchingTag, matchingName,
           directTrace.inLoop != true, uniqueTrace, !preferGenerator {
            return mapping(.exact, tier: .tagOrExpression, kind: "runtime-trace", callsite: directTag,
                           definition: definition)
        }
        if let text = node.textContent, let location = valid(graph?.textLiterals[text]) ??
            select(graph?.textCandidates[text], preferred: preferred, by: \.file).flatMap(valid),
           preferred.compactMap({ $0 }).isEmpty || preferred.contains(location.file) {
            return mapping(.exact, tier: .tagOrExpression, kind: "static", callsite: location,
                           definition: definition)
        }
        let patterns = node.patternIds.compactMap { id in
            valid(graph?.patternDefinitions[id]) ??
            select(graph?.patternCandidates[id], preferred: preferred, by: \.file).flatMap(valid)
        }
        if let pattern = patterns.first, patterns.allSatisfy({ $0 == pattern }) {
            return mapping(.exact, tier: .tagOrExpression, kind: "static", callsite: pattern)
        }
        if let model, definition == nil, let file = model.file, let start = model.start,
           let end = model.end, let target = valid(SourceLocation(file: file, start: start, end: end)) {
            return mapping(.exact, tier: .tagOrExpression, kind: "static", callsite: target)
        }
        if let definition {
            return mapping(.definitionOnly, tier: .definitionOrGenerator, kind: "active", definition: definition)
        }
        // A loop or inferred parent establishes where the element is generated, not an editable instance.
        if let directTag, matchingTag, matchingName, directTrace?.inLoop != true, !preferGenerator {
            return mapping(.dynamicParent, tier: .tagOrExpression, kind: "runtime-trace", callsite: directTag,
                           definition: traceFunction, reason: "The traced tag does not identify a single instance.")
        }
        let generator = select(navigationHint.flatMap { graph?.dynamicGenerators[$0] }, preferred: preferred, by: \.file).flatMap(valid)
        if let target = traceFunction ?? (preferGenerator ? generator : nil) ?? trace.flatMap(originSpan) {
            return mapping(.dynamicParent, tier: .definitionOrGenerator, kind: trace == nil ? "static" : "runtime-trace",
                           definition: target, reason: "Only the generating source can be located.")
        }
        if let scene {
            return mapping(.dynamicParent, tier: .shotFunction, kind: "static", definition: scene,
                           reason: "Only the enclosing scene function can be located.")
        }
        let verifiedFiles = [trace?.file, model?.file, model?.callsite?.file, model?.definition?.file,
                             actor?.callsite?.file, actor?.definition?.file, navigationHint.flatMap { graph?.modeDefinitions[$0] }?.file, sceneCandidate?.file]
        if let file = verifiedFiles.compactMap({ $0 }).first(where: { !$0.isEmpty }) {
            let target = SourceLocation(file: file, start: 0, end: 0, line: 1, column: 1,
                                        label: file.split(separator: "/").last.map(String.init))
            return mapping(.dynamicParent, tier: .verifiedFile, kind: trace == nil ? "static" : "runtime-trace",
                           definition: target, reason: "The source file is known but no source range is verified.")
        }
        return SourceMapping(status: .unmapped, precision: .unmapped, locatable: false,
                             reason: "No verified source mapping is available.")
    }

    private func mapping(_ status: MappingStatus, tier: FallbackTier, kind: String,
                         callsite: SourceLocation? = nil, definition: SourceLocation? = nil,
                         reason: String? = nil) -> SourceMapping {
        let labels = ["Source tag or expression", "Call site", "Definition or generator", "Scene function", "Verified file"]
        return SourceMapping(status: status, precision: status == .dynamicParent ? .indirect : .exact,
                             sourceKind: kind, fallbackTier: tier, fallbackLabel: labels[tier.rawValue - 1],
                             locatable: true, callsite: callsite, definition: definition, reason: reason)
    }

    private func valid(_ location: SourceLocation?) -> SourceLocation? {
        guard let location, !location.file.isEmpty, location.start >= 0, location.end > location.start else { return nil }
        return location
    }

    private func originSpan(_ entry: OriginEntry) -> SourceLocation? {
        valid(SourceLocation(file: entry.file, start: entry.start, end: entry.end,
                             line: entry.line > 0 ? entry.line : nil, column: entry.column > 0 ? entry.column : nil,
                             label: entry.tag.map { "<\($0)>" }))
    }

    private func functionSpan(_ entry: OriginEntry) -> SourceLocation? {
        guard let start = entry.fnStart, let end = entry.fnEnd else { return nil }
        return valid(SourceLocation(file: entry.file, start: start, end: end,
                                    line: entry.fnLine, column: 1, label: entry.fnName))
    }

    private func select<Value>(_ candidates: [Value]?, preferred: [String?],
                               by file: (Value) -> String?) -> Value? {
        guard let candidates else { return nil }
        if candidates.count == 1 { return candidates.first }
        for path in preferred.compactMap({ $0 }) {
            let matches = candidates.filter { file($0) == path }
            if matches.count == 1 { return matches.first }
        }
        return nil
    }

    private func union(_ rects: [LayerRect]) -> LayerRect? {
        guard let first = rects.first else { return nil }
        let left = rects.reduce(first.x) { min($0, $1.x) }
        let top = rects.reduce(first.y) { min($0, $1.y) }
        let right = rects.reduce(first.x + first.width) { max($0, $1.x + $1.width) }
        let bottom = rects.reduce(first.y + first.height) { max($0, $1.y + $1.height) }
        return LayerRect(x: left, y: top, width: right - left, height: bottom - top,
                         pivotX: (left + right) / 2, pivotY: (top + bottom) / 2)
    }
}

private extension RuntimeDOMLayerInput {
    var authoredNames: [String] {
        [motifId, domId, dataLayer, dataGroup, dataCharacter, dataCamera, dataMotionId, dataTrack].compactMap { value in
            guard let value, !value.isEmpty else { return nil }
            return value
        }
    }
}

private func signature(_ fields: String...) -> String { signature(fields) }

private func signature(_ fields: [String]) -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = .withoutEscapingSlashes
    // An array of Swift strings has no JSON encoding failure cases.
    return String(decoding: try! encoder.encode(fields), as: UTF8.self)
}

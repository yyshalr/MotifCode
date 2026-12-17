import Foundation

// Tree algorithms adapted from PhotoCraft (storytold/photocraft, dd5bf443).
// See the MIT notice at the end of this file.
public enum LayerTreeError: Error, Sendable, Equatable {
    case layerNotFound(String)
    case maxGroupDepthExceeded(Int)
    case cannotMoveIntoDescendant(layerId: String, targetParentId: String)
    case emptySelection
    case notAGroup(String)
    case invalidName
}

public struct LayerTreeIndex: Sendable {
    public static let maxGroupDepth = 100

    private struct Entry: Sendable {
        let path: [Int]
        let parent: String?
    }

    private let entries: [String: Entry]

    public init(layers: [MotifLayer]) {
        var entries: [String: Entry] = [:]
        var pending: [(layer: MotifLayer, path: [Int], parentId: String?)] = layers.indices.reversed().map {
            (layers[$0], [$0], nil)
        }
        while let (layer, path, parentId) = pending.popLast() {
            if entries[layer.id] == nil { entries[layer.id] = Entry(path: path, parent: parentId) }
            for slot in layer.children.indices.reversed() {
                pending.append((layer.children[slot], path + [slot], layer.id))
            }
        }
        self.entries = entries
    }

    public func path(for id: String) -> [Int]? { entries[id]?.path }

    public func parent(of id: String) -> String? { entries[id]?.parent }

    public func depth(of id: String) -> Int? { entries[id].map { $0.path.count - 1 } }

    public func isAncestor(_ ancestorId: String, of descendantId: String) -> Bool {
        guard let ancestor = path(for: ancestorId), let descendant = path(for: descendantId) else { return false }
        return ancestor.count < descendant.count && descendant.starts(with: ancestor)
    }

    public func roots(of ids: [String]) -> [String] {
        let ordered = ids.compactMap { id in path(for: id).map { (path: $0, id: id) } }
            .sorted { $0.path.lexicographicallyPrecedes($1.path) }
        var roots: [String] = []
        var previous: [Int] = []
        for item in ordered {
            if !previous.isEmpty && item.path.starts(with: previous) { continue }
            roots.append(item.id)
            previous = item.path
        }
        return roots
    }

    public func flattenedDisplayOrder(layers: [MotifLayer], expandedIds: Set<String>) -> [String] {
        var rows: [String] = []
        var pending = layers
        while let layer = pending.popLast() {
            rows.append(layer.id)
            if expandedIds.contains(layer.id) { pending.append(contentsOf: layer.children) }
        }
        return rows
    }

    fileprivate func requirePath(for id: String) throws -> [Int] {
        guard let path = path(for: id) else { throw LayerTreeError.layerNotFound(id) }
        return path
    }

    fileprivate func selectionPaths(for ids: [String], rootsOnly: Bool = true) throws -> [[Int]] {
        guard !ids.isEmpty else { throw LayerTreeError.emptySelection }
        let paths = try ids.map(requirePath)
        if rootsOnly { return roots(of: ids).compactMap { path(for: $0) } }
        return Array(Set(paths))
    }
}

public struct LayerSelectionState: Sendable, Equatable {
    public var primaryId: String?
    public var selectedIds: Set<String>

    public init(primaryId: String? = nil, selectedIds: Set<String> = []) {
        self.primaryId = primaryId
        self.selectedIds = selectedIds
        if let primaryId { self.selectedIds.insert(primaryId) }
    }

    public mutating func selectSingle(_ id: String) {
        primaryId = id
        selectedIds = [id]
    }

    public mutating func toggle(_ id: String) {
        if selectedIds.insert(id).inserted {
            primaryId = id
        } else {
            selectedIds.remove(id)
            if primaryId == id { primaryId = selectedIds.min() }
        }
    }

    public mutating func selectRange(to id: String, displayOrder: [String]) {
        guard let end = displayOrder.firstIndex(of: id) else { return }
        guard let primaryId, let start = displayOrder.firstIndex(of: primaryId) else {
            selectSingle(id)
            return
        }
        selectedIds = Set(displayOrder[min(start, end)...max(start, end)])
    }

    public mutating func clear() {
        primaryId = nil
        selectedIds.removeAll()
    }

    public func rootSelection(in layers: [MotifLayer]) -> [String] {
        LayerTreeIndex(layers: layers).roots(of: Array(selectedIds))
    }
}

public enum LayerTreeOperations {
    public static func createLayer(
        in layers: inout [MotifLayer], label: String, id: String, parentId: String? = nil,
        at index: Int? = nil, kind: LayerKind = .standalone, compositing: LayerCompositing = LayerCompositing(),
        registry: inout PermanentIdentityRegistry
    ) throws -> MotifLayer {
        let tree = LayerTreeIndex(layers: layers)
        let label = try validatedLabel(label)
        try validateNewID(id, in: tree)
        let parentPath = try parentId.map(tree.requirePath) ?? []
        let parent = parentId.map { _ in layers[layerAt: parentPath[...]] }
        if let parent, !acceptsChildren(parent) { throw LayerTreeError.notAGroup(parent.id) }
        try validateDepth(parentPath.count)

        let layer = makeLayer(id: id, label: label, kind: kind, parent: parent,
                              compositing: compositing, registry: &registry)
        let count = layers[childrenAt: parentPath[...]].count
        let slot = min(max(index ?? count, 0), count)
        layers[childrenAt: parentPath[...]].insert(layer, at: slot)
        refreshHierarchyAddresses(in: &layers)
        return layers[layerAt: (parentPath + [slot])[...]]
    }

    public static func deleteLayers(in layers: inout [MotifLayer], ids: [String]) throws -> [MotifLayer] {
        let paths = try LayerTreeIndex(layers: layers).selectionPaths(for: ids)
        let removed = take(paths, from: &layers)
        refreshHierarchyAddresses(in: &layers)
        return removed
    }

    public static func duplicateLayers(
        in layers: inout [MotifLayer], ids: [String], registry: inout PermanentIdentityRegistry
    ) throws -> [MotifLayer] {
        let paths = try LayerTreeIndex(layers: layers).selectionPaths(for: ids)
        var usedIds: Set<String> = []
        var usedLabels: Set<String> = []
        var pending = layers
        while let layer = pending.popLast() {
            usedIds.insert(layer.id)
            usedLabels.insert(layer.label)
            pending.append(contentsOf: layer.children)
        }

        func clone(_ copy: inout MotifLayer) {
            copy.id = unique(copy.id + "-copy", separator: "-", in: &usedIds)
            copy.label = unique(copy.label + " copy", separator: " ", in: &usedLabels)
            copy.permanentId = registry.clone(from: copy.permanentId, newRepresentation: copy.id)
            // A local copy has no source span until the source bridge inserts it.
            copy.domId = nil
            copy.mapping = SourceMapping(status: .unmapped, precision: .unmapped)
            copy.compositing.sourceBacked = false
            for slot in copy.children.indices { clone(&copy.children[slot]) }
        }

        var copies = paths.map { layers[layerAt: $0[...]] }
        for slot in copies.indices { clone(&copies[slot]) }
        for (path, copy) in zip(paths, copies).reversed() {
            layers[childrenAt: path.dropLast()].insert(copy, at: path[path.count - 1] + 1)
        }
        refreshHierarchyAddresses(in: &layers)
        let result = LayerTreeIndex(layers: layers)
        return try copies.map { layers[layerAt: try result.requirePath(for: $0.id)[...]] }
    }

    public static func renameLayer(in layers: inout [MotifLayer], id: String, newLabel: String) throws {
        let label = try validatedLabel(newLabel)
        let path = try LayerTreeIndex(layers: layers).requirePath(for: id)
        layers[layerAt: path[...]].label = label
    }

    /// The target index is an insertion gap in the original bottom-to-top sibling list.
    public static func reorderLayers(
        in layers: inout [MotifLayer], ids: [String], targetParentId: String?, targetIndex: Int
    ) throws {
        let tree = LayerTreeIndex(layers: layers)
        let paths = try tree.selectionPaths(for: ids)
        let parentPath = try targetParentId.map(tree.requirePath) ?? []
        if let targetParentId {
            if let enclosing = paths.first(where: { parentPath.starts(with: $0) }) {
                throw LayerTreeError.cannotMoveIntoDescendant(
                    layerId: layers[layerAt: enclosing[...]].id, targetParentId: targetParentId
                )
            }
            guard acceptsChildren(layers[layerAt: parentPath[...]]) else {
                throw LayerTreeError.notAGroup(targetParentId)
            }
        }
        try validateDepth(for: paths, in: layers, at: parentPath.count)
        let count = layers[childrenAt: parentPath[...]].count
        let gap = min(max(targetIndex, 0), count)
        let destination = pathAfterRemoving(paths, destination: parentPath + [gap])
        let moved = take(paths, from: &layers).map { placed($0, parentId: targetParentId) }
        layers[childrenAt: destination.dropLast()].insert(contentsOf: moved, at: destination[parentPath.count])
        refreshHierarchyAddresses(in: &layers)
    }

    public static func reverseOrder(in layers: inout [MotifLayer], ids: [String]) throws {
        let tree = LayerTreeIndex(layers: layers)
        let paths = try tree.selectionPaths(for: ids)
        guard paths.count >= 2 else { throw LayerTreeError.emptySelection }
        let selected = paths.map { layers[layerAt: $0[...]] }
        // Selection roots occupy disjoint slots, even when the slots are in different groups.
        for (path, layer) in zip(paths, selected.reversed()) {
            let parentId = path.count > 1 ? layers[layerAt: path.dropLast()].id : nil
            layers[layerAt: path[...]] = placed(layer, parentId: parentId)
        }
        refreshHierarchyAddresses(in: &layers)
    }

    public static func groupLayers(
        in layers: inout [MotifLayer], ids: [String], groupId: String, groupLabel: String,
        registry: inout PermanentIdentityRegistry
    ) throws -> MotifLayer {
        let tree = LayerTreeIndex(layers: layers)
        let paths = try tree.selectionPaths(for: ids)
        let label = try validatedLabel(groupLabel)
        try validateNewID(groupId, in: tree)
        guard let top = paths.last, let topSlot = top.last else { throw LayerTreeError.emptySelection }
        let parentPath = top.dropLast()
        let parent = parentPath.isEmpty ? nil : layers[layerAt: parentPath]
        try validateDepth(for: paths, in: layers, at: top.count)
        let destination = pathAfterRemoving(paths, destination: parentPath + [topSlot + 1])
        var group = makeLayer(id: groupId, label: label, kind: .group, parent: parent,
                              compositing: LayerCompositing(blendMode: .passThrough), registry: &registry)
        group.children = take(paths, from: &layers).map { placed($0, parentId: groupId) }
        layers[childrenAt: destination.dropLast()].insert(group, at: destination[parentPath.count])
        refreshHierarchyAddresses(in: &layers)
        return layers[layerAt: destination[...]]
    }

    public static func ungroupLayer(in layers: inout [MotifLayer], groupId: String) throws -> [String] {
        let tree = LayerTreeIndex(layers: layers)
        let path = try tree.requirePath(for: groupId)
        let group = layers[layerAt: path[...]]
        guard group.kind == .group else { throw LayerTreeError.notAGroup(groupId) }
        let children = group.children.map { placed($0, parentId: tree.parent(of: groupId)) }
        let slot = path[path.count - 1]
        layers[childrenAt: path.dropLast()].replaceSubrange(slot...slot, with: children)
        refreshHierarchyAddresses(in: &layers)
        return children.map(\.id)
    }

    public static func setCompositing(
        in layers: inout [MotifLayer], ids: [String], opacity: Double? = nil, blendMode: LayerBlendMode? = nil,
        maskRef: String?? = nil, clipPathRef: String?? = nil
    ) throws {
        try edit(&layers, ids: ids) { layer in
            if let opacity { layer.compositing.opacity = opacity }
            if let blendMode { layer.compositing.blendMode = blendMode }
            if let maskRef { layer.compositing.maskRef = maskRef }
            if let clipPathRef { layer.compositing.clipPathRef = clipPathRef }
        }
    }

    public static func setLocks(in layers: inout [MotifLayer], ids: [String], locks: LayerLocks) throws {
        try edit(&layers, ids: ids) { $0.locks = locks }
    }

    public static func setLabelColor(in layers: inout [MotifLayer], ids: [String], color: LayerLabelColor) throws {
        try edit(&layers, ids: ids) { $0.labelColor = color }
    }

    public static func refreshHierarchyAddresses(in layers: inout [MotifLayer]) {
        func refresh(_ siblings: inout [MotifLayer], prefix: String, parentId: String?, dynamicParent: Bool) {
            for slot in siblings.indices {
                let address = layerHierarchyAddress(prefix: prefix, ordinal: slot + 1, dynamicParent: dynamicParent)
                siblings[slot].parentId = parentId
                siblings[slot].hierarchyAddress = address
                let id = siblings[slot].id
                let dynamic = siblings[slot].kind == .dynamic
                refresh(&siblings[slot].children, prefix: address, parentId: id, dynamicParent: dynamic)
            }
        }
        refresh(&layers, prefix: "", parentId: nil, dynamicParent: false)
    }

    private static func edit(
        _ layers: inout [MotifLayer], ids: [String], apply: (inout MotifLayer) -> Void
    ) throws {
        let paths = try LayerTreeIndex(layers: layers).selectionPaths(for: ids, rootsOnly: false)
        for path in paths { apply(&layers[layerAt: path[...]]) }
    }

    private static func validatedLabel(_ label: String) throws -> String {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw LayerTreeError.invalidName }
        return trimmed
    }

    private static func validateNewID(_ id: String, in tree: LayerTreeIndex) throws {
        guard try validatedLabel(id) == id, tree.path(for: id) == nil else { throw LayerTreeError.invalidName }
    }

    private static func validateDepth(_ depth: Int) throws {
        guard depth <= LayerTreeIndex.maxGroupDepth else {
            throw LayerTreeError.maxGroupDepthExceeded(LayerTreeIndex.maxGroupDepth)
        }
    }

    private static func validateDepth(for paths: [[Int]], in layers: [MotifLayer], at depth: Int) throws {
        var pending = paths.map { (layer: layers[layerAt: $0[...]], depth: depth) }
        while let item = pending.popLast() {
            try validateDepth(item.depth)
            pending.append(contentsOf: item.layer.children.map { ($0, item.depth + 1) })
        }
    }

    private static func acceptsChildren(_ layer: MotifLayer) -> Bool {
        layer.kind == .group || layer.kind == .dynamic || !layer.children.isEmpty
    }

    private static func makeLayer(
        id: String, label: String, kind: LayerKind, parent: MotifLayer?,
        compositing: LayerCompositing, registry: inout PermanentIdentityRegistry
    ) -> MotifLayer {
        let role: LayerSemanticRole = switch kind {
        case .group: .compositeGroup
        case .dynamic: .dynamicCollection
        default: parent == nil ? .independent : .groupChild
        }
        return MotifLayer(
            id: id, permanentId: registry.registerLayer(id: id, label: label, kind: kind),
            hierarchyAddress: "", domId: id, label: label, kind: kind, stability: .explicit, parentId: parent?.id,
            colorHue: parent?.colorHue ?? 0, mapping: SourceMapping(status: .unmapped, precision: .unmapped),
            semanticRole: role, compositing: compositing
        )
    }

    private static func placed(_ layer: MotifLayer, parentId: String?) -> MotifLayer {
        var layer = layer
        if layer.semanticRole == .independent || layer.semanticRole == .groupChild {
            layer.semanticRole = parentId == nil ? .independent : .groupChild
        }
        return layer
    }

    private static func take(_ paths: [[Int]], from layers: inout [MotifLayer]) -> [MotifLayer] {
        var removed: [MotifLayer] = []
        // Removing in reverse paint order keeps the paths of the remaining roots valid.
        for path in paths.reversed() {
            removed.append(layers[childrenAt: path.dropLast()].remove(at: path[path.count - 1]))
        }
        return Array(removed.reversed())
    }

    private static func pathAfterRemoving(_ paths: [[Int]], destination: [Int]) -> [Int] {
        var adjusted = destination
        // A removed sibling can shift the destination's parent as well as its final slot.
        for path in paths {
            let level = path.count - 1
            if destination.indices.contains(level), path[level] < destination[level],
               path.dropLast().elementsEqual(destination.prefix(level)) {
                adjusted[level] -= 1
            }
        }
        return adjusted
    }

    private static func unique(_ base: String, separator: String, in names: inout Set<String>) -> String {
        var name = base
        var suffix = 2
        while !names.insert(name).inserted {
            name = "\(base)\(separator)\(suffix)"
            suffix += 1
        }
        return name
    }
}

private extension Array where Element == MotifLayer {
    subscript(layerAt path: ArraySlice<Int>) -> MotifLayer {
        get {
            // Don't retain a full layer (including runtime observations) on
            // the thread stack at each level of a deeply nested composition.
            var siblings = self
            for slot in path.dropLast() { siblings = siblings[slot].children }
            return siblings[path[path.index(before: path.endIndex)]]
        }
        _modify {
            let slot = path[path.startIndex]
            if path.count == 1 {
                yield &self[slot]
            } else {
                yield &self[slot].children[layerAt: path.dropFirst()]
            }
        }
    }

    subscript(childrenAt path: ArraySlice<Int>) -> [MotifLayer] {
        get { path.isEmpty ? self : self[layerAt: path].children }
        _modify {
            if path.isEmpty {
                yield &self
            } else {
                yield &self[layerAt: path].children
            }
        }
    }
}

/*
MIT License

Copyright (c) 2026 ArtCraft Team and the PhotoCraft contributors

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
*/

import MotifCore
import Testing

@Suite struct LayerTreeOperationsTests {
    @Test func indexFindsPathsAndVisibleRows() {
        let layers = [
            layer("floor"),
            layer("group", kind: .group, children: [
                layer("low"),
                layer("nested", kind: .group, children: [layer("leaf")]),
                layer("high")
            ]),
            layer("ceiling")
        ]
        let index = LayerTreeIndex(layers: layers)

        #expect(index.path(for: "leaf") == [1, 1, 0])
        #expect(index.path(for: "ceiling") == [2])
        #expect(index.parent(of: "leaf") == "nested")
        #expect(index.parent(of: "group") == nil)
        #expect(index.depth(of: "leaf") == 2)
        #expect(index.depth(of: "floor") == 0)
        #expect(index.path(for: "missing") == nil)
        #expect(index.depth(of: "missing") == nil)
        #expect(index.isAncestor("group", of: "leaf"))
        #expect(!index.isAncestor("group", of: "group"))
        #expect(!index.isAncestor("high", of: "leaf"))
        #expect(index.roots(of: ["leaf", "ceiling", "group", "high", "floor", "group", "missing"])
                == ["floor", "group", "ceiling"])
        #expect(index.roots(of: ["leaf", "high", "low", "leaf"]) == ["low", "leaf", "high"])
        #expect(index.flattenedDisplayOrder(layers: layers, expandedIds: ["nested"])
                == ["ceiling", "group", "floor"])
        #expect(index.flattenedDisplayOrder(layers: layers, expandedIds: ["group"])
                == ["ceiling", "group", "high", "nested", "low", "floor"])
        #expect(index.flattenedDisplayOrder(layers: layers, expandedIds: ["group", "nested"])
                == ["ceiling", "group", "high", "nested", "leaf", "low", "floor"])
    }

    @Test func selectionUsesVisibleOrderAndKeepsItsRangeAnchor() {
        let layers = [
            layer("floor"),
            layer("group", kind: .group, children: [layer("low"), layer("high")]),
            layer("ceiling")
        ]
        let order = LayerTreeIndex(layers: layers).flattenedDisplayOrder(layers: layers, expandedIds: ["group"])
        var selection = LayerSelectionState()
        selection.selectSingle("low")
        #expect(selection.primaryId == "low")
        #expect(selection.selectedIds == ["low"])

        selection.toggle("ceiling")
        #expect(selection.primaryId == "ceiling")
        #expect(selection.selectedIds == ["low", "ceiling"])
        selection.toggle("ceiling")
        #expect(selection.primaryId == "low")
        #expect(selection.selectedIds == ["low"])

        selection.selectRange(to: "ceiling", displayOrder: order)
        #expect(selection.primaryId == "low")
        #expect(selection.selectedIds == ["low", "high", "group", "ceiling"])
        #expect(selection.rootSelection(in: layers) == ["group", "ceiling"])
        selection.selectRange(to: "high", displayOrder: order)
        #expect(selection.selectedIds == ["low", "high"])

        selection.clear()
        #expect(selection.primaryId == nil)
        #expect(selection.selectedIds.isEmpty)
    }

    @Test func createRenameAndDeleteKeepIdentitiesAndRefreshAddresses() throws {
        var layers = [layer("floor")]
        var registry = PermanentIdentityRegistry()
        let group = try LayerTreeOperations.createLayer(
            in: &layers, label: "Group", id: "group", kind: .group, registry: &registry
        )
        let child = try LayerTreeOperations.createLayer(
            in: &layers, label: "Child", id: "child", parentId: group.id, at: 0,
            compositing: .init(opacity: 0.4), registry: &registry
        )
        #expect(child.parentId == group.id)
        #expect(child.semanticRole == .groupChild)
        #expect(child.compositing.opacity == 0.4)
        #expect(child.hierarchyAddress == "02-01")
        #expect(registry.exportDictionary()[child.permanentId] != nil)

        try LayerTreeOperations.renameLayer(in: &layers, id: child.id, newLabel: "Renamed")
        #expect(layers[1].children[0].label == "Renamed")
        #expect(layers[1].children[0].permanentId == child.permanentId)

        let removed = try LayerTreeOperations.deleteLayers(in: &layers, ids: ["child", "floor", "child"])
        #expect(removed.map(\.id) == ["floor", "child"])
        #expect(layers.map(\.id) == ["group"])
        #expect(layers[0].hierarchyAddress == "01")
        #expect(layers[0].permanentId == group.permanentId)

        let nested = try LayerTreeOperations.createLayer(
            in: &layers, label: "Nested", id: "nested", parentId: group.id, registry: &registry
        )
        let subtree = try LayerTreeOperations.deleteLayers(in: &layers, ids: [nested.id, group.id])
        #expect(subtree.map(\.id) == [group.id])
        #expect(subtree.first?.children.first?.permanentId == nested.permanentId)
        #expect(layers.isEmpty)
    }

    @Test func duplicateClonesSubtreesBesideEachSourceWithoutIdentityCollisions() throws {
        var registry = PermanentIdentityRegistry()
        var layers: [MotifLayer] = []
        let first = try LayerTreeOperations.createLayer(
            in: &layers, label: "First", id: "first", kind: .group, registry: &registry
        )
        let child = try LayerTreeOperations.createLayer(
            in: &layers, label: "Child", id: "child", parentId: first.id, registry: &registry
        )
        layers.append(layer("separator"))
        let last = try LayerTreeOperations.createLayer(
            in: &layers, label: "Last", id: "last", registry: &registry
        )
        let copies = try LayerTreeOperations.duplicateLayers(
            in: &layers, ids: [last.id, child.id, first.id, last.id], registry: &registry
        )
        try #require(copies.count == 2)
        let copiedChild = try #require(copies[0].children.first)
        #expect(layers.map(\.id) == [first.id, copies[0].id, "separator", last.id, copies[1].id])
        #expect(copiedChild.parentId == copies[0].id)
        #expect(copiedChild.hierarchyAddress == "02-01")
        #expect(copiedChild.id != child.id)
        #expect(copiedChild.label != child.label)
        #expect(copies[0].label != first.label)
        #expect(copies[1].label != last.label)
        #expect(layers[0].permanentId == first.permanentId)
        #expect(layers[0].children[0].permanentId == child.permanentId)
        #expect(layers[3].permanentId == last.permanentId)

        let permanentIds = [first, child, last, copies[0], copiedChild, copies[1]].map(\.permanentId)
        #expect(Set(permanentIds).count == permanentIds.count)
        let records = registry.exportDictionary()
        for id in permanentIds {
            #expect(id.utf8.count == 64)
            #expect(id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) })
            #expect(records[id]?.permanentId == id)
        }
        let secondCopies = try LayerTreeOperations.duplicateLayers(
            in: &layers, ids: [first.id], registry: &registry
        )
        let secondCopy = try #require(secondCopies.first)
        #expect(secondCopy.id != copies[0].id)
        #expect(secondCopy.label != copies[0].label)
        #expect(secondCopy.permanentId != copies[0].permanentId)
    }

    @Test func reorderAdjustsInsertionGapForRemovedSiblings() throws {
        var layers = [layer("a"), layer("b"), layer("c"), layer("d")]
        try LayerTreeOperations.reorderLayers(in: &layers, ids: ["a"], targetParentId: nil, targetIndex: 3)
        #expect(layers.map(\.id) == ["b", "c", "a", "d"])
        try LayerTreeOperations.reorderLayers(in: &layers, ids: ["d"], targetParentId: nil, targetIndex: 0)
        #expect(layers.map(\.id) == ["d", "b", "c", "a"])
        try LayerTreeOperations.reorderLayers(in: &layers, ids: ["c", "d"], targetParentId: nil, targetIndex: 4)
        #expect(layers.map(\.id) == ["b", "a", "d", "c"])
        #expect(layers.map(\.hierarchyAddress) == ["01", "02", "03", "04"])
    }

    @Test func reparentRefreshesDynamicAddressesAndRejectsCyclesAtomically() throws {
        var layers = [
            layer("moving"),
            layer("dynamic", kind: .dynamic, children: [layer("existing")]),
            layer("outer", kind: .group, children: [layer("inner", kind: .group)])
        ]
        try LayerTreeOperations.reorderLayers(
            in: &layers, ids: ["moving"], targetParentId: "dynamic", targetIndex: 0
        )
        #expect(layers[0].children.map(\.id) == ["moving", "existing"])
        #expect(layers[0].children.map(\.hierarchyAddress) == ["01#1", "01#2"])
        #expect(layers[0].children[0].parentId == "dynamic")
        #expect(layers[0].children[0].permanentId == "identity-moving")

        let original = layers
        for targetId in ["outer", "inner"] {
            #expect(throws: LayerTreeError.cannotMoveIntoDescendant(layerId: "outer", targetParentId: targetId)) {
                try LayerTreeOperations.reorderLayers(
                    in: &layers, ids: ["inner", "outer"], targetParentId: targetId, targetIndex: 0
                )
            }
            #expect(layers == original)
        }
    }

    @Test func depthLimitAllowsDepth100AndRejectsDeeperMutations() throws {
        let depth = LayerTreeIndex.maxGroupDepth
        #expect(depth == 100)
        let lastGroup = layer("deepest", kind: .group)
        let root = (0..<(depth - 1)).reversed().reduce(lastGroup) { child, ordinal in
            layer("ancestor-\(ordinal)", kind: .group, children: [child])
        }
        var layers = [root, layer("moving", kind: .group, children: [layer("moving-child")])]
        var registry = PermanentIdentityRegistry()
        let deepest = try LayerTreeOperations.createLayer(
            in: &layers, label: "Limit", id: "limit", parentId: lastGroup.id, registry: &registry
        )
        #expect(LayerTreeIndex(layers: layers).depth(of: deepest.id) == depth)
        let original = layers
        let records = registry.exportDictionary()

        #expect(throws: LayerTreeError.maxGroupDepthExceeded(depth)) {
            try LayerTreeOperations.reorderLayers(
                in: &layers, ids: ["moving"], targetParentId: lastGroup.id, targetIndex: 0
            )
        }
        #expect(layers == original)
        #expect(throws: LayerTreeError.maxGroupDepthExceeded(depth)) {
            _ = try LayerTreeOperations.groupLayers(
                in: &layers, ids: [deepest.id], groupId: "too-deep", groupLabel: "Too Deep",
            registry: &registry
            )
        }
        #expect(layers == original)
        #expect(registry.exportDictionary() == records)

        let copies = try LayerTreeOperations.duplicateLayers(in: &layers, ids: [root.id], registry: &registry)
        #expect(copies.count == 1)
        #expect(LayerTreeIndex(layers: layers).depth(of: "limit-copy") == depth)
    }

    @Test func reverseWritesOnlyTheSelectedDisjointSlots() throws {
        var layers = [
            layer("a"),
            layer("keep"),
            layer("group", kind: .group, children: [layer("low"), layer("high")]),
            layer("top")
        ]
        try LayerTreeOperations.reverseOrder(in: &layers, ids: ["top", "high", "a", "a"])
        #expect(layers.map(\.id) == ["top", "keep", "group", "a"])
        #expect(layers[2].children.map(\.id) == ["low", "high"])
        try LayerTreeOperations.reverseOrder(in: &layers, ids: ["top", "high"])
        #expect(layers.map(\.id) == ["high", "keep", "group", "a"])
        #expect(layers[2].children.map(\.id) == ["low", "top"])
        #expect(layers[2].children[1].parentId == "group")
        #expect(layers[2].children[1].permanentId == "identity-top")
        #expect(layers[2].children[1].hierarchyAddress == "03-02")
    }

    @Test func contiguousGroupingRoundTripsPaintOrderAndAddresses() throws {
        var layers = [layer("floor"), layer("a"), layer("b"), layer("ceiling")]
        let originalIds = layers.map(\.id)
        let originalIdentities = layers.map(\.permanentId)
        var registry = PermanentIdentityRegistry()
        let group = try LayerTreeOperations.groupLayers(
            in: &layers, ids: ["b", "a", "b"], groupId: "group", groupLabel: "Group",
            registry: &registry
        )
        #expect(layers.map(\.id) == ["floor", "group", "ceiling"])
        #expect(group.children.map(\.id) == ["a", "b"])
        #expect(group.semanticRole == .compositeGroup)
        #expect(group.compositing.blendMode == .passThrough)
        #expect(group.hierarchyAddress == "02")
        #expect(group.children.map(\.hierarchyAddress) == ["02-01", "02-02"])
        #expect(group.children.allSatisfy { $0.parentId == group.id && $0.semanticRole == .groupChild })

        let lifted = try LayerTreeOperations.ungroupLayer(in: &layers, groupId: group.id)
        #expect(lifted == ["a", "b"])
        #expect(layers.map(\.id) == originalIds)
        #expect(layers.map(\.permanentId) == originalIdentities)
        #expect(layers.map(\.hierarchyAddress) == ["01", "02", "03", "04"])
        #expect(layers.allSatisfy { $0.parentId == nil && $0.semanticRole == .independent })
    }

    @Test func crossParentGroupingUsesTopmostSelectedSlot() throws {
        var layers = [
            layer("a"),
            layer("keep"),
            layer("upper", kind: .group, children: [layer("low"), layer("chosen"), layer("high")])
        ]
        var registry = PermanentIdentityRegistry()
        let group = try LayerTreeOperations.groupLayers(
            in: &layers, ids: ["chosen", "a"], groupId: "group", groupLabel: "Group",
            registry: &registry
        )
        #expect(layers.map(\.id) == ["keep", "upper"])
        #expect(layers[1].children.map(\.id) == ["low", "group", "high"])
        #expect(group.parentId == "upper")
        #expect(group.children.map(\.id) == ["a", "chosen"])

        _ = try LayerTreeOperations.ungroupLayer(in: &layers, groupId: group.id)
        #expect(layers[1].children.map(\.id) == ["low", "a", "chosen", "high"])
        #expect(layers[1].children.allSatisfy { $0.parentId == "upper" })
        #expect(layers[1].children[1].semanticRole == .groupChild)
    }

    @Test func propertyEditsReachSelectedDescendantsAndCanClearReferences() throws {
        var layers = [layer("parent", kind: .group, children: [layer("child")]), layer("untouched")]
        let selection = ["parent", "child"]
        try LayerTreeOperations.setCompositing(
            in: &layers, ids: selection, opacity: 2, blendMode: .multiply,
            maskRef: "url(#mask)", clipPathRef: "url(#clip)"
        )
        try LayerTreeOperations.setCompositing(
            in: &layers, ids: ["child"], opacity: -1, maskRef: .some(nil)
        )
        try LayerTreeOperations.setLocks(in: &layers, ids: selection, locks: .init(position: true))
        try LayerTreeOperations.setLabelColor(in: &layers, ids: selection, color: .magenta)

        let parent = layers[0]
        let child = parent.children[0]
        #expect(parent.compositing.opacity == 1)
        #expect(parent.compositing.maskRef == "url(#mask)")
        #expect(child.compositing.opacity == 0)
        #expect(child.compositing.blendMode == .multiply)
        #expect(child.compositing.maskRef == nil)
        #expect(child.compositing.clipPathRef == "url(#clip)")
        #expect(parent.locks.position && child.locks.position)
        #expect(parent.labelColor == .magenta && child.labelColor == .magenta)
        #expect(layers[1] == layer("untouched"))
    }

    @Test func invalidNamesAndSelectionsLeaveLayersAndRegistryUntouched() throws {
        var layers = [layer("a")]
        var registry = PermanentIdentityRegistry()
        let original = layers

        #expect(throws: LayerTreeError.invalidName) {
            try LayerTreeOperations.renameLayer(in: &layers, id: "a", newLabel: " \n ")
        }
        #expect(throws: LayerTreeError.notAGroup("a")) {
            _ = try LayerTreeOperations.ungroupLayer(in: &layers, groupId: "a")
        }
        #expect(throws: LayerTreeError.notAGroup("a")) {
            _ = try LayerTreeOperations.createLayer(
                in: &layers, label: "Child", id: "child", parentId: "a", registry: &registry
            )
        }
        #expect(throws: LayerTreeError.layerNotFound("missing")) {
            _ = try LayerTreeOperations.deleteLayers(in: &layers, ids: ["a", "missing"])
        }
        #expect(throws: LayerTreeError.layerNotFound("missing")) {
            try LayerTreeOperations.setLabelColor(in: &layers, ids: ["a", "missing"], color: .blue)
        }
        #expect(throws: LayerTreeError.emptySelection) {
            _ = try LayerTreeOperations.duplicateLayers(in: &layers, ids: [], registry: &registry)
        }
        #expect(layers == original)
        #expect(registry.exportDictionary().isEmpty)
    }

    @Test func refreshRepairsHierarchyMetadataWithoutChangingIdentity() {
        var layers = [
            layer("dynamic", kind: .dynamic, children: [
                layer("member", kind: .group, children: [layer("leaf")])
            ])
        ]
        LayerTreeOperations.refreshHierarchyAddresses(in: &layers)
        let dynamic = layers[0]
        let member = dynamic.children[0]
        let leaf = member.children[0]
        #expect(dynamic.hierarchyAddress == "01")
        #expect(member.hierarchyAddress == "01#1")
        #expect(leaf.hierarchyAddress == "01#1-01")
        #expect(member.parentId == dynamic.id && leaf.parentId == member.id)
        #expect([dynamic, member, leaf].map(\.permanentId) == ["identity-dynamic", "identity-member", "identity-leaf"])
    }


    private func layer(_ id: String, kind: LayerKind = .standalone, children: [MotifLayer] = []) -> MotifLayer {
        MotifLayer(
            id: id, permanentId: "identity-\(id)", hierarchyAddress: "stale",
            label: id, kind: kind, stability: .explicit, children: children,
            mapping: SourceMapping(status: .exact, precision: .exact)
        )
    }
}

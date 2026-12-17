import CryptoKit
import Foundation
import Testing
@testable import MotifCore

@Suite struct LayerEngineTests {
    @Test func permanentIDsSurviveMoveReorderAndPersistence() throws {
        var engine = LayerEngine()
        let first = engine.buildLayerTree(navigationHint: "S01", inputs: [
            .init(domId: "hero", tag: "path", label: "Hero"),
            .init(domId: "group", tag: "g", label: "Group")
        ])
        let permanentID = try #require(first.first?.permanentId)
        let moved = [RuntimeDOMLayerInput(domId: "group", tag: "g", label: "Group", children: [
            .init(domId: "new", tag: "circle", label: "New"),
            .init(domId: "hero", tag: "path", label: "Edited hero")
        ])]
        let movedTree = engine.buildLayerTree(navigationHint: "S01", inputs: moved)
        #expect(movedTree[0].children[1].permanentId == permanentID)
        #expect(movedTree[0].children[1].hierarchyAddress == "01-02")
        let exported = engine.identityRegistry.exportDictionary()
        var restored = LayerEngine(identityRegistry: PermanentIdentityRegistry(identities: exported))
        #expect(restored.buildLayerTree(navigationHint: "S01", inputs: moved)[0].children[1].permanentId == permanentID)
        #expect(engine.buildLayerTree(navigationHint: "S02", inputs: moved)[0].children[1].permanentId == permanentID)
    }

    @Test func archivedIdentityMigrationRequiresOneSourceBinding() {
        func legacy(_ letter: String, _ cue: String) -> PermanentIdentityRecord {
            PermanentIdentityRecord(permanentId: String(repeating: letter, count: 64),
                                    seed: letter, role: "instance", shot: cue, key: "consumption")
        }
        let a = legacy("a", "intro"), b = legacy("b", "verse")
        var single = PermanentIdentityRegistry(identities: [a.id: a])
        #expect(single.register(key: "consumption", initialRepresentation: "same") == a.id)
        var ambiguous = PermanentIdentityRegistry(identities: [a.id: a, b.id: b])
        let fresh = ambiguous.register(key: "consumption", initialRepresentation: "same")
        #expect(![a.id, b.id].contains(fresh))
        #expect(ambiguous.exportDictionary().count == 3)
        var restored = PermanentIdentityRegistry(identities: ambiguous.exportDictionary())
        #expect(restored.register(key: "consumption", initialRepresentation: "same") == fresh)
    }

    @Test func registryHashesRepresentationAndSeedAndAlwaysClones() throws {
        var registry = PermanentIdentityRegistry()
        let original = registry.register(key: "stable", initialRepresentation: "<path/>")
        let record = try #require(registry.exportDictionary()[original])
        let expected = SHA256.hash(data: Data(("<path/>" + record.seed).utf8))
        #expect(original == expected.map { String(format: "%02x", $0) }.joined())
        #expect(registry.register(key: "stable", initialRepresentation: "edited") == original)
        let definition = registry.register(key: "stable", initialRepresentation: "<path/>", isDefinition: true)
        let clone = registry.clone(from: original, newRepresentation: "<path/>")
        let secondClone = registry.clone(from: original, newRepresentation: "<path/>")
        #expect(Set([original, definition, clone, secondClone]).count == 4)
        var restored = PermanentIdentityRegistry(identities: registry.exportDictionary())
        #expect(restored.register(key: "stable", initialRepresentation: "edited", isDefinition: true) == definition)
    }

    @Test func tracedAnonymousLayerSurvivesReparentingAndDuplicateExplicitNamesDoNotStealIDs() {
        var engine = LayerEngine()
        let origin = OriginEntry(index: 42, file: "shape.js", start: 3, end: 19, line: 1, column: 4, tag: "custom", stableKey: "anonymous-shape")
        let anonymous = RuntimeDOMLayerInput(tag: "custom", label: "Original", originIndex: 42)
        let original = engine.buildLayerTree(navigationHint: "S01", inputs: [anonymous], originTable: [origin])[0]
        let moved = engine.buildLayerTree(navigationHint: "S01", inputs: [
            .init(domId: "group", tag: "g", label: "Group", children: [
                .init(tag: "custom", label: "Edited", originIndex: 42)
            ])
        ], originTable: [origin])[0].children[0]
        #expect(moved.kind == .unverified)
        #expect(moved.permanentId == original.permanentId)

        let explicit = RuntimeDOMLayerInput(domId: "named", tag: "path", label: "Named")
        let named = engine.buildLayerTree(navigationHint: "S01", inputs: [explicit])[0]
        let copies = engine.buildLayerTree(navigationHint: "S01", inputs: [explicit, explicit])
        #expect(Set(copies.map(\.permanentId)).count == 2)
        #expect(copies.allSatisfy { $0.permanentId != named.permanentId })
        #expect(engine.buildLayerTree(navigationHint: "S01", inputs: [explicit])[0].permanentId == named.permanentId)
    }

    @Test func anonymousReplacementAtSamePathNeverInheritsVisibility() {
        var engine = LayerEngine()
        let inputs = (0..<8).map { i in
            RuntimeDOMLayerInput(tag: "path", label: "shape", elementPath: [i], runtimeToken: "node-\(i)")
        }
        let original = engine.buildLayerTree(navigationHint: "A", inputs: inputs)
        #expect(original.count == 8)
        #expect(original.allSatisfy { $0.kind == .standalone })
        var moved = inputs
        moved[0].runtimeToken = "new-node"
        let result = engine.buildLayerTree(navigationHint: "A", inputs: moved,
                                           visibilityOverrides: [original[0].permanentId: false])
        #expect(result[0].permanentId != original[0].permanentId)
        #expect(result[0].visible)
        #expect(result[1].permanentId == original[1].permanentId)
        #expect(engine.identityRegistry.exportDictionary().isEmpty)
    }

    @Test func inlineSourceLocationsInsideTheRendererDoNotImplyAMissingCaller() {
        let model = BridgeModelObject(id: "banner", callsite: .init(file: "art.js", start: 31, end: 37),
                                      definition: .init(file: "art.js", start: 10, end: 88))
        let entry = OriginEntry(index: 0, file: "art.js", start: 20, end: 70, line: 2, column: 7, tag: "rect",
                                fnStart: 10, fnEnd: 88, stableKey: "opening")
        var engine = LayerEngine()
        let identities = ["a", "b"].map { token in
            let input = RuntimeDOMLayerInput(domId: "banner", tag: "rect", label: "Banner", originIndex: 0,
                                             runtimeToken: token, bindingOrigin: .init(index: 0, revision: token))
            return engine.buildLayerTree(navigationHint: "S", inputs: [input], originTable: [entry],
                                         traceRevision: token, modelObjects: [model])[0]
        }
        #expect(identities[0].stability == .semantic)
        #expect(identities[0].permanentId == identities[1].permanentId)
    }

    @Test func liveNamesAreHandlesWhileTracedBranchesOwnIdentityAndOverrides() {
        let table = [
            OriginEntry(index: 0, file: "draw.js", start: 14, end: 30, line: 1, column: 15, tag: "g",
                        fnStart: 0, fnEnd: 32, fnName: "draw", stableKey: "shared"),
            OriginEntry(index: 1, file: "scene.js", start: 40, end: 47, line: 2, column: 1, stableKey: "early"),
            OriginEntry(index: 2, file: "scene.js", start: 96, end: 103, line: 3, column: 1, stableKey: "late")
        ]
        let advertised = SourceLocation(file: "scene.js", start: 40, end: 47)
        let models = [BridgeModelObject(id: "actor", callsite: advertised)]
        func input(_ name: String, _ token: String, _ call: Int) -> RuntimeDOMLayerInput {
            .init(domId: name, tag: "g", label: "actor", originIndex: 0, elementPath: [1], runtimeToken: token,
                  bindingOrigin: .init(index: 0, revision: "rev", callsiteIndices: [call]))
        }
        var engine = LayerEngine()
        let early = engine.buildLayerTree(navigationHint: "A", inputs: [input("actor", "one", 1)],
                                          originTable: table, traceRevision: "rev", modelObjects: models)[0]
        #expect(early.mapping.callsite == advertised)
        #expect(early.mapping.definition?.file == "draw.js")
        #expect(early.runtimeOperable && early.canOperate("opacity") && early.mapping.locatable)
        #expect(early.stability == .semantic)
        let hidden = [early.permanentId: false, "actor": false]
        let locked = [early.permanentId: true, "actor": true]
        let late = engine.buildLayerTree(navigationHint: "A", inputs: [input("actor", "two", 2)],
                                         originTable: table, traceRevision: "rev", modelObjects: models,
                                         visibilityOverrides: hidden, lockOverrides: locked, soloId: early.permanentId)[0]
        #expect(late.id == early.id && late.permanentId != early.permanentId)
        #expect(late.visible && !late.locked && !late.solo)
        #expect(late.mapping.callsite?.start == 96)
        let registry = PermanentIdentityRegistry(identities: engine.identityRegistry.exportDictionary())
        var restored = LayerEngine(identityRegistry: registry)
        let both = restored.buildLayerTree(navigationHint: "A", inputs: [input("renamed", "three", 2), input("renamed", "four", 1)],
                                           originTable: table, traceRevision: "rev", visibilityOverrides: hidden,
                                           lockOverrides: locked)
        #expect(both.map(\.permanentId) == [late.permanentId, early.permanentId])
        #expect(both[0].runtimeOperable && !both[1].visible && both[1].locked)
    }

    @Test func unboundStaleAndRepeatedNamesCannotClaimAnInvocationOrOutliveTheirNode() {
        var engine = LayerEngine()
        let table = [OriginEntry(index: 0, file: "shared.js", start: 4, end: 20, line: 1, column: 5,
                                 tag: "g", fnStart: 0, fnEnd: 24, stableKey: "shared")]
        let models = [BridgeModelObject(id: "actor", callsite: .init(file: "other.js", start: 12, end: 50),
                                        definition: .init(file: "shared.js", start: 0, end: 24))]
        let missingCall = BridgeRuntimeOrigin(index: 0, revision: "rev", callsiteIndices: [7])
        let stale = BridgeRuntimeOrigin(index: 0, revision: "earlier")
        let repeated = BridgeRuntimeOrigin(index: 0, revision: "rev", memberIndex: 0, memberCount: 2)
        let definitionOnly = BridgeRuntimeOrigin(index: 0, revision: "rev")
        for evidence: BridgeRuntimeOrigin? in [nil, missingCall, stale, repeated, definitionOnly] {
            let name = UUID().uuidString
            var input = RuntimeDOMLayerInput(domId: "actor", tag: "g", label: "actor", elementPath: [0],
                                             runtimeToken: name, bindingOrigin: evidence)
            let first = engine.buildLayerTree(navigationHint: "S", inputs: [input], originTable: table,
                                              traceRevision: "rev", modelObjects: models)[0]
            #expect(first.stability == .structural && first.runtimeOperable)
            #expect(first.mapping.callsite == nil)
            let same = engine.buildLayerTree(navigationHint: "S", inputs: [input], originTable: table, traceRevision: "rev", modelObjects: models)[0]
            #expect(same.permanentId == first.permanentId)
            input.runtimeToken = UUID().uuidString
            let replacement = engine.buildLayerTree(navigationHint: "S", inputs: [input], originTable: table,
                                                    traceRevision: "rev", modelObjects: models, visibilityOverrides: [first.permanentId: false])[0]
            #expect(replacement.permanentId != first.permanentId && replacement.visible)
        }
        #expect(engine.identityRegistry.exportDictionary().isEmpty)
    }

    @Test func bareSourceOffsetsCannotBeReusedAcrossRevisions() {
        var engine = LayerEngine()
        let table = [OriginEntry(index: 0, file: "scene.svg", start: 5, end: 10, line: 1, column: 6, tag: "g")]
        func input(_ revision: String) -> RuntimeDOMLayerInput {
            .init(domId: "same", tag: "g", label: "group", runtimeToken: revision,
                  bindingOrigin: .init(index: 0, revision: revision))
        }
        let first = engine.buildLayerTree(navigationHint: "S", inputs: [input("one")], originTable: table, traceRevision: "one")[0]
        let later = engine.buildLayerTree(navigationHint: "S", inputs: [input("two")], originTable: table, traceRevision: "two")[0]
        #expect(first.permanentId != later.permanentId)
        #expect(first.bindingOrigin?.index == 0 && first.mapping.callsite?.start == 5)
        #expect(first.stability == .structural && engine.identityRegistry.exportDictionary().isEmpty)
    }

    @Test func generationRequiresMatchingLoopAndCallerAndRejectsStaleEvidence() throws {
        var engine = LayerEngine()
        let tags = ["circle", "path", "call", "call", "call", "call"]
        let origins = tags.indices.map { n in
            OriginEntry(index: n, file: "module.js", start: 1+n, end: 20+n, line: 1, column: n+2, tag: tags[n],
                        inLoop: n == 2 || n == 3, stableKey: "site-\(n)", generatorKey: n == 2 || n == 3 ? "loop" : nil)
        }
        func make(_ n: Int, _ caller: Int) -> RuntimeDOMLayerInput {
            let index = n % 2
            let evidence = BridgeRuntimeOrigin(index: index, revision: "one", memberIndex: n / 2, memberCount: 2,
                                               callsiteIndices: [2 + index, caller], iterationIndex: n)
            return .init(tag: tags[index], label: "node", originIndex: index, elementPath: [n],
                         runtimeToken: "node-\(n)", bindingOrigin: evidence)
        }
        let inputs = (0..<4).map { make($0, 4) } + [make(4, 5), .init(tag: "path", label: "other")]
        let built = engine.buildLayerTree(navigationHint: "A", inputs: inputs, originTable: origins, traceRevision: "one")
        let group = try #require(built.first)
        #expect(group.dynamicCount == 4 && group.runtimeToken == nil && group.bindingOrigin == nil)
        #expect(group.children.compactMap { $0.bindingOrigin?.iterationIndex } == [0, 1, 2, 3])
        #expect(built.count == 3)
        let rebuilt = engine.buildLayerTree(navigationHint: "A", inputs: Array(inputs.prefix(4).reversed()),
                                            originTable: origins, traceRevision: "one")
        #expect(rebuilt.first?.children.map(\.permanentId) == group.children.reversed().map(\.permanentId))
        let wrapped = RuntimeDOMLayerInput(tag: "g", label: "Wrapper", children: inputs)
        let nested = engine.buildLayerTree(navigationHint: "A", inputs: [wrapped], originTable: origins, traceRevision: "one")
        #expect(nested.first?.children.first?.permanentId == group.permanentId)
        let stale = engine.buildLayerTree(navigationHint: "A", inputs: inputs, originTable: origins, traceRevision: "two")
        #expect(stale.count == inputs.count && stale.allSatisfy { $0.bindingOrigin == nil })
    }

    @Test func collectionsRequireDistinctMemberKeysAndCompleteConsumers() {
        var engine = LayerEngine()
        let origins = [
            OriginEntry(index: 0, file: "m.js", start: 1, end: 10, line: 1, column: 2, tag: "path", inLoop: true, stableKey: "draw", generatorKey: "dots"),
            OriginEntry(index: 1, file: "m.js", start: 11, end: 20, line: 1, column: 12, tag: "call", stableKey: "invoke"),
            OriginEntry(index: 2, file: "m.js", start: 21, end: 30, line: 1, column: 22, tag: "call", stableKey: "other")
        ]
        func build(_ indices: [Int?], _ consumers: [Int]) -> [MotifLayer] {
            let nodes = zip(indices, consumers).map { index, site in
                RuntimeDOMLayerInput(tag: "path", label: "dot", runtimeToken: UUID().uuidString,
                                     bindingOrigin: .init(index: 0, revision: "test", callsiteIndices: [site], iterationIndex: index))
            }
            return engine.buildLayerTree(navigationHint: "A", inputs: nodes, originTable: origins, traceRevision: "test")
        }
        for nodes in [build([nil, nil], [1, 1]), build([0, 1, 0, 1], [1, 1, 1, 1]), build([0, 1], [8, 8])] {
            #expect(nodes.allSatisfy { $0.kind != .dynamic && $0.runtimeOperable })
        }
        let valid = build([0, 1, 0, 1], [1, 1, 2, 2])
        #expect(valid.compactMap(\.dynamicCount) == [2, 2])
        #expect(Set(valid.flatMap(\.children).map(\.permanentId)).count == 4)
    }

    @Test func repeatedCallsFollowVerifiedArgumentsAcrossMovesAndDisappearances() throws {
        var engine = LayerEngine()
        let origins: [OriginEntry] = [
            .init(index: 0, file: "shapes.js", start: 12, end: 47, line: 2, column: 3, tag: "g", stableKey: "shape"),
            .init(index: 1, file: "stage.js", start: 65, end: 78, line: 3, column: 9, tag: "call",
                  inLoop: true, stableKey: "draw", generatorKey: "rows")
        ]
        func render(_ values: [String], in shot: String = "A", verified: Bool = true) -> [String] {
            let inputs = values.enumerated().map { index, value in
                RuntimeDOMLayerInput(tag: "g", label: "item", elementPath: [index], svgAttrs: ["data-unit": value],
                                     runtimeToken: UUID().uuidString,
                                     bindingOrigin: .init(index: 0, revision: "rev", memberIndex: index,
                                                          memberCount: values.count, callsiteIndices: [1],
                                                          keyAttribute: verified ? "data-unit" : nil))
            }
            let layers = engine.buildLayerTree(navigationHint: shot, inputs: inputs, originTable: origins, traceRevision: "rev")
            return layers.flatMap { $0.kind == .dynamic ? $0.children : [$0] }.map(\.permanentId)
        }
        let original = render(["left", "right"])
        try #require(original.count == 2 && Set(original).count == 2)
        #expect(render(["right", "left"]) == Array(original.reversed()))
        #expect(render(["right"]) == [original[1]])
        #expect(render([]).isEmpty)
        let ambiguous = render(["left", "left"])
        #expect(Set(ambiguous).count == 2 && Set(original).isDisjoint(with: ambiguous))
        #expect(Set(original).isDisjoint(with: render(["left", "right"], verified: false)))
        #expect(render(["left", "right"], in: "B") == original)
        #expect(render(["left", "right"]) == original)
    }

    @Test func nestedAddressesAndDynamicMembersPreserveHueFamily() throws {
        var engine = LayerEngine()
        let members = (0..<30).map { index in
            RuntimeDOMLayerInput(tag: "circle", label: "Particle", originIndex: 1, rect: .init(
                x: Double(index), y: 0, width: 2, height: 2, pivotX: 0, pivotY: 0
            ))
        }
        let siblings = (1...3).map { RuntimeDOMLayerInput(domId: "p\($0)", tag: "path", label: "Path") }
        let input = [
            RuntimeDOMLayerInput(domId: "leading", tag: "g", label: "Leading"),
            RuntimeDOMLayerInput(domId: "scene", tag: "g", label: "Scene", children: [
                .init(domId: "particles", tag: "g", label: "Particles", children: siblings + members)
            ])
        ]
        let trace = OriginEntry(index: 1, file: "particles.js", start: 10, end: 20, line: 1, column: 11, tag: "circle", inLoop: true)
        let layers = engine.buildLayerTree(navigationHint: "V09", inputs: input, originTable: [trace])
        let scene = layers[1]
        let group = scene.children[0].children[3]
        #expect(group.kind == .dynamic)
        #expect(group.dynamicCount == 30)
        #expect(scene.children[0].children.count == 4)
        #expect(group.rect?.width == 31)
        #expect(group.hierarchyAddress == "02-01-04")
        #expect(group.children[26].hierarchyAddress == "02-01-04#27")
        #expect(group.children[26].parentId == group.id)
        #expect(group.children[26].colorHue == scene.colorHue)
        #expect(group.children[26].colorLightness > scene.colorLightness)

        var nested = RuntimeDOMLayerInput(domId: "leaf", tag: "path", label: "Leaf")
        let depthLimit = 180
        for index in 0..<depthLimit {
            nested = .init(domId: "level-\(index)", tag: "g", label: "Level", children: [nested])
        }
        var cursor = try #require(engine.buildLayerTree(navigationHint: "S01", inputs: [nested], soloId: "leaf").first)
        for depth in 0...depthLimit {
            #expect(cursor.hierarchyAddress == "01" + String(repeating: "-01", count: depth))
            #expect(cursor.visible)
            if depth < depthLimit { cursor = try #require(cursor.children.first) }
        }
        #expect(cursor.solo)
    }

    @Test func flatHierarchyExplicitDynamicCountAndVisibility() {
        var engine = LayerEngine()
        let layers = engine.buildLayerTree(navigationHint: "S01", inputs: [
            .init(domId: "unrelated", tag: "path", label: "Unrelated"),
            .init(domId: "a", tag: "g", label: "A"),
            .init(domId: "d", tag: "g", label: "Dynamic", parentDomId: "a", dynamicCount: 30),
            .init(domId: "member", tag: "path", label: "Member", parentDomId: "d")
        ], visibilityOverrides: ["member": false], lockOverrides: ["d": true], soloId: "d")
        #expect(!layers[0].visible)
        #expect(layers[1].visible)
        let dynamic = layers[1].children[0]
        #expect(dynamic.kind == .dynamic)
        #expect(dynamic.dynamicCount == 30)
        #expect(dynamic.locked && dynamic.solo)
        #expect(dynamic.children[0].hierarchyAddress == "02-01#1")
        #expect(!dynamic.children[0].visible && dynamic.children[0].locked)
    }

    @Test func mappingUsesAllFiveTiersAndRejectsSpeculativeLocations() {
        let callsite = SourceLocation(file: "shot.js", start: 20, end: 35)
        let definition = SourceLocation(file: "generator.js", start: 2, end: 18)
        let shotFunction = SourceLocation(file: "scenes.js", start: 90, end: 140)
        let models = [BridgeModelObject(id: "call", callsite: callsite), .init(id: "definition", definition: definition)]
        let origins = [
            OriginEntry(index: 2, file: "shape.js", start: 3, end: 26, line: 2, column: 1, tag: "path", idAttr: "direct"),
            OriginEntry(index: 7, file: "verified.js", start: 0, end: 0, line: 0, column: 0)
        ]
        var engine = LayerEngine()
        let mapped = engine.buildLayerTree(navigationHint: "S01", inputs: [
            .init(domId: "direct", tag: "path", label: "Direct", originIndex: 2),
            .init(domId: "call", tag: "path", label: "Callsite"),
            .init(domId: "definition", tag: "use", label: "Definition"),
            .init(tag: "circle", label: "Indirect")
        ], originTable: origins, modelObjects: models, graphSummary: .init(modeDefinitions: ["S01": shotFunction]))
        #expect(mapped.map(\.mapping.fallbackTier) == [.tagOrExpression, .callsite, .definitionOrGenerator, .shotFunction])
        #expect(mapped.map(\.mapping.status) == [.exact, .callsiteOnly, .definitionOnly, .dynamicParent])
        #expect(mapped.map { $0.mapping.callsite != nil } == [true, true, false, false])
        #expect(mapped.allSatisfy { $0.mapping.locatable && !$0.runtimeOperable })
        #expect(mapped[1].mapping.callsite == callsite)
        #expect(mapped[2].mapping.definition == definition)
        #expect(mapped[3].mapping.definition == shotFunction)

        let partial = engine.buildLayerTree(navigationHint: "S02", inputs: [
            .init(tag: "path", label: "File only", originIndex: 7),
            .init(tag: "circle", label: "Missing", originIndex: 100)
        ], originTable: origins)
        #expect(partial[0].mapping.fallbackTier == .verifiedFile)
        #expect(partial[0].mapping.definition?.file == "verified.js")
        #expect(partial[0].mapping.locatable && !partial[0].runtimeOperable)
        #expect(partial[1].mapping.fallbackTier == nil)
        #expect(partial[1].mapping.status == .unmapped)
        #expect(partial[1].mapping.precision == .unmapped)
        #expect(!partial[1].mapping.locatable && !partial[1].runtimeOperable)
        #expect(partial[1].mapping.callsite == nil && partial[1].mapping.definition == nil)
    }
}

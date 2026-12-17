import Foundation
import MotifCore
import Testing

@Suite struct LayerVisibilityAndMappingTests {
    @Test func inheritedVisibilityRestoresIndependentChildOverrides() {
        var engine = LayerEngine()
        let inputs: [RuntimeDOMLayerInput] = [
            .init(domId: "parent-dom", tag: "g", label: "Parent", motifId: "parent", children: [
                .init(domId: "child", tag: "g", label: "Child", children: [
                    .init(domId: "grandchild", tag: "circle", label: "Grandchild")
                ]),
                .init(domId: "hidden", tag: "rect", label: "Hidden")
            ])
        ]
        let hidden = engine.buildLayerTree(
            navigationHint: "S01", inputs: inputs, visibilityOverrides: ["parent-dom": false, "hidden": false],
            lockOverrides: ["parent-dom": true, "hidden": true]
        )[0]
        #expect(!hidden.selfVisible && !hidden.visible && hidden.selfLocked && hidden.locked)
        #expect(hidden.children.allSatisfy { !$0.visible && $0.locked })
        #expect(hidden.children[0].children.allSatisfy { !$0.visible && $0.locked })
        #expect(hidden.children.map(\.selfVisible) == [true, false])
        #expect(hidden.children.map(\.selfLocked) == [false, true])
        #expect(hidden.children[0].children[0].selfVisible)

        let restored = engine.buildLayerTree(
            navigationHint: "S01", inputs: inputs,
            visibilityOverrides: [hidden.permanentId: true, "parent": false, "parent-dom": false, "hidden": false],
            lockOverrides: [hidden.permanentId: false, "parent": true, "parent-dom": true, "hidden": true]
        )[0]
        #expect(restored.visible && !restored.locked)
        #expect(restored.children.map(\.visible) == [true, false])
        #expect(restored.children.map(\.locked) == [false, true])
        #expect(restored.children[0].children[0].visible)
    }

    @Test func nestedSoloMatchesDOMIdAndKeepsAncestorsAndDescendants() {
        var engine = LayerEngine()
        let layers = engine.buildLayerTree(navigationHint: "S01", inputs: [
            .init(domId: "parent", tag: "g", label: "Parent", children: [
                .init(domId: "solo-dom", tag: "g", label: "Solo", motifId: "solo", children: [
                    .init(domId: "descendant", tag: "path", label: "Descendant")
                ]),
                .init(domId: "sibling", tag: "path", label: "Sibling")
            ]),
            .init(domId: "unrelated", tag: "path", label: "Unrelated")
        ], soloId: "solo-dom")
        #expect(layers.map(\.visible) == [true, false])
        #expect(layers[0].children.map(\.visible) == [true, false])
        #expect(layers[0].children[0].solo)
        #expect(layers[0].children[0].children[0].visible)
        #expect(layers[1].selfVisible && layers[0].children[1].selfVisible)
    }

    @Test func renderPlanUsesDOMTokensForAnonymousLayersGroupsAndTracedCollections() throws {
        var engine = LayerEngine()
        let inputs: [RuntimeDOMLayerInput] = [
            .init(domId: "group-dom", tag: "g", label: "Group", motifId: "group", children: [
                .init(tag: "rect", label: "Anonymous", elementPath: [0, 0], runtimeToken: "rect")
            ], elementPath: [0], runtimeToken: "group-node")
        ] + (1...4).map { index in
            .init(tag: "g", label: "Generated member", originIndex: 1, children: [
                .init(tag: "circle", label: "Generated shape", elementPath: [index, 0])
            ], elementPath: [index], runtimeToken: "node-\(index)",
                  bindingOrigin: .init(index: 1, revision: "sample", iterationIndex: index - 1))
        }
        let origins = [OriginEntry(index: 1, file: "main.js", start: 5, end: 90, line: 1, column: 6, tag: "g", inLoop: true, stableKey: "marker", generatorKey: "loop")]
        let original = engine.buildLayerTree(navigationHint: "S01", inputs: inputs, originTable: origins, traceRevision: "sample")
        let collection = try #require(original.last)
        #expect(collection.kind == .dynamic)
        #expect(collection.elementPath == nil)
        #expect(collection.children.compactMap(\.elementPath) == [[1], [2], [3], [4]])

        let anonymous = try #require(original[0].children.first)
        let layers = engine.buildLayerTree(
            navigationHint: "S01", inputs: inputs, originTable: origins, traceRevision: "sample",
            visibilityOverrides: ["group": false, anonymous.id: false, collection.id: false,
                                  collection.children[0].id: false],
            soloId: collection.permanentId
        )
        let plan = LayerEngine.buildVisibilityRenderPlan(layers: layers, soloId: collection.permanentId)
        #expect(plan.soloTokens == ["node-1", "node-2", "node-3", "node-4"])
        #expect(plan.hiddenTokens == ["group-node", "rect"] + plan.soloTokens)
        #expect(plan.effectiveVisibleById.count == 11)
        #expect(plan.effectiveVisibleById.values.allSatisfy { !$0 })

        let groupPlan = LayerEngine.buildVisibilityRenderPlan(layers: original, soloId: "group-dom")
        #expect(groupPlan.soloTokens == ["group-node"])
        let anonymousPlan = LayerEngine.buildVisibilityRenderPlan(layers: original, soloId: anonymous.id)
        #expect(anonymousPlan.soloTokens == ["rect"])
        #expect(LayerEngine.buildVisibilityRenderPlan(layers: original, soloId: "missing").soloTokens.isEmpty)
        let payload = String(decoding: try JSONEncoder().encode(plan), as: UTF8.self)
        #expect(!payload.contains("ElementPaths"))
        #expect(try JSONDecoder().decode(LayerVisibilityRenderPlan.self, from: JSONEncoder().encode(plan)) == plan)
    }

    @Test func DOMMetadataSurvivesDecodingLayerBuildAndEncoding() throws {
        let input = try JSONDecoder().decode(RuntimeDOMLayerInput.self, from: Data("""
        {"tag":"rect","label":"Tracked","patternIds":[],"children":[],
         "elementPath":[0,2],"svgWorldMatrix":[2,0,0,2,20,30],"svgParentMatrix":[1,0,0,1,10,20],
         "svgAttrs":{"fill":"red"},"renderedVisible":false,"dataMotionId":"motion","dataTrack":"track"}
        """.utf8))
        let trackInput = RuntimeDOMLayerInput(tag: "circle", label: "Track", dataTrack: "alternate-track")
        var engine = LayerEngine()
        let layers = engine.buildLayerTree(navigationHint: "S01", inputs: [input, trackInput])
        #expect(layers.map(\.id) == ["motion", "alternate-track"])
        #expect(layers[0].tag == "rect")
        #expect(layers[0].elementPath == [0, 2])
        #expect(layers[0].svgWorldMatrix == [2, 0, 0, 2, 20, 30])
        #expect(layers[0].svgParentMatrix == [1, 0, 0, 1, 10, 20])
        #expect(layers[0].svgAttrs == ["fill": "red"])
        #expect(layers[0].renderedVisible == false)
        #expect(layers[0].visible && layers[0].selfVisible)
        #expect(try JSONDecoder().decode(RuntimeDOMLayerInput.self, from: JSONEncoder().encode(input)) == input)
        #expect(try JSONDecoder().decode([MotifLayer].self, from: JSONEncoder().encode(layers)) == layers)
    }

    @Test func legacyVisibilityAndLockDecodeAsIndependentOverrides() throws {
        let layer = try JSONDecoder().decode(MotifLayer.self, from: Data("""
        {"id":"layer","permanentId":"identity","hierarchyAddress":"S01-01","label":"Legacy",
         "kind":"standalone","stability":"explicit","children":[],"colorHue":0,"solo":false,
         "visible":false,"locked":true,
         "mapping":{"status":"unmapped","precision":"unmapped","locatable":false,"editable":false}}
        """.utf8))
        #expect(!layer.selfVisible && !layer.visible && layer.selfLocked && layer.locked)
        #expect(layer.tag == "g")
        #expect(layer.elementPath == nil && layer.renderedVisible == nil)
        let initialized = MotifLayer(
            id: "layer", permanentId: "identity", hierarchyAddress: "S01-01", label: "Legacy",
            kind: .standalone, stability: .explicit, visible: false, locked: true,
            mapping: .init(status: .unmapped, precision: .unmapped)
        )
        #expect(!initialized.selfVisible && initialized.selfLocked)
    }

    @Test func modelCallsiteWinsOverUniqueRuntimeTag() {
        var engine = LayerEngine()
        let callsite = MotifCore.SourceLocation(file: "duet.js", start: 12, end: 61, label: "drawXiaoT")
        let definition = MotifCore.SourceLocation(file: "character.js", start: 4, end: 75)
        let layers = engine.buildLayerTree(
            navigationHint: "duet",
            inputs: [.init(domId: "duet-0", tag: "g", label: "Duet", originIndex: 1)],
            originTable: [.init(index: 1, file: "character.js", start: 42, end: 71,
                                line: 2, column: 1, tag: "g")],
            modelObjects: [.init(id: "duet-0", callsite: callsite, definition: definition)]
        )
        #expect(layers[0].mapping.callsite == callsite)
        #expect(layers[0].mapping.definition == definition)
        #expect(layers[0].mapping.fallbackTier == .callsite)
        #expect(layers[0].mapping.status == .exact)
        #expect(layers[0].mapping.sourceKind == "active")
        #expect(layers[0].mapping.locatable && !layers[0].runtimeOperable)
    }

    @Test func shotSemanticsTakePriorityWithoutGrantingACollectionANode() {
        let modeCall = MotifCore.SourceLocation(file: "duet.js", start: 41, end: 73, label: "ObjectExpression")
        let modelCall = MotifCore.SourceLocation(file: "other-shot.js", start: 10, end: 20)
        let definition = MotifCore.SourceLocation(file: "rig.js", start: 10, end: 20)
        let semanticsCall = MotifCore.SourceLocation(file: "shared.js", start: 10, end: 20)
        let actorCall = MotifCore.SourceLocation(file: "actor.js", start: 10, end: 20)
        let graph = BridgeSourceGraphSummary(
            actorCandidates: ["lead": [.init(callsite: actorCall)]],
            objectSemantics: ["lead": .init(callsite: semanticsCall)],
            modeObjects: ["duet": ["lead": .init(callsite: modeCall)]]
        )
        var engine = LayerEngine()
        let inputs = [RuntimeDOMLayerInput(domId: "lead", tag: "g", label: "Lead", originIndex: 1, dynamicCount: 4)]
        let origins = [OriginEntry(index: 1, file: "rig.js", start: 11, end: 19, line: 2, column: 1, tag: "g")]
        let model = [BridgeModelObject(id: "lead", callsite: modelCall, definition: definition)]
        let duet = engine.buildLayerTree(
            navigationHint: "duet", inputs: inputs, originTable: origins, modelObjects: model, graphSummary: graph
        )[0]
        #expect(duet.mapping.callsite == modeCall)
        #expect(duet.mapping.definition == definition)
        #expect(duet.mapping.status == .exact && duet.kind == .dynamic && !duet.runtimeOperable)
        let shared = engine.buildLayerTree(navigationHint: "other", inputs: inputs, originTable: origins, graphSummary: graph)[0]
        #expect(shared.mapping.callsite == semanticsCall)
        #expect(shared.mapping.status == .callsiteOnly)
    }

    @Test func fixtureRolesAndShotMappingsStayAccurate() async throws {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("motif-layer-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let bridge = SourceBridgeClient(appDataURL: directory.appendingPathComponent("app-data"))
        func open(_ fixture: String) async throws -> BridgeProjectOpenResult {
            let project = directory.appendingPathComponent(fixture)
            try FileManager.default.copyItem(at: repository.appendingPathComponent("fixtures/\(fixture)"), to: project)
            return try await bridge.openProject(path: project.path, includeTrace: true)
        }
        func trace(_ text: String, in project: BridgeProjectOpenResult) throws -> Int {
            let origin = try #require(project.originTable.first { origin in
                guard let source = project.files[origin.file],
                      let range = Range(NSRange(location: origin.start, length: origin.end - origin.start), in: source)
                else { return false }
                return source[range].contains(text)
            })
            return origin.index
        }
        do {
            let standard = try await open("standard-layer-demo")
            let objects = try #require(standard.model?.objects)
            let badgeTrace = try trace(#"data-character="${id}""#, in: standard)
            var engine = LayerEngine()
            let roots = engine.buildLayerTree(navigationHint: "S01", inputs: [
                .init(domId: "stage-bg", tag: "rect", label: "Background"),
                .init(domId: "hero-emblem", tag: "g", label: "Emblem", children: [
                    .init(domId: "emblem-halo", tag: "circle", label: "Halo")
                ]),
                .init(domId: "badge-left", tag: "g", label: "Left badge", dataCharacter: "badge-left",
                      originIndex: badgeTrace, children: [.init(tag: "rect", label: "Badge shape")]),
                .init(domId: "badge-right", tag: "g", label: "Right badge", dataCharacter: "badge-right", originIndex: badgeTrace),
                .init(domId: "sparkle-ring", tag: "g", label: "Sparkles", dynamicCount: 6)
            ], originTable: standard.originTable, modelObjects: objects, graphSummary: standard.sourceGraph)
            #expect(roots.map(\.semanticRole) == [
                .independent, .compositeGroup, .definitionInstance, .definitionInstance, .dynamicCollection
            ])
            #expect(roots[1].children.first?.semanticRole == .groupChild)
            #expect(roots[2].children.first?.semanticRole == .groupChild)
            #expect(roots[2].mapping.callsite?.file == "src/scene.js")
            #expect(roots[2].mapping.definition?.file == "src/badge-def.js")
            #expect(roots[4].dynamicCount == 6 && !roots[4].runtimeOperable)

            let scene = try await SharedCallScene(bridge, project: directory.appending(path: "shared"))
            let first = try await scene.bind(&engine, at: 1)
            let next = try await scene.bind(&engine, at: 2)
            let back = try await scene.bind(&engine, at: 0.5)
            try #require(first.count == 2 && next.count == 1)
            #expect(first.map(\.permanentId) == back.map(\.permanentId))
            #expect(first[0].runtimeToken != back.first?.runtimeToken)
            #expect(first[0].domId == next[0].domId)
            #expect(first[0].elementPath == next[0].elementPath)
            let instances = first + next
            #expect(Set(instances.map(\.permanentId)).count == 3)
            let source = try #require(scene.opened.files["scene.mjs"]) as NSString
            let calls = try instances.map { layer -> String in
                #expect(layer.semanticRole == .definitionInstance && layer.runtimeOperable)
                #expect(layer.mapping.fallbackTier == .callsite && layer.mapping.locatable)
                #expect(layer.mapping.definition?.file == "shape.mjs")
                #expect(layer.mapping.definition == first[0].mapping.definition)
                let site = try #require(layer.mapping.callsite)
                try #require(site.start >= 0 && site.end > site.start && site.end <= source.length)
                return source.substring(with: NSRange(location: site.start, length: site.end - site.start))
            }
            #expect(calls == ["draw('lead', 5, seconds)", "draw('peer', 45, seconds)", "draw('lead', 25, seconds)"])
        } catch {
            await bridge.shutdown()
            throw error
        }
        await bridge.shutdown()
    }
}

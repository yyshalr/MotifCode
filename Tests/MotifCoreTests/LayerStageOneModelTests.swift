import Foundation
import MotifCore
import Testing

@Suite struct LayerStageOneModelTests {
    @Test func legacyLayerAndDOMSnapshotsAcquireDefaults() throws {
        let decoder = JSONDecoder()
        let encoder = JSONEncoder()
        let layer = try decoder.decode(MotifLayer.self, from: Data("""
        {
          "id":"hero","permanentId":"old","hierarchyAddress":"S01-01",
          "label":"Hero","kind":"standalone","stability":"explicit","children":[],
          "colorHue":0,"visible":true,"locked":true,"solo":false,
          "mapping":{"status":"unmapped","precision":"unmapped","locatable":false,"editable":false}
        }
        """.utf8))
        let runtime = try decoder.decode(RuntimeDOMLayerInput.self, from: Data("""
        {"domId":"hero","tag":"path","label":"Hero","patternIds":[],"children":[]}
        """.utf8))

        let layerJSON = try #require(JSONSerialization.jsonObject(with: encoder.encode(layer)) as? [String: Any])
        #expect(layerJSON["semanticRole"] as? String == "independent")
        #expect(layerJSON["labelColor"] as? String == "none")
        #expect(layerJSON["locked"] as? Bool == true)
        let compositing = try #require(layerJSON["compositing"] as? [String: Any])
        #expect(compositing["opacity"] as? Double == 1)
        #expect(compositing["sourceBacked"] as? Bool == true)
        let locks = try #require(layerJSON["locks"] as? [String: Any])
        #expect(locks["all"] as? Bool == false)

        let runtimeJSON = try #require(JSONSerialization.jsonObject(with: encoder.encode(runtime)) as? [String: Any])
        #expect(runtimeJSON["isCameraWrapper"] as? Bool == false)
        #expect(runtimeJSON["opacity"] == nil)
    }

    @Test func originalInitializerReferencesRemainAvailable() {
        let layer = MotifLayer.init(
            id:permanentId:hierarchyAddress:domId:label:kind:stability:parentId:children:dynamicCount:rect:
            colorHue:visible:locked:solo:mapping:
        )
        let runtime = RuntimeDOMLayerInput.init(
            domId:tag:label:parentDomId:motifId:dataLayer:dataGroup:dataCharacter:dataCamera:originIndex:
            textContent:patternIds:rect:dynamicCount:children:
        )
        #expect(layer("a", "abc", "S01-01", nil, "A", .standalone, .explicit, nil, [], nil, nil, 0, true,
                      false, false, SourceMapping(status: .unmapped, precision: .unmapped)).semanticRole == .independent)
        #expect(!runtime("a", "path", "A", nil, nil, nil, nil, nil, nil, nil, nil, [], nil, nil, []).isCameraWrapper)
    }
}

extension LayerStageOneModelTests {
    @Test func compositingClampsAtEveryEntryPointAndRoundTrips() throws {
        var compositing = LayerCompositing(opacity: -0.25, blendMode: .softLight, maskRef: "url(#mask)")
        #expect(compositing.opacity == 0)
        compositing.opacity = 1.25
        #expect(compositing.opacity == 1)
        compositing.opacity = .nan
        #expect(compositing.opacity == 1)

        let decoded = try JSONDecoder().decode(LayerCompositing.self, from: Data("""
        {"opacity":-0.1,"blendMode":"colorDodge","clipPathRef":"url(#clip)","sourceBacked":false}
        """.utf8))
        #expect(decoded == LayerCompositing(opacity: 0, blendMode: .colorDodge,
                                          clipPathRef: "url(#clip)", sourceBacked: false))
        #expect(try JSONDecoder().decode(LayerCompositing.self, from: JSONEncoder().encode(decoded)) == decoded)
    }

    @Test func blendModesAndLabelSwatchesMatchPhotoCraftVocabulary() {
        #expect(LayerBlendMode.parse(nil) == .normal)
        #expect(LayerBlendMode.parse("dissolve") == .normal)
        #expect(LayerBlendMode.parse(" CoLoR-DODGE ") == .colorDodge)
        #expect(LayerBlendMode.parse("SOFT_Light") == .softLight)
        #expect(LayerBlendMode.parse("Pass Through") == .passThrough)
        #expect(LayerBlendMode.passThrough.cssValue == "normal")
        #expect(LayerBlendMode.passThrough.requiresIsolation == false)
        for mode in LayerBlendMode.allCases where mode != .passThrough {
            #expect(LayerBlendMode.parse(mode.cssValue) == mode)
            #expect(mode.requiresIsolation)
            #expect(!mode.displayName.isEmpty)
        }
        #expect(LayerLabelColor.allCases.count == 12)
        #expect(LayerLabelColor.none.hexColor == nil)
        #expect(LayerLabelColor.red.hexColor == "#FC5D5B")
        #expect(Set(LayerLabelColor.allCases.compactMap(\.hexColor)).count == 11)
    }

    @Test func lockUnionCombinesEachFlagIndependently() throws {
        let position = LayerLocks(position: true)
        let content = LayerLocks(content: true)
        let all = LayerLocks(all: true)
        #expect(!LayerLocks().any)
        #expect(position.any && content.any && all.any)
        #expect(position.union(content).union(all) == LayerLocks(position: true, content: true, all: true))
        #expect(try JSONDecoder().decode(LayerLocks.self, from: Data(#"{"content":true}"#.utf8)) == content)
    }

    @Test func engineClassifiesRolesAndKeepsSourceMappingAndCompositing() throws {
        let callsite = MotifCore.SourceLocation(file: "shot.js", start: 20, end: 35)
        let definition = MotifCore.SourceLocation(file: "rig.js", start: 2, end: 18)
        let models: [BridgeModelObject] = [
            .init(id: "shape", callsite: callsite),
            .init(id: "instance", callsite: callsite, definition: definition),
            .init(id: "child", callsite: callsite),
            .init(id: "observe", definition: definition)
        ]
        let inputs: [RuntimeDOMLayerInput] = [
            .init(domId: "shape", tag: "path", label: "Shape", opacity: 1.2, blendMode: "Color Dodge",
                  maskRef: "url(#mask)", clipPathRef: "url(#clip)"),
            .init(domId: "instance", tag: "path", label: "Instance"),
            .init(tag: "use", label: "Character", dataCharacter: "rig", runtimeToken: "rig-reference"),
            .init(domId: "group", tag: "g", label: "Group", children: [
                .init(domId: "child", tag: "rect", label: "Child")
            ]),
            .init(domId: "collection", tag: "g", label: "Collection", dynamicCount: 1, children: [
                .init(domId: "member", tag: "path", label: "Member")
            ]),
            .init(domId: "observe", tag: "path", label: "Observe"),
            .init(domId: "camera", tag: "path", label: "Camera", isCameraWrapper: true),
            .init(domId: "animated-rig", tag: "g", label: "Animated rig", dataCharacter: "rig", dynamicCount: 1,
                  children: [.init(domId: "rig-part", tag: "path", label: "Rig part")])
        ]
        var engine = LayerEngine()
        let layers = engine.buildLayerTree(navigationHint: "S01", inputs: inputs, modelObjects: models)
        #expect(layers.map(\.semanticRole) == [
            .independent, .definitionInstance, .definitionInstance, .compositeGroup,
            .dynamicCollection, .independent, .compositeGroup, .definitionInstance
        ])
        #expect(layers[0].compositing == LayerCompositing(
            opacity: 1, blendMode: .colorDodge, maskRef: "url(#mask)", clipPathRef: "url(#clip)"
        ))
        #expect(layers[3].children.first?.semanticRole == .groupChild)
        #expect(layers[4].children.first?.hierarchyAddress == "05#1")
        #expect(layers[5].mapping.locatable && layers[5].mapping.status == .definitionOnly && !layers[5].runtimeOperable && !layers[5].compositing.sourceBacked)
        #expect(layers[5].mapping.definition == definition)
        #expect(layers[7].kind == .dynamic && layers[7].children.first?.id == "rig-part")
        let rebuilt = engine.buildLayerTree(navigationHint: "S01", inputs: inputs, modelObjects: models)
        #expect(rebuilt.map(\.permanentId) == layers.map(\.permanentId))

        let encoder = JSONEncoder(), decoder = JSONDecoder()
        #expect(try decoder.decode([RuntimeDOMLayerInput].self, from: encoder.encode(inputs)) == inputs)
        #expect(try decoder.decode([MotifLayer].self, from: encoder.encode(layers)) == layers)
    }

    @Test func tracedCollectionsKeepCompositingOnTheirMemberElements() throws {
        var engine = LayerEngine()
        let inputs = (1...4).map {
            RuntimeDOMLayerInput(tag: "circle", label: "Particle", originIndex: 1, opacity: Double($0) / 4, blendMode: "multiply")
        }
        let origin = OriginEntry(index: 1, file: "main.js", start: 5, end: 90, line: 1, column: 6, tag: "circle", inLoop: true)
        let layer = try #require(engine.buildLayerTree(navigationHint: "S01", inputs: inputs, originTable: [origin]).first)
        #expect(layer.semanticRole == .dynamicCollection)
        #expect(layer.compositing == LayerCompositing(blendMode: .passThrough, sourceBacked: false))
        #expect(layer.children.map(\.compositing.opacity) == [0.25, 0.5, 0.75, 1])
        #expect(layer.children.allSatisfy { $0.compositing.blendMode == .multiply })
    }
}

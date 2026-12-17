import Foundation
import MotifCore
import Testing

@Suite struct PropertyAnimationModelTests {
    @Test func anAffineAdjustmentMapsBothDirectionsWithoutAnImpliedLoop() {
        var track = AnimationTrack(objectPermanentId: "p", instanceId: "instance", layerId: "l", layerLabel: "L",
                                   propertyKey: "transform", mechanism: .jsKeyframes, keyframes: [])
        track.phase = .init(time: 2.5, sourceTime: 1, rate: 2)
        #expect(track.sourceSeconds(at: 3.5) == 3)
        #expect(track.sourceSeconds(at: 2) == 0)
        #expect(track.timelineSeconds(forSource: 3) == 3.5)
        #expect(track.sourceSeconds(at: 2.5000001) > 1)
        track.phase = .init(time: 2.5, sourceTime: 1, rate: 2, period: 3)
        #expect(track.sourceSeconds(at: 3.5) == 0)
    }

    @Test func trackIdentitySurvivesLayerMutationAndDuplicationIsIndependent() throws {
        var layers: [MotifLayer] = []
        var registry = PermanentIdentityRegistry()
        let layer = try LayerTreeOperations.createLayer(
            in: &layers, label: "Layer", id: "layer", registry: &registry
        )
        let sibling = try LayerTreeOperations.createLayer(
            in: &layers, label: "Sibling", id: "sibling", registry: &registry
        )
        let key = AnimationKeyframe(id: "first", time: .zero, value: .scalar(12),
                                    sourceRef: KeyframeSourceRef(file: "scene.js", start: 1, end: 3))
        let track = AnimationTrack(objectPermanentId: layer.permanentId, instanceId: "instance", layerId: layer.id,
                                   layerLabel: layer.label, propertyKey: "x", mechanism: .svgSMIL, keyframes: [key])
        #expect(AnimationTrack.stableId(objectPermanentId: "permanent", instanceId: "instance", propertyKey: "x") ==
            "bb7f1415e8042f0e24eaff33dc73b0e86e8630dd0caf3358ad21fafea92b1a72")

        func assertRebind(to mutated: MotifLayer) {
            let rebound = track.rebindAfterLayerMutation(newLayerId: mutated.id, newLayerLabel: mutated.label)
            #expect(rebound.id == track.id && rebound.objectPermanentId == mutated.permanentId)
            #expect(rebound.layerId == mutated.id && rebound.layerLabel == mutated.label && rebound.keyframes == [key])
        }
        try LayerTreeOperations.reorderLayers(in: &layers, ids: [layer.id], targetParentId: nil, targetIndex: 2)
        #expect(layers.map(\.id) == [sibling.id, layer.id])
        assertRebind(to: layers[1])
        try LayerTreeOperations.renameLayer(in: &layers, id: layer.id, newLabel: "Renamed")
        #expect(layers[1].label == "Renamed")
        assertRebind(to: layers[1])
        let group = try LayerTreeOperations.groupLayers(
            in: &layers, ids: [layer.id], groupId: "group", groupLabel: "Group", registry: &registry
        )
        let grouped = try #require(group.children.first)
        #expect(grouped.parentId == group.id)
        assertRebind(to: grouped)
        _ = try LayerTreeOperations.ungroupLayer(in: &layers, groupId: group.id)
        #expect(layers[1].parentId == nil)
        assertRebind(to: layers[1])
        let reidentified = track.rebindAfterLayerMutation(newLayerId: "new-runtime-layer", newLayerLabel: "Renamed")
        #expect(reidentified.id == track.id && reidentified.layerId == "new-runtime-layer")

        let copies = try LayerTreeOperations.duplicateLayers(in: &layers, ids: [layer.id], registry: &registry)
        let duplicate = try #require(copies.first)
        var copy = track.duplicateForInstance(newPermanentId: duplicate.permanentId, newInstanceId: "instance-2",
                                             newLayerId: duplicate.id, newLayerLabel: duplicate.label)
        #expect(copy.id != track.id && copy.objectPermanentId == duplicate.permanentId)
        #expect(copy.keyframes[0].id != key.id && copy.keyframes[0].value == key.value)
        #expect(copy.keyframes[0].sourceRef == nil)
        copy.keyframes[0].value = .scalar(20)
        #expect(track.keyframes[0] == key)
        #expect(try JSONDecoder().decode(AnimationTrack.self, from: JSONEncoder().encode(track)) == track)
    }

    @Test func audioTimelineMappingUsesHalfOpenSourceTrimAndOffset() {
        var track = AudioTrackState(urlPath: "music.wav", durationTicks: .fromSeconds(5),
                                    offsetTicks: .fromSeconds(2), inTick: .fromSeconds(1), outTick: .fromSeconds(4))
        #expect(track.audioTime(forTimelineTick: .fromSeconds(2.99)) == nil)
        #expect(track.audioTime(forTimelineTick: .fromSeconds(3)) == 1)
        #expect(track.audioTime(forTimelineTick: .fromSeconds(5.5)) == 3.5)
        #expect(track.audioTime(forTimelineTick: .fromSeconds(6)) == nil)
        track.muted = true
        #expect(track.audioTime(forTimelineTick: .fromSeconds(4)) == nil)
    }

    @Test func partialBridgeModelsDefaultToReadOnlyWithoutDroppingIdentity() throws {
        let data = Data(#"{"objectPermanentId":"p","instanceId":"i","propertyKey":"opacity","layerId":"layer","mechanism":"procedural"}"#.utf8)
        let track = try JSONDecoder().decode(AnimationTrack.self, from: data)
        #expect(track.id == AnimationTrack.stableId(objectPermanentId: "p", instanceId: "i", propertyKey: "opacity"))
        #expect(!track.editable && !track.isRealKeyframeTrack && track.keyframes.isEmpty)
        let propertyData = Data(#"{"objectPermanentId":"p","instanceId":"i","propertyKey":"opacity"}"#.utf8)
        let property = try JSONDecoder().decode(LayerPropertyDescriptor.self, from: propertyData)
        #expect(property.mechanism == .mixedOrOpaque)
        #expect(property.scopeKind == .unmapped && !property.canDirectWrite && !property.canExpressionWrite)
        let sample = try JSONDecoder().decode(ProceduralCurveSample.self, from:
            Data(#"{"time":0,"value":1,"isRealKeyframe":true}"#.utf8))
        #expect(!sample.isRealKeyframe)
    }
}

extension PropertyAnimationModelTests {
    @Test func numberFieldsPreserveUTF16SourceAndRejectStaleInput() throws {
        let text = "300 /* ✨🐉 */ + Math.sin(t * 3) * 20"
        let start = 27
        let params = ["300", "3)", "20"].enumerated().map { pair in
            let offset = (text as NSString).range(of: pair.element).location
            let number = pair.element.replacingOccurrences(of: ")", with: "")
            return PropertyParamBinding(id: "\(pair.offset)", name: "p", rawExpression: number, editableLiteral: true,
                sourceLocation: .init(file: "main.js", start: start+offset, end: start+offset+number.utf16.count))
        }
        var field = LayerPropertyDescriptor(objectPermanentId: "item", instanceId: "a", propertyKey: "y",
            mechanism: .mathExpression, expressionText: text, confirmedParams: params,
            sourceLocation: .init(file: "main.js", start: start, end: start+text.utf16.count), canExpressionWrite: true)
        #expect(field.expression(replacing: ["0":"277.3","1":"-1.6","2":"0.02"]) ==
                "277.3 /* ✨🐉 */ + Math.sin(t * -1.6) * 0.02")
        for invalid in ["nan","1e309","0x2a","x()","1+2",""] { #expect(field.expression(replacing: ["0":invalid]) == nil) }
        field.confirmedParams[0].sourceLocation?.start += 1
        #expect(field.expression(replacing: ["0":"1"]) == nil)
        #expect(field.expression(replacing: ["stale":"1"]) == nil)
    }
}

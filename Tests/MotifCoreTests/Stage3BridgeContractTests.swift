import Foundation
import MotifCore
import Testing

@Suite("Stage 3 bridge contract")
struct Stage3BridgeContractTests {
    @Test func sendsStage3RPCsAndReadsResponses() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("motif-stage3-rpc-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("bridge.cjs")
        try Self.wireContract.write(to: script, atomically: true, encoding: .utf8)
        let bridge = SourceBridgeClient(bridgeURL: script)
        do {
            let properties = try await bridge.inspectProperties(
                layerId: "shape", svgAttrs: ["fill": "red"], computedStyles: ["fill": "rgb(255, 0, 0)"],
                elementPath: [0, 2]
            )
            #expect(properties.layerId == "shape")
            #expect(properties.properties.isEmpty)
            let expression = try await bridge.editExpression(
                file: "scene.js", start: 12, end: 16, replacement: "Math.sin(t)",
                layerId: "shape", propertyKey: "opacity", scope: .local, expected: "t*.2"
            )
            #expect(expression.applied)
            #expect(expression.editResult.patchedFiles?["scene.js"] == "Math.sin(t)")
            let animations = try await bridge.inspectAnimations()
            #expect(animations.tracks.isEmpty)
            let edited = try await bridge.editAnimationKeyframe(
                payload: ["layerId": .string("shape"), "action": .string("delete"), "keyId": .string("k1")]
            )
            #expect(!edited.applied)
            #expect(edited.editResult.reason == "Procedural track")
            struct MovePayload: Sendable, Encodable {
                let layerId = "shape"
                let action = "move"
                let time = MediaTick(9_007_199_254_740_993)
            }
            let moved = try await bridge.editAnimationKeyframe(payload: MovePayload())
            #expect(moved.applied)
            #expect(moved.keyframe?.time == MediaTick(9001))
            #expect(moved.keyframe?.value == .scalar(3.5))
            #expect(moved.keyframe?.outInterp == .linear)
            let image = try await bridge.importImageAsset(
                sourcePath: "/tmp/Picture.png", x: 10, y: 20, width: 80, height: 60, label: "Picture", parentGroupId: "group"
            )
            #expect(image.applied)
            #expect(image.editResult.layerId == "picture")
            #expect(image.assetPath == "assets/Picture.png")
            let audio = try await bridge.importAudioAsset(sourcePath: "/tmp/music.wav")
            #expect(audio.applied)
            #expect(audio.assetPath == "assets/music.wav")
            #expect(audio.fileName == nil)
            let reorder = try await bridge.reorderShots(shotIds: ["b", "a"])
            #expect(reorder.applied)
            #expect(reorder.shotIds == ["b", "a"])
            #expect(reorder.shots.isEmpty)
        } catch {
            await bridge.shutdown()
            throw error
        }
        await bridge.shutdown()
    }

    @Test func roundTripsFlatEditResponsesAndDefaultsSparseFields() throws {
        let decoder = JSONDecoder()
        let audio = try decoder.decode(AssetImportResponse.self, from: Data(#"{"reason":"Unsupported asset"}"#.utf8))
        #expect(!audio.applied)
        #expect(audio.reason == "Unsupported asset")
        let image = try decoder.decode(AssetImportResponse.self, from: Data(#"{"applied":true,"assetPath":"assets/x.png"}"#.utf8))
        let encoded = try JSONEncoder().encode(image)
        let payload = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(payload["applied"] as? Bool == true)
        #expect(payload["assetPath"] as? String == "assets/x.png")
        #expect(try decoder.decode(AssetImportResponse.self, from: encoded) == image)
    }

    private static let wireContract = #"""
        const assert = require('node:assert/strict');
        const readline = require('node:readline');
        const expected = [
          ['property.inspect', {layerId: 'shape', svgAttrs: {fill: 'red'},
            computedStyles: {fill: 'rgb(255, 0, 0)'}, elementPath: [0, 2]}, {layerId: 'shape'}],
          ['property.editExpression', {file: 'scene.js', start: 12, end: 16, replacement: 'Math.sin(t)',
            layerId: 'shape', propertyKey: 'opacity', scope: 'local', expected: 't*.2'}, {applied: true, patchedFiles: {'scene.js': 'Math.sin(t)'}}],
          ['animation.inspect', {}, {tracks: null}],
          ['animation.editKeyframe', {layerId: 'shape', action: 'delete', keyId: 'k1'}, {applied: false, reason: 'Procedural track'}],
          ['animation.editKeyframe', {layerId: 'shape', action: 'move', time: '9007199254740993'}, {applied: true,
            keyframe: {id: 'k2', time: 9001, value: {type: 'scalar', value: 3.5}}}],
          ['asset.importImage', {sourcePath: '/tmp/Picture.png', x: 10, y: 20, width: 80, height: 60,
            label: 'Picture', parentGroupId: 'group'}, {applied: true, layerId: 'picture', assetPath: 'assets/Picture.png'}],
          ['asset.importAudio', {sourcePath: '/tmp/music.wav'}, {applied: true, assetPath: 'assets/music.wav'}],
          ['timeline.reorderShots', {shotIds: ['b', 'a']}, {applied: true, shotIds: ['b', 'a']}]
        ];
        let index = 0;
        readline.createInterface({input: process.stdin}).on('line', line => {
          const {id, method, params, planDigest} = JSON.parse(line);
          try {
            if (method === 'operation.inspect') {
              assert.deepEqual([params.method, params.params], expected[index].slice(0, 2));
              const result = {operation:params.method, ok:true, targets:[], digest:'decision-'+index, previewOnly:false};
              return process.stdout.write(JSON.stringify({id, result}) + '\n');
            }
            if (!['property.inspect','animation.inspect'].includes(method)) assert.equal(planDigest, 'decision-'+index);
            const [expectedMethod, expectedParams, result] = expected[index++];
            assert.deepEqual([method, params], [expectedMethod, expectedParams]);
            if (params.action === 'move') assert.match(line, /"time":"9007199254740993"/);
            process.stdout.write(JSON.stringify({id, result}) + '\n');
          } catch (error) {
            process.stdout.write(JSON.stringify({id, error: {code: 'WIRE_CONTRACT', message: error.message}}) + '\n');
          }
        });
        """#
}

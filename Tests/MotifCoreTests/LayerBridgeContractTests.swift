import Foundation
import MotifCore
import Testing

@Suite("Layer bridge contract")
struct LayerBridgeContractTests {
    private static let repository = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private static let fixture = repository.appendingPathComponent("fixtures/standard-layer-demo", isDirectory: true)
    private static let bridgeScript = repository.appendingPathComponent("Tools/source-bridge/bridge.cjs")

    @Test func editResultPreservesPreviewOnlyAndAcceptsOldResponses() throws {
        let decoder = JSONDecoder()
        let old = try decoder.decode(BridgeEditResult.self, from: Data(#"{"applied":true}"#.utf8))
        let preview = try decoder.decode(
            BridgeEditResult.self,
            from: Data(#"{"applied":false,"previewOnly":true,"reason":"Generated layer"}"#.utf8)
        )
        let encoded = try JSONEncoder().encode(preview)
        let payload = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(old.applied)
        #expect(!preview.applied)
        #expect(payload["previewOnly"] as? Bool == true)
    }

    @Test func layerMethodsSendTheExpectedRPCAndParameters() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("motif-layer-rpc-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("bridge.cjs")
        try Self.wireContract.write(to: script, atomically: true, encoding: .utf8)
        let bridge = SourceBridgeClient(bridgeURL: script)
        do {
            _ = try await bridge.createLayer(
                file: "scene.js", parentId: "parent", layerId: "a", label: "A", tag: "rect",
                attributes: ["width": "100"]
            )
            _ = try await bridge.deleteLayers(layerIds: ["a", "b"])
            _ = try await bridge.duplicateLayers(layerIds: ["a"])
            _ = try await bridge.renameLayer(layerId: "a", newLabel: "Renamed")
            _ = try await bridge.reorderLayer(layerId: "a", direction: "up", targetParentId: "parent", targetIndex: 0)
            _ = try await bridge.groupLayers(layerIds: ["a", "b"], groupId: "g", groupLabel: "Group")
            _ = try await bridge.ungroupLayer(groupId: "g")
            _ = try await bridge.setLayerCompositing(
                layerId: "a", opacity: 0.5, blendMode: .colorDodge, maskRef: "mask", clipPathRef: "clip"
            )
            let preview = try await bridge.setLayerCompositing(
                layerId: "g", opacity: nil, blendMode: .passThrough, maskRef: nil, clipPathRef: nil
            )
            #expect(!preview.applied)
            #expect(preview.previewOnly == true)
            #expect(preview.reason == "Generated layer")
        } catch {
            await bridge.shutdown()
            throw error
        }
        await bridge.shutdown()
    }

    @Test
    func layerEditsReachTheSourceBridgeAndReportPreviewOnly() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("motif-layer-integration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let project = directory.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.copyItem(at: Self.fixture, to: project)
        let bridge = SourceBridgeClient(
            bridgeURL: Self.bridgeScript, appDataURL: directory.appendingPathComponent("app-data", isDirectory: true),
            validate: { _ in }
        )
        do {
            let opened = try await bridge.openProject(path: project.path)
            let file = try #require(opened.files.keys.first { $0.hasSuffix("scene.js") })
            let edit = try await bridge.setLayerCompositing(
                layerId: "hero-emblem", opacity: 0.5, blendMode: .colorDodge,
                maskRef: "fade-mask", clipPathRef: "stage-clip"
            )
            let patch = try #require(edit.patchedFiles?[file])
            #expect(edit.applied)
            #expect(edit.historyState?.canUndo == true)
            #expect(patch.contains("mix-blend-mode: color-dodge"))
            #expect(patch.contains("isolation: isolate"))
            #expect(patch.contains(#"mask="url(#fade-mask)""#))
            #expect(patch.contains(#"clip-path="url(#stage-clip)""#))

            let passThrough = try await bridge.setLayerCompositing(
                layerId: "hero-emblem", opacity: nil, blendMode: .passThrough, maskRef: nil, clipPathRef: nil
            )
            let withoutIsolation = try #require(passThrough.patchedFiles?[file])
            #expect(!withoutIsolation.contains("isolation: isolate"))
            #expect(withoutIsolation.contains(#"mask="url(#fade-mask)""#))

            let preview = try await bridge.renameLayer(layerId: "badge-right", newLabel: "New badge label")
            #expect(!preview.applied)
            #expect(preview.previewOnly == true)
            #expect(preview.reason?.isEmpty == false)
        } catch {
            await bridge.shutdown()
            throw error
        }
        await bridge.shutdown()
    }

    private static let wireContract = #"""
        const assert = require('node:assert/strict');
        const readline = require('node:readline');
        const expected = [
          ['layer.create', {
            file: 'scene.js', parentId: 'parent', layerId: 'a', label: 'A', tag: 'rect', attributes: {width: '100'}
          }],
          ['layer.delete', {layerIds: ['a', 'b']}],
          ['layer.duplicate', {layerIds: ['a']}],
          ['layer.rename', {layerId: 'a', newLabel: 'Renamed'}],
          ['layer.reorder', {layerId: 'a', direction: 'up', targetParentId: 'parent', targetIndex: 0}],
          ['layer.group', {layerIds: ['a', 'b'], groupId: 'g', groupLabel: 'Group'}],
          ['layer.ungroup', {groupId: 'g'}],
          ['layer.compositing', {
            layerId: 'a', opacity: 0.5, blendMode: 'color-dodge', maskRef: 'mask', clipPathRef: 'clip'
          }],
          ['layer.compositing', {layerId: 'g', blendMode: 'passThrough'}]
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
            assert.deepEqual([method, params], expected[index++]);
            const result = index === expected.length
              ? {applied: false, previewOnly: true, reason: 'Generated layer'}
              : {applied: true};
            process.stdout.write(JSON.stringify({id, result}) + '\n');
          } catch (error) {
            process.stdout.write(JSON.stringify({
              id, error: {code: 'WIRE_CONTRACT', message: error.message}
            }) + '\n');
          }
        });
        """#
}

import Foundation
import MotifCore
import Testing

@Suite("Stage 2 vector bridge contract")
struct VectorBridgeContractTests {
    private static let repository = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private static let fixture = repository.appendingPathComponent("fixtures/standard-layer-demo")
    private static let bridgeScript = repository.appendingPathComponent("Tools/source-bridge/bridge.cjs")

    @Test func sendsVectorRPCsAndDecodesLayerResults() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("motif-vector-rpc-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("bridge.cjs")
        try Self.wireContract.write(to: script, atomically: true, encoding: .utf8)
        let bridge = SourceBridgeClient(bridgeURL: script)
        let mapping = SourceMapping(
            status: .exact, precision: .exact, callsite: SourceLocation(file: "scene.js", start: 1, end: 22)
        )
        let appearance = VectorAppearance(fill: "none", strokeWidth: 2, strokeLineCap: "round")
        do {
            let created = try await bridge.createVectorShape(
                file: "scene.js", parentId: "parent", layerId: "text", label: "Title", tag: "text",
                attributes: ["x": "100"], textContent: "绘画"
            )
            #expect(created.applied)
            #expect(created.layerId == "text")
            let painted = try await bridge.setVectorAppearance(
                objectId: "text", appearance: appearance
            )
            #expect(painted.applied)
            let boolean = try await bridge.applyBooleanOp(
                op: .exclude, sourceIds: ["a", "b"], resultId: "c", resultLabel: "Result",
                resultPathD: "M0 0", appearance: appearance, keepOriginals: true
            )
            #expect(boolean.layerId == "c")
            let imported = try await bridge.importSVGMarkup(
                file: nil, parentId: nil, groupId: "g", label: "Import", markup: "<g/>",
                defsMarkup: "<linearGradient/>", createdLayerIds: ["a", "b"]
            )
            #expect(imported.layerId == "g")
            #expect(imported.createdLayerIds == ["a", "b"])
            let replaced = try await bridge.replaceVectorPath(
                objectId: "a", pathD: "M0 0 L1 1", convertToPath: true, mapping: mapping, scope: .generator
            )
            #expect(replaced.previewOnly == true)
            let transformed = try await bridge.applyTransform(
                objectId: "a", delta: TransformDelta(dx: 3, dy: 4),
                svgRepr: BridgeVectorRepresentation(tag: "path", attrs: ["d": "M0 0"], dynamicAttrs: ["d"])
            )
            #expect(transformed.applied)
        } catch {
            await bridge.shutdown()
            throw error
        }
        await bridge.shutdown()
    }

    @Test
    func appliesVectorEditsThroughTheSourceBridge() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("motif-vector-integration-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let project = directory.appending(path: "project")
        try FileManager.default.copyItem(at: Self.fixture, to: project)
        let bridge = SourceBridgeClient(bridgeURL: Self.bridgeScript, appDataURL: directory.appending(path: "app-data"), validate: { _ in })
        do {
            let opened = try await bridge.openProject(path: project.path)
            let file = try #require(opened.files.keys.first { $0.hasSuffix("scene.js") })
            for (id, x) in [("stage2-a", "0"), ("stage2-b", "10")] {
                let layer = try await bridge.createVectorShape(
                    file: file, parentId: "hero-emblem", layerId: id, label: id, tag: "rect",
                    attributes: ["x": x, "y": "0", "width": "20", "height": "20"], textContent: nil
                )
                try #require(layer.applied, Comment(rawValue: layer.reason ?? "Shape creation failed"))
                #expect(layer.layerId == id)
            }
            let appearance = VectorAppearance(fill: "#123456", strokeWidth: 2)
            let painted = try await bridge.setVectorAppearance(
                objectId: "stage2-a", appearance: appearance
            )
            #expect(painted.patchedFiles?[file]?.contains("fill=\"#123456\"") == true)

            let lhs = VectorPathEngine.makeRectangle(x: 0, y: 0, width: 20, height: 20)
            let rhs = VectorPathEngine.makeRectangle(x: 10, y: 0, width: 20, height: 20)
            let replacement = try await bridge.replaceVectorPath(
                objectId: "stage2-a", pathD: lhs.toSVGPathData(), convertToPath: true, mapping: nil, scope: .local
            )
            try #require(replacement.applied, Comment(rawValue: replacement.reason ?? "Path replacement failed"))
            #expect(replacement.patchedFiles?[file]?.contains(#"<path id="stage2-a""#) == true)
            let combined = VectorBooleanEngine.perform(.unite, lhs: lhs, rhs: rhs).toSVGPathData()
            let boolean = try await bridge.applyBooleanOp(
                op: .unite, sourceIds: ["stage2-a", "stage2-b"], resultId: "stage2-result",
                resultLabel: "Boolean", resultPathD: combined, appearance: appearance, keepOriginals: true
            )
            try #require(boolean.applied, Comment(rawValue: boolean.reason ?? "Boolean writeback failed"))
            #expect(boolean.layerId == "stage2-result")
            let booleanSource = try #require(boolean.patchedFiles?[file])
            #expect(booleanSource.contains(#"id="stage2-a""#) && booleanSource.contains(#"id="stage2-b""#))
            #expect(booleanSource.contains("d=\"\(combined)\""))

            let document = try SVGImportEngine.parse(
                #"<svg><defs><linearGradient id="paint"><stop offset="0" stop-color="red"/></linearGradient></defs><path id="imported-path" d="M0 0L2 0L2 2Z" fill="url(#paint)"/></svg>"#,
                idPrefix: "stage2"
            )
            let generated = SVGImportEngine.generateSourceMarkup(
                document: document, groupId: "stage2-import", label: "Imported SVG", existingIds: []
            )
            let imported = try await bridge.importSVGMarkup(
                file: file, parentId: "hero-emblem", groupId: generated.groupId, label: "Imported SVG",
                markup: generated.markup, defsMarkup: generated.defsMarkup, createdLayerIds: generated.createdLayerIds
            )
            try #require(imported.applied, Comment(rawValue: imported.reason ?? "SVG import failed"))
            #expect(imported.layerId == generated.groupId)
            let importedSource = try #require(imported.patchedFiles?[file])
            #expect(importedSource.contains(#"id="stage2-import""#))
            #expect(importedSource.contains(#"id="imported-path""#))
            #expect(!generated.markup.contains("data-layer=") && !generated.markup.contains("data-group="))
            #expect(generated.createdLayerIds == ["imported-path"] && generated.layerCount == 1)
            #expect(importedSource.contains(#"id="stage2-paint""#) && importedSource.contains("url(#stage2-paint)"))
        } catch {
            await bridge.shutdown()
            throw error
        }
        await bridge.shutdown()
    }

    private static let wireContract = #"""
        const assert = require('node:assert/strict');
        const readline = require('node:readline');
        const mapping = {
          status: 'exact', precision: 'exact', file: 'scene.js', start: 1, end: 22,
          callsite: {file: 'scene.js', start: 1, end: 22}
        };
        const appearance = {fill: 'none', strokeWidth: 2, strokeLineCap: 'round'};
        const expected = [
          ['vector.createShape', {
            file: 'scene.js', parentId: 'parent', layerId: 'text', label: 'Title', tag: 'text',
            attributes: {x: '100'}, textContent: '绘画'
          }, {applied: true, layerId: 'text'}],
          ['vector.setAppearance', {objectId: 'text', appearance}, {applied: true}],
          ['vector.booleanOp', {
            op: 'exclude', sourceIds: ['a', 'b'], resultId: 'c', resultLabel: 'Result',
            resultPathD: 'M0 0', appearance, keepOriginals: true
          }, {applied: true, layerId: 'c'}],
          ['vector.importSVG', {
            groupId: 'g', label: 'Import', markup: '<g/>', defsMarkup: '<linearGradient/>',
            createdLayerIds: ['a', 'b']
          }, {applied: true, layerId: 'g', createdLayerIds: ['a', 'b']}],
          ['vector.replacePath', {
            objectId: 'a', pathD: 'M0 0 L1 1', convertToPath: true, mapping, scope: 'generator'
          }, {applied: false, previewOnly: true}],
          ['edit.transform', {
            objectId: 'a', delta: {dx: 3, dy: 4, scaleX: 1, scaleY: 1, dRotDeg: 0},
            svgRepr: {tag: 'path', attrs: {d: 'M0 0'}, dynamicAttrs: ['d']}
          }, {applied: true}]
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
            process.stdout.write(JSON.stringify({id, result}) + '\n');
          } catch (error) {
            process.stdout.write(JSON.stringify({
              id, error: {code: 'WIRE_CONTRACT', message: error.message}
            }) + '\n');
          }
        });
        """#
}

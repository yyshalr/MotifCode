import Foundation
import MotifCore
import Testing

@Suite("Source bridge parity")
struct SourceBridgeRegressionTests {
    @Test func legacyGraphSummaryDefaultsNewSemantics() throws {
        let legacy = """
        {
          "modeDefinitions": {}, "modeCandidates": {}, "patternDefinitions": {}, "patternCandidates": {},
          "textLiterals": {}, "textCandidates": {}, "actorCandidates": {}, "dynamicGenerators": {},
          "sharedCallsites": {}, "callsiteUses": {}
        }
        """
        let graph = try JSONDecoder().decode(BridgeSourceGraphSummary.self, from: Data(legacy.utf8))
        #expect(graph.objectSemantics.isEmpty)
        #expect(graph.modeObjects.isEmpty)
    }

    @Test func rotatesDuetInstanceThroughAuthoritativeCallsite() async throws {
        let temporary = FileManager.default.temporaryDirectory.appending(path: "motif-rotate-\(UUID())")
        defer { try? FileManager.default.removeItem(at: temporary) }
        let bridge = SourceBridgeClient(appDataURL: temporary.appending(path: "app-data"), validate: { _ in })
        defer { Task { await bridge.shutdown() } }
        let scene = try await SharedCallScene(bridge, project: temporary.appending(path: "project"))
        var engine = LayerEngine()
        let layers = try await scene.bind(&engine, at: 1)
        let lead = try #require(layers.first { $0.id == "lead" })
        let peer = try #require(layers.first { $0.id == "peer" })
        // The two instances share a definition. A misleading location supplied by a client
        // must never override the bound callsite, even when the mapping claims to be exact.
        let mapping = SourceMapping(status: .exact, precision: .exact, sourceKind: "runtime-trace",
                                    callsite: peer.mapping.callsite)
        let result = try await bridge.applyTransform(
            objectId: lead.id, delta: TransformDelta(rotation: 90, pivotX: 30, pivotY: 24),
            scope: .local, mapping: mapping, parentWorldMatrix: [1, 0, 0, 1, 0, 0]
        )
        #expect(result.applied, Comment(rawValue: result.reason ?? ""))
        #expect(result.error == nil)
        #expect(result.dirtyFiles == ["scene.mjs"])
        let patched = try #require(result.patchedFiles?["scene.mjs"])
        // The actual parent maps local pivot (5,10) to stage (30,24).
        try scene.checkPatch(patched, matrix: "matrix(0 1 -1 0 15 5)")
    }

    @Test func rotatesStandardLayerWithoutReplacingAnimatedScale() async throws {
        try await withProject("standard-layer-demo") { bridge, opened in
            let result = try await bridge.applyTransform(
                objectId: "hero-emblem", delta: TransformDelta(rotation: 90, pivotX: 0, pivotY: 0), scope: .local,
                tag: "g",
                parentWorldMatrix: [2, 0, 0, 2, 0, 0], worldMatrix: [2, 0, 0, 2, 10, 0]
            )
            #expect(result.applied, Comment(rawValue: result.reason ?? ""))
            #expect(result.error == nil)
            #expect(result.dirtyFiles == [opened.entry])
            let patched = try #require(result.patchedFiles?[opened.entry])
            #expect(patched.contains(#"transform="translate(955 425) scale(${pulse}) rotate(90)""#))
        }
    }

    @Test func restoresOnlyTheRequestedFileAndSupportsUndo() async throws {
        try await withProject("standard-layer-demo") { bridge, opened in
            let file = opened.entry
            let baseline = try #require(opened.files[file])
            let otherFile = "src/badge-def.js"
            let otherBaseline = try #require(opened.files[otherFile])
            let broken = baseline + "\nconst = 1;\n"
            _ = try await bridge.submitTestText(file: otherFile, text: otherBaseline + "\n// Other draft edit\n")
            let valid = baseline + "\n// Valid draft\n"
            let edit = try await bridge.submitTestText(file: file, text: valid)
            do {
                _ = try await bridge.submitTestText(file: file, text: broken)
                Issue.record("A syntactically invalid source replaced the accepted draft.")
            } catch SourceBridgeError.remote(let code, _) {
                #expect(code == "SYNTAX_ERROR")
            }
            let current = try await bridge.workspaceSnapshot(expectedRevision: edit.revision)
            #expect(current.files[file] == valid)

            let result = try await bridge.revertFile(file)
            #expect(result.reverted)
            #expect(result.file == file)
            #expect(result.text == baseline)
            #expect(result.error == nil)
            #expect(result.revision != edit.revision)
            #expect(result.dirty)
            #expect(result.dirtyFiles == [otherFile])
            #expect(result.historyState.canUndo)
            let undo = try await bridge.undo()
            #expect(undo.patchedFiles == [file: valid])
            #expect(undo.error == nil)
        }
    }

    @Test func tracksDependenciesAcrossCompilerRebuildsAndClosesProject() async throws {
        try await withProject("standard-layer-demo") { bridge, opened in
            let source = try #require(opened.files[opened.entry])
            try await bridge.setAuthorCues([
                AuthorCue(id: "S01", label: "Intro", start: 0, end: 4, colorHex: "#FFFFFF"),
                AuthorCue(id: "S02", label: "Blend", start: 4, end: 8, colorHex: "#FFFFFF")
            ])
            let firstEdit = try await bridge.submitTestText(file: opened.entry, text: source + "\n// First edit\n")
            let secondEdit = try await bridge.submitTestText(file: opened.entry, text: source + "\n// Second edit\n")
            #expect(firstEdit.impact?.fullInvalidation == true)
            #expect(secondEdit.impact?.fullInvalidation == true)
            try await bridge.setAuthorCues([])
            let thirdEdit = try await bridge.submitTestText(file: opened.entry, text: source + "\n// Third edit\n")
            #expect(thirdEdit.impact?.fullInvalidation == true)
            try await bridge.closeProject()
            await #expect(throws: SourceBridgeError.remote(code: "INTERNAL_ERROR", message: "No project open")) {
                _ = try await bridge.diff()
            }
        }
    }

    private func withProject(
        _ fixture: String, body: (SourceBridgeClient, BridgeProjectOpenResult) async throws -> Void
    ) async throws {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("motif-bridge-\(UUID().uuidString)")
        let project = temporary.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try FileManager.default.copyItem(at: repository.appendingPathComponent("fixtures/\(fixture)"), to: project)
        let bridge = SourceBridgeClient(appDataURL: temporary.appendingPathComponent("app-data"), validate: { _ in })
        do {
            let opened = try await bridge.openProject(path: project.path, includeTrace: true)
            try await body(bridge, opened)
        } catch {
            await bridge.shutdown()
            throw error
        }
        await bridge.shutdown()
    }
}

// Unit tests supply an explicit acceptance callback. Native probes separately
// exercise the WebKit validator with the same candidate envelope.
extension SourceBridgeClient {
    func submitTestText(file: String, text: String) async throws -> BridgeSetFileResult {
        let base = try await prepareSave()
        return try await setFile(file: file, text: text, expectedRevision: base.revision, expectedText: base.files[file])
    }
}

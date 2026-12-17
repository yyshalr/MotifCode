import AVFoundation
import Foundation
import MotifCore
import Testing

@Suite("Source bridge")
struct SourceBridgeIntegrationTests {
    @Test func resolvesTheNativeBackendIndependentlyOfTheHistoricalCheckout() async throws {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let bridge = SourceBridgeClient(bridgeURL: repository.appendingPathComponent("Tools/source-bridge/bridge.cjs"))
        defer { Task { await bridge.shutdown() } }
        let ping = try await bridge.ping()
        let expected = repository.appendingPathComponent("Tools/source-bridge/runtime")
        #expect(URL(fileURLWithPath: ping.engineRoot).standardizedFileURL.path == expected.standardizedFileURL.path)
    }

    @Test func shutdownRejectsLateFrameQueries() async throws {
        let bridge = SourceBridgeClient()
        _ = try await bridge.ping()
        await bridge.shutdown()
        do {
            _ = try await bridge.ping()
            await bridge.shutdown()
            Issue.record("A late query relaunched a closed project bridge")
        } catch SourceBridgeError.processStopped { }
    }

    @Test func editsOneInstanceAndSupportsUndoRedo() async throws {
        let temporary = FileManager.default.temporaryDirectory
            .appendingPathComponent("motif-bridge-\(UUID().uuidString)", isDirectory: true)
        let project = temporary.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: project.appending(path: "assets"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let soundtrack = project.appending(path: "assets/song.wav")
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1))
        let samples = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 32000))
        samples.frameLength = samples.frameCapacity
        let channel = try #require(samples.floatChannelData?[0])
        for frame in 0..<Int(samples.frameLength) { channel[frame] = 0.2 * sin(Float(frame) * .pi / 20) }
        try AVAudioFile(forWriting: soundtrack, settings: format.settings).write(from: samples)

        let bridge = SourceBridgeClient(appDataURL: temporary.appendingPathComponent("app-data", isDirectory: true), validate: { _ in })
        do {
            async let firstPing = bridge.ping()
            async let secondPing = bridge.ping()
            let pings = try await (firstPing, secondPing)
            #expect(pings.0.ok)
            #expect(pings.0 == pings.1)

            do {
                _ = try await bridge.diff()
                Issue.record("The bridge accepted a project request before a project was opened.")
            } catch let error as SourceBridgeError {
                #expect(error == .remote(code: "INTERNAL_ERROR", message: "No project open"))
            }

            let scene = try await SharedCallScene(bridge, project: project)
            let opened = scene.opened
            #expect(opened.error == nil)
            #expect(opened.files == SharedCallScene.files)
            #expect(opened.assetFiles.contains("assets/song.wav"))
            #expect(opened.originTable.map(\.index) == Array(opened.originTable.indices))
            #expect(opened.originTable.filter { $0.tag == "g" }.map(\.file).sorted() == ["scene.mjs", "shape.mjs"])
            #expect(!opened.dirty)
            let cleanSave = try await bridge.save(bridge.prepareSave())
            #expect(cleanSave.saved)
            #expect(cleanSave.files.isEmpty)

            var engine = LayerEngine()
            let layers = try await scene.bind(&engine, at: 1)
            let object = try #require(layers.first)
            #expect(layers.map(\.id) == ["lead", "peer"])
            let editedFile = try #require(object.mapping.callsite?.file)
            let original = try #require(opened.files[editedFile])
            let sourceURL = project.appendingPathComponent(editedFile)
            let originalBytes = try Data(contentsOf: sourceURL)
            let definitionURL = project.appending(path: "shape.mjs")
            let definitionBytes = try Data(contentsOf: definitionURL)

            let scope = try await bridge.analyzeScope(objectId: object.id, operation: "transform")
            #expect(scope.scopeKind == .instance)
            #expect(scope.canLocal)
            #expect(!scope.requiresChoice)
            #expect(scope.affectedObjects == [object.id])
            #expect(scope.affectedIntervals.count == 1)
            #expect(scope.affectedIntervals.first?.start == 0 && scope.affectedIntervals.first?.end == 2)
            #expect(scope.callsiteFile == "scene.mjs")

            let edit = try await bridge.applyTransform(
                objectId: object.id,
                delta: TransformDelta(dx: 30, dy: -15),
                scope: .local
            )
            #expect(edit.applied)
            #expect(edit.dirty == true)
            #expect(edit.historyState?.canUndo == true)
            #expect(edit.dirtyFiles == [editedFile])
            let patched = try #require(edit.patchedFiles?[editedFile])
            // The parent is scaled by two. The local delta must be projected exactly once.
            let matrix = "matrix(1 0 0 1 15 -7.5)"
            try scene.checkPatch(patched, matrix: matrix)

            let diff = try await bridge.diff()
            #expect(diff.dirty)
            #expect(diff.files.count == 1)
            let item = try #require(diff.files.first)
            #expect(item.file == editedFile)
            #expect(item.unifiedDiff.contains("draw('lead', 5, seconds)"))
            #expect(item.unifiedDiff.contains(matrix))

            let undo = try await bridge.undo()
            #expect(undo.applied)
            #expect(undo.dirty == false)
            #expect(undo.patchedFiles?[editedFile] == original)
            #expect(undo.historyState?.canRedo == true)
            let cleanDiff = try await bridge.diff()
            #expect(!cleanDiff.dirty)
            #expect(cleanDiff.files.isEmpty)

            let redo = try await bridge.redo()
            #expect(redo.applied)
            #expect(redo.dirty == true)
            #expect(redo.patchedFiles?[editedFile] == patched)
            #expect(redo.historyState?.canRedo == false)
            #expect(try Data(contentsOf: sourceURL) == originalBytes)

            let review = temporary.appendingPathComponent("review", isDirectory: true)
            let result = try await bridge.exportHtmlReview(
                outputPath: review.path, mode: .bundleDirectory, inTime: 1, outTime: 2, fps: 23.976
            )
            #expect(result.packageMode == .bundleDirectory)
            #expect(result.fileCount == 2)
            #expect(result.totalBytes > 0)
            #expect(result.audioIncluded)
            let document = try String(contentsOf: review.appendingPathComponent("index.html"), encoding: .utf8)
            #expect(document.contains(matrix))
            #expect(document.contains("./assets/assets/song.wav"))
            #expect(try Data(contentsOf: review.appending(path: "assets/assets/song.wav")) == Data(contentsOf: soundtrack))
            #expect(document.contains("23.976"))

            let saved = try await bridge.save(bridge.prepareSave())
            #expect(saved.saved && !saved.dirty)
            #expect(saved.files == [editedFile])
            #expect(try String(contentsOf: sourceURL, encoding: .utf8) == patched)
            #expect(try Data(contentsOf: definitionURL) == definitionBytes)

            _ = try await bridge.submitTestText(file: editedFile, text: patched + "\n// Draft edit\n")
            let external = patched + "\n// External edit\n"
            try external.write(to: sourceURL, atomically: true, encoding: .utf8)
            let scan = try await bridge.scanExternalChanges()
            #expect(scan.dirty)
            #expect(scan.dirtyFiles == [editedFile])
            #expect(scan.conflicts.map(\.file) == [editedFile])
            do {
                _ = try await bridge.save(bridge.prepareSave())
                Issue.record("An unreviewed external edit was overwritten.")
            } catch SourceBridgeError.remote(let code, _) {
                #expect(code == "EXTERNAL_CONFLICT")
            }
            #expect(try String(contentsOf: sourceURL, encoding: .utf8) == external)
        } catch {
            await bridge.shutdown()
            throw error
        }
        await bridge.shutdown()
    }
}

// Use actual traced ESM output for the bridge contract. EditorRoundTripProbe covers WebKit.
struct SharedCallScene {
    static let files = [
        "scene.mjs": """
        import { draw } from './shape.mjs';
        export const shots = [{id:'first', start:0, end:2}, {id:'second', start:2, end:4}];
        export function frameSVG(seconds) {
          const actors = seconds < 2
            ? draw('lead', 5, seconds)
              + draw('peer', 45, seconds)
            : draw('lead', 25, seconds);
          return `<svg xmlns="http://www.w3.org/2000/svg"><g transform="matrix(2 0 0 2 20 4)">${actors}</g></svg>`;
        }
        """,
        "shape.mjs": """
        export function draw(name, x, beat) {
          return `<g id="${name}" transform="translate(${x} ${2 * beat})"><circle r="3"/></g>`;
        }
        """
    ]

    let opened: BridgeProjectOpenResult
    private let bridge: SourceBridgeClient
    private let shots = [
        AuthorCue(id: "first", label: "First", start: 0, end: 2, colorHex: ""),
        AuthorCue(id: "second", label: "Second", start: 2, end: 4, colorHex: "")
    ]

    init(_ bridge: SourceBridgeClient, project: URL) async throws {
        self.bridge = bridge
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        for (name, source) in Self.files {
            try source.write(to: project.appending(path: name), atomically: true, encoding: .utf8)
        }
        opened = try await bridge.openProject(path: project.path, includeTrace: true)
        #expect(opened.entry == "scene.mjs")
        try await bridge.setAuthorCues(shots)
    }

    private func render(_ files: [String: String], at times: [Double]) throws -> [String] {
        let directory = FileManager.default.temporaryDirectory.appending(path: "scene-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        for name in Self.files.keys {
            let text = try #require(files[name])
            try text.write(to: directory.appending(path: name), atomically: true, encoding: .utf8)
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.currentDirectoryURL = directory
        let script = "import { frameSVG } from './scene.mjs'; console.log(JSON.stringify(\(times).map(t => frameSVG(t))));"
        process.arguments = ["node", "--input-type=module", "--eval", script]
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let bytes = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
        let frames = try JSONDecoder().decode([String].self, from: bytes)
        try #require(frames.count == times.count)
        return frames
    }

    func bind(_ engine: inout LayerEngine, at time: Double) async throws -> [MotifLayer] {
        let shot = try #require(shots.first { $0.start <= time && time < $0.end })
        let trace = try await bridge.traceDraft()
        #expect(trace.revision == opened.revision)
        let xml = try XMLDocument(xmlString: render(trace.files, at: [time])[0])
        let parent = try #require(xml.rootElement()?.elements(forName: "g").first)
        #expect(parent.attribute(forName: "transform")?.stringValue == "matrix(2 0 0 2 20 4)")
        let inputs = try parent.elements(forName: "g").enumerated().map { index, group in
            let name = try #require(group.attribute(forName: "id")?.stringValue)
            let transform = try #require(group.attribute(forName: "transform")?.stringValue)
            let marker = try #require(group.attribute(forName: trace.attribute)?.stringValue)
            let chain = marker.split(separator: ":").compactMap { Int($0) }
            try #require(chain.count == 2)
            return RuntimeDOMLayerInput(
                domId: name, tag: "g", label: name, elementPath: [0, index],
                svgParentMatrix: [2, 0, 0, 2, 20, 4], svgAttrs: ["id": name, "transform": transform],
                runtimeToken: UUID().uuidString,
                bindingOrigin: BridgeRuntimeOrigin(index: chain[0], revision: trace.revision, callsiteIndices: [chain[1]])
            )
        }
        let layers = engine.buildLayerTree(navigationHint: shot.id, inputs: inputs, originTable: trace.originTable,
                                           traceRevision: trace.revision, modelObjects: opened.model?.objects ?? [],
                                           graphSummary: opened.sourceGraph)
        let bindings = try await bridge.bindFrame(layers, revision: trace.revision, timeTarget: .cue(), time: time)
        #expect(bindings.count == layers.count)
        for layer in layers {
            let binding = try #require(bindings[layer.permanentId])
            #expect(binding.callsite?.start == layer.mapping.callsite?.start)
            #expect(binding.callsite?.end == layer.mapping.callsite?.end)
            #expect(binding.callsite?.file == "scene.mjs")
            #expect(binding.definition?.file == "shape.mjs")
        }
        return layers
    }

    func checkPatch(_ patched: String, matrix: String) throws {
        let files = opened.files.merging([opened.entry: patched]) { _, new in new }
        // The clock wrapper can put unchanged lines inside one diff hunk. Check the exact
        // source of both unrelated calls, then compare the complete output across the cut.
        let untouched = ["      + draw('peer', 45, seconds)", "    : draw('lead', 25, seconds);"]
        let lines = patched.components(separatedBy: "\n")
        #expect(lines.filter { $0.contains("draw('peer'") || $0.contains("draw('lead', 25,") } == untouched)
        let times = [0.5, 1.0, 1.75, 2.0, 3.0]
        let originals = try render(opened.files, at: times)
        let modified = try render(files, at: times)
        let start = #"<g id="lead" transform=""#
        for (index, time) in times.enumerated() {
            let original = originals[index]
            let expected = time < 2 ? original.replacingOccurrences(of: start, with: start + matrix + " ") : original
            #expect(expected.contains(matrix) == (time < 2))
            #expect(modified[index] == expected)
        }
    }
}

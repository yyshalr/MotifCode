import Foundation
import MotifCore
import Testing

@Suite("Stage 3 real source bridge regressions")
struct Stage3RegressionFixTests {
    @Test func smilEditsOnlyTheTargetedKeyframeAndUpdatesTiming() async throws {
        try await withProject(html: #"""
            <!doctype html>
            <svg xmlns="http://www.w3.org/2000/svg">
              <path id="smil-morph" d="M0 0L1 1">
                <animate attributeName="d" values="M0 0L1 1;M0 0L2 2;M0 0L3 3" keyTimes="0;0.25;1" dur="2s"/>
              </path>
            </svg>
            """#) { bridge, opened in
            let track = try await inspect(bridge, "smil-morph", "d")
            let middle = try #require(track.keyframes.dropFirst().first)
            #expect(middle.id == "smil-smil-morph-d-1")

            _ = try await edit(bridge, track, "update", [
                "keyframeId": .string(middle.id), "value": .string("M0 0L9 9")
            ])
            let updated = try await inspect(bridge, "smil-morph", "d")
            #expect(updated.keyframes.map(\.value) == [.discrete("M0 0L1 1"), .discrete("M0 0L9 9"), .discrete("M0 0L3 3")])
            #expect(updated.keyframes.map(\.time.seconds) == [0, 0.5, 2])
            let missing = try await bridge.editAnimationKeyframe(payload: [
                "action": .string("update"), "mechanism": .string("svgSMIL"),
                "layerId": .string("smil-morph"), "propertyKey": .string("d"),
                "keyframeId": .string("smil-smil-morph-d-99"), "time": .number(0), "value": .string("M0 0L99 99")
            ])
            #expect(!missing.applied)

            let ease: MotifJSONValue = .object(["speed": .number(0), "influence": .number(0.4)])
            let eased = try await edit(bridge, updated, "setEase", [
                "keyframeIds": .array([.string(middle.id)]),
                "outInterp": .string("bezier"), "outEase": ease, "inEase": ease
            ])
            let splineSource = try #require(eased.patchedFiles?[opened.entry])
            #expect(splineSource.contains("calcMode=\"spline\""))
            #expect(splineSource.contains("keySplines="))
            let spline = try await inspect(bridge, "smil-morph", "d")
            #expect(spline.keyframes.dropFirst().first?.outInterp == .bezier)

            let reversed = try await edit(bridge, spline, "timeReverse")
            #expect(reversed.patchedFiles?[opened.entry]?.contains("calcMode=\"spline\"") == true)
            let result = try await inspect(bridge, "smil-morph", "d")
            #expect(result.keyframes.map(\.value) == [.discrete("M0 0L3 3"), .discrete("M0 0L9 9"), .discrete("M0 0L1 1")])
            #expect(result.keyframes.map(\.time.seconds) == [0, 1.5, 2])

            let id = try key(in: result, at: 1).id
            let partial = try await bridge.editAnimationKeyframe(payload: [
                "action": .string("setEase"), "layerId": .string(result.layerId),
                "propertyKey": .string(result.propertyKey), "mechanism": .string(result.mechanism.rawValue),
                "keyframeId": .string(id), "outInterp": .string("hold")
            ]).editResult
            #expect(!partial.applied)
            #expect(partial.reason?.contains("所有出段") == true)
            let unchanged = try await inspect(bridge, "smil-morph", "d")
            #expect(unchanged.keyframes == result.keyframes)
            let held = try await edit(bridge, unchanged, "setEase", [
                "keyframeIds": .array(unchanged.keyframes.dropLast().map { .string($0.id) }), "outInterp": .string("hold")
            ])
            #expect(held.patchedFiles?[opened.entry]?.contains("calcMode=\"discrete\"") == true)
            let heldTrack = try await inspect(bridge, "smil-morph", "d")
            let linear = try await edit(bridge, heldTrack, "setEase", [
                "keyframeIds": .array(heldTrack.keyframes.dropLast().map { .string($0.id) }), "outInterp": .string("linear")
            ])
            let linearSource = try #require(linear.patchedFiles?[opened.entry])
            #expect(linearSource.contains("calcMode=\"linear\""))
            #expect(!linearSource.contains("keySplines="))
        }
    }

    @Test func waapiEditsTheExistingAnimateArray() async throws {
        try await withProject(html: #"""
            <!doctype html>
            <svg xmlns="http://www.w3.org/2000/svg"><rect id="waapi-shape" width="10" height="10"/></svg>
            <script>
              const el = document.getElementById('waapi-shape');
              el.animate([
                { opacity: 0.1 },
                { opacity: 0.3, fill: '#112233', offset: 0.375 },
                { opacity: 0.9 }
              ], { duration: 2000, fill: 'both' });
            </script>
            """#) { bridge, opened in
            var track = try await inspect(bridge, "waapi-shape", "opacity")
            #expect(track.mechanism == .waapi)
            let originalFill = try await inspect(bridge, "waapi-shape", "fill")
            let middleId = try key(in: track, at: 1).id
            let updated = try await edit(bridge, track, "update", [
                "keyframeId": .string(middleId), "value": .number(0.6)
            ], inferMechanism: true)
            #expect(updated.patchedFiles?[opened.entry]?.contains("<animate") == false)
            track = try await inspect(bridge, "waapi-shape", "opacity")
            #expect(track.keyframes.map(\.value) == [.scalar(0.1), .scalar(0.6), .scalar(0.9)])
            #expect(track.keyframes.map(\.time.seconds) == [0, 0.75, 2])

            _ = try await edit(bridge, track, "move", ["keyframeId": .string(middleId), "time": .number(0.5)])
            track = try await inspect(bridge, "waapi-shape", "opacity")
            #expect(track.keyframes.map(\.time.seconds) == [0, 0.5, 2])

            _ = try await edit(bridge, track, "copy", ["keyframeId": .string(try key(in: track, at: 1).id), "time": .number(1.25)])
            track = try await inspect(bridge, "waapi-shape", "opacity")
            #expect(track.keyframes.map(\.value) == [.scalar(0.1), .scalar(0.6), .scalar(0.6), .scalar(0.9)])
            #expect(track.keyframes.map(\.time.seconds) == [0, 0.5, 1.25, 2])

            _ = try await edit(bridge, track, "batchMove", [
                "keyframeIds": .array(track.keyframes.dropFirst().prefix(2).map { .string($0.id) }), "deltaTime": .number(0.25)
            ])
            track = try await inspect(bridge, "waapi-shape", "opacity")
            #expect(track.keyframes.map(\.time.seconds) == [0, 0.75, 1.5, 2])

            let eased = try await edit(bridge, track, "setEase", [
                "keyframeId": .string(try key(in: track, at: 2).id), "outInterp": .string("hold")
            ])
            #expect(eased.patchedFiles?[opened.entry]?.contains("steps(") == true)
            track = try await inspect(bridge, "waapi-shape", "opacity")
            #expect(track.keyframes.dropFirst(2).first?.outInterp == .hold)

            let reversed = try await edit(bridge, track, "timeReverse")
            let source = try #require(reversed.patchedFiles?[opened.entry])
            #expect(source.contains("el.animate("))
            #expect(source.contains("{ duration: 2000, fill: 'both' }"))
            #expect(!source.contains("<animate"))
            track = try await inspect(bridge, "waapi-shape", "opacity")
            #expect(track.mechanism == .waapi)
            #expect(track.keyframes.map(\.value) == [.scalar(0.9), .scalar(0.6), .scalar(0.6), .scalar(0.1)])
            #expect(track.keyframes.map(\.time.seconds) == [0, 0.5, 1.25, 2])
            let preservedFill = try await inspect(bridge, "waapi-shape", "fill")
            #expect(preservedFill.keyframes.map(\.time) == originalFill.keyframes.map(\.time))
            #expect(preservedFill.keyframes.map(\.value) == originalFill.keyframes.map(\.value))
        }
    }

    @Test func cssEditsStopsInTheExistingKeyframesRule() async throws {
        try await withProject(html: #"""
            <!doctype html>
            <style>
              #css-shape { animation-name: fade; animation-duration: 2s; }
              @keyframes fade {
                from { opacity: 0.1; }
                37.5% { opacity: 0.3; fill: #112233; }
                to { opacity: 0.9; }
              }
            </style>
            <svg xmlns="http://www.w3.org/2000/svg"><rect id="css-shape" width="10" height="10"/></svg>
            """#) { bridge, opened in
            var track = try await inspect(bridge, "css-shape", "opacity")
            #expect(track.mechanism == .cssKeyframes)
            let originalFill = try await inspect(bridge, "css-shape", "fill")
            _ = try await edit(bridge, track, "upsert", ["time": .number(0.75), "value": .number(0.4)])
            track = try await inspect(bridge, "css-shape", "opacity")
            #expect(track.keyframes.map(\.value) == [.scalar(0.1), .scalar(0.4), .scalar(0.9)])

            _ = try await edit(bridge, track, "create", ["time": .number(1.5), "value": .number(0.75)])
            track = try await inspect(bridge, "css-shape", "opacity")
            _ = try await edit(bridge, track, "update", [
                "keyframeId": .string(try key(in: track, at: 1).id), "value": .number(0.6)
            ])
            track = try await inspect(bridge, "css-shape", "opacity")
            #expect(track.keyframes.map(\.value) == [.scalar(0.1), .scalar(0.6), .scalar(0.75), .scalar(0.9)])
            _ = try await edit(bridge, track, "move", [
                "keyframeId": .string(try key(in: track, at: 1).id), "time": .number(0.5)
            ])
            track = try await inspect(bridge, "css-shape", "opacity")
            #expect(track.keyframes.map(\.time.seconds) == [0, 0.5, 1.5, 2])

            let eased = try await edit(bridge, track, "setEase", [
                "keyframeId": .string(try key(in: track, at: 1).id), "outInterp": .string("bezier"),
                "bezierSpline": .array([.number(0.2), .number(0), .number(0.8), .number(1)])
            ])
            #expect(eased.patchedFiles?[opened.entry]?.contains("animation-timing-function: cubic-bezier(") == true)
            track = try await inspect(bridge, "css-shape", "opacity")
            #expect(track.keyframes.dropFirst().first?.outInterp == .bezier)
            _ = try await edit(bridge, track, "delete", ["keyframeId": .string(try key(in: track, at: 1).id)])
            track = try await inspect(bridge, "css-shape", "opacity")
            #expect(track.keyframes.map(\.value) == [.scalar(0.1), .scalar(0.75), .scalar(0.9)])

            let reversed = try await edit(bridge, track, "timeReverse")
            #expect(reversed.patchedFiles?[opened.entry]?.contains("@keyframes fade") == true)
            track = try await inspect(bridge, "css-shape", "opacity")
            #expect(track.keyframes.map(\.value) == [.scalar(0.9), .scalar(0.75), .scalar(0.1)])
            #expect(track.keyframes.map(\.time.seconds) == [0, 0.5, 2])
            let preservedFill = try await inspect(bridge, "css-shape", "fill")
            #expect(preservedFill.keyframes.map(\.time) == originalFill.keyframes.map(\.time))
            #expect(preservedFill.keyframes.map(\.value) == originalFill.keyframes.map(\.value))
        }
    }

    @Test func jsSequenceBindingsRoundTripThroughInspectionAndUndoRedo() async throws {
        let nestedAttribute = #"data-note="${({ text: 'fake " d="wrong" }' }).text.length ? 'ok' : 'empty'}""#
        try await withProject(scene: { source in
            source.replacingOccurrences(
                of: "import { renderBadge } from './badge-def.js';",
                with: "import {\n  renderBadge\n} from './badge-def.js'"
            ).replacingOccurrences(
                of: "</svg>", with: "  <path id=\"path-proof\" \(nestedAttribute) d=\"M0 0L5 5\"/>\n</svg>"
            )
        }) { bridge, opened in
            let specs: [(id: String, property: String, type: String, value: MotifJSONValue)] = [
                ("emblem-core", "opacity", "scalar", .number(0.4)),
                ("stage-title", "fill", "color", .string("#112233")),
                ("path-proof", "d", "path", .string("M0 0L10 10"))
            ]
            let previous = try await bridge.inspectAnimations().tracks
            var sources: [String] = []
            for spec in specs {
                let result = try await apply(bridge, [
                    "action": .string("create"), "mechanism": .string("jsKeyframes"),
                    "layerId": .string(spec.id), "permanentId": .string("persistent-\(spec.id)"),
                    "propertyKey": .string(spec.property), "valueType": .string(spec.type),
                    "time": .number(0), "value": spec.value
                ])
                let source = try #require(result.patchedFiles?[opened.entry])
                #expect(source.contains("from './badge-def.js'"))
                #expect(source.components(separatedBy: "motif:keyframes:start").count ==
                        opened.files[opened.entry]?.components(separatedBy: "motif:keyframes:start").count)
                #expect(!source.contains("&quot;"))
                sources.append(source)
            }

            let inspected = try await bridge.inspectAnimations()
            #expect(inspected.tracks.count == previous.count + 3)
            #expect(sources[1].contains("#112233"))
            #expect(sources[2].contains(nestedAttribute))
            for spec in specs {
                let track = try #require(inspected.tracks.first { $0.layerId == spec.id && $0.propertyKey == spec.property })
                #expect(track.objectPermanentId == "persistent-\(spec.id)")
                #expect(track.mechanism == .jsKeyframes)
                #expect(track.valueType == spec.type)
                #expect(track.keyframes.count == 1)
            }
            #expect(inspected.tracks.first { $0.propertyKey == "opacity" }?.keyframes.first?.value == .scalar(0.4))
            #expect(inspected.tracks.first { $0.layerId == "path-proof" && $0.propertyKey == "d" }?.keyframes.first?.value == .discrete("M0 0L10 10"))

            let undo = try await bridge.undo()
            #expect(undo.applied && undo.error == nil)
            #expect(undo.patchedFiles?[opened.entry] == sources[1])
            #expect(try await bridge.inspectAnimations().tracks.count == previous.count + 2)
            let redo = try await bridge.redo()
            #expect(redo.applied && redo.error == nil)
            #expect(redo.patchedFiles?[opened.entry] == sources[2])
            #expect(try await bridge.inspectAnimations() == inspected)

            let path = try #require(inspected.tracks.first { $0.layerId == "path-proof" && $0.propertyKey == "d" })
            let updated = try await edit(bridge, path, "update", [
                "keyframeId": .string(try key(in: path, at: 0).id), "value": .string("M0 0L12 12")
            ])
            let pathSource = try #require(updated.patchedFiles?[opened.entry])
            #expect(pathSource.contains(nestedAttribute))
            #expect(pathSource == sources[2].replacingOccurrences(of: "M0 0L10 10", with: "M0 0L12 12"))
            #expect(!pathSource.contains("&quot;"))
            #expect(try await inspect(bridge, "path-proof", "d").keyframes.first?.value == .discrete("M0 0L12 12"))

            let alternateQuotes = pathSource
                .replacingOccurrences(of: #""v":"M0 0L12 12""#, with: "v: /* original */ 'M0 0L12 12'")
                .replacingOccurrences(of: #""permanentId":"persistent-path-proof""#, with: "'permanentId': 'persistent-path-proof'")
            #expect(alternateQuotes != pathSource)
            let draft = try await bridge.submitTestText(file: opened.entry, text: alternateQuotes)
            try #require(draft.error == nil)
            let reloaded = try await inspect(bridge, "path-proof", "d")
            #expect(reloaded.id == path.id)
            #expect(reloaded.objectPermanentId == "persistent-path-proof")
            #expect(reloaded.keyframes.first?.value == .discrete("M0 0L12 12"))
        }
    }

    @Test func propertiesReportGeneratorsSharedDefinitionsAndOpaqueValues() async throws {
        try await withProject { bridge, opened in
            let sparkle = try await bridge.inspectProperties(
                layerId: "sparkle-ring", svgAttrs: ["opacity": "1"], computedStyles: [:]
            )
            let generator = try #require(sparkle.properties.first { $0.propertyKey == "opacity" })
            #expect(generator.mechanism == .generatorOrLoop)
            #expect(generator.scopeKind == .generator)
            #expect(!generator.canDirectWrite)
            #expect(generator.affectedCount == 6)
            #expect(!generator.affectedInstances.isEmpty)
            let sourceLocation = try #require(generator.sourceLocation)
            #expect(sourceLocation.file == opened.entry)
            let generatorSource = try #require(opened.files[sourceLocation.file])
            let utf16 = generatorSource as NSString
            try #require(sourceLocation.start >= 0 && sourceLocation.end > sourceLocation.start && sourceLocation.end <= utf16.length)
            let declaration = utf16.substring(with: NSRange(location: sourceLocation.start, length: sourceLocation.end - sourceLocation.start))
            #expect(declaration.contains("function renderSparkles"))

            let badge = try await bridge.inspectProperties(
                layerId: "badge-left", svgAttrs: ["transform": "translate(540 680)"], computedStyles: [:]
            )
            let shared = try #require(badge.properties.first { $0.propertyKey == "transform" })
            #expect(shared.mechanism == .sharedDefinition || shared.mechanism == .customFunction)
            #expect(shared.scopeKind == .definition)
            #expect(shared.definitionLocation?.file == "src/badge-def.js")

            let core = try await bridge.inspectProperties(
                layerId: "emblem-core", svgAttrs: [:], computedStyles: ["stroke": "rgb(10, 20, 30)"]
            )
            let opaque = try #require(core.properties.first { $0.propertyKey == "stroke" })
            #expect(opaque.mechanism == .mixedOrOpaque)
            #expect(opaque.currentValue == "rgb(10, 20, 30)")
            #expect(opaque.sourceLocation?.file == opened.entry)
            #expect(!opaque.canDirectWrite)

            let location = try #require(opaque.sourceLocation)
            let mapped = try await bridge.inspectProperties(
                layerId: "runtime-collection", svgAttrs: ["opacity": "0.5"], computedStyles: [:],
                semanticRole: "dynamicCollection", layerKind: "dynamic", dynamicCount: 9,
                mapping: SourceMapping(status: .dynamicParent, precision: .indirect, definition: location)
            )
            let mappedGenerator = try #require(mapped.properties.first { $0.propertyKey == "opacity" })
            #expect(mappedGenerator.mechanism == .generatorOrLoop)
            #expect(mappedGenerator.affectedCount == 9)
            #expect(mappedGenerator.sourceLocation?.start == location.start)
            #expect(mappedGenerator.currentValue == "0.5")
        }
    }

    @Test func rootInsertionPrefersTheEntryOverTheActiveHelper() async throws {
        try await withProject { bridge, opened in
            let helperFile = "src/badge-def.js"
            let helper = try #require(opened.files[helperFile])
            let alternateRoot = #"export const icon = `<svg><g id="helper-group"><circle r="2"/></g></svg>`;"#
            let draft = try await bridge.submitTestText(file: helperFile, text: helper + "\n" + alternateRoot)
            try #require(draft.error == nil)

            let layer = try await bridge.createLayer(
                file: helperFile, parentId: nil, layerId: "new-layer", label: "New Layer", tag: "rect", attributes: [:]
            )
            try #require(layer.applied, Comment(rawValue: layer.reason ?? "Layer creation failed"))
            #expect(layer.patchedFiles?[opened.entry]?.contains("id=\"new-layer\"") == true)
            #expect(layer.patchedFiles?[helperFile] == nil)
            let vector = try await bridge.createVectorShape(
                file: helperFile, parentId: nil, layerId: "new-path", label: "New Path", tag: "path",
                attributes: ["d": "M0 0L2 2"], textContent: nil
            )
            try #require(vector.applied, Comment(rawValue: vector.reason ?? "Vector creation failed"))
            #expect(vector.patchedFiles?[opened.entry]?.contains("id=\"new-path\"") == true)
            #expect(vector.patchedFiles?[helperFile] == nil)

            let child = try await bridge.createLayer(
                file: opened.entry, parentId: "helper-group", layerId: "new-child", label: "New Child", tag: "circle", attributes: [:]
            )
            try #require(child.applied, Comment(rawValue: child.reason ?? "Child layer creation failed"))
            #expect(child.patchedFiles?[helperFile]?.contains("id=\"new-child\"") == true)
            #expect(child.patchedFiles?[opened.entry] == nil)
        }
    }

    private func inspect(_ bridge: SourceBridgeClient, _ layer: String, _ property: String) async throws -> AnimationTrack {
        let animation = try await bridge.inspectAnimations()
        return try #require(animation.tracks.first { $0.layerId == layer && $0.propertyKey == property })
    }

    private func key(in track: AnimationTrack, at index: Int) throws -> AnimationKeyframe {
        try #require(track.keyframes.dropFirst(index).first)
    }

    private func edit(
        _ bridge: SourceBridgeClient, _ track: AnimationTrack, _ action: String,
        _ fields: [String: MotifJSONValue] = [:], inferMechanism: Bool = false
    ) async throws -> BridgeEditResult {
        var payload = fields
        payload["action"] = .string(action)
        payload["layerId"] = .string(track.layerId)
        payload["propertyKey"] = .string(track.propertyKey)
        if !inferMechanism { payload["mechanism"] = .string(track.mechanism.rawValue) }
        payload["duration"] = .number(track.durationTicks.seconds)
        if let location = track.sourceLocation {
            payload["sourceLocation"] = .object([
                "file": .string(location.file), "start": .number(Double(location.start)), "end": .number(Double(location.end))
            ])
        }
        return try await apply(bridge, payload)
    }

    private func apply(_ bridge: SourceBridgeClient, _ payload: [String: MotifJSONValue]) async throws -> BridgeEditResult {
        let edit = try await bridge.editAnimationKeyframe(payload: payload).editResult
        try #require(edit.applied, Comment(rawValue: edit.reason ?? "Keyframe edit failed"))
        #expect(edit.error == nil)
        return edit
    }

    private func withProject(
        html: String? = nil, scene: ((String) -> String)? = nil,
        _ body: (SourceBridgeClient, BridgeProjectOpenResult) async throws -> Void
    ) async throws {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("motif-stage3-\(UUID().uuidString)")
        let project = temporary.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporary) }

        let entry: String
        if let html {
            entry = "index.html"
            try FileManager.default.createDirectory(at: project, withIntermediateDirectories: false)
            try html.write(to: project.appendingPathComponent(entry), atomically: true, encoding: .utf8)
        } else {
            entry = "src/scene.js"
            try FileManager.default.copyItem(at: repository.appendingPathComponent("fixtures/standard-layer-demo"), to: project)
            if let scene {
                let file = project.appendingPathComponent(entry)
                let source = try String(contentsOf: file, encoding: .utf8)
                try scene(source).write(to: file, atomically: true, encoding: .utf8)
            }
        }

        let bridge = SourceBridgeClient(
            bridgeURL: repository.appendingPathComponent("Tools/source-bridge/bridge.cjs"),
            appDataURL: temporary.appendingPathComponent("app-data"),
            validate: { _ in }
        )
        do {
            let opened = try await bridge.openProject(path: project.path, entry: entry)
            try #require(opened.error == nil)
            try await body(bridge, opened)
        } catch {
            await bridge.shutdown()
            throw error
        }
        await bridge.shutdown()
    }
}

import AppKit
import MotifCore
import WebKit

// Tools/test-editor-roundtrip.sh supplies a private, unmodified copy and runs each phase in a new process.
// This exercises the production store, renderer and transaction validator. GUI checks run separately.
@main @MainActor
struct EditorRoundTripProbe {
    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ message: String) { description = message }
    }

    struct ActorFrame: Codable {
        let time: Double
        let opacity: Double
        let x: Double
        let y: Double
        let parentA: Double
        let parentB: Double
        let parentC: Double
        let parentD: Double
        let artwork: String
    }

    struct Reference: Codable {
        let identity: String
        let original: ActorFrame
        let replacement: String
        let otherScene: String
        let shapeID: String
    }

    let root: URL
    let store: WorkbenchStore
    let stage: MotifStageWebView.Coordinator
    let webView: WKWebView
    let actorID = "folio-peek"

    init(root: URL) {
        self.root = root
        let store = WorkbenchStore()
        let stage = MotifStageWebView.Coordinator(store: store)
        self.store = store
        self.stage = stage
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(stage.schemeHandler, forURLScheme: "motif")
        configuration.userContentController.add(stage, name: "motifStage")
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 960, height: 540), configuration: configuration)
        stage.attach(webView: webView)
    }

    static func main() async {
        NSApplication.shared.setActivationPolicy(.prohibited)
        do {
            let scratch = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().resolvingSymlinksInPath()
            if scratch.lastPathComponent.hasPrefix("motif-roundtrip."), CommandLine.arguments.dropFirst().first == "regressions" {
                try await regressions(in: scratch, names: Array(CommandLine.arguments.dropFirst(2)))
                return
            }
            if scratch.lastPathComponent.hasPrefix("motif-roundtrip."), CommandLine.arguments.count == 4,
               CommandLine.arguments[1] == "original" {
                try await original(in: scratch, sample: CommandLine.arguments[2], phase: CommandLine.arguments[3])
                return
            }
            guard scratch.lastPathComponent.hasPrefix("motif-roundtrip."), CommandLine.arguments.count == 3,
                  let sample = Sample(rawValue: CommandLine.arguments[1]), ["edit", "reopen"].contains(CommandLine.arguments[2]) else {
                throw Failure("Use Tools/test-editor-roundtrip.sh.")
            }
            let root = scratch.appendingPathComponent(sample.rawValue)
            guard root.resolvingSymlinksInPath().path == root.path else { throw Failure("Unsafe working copy") }
            let probe = EditorRoundTripProbe(root: root)
            try await probe.open(sample)
            let record = scratch.appendingPathComponent("reference.json")
            if sample != .project {
                try await probe.exercise(sample, edit: CommandLine.arguments[2] == "edit", record: record)
            } else if CommandLine.arguments[2] == "edit" {
                let expected = try await probe.edit()
                try JSONEncoder().encode(expected).write(to: record)
            } else {
                let expected = try JSONDecoder().decode(Reference.self, from: Data(contentsOf: record))
                try await probe.verify(expected)
                print("PASS fresh process restored identity, two authored keys, edited motion and shot scope")
            }
            await probe.store.bridge?.shutdown()
        } catch {
            FileHandle.standardError.write(Data("FAIL \(error)\n".utf8))
            exit(1)
        }
    }

    func check(_ ok: Bool, _ message: String) throws {
        if !ok { throw Failure("\(message) [\(store.currentTime)s, \(store.errorBanner ?? store.statusMessage)]") }
    }

    func open(_ sample: Sample) async throws {
        if sample == .document { webView.setFrameSize(NSSize(width: 824, height: 486)) }
        try check(await store.openProject(url: root), "Failed to open the copied project")
        guard let client = store.bridge else { throw Failure("SourceBridge not running") }
        let ping = try await client.ping()
        let runtime = URL(fileURLWithPath: "Tools/source-bridge/runtime").resolvingSymlinksInPath()
        try check(URL(fileURLWithPath: ping.engineRoot).resolvingSymlinksInPath().path == runtime.path,
                  "Wrong SourceBridge \(ping.engineRoot)")
        try check(store.entry == sample.entry, "Unexpected entry \(store.entry)")
        try await reload()
        print("OPEN \(store.entry) with \(ping.engineRoot)")
    }

    func reload() async throws {
        let generation = store.stageReadyGeneration
        stage.syncIfNeeded(stageVersion: store.stageVersion)
        try check(await store.waitForStageReload(previousGeneration: generation, timeoutSeconds: 20), "Stage failed to reload")
        try check(store.sourceSyntaxError == nil && store.errorBanner == nil, "Invalid candidate")
    }

    func read<Value: Decodable>(_ js: String, _ arguments: [String: Any] = [:]) async throws -> Value {
        let result = try await webView.callAsyncJavaScript("return JSON.stringify((() => {\(js)})())",
                                                           arguments: arguments, contentWorld: .page)
        guard let json = result as? String else { throw Failure("Missing DOM sample") }
        return try JSONDecoder().decode(Value.self, from: Data(json.utf8))
    }

    func actor() async throws -> ActorFrame {
        try await read("""
            const svg = document.querySelector('svg');
            const nodes = svg.querySelectorAll('[data-character="folio-peek"]');
            if (nodes.length !== 1) throw Error('Expected exactly one folio-peek');
            const element = nodes[0];
            const world = svg.getScreenCTM().inverse().multiply(element.getScreenCTM());
            const parent = svg.getScreenCTM().inverse().multiply(element.parentElement.getScreenCTM());
            return {time:svg.getCurrentTime(), opacity:Number(getComputedStyle(element).opacity),
                    parentA:parent.a, parentB:parent.b, parentC:parent.c, parentD:parent.d,
                    x:world.e, y:world.f, artwork:element.innerHTML};
            """)
    }

    func moved(_ original: ActorFrame, opacity: Double, editedAt: ActorFrame? = nil) async throws {
        let actual = try await actor()
        try check(abs(original.time - actual.time) < 0.001 && abs(actual.opacity - opacity) < 0.001,
                  "Expected opacity \(opacity), got \(actual.opacity)")
        // The authored delta is local to an animated camera. Invert at the edit time,
        // then project through the independently sampled, unmodified camera at this time.
        let camera = editedAt ?? original
        let determinant = camera.parentA * camera.parentD - camera.parentB * camera.parentC
        let localX = 7 * camera.parentD / determinant, localY = -7 * camera.parentB / determinant
        let dx = original.parentA * localX + original.parentC * localY
        let dy = original.parentB * localX + original.parentD * localY
        try check(abs(actual.x - original.x - dx) < 0.002 && abs(actual.y - original.y - dy) < 0.002,
                  "Unexpected stage translation \(actual.x - original.x), \(actual.y - original.y)")
        try check(original.artwork == actual.artwork, "Underlying character motion changed")
    }

    func keys(_ expected: [Double], for layerID: String? = nil, mechanism: AnimationSourceMechanism? = nil) throws {
        let tracks = store.animationTracks.filter {
            $0.layerId == (layerID ?? actorID) && $0.propertyKey == "opacity" && $0.isRealKeyframeTrack
        }
        if let mechanism {
            try check(tracks.first?.mechanism == mechanism && tracks.first?.editable == true, "Missing editable \(mechanism) track")
        }
        let times = tracks.flatMap(\.keyframes).map(\.time.seconds)
        try check(tracks.count == (expected.isEmpty ? 0 : 1) && times.count == expected.count &&
                  zip(times, expected).allSatisfy { abs($0 - $1) < 0.0001 }, "Expected keys \(expected), got \(times)")
    }

    struct VectorReceipt: Codable {
        let path: [Int]
        let identity: String
        let geometry: String
    }

    @discardableResult
    func vectors(retaining: Bool = false) async throws -> [VectorReceipt] {
        var receipts = [VectorReceipt]()
        func flat(_ layers: [MotifLayer]) -> [MotifLayer] { layers.flatMap { [$0] + flat($0.children) } }
        let groups = flat(store.layers).filter { $0.kind == .dynamic && $0.dynamicCount == 37 }
        try check(groups.count == 1 && groups[0].runtimeToken == nil &&
                  groups[0].children.map(\.tag) == (0..<37).map { $0 % 3 == 0 ? "path" : "circle" } &&
                  groups[0].children.compactMap { $0.bindingOrigin?.iterationIndex } == Array(0..<37),
                  "Expected exactly the 37 indexed stars and no unrelated geometry")
        let members = await store.inspectRuntimeNodes(layerIds: [groups[0].permanentId])
        try check(members?.nodes.filter(\.found).compactMap(\.id) == groups[0].children.map(\.id),
                  "A virtual collection must inspect each bound member, in order")
        // These addresses sample the known, paused frame only. Mutation uses the newly bound layer ID.
        for (path, tag) in [([2,42,0], "path"), ([2,41], "circle"), ([2,1], "rect"), ([2,2], "path")] {
            let source = store.files
            guard let layer = store.findLayer(elementPath: path, in: store.layers),
                  layer.tag == tag, layer.domId == nil, layer.runtimeOperable else {
                throw Failure("Missing anonymous \(tag) at \(path)")
            }
            let sample = """
                const copy = document.querySelector('svg').cloneNode(true);
                const el = path.reduce((parent, index) => parent.children[index], copy);
                el.remove();
                return [el.outerHTML, copy.outerHTML];
                """
            let before: [String] = try await read(sample, ["path": path])
            store.selectLayer(layer.id, jumpToSource: false)
            await store.enterVectorEditMode(for: layer)
            guard let first = store.activeVectorPath?.subpaths.first?.anchors.first?.point else {
                throw Failure("No editable anchor for \(tag)")
            }
            let edit = await store.moveVectorAnchor(index: 0, dx: 1, dy: 0)
            try check(edit?.applied == true && store.files != source, edit?.reason ?? "No \(tag) patch")
            try await reload()
            let point: [Double] = try await read("""
                const el = path.reduce((parent, index) => parent.children[index], document.querySelector('svg'));
                if (el.localName !== 'path') throw Error('Expected edited path');
                const start = el.getPointAtLength(0);
                return [start.x, start.y];
                """, ["path": path])
            let after: [String] = try await read(sample, ["path": path])
            try check(abs(point[0] - first.x - 1) < 0.01 && abs(point[1] - first.y) < 0.01,
                      "Wrong anchor displacement in \(tag) at \(path)")
            let rebound = store.findLayer(elementPath: path, in: store.layers)
            try check(rebound?.permanentId == layer.permanentId && rebound?.runtimeOperable == true &&
                      rebound?.bindingOrigin != nil, "Converted geometry lost the selected instance at \(path)")
            try check(before[0] != after[0] && before[1] == after[1], "Changed another node while editing \(path)")
            store.selectTool(.select)
            let d: String = try await read("""
                return path.reduce((p,i)=>p.children[i],document.querySelector('svg')).getAttribute('d')
                """, ["path": path])
            receipts.append(VectorReceipt(path: path, identity: layer.permanentId, geometry: d))
            if retaining { continue }
            await store.undo()
            try await reload()
            let restored: [String] = try await read(sample, ["path": path])
            try check(restored == before && store.files == source, "Undo failed for \(tag)")
            print("PASS anonymous \(tag) \(path) moved one anchor in WebKit, peers intact, undo restored source and DOM")
        }
        return receipts
    }

    func playback() async throws {
        await store.seek(to: 2)
        store.isAudioMuted = true
        struct Snapshot: Decodable {
            struct Layer: Decodable { let runtimeOperable: Bool }
            let frameCurrent: Bool
            let layers: [Layer]
        }
        let client = MCPWorkbenchBridge(store: store)
        func snapshot() async throws -> Snapshot {
            let result = await client.callTool(name: "motif_get_layers", arguments: ["flat": .bool(true), "includeRuntime": .bool(false)])
            guard !result.isError, let json = result.content.first?.text else { throw Failure("Missing cached layer tree") }
            return try JSONDecoder().decode(Snapshot.self, from: Data(json.utf8))
        }
        let ready = try await snapshot()
        try check(ready.frameCurrent && ready.layers.contains { $0.runtimeOperable }, "Valid frame lost its operations")
        store.startPlayback()
        let playing = try await snapshot()
        try check(!playing.frameCurrent && !playing.layers.isEmpty && !playing.layers.contains { $0.runtimeOperable },
                  "MCP offered stale playback nodes as live targets")
        for _ in 0..<80 {
            try await Task.sleep(for: .milliseconds(20))
            if store.currentTime > 2.10 { break }
        }
        store.stopPlayback()
        try check(!store.hasCurrentRuntimeFrame && store.frameSource == nil, "Pause reused the previous seek")
        let frame = try await actor()
        try check(frame.time > 2.05 && frame.time < 2.6 && abs(frame.opacity - (frame.time - 1.7)) < 0.002,
                  "Playback did not sample the opacity curve at \(frame.time)s")
        print("PASS live playback at \(frame.time)s sampled opacity \(frame.opacity)")
    }

    func otherScene() async throws -> String {
        await store.seek(to: 12)
        return try await read("""
            const svg = document.querySelector('svg');
            if (svg.querySelector('[data-character="folio-peek"]')) throw Error('Expected a different actor');
            return svg.innerHTML;
            """)
    }

    func replacement() async throws -> String {
        await store.seek(to: 1)
        try check(store.findLayer(id: actorID, in: store.layers) == nil, "Disappeared actor remained live")
        return try await read("""
            const ring = document.querySelector('svg').children[2].children[44];
            if (ring.dataset.character || Math.abs(Number(getComputedStyle(ring).opacity) - .697) > .001)
              throw Error('Unexpected object occupying the prior actor address');
            return ring.outerHTML;
            """)
    }

    func checkNavigation(_ layer: MotifLayer) throws {
        func text(_ site: MotifCore.SourceLocation) throws -> String {
            guard let file = store.files[site.file] as NSString?, site.start >= 0,
                  site.start < site.end, site.end <= file.length else { throw Failure("Invalid UTF-16 span") }
            return file.substring(with: NSRange(location: site.start, length: site.end - site.start))
        }
        guard let call = layer.mapping.callsite, let definition = layer.mapping.definition,
              layer.mapping.fallbackTier == .callsite, call.file == "src/full-v2-stage-early.js",
              definition.file == "src/character-xiaot.js" else { throw Failure("Missing separate instance and definition") }
        try check(try text(call) == "player(c,'folio-peek',track)", "Navigation diverged from the edit site")
        try check(try text(definition).hasPrefix("function character("), "Wrong shared definition")
        print("PASS resolved instance \(call.file):\(call.line ?? 0) and definition \(definition.file):\(definition.line ?? 0)")
    }

    func edit() async throws -> Reference {
        let source = store.files
        let ring = try await replacement()
        let other = try await otherScene()
        await store.seek(to: 2)
        let start = try await actor()
        await store.seek(to: 2.5)
        try check(store.navigationCue?.id == "title-01", "Wrong P01 shot")
        let original = try await actor()
        try await vectors()
        guard let layer = store.findLayer(id: actorID, in: store.layers), layer.bindingOrigin != nil else {
            throw Failure("Missing live actor origin")
        }
        try checkNavigation(layer)
        store.selectLayer(layer.id, jumpToSource: false)
        await store.refreshSelectedLayerProperties()
        let caps = store.layerProperties.first { $0.propertyKey == "opacity" }?.capabilities
        try check(caps?.runtime == true && caps?.modify == true && caps?.persist == true &&
                  caps?.createTrack == true && caps?.editTrack == false, "Missing independent opacity edit plans")
        try keys([])
        let undoBefore = store.canUndo
        guard let shot = store.navigationCue else { throw Failure("No current shot") }
        await store.setEditTimeTarget(.window(shot.start, shot.end))
        for invalidTime in [shot.end, 1.0] {
            let result = await store.editAnimationKeyframe(action: "upsert", layerId: layer.permanentId,
                propertyKey: "opacity", time: invalidTime, value: "0.1")
            try check(!result.applied && store.files == source && store.canUndo == undoBefore &&
                      abs(store.currentTime - 2.5) < 0.000001, "Created an off-scope key at \(invalidTime)")
            try keys([])
        }
        print("PASS explicit key checks rebinding during disappearance and the half-open shot boundary")
        let move = await store.commitTransform(objectId: layer.id, delta: TransformDelta(dx: 7))
        try check(move?.applied == true && store.files != source, move?.reason ?? "Missing transform patch")
        try await reload()
        try await moved(original, opacity: original.opacity)
        await store.updateLayerCompositing(layerId: layer.id, opacity: 0.54)
        try await reload()
        try await moved(original, opacity: 0.54)
        try check(try await replacement() == ring, "Change leaked to the replacement at 1s")
        var expected: [Double] = []
        for (time, value) in [(2.0, "0.3"), (2.6, "0.9")] {
            await store.seek(to: time)
            let result = await store.editAnimationKeyframe(action: "upsert", layerId: layer.id, propertyKey: "opacity",
                                                          time: time, value: value, valueType: "scalar")
            try check(result.applied, result.reason ?? "No keyframe patch")
            try await reload()
            expected.append(time)
            try keys(expected)
            await store.seek(to: 2.5)
            try await moved(original, opacity: expected.count == 1 ? 0.3 : 0.8)
        }
        let edited = store.files
        guard let target = store.findLayer(id: layer.permanentId, in: store.layers),
              let observedTrack = store.singleTrack(for: target, key: "opacity"), let first = observedTrack.keyframes.first else {
            throw Failure("Missing track for scope checks")
        }
        let offscreen = await store.editAnimationKeyframe(action: "move", layerId: target.id,
            propertyKey: "opacity", time: 1, keyframeId: first.id, expectedTrack: observedTrack)
        try check(!offscreen.applied && store.files == edited, "Moved an existing key onto a missing instance")
        let mcp = MCPWorkbenchBridge(store: store)
        for ids: [MotifJSONValue] in [[], [.number(2)], [.string(first.id), .string("expired")], [.string(first.id), .number(1)]] {
            let result = await mcp.callTool(name: "motif_edit_keyframe", arguments: [
                "layerId": .string(target.permanentId), "propertyKey": .string("opacity"),
                "keyframeIds": .array(ids), "action": .string("setEase"), "outInterp": .string("hold")
            ])
            try check(result.content.first?.text.contains("\"applied\":true") != true && store.files == edited,
                      "Invalid MCP selection modified a track")
        }
        await store.undo()
        try await reload()
        try keys([2])
        try await moved(original, opacity: 0.3)
        await store.redo()
        try await reload()
        try keys([2, 2.6])
        try check(edited == store.files, "Redo did not restore the same draft")
        try await moved(original, opacity: 0.8)
        await store.seek(to: 2)
        try await moved(start, opacity: 0.3, editedAt: original)
        print("PASS instance transform, opacity, first and second key, interpolation, undo and redo")
        try await playback()
        await store.seek(to: 2.5)
        guard let owner = store.findLayer(id: actorID, in: store.layers),
              let track = store.singleTrack(for: owner, key: "opacity"),
              let key = track.keyframes.first else { throw Failure("Missing rebound actor track") }
        store.selectLayer(owner.id, jumpToSource: false)
        store.selectedTrackId = track.id
        store.selectedKeyframeIds = [key.id]
        store.selectTool(.pen)
        for point in [VectorPoint2D(x: 50, y: 50), VectorPoint2D(x: 120, y: 120)] {
            try check(store.beginPenPress(at: point, altKey: false), "Pen press not accepted")
            _ = store.finishPenPress(at: point)
        }
        let gesture = store.canvasBinding
        _ = try await otherScene()
        try check(gesture != store.canvasBinding && !store.penScopeIsCurrent && store.selectedTrackId == nil &&
                  store.selectedKeyframeIds.isEmpty, "The canvas gesture or keys followed another shot")
        try check(await store.commitPenSession(close: false) == nil && store.files == edited &&
                  store.penSession.draft.anchors.count == 2, "Pen draft leaked or was destroyed in another shot")
        await store.seek(to: 2.5)
        try check(!store.penScopeIsCurrent && store.penSession.draft.anchors.count == 2,
                  "An obsolete pen draft must not resume against a replacement node")
        store.cancelPenDraft()
        store.selectTool(.select)
        print("PASS disappeared track clears key selection and the inactive pen draft cannot commit to a new runtime frame")
        await store.setEditTimeTarget(.cue("title-01"))
        let creation = await store.createVectorShape(kind: .rectangle)
        guard creation?.applied == true, let id = creation?.layerId else {
            throw Failure(creation?.reason ?? store.errorBanner ?? "Shape creation failed")
        }
        try await reload()
        await store.setEditTimeTarget(.instance)
        let reference = Reference(identity: layer.permanentId, original: original, replacement: ring,
                                  otherScene: other, shapeID: id)
        try await verify(reference)
        try check(store.dirty && source["src/character-xiaot.js"] == store.files["src/character-xiaot.js"] &&
                  source["src/full-v2-stage-art.js"] == store.files["src/full-v2-stage-art.js"],
                  "Changed a shared character or art definition")
        let changes = store.files.filter { source[$0.key] != $0.value }
        for file in changes.keys {
            try check(try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8) == source[file],
                      "Draft leaked to disk before save \(file)")
        }
        try check(await store.saveProject(), "Save failed")
        for (file, text) in changes {
            try check(try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8) == text,
                      "Saved file differs from validated candidate \(file)")
        }
        print("PASS saved \(changes.keys.sorted()) with \(id) confined to the first shot")
        return reference
    }

    func verify(_ reference: Reference) async throws {
        try check(try await replacement() == reference.replacement, "Actor edit leaked to the ring")
        try check(try await otherScene() == reference.otherScene, "Another scene changed")
        for (time, count) in [(2.5, 1), (3.8, 0), (2.5, 1)] {
            await store.seek(to: time)
            let actual: Int = try await read("""
                return Array.from(document.querySelectorAll('svg [id]')).filter(el => el.id === id).length;
                """, ["id": reference.shapeID])
            try check(actual == count, "\(reference.shapeID) has \(actual) instances at \(time)s, expected \(count)")
        }
        guard let target = store.findLayer(id: actorID, in: store.layers) else { throw Failure("Missing actor after seek") }
        try check(target.permanentId == reference.identity, "Rebound to the wrong permanent identity")
        try checkNavigation(target)
        store.selectLayer(target.id, jumpToSource: false)
        await store.refreshSelectedLayerProperties()
        let caps = store.layerProperties.first { $0.propertyKey == "opacity" }?.capabilities
        try check(caps?.editTrack == true && caps?.createTrack == false && caps?.persist == true, "Track not editable")
        try keys([2, 2.6])
        try await moved(reference.original, opacity: 0.8)
    }
}

extension EditorRoundTripProbe {
    enum Sample: String {
        case project, svg, html, imperative, transport, branches, mutable, fixture, union, switching, shared, assets, validation, placement, source, identical, motion, expression, phase, structure, morph, document, reorder

        var entry: String {
            switch self {
            case .project: "src/shots-full-v2.js"
            case .svg, .union, .switching, .assets, .placement, .source, .identical, .morph: "art.svg"
            case .html, .shared, .imperative, .validation, .motion, .phase, .document: "index.html"
            case .branches, .mutable, .transport, .expression, .structure, .reorder: "scene.js"
            case .fixture: "src/scene.js"
            }
        }

        var target: String {
            switch self {
            case .fixture: "#accent-ribbon"
            case .mutable: "rect[x='12']:first-child"
            default: "rect[x='12']"
            }
        }
        var mechanism: AnimationSourceMechanism { self == .svg || self == .html || self == .imperative ? .svgSMIL : .jsKeyframes }
    }

    struct SampleReference: Codable {
        let target: String
        let peer: String?
        let y: String
    }

    struct Element: Decodable {
        let path: [Int]
        let y: String?
        let anonymous: Bool
        let opacity: Double
    }

    func element(_ selector: String) async throws -> (Element, MotifLayer) {
        let dom: Element = try await read("""
            const svg = document.querySelector('svg');
            const matches = svg.querySelectorAll(selector);
            if (matches.length !== 1) throw Error('Expected one ' + selector + ', got ' + matches.length);
            const el = matches[0], path = [];
            for (let n = el; n !== svg; n = n.parentElement)
              path.unshift(Array.from(n.parentElement.children).indexOf(n));
            return {path, y:el.getAttribute('y'), opacity:Number(getComputedStyle(el).opacity),
                    anonymous:!el.hasAttribute('id') && !el.getAttributeNames().some(a => a.startsWith('data-'))};
            """, ["selector": selector])
        guard let live = store.findLayer(elementPath: dom.path, in: store.layers), live.runtimeOperable else {
            throw Failure("No live layer for \(selector)")
        }
        return (dom, live)
    }

    func opacityPlan(_ layer: MotifLayer, existingTrack: Bool) async throws {
        store.selectLayer(layer.id, jumpToSource: false)
        await store.refreshSelectedLayerProperties()
        let caps = store.layerProperties.first { $0.propertyKey == "opacity" }?.capabilities
        try check(caps?.runtime == true && caps?.persist == true && caps?.createTrack == !existingTrack &&
                  caps?.editTrack == existingTrack && (existingTrack || caps?.modify == true),
                  "Incorrect opacity plans for \(layer.id) with existingTrack=\(existingTrack)")
    }

    func nativeTracks(edit: Bool) async throws {
        await store.seek(to: 0.5)
        let tracks: [(String, AnimationSourceMechanism, Double, Double)] = [
            (".pulse", .cssKeyframes, 2, 0.35), (".swipe", .waapi, 4, 0.75)
        ]
        for (selector, mechanism, duration, opacity) in tracks {
            let (dom, layer) = try await element(selector)
            try check(dom.anonymous && abs(dom.opacity - opacity) < 0.002, "\(selector) at 0.5s has opacity \(dom.opacity)")
            try keys([0, duration], for: layer.id, mechanism: mechanism)
            try await opacityPlan(layer, existingTrack: true)
            if edit {
                guard let track = store.singleTrack(for: layer, key: "opacity") else { throw Failure("No native track") }
                let before = store.files
                store.selectedTrackId = track.id
                store.selectedKeyframeIds = [track.keyframes[0].id]
                let result = await store.editAnimationKeyframe(action: "upsert", layerId: layer.id,
                    propertyKey: "opacity", mechanism: mechanism, time: 0.5, value: "0.55",
                    valueType: "scalar", expectedTrack: track)
                try check(result.applied, result.reason ?? "Failed to edit native animation")
                try await reload()
                let (changed, live) = try await element(selector)
                try check(store.files != before && abs(changed.opacity - 0.55) < 0.002 && layer.permanentId == live.permanentId,
                          "Edited native animation was not applied by WebKit")
                try keys([0, 0.5, duration], for: live.id, mechanism: mechanism)
                await store.undo()
                try await reload()
                let (restored, _) = try await element(selector)
                try check(store.files == before && abs(restored.opacity - opacity) < 0.002, "Native track undo failed")
            }
        }
        print("PASS anonymous CSS and WAAPI bindings match WebKit timing and existing editable stops")
    }

    func checkGroup(_ reference: SampleReference, swapped: Bool) async throws {
        let (first, a) = try await element("svg > g > rect[x='12']")
        let (second, b) = try await element("svg > g > rect[x='56']")
        try check(a.permanentId == reference.target && b.permanentId == reference.peer &&
                  a.parentId != nil && a.parentId == b.parentId, "Anonymous group membership or identity changed")
        try check(first.path.last == (swapped ? 1 : 0) && second.path.last == (swapped ? 0 : 1),
                  "Wrong sibling order \(first.path), \(second.path)")
        try check(first.anonymous && second.anonymous && abs(first.opacity - 0.35) < 0.001 && second.opacity == 1,
                  "Animation moved to an unrelated anonymous sibling")
        try keys([0.5], for: a.id, mechanism: .svgSMIL)
        try keys([], for: b.id)
    }

    func exercise(_ sample: Sample, edit: Bool, record: URL) async throws {
        switch sample {
        case .reorder: return try await reorderScenes(edit: edit)
        case .document: return try await htmlDocument(edit: edit, record: record)
        case .structure: return try await dynamicStructure(edit: edit, record: record)
        case .morph: return try await nativeMorph(edit: edit)
        case .transport: return try await transport()
        case .phase: return try await nativePhase(edit: edit)
        case .motion: return try await additiveMotion(edit: edit)
        case .expression: return try await expression(edit: edit)
        case .source: return try await typing(edit: edit)
        case .identical: return try await identicalLayers(edit: edit, record: record)
        case .placement: return try await insertionGeometry(edit: edit)
        case .assets: return try await assetHistory(edit: edit)
        case .validation: return try await rejectIneffectivePatch()
        case .union: return try await booleanUnion(edit: edit, record: record)
        case .switching: return try await vectorTargetSwitch()
        case .shared: return try await sharedOpacity()
        default: break
        }
        if sample == .html {
            try await clonedSVGInstances(edit: edit)
            if edit {
                try await groupBlending()
                try await multipleEffects()
                try await switchMorphTrack()
            }
            try await nativeTracks(edit: edit)
        }
        if sample == .branches && edit { try await playbackVisibility() }
        if sample == .imperative {
            await store.seek(to: 0.5)
            let (dom, circle) = try await element("circle")
            try check(dom.anonymous && abs(dom.opacity - 0.75) < 0.002, "Imperative WAAPI sample was \(dom.opacity)")
            try keys([0, 4], for: circle.id, mechanism: .waapi)
            try await opacityPlan(circle, existingTrack: true)
            var duplicateNodes = store.layers
            for i in duplicateNodes.indices { duplicateNodes[i].domId = "duplicate" }
            try check(duplicateNodes.count >= 2 && store.findLayer(id: "duplicate", in: duplicateNodes) == nil,
                      "A repeated DOM ID must not resolve to the first matching layer")
        }
        if edit, sample == .fixture {
            await store.seek(to: 0.75)
            let (_, badge) = try await element("#badge-left")
            let props = await store.inspectLayerProperties(forLayerId: badge.permanentId)
            let transform = props.first { $0.propertyKey == "transform" }
            guard let transform, transform.canExpressionWrite, transform.capabilities.confirmShared,
                  let raw = transform.expressionText, raw.contains("spec.scale"),
                  let loc = transform.sourceLocation, loc.file == "src/badge-def.js" else {
                throw Failure("Unverified shared template \(String(describing: transform))")
            }
            func apply(_ value: String, _ scope: EditScopeChoice) async -> Bool {
                await store.editPropertyExpression(file: loc.file, start: loc.start, end: loc.end,
                    replacement: value, layerId: badge.permanentId, propertyKey: "transform",
                    scope: scope, expected: raw)?.applied == true
            }
            let next = raw.replacingOccurrences(of: "spec.scale", with: "spec.scale * 1.2")
            try check(await !apply(next, .local), "Unconfirmed shared template changed")
            try check(await !apply(next + "\" opacity=\"0", .global), "Template escaped the attribute")
            try check(await !apply(next + "\\u0022", .global), "An escaped quote crossed the attribute")
            try check(!store.dirty && !store.canUndo, "Rejected template edit changed history")
            try check(await apply(next, .global), "Confirmed shared template failed")
            try await reload()
            let values: [String] = try await read(
                "return ['badge-left','badge-right'].map(id=>document.getElementById(id).getAttribute('transform'))")
            try check(values.allSatisfy { $0.contains("scale(1.2)") }, "Shared update lost \(values)")
            await store.undo()
            try await reload()
            try check(!store.dirty, "Undo did not restore original shared definition")
            print("PASS shared multi-expression template, exact range, quote boundaries, explicit scope and undo")
        }
        await store.seek(to: 0.75)
        let (initial, layer) = try await element(sample.target)
        try check(initial.anonymous || sample == .fixture, "Unexpected authored ID or data attribute")
        let reference: SampleReference
        if edit {
            let before = store.files
            let peer = sample == .svg ? try await element("rect[x='56']").1.permanentId : nil
            guard let y = initial.y else { throw Failure("No baseline for \(sample.target)") }
            reference = SampleReference(target: layer.permanentId, peer: peer, y: y)
            try keys([], for: layer.id)
            try await opacityPlan(layer, existingTrack: false)
            try check(await store.setProperty(layerId: layer.id, key: "opacity", value: "0.68"), "Property edit refused")
            try await reload()
            let (changed, updated) = try await element(sample.target)
            try check(store.files != before, "Property edit left the source unchanged")
            try check(abs(changed.opacity - 0.68) < 0.001, "WebKit computed opacity \(changed.opacity)")
            try check(updated.permanentId == layer.permanentId,
                      "Property edit changed identity \(layer.permanentId) → \(updated.permanentId), \(String(describing: layer.bindingOrigin)) → \(String(describing: updated.bindingOrigin))")
            let propertyDraft = store.files
            await store.seek(to: 0.5)
            let key = await store.editAnimationKeyframe(action: "upsert", layerId: updated.id, propertyKey: "opacity",
                                                       time: 0.5, value: "0.35", valueType: "scalar")
            try check(key.applied, key.reason ?? "Could not write the first stop")
            try await reload()
            await store.seek(to: 0.75)
            try keys([0.5], for: updated.id, mechanism: sample.mechanism)
            let animatedDraft = store.files
            let (animated, _) = try await element(sample.target)
            try check(animatedDraft != propertyDraft && abs(animated.opacity - 0.35) < 0.001,
                      "First key did not affect WebKit, opacity was \(animated.opacity)")
            await store.undo()
            try await reload()
            let (undone, _) = try await element(sample.target)
            try check(store.files == propertyDraft && abs(undone.opacity - 0.68) < 0.001, "Undo failed")
            try keys([], for: updated.id)
            await store.redo()
            try await reload()
            try check(store.files == animatedDraft, "Redo did not restore the exact source")
            if sample == .svg {
                store.selectLayer(updated.id, jumpToSource: false)
                let (_, sibling) = try await element("rect[x='56']")
                store.toggleLayerSelection(sibling.id)
                await store.groupSelectedLayers()
                try await reload()
                try await checkGroup(reference, swapped: false)
                store.selectLayer(updated.id, jumpToSource: false)
                await store.reorderSelectedLayer(direction: "up")
                try await reload()
                try await checkGroup(reference, swapped: true)
                await store.undo()
                try await reload()
                try await checkGroup(reference, swapped: false)
                await store.redo()
                try await reload()
            }
            if sample == .branches || sample == .mutable {
                try check(store.files["shapes.js"] == before["shapes.js"], "The shared tile function was modified")
            }
            try JSONEncoder().encode(reference).write(to: record)
        } else {
            reference = try JSONDecoder().decode(SampleReference.self, from: Data(contentsOf: record))
        }
        if sample == .svg { try await checkGroup(reference, swapped: true) }
        if sample == .branches || sample == .mutable {
            await store.seek(to: 2)
            let (other, live) = try await element("rect[x='56']")
            try check(other.anonymous && live.permanentId != reference.target && other.y == "20" && abs(other.opacity - 0.4) < 0.001,
                      "Two calls of a shared helper at the same DOM address exchanged edits")
            try keys([], for: live.id)
            await store.seek(to: 0.75)
        }
        if sample == .mutable {
            let (peer, layer) = try await element("rect:last-child")
            try check(peer.y == "8" && abs(peer.opacity - 0.7) < 0.001 && layer.permanentId != reference.target,
                      "A second invocation inherited the modification")
            try keys([], for: layer.id)
        }
        let (dom, target) = try await element(sample.target)
        try check(target.permanentId == reference.target && abs(dom.opacity - 0.35) < 0.001 &&
                  dom.y == reference.y && (dom.anonymous || sample == .fixture), "Identity, animation or local motion changed")
        try keys([0.5], for: target.id, mechanism: sample.mechanism)
        try await opacityPlan(target, existingTrack: true)
        if edit { try check(await store.saveProject(), "Saving \(sample.entry) failed") }
        print("PASS \(sample.entry) \(edit ? "edit, first key, undo/redo, save" : "reopen and WebKit sample")")
    }
}

extension EditorRoundTripProbe {
    struct UnionReference: Codable {
        let id: String
        let identity: String
        let source: String
    }

    func verifyUnion(_ reference: UnionReference) async throws {
        let (_, result) = try await element("svg > g > g > path")
        try check(result.domId == reference.id && result.permanentId == reference.identity &&
                  store.files[store.entry] == reference.source, "Changed boolean result, identity or source")
        let bounds: [Double] = try await read("""
            const svg = document.querySelector('svg'), shape = svg.querySelector('g > g > path');
            if (svg.querySelectorAll('rect,path').length !== 1) throw Error('Expected only the union');
            const inside = (x,y) => shape.isPointInFill(new DOMPoint(x,y));
            if (!inside(8,9) || !inside(20,15) || !inside(32,21) || inside(8,21) || inside(32,9))
                throw Error('Union does not cover both operands and their overlap exactly');
            const box = shape.getBBox(), m = svg.getScreenCTM().inverse().multiply(shape.getScreenCTM());
            const a = new DOMPoint(box.x, box.y).matrixTransform(m);
            const b = new DOMPoint(box.x+box.width, box.y+box.height).matrixTransform(m);
            return [box.x,box.y,box.width,box.height,a.x,a.y,b.x,b.y];
            """)
        // Parent space is scale(2, 1.5) followed by translate(20, 12) into the SVG viewBox.
        let expected: [Double] = [4, 6, 32, 18, 28, 21, 92, 48]
        try check(bounds.count == expected.count && zip(bounds, expected).allSatisfy { abs($0 - $1) < 0.002 },
                  "Wrong local or stage bounds for union \(bounds)")
    }

    func nativeMorph(edit: Bool) async throws {
        let time = 1.0 / 24
        @discardableResult
        func checkPath(at time: Double, x: Double, count: Int) async throws -> MotifLayer {
            await store.seek(to: time)
            let (_, layer) = try await element("path")
            let actual: Double = try await read("return document.querySelector('path').getPointAtLength(0).x;")
            let keys = store.singleTrack(for: layer, key: "d")?.keyframes ?? []
            try check(abs(actual - x) < 0.005 && keys.count == count && keys.first?.time == .zero &&
                      keys.last?.time.seconds == 1, "Unexpected path x=\(actual), stops \(keys.map(\.time.seconds))")
            return layer
        }
        if edit {
            let before = store.files
            let layer = try await checkPath(at: time, x: 11, count: 2)
            store.selectLayer(layer.id, jumpToSource: false)
            guard let track = store.singleTrack(for: layer, key: "d") else { throw Failure("Missing morph track") }
            try check(store.canEditTrack(track), "Pending inspector hid a verified morph track")
            let pending = store.layerProperties.first { $0.propertyKey == "d" }
            try check(pending?.capabilities.editTrack == true && pending?.keyframeTrackId == track.id,
                      "Immediate inspector disagrees with the verified morph track")
            await store.enterVectorEditMode(for: layer)
            guard let token = layer.runtimeToken, let point = store.activeVectorPath?.subpaths.first?.anchors.first?.point else {
                throw Failure("No morph geometry")
            }
            try check(abs(point.x - 11) < 0.005, "Vector editor used nearby key or static d: \(point.x)")
            try check(await store.onStagePreviewPath?(layer.id, "M13 20L31 30", layer.runtimeToken) == true, "No live path feedback")
            let preview: Bool = try await read("""
                const nodes = document.querySelectorAll('svg > path');
                return nodes.length === 2 && getComputedStyle(nodes[0]).visibility === 'hidden'
                  && nodes[1].nextElementSibling.localName === 'rect'
                  && nodes[1].getPointAtLength(0).x === 13;
                """)
            try check(preview, "A driven path preview lost its sibling order")
            await store.onStageClearPathPreview?(token)
            let result = await store.moveVectorAnchor(index: 0, dx: 2, dy: 0)
            try check(result?.applied == true, result?.reason ?? "Could not insert a morph key")
            try await reload()
            try await checkPath(at: time, x: 13, count: 3)
            await store.undo()
            try await reload()
            try check(store.files == before, "Morph undo failed")
            try await checkPath(at: time, x: 11, count: 2)
            await store.redo()
            try await reload()
            try check(await store.saveProject(), "Morph save failed")
        }
        try await checkPath(at: 0, x: 10, count: 3)
        try await checkPath(at: time, x: 13, count: 3)
        try await checkPath(at: 1, x: 34, count: 3)
        if !edit {
            guard let track = store.animationTracks.first(where: { $0.propertyKey == "d" }),
                  let key = track.keyframes.first(where: { abs($0.time.seconds - time) < 0.0001 }) else {
                throw Failure("Missing reopened key")
            }
            await store.selectTimelineTrack(track, key: key, jump: true)
            try check(store.currentTime == key.time.seconds && store.selectedLayer?.permanentId == track.objectPermanentId
                      && store.selectedTrackId == track.id && store.selectedKeyframeIds == [key.id],
                      "Key selection lost its owner on seek")
            try await closeAndInspect()
        }
        print("PASS morph at 1/24s changes x=11 to 13 without changing the authored stops at 0 and 1s")
    }

    func nativePhase(edit: Bool) async throws {
        for (selector, time) in [(".swing", 3.75), (".ease", 0.75)] {
            await store.seek(to: time)
            let (el, layer) = try await element(selector)
            guard let track = store.singleTrack(for: layer, key: "opacity"), let sample = track.playheadSample else {
                throw Failure("No verified phase for \(selector) \(layer.runtimeAnimations)")
            }
            let sourceTime = selector == ".swing" ? 0.75 : 0.437
            try check(abs(sample.sourceTime - sourceTime) < 0.002 && sample.time == time &&
                      abs((Double(sample.value) ?? -1) - el.opacity) < 0.0001 && abs(el.opacity - 0.2561) < 0.002,
                      "Wrong eased playhead sample \(selector) \(sample)")
            if edit {
                try check(track.keyframes.count == 2, "Implicit keys were added")
                try check(await store.insertKeyframeOnTrack(track), "Could not sample \(selector)")
                try await reload()
            }
            let (observed, target) = try await element(selector)
            guard let stops = store.singleTrack(for: target, key: "opacity")?.keyframes else { throw Failure("No track") }
            try check(stops.count == 3 && abs(stops[1].time.seconds - sourceTime) < 0.002 &&
                      abs(observed.opacity - el.opacity) < 0.0005, "Inserting at \(selector) changed the rendered value")
            print("PASS \(selector) WebKit opacity \(observed.opacity) at \(time)s wrote source stop at \(stops[1].time.seconds)s")
        }
        if edit { try check(await store.saveProject(), "Phase save failed") }
    }

    func additiveMotion(edit: Bool) async throws {
        func sample(_ time: Double, _ expected: Double, stops: Int) async throws {
            await store.seek(to: time)
            let (_, layer) = try await element(".tile")
            let tx: Double = try await read("""
                const node = document.querySelector('.tile');
                return node.ownerSVGElement.getScreenCTM().inverse().multiply(node.getScreenCTM()).e;
                """)
            try check(abs(tx - expected) < 0.01, "Expected composed tx \(expected), got \(tx)")
            let plan = await store.inspectLayerProperties(forLayerId: layer.permanentId).first { $0.propertyKey == "transform" }
            let caps = plan?.capabilities
            let track = store.singleTrack(for: layer, key: "transform")
            try check(caps?.additiveTransform == true && caps?.createTrack == (stops == 0) &&
                      caps?.editTrack == (stops > 0) && (track?.keyframes.count ?? 0) == stops &&
                      (stops > 0 || caps?.firstValue == "translate(0 0)"),
                      "Unexpected additive plan for \(stops) stops \(String(describing: caps))")
        }
        if edit {
            try await sample(0, 12, stops: 0)
            let (_, layer) = try await element(".tile")
            let descriptor = await store.inspectLayerProperties(forLayerId: layer.permanentId).first { $0.propertyKey == "transform" }
            let relative = descriptor?.capabilities.relative
            try check(relative?.translate == true && relative?.scale == false && relative?.rotate == false,
                      "CSS-relative transform plans are wrong: \(String(describing: relative))")
            let moved = await store.commitTransform(objectId: layer.permanentId, delta: TransformDelta(dx: 7))
            try check(moved?.applied == true, moved?.reason ?? "CSS source movement failed")
            try await reload()
            try await sample(0.5, 19, stops: 0)
            let translated = store.files[store.entry] ?? ""
            try check(translated.contains("translate: 7px 0px") && translated.contains("translateX(12px) !important") &&
                      translated.contains("matrix(1 0 0 1 5 6)"), "Moving the object replaced the base transform")
            await store.undo()
            try await reload()
            try await sample(0, 12, stops: 0)
            store.autoUpdate = false
            let response = await MCPWorkbenchBridge(store: store).callTool(name: "motif_edit_keyframe", arguments: [
                "action": .string("upsert"), "layerId": .string(layer.permanentId), "propertyKey": .string("transform"),
                "time": .number(0)
            ])
            try check(response.content.first?.text.contains("\"applied\":true") == true, "Cannot add neutral transform \(response)")
            await store.manualRefreshStage()
            try await reload()
            store.autoUpdate = true
            try await sample(0.5, 12, stops: 1)
            let result = await store.editAnimationKeyframe(action: "upsert", layerId: layer.permanentId,
                propertyKey: "transform", time: 1, value: "translate(8 0)")
            try check(result.applied, result.reason ?? "Transform edit refused")
            try await reload()
            try await sample(0.5, 16, stops: 2)
            await store.undo()
            try await reload()
            try await sample(0.5, 12, stops: 1)
            await store.redo()
            try await reload()
            try check(await store.saveProject(), "Motion save failed")
        }
        try await sample(1, 20, stops: 2)
        try await sample(0.5, 16, stops: 2)
        try await sample(0, 12, stops: 2)
        let source = store.files[store.entry] ?? ""
        try check(source.contains("transform:translateX(12px) !important") && source.contains("matrix(1 0 0 1 5 6)") &&
                  source.contains("<animateMotion ") && !store.dirty, "Authored base transform changed")
        print("PASS additive translation preserves CSS and SVG transforms at 0 / 0.5 / 1s")
    }

    func expression(edit: Bool) async throws {
        await store.seek(to: 0.5)
        let (_, layer) = try await element("rect")
        let plans = await store.inspectLayerProperties(forLayerId: layer.permanentId)
        guard let x = plans.first(where: { $0.propertyKey == "x" }), x.canExpressionWrite,
              let span = x.sourceLocation, let original = x.expressionText else {
            throw Failure("No expression binding \(String(describing: plans.first { $0.propertyKey == "x" }))")
        }
        func verify(_ expected: Double) async throws {
            let actual: Double = try await read("return +document.querySelector('rect').getAttribute('x');")
            try check(abs(actual - expected) < 0.01 && store.animationTracks.isEmpty,
                      "Unexpected procedural x \(actual) or fabricated keyframes")
        }
        if edit {
            try await verify(2)
            store.autoUpdate = false
            let mcp = MCPWorkbenchBridge(store: store)
            func change(_ replacement: String, expected: String) async -> Bool {
                let result = await mcp.callTool(name: "motif_edit_expression", arguments: [
                    "file": .string(span.file), "layerId": .string(layer.permanentId), "propertyKey": .string("x"),
                    "start": .number(Double(span.start)), "end": .number(Double(span.end)),
                    "expected": .string(expected), "replacement": .string(replacement)
                ])
                return result.content.first?.text.contains("\"applied\":true") == true
            }
            let (_, disc) = try await element("circle[cx='15']")
            let discPlans = await store.inspectLayerProperties(forLayerId: disc.permanentId)
            guard let radius = discPlans.first(where: { $0.propertyKey == "r" }), let loc = radius.sourceLocation,
                  radius.canExpressionWrite, radius.capabilities.confirmShared, loc.file == "disc.js" else {
                throw Failure("Missing shared expression plan \(String(describing: discPlans.first { $0.propertyKey == "r" }))")
            }
            func shared(_ scope: EditScopeChoice?) async -> Bool {
                await store.editPropertyExpression(file: loc.file, start: loc.start, end: loc.end,
                    replacement: "level * 6", layerId: disc.permanentId, propertyKey: "r", scope: scope,
                    expected: "level * 4")?.applied == true
            }
            try check(await !shared(.local) && !store.dirty, "Shared definition edited without authorization")
            try check(await shared(.global), "Confirmed shared edit not committed")
            await store.manualRefreshStage()
            try await reload()
            let radii: [Double] = try await read("return Array.from(document.querySelectorAll('circle'),n=>+n.getAttribute('r'));")
            try check(radii == [3,9], "Confirmed expression did not reach both instances")
            await store.undo()
            await store.manualRefreshStage()
            try await reload()
            try check(original == "beat * 4", "Wrong source range")
            try check(await !change("beat * 8", expected: "stale"), "Stale source overwritten")
            try check(await !change("beat * 8}\" height=\"${42", expected: original),
                      "An edit escaped the property boundary")
            try check(!store.dirty && !store.canUndo, "Rejected expression created an undo entry")
            try check(await change("beat * 8", expected: original), "Expression edit refused")
            await store.manualRefreshStage()
            try await reload()
            store.autoUpdate = true
            try await verify(4)
            await store.undo()
            try await reload()
            try await verify(2)
            await store.redo()
            try await reload()
            try check(await store.saveProject(), "Expression save failed")
        }
        try await verify(4)
        try check(!store.dirty, "Expression remains unsaved")
        print("PASS live JS expression edits validate the source span and keep the original clock")
    }

    func typing(edit: Bool) async throws {
        let file = store.entry
        guard let initial = store.files[file], let revision = store.draft.revision,
              let bridge = store.bridge else { throw Failure("No source revision") }
        if !edit {
            let color: String = try await read("return getComputedStyle(document.querySelector('rect')).fill")
            try check(initial.contains("#009977") && color == "rgb(0, 153, 119)" && !store.dirty, "Last input lost")
            print("PASS reopened source and rendered final input")
            return
        }
        let intermediate = initial.replacingOccurrences(of: "#1266bb", with: "#88ff00")
        store.autoUpdate = false
        store.enqueueSourceText(file: file, newText: intermediate)
        try check(store.dirty && store.dirtyFiles.contains(file) && store.editorText(for: file) == intermediate,
                  "Pending input was not visible synchronously")
        await Task.yield()
        store.enqueueSourceText(file: file, newText: initial)
        try check(await store.flushSourceText(), "Failed to flush input")
        try check(store.files[file] == initial && !store.dirty && store.editorText(for: file) == initial,
                  "An older response overwrote a backspace")
        store.enqueueSourceText(file: file, newText: intermediate)
        let guardResult = await store.runUnsavedGuard(context: .closeTab(file: file), overrideChoice: .cancel)
        try check(!guardResult.proceed && store.dirty, "Close ignored pending edit")
        let (_, rect) = try await element("rect[x='12']")
        let plans = await store.inspectLayerProperties(forLayerId: rect.permanentId)
        try check(plans.contains { $0.propertyKey == "opacity" && $0.capabilities.runtime && !$0.capabilities.persist },
                  "The source changed, but the visible node should still have a runtime-only plan")
        let preview = await store.changeProperty(layerId: rect.permanentId, key: "opacity", value: "0.35")
        let (shown, _) = try await element("rect[x='12']")
        try check(!preview.applied && preview.previewOnly == true && abs(shown.opacity - 0.35) < 0.001 &&
                  store.files[file] == intermediate, "Runtime feedback overwrote pending source")
        await store.seek(to: 0.5)
        let (reset, _) = try await element("rect[x='12']")
        try check(reset.opacity == 1 && store.files[file] == intermediate, "Stale-frame preview leaked across seek")
        do {
            _ = try await bridge.setFile(file: file, text: initial, expectedRevision: revision)
            throw Failure("Stale source revision accepted")
        } catch SourceBridgeError.remote(code: "STALE_MAPPING", message: _) {}
        let final = initial.replacingOccurrences(of: "#1266bb", with: "#009977")
        store.enqueueSourceText(file: file, newText: initial)
        store.enqueueSourceText(file: file, newText: final)
        try check(await store.saveProject(), "Save failed with pending text")
        try check(try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8) == final && !store.dirty,
                  "Save did not flush the last edit")
        await store.manualRefreshStage()
        let stale = await store.changeProperty(layerId: rect.permanentId, key: "opacity", value: "0.15")
        try check(!store.hasCurrentRuntimeFrame && !stale.applied && stale.previewOnly != true,
                  "Accepted a preview against a replaced document")
        try await reload()
        try check(store.hasCurrentRuntimeFrame, "The new document never acquired a binding")
        let color: String = try await read("return getComputedStyle(document.querySelector('rect')).fill")
        try check(color == "rgb(0, 153, 119)", "Manual refresh rendered the wrong revision")
        print("PASS typing/backspace, stale revision refusal, close protection, pending save and manual refresh")
    }

    func identicalLayers(edit: Bool, record: URL) async throws {
        let ids = store.layers.map(\.permanentId)
        try check(ids.count == 2 && ids[0] != ids[1], "Identical nodes merged")
        if !edit {
            let expected = try JSONDecoder().decode([String].self, from: Data(contentsOf: record))
            try check(ids == expected && !store.dirty, "Reopened aliases lost the reordered identities")
            print("PASS reopened identity-only reorder")
            return
        }
        let source = store.files
        store.autoUpdate = false
        let reply = await MCPWorkbenchBridge(store: store).callTool(name: "motif_layer_structure", arguments: [
            "action": .string("reorder"), "layerId": .string(ids[0]), "direction": .string("up")
        ])
        try check(reply.content.first?.text.contains("\"applied\":true") == true && store.dirty &&
                  store.files == source, "Identity-only reorder was not reported \(reply)")
        await store.manualRefreshStage()
        try await reload()
        let reversed = Array(ids.reversed())
        try check(store.layers.map(\.permanentId) == reversed, "Reorder did not move identity")
        await store.undo()
        await store.manualRefreshStage()
        try await reload()
        try check(store.layers.map(\.permanentId) == ids && !store.dirty, "Identity undo failed")
        await store.redo()
        await store.manualRefreshStage()
        try await reload()
        try check(store.layers.map(\.permanentId) == reversed && store.dirty, "Identity redo failed")
        try check(await store.saveProject(), "Alias-only save failed")
        try JSONEncoder().encode(reversed).write(to: record)
        print("PASS byte-identical reorder via MCP, identity undo, redo and save")
    }

    func insertionGeometry(edit: Bool) async throws {
        let stageUpdate = Task { @MainActor in
            while !Task.isCancelled {
                stage.syncIfNeeded(stageVersion: store.stageVersion)
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
        defer { stageUpdate.cancel() }
        if edit {
            guard let group = store.layers.first, group.tag == "g" else { throw Failure("Parent not found") }
            let shape = await store.createVectorShape(kind: .rectangle, parentId: group.id)
            try check(shape?.applied == true, shape?.reason ?? "Shape insertion failed")
            let source = root.deletingLastPathComponent().appendingPathComponent("pixel.png")
            guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 1,
                                                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
                  let data = bitmap.representation(using: .png, properties: [:]) else { throw Failure("Image fixture failed") }
            try data.write(to: source)
            let image = await store.importImageAsset(sourcePath: source.path, x: 0, y: 0, width: 8, parentGroupId: group.id)
            try check(image.applied, image.reason ?? "Bitmap placement failed")
            let svg = await store.importSVGString("""
                <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 60 40">
                 <rect width="60" height="40" fill="green"/>
                </svg>
                """, parentId: group.id)
            try check(svg?.applied == true, svg?.reason ?? "SVG placement failed")
            try check(await store.saveProject(), "Placement save failed")
            guard let path = image.assetPath else { throw Failure("Missing asset path") }
            try check(try Data(contentsOf: root.appendingPathComponent(path)) == data, "Imported asset bytes changed")
        }
        let values: [Double] = try await read("""
            const svg = document.documentElement;
            function bounds(selector) {
              const node = svg.querySelector(selector);
              const m = svg.getScreenCTM().inverse().multiply(node.getScreenCTM());
              const b = node.getBBox(), center = new DOMPoint(b.x+b.width/2,b.y+b.height/2).matrixTransform(m);
              return [center.x,center.y,b.width*m.a,b.height*m.d];
            }
            const image = svg.querySelector('image');
            if (!image.getAttribute('href').startsWith('./assets/') || svg.querySelector('svg rect').hasAttribute('id'))
              throw Error('Invalid asset or new author ID');
            return [...bounds('g > path'), ...bounds('g > image'), ...bounds('g > g > svg rect')];
            """)
        let expected = [40.0,30,28.8,19.2, 4,2,8,4, 40,30,120,80]
        try check(values.count == expected.count && zip(values, expected).allSatisfy { abs($0 - $1) < 0.02 },
                  "Wrong insertion bounds \(values)")
        print("PASS native path, bitmap at zero, anonymous nested SVG, shifted viewBox and scaled parent \(edit ? "edit" : "reopen")")
    }

    func closeAndInspect() async throws {
        let bridge = store.bridge
        try check(await store.closeProject(), "Cannot close clean project")
        stage.syncIfNeeded(stageVersion: store.stageVersion)
        await store.refreshRuntimeLayers()
        store.startPlayback()
        for _ in 0..<100 {
            if !webView.isLoading && webView.url?.scheme != "motif" { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let empty: Bool = try await read("return !window.__motifReadPath && !document.querySelector('svg')")
        try check(empty && store.navigationCue?.id == nil && store.inspectedTime == nil && store.layers.isEmpty &&
                  store.selectedLayerIds.isEmpty && store.selectedKeyframeIds.isEmpty && store.animationTracks.isEmpty &&
                  store.layerProperties.isEmpty && store.granularLocksOverrides.isEmpty && store.visibilityOverrides.isEmpty &&
                  !store.hasCurrentRuntimeFrame && !store.isPlaying, "A closed project retained its display or bindings")
        await bridge?.shutdown()
    }

    func transport() async throws {
        let client = MCPWorkbenchBridge(store: store)
        func wait(_ condition: () -> Bool) async throws {
            for _ in 0..<250 {
                if condition() { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            throw Failure("Playback did not reach expected state at \(store.currentTime)")
        }
        store.startPlayback()
        let old = Task { await store.seek(to: 0.25) }
        try await wait { store.currentTime == 0.25 }
        await store.seek(to: 1.5)
        await old.value
        try check(store.isPlaying, "Overlapping seeks lost playback")
        try await wait { store.currentTime > 1.51 }
        let paused = Task { await store.seek(to: 1.25) }
        try await wait { store.currentTime == 1.25 }
        store.stopPlayback()
        await paused.value
        try check(!store.isPlaying && store.currentTime == 1.25 && store.hasCurrentRuntimeFrame,
                  "Late completion ignored pause")
        let (_, second) = try await element("rect[x='34']")
        await store.seek(to: 0.95)
        let (_, first) = try await element("rect[x='4']")
        try check(first.id == second.id && first.permanentId != second.permanentId, "Two distinct declarations must keep independent identities")
        store.startPlayback()
        try await wait { store.currentTime > 1.08 }
        struct Snapshot: Decodable {
            let time: Double
            let frameCurrent: Bool
        }
        for tool in ["motif_get_layers", "motif_list_animations"] {
            let result = await client.callTool(name: tool, arguments: tool == "motif_get_layers" ? ["includeRuntime": .bool(false)] : [:])
            guard let json = result.content.first?.text else { throw Failure("Missing \(tool) response") }
            let snapshot = try JSONDecoder().decode(Snapshot.self, from: Data(json.utf8))
            try check(!snapshot.frameCurrent && snapshot.time == 0.95 &&
                      store.navigationCue?.id == "second", "\(tool) relabeled an inspected tree with the current playhead")
        }
        let target: [String: MotifJSONValue] = ["layerId": .string("tile")]
        let selected = await client.callTool(name: "motif_select_layer", arguments: target)
        try check(!selected.isError && !store.isPlaying && store.selectedLayer?.permanentId == second.permanentId,
                  "Selection followed a stale alias")
        await store.seek(to: 0.95)
        store.startPlayback()
        try await wait { store.currentTime > 1.08 }
        let solo = await client.callTool(name: "motif_set_layer_solo", arguments: target)
        try check(!solo.isError && !store.isPlaying && store.soloLayerId == second.permanentId,
                  "Solo followed a stale alias")
        await store.setLayerSoloAsync(nil)
        await store.seek(to: 0.95)
        store.startPlayback()
        try await wait { store.currentTime > 1.08 }
        let request: [String: MotifJSONValue] = ["layerId": .string("tile"), "visible": .bool(false)]
        let hide = await client.callTool(name: "motif_set_layer_visibility", arguments: request)
        try check(!hide.isError && !store.isPlaying && store.hasCurrentRuntimeFrame &&
                  store.visibilityOverrides[second.permanentId] == false && store.visibilityOverrides[first.permanentId] == nil,
                  "Playback action used a former alias: \(hide)")
        let hidden: String = try await read("return getComputedStyle(document.querySelector('rect')).visibility")
        try check(hidden == "hidden", "Playback visibility did not reach the new frame")
        await store.seek(to: 0.95)
        store.startPlayback()
        try await wait { store.currentTime > 1.08 }
        let lock = await client.callTool(name: "motif_set_layer_lock", arguments: ["layerId": .string("tile")])
        try check(!lock.isError && store.granularLocksOverrides[second.permanentId]?.all == true &&
                  store.granularLocksOverrides[first.permanentId] == nil, "Lock followed the paused alias")
        await store.seek(to: 0.5)
        let (_, restored) = try await element("rect[x='4']")
        try check(restored.visible && !restored.locked && !store.dirty, "View aids affected the wrong shot or persisted")
        store.startPlayback()
        await store.seek(to: 3.75)
        try check(!store.isPlaying && store.errorBanner != nil && !store.hasCurrentRuntimeFrame, "Failed seek resumed playback")
        await store.seek(to: 0.5)
        await store.runQAFilmstrip()
        try check(!store.isRunningQA && store.currentTime == 0.5 && store.hasCurrentRuntimeFrame &&
                  store.inspectedTime == 0.5, "Contact sheet left the inspector on a different frame")
        var inspecting = false
        store.onStageInspectDefs = {
            inspecting = true
            try? await Task.sleep(for: .milliseconds(150))
            return StageDefsCatalog(masks: ["stale"], clipPaths: [], gradients: [], patterns: [], filters: [])
        }
        let oldCatalog = Task { await store.refreshRuntimeLayers() }
        try await wait { inspecting }
        var finished = false
        let closing = Task {
            await store.seek(to: 0.25)
            finished = true
        }
        try await wait { store.currentTime == 0.25 }
        try await closeAndInspect()
        try await wait { finished }
        await closing.value
        await oldCatalog.value
        try check(!store.hasCurrentRuntimeFrame && store.layers.isEmpty && store.availableDefsMasks.isEmpty &&
                  store.qaFrames.isEmpty && !store.showQASheet, "A late request repopulated a closed project")
        print("PASS overlapping seeks, pause, failure, cross-shot snapshots, selection, solo, visibility, locks and close")
    }

    func playbackVisibility() async throws {
        await store.seek(to: 0.85)
        let (_, first) = try await element("rect")
        let original = store.files
        await store.setLayerVisibilityAsync(first.id, visible: false)
        let apply = store.onStageApplyVisibilityPlan
        var samples: [String] = []
        store.onStageApplyVisibilityPlan = { plan in
            try await apply?(plan)
            guard store.isPlaying else { return }
            if let state: String = try? await read("""
                const rect = document.querySelector('rect');
                return rect.getAttribute('x') + ':' + getComputedStyle(rect).visibility;
                """) { samples.append(state) }
        }
        defer { store.onStageApplyVisibilityPlan = apply }
        store.startPlayback()
        for _ in 0..<120 {
            if samples.contains("56:visible") { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        store.stopPlayback()
        try check(samples.contains("12:hidden") && samples.contains("56:visible") &&
                  Set(samples).isSubset(of: ["12:hidden", "56:visible"]),
                  "Visibility followed a path into a different branch: \(samples)")
        await store.seek(to: 0.75)
        let state: String = try await read("return getComputedStyle(document.querySelector('rect')).visibility")
        try check(state == "hidden" && original == store.files && !store.dirty, "Temporary visibility was lost or persisted")
        await store.setLayerVisibilityAsync(first.id, visible: true)
        print("PASS visibility rebound \(samples.count) playback frames, excluded a replacement, restored on seek")

        await store.seek(to: store.duration - 0.12)
        let (_, last) = try await element("rect[x='56']")
        store.selectLayer(last.id, jumpToSource: false)
        store.startPlayback()
        for _ in 0..<250 {
            if !store.isPlaying && store.hasCurrentRuntimeFrame { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        try check(!store.isPlaying && store.currentTime == 0 && store.frameSource != nil &&
                  store.selectedLayer == nil && store.findLayer(id: last.permanentId, in: store.layers) == nil,
                  "Natural completion retained the last branch or invalidated the rewind")
        let (_, rebound) = try await element("rect[x='12']")
        try check(rebound.permanentId == first.permanentId, "Rewind lost the first binding")
        guard let path = last.elementPath, let token = last.runtimeToken, rebound.elementPath == path else {
            throw Failure("Expected a reused canvas address")
        }
        let stale = store.handleCanvasHit(candidates: [.init(elementPath: path, runtimeToken: token)])
        let live = await store.hitTestCanvas(normX: 27.0 / 150, normY: 23.0 / 60, select: false)
        let nodes = await store.inspectRuntimeNodes(layerIds: [last.permanentId, rebound.permanentId])
        try check(stale.selectedLayerId == nil && live.selectedPermanentId == rebound.permanentId &&
                  nodes?.nodes.map(\.found) == [false, true], "A stale hit or inspection followed a path into its replacement")
        print("PASS end-of-playback rewind discarded stale hit and inspection tokens, new occupant selectable at zero")
    }

    func assetHistory(edit: Bool) async throws {
        let fs = FileManager.default
        let parent = root.deletingLastPathComponent()
        try check(store.audioURL == nil && !store.dirty, "No track should be selected")
        if !edit {
            try check(store.assetFiles.filter { $0.hasSuffix(".wav") }.count == 2, "Undo removed committed audio")
            print("PASS fresh process kept two resources and an explicitly empty audio selection")
            return
        }
        let first = await store.importAudioAsset(sourcePath: parent.appendingPathComponent("first.wav").path)
        guard first.applied, let one = first.assetPath else { throw Failure(first.reason ?? "First import failed") }
        store.setAudioRange(inSeconds: 0.02, outSeconds: 0.1)
        store.setAudioOffset(0.125)
        let track1 = store.audioSelection
        let second = await store.importAudioAsset(sourcePath: parent.appendingPathComponent("second.wav").path)
        guard second.applied, let two = second.assetPath else { throw Failure(second.reason ?? "Second import failed") }
        store.toggleAudioMute()
        let track2 = store.audioSelection
        try check(track1.path == one && track2.path == two && !track1.muted && track2.muted, "Import selection error")
        await store.undo()
        try check(store.audioSelection == track1 && store.memoryBinaryAssets[two] == nil, "Staged undo lost track or trim")
        await store.redo()
        try check(store.audioSelection == track2 && store.memoryBinaryAssets[two] != nil, "Staged redo lost track or mute")
        let sidecar = root.appendingPathComponent(".motif")
        let saved = parent.appendingPathComponent("sidecar")
        if fs.fileExists(atPath: sidecar.path) { try fs.moveItem(at: sidecar, to: saved) }
        try Data("blocked".utf8).write(to: sidecar)
        let success = await store.saveProject()
        try check(!success && store.dirty && store.draft.metadataPending &&
                  fs.fileExists(atPath: root.appendingPathComponent(two).path), "Partial save concealed a metadata error")
        try fs.removeItem(at: sidecar)
        if fs.fileExists(atPath: saved.path) { try fs.moveItem(at: saved, to: sidecar) }
        try check(await store.saveProject(), "Metadata retry failed")
        try check(!store.dirty && store.memoryBinaryAssets.isEmpty, "Retry left unsaved changes")
        await store.undo()
        try check(store.audioSelection == track1 && store.dirty && store.audioPlayer != nil, "Saved undo lost the prior track")
        await store.redo()
        try check(store.audioSelection == track2 && !store.dirty, "Saved redo missed saved selection")
        await store.undo()
        await store.undo()
        try check(store.audioURL == nil && store.dirty, "Undo did not deselect track")
        try check(await store.saveProject(), "Empty selection save failed")
        print("PASS audio selection, offsets, trim and mute through staged/saved history and metadata retry")
    }

    func rejectIneffectivePatch() async throws {
        await store.seek(to: 0.75)
        let (initial, target) = try await element("rect")
        let original = store.files
        try check(abs(initial.opacity - 0.42) < 0.001, "Expected script-driven opacity")
        let result = await store.changeProperty(layerId: target.id, key: "opacity", value: "0.7")
        try check(!result.applied && result.reason?.contains("opacity 期望 0.7，实际 0.42") == true && store.files == original &&
                  !store.dirty && !store.draft.canUndo, "Ineffective patch did not roll back: \(result.reason ?? "-")")
        store.errorBanner = nil
        try check(await store.setProperty(layerId: target.id, key: "fill", value: "#123456"),
                  "A rejected opacity edit disabled an independent color edit")
        try await reload()
        let color: String = try await read("return getComputedStyle(document.querySelector('rect')).fill")
        try check(color == "rgb(18, 52, 86)", "Color patch not applied")
        await store.undo()
        try await reload()
        try check(!store.dirty && store.files == original && !store.draft.canUndo, "Rejected patch leaked into history")
        print("PASS candidate readback rejected overridden opacity, independent fill and undo still work")
    }

    func checkInheritedLocks(on child: MotifLayer) async throws {
        guard let parent = child.parentId else { throw Failure("Expected a group parent") }
        try await opacityPlan(child, existingTrack: false)
        let before = store.files
        store.setLayerLocks(ids: [parent], locks: LayerLocks(position: true))
        try check(store.selectedLayer?.canOperate("opacity") == true && store.selectedLayer?.canOperate("x") == false &&
                  store.selectedLayer?.canOperate("transform") == false, "Position lock disabled unrelated properties")
        try await opacityPlan(child, existingTrack: false)
        let blocked = await store.setProperty(layerId: child.id, key: "x", value: "15")
        try check(!blocked && store.files == before, "Locked x write reached the transaction")
        store.setLayerLocks(ids: [parent], locks: LayerLocks(content: true))
        let plans = await store.inspectLayerProperties(forLayerId: child.id)
        try check(store.selectedLayer?.canOperate("transform") == true && store.selectedLayer?.canOperate("d") == false &&
                  plans.first { $0.propertyKey == "opacity" }?.capabilities.createTrack == false,
                  "Content lock changed transform or allowed animation")
        let key = await store.editAnimationKeyframe(action: "upsert", layerId: child.id, propertyKey: "opacity",
                                                    time: 0, value: "0.2", valueType: "scalar")
        try check(!key.applied && store.files == before, "Locked keyframe write reached the transaction")
        store.toggleLayerLock(parent)
        try check(store.selectedLayer?.effectiveLocks.any == false, "Ancestor lock stuck after unlock")
        store.toggleLayerLock(parent)
        try check(store.selectedLayer?.locked == true, "Full lock did not propagate")
        store.toggleLayerLock(parent)
        try await opacityPlan(child, existingTrack: false)
        print("PASS inherited position, content and full locks, transaction guards and immediate unlock")
    }

    func booleanUnion(edit: Bool, record: URL) async throws {
        if !edit {
            try await verifyUnion(JSONDecoder().decode(UnionReference.self, from: Data(contentsOf: record)))
            print("PASS reopened nested union with the saved local and stage geometry")
            return
        }
        let (left, a) = try await element("rect[x='4']")
        let (right, b) = try await element("rect[x='16']")
        try check(left.anonymous && right.anonymous && a.permanentId != b.permanentId, "Expected two anonymous operands")
        let before = store.files
        try await checkInheritedLocks(on: a)
        let markup = "return document.querySelector('svg > g').outerHTML"
        let original: String = try await read(markup)
        store.selectLayer(a.id, jumpToSource: false)
        store.toggleLayerSelection(b.id)
        let selected = Set([a.id, b.id])
        try check(store.selectedLayerIds == selected, "Expected active multi-selection before invalid commands")
        let mcp = MCPWorkbenchBridge(store: store)
        let invalid: [[String]] = [[], [a.id], [a.id, a.id]]
        for ids in invalid {
            let response = await mcp.callTool(name: "motif_vector_boolean", arguments: [
                "op": .string("unite"), "sourceIds": .array(ids.map { .string($0) })
            ])
            try check(response.isError, "MCP accepted invalid operands \(ids)")
            let refused = await store.performBooleanOperation(.unite, sourceIds: ids, keepOriginals: false)
            try check(refused?.applied != true && store.selectedLayerIds == selected &&
                      !store.dirty && !store.canUndo && store.files == before, "Invalid operands used the selection \(ids)")
        }
        let untouched: String = try await read(markup)
        try check(untouched == original, "An invalid boolean command modified WebKit")
        let result = await store.performBooleanOperation(.unite, sourceIds: [a.id, b.id], keepOriginals: false)
        guard result?.applied == true, let id = result?.layerId, let source = store.files[store.entry], store.files != before else {
            throw Failure(result?.reason ?? store.errorBanner ?? "Union did not produce a draft")
        }
        try await reload()
        let (_, layer) = try await element("svg > g > g > path")
        let reference = UnionReference(id: id, identity: layer.permanentId, source: source)
        try check(![a.permanentId, b.permanentId].contains(layer.permanentId), "Union reused an operand identity")
        try await verifyUnion(reference)
        await store.undo()
        try await reload()
        let (_, restoredA) = try await element("rect[x='4']")
        let (_, restoredB) = try await element("rect[x='16']")
        try check(store.files == before && restoredA.permanentId == a.permanentId && restoredB.permanentId == b.permanentId,
                  "Undo did not restore the two anonymous operands")
        let restored: String = try await read(markup)
        try check(restored == original, "Undo failed to restore the nested SVG")
        await store.redo()
        try await reload()
        try await verifyUnion(reference)
        try check(await store.saveProject(), "Could not save nested union")
        try check(try String(contentsOf: root.appendingPathComponent(store.entry), encoding: .utf8) == source,
                  "The saved union differs from the validated draft")
        try JSONEncoder().encode(reference).write(to: record)
        print("PASS invalid boolean lists, nested anonymous union, local and stage geometry, undo/redo and save")
    }

    @MainActor final class PathReadGate {
        var pending: CheckedContinuation<StagePathSnapshot?, Never>?
        func suspend() async -> StagePathSnapshot? {
            await withCheckedContinuation { pending = $0 }
        }
        func resume(with value: StagePathSnapshot?) {
            pending?.resume(returning: value)
            pending = nil
        }
    }

    func vectorTargetSwitch() async throws {
        let (_, a) = try await element("path:first-of-type")
        let (_, b) = try await element("path:last-of-type")
        let before = store.files
        let markup = "return document.querySelector('svg').innerHTML"
        let original: String = try await read(markup)
        store.selectLayer(a.id, jumpToSource: false)
        await store.enterVectorEditMode(for: a)
        guard let firstSession = store.vectorSessionID, store.activeVectorPath?.anchorCount == 4,
              store.activeVectorPath?.subpaths.first?.anchors.first?.point.x == 5,
              let reader = store.onStageReadPath, let second = await reader(b.id, b.runtimeToken) else {
            throw Failure("Could not open A and independently sample B")
        }
        let gate = PathReadGate()
        defer { gate.resume(with: nil); store.onStageReadPath = reader }
        store.onStageReadPath = { id, token in
            guard id == b.id, token == b.runtimeToken else { return nil }
            return await gate.suspend()
        }
        store.selectLayer(b.id, jumpToSource: false)
        for _ in 0..<100 where gate.pending == nil { try await Task.sleep(for: .milliseconds(20)) }
        try check(gate.pending != nil && store.selectedLayer?.permanentId == b.permanentId &&
                  store.vectorSessionID != firstSession && store.activeVectorPath == nil,
                  "A remained editable while B was loading")
        let pendingEdit = await store.moveVectorAnchor(index: 0, dx: 9, dy: 0)
        try check(pendingEdit?.applied != true && store.files == before, "A's pending anchor was written to B")
        // Fail only the interpreter input. The original WebKit element and project remain intact.
        gate.resume(with: StagePathSnapshot(tag: second.tag, d: "M", attrs: second.attrs,
                                           worldMatrix: second.worldMatrix, parentMatrix: second.parentMatrix,
                                           viewBox: second.viewBox, elementPath: second.elementPath))
        for _ in 0..<100 where store.vectorSessionID != nil { try await Task.sleep(for: .milliseconds(20)) }
        let rejected = await store.moveVectorAnchor(index: 0, dx: 9, dy: 0)
        try check(rejected?.applied != true && store.vectorSessionID == nil && !store.vectorEditMode &&
                  store.activeVectorPath == nil && store.files == before &&
                  !store.canUndo && !store.dirty, "Failed read of B retained A's edit state")
        let untouched: String = try await read(markup)
        try check(untouched == original, "Changing the vector target changed the live geometry")
        store.onStageReadPath = reader
        await store.enterVectorEditMode(for: b)
        try check(store.vectorSessionID != nil && store.vectorSessionID != firstSession &&
                  store.activeVectorPath?.subpaths.first?.anchors.first?.point.x == 50,
                  "B failed to bind its own geometry on retry")
        print("PASS delayed and invalid vector read after switching A to B, clean retry on B")
    }

    struct SharedSample: Decodable {
        let values: [Double]
        let styles: [String?]
    }

    func readShared() async throws -> SharedSample {
        try await read("""
            const items = Array.from(document.querySelectorAll('svg rect.pulse'));
            if (items.length !== 2) throw Error('Expected two owners of the same CSS animation');
            return {values:items.map(el => Number(getComputedStyle(el).opacity)),
                    styles:items.map(el => el.getAttribute('style'))};
            """)
    }

    func sharedOpacity() async throws {
        let source = store.files
        await store.seek(to: 0.5)
        let (_, layer) = try await element("rect[x='12']")
        let (_, peer) = try await element("rect[x='56']")
        store.selectLayer(layer.id, jumpToSource: false)
        await store.refreshSelectedLayerProperties()
        guard let track = store.singleTrack(for: layer, key: "opacity"),
              let other = store.singleTrack(for: peer, key: "opacity") else { throw Failure("Missing shared CSS tracks") }
        let caps = store.layerProperties.first { $0.propertyKey == "opacity" }?.capabilities
        try check(track.mechanism == .cssKeyframes && track.shared && other.shared && store.canEditTrack(track) &&
                  track.sourceLocation != nil && track.sourceLocation == other.sourceLocation && caps?.confirmShared == true,
                  "Expected a real editable CSS definition with two owners requiring confirmation")
        let baseline = try await readShared()
        try check(baseline.values.allSatisfy { abs($0 - 0.35) < 0.002 }, "Wrong initial animation \(baseline.values)")
        store.previewLayerCompositingLive(layerId: layer.id, opacity: 0.91)
        var preview = baseline
        for _ in 0..<80 {
            preview = try await readShared()
            if abs(preview.values[0] - 0.91) < 0.002 { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        try check(abs(preview.values[0] - 0.91) < 0.002 && abs(preview.values[1] - 0.35) < 0.002 &&
                  store.files == source && !store.dirty, "Live drag did not preview just the target \(preview.values)")
        let applied = await store.updateLayerCompositing(layerId: layer.id, opacity: 0.91, confirmShared: false)
        try check(!applied && store.files == source && !store.dirty && !store.canUndo &&
                  store.previewCompositingOverrides[layer.permanentId] == nil, "Refused shared edit changed the draft")
        let immediate = try await readShared()
        try check(immediate.styles == baseline.styles && immediate.values.allSatisfy { abs($0 - 0.35) < 0.002 },
                  "Shared animation was not restored before seeking: \(immediate.values)")
        for (time, expected) in [(1.5, 0.65), (0.5, 0.35)] {
            await store.seek(to: time)
            let frame = try await readShared()
            try check(frame.styles == baseline.styles && frame.values.allSatisfy { abs($0 - expected) < 0.002 },
                      "Refused drag leaked at \(time)s, WebKit opacity \(frame.values), styles \(frame.styles)")
        }
        print("PASS localized CSS opacity drag, refusal, immediate restoration and clean seek")
    }
}

import AppKit
import MotifCore
import WebKit

// Compile like WorkspaceRuntimeProbe. Pass the original mv-project path to exercise its two renderers on a copy.
@main @MainActor
enum TranslationProbe {
    // Match the workbench's proof from the exact revision used by bindFrame.
    private static var boundDraft: BridgeTraceDraft?

    private final class Runtime: NSObject, WKScriptMessageHandler {
        private var cuts: [AuthorCue]?
        private(set) var layers: [MotifLayer] = []
        var engine = LayerEngine()
        private var locations: [String: SourceMapping] = [:]
        private var issue: String?
        private let seeks = StageSeekRequests()
        private let view: WKWebView

        override init() {
            let cfg = WKWebViewConfiguration()
            cfg.setURLSchemeHandler(MotifDraftSchemeHandler(), forURLScheme: "motif")
            view = WKWebView(frame: CGRect(x: 0, y: 0, width: 960, height: 540), configuration: cfg)
            super.init()
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let body = message.body as? [String: Any] else { return }
            switch body["type"] as? String {
            case "ready":
                cuts = (body["cuts"] as? [[String: Any]] ?? []).compactMap { cut in
                    guard let id = cut["id"] as? String, let start = cut["start"] as? Double,
                          let end = cut["end"] as? Double else { return nil }
                    return AuthorCue(id: id, label: id, start: start, end: end, colorHex: "")
                }
            case "error": issue = body["message"] as? String
            default: break
            }
        }

        func load(_ root: URL, _ entry: String, _ files: [String: String]) async throws {
            cuts = nil
            issue = nil
            let cfg = view.configuration
            let controller = cfg.userContentController
            controller.add(self, name: "motifStage")
            defer { controller.removeScriptMessageHandler(forName: "motifStage") }
            guard let scheme = cfg.urlSchemeHandler(forURLScheme: "motif") as? MotifDraftSchemeHandler,
                  let request = MotifHarnessBuilder.prepareRequest(
                    scheme: scheme, controller: controller, projectRoot: root, files: files,
                    binaryAssets: [:], entry: entry, interactive: false, transparent: false
                  ) else { throw CocoaError(.fileReadInvalidFileName) }
            view.load(request)
            for _ in 0..<500 {
                if cuts != nil { return }
                if issue != nil { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw NSError(domain: issue ?? "Stage not ready", code: 1)
        }

        func bind(_ bridge: SourceBridgeClient, at time: Double) async throws -> String {
            let draft = try await bridge.traceDraft()
            try await seeks.seek(time, in: view)
            guard let frame = try await OffscreenWKRenderer.inspectFrame(in: view) else { throw SourceBridgeError.invalidResponse }
            let trace = try await OffscreenWKRenderer.bindingInputs(draft: draft, time: time, frame: frame)
            guard let root = trace.root else { throw NSError(domain: "No verified root at \(time)", code: 1) }
            let shots = cuts ?? []
            let shot = shots.first { $0.start <= time && time < $0.end }
            try await bridge.setAuthorCues(shots)
            layers = engine.buildLayerTree(navigationHint: shot?.id, inputs: trace.inputs, originTable: draft.originTable,
                                           traceRevision: draft.revision)
            locations = try await bridge.bindFrame(layers, revision: draft.revision, timeTarget: shots.isEmpty ? .instance : .cue(), time: time, root: root)
            boundDraft = draft
            let path = ([root.index] + (root.callsiteIndices ?? [])).map { i in
                let loc = draft.originTable[i]
                return "\(loc.file):\(loc.line)"
            }
            print("ROOT", time, path)
            return draft.originTable[root.index].file
        }

        func instance(_ id: String, files: [String: String], call: String, definition: String) throws -> MotifLayer {
            func flatten(_ list: [MotifLayer]) -> [MotifLayer] { list.flatMap { [$0] + flatten($0.children) } }
            func source(at site: MotifCore.SourceLocation) -> String? {
                guard let file = files[site.file], let range = Range(
                    NSRange(location: site.start, length: site.end - site.start), in: file
                ) else { return nil }
                return String(file[range])
            }
            let matches = flatten(layers).filter { $0.id == id }
            guard matches.count == 1, let layer = matches.first, layer.runtimeOperable,
                  layer.semanticRole == .definitionInstance, layer.permanentId.count == 64,
                  let mapping = locations[layer.permanentId], let site = mapping.callsite, let fn = mapping.definition,
                  let use = source(at: site), let shared = source(at: fn),
                  "\(site.file):\(use)".hasPrefix(call), "\(fn.file):\(shared)".hasPrefix(definition) else {
                throw NSError(domain: "Missing or ambiguous binding for \(id) at \(call), \(definition)", code: 6)
            }
            return layer
        }

        struct Frame: Decodable, Equatable {
            let svg: String
            let rest: String
            let matrix: [Double]
            let opacity: Double
        }

        func sample(_ name: String, at time: Double) async throws -> Frame {
            try await seeks.seek(time, in: view)
            let result = try await view.callAsyncJavaScript("""
                const svg = document.querySelector('svg');
                const find = root => root.querySelectorAll('[data-character="' + name + '"]');
                const targets = find(svg);
                if (targets.length !== 1) throw Error('Expected one ' + name);
                const el = targets[0], copy = svg.cloneNode(true), target = find(copy)[0];
                const m = el.parentElement.getScreenCTM().inverse().multiply(el.getScreenCTM());
                target.removeAttribute('transform');
                target.removeAttribute('opacity');
                return JSON.stringify({svg:svg.outerHTML, rest:copy.outerHTML,
                    matrix:[m.a,m.b,m.c,m.d,m.e,m.f], opacity:Number(getComputedStyle(el).opacity)});
                """, arguments: ["name": name], contentWorld: .page)
            guard let json = result as? String else { throw SourceBridgeError.invalidResponse }
            return try JSONDecoder().decode(Frame.self, from: Data(json.utf8))
        }

        func verify(_ times: [Double]) async throws {
            for time in [5] + times {
                try await seeks.seek(time, in: view)
                let ids = try await view.evaluateJavaScript(
                    "Array.from(document.querySelectorAll('svg > [id^=\"test-\"]'), n=>n.id)"
                ) as? [String]
                guard ids == (time == 5 ? [] : ["test-\(Int(time))"]) else {
                    throw NSError(domain: "Unexpected inserts at \(time): \(String(describing: ids))", code: 3)
                }
                if time != 5 {
                    let value = try await view.evaluateJavaScript(
                        "getComputedStyle(document.getElementById('test-\(Int(time))')).opacity"
                    ) as? String
                    guard value == "0.43" else { throw NSError(domain: "New layer lost its key at \(time)", code: 4) }
                }
            }
        }
    }

    static func main() async {
        do { try await test() }
        catch {
            FileHandle.standardError.write(Data("FAIL \(error)\n".utf8))
            exit(1)
        }
    }

    static func test() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.appendingPathComponent("motif-translation-\(UUID())")
        let repo = URL(fileURLWithPath: fm.currentDirectoryPath)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: scratch) }
        let bridge = SourceBridgeClient(appDataURL: scratch.appendingPathComponent("journal"), version: nil) { candidate in
            try await OffscreenWKRenderer.validate(
                projectRoot: URL(fileURLWithPath: candidate.root), files: candidate.files, binaryAssets: candidate.pendingAssets,
                resourceStamps: candidate.resourceStamps, entry: candidate.entry, times: [0.5],
                plan: candidate.validation, proof: boundDraft
            )
        }
        let invalid = scratch.appendingPathComponent("ordinary")
        try fm.createDirectory(at: invalid, withIntermediateDirectories: true)
        let original = """
        <svg><g id="container"></g></svg>
        <script>window.__seek=t=>{if(t>0 && document.getElementById('bad')) throw Error('bad edit')}</script>
        """
        try original.write(to: invalid.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        let initial = try await bridge.openProject(path: invalid.path)
        let page = Runtime()
        try await page.load(invalid, initial.entry, initial.files)
        _ = try await page.bind(bridge, at: 0.5)
        do {
            _ = try await bridge.createLayer(file: nil, parentId: nil, layerId: "bad", label: "reject", tag: "rect", attributes: [:])
            throw NSError(domain: "accepted broken edit", code: 1)
        } catch let error as NSError {
            guard error.domain == "WKErrorDomain", error.localizedDescription.contains("bad edit") else { throw error }
        }
        let recovered = try await bridge.prepareSave()
        precondition(recovered.files["index.html"] == original && !recovered.requiresValidation)
        let history = try await bridge.undo()
        precondition(!history.applied)
        print("ROLLED BACK invalid visual edit and its history")

        var projects = [(repo.appendingPathComponent("fixtures/standard-layer-demo"), [0.5], false)]
        if CommandLine.arguments.count == 2 {
            projects.append((URL(fileURLWithPath: CommandLine.arguments[1]), [66.5, 166.5], true))
        }
        for (source, times, _) in projects {
            let root = scratch.appendingPathComponent(source.lastPathComponent)
            try fm.copyItem(at: source, to: root)
            let project = try ProjectWorkspace(selection: root, entry: nil)
            let opened = try await bridge.openProject(path: root.path, entry: project.entry)
            precondition(opened.originTable.isEmpty && opened.instrumentedFiles.isEmpty)
            var branches = Set<String>()
            var sourceFiles = opened.files
            for time in times {
                let runtime = Runtime()
                try await runtime.load(root, project.entry, sourceFiles)
                let target = try await runtime.bind(bridge, at: time)
                branches.insert(target)
                let id = "test-\(Int(time))"
                let edit = try await bridge.createVectorShape(
                    file: nil, parentId: nil, layerId: id, label: "probe", tag: "rect",
                    attributes: ["x":"10", "y":"12", "width":"19", "height":"20"], textContent: nil
                )
                guard edit.applied, edit.patchedFiles?[project.entry]?.contains(id) == true else {
                    throw NSError(domain: edit.reason ?? "Wrong source file", code: 2)
                }
                sourceFiles.merge(edit.patchedFiles ?? [:]) { _, new in new }
                let updated = Runtime()
                try await updated.load(root, project.entry, sourceFiles)
                _ = try await updated.bind(bridge, at: time)
                guard let layer = updated.layers.first(where: { $0.domId == id }) else {
                    throw NSError(domain: "Cannot bind \(id)", code: 3)
                }
                let patch = try await firstOpacityKey(bridge, layer: layer, at: time)
                sourceFiles.merge(patch) { _, new in new }
                precondition(opened.files.allSatisfy { $0.key == project.entry || sourceFiles[$0.key] == $0.value })
                print("BOUND", source.lastPathComponent, time, target)
            }
            precondition(branches.count == times.count)
            let candidate = try await bridge.prepareSave()
            try await OffscreenWKRenderer.validate(projectRoot: root, files: candidate.files, binaryAssets: candidate.pendingAssets,
                                                    entry: candidate.entry, times: times)
            let saved = try await bridge.save(candidate)
            precondition(saved.saved)
            let reopened = try await bridge.openProject(path: root.path, entry: project.entry)
            precondition(reopened.files == candidate.files && !reopened.dirty)
            try await OffscreenWKRenderer.validate(projectRoot: root, files: reopened.files, binaryAssets: [:],
                                                    entry: reopened.entry, times: times)
            let reloaded = Runtime()
            try await reloaded.load(root, project.entry, reopened.files)
            try await reloaded.verify(times)
            print("REOPENED", source.lastPathComponent, saved.files, "opacity 0.43 at", times, "no inserts at 5s")
        }
        for (source, _, isOriginal) in projects {
            let root = scratch.appendingPathComponent("instances-" + source.lastPathComponent)
            try fm.copyItem(at: source, to: root)
            try await exerciseInstances(bridge, root: root, original: isOriginal)
        }
        await bridge.shutdown()
    }

    private static func firstOpacityKey(_ bridge: SourceBridgeClient, layer: MotifLayer, at time: Double) async throws -> [String: String] {
        let plans = try await bridge.inspectProperties(
            layerId: layer.id, svgAttrs: layer.svgAttrs ?? [:], computedStyles: layer.computedStyles
        ).properties
        guard let plan = plans.first(where: { $0.propertyKey == "opacity" }),
              plan.capabilities.runtime, plan.capabilities.createTrack,
              !plan.capabilities.editTrack, plan.capabilities.persist else {
            throw NSError(domain: "No first key for \(layer.id)", code: 4)
        }
        let payload: [String: MotifJSONValue] = [
            "action": .string("upsert"), "layerId": .string(layer.id), "permanentId": .string(layer.permanentId),
            "propertyKey": .string("opacity"), "time": .number(time), "value": .number(0.43), "valueType": .string("scalar")
        ]
        let key = try await bridge.editAnimationKeyframe(payload: payload)
        guard key.applied else { throw NSError(domain: key.editResult.reason ?? "Failed to animate \(layer.id)", code: 5) }
        return key.editResult.patchedFiles ?? [:]
    }

    private static func exerciseInstances(_ bridge: SourceBridgeClient, root: URL, original: Bool) async throws {
        let project = try ProjectWorkspace(selection: root, entry: nil)
        let opened = try await bridge.openProject(path: root.path, entry: project.entry)
        let runtime = Runtime()
        let time = original ? 166.5 : 0.5
        let other = original ? 173.0 : 5.0
        let names = original ? ["duet-0", "duet-1"] : ["badge-left", "badge-right"]
        let callFile = original ? "src/full-v2-stage-night.js" : project.entry
        let call = callFile + (original ? ":dance(c,'duet-'+i," : ":renderBadge(t, spec.id, spec)")
        let definition = original ? "src/character-xiaot.js:function character(" : "src/badge-def.js:function renderBadge("
        var files = opened.files
        try await runtime.load(root, project.entry, files)
        if original {
            guard project.entry == "src/shots-full-v2.js", project.files.count >= 31,
                  project.assets.contains(where: { $0.hasSuffix("song.flac") }),
                  project.files.filter({ $0.key.hasPrefix("src/") }).allSatisfy({ files[$0.key] == $0.value }) else {
                throw NSError(domain: "Original multi-file source or audio missing", code: 7)
            }
            _ = try await runtime.bind(bridge, at: 66.5)
            _ = try runtime.instance("v02-dancer", files: files, call: "src/full-v2-chorus-steps.js:character({id:'v02-dancer'",
                                     definition: definition)
            print("PASS original workspace", project.files.count, "sources, V02 call and shared definition")
        }
        let before = try await runtime.sample(names[0], at: time)
        let later = try await runtime.sample(names[0], at: time + 0.25)
        let untouched = try await runtime.sample(names[0], at: other)
        func bind(_ page: Runtime) async throws -> [MotifLayer] {
            _ = try await page.bind(bridge, at: time)
            return try names.map { try page.instance($0, files: files, call: call, definition: definition) }
        }
        let pair = try await bind(runtime)
        let identities = pair.map(\.permanentId)
        guard Set(identities).count == 2, before.matrix != later.matrix,
              pair.allSatisfy({ layer in
                  guard let key = layer.bindingOrigin?.keyAttribute else { return false }
                  return layer.svgAttrs?[key] == layer.id
              }), let pivot = pair[0].svgWorldMatrix, pivot.count == 6 else {
            throw NSError(domain: "Expected two independently bound moving instances", code: 8)
        }
        let move = try await bridge.applyTransform(
            objectId: pair[0].id, delta: TransformDelta(rotation: 90, pivotX: pivot[4], pivotY: pivot[5]),
            scope: .local, parentWorldMatrix: pair[0].svgParentMatrix, worldMatrix: pivot
        )
        guard move.applied else { throw NSError(domain: move.reason ?? "No local rotation", code: 9) }
        files.merge(move.patchedFiles ?? [:]) { _, new in new }
        let rotated = files
        func check(_ page: Runtime, keyed: Bool) async throws {
            try await page.load(root, project.entry, files)
            guard try await page.sample(names[0], at: other) == untouched else {
                throw NSError(domain: "Edit reached the other shot at \(other)", code: 10)
            }
            for (sampleTime, ref) in [(time, before), (time + 0.25, later)] {
                let result = try await page.sample(names[0], at: sampleTime)
                // A constant rotation about the edit-time local pivot must preserve later motion.
                let p = before.matrix, m = ref.matrix
                let expected = [-m[1], m[0], -m[3], m[2], p[4] + p[5] - m[5], p[5] - p[4] + m[4]]
                guard result.rest == ref.rest, abs(result.opacity - (keyed ? 0.43 : ref.opacity)) < 0.001,
                      zip(result.matrix, expected).allSatisfy({ abs($0 - $1) < 0.002 }) else {
                    throw NSError(domain: "Motion, peer or artwork changed at \(sampleTime) for \(names[0])", code: 11)
                }
            }
            guard try await bind(page).map(\.permanentId) == identities else {
                throw NSError(domain: "Identity drift for \(names)", code: 12)
            }
            let tracks = try await bridge.inspectAnimations().tracks.filter { names.contains($0.layerId) }
            guard keyed ? (tracks.count == 1 && tracks[0].layerId == names[0] && tracks[0].propertyKey == "opacity"
                           && tracks[0].editable && tracks[0].keyframes.map(\.time.seconds) == [time]) : tracks.isEmpty else {
                throw NSError(domain: "Wrong owner or keys on \(names)", code: 13)
            }
        }
        try await check(runtime, keyed: false)
        let patch = try await firstOpacityKey(bridge, layer: try runtime.instance(
            names[0], files: files, call: call, definition: definition
        ), at: time)
        files.merge(patch) { _, new in new }
        let animated = files
        try await check(runtime, keyed: true)
        let undo = try await bridge.undo()
        files.merge(undo.patchedFiles ?? [:]) { _, new in new }
        guard undo.applied, files == rotated else { throw NSError(domain: "Undo left stale key data", code: 15) }
        try await check(runtime, keyed: false)
        let redo = try await bridge.redo()
        files.merge(redo.patchedFiles ?? [:]) { _, new in new }
        let changed = Set(files.keys.filter { opened.files[$0] != files[$0] })
        guard redo.applied, files == animated, changed == Set([project.entry, callFile]) else {
            throw NSError(domain: "Unexpected draft files \(changed)", code: 16)
        }
        try await check(runtime, keyed: true)
        let candidate = try await bridge.prepareSave()
        guard candidate.files == animated, try ProjectWorkspace(selection: root, entry: project.entry).files == project.files else {
            throw NSError(domain: "Unexpected pre-save disk or candidate changes", code: 19)
        }
        try await OffscreenWKRenderer.validate(projectRoot: root, files: candidate.files, binaryAssets: candidate.pendingAssets,
                                               entry: project.entry, times: [time, time + 0.25, other])
        let saved = try await bridge.save(candidate)
        var store = MotifStore(projectRoot: root)
        var snapshot = try store.load()
        try snapshot.setIdentityRegistry(runtime.engine.identityRegistry)
        snapshot.state["sourceAnchors"] = .object((candidate.originAliases ?? [:]).mapValues { .string($0) })
        try store.savePersistent(snapshot)
        try await bridge.closeProject()
        var freshStore = MotifStore(projectRoot: root)
        let restored = try freshStore.load()
        guard case .object(let raw) = restored.state["sourceAnchors"] else { throw SourceBridgeError.invalidResponse }
        let aliases = raw.compactMapValues { if case .string(let key) = $0 { return key } else { return nil } }
        let reopened = try await bridge.openProject(path: root.path, entry: project.entry, originAliases: aliases)
        guard saved.saved, Set(saved.files) == changed, reopened.files == animated, !reopened.dirty else {
            throw NSError(domain: "Disk mismatch on reopen", code: 17)
        }
        files = reopened.files
        let fresh = Runtime()
        fresh.engine = LayerEngine(identityRegistry: restored.identityRegistry())
        try await check(fresh, keyed: true)
        _ = try await fresh.bind(bridge, at: other)
        let otherPair = try names.map { try fresh.instance($0, files: files, call: call, definition: definition) }
        let otherTracks = try await bridge.inspectAnimations().tracks
        guard Set(identities).isDisjoint(with: otherPair.map(\.permanentId)),
              !otherTracks.contains(where: { names.contains($0.layerId) }) else {
            throw NSError(domain: "Identity or key escaped its shot at \(other)", code: 18)
        }
        print("PASS", names, "90° rotation and keyed opacity, motion, isolated peer and shot, undo/redo, saved identities")
    }
}

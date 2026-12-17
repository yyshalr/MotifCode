import AppKit
import MotifCore
import WebKit

extension EditorRoundTripProbe {
    private func verifyGeneratorArguments() async throws {
        let generator = #"""
          export function stars(u,count,tone,offset) {
            return Array.from({length:count},(_,i)=>`<circle cx="${8+i*12}" cy="${10+u+offset}" r="3" fill="${tone}"/>`).join("")
          }
          """#
        let scene = #"""
          import {stars} from './stars.js'
          export const duration=8
          export function frameSVG(t) {
            return `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 120 60">
              ${t>=1 && t<3 ? `<g id="sky">${stars(t-1, 0x03, /* dye */ 'gold', - /* axis */ (4.0))}</g>` : ''}
              ${t>=4 && t<6 ? `<g id="sky">${stars(t-4, 5, 'pink', 0)}</g>` : ''}
            </svg>`
          }
          """#
        try generator.write(to: root.appending(path: "stars.js"), atomically: true, encoding: .utf8)
        try await openModule(scene)
        let lib = store.library
        await lib.update(store)
        guard let asset = lib.records.first(where: { $0.item.definition == "stars" }),
              let use = asset.item.uses.first(where: { $0.time == 1 }),
              let args = use.args, args == [.number(3), .string("gold"), .number(-4)] else {
            throw Failure("Missing typed generator arguments")
        }
        await lib.configure(use, of: asset, in: store)
        guard let early = store.selectedLayer, let sheet = lib.placement, let edit = sheet.configure,
              edit.arguments == ["3", "\"gold\"", "-4"] else { throw Failure(lib.error ?? "No early generator") }
        var input = edit.target
        input["args"] = .array([.number(4)] + args.dropFirst())
        let mcp = MCPWorkbenchBridge(store: store)
        var request: [String: MotifJSONValue] = ["action": .string("configure"), "layerId": .string("sky")]
        request["args"] = input["args"]
        let plan = try jsonResult(await mcp.callTool(name: "motif_asset_library",
            arguments: request.merging(["dryRun": .bool(true)]) { $1 }))
        guard let hash = plan["digest"] as? String else { throw Failure("Missing generator plan") }
        request["planDigest"] = .string(hash)
        await store.seek(to: 4.25)
        let (_, late) = try await element("#sky")
        try check(early.permanentId != late.permanentId, "Two calls share one permanent ID")
        let refused = await store.changeAsset("asset.configure", input, expectedVersion: sheet.version)
        try check(!refused.applied && !store.canUndo && !store.dirty && store.files["scene.js"] == scene,
                  "An old parameter sheet edited the later sky")
        let stale = await mcp.callTool(name: "motif_asset_library", arguments: request)
        try check(stale.isError && !store.canUndo && !store.dirty && store.files["scene.js"] == scene,
                  "Plan approved for a different generator")
        await lib.visit(use, in: store)
        let result = await store.changeAsset("asset.configure", input, expectedVersion: sheet.version)
        try check(result.applied, result.reason ?? "Generator parameters refused")
        try await reload()
        let expected = scene.replacingOccurrences(of: "0x03", with: "4")
        try check(store.files["scene.js"] == expected && store.files["stars.js"] == generator, "Edited unrelated syntax")
        for t in [4.25, 2, 3, 1, 5] {
            await store.seek(to: t)
            let colors: [String] = try await read("return [...document.querySelectorAll('circle')].map(c=>c.getAttribute('fill'))")
            let values = (1..<3).contains(t) ? Array(repeating: "gold", count: 4) :
                (4..<6).contains(t) ? Array(repeating: "pink", count: 5) : []
            try check(colors == values, "Wrong generator changed")
        }
        await store.undo()
        try await reload()
        try check(store.files["scene.js"] == scene && !store.dirty, "Undo lost authored argument spelling")
        await store.seek(to: 1)
        let expired = await store.changeAsset("asset.configure", input, expectedVersion: sheet.version)
        try check(!expired.applied && !store.canUndo && store.canRedo, "Expired form survived undo")
        await store.redo()
        try await reload()
        try check(await store.saveProject(), "Save failed")
        try check(await store.closeProject(), "Close failed")
        try check(await store.openProject(url: root), "Reopen failed")
        try await reload()
        try check(store.files["scene.js"] == expected && store.files["stars.js"] == generator, "Reopen changed generator")
        await store.seek(to: 2)
        let again = MCPWorkbenchBridge(store: store)
        request["planDigest"] = nil
        request["layerId"] = .string(early.permanentId)
        request["args"] = .array([.number(4), .string("gold"), .number(2)])
        let reviewed = try jsonResult(await again.callTool(name: "motif_asset_library",
            arguments: request.merging(["dryRun": .bool(true)]) { $1 }))
        guard let digest = reviewed["digest"] as? String else { throw Failure("Missing offset plan") }
        request["planDigest"] = .string(digest)
        _ = try jsonResult(await again.callTool(name: "motif_asset_library", arguments: request))
        try await reload()
        let adjusted = expected.replacingOccurrences(of: "- /* axis */ (4.0)", with: " /* axis */ (2)")
        try check(store.files["scene.js"] == adjusted && store.files["stars.js"] == generator, "Lost argument comment")
        for (time, y) in [(2.0, 13.0), (4.25, 10.25)] {
            await store.seek(to: time)
            let cy: Double = try await read("return +document.querySelector('circle').getAttribute('cy')")
            try check(cy == y, "Wrong offset after configuration")
        }
    }

    func libraryRegression(_ name: String) async throws {
        if name == "libraryArguments" { return try await verifyGeneratorArguments() }
        let manager = FileManager.default
        let source = #"""
          export const duration=8;
          export function frameSVG(time) {
            return `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 160 90"><rect id="base" width="160" height="90" fill="#132744"/><g id="props" transform="translate(4,5)"></g></svg>`
          }
          """#
        let outside = root.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        try manager.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: outside) }
        if name == "libraryViewport" {
            return try await verifySVGViewport(outside)
        }
        if name == "librarySilent" {
            store.isAudioMuted = true
            try manager.createDirectory(at: root.appending(path: "assets"), withIntermediateDirectories: true)
            let file = root.appending(path: "assets/stem-0123456789abcdef.wav")
            try transcode(["-f","lavfi","-i","anullsrc=sample_rate=48000","-t","3",file.path])
            try await openModule(#"""
            export const duration=4
            export function frameSVG(t) {
              const sound=(t>=1 && t<3 ? `<foreignObject id="music" width="50" height="50"><audio xmlns="http://www.w3.org/1999/xhtml" src="./assets/stem-0123456789abcdef.wav#t=${t-1}"></audio></foreignObject>`:'')
              return '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 160 90"><circle r="3"/><!--'+sound+'--></svg>'
            }
            """#)
            await store.seek(to: 2)
            let count: Int = try await read("return document.querySelectorAll('audio').length")
            let snapshot = try await store.bridge!.workspaceSnapshot(expectedRevision: store.draft.version!.revision)
            let mixed = try await TimelineAudio.mix(snapshot.media ?? [], in: root, start: 1, end: 2, output: outside.appending(path: "mix.wav"))
            try check(count == 0 && !mixed && store.draft.media.isEmpty && store.audioURL == nil,
                      "A commented-out element reached the audio mix")
            return
        }
        let vertices = [Float](arrayLiteral: 0,0,0,0,1,0,1,0,0).withUnsafeBytes { Data($0) }
        if name == "libraryDependencies" {
            try manager.createDirectory(at: root.appending(path: "textures"), withIntermediateDirectories: true)
            try vertices.write(to: root.appending(path: "textures/pier UV.bin"))
        }
        try await openModule(source)
        if name == "libraryDependencies" {
            let css = #"@import url("real.css"); /* @import "draft.css"; */ .visible::after{content:'url(draft.css)'}"#
            try css.write(to: outside.appending(path: "style.css"), atomically: true, encoding: .utf8)
            try "body{color:teal}".write(to: outside.appending(path: "real.css"), atomically: true, encoding: .utf8)
            try vertices.write(to: outside.appending(path: "coords.bin"))
            try #"{"asset":{"version":"2.0"},"scenes":[{}],"buffers":[{"byteLength":36,"uri":"coords.bin"}]}"#
                .write(to: outside.appending(path: "pier.gltf"), atomically: true, encoding: .utf8)
            var urls = [URL]()
            for file in ["style.css","pier.gltf"] {
                let add = await store.changeAsset("asset.add", ["sourcePath": .string(outside.appending(path: file).path)])
                guard add.applied, let path = add.assetPath else { throw Failure(add.reason ?? "Import failed") }
                urls.append(root.appending(path: path))
                try await reload()
            }
            try check(await store.saveProject(), "Dependencies did not save")
            let saved = try String(contentsOf: urls[0], encoding: .utf8)
            try check(saved.hasSuffix(css.split(separator: ";", maxSplits: 1)[1]) && saved.contains("./real-") &&
                      store.files.count == 3, "Unexpected modification of CSS")
            let doc = try JSONSerialization.jsonObject(with: Data(contentsOf: urls[1])) as? [String: Any]
            guard let uri = (doc?["buffers"] as? [[String:Any]])?.first?["uri"] as? String,
                  let target = URL(string: uri, relativeTo: urls[1]) else { throw Failure("Missing model URL") }
            try check(try uri == "../textures/pier%20UV.bin" && Data(contentsOf: target) == vertices, "Broken model reuse")
            return
        }
        let baseline = store.files
        var intent: [String: MotifJSONValue] = [
            "layerId": .string("evening"), "start": .number(2), "end": .number(5),
            "x": .number(6), "y": .number(7), "width": .number(64), "height": .number(32)
        ]
        if name == "libraryMedia" || name == "libraryMix" {
            return try await mediaRegression(name, outside: outside)
        }
        if name == "libraryPage" || name == "libraryStyle" {
            let html = outside.appending(path: "card.html")
            try "<!DOCTYPE html><link rel='stylesheet' href='./paint.css'><body><b>Cards</b></body>"
                .write(to: html, atomically: true, encoding: .utf8)
            try #"@import url("theme.css") layer(artwork) supports(display: grid) screen;"#
                .write(to: outside.appending(path: "paint.css"), atomically: true, encoding: .utf8)
            try "body{margin:0;background:rgb(220,60,20)}".write(to: outside.appending(path: "theme.css"), atomically: true, encoding: .utf8)
            let page = name == "libraryPage"
            intent["sourcePath"] = .string(page ? html.path : outside.appending(path: "paint.css").path)
            let result = await store.changeAsset("asset.place", intent)
            try check(result.applied, result.reason ?? "Missing HTML component")
            try await reload()
            await store.seek(to: 2.2)
            let present: Bool = try await read("return !!document.querySelector('#evening iframe[sandbox]')")
            let fileCount = page ? 4 : 3
            try check(present && store.files.count == fileCount, "HTML/CSS component did not load")
            try await verifyComponent(outside)
            try check(store.frameSource != nil, "HTML child invalidated the current SVG frame")
            guard let path = result.assetPath else { throw Failure("Missing HTML path") }
            intent["sourcePath"] = nil
            intent["assetPath"] = .string(path)
            intent["layerId"] = .string("morning")
            intent["x"] = .number(82)
            let second = await store.changeAsset("asset.place", intent)
            try check(second.applied && second.assetPath == path, second.reason ?? "Re-use active HTML")
            try await reload()
            let before = store.files
            guard let id = store.placements.first(where: { $0.label == "morning" })?.id else {
                throw Failure("Missing second HTML placement")
            }
            let move = await store.editTimeline(store.placementIntent("move", [id], delta: 0.125))
            try check(move.applied, move.reason ?? "Move HTML")
            try await reload()
            let after = store.files
            try check(after.count == fileCount && after[path] == before[path], "Changed shared page or stylesheet")
            let uses = try await store.bridge!.assetCatalog().items.first { $0.path == path }?.uses ?? []
            try check(uses.count == 2 && Set(uses.compactMap(\.layerId)) == ["morning","evening"],
                      "Missing component consumers \(uses)")
            await store.undo()
            try await reload()
            try check(store.files == before, "HTML move undo")
            await store.redo()
            try await reload()
            try check(store.files == after, "HTML move redo")
            try check(await store.saveProject(), "HTML component save")
            try check(await store.openProject(url: root), "Reopen HTML components")
            try await reload()
            for (time, expected) in [(5.0, ["morning"]), (2.125, ["evening", "morning"]), (2, ["evening"])] {
                await store.seek(to: time)
                let live: [String] = try await read("return [...document.querySelectorAll('iframe[sandbox]')].map(f=>f.parentNode.id).sort()")
                try check(store.frameSource != nil && live == expected, "HTML placements at \(time) \(live)")
            }
            return
        }
        if name == "libraryImage" || name == "libraryScope" {
            let image = outside.appendingPathComponent("tile.png")
            try Data("bad".utf8).write(to: image)
            intent["sourcePath"] = .string(image.path)
            intent["parentId"] = .string("props")
            let rejected = await store.changeAsset("asset.place", intent)
            try check(!rejected.applied && !store.dirty && store.draft.pendingAssets.isEmpty && store.files == baseline,
                      "Invalid image admitted")
            try Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+j4ZkAAAAASUVORK5CYII=")!.write(to: image)
            let placed = await store.changeAsset("asset.place", intent)
            try check(placed.applied && store.draft.pendingAssets.count == 1, "Image placement \(placed.reason ?? "")")
            try await reload()
            await store.seek(to: 2)
            let found: Bool = try await read("return !!document.querySelector('#props > image#evening')")
            try check(found, "Missing image in requested group")
            if name == "libraryScope" {
                let svg = outside.appendingPathComponent("author.svg")
                try #"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 50 50"><path d="M1 1L25 9L40 42Z" fill="pink"/><image href="./tile.png" width="8" height="8"/></svg>"#
                    .write(to: svg, atomically: true, encoding: .utf8)
                intent["sourcePath"] = .string(svg.path)
                intent["layerId"] = .string("imported")
                let vector = await store.changeAsset("asset.place", intent)
                try check(vector.applied && store.draft.pendingAssets.count == 1, "SVG \(vector.reason ?? "")")
                try await reload()
                await store.seek(to: 3)
                let editable: Bool = try await read("return !!document.querySelector('#props > #imported path') && !!document.querySelector('#imported image')")
                try check(editable, "Vector flattened")
                func bounds(_ id: String) async throws -> [Double] {
                    try await read("""
                        const parent=document.getElementById('props'), group=document.getElementById('\(id)')
                        const m=parent.getScreenCTM().inverse().multiply(group.getScreenCTM())
                        return [m.a,m.b,m.c,m.d,m.e,m.f].map(n=>Math.round(n*1e5)/1e5)
                        """)
                }
                let first = try await bounds("imported")
                try check(first == [0.64,0,0,0.64,22,7], "Wrong SVG bounds in translated parent \(first)")
                intent["layerId"] = .string("otherVector")
                intent["x"] = .number(72)
                let next = await store.changeAsset("asset.place", intent)
                try check(next.applied, next.reason ?? "Second SVG refused")
                try await reload()
                await store.seek(to: 3)
                let original = try await bounds("imported"), other = try await bounds("otherVector")
                try check(original == first && other == [0.64,0,0,0.64,88,7], "SVG instances share bounds \(other)")
                await store.undo()
                try await reload()
            }
            try check(await store.saveProject(), "Save imported media")
            try check(await store.openProject(url: root), "Reopen imported media")
            try await reload()
            await store.seek(to: 4.99)
            let active: Bool = try await read("return !!document.querySelector('#props > image#evening')")
            try check(active, "Lost resource on reopen")
            await store.seek(to: 5)
            let ended: Bool = try await read("return !document.querySelector('#evening, #imported')")
            try check(ended, "Media escaped interval")
            return
        }
        let file = outside.appendingPathComponent("stars.js")
        let generator = #"""
          export function sparks(u,count) {
            const radius=2+Math.cos(u);
            return Array.from({length:count},(_,i)=>`<circle cx="${9+i*10}" cy="18" r="${radius}" fill="gold"/>`).join("")
          }
          """#
        try generator.write(to: file, atomically: true, encoding: .utf8)
        intent["sourcePath"] = .string(file.path)
        intent["definition"] = .string("sparks")
        intent["args"] = .array([.number(3)])
        if name == "libraryPortable" {
            let lib = store.library
            lib.personal.directory = outside.appending(path: "shelf")
            let imported = await store.changeAsset("asset.add", ["sourcePath": .string(file.path)])
            try check(imported.applied && store.files["scene.js"] == source, "Add alone changed entry \(imported.reason ?? "")")
            try await reload()
            await lib.update(store)
            guard let asset = lib.records.first(where: { $0.item.definition == "sparks" }) else { throw Failure("No component") }
            let generation = store.stageVersion, original = store.draft.version
            var parameters = try lib.source(asset)
            parameters["args"] = .array([.number(3)])
            let snapshot = try await store.bridge!.assetPreview(parameters)
            let preview = try await OffscreenWKRenderer.previewAsset(snapshot)
            try check(preview.size.width > 0 && generation == store.stageVersion && original == store.draft.version, "Preview mutated stage")
            try await lib.save(asset, from: store)
            try check(lib.favorites.count == 1, "Not captured \(lib.personal.directory)")
            try check(await store.closeProject(discardUnsaved: true), "Close source")
            let target = root.appending(path: "second")
            try manager.createDirectory(at: target, withIntermediateDirectories: false)
            try source.write(to: target.appending(path: "scene.js"), atomically: true, encoding: .utf8)
            try check(await store.openProject(url: target), "Open destination")
            try await reload()
            await lib.update(store)
            lib.drop(asset.drag, in: store, at: 2, on: nil)
            try check(lib.placement == nil, "Accepted stale drag")
            guard let copy = lib.favorites.first else { throw Failure("Lost favorite") }
            lib.drop(copy.drag, in: store, at: 2.1, on: nil)
            try check(lib.placement?.asset == copy, "Drop not resolved")
            intent.removeValue(forKey: "sourcePath")
            intent.merge(try lib.source(copy)) { _,new in new }
            let placed = await store.changeAsset("asset.place", intent)
            try check(placed.applied, placed.reason ?? "Transfer failed")
            try await reload()
            await lib.update(store)
            guard let path = placed.assetPath, let record = lib.records.first(where: { $0.item.path == path }) else { throw Failure("Missing transfer") }
            lib.hidden.insert(record.item.id)
            try check(store.files[path] == generator && store.files.count == 2, "Hide affected contents")
            let mcp = MCPWorkbenchBridge(store: store)
            let args: [String: MotifJSONValue] = ["action": .string("place"), "assetPath": .string(path), "definition": .string("sparks"),
                "start": .number(3), "end": .number(5), "layerId": .string("dawn"), "args": .array([.number(5)])]
            let before = store.draft.version
            let decision = try jsonResult(await mcp.callTool(name: "motif_asset_library", arguments: args.merging(["dryRun": .bool(true)]) { $1 }))
            guard let digest = decision["digest"] as? String, before == store.draft.version else { throw Failure("Plan \(decision)") }
            let receipt = try jsonResult(await mcp.callTool(name: "motif_asset_library", arguments: args.merging(["planDigest": .string(digest)]) { $1 }))
            try check(receipt["applied"] as? Bool == true, "MCP placement \(receipt)")
            try await reload()
            try check(await store.saveProject(), "Save placed component")
            try check(await store.closeProject(), "Close")
            try manager.moveItem(at: lib.personal.directory, to: outside.appending(path: "closed"))
            try check(await store.openProject(url: target), "Reopen with shelf unavailable")
            try await reload()
            try check(lib.hidden.contains(record.item.id), "List-only removal lost")
            let detached = outside.appending(path: "plain")
            try manager.createDirectory(at: detached, withIntermediateDirectories: false)
            for path in ["scene.js", "assets"] { try manager.copyItem(at: target.appending(path: path), to: detached.appending(path: path)) }
            try check(await store.openProject(url: detached), "Reopen without metadata")
            try await reload()
            await store.seek(to: 3.25)
            let n: Int = try await read("return document.querySelectorAll('circle').length")
            try check(n == 8 && !store.files.values.contains(where: { $0.contains(outside.path) || $0.contains(".motif/") }),
                      "External dependency or missing members")
            return
        }
        let result = await store.changeAsset("asset.place", intent)
        guard result.applied, let path = result.assetPath else { throw Failure("Place generator \(result.reason ?? "")") }
        try await reload()
        try check(store.files[path] == generator && store.placements.count == 1, "Generator not preserved")
        await store.undo()
        try await reload()
        try check(store.files == baseline && !store.draft.canUndo, "Import separated from placement")
        await store.redo()
        try await reload()
        intent.removeValue(forKey: "sourcePath")
        intent["assetPath"] = .string(path)
        intent["layerId"] = .string("dawn")
        intent["start"] = .number(3)
        intent["end"] = .number(6)
        intent["y"] = .number(19)
        intent["args"] = .array([.number(5)])
        let second = await store.changeAsset("asset.place", intent)
        try check(second.applied, second.reason ?? "Re-use failed")
        try await reload()
        await store.seek(to: 3.25)
        let counts: [Int] = try await read("return ['evening','dawn'].map(id=>document.getElementById(id).children.length)")
        try check(counts == [3,5] && store.placements.count == 2, "Member counts \(counts)")
        let assets = try await store.bridge!.assetCatalog().items.filter { $0.definition == "sparks" }
        try check(assets.count == 1 && assets.first?.uses.count == 2, "Bad catalog \(assets)")
        let params = await store.changeAsset("asset.configure", ["layerId": .string("evening"), "args": .array([.number(4)])])
        try check(params.applied, params.reason ?? "Instance argument failed")
        try await reload()
        let reused = store.files["scene.js"] ?? ""
        try check(store.files[path] == generator && reused.contains("sparks((time - 2) * 1 + 0, 4)") &&
                  reused.contains("sparks((time - 3) * 1 + 0, 5)"), "Edited shared definition or peer")
        let (_, member) = try await element("#evening circle:nth-of-type(2)")
        let edit = await store.changeProperty(layerId: member.id, key: "opacity", value: "0.42")
        try check(edit.applied, edit.reason ?? "Independent member not proven")
        try await reload()
        for time in [2.4, 3.8, 5.3] {
            await store.seek(to: time)
            let changed: [String] = try await read("""
              return [...document.querySelectorAll('circle')].flatMap(c=>+getComputedStyle(c).opacity < 0.9 ?
                [c.parentElement.id + ':' + [...c.parentElement.children].indexOf(c)] : [])
              """)
            try check(changed == (time < 5 ? ["evening:1"] : []) && store.files[path] == generator, "Member edit leaked \(changed)")
        }
        try check(await store.saveProject(), "Save component")
        try check(await store.openProject(url: root), "Reopen component")
        try await reload()
        for (t,n) in [(6.0,0), (5,5), (3,9), (2,4), (1.99,0)] {
            await store.seek(to: t)
            let count: Int = try await read("return document.querySelectorAll('circle').length")
            try check(count == n, "Expected \(n) after reopen, got \(count) at \(t)")
        }
    }
}

extension EditorRoundTripProbe {
    // Offline only. Decode the exported stream to verify actual samples.
    func transcode(_ args: [String]) throws {
        let task = Process()
        // Fixture generation and independent decoding use a full FFmpeg. The
        // editor under test must use its own bundled, reduced encoder.
        guard let tool = ProcessInfo.processInfo.environment["PATH"]?.split(separator: ":")
            .map({ URL(fileURLWithPath: String($0)).appending(path: "ffmpeg") })
            .first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else {
            throw Failure("Independent FFmpeg with lavfi is unavailable")
        }
        task.executableURL = tool
        task.arguments = ["-nostdin","-v","error","-n"] + args
        try task.run()
        task.waitUntilExit()
        try check(task.terminationStatus == 0, "FFmpeg failed \(args)")
    }

    func mediaRegression(_ name: String, outside: URL) async throws {
        store.isAudioMuted = true
        let host = NSWindow(contentRect: webView.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        host.ignoresMouseEvents = true
        host.contentView = webView
        defer { host.contentView = nil }
        func place(_ file: URL, id: String, start: Double, end: Double, x: Double = 0, volume: Double = 1) async throws {
            let result = await store.changeAsset("asset.place", [
                "sourcePath": .string(file.path), "start": .number(start), "end": .number(end),
                "offset": .number(0.25), "layerId": .string(id), "volume": .number(volume),
                "x": .number(x), "width": .number(160), "height": .number(90)
            ])
            try check(result.applied, "Place \(id) failed \(result.reason ?? "")")
            try await reload()
        }
        store.exportCustomFFmpegPath = URL(fileURLWithPath: "dist/ffmpeg/bin/ffmpeg").path
        store.exportWidth = 320
        store.exportHeight = 180
        store.exportFPS = .fps24
        if name == "libraryMedia" {
            let bogus = outside.appending(path: "corrupt.mp4")
            try Data("not a video".utf8).write(to: bogus)
            let before = store.draft.version
            let rejected = await store.changeAsset("asset.add", ["sourcePath": .string(bogus.path)])
            try check(!rejected.applied && store.draft.version == before && !store.draft.canUndo, "Invalid movie published")
            let file = outside.appending(path: "motion.mp4")
            try transcode(["-f","lavfi","-i","color=red:s=160x90:d=0.5:r=24","-f","lavfi","-i","color=blue:s=160x90:d=1.5:r=24",
                           "-filter_complex","[0:v][1:v]concat=n=2:v=1:a=0","-c:v","libx264","-movflags","+faststart",file.path])
            try await place(file, id: "videoLayer", start: 0.25, end: 1.25)
            for time in [0.9,0.3,0.65] {
                await store.seek(to: time)
                try check(store.frameSource != nil, "Video invalidated the current SVG frame")
                let info: [Double] = try await read("const v=document.querySelector('video');return v?[v.currentTime,v.readyState,v.error?.code||0]:[]")
                try check(info.count == 3 && abs(info[0] - time) < 0.035 && info[1] >= 2, "Wrong video seek \(info)")
                let shot = try await webView.takeSnapshot(configuration: nil)
                guard let data = shot.tiffRepresentation, let image = NSBitmapImageRep(data: data),
                      let pixel = image.colorAt(x: image.pixelsWide / 2, y: image.pixelsHigh / 2)?.usingColorSpace(.sRGB) else {
                    throw Failure("No media pixels")
                }
                try check(time < 0.5 ? pixel.redComponent > 0.8 : pixel.blueComponent > 0.8,
                          "Wrong video pixels \(pixel) at \(time)")
            }
            // Lose one seek on the newly created media element. The stage
            // must still reach the actual frame without playing or replacing
            // that element or evaluating frameSVG a second time.
            let armed: Bool = try await read("""
                const p=HTMLMediaElement.prototype, d=Object.getOwnPropertyDescriptor(p,'currentTime');
                Object.defineProperty(p,'currentTime',{...d,set(value) {
                    if(this.localName!=='video') return d.set.call(this,value);
                    Object.defineProperty(p,'currentTime',d);
                    window.interruptedVideo=this;
                }});
                return true
                """)
            await store.seek(to: 0.3)
            let recovered: Bool = try await read("""
                const v=document.querySelector('video');
                return !!v && v===window.interruptedVideo && v.paused && !v.seeking &&
                    v.readyState>=2 && Math.abs(v.currentTime-.3)<.035
                """)
            try check(armed && recovered && store.frameSource != nil, "Did not restore the interrupted local video seek")
            await store.seek(to: 0.65)
            let one = store.files
            try await place(file, id: "secondMovie", start: 0.5, end: 1.5, x: 80)
            await store.seek(to: 0.9)
            guard let second = store.placements.first(where: { $0.label == "secondMovie" }) else {
                throw Failure("Second movie not registered")
            }
            let both = store.files
            let move = await store.editTimeline(store.placementIntent("move", [second.id], delta: 0.125))
            try check(move.applied, move.reason ?? "Independent video move failed")
            try await reload()
            for time in [0.5, 0.625, 0.9, 1.25, 1.5, 1.625] {
                await store.seek(to: time)
                let times: [Double] = try await read("return [...document.querySelectorAll('video')].map(v=>v.currentTime)")
                var expected: [Double] = []
                if time < 1.25 { expected.append(time) }
                if time >= 0.625 && time < 1.625 { expected.append(time - 0.375) }
                try check(times.count == expected.count && zip(times, expected).allSatisfy { abs($0 - $1) < 0.035 },
                          "Moving a movie changed the wrong phase \(times) at \(time)")
            }
            // At the new in point the first copy has turned blue while the
            // second still shows red. Check both decoders in the output.
            store.inTime = 0.625
            store.outTime = 0.625 + 1.0 / 24
            let paired = outside.appending(path: "pair.mp4"), rawPair = outside.appending(path: "pair.rgb")
            _ = try await store.runExport(to: paired)
            // Sample the two interiors at native resolution. A two-pixel
            // YUV 4:2:0 scale would average their chroma into one sample.
            try transcode(["-i",paired.path,"-pix_fmt","rgb24","-f","rawvideo",rawPair.path])
            let colors = Array(try Data(contentsOf: rawPair))
            try check(colors.count == 320 * 180 * 3, "Expected one paired frame")
            let left = (90 * 320 + 80) * 3, right = (90 * 320 + 240) * 3
            try check(colors[left+2] > 190 && colors[left] < 45 && colors[right] > 190 && colors[right+2] < 45,
                      "Wrong frames at two source times \(colors[left...left+2]) \(colors[right...right+2])")
            await store.undo()
            try await reload()
            try check(store.files == both, "Movie timing undo changed one of its sources")
            await store.undo()
            try await reload()
            try check(store.files == one, "Movie copy undo changed the first video")
        } else {
            let a = outside.appending(path: "low.wav"), b = outside.appending(path: "high.wav")
            for (file, hz) in [(a,440),(b,880)] {
                try transcode(["-f","lavfi","-i","sine=frequency=\(hz):sample_rate=48000:duration=2",file.path])
            }
            let source = ["sourcePath": MotifJSONValue.string(a.path)]
            let sample = try await store.bridge!.assetPreview(source)
            let wave = try await sample.audioEnvelope()
            try check(abs(wave.duration - 2) < 0.01 && (wave.peaks.max() ?? 0) > 0.10, "No audio preview")
            let imported = await store.changeAsset("asset.add", source)
            try check(imported.applied, imported.reason ?? "Stage unplaced audio")
            try check(await store.saveProject(), "Save unplaced audio")
            try check(await store.closeProject(), "Close before offline test")
            let sidecar = root.appending(path: ".motif")
            try FileManager.default.moveItem(at: sidecar, to: outside.appending(path: "saved-state"))
            try check(await store.openProject(url: root), "Reopen unplaced audio")
            try await reload()
            try check(store.audioURL == nil, "Unplaced sound selected itself as BGM")
            try await place(a, id: "low", start: 0.25, end: 0.75, volume: 0.5)
            try await place(b, id: "high", start: 0.5, end: 1.25)
            try check(store.audioURL == nil, "Timeline asset replaced BGM")
            guard let low = store.placements.first(where: { $0.label == "low" }),
                  let high = store.placements.first(where: { $0.label == "high" }) else {
                throw Failure("No audio placement")
            }
            let original = store.files
            store.motion.lockedPlacements.insert(high.id)
            let refused = await store.editTimeline(store.placementIntent("move", [low.id], delta: 0.125, linked: [high.id]))
            try check(!refused.applied && store.files == original, "Locked linked sound caused a partial move")
            store.motion.lockedPlacements.remove(high.id)
            let move = await store.editTimeline(store.placementIntent("move", [low.id], delta: 0.125, linked: [high.id]))
            try check(move.applied, move.reason ?? "Audio move failed")
            try await reload()
            await store.seek(to: 0.5)
            let fragment: String = try await read("return document.querySelector('#low audio').getAttribute('src')")
            try check(fragment.contains("#t=0.375") && store.draft.media.map(\.start).sorted() == [0.375, 0.625],
                      "Audio offset or linked placement lost after move \(fragment)")
            await store.seek(to: 0.75)
            try check(store.frameSource != nil, "Audio invalidated the current SVG frame")
            let other: String = try await read("return document.querySelector('#high audio').getAttribute('src')")
            try check(other.contains("#t=0.375"), "Linked sound source time \(other)")
            await store.undo()
            try await reload()
            try check(store.files == original && store.draft.media.map(\.start).sorted() == [0.25, 0.5],
                      "Undo did not restore both sounds")
        }
        try check(!store.isPlaying, "No live playback during export")
        store.isAudioMuted = false
        store.inTime = 0.375
        store.outTime = 0.875
        let output = outside.appending(path: "cut.mp4")
        _ = try await store.runExport(to: output)
        try check(store.exportVerification?.valid == true, "Bad mp4")
        if name == "libraryMix" {
            let pcm = outside.appending(path: "mixed.f32")
            try transcode(["-i",output.path,"-map","0:a:0","-ar","48000","-ac","1","-f","f32le",pcm.path])
            let values = try Data(contentsOf: pcm).withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
            try check(values.count >= 23000, "Truncated mix \(values.count)")
            func amplitude(_ hz: Int, _ start: Int) -> Double {
                var a = 0.0, b = 0.0
                for i in 0..<3600 {
                    let angle = Double(i * hz) * 2 * Double.pi / 48000
                    a += Double(values[start+i]) * cos(angle)
                    b += Double(values[start+i]) * sin(angle)
                }
                return hypot(a,b)/1800
            }
            let data = [1000,9600,19300].map { [amplitude(440,$0),amplitude(880,$0)] }
            print("Offline tone levels \(data)")
            try check(data[0][0] > 0.025 && data[0][1] < 0.008 && data[1][0] > 0.025 &&
                      data[1][1] > data[1][0] * 1.6 && data[2][0] < 0.008 && data[2][1] > 0.05, "Wrong mixed samples \(data)")
        } else {
            let raw = outside.appending(path: "pixels.rgb")
            try transcode(["-i",output.path,"-vf","scale=1:1","-pix_fmt","rgb24","-f","rawvideo",raw.path])
            let pixels = Array(try Data(contentsOf: raw))
            try check(pixels.count == 36 && pixels[0] > 200 && pixels[35] > 200, "Wrong encoded frames \(pixels)")
        }
        store.exportFormat = .htmlReviewSingle
        let review = outside.appending(path: "review.html")
        _ = try await store.runExport(to: review)
        let source = try String(contentsOf: review, encoding: .utf8)
        try check(source.contains(name == "libraryMix" ? "data:audio/wav" : "data:video/mp4"), "Offline media missing")
        let offline = WKWebView(frame: webView.frame)
        host.contentView = offline
        offline.loadFileURL(review, allowingReadAccessTo: review)
        var ready = false
        for _ in 0..<90 {
            try await Task.sleep(for: .milliseconds(80))
            if (try? await offline.evaluateJavaScript("!!window.motionReview")) as? Bool == true {
                ready = true
                break
            }
        }
        guard ready else {
            let log = try? await offline.evaluateJavaScript("document.body.innerText.slice(-380)")
            throw Failure("Offline review failed \(String(describing: log))")
        }
        let checked = try await offline.callAsyncJavaScript("""
            const review=await window.reviewAnimation
            const slider=document.querySelector('#timeline')
            if (+slider.max - +slider.min !==11) return 'frame count '+ slider.min +' to '+slider.max
            if(!video){
                const bytes=Uint8Array.from(atob(review.audio.split(',')[1]), c=>c.charCodeAt(0))
                const buffer=await new OfflineAudioContext(2,24000,48000).decodeAudioData(bytes.buffer)
                if(Math.abs(buffer.duration-.5)>.001||buffer.getChannelData(0).every(v=>v===0))return 'unmixed audio'
            }
            for(const i of [10,0,8]){
                await window.motionReview.seekFrame(i + +slider.min)
                const doc=document.querySelector('iframe').contentDocument
                if(video){
                  const node=doc.querySelector('video')
                  if(!(node.readyState>=2 && Math.abs(node.currentTime-(.375+i/24))<.035))return 'media clock '+node?.currentTime
                }
            }
            return 'ok'
            """,arguments:["video":name=="libraryMedia"],contentWorld:.page)
        try check(checked as? String == "ok", "Detached review \(String(describing:checked))")
        host.contentView = webView
        store.isAudioMuted = true
        try check(await store.saveProject(), "Save timeline media")
        let plain = outside.appending(path: "plain")
        try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)
        for path in ["scene.js","assets"] { try FileManager.default.copyItem(at: root.appending(path: path), to: plain.appending(path: path)) }
        try check(await store.openProject(url: plain), "Reopen media")
        try await reload()
        try check(store.audioURL == nil && store.placements.count == (name == "libraryMix" ? 2 : 1), "BGM doubled or dropped media")
    }
}

extension EditorRoundTripProbe {
    private func verifySVGViewport(_ outside: URL) async throws {
        try await openModule(#"""
            export const duration=8
            export const frameSVG=t=>`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 800 400">
              <g id="holder" transform="translate(10 5) scale(1.25 .9) rotate(15)"><circle r="2"/></g>
            </svg>`
            """#)
        let file = outside.appending(path: "badge.svg")
        let source = #"""
            <svg xmlns="http://www.w3.org/2000/svg" width="100%" height="100%" viewBox="0 0 100 50">
              <style>:root { color: #ff3300 } #panel { opacity: .75 } [href="#panel"] { opacity: .4 }</style>
              <rect id="panel" width="100%" height="100%" fill="currentColor"/>
              <use href="#panel" opacity=".5"/>
            </svg>
            """#
        try source.write(to: file, atomically: true, encoding: .utf8)
        func verify() async throws -> [String] {
            await store.seek(to: 2)
            let boxes: [[Double]] = try await read("""
                const parent = document.getElementById('holder')
                return ['one','two'].map(id=>{
                  const rect = document.querySelector('#'+id+' rect'), b = rect.getBBox()
                  const use = document.querySelector('#'+id+' use'), paint = getComputedStyle(rect)
                  if (document.getElementById(use.getAttribute('href').slice(1)) !== rect ||
                      getComputedStyle(use).opacity !== '0.4') throw Error('sibling use')
                  if (paint.fill !== 'rgb(255, 51, 0)' || paint.opacity !== '0.75') throw Error('scope')
                  const m = parent.getScreenCTM().inverse().multiply(rect.getScreenCTM())
                  return [m.e,m.f,b.width*m.a,b.height*m.d].map(n=>Math.round(n*1e4)/1e4)
                })
                """)
            try check(boxes == [[7,11,50,25],[100,11,50,25]], "Responsive SVG used the stage viewport \(boxes)")
            let ids = ["one","two"].compactMap { store.findLayer(id: $0, in: store.layers)?.permanentId }
            try check(Set(ids).count == 2, "Two copies share an identity")
            return ids
        }
        for (id,x) in [("one",7.0),("two",100.0)] {
            await store.seek(to: 0) // Neither instance exists in the sampled DOM here.
            let result = await store.changeAsset("asset.place", [
                "parentId": .string("holder"), "layerId": .string(id), "sourcePath": .string(file.path),
                "start": .number(1), "end": .number(4), "x": .number(x), "y": .number(11),
                "width": .number(50), "height": .number(25)
            ])
            try check(result.applied, result.reason ?? "Responsive SVG refused")
            try await reload()
        }
        // These layers were never visited at the time of the explicit save.
        try check(store.currentTime == 0 && store.findLayer(id: "two", in: store.layers) == nil, "Expected a future placement")
        try check(await store.saveProject(), "Save viewport")
        let ledger = root.appending(path: ".motif/identities.json")
        let saved = try Data(contentsOf: ledger)
        let ids = try await verify()
        try check(try Data(contentsOf: ledger) == saved, "Seeking must not publish auxiliary records")
        try check(try String(contentsOf: file, encoding: .utf8) == source, "Changed the original SVG")
        try check(await store.openProject(url: root), "Reopen viewport")
        try await reload()
        try check(try await verify() == ids, "Responsive SVG identity changed on reopen")
    }

    private func verifyComponent(_ outside: URL) async throws {
        let host = NSWindow(contentRect: webView.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        host.ignoresMouseEvents = true
        defer { host.contentView = nil }
        // The card deliberately has an opaque origin. Compare actual pixels,
        // without granting access to the sandboxed document's DOM.
        func cardColor(in view: WKWebView, review: Bool) async throws -> NSColor {
            host.contentView = view
            let result = try await view.callAsyncJavaScript("""
              const scene=review?document.querySelector('iframe'):null
              const picture=scene?.getBoundingClientRect()
              const win=scene?.contentWindow ?? window
              const r=win.document.querySelector('#evening iframe[sandbox]').getBoundingClientRect()
              return [((picture?.left??0)+(r.left+.75*r.width)*(picture?.width??innerWidth)/win.innerWidth)/innerWidth,
                      ((picture?.top??0)+(r.top+.82*r.height)*(picture?.height??innerHeight)/win.innerHeight)/innerHeight]
              """, arguments: ["review":review], contentWorld:.page)
            guard let point = result as? [Double], point.count == 2, point.allSatisfy({ (0..<1).contains($0) }) else {
                throw Failure("Card not visible \(String(describing:result))")
            }
            var color: NSColor?
            for _ in 0..<20 {
                try await Task.sleep(for:.milliseconds(60))
                let snap = try await view.takeSnapshot(configuration:nil)
                guard let data = snap.tiffRepresentation, let image = NSBitmapImageRep(data:data) else { continue }
                color = image.colorAt(x:Int(Double(image.pixelsWide)*point[0]),
                                      y:Int(Double(image.pixelsHigh)*point[1]))?.usingColorSpace(.sRGB)
                if let color, color.redComponent > 0.75, (0.14..<0.4).contains(color.greenComponent),
                   color.blueComponent < 0.16 { return color }
            }
            throw Failure("Card color in \(review ? "offline review" : "preview") at \(point): \(String(describing:color))")
        }
        let preview = try await cardColor(in:webView,review:false)
        store.exportFormat = .htmlReviewSingle
        let file = outside.appending(path:"review.html")
        _ = try await store.runExport(to:file)
        let offline = WKWebView(frame:webView.frame)
        host.contentView = offline
        offline.loadFileURL(file, allowingReadAccessTo:file)
        for _ in 0..<100 {
            try await Task.sleep(for:.milliseconds(60))
            if (try? await offline.evaluateJavaScript("!!window.motionReview")) as? Bool == true { break }
        }
        _ = try await offline.callAsyncJavaScript("await motionReview.seek(2.25)", arguments:[:],contentWorld:.page)
        let review = try await cardColor(in:offline,review:true)
        try check(abs(preview.redComponent - review.redComponent) < 0.025 &&
                  abs(preview.greenComponent - review.greenComponent) < 0.025 &&
                  abs(preview.blueComponent - review.blueComponent) < 0.025, "CSS diverged from preview")
    }
}

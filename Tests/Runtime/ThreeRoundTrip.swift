import AppKit
import MotifCore
import WebKit

extension EditorRoundTripProbe {
    // Exercise an ordinary, independently runnable project with its own
    // unmodified Three distribution. No vendored runtime or app dependency.
    static var threeCases: [String] {
        ProcessInfo.processInfo.environment["MOTIF_TEST_THREE_ROOT"] == nil ? [] : ["threeScene","threeAwait","threeAwaitNonce","threeClone","threeLong","threeOutput","threeMCP","threeContext","threeGuard","threeVisibility","threeNamed","threeNamedMotion","threeNamedPrimitive","threeProperties","threeMaterials","threeMotion","threeMonitor","threeUnresolved","threePrimitive","threeTexture","threeGLTF","threeGLB"]
    }

    func threeRegression(_ name: String) async throws {
        guard let path = ProcessInfo.processInfo.environment["MOTIF_TEST_THREE_ROOT"] else {
            throw Failure("Point MOTIF_TEST_THREE_ROOT at a local installation of three")
        }
        let host = NSWindow(contentRect: webView.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        host.ignoresMouseEvents = true
        host.contentView = webView
        defer { host.contentView = nil }
        let fs = FileManager.default
        let project = URL(fileURLWithPath: "Tests/Runtime/Three")
        let library = URL(fileURLWithPath: path).appending(path: "build")
        try fs.createDirectory(at: root.appending(path: "lib"), withIntermediateDirectories: false)
        for file in ["index.html","studio.js"] {
            try fs.copyItem(at: project.appending(path: file), to: root.appending(path: file))
        }
        let compressed = fs.fileExists(atPath: library.appending(path: "three.module.min.js").path)
        let suffix = compressed ? ".min.js" : ".js"
        for file in ["three.module"+suffix,"three.core"+suffix] {
            try fs.copyItem(at: library.appending(path: file), to: root.appending(path: "lib/" + file))
        }
        if !compressed || name.hasPrefix("threeNamed") {
            let file = root.appending(path: "studio.js")
            var source = try String(contentsOf:file,encoding:.utf8)
                .replacingOccurrences(of:"three.module.min.js",with:"three.module"+suffix)
            if name.hasPrefix("threeNamed") {
                let symbols = Set(source.matches(of: /THREE\.([a-zA-Z0-9_]+)/).map { String($0.1) })
                source = source.replacingOccurrences(of: "* as THREE",with: "{ "+symbols.sorted().joined(separator:", ")+" }")
                    .replacingOccurrences(of:"THREE.",with:"")
            }
            try source.write(to: file, atomically: true, encoding: .utf8)
        }
        if ["threeGLTF","threeGLB"].contains(name) {
            for script in ["loaders/GLTFLoader.js","utils/BufferGeometryUtils.js"] {
                let source = library.deletingLastPathComponent().appending(path: "examples/jsm/" + script)
                let target = root.appending(path: "lib/" + script)
                try fs.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                // Resolve the two official add-on imports using this test
                // project's own relative module path, without a CDN.
                let text = try String(contentsOf: source, encoding: .utf8)
                try text.replacingOccurrences(of: "from 'three'", with: "from '../three.module"+suffix+"'")
                    .write(to: target, atomically: true, encoding: .utf8)
            }
            let scene = root.appending(path: "studio.js")
            let source = try String(contentsOf: scene, encoding: .utf8)
            try ("import {GLTFLoader} from './lib/loaders/GLTFLoader.js';\n" + source)
                .write(to: scene, atomically: true, encoding: .utf8)
        }
        if name.hasPrefix("threeAwait") {
            let html = root.appending(path: "index.html")
            let markup = try String(contentsOf: html, encoding:.utf8)
            let restricted = name == "threeAwaitNonce"
            let policy = restricted ? "'nonce-YWJjZGVmZ2g='" : "'self' motif:"
            try markup.replacingOccurrences(of:"<head>",with:#"<head><meta http-equiv="Content-Security-Policy" content="script-src \#(policy)">"#)
                .replacingOccurrences(of:"<script ",with:#"<script nonce="YWJjZGVmZ2g=" "#)
                .replacingOccurrences(of:"./studio.js",with:"./studio.js?release=one#frame")
                .write(to:html, atomically:true, encoding:.utf8)
            let file = root.appending(path: "studio.js")
            let source = try String(contentsOf: file, encoding: .utf8)
            let extra = restricted ? "" : "export function then(resolve) { window.initCount++; resolve(null) }"
            let wait = """
            window.initCount = (window.initCount || 0) + 1
            \(extra)
            await new Promise(resolve => setTimeout(resolve, 410))
            """
            try source.replacingOccurrences(of: "function draw(time)", with: wait + "\nfunction draw(time)")
                .replacingOccurrences(of: "duration:10", with: "duration:17")
                .write(to: file, atomically:true, encoding:.utf8)
        }
        if name == "threeLong" {
            let file = root.appending(path: "studio.js")
            let source = try String(contentsOf: file, encoding: .utf8)
            try source.replacingOccurrences(of: "(time - 0.25) * 1.5", with: "time")
                .replacingOccurrences(of: "[0,1.5,3]", with: "[0,1800,2100]")
                .replacingOccurrences(of: "InterpolateSmooth", with: "InterpolateDiscrete")
                .replacingOccurrences(of: "\"Turn\", 3", with: "\"Turn\", 2100")
                .replacingOccurrences(of: "time < 7", with: "time < 2150")
                .replacingOccurrences(of: "duration:10", with: "duration:2200")
                .write(to: file, atomically: true, encoding: .utf8)
        }
        if name == "threeClone" {
            let file = root.appending(path: "studio.js")
            let source = try String(contentsOf: file, encoding: .utf8)
            try source.replacingOccurrences(of: "night.add(disk);", with:
                "night.add(disk); const spare = sun.clone(); night.add(spare);")
                .replacingOccurrences(of: "if (time < 7)", with: "if (time < 3.28 || time >= 3.87)")
                .write(to: file, atomically: true, encoding: .utf8)
        }
        if name == "threeGuard" {
            let file = root.appending(path: "studio.js")
            let source = try String(contentsOf:file,encoding:.utf8)
            try source.replacingOccurrences(of: "orbit.add(fleck);", with: "orbit.add(fleck); fleck.onBeforeRender = () => {};")
                .write(to: file, atomically:true, encoding:.utf8)
        }
        if name == "threeUnresolved" {
            let file = root.appending(path: "studio.js")
            let source = try String(contentsOf: file, encoding: .utf8)
            try source.replacingOccurrences(of: "if (time < 7)", with: "renderer.render(night,flat); if (time < 7)")
                .write(to: file, atomically: true, encoding: .utf8)
        }
        let start = Date()
        try check(await store.openProject(url: root), "Open studio")
        try await reload()
        try check(store.entry == "index.html", "Unexpected 3D entry \(store.entry)")
        await store.seek(to: 1.25)
        let state: [Int] = try await read("return [glass.width,glass.height,Number(!!glass.getContext('webgl2'))]")
        try check(state == [640,360,1], "No actual GL context \(state)")
        guard let canvas = store.findLayer(id: "glass", in: store.layers),
              let label = store.findLayer(id: "caption", in: store.layers) else {
            throw Failure("Missing HTML layers \(store.layers.map(\.id))")
        }
        try check(label.isHTML && canvas.isHTML, "No mixed DOM")
        print("Three runtime ready", Date().timeIntervalSince(start), "s")
        if name == "threeUnresolved" {
            store.selectLayer(canvas.id, jumpToSource: false)
            try check(store.threeView.warning != nil && store.threeView.camera == nil && store.threeView.preview == nil,
                      "Multiple passes picked a camera")
            return
        }
        try check(!canvas.children.isEmpty, "No presented three scene under canvas \(canvas.cameraWarning ?? "")")
        let sun = try object("sun"), moon = try object("moon"), camera = try object("lens")
        try check(sun.three?.label == moon.three?.label && sun.permanentId != moon.permanentId &&
                  sun.persistentIdentity != nil && sun.three?.world[12] == -1.25 &&
                  camera.three?.projection?.count == 16 && camera.three?.camera == true,
                  "Identity, matrix or projection failed")
        if name.hasPrefix("threeAwait") {
            let runs: Int = try await read("return window.initCount || 0")
            try check(runs == 1 && store.duration == 17 && moon.three?.values["rotation.x"] == 0.625,
                      "Async module ran \(runs) times, duration \(store.duration), moon \(String(describing:moon.three?.values["rotation.x"]))")
            try await property("sun", "position.x", "-1.625")
            try check(try object("sun").three?.world[12] == -1.125 && object("moon").three?.values["rotation.x"] == 0.625,
                      "Async scene reload lost the current seek")
            return
        }
        if name == "threeLong" {
            let t = 1800.0 + 1.0 / 60.0
            let key = "rotation.y"
            await store.seek(to: t)
            let owner = try object("sun")
            guard let track = store.tracks(for: owner, key: key).first else { throw Failure("No long clip") }
            let change = await store.editAnimationKeyframe(action: "upsert", layerId: owner.id, propertyKey: key,
                mechanism: .threeKeyframes, time: t, value: "1.25", expectedTrack: track)
            try check(change.applied, change.reason ?? "Long clip upsert")
            try await reload()
            for (time, value) in [(1800.0,0.75), (t,1.25), (Double(Float(t)),1.25), (t+1.0/60,1.25)] {
                await store.seek(to: time)
                let current = try object("sun")
                try check(current.three?.values[key] == value && store.tracks(for: current, key: key).first?.keyframes.count == 4,
                          "Distinct native stop lost at \(time)")
            }
            return
        }
        let properties = try await store.bridge!.inspectProperties(layerId: sun.id, svgAttrs: [:], computedStyles: [:])
        if name == "threeClone" {
            let version = store.draft.version
            for (key, value) in [("position.x","1.2"), ("material.color","#125544")] {
                let option = properties.properties.first { $0.propertyKey == key }
                let result = await store.changeProperty(layerId: sun.id, key: key, value: value, confirmShared: false)
                try check(option?.capabilities.modify != true && !result.applied && !store.canUndo &&
                          store.draft.version == version, "An unseen clone inherited a change to \(key)")
            }
            try await property("moon", "position.x", "1.3")
            return
        }
        guard let x = properties.properties.first(where: { $0.propertyKey == "position.x" }), x.capabilities.modify else {
            throw Failure("No 3D property plan \(properties.properties.map { $0.reason ?? $0.currentValue })")
        }
        if name == "threeNamedPrimitive" { return try await spatialAssets("threePrimitive") }
        if ["threePrimitive","threeTexture","threeGLTF","threeGLB"].contains(name) {
            return try await spatialAssets(name)
        }
        if name == "threeOutput" { return try await spatialOutput() }
        if name == "threeGuard" {
            let mcp = MCPWorkbenchBridge(store: store)
            let before = store.draft.version
            let target: [String: MotifJSONValue] = ["layerId":.string(sun.id)]
            let hide = await mcp.callTool(name:"motif_set_layer_visibility",arguments:target)
            try check(try hide.isError && object("sun").visible && store.visibilityOverrides.isEmpty,
                      "Unrenderable isolation reported success \(hide)")
            let solo = await mcp.callTool(name:"motif_set_layer_solo",arguments:["layerId":.string(try object("fleck").id)])
            try check(try solo.isError && object("moon").visible && store.soloLayerId == nil && store.draft.version == before,
                      "Unrenderable solo remained active")
            store.selectLayer(sun.id,jumpToSource:false)
            store.threeView.detach()
            await store.threeView.pending?.value
            try check(store.threeView.attached && store.threeView.warning != nil, "No reason for failed free view")
            return
        }
        if name == "threeMCP" {
            let mcp = MCPWorkbenchBridge(store:store)
            store.selectLayer(label.id,jumpToSource:false)
            let base = store.files
            store.autoUpdate = false
            var request: [String:MotifJSONValue] = ["layerId":.string(moon.permanentId),
                "propertyKey":.string("material.color"), "value":.string("#225577")]
            let preview = try jsonResult(await mcp.callTool(name:"motif_plan_edit",arguments:request))
            let gui = try await store.inspectPropertyEdit(layer:moon,key:"material.color",value:"#225577",
                                                           target:.inspector,scope:nil)
            try check(gui.digest == preview["digest"] as? String && gui.needsScopeConfirmation == true &&
                      gui.scopeInfo?.affectedObjects.count == 2, "GUI/MCP disagreement on shared material")
            request["scope"] = .string("local")
            let local = try jsonResult(await mcp.callTool(name:"motif_plan_edit",arguments:request))
            guard let digest = local["digest"] as? String else { throw Failure("Missing plan") }
            request["planDigest"] = .string(digest)
            await store.seek(to:1.375)
            let stale = try jsonResult(await mcp.callTool(name:"motif_set_property",arguments:request))
            try check(stale["applied"] as? Bool == false && store.files == base &&
                      !store.draft.canUndo && store.selectedLayerId == label.id,"Stale material applied")
            store.errorBanner = nil
            request.removeValue(forKey:"planDigest")
            let again = try jsonResult(await mcp.callTool(name:"motif_plan_edit",arguments:request))
            guard let fresh = again["digest"] as? String else { throw Failure("Missing new plan") }
            request["planDigest"] = .string(fresh)
            let value = try jsonResult(await mcp.callTool(name:"motif_set_property",arguments:request))
            try check(value["applied"] as? Bool == true && store.selectedLayerId == label.id,
                      "MCP changed selection or missed confirmed local target \(value)")
            await store.manualRefreshStage()
            try await reload()
            await store.seek(to:1.25)
            guard let spin = store.tracks(for:try object("sun"),key:"rotation.y").first else { throw Failure("Track missing") }
            let motion = try jsonResult(await mcp.callTool(name:"motif_edit_keyframe",arguments:[
                "layerId":.string(sun.id),"mechanism":.string("threeKeyframes"),"trackId":.string(spin.id),
                "propertyKey":.string(spin.propertyKey),"action":.string("upsert"),"value":.string("1.25")]))
            try check(motion["applied"] as? Bool == true, "Three key \(motion)")
            await store.manualRefreshStage()
            try await reload()
            await store.seek(to:3.25)
            try check(try object("moon").three?.values["material.color"] == 0x225577 &&
                      object("fleck").three?.values["material.color"] == 0x5bcaed &&
                      object("sun").three?.values["rotation.y"] == 1.25, "MCP changed the wrong consumer")
            let container = try object("rig")
            var insert:[String:MotifJSONValue] = ["action":.string("place"),"parentId":.string(container.id),
                "layerId":.string("seal"), "primitive":.string("sphere"),"start":.number(1.5),
                "end":.number(5),"depth":.number(1),"width":.number(0.6),"z":.number(0.5),"dryRun":.bool(true)]
            let decision = try jsonResult(await mcp.callTool(name:"motif_asset_library",arguments:insert))
            guard let plan = decision["digest"] as? String else { throw Failure("No geometry plan") }
            insert["planDigest"] = .string(plan)
            insert["dryRun"] = .bool(false)
            let added = try jsonResult(await mcp.callTool(name:"motif_asset_library",arguments:insert))
            try check(added["applied"] as? Bool == true,"Sphere not added")
            await store.manualRefreshStage()
            try await reload()
            let sphere = try object("seal")
            try check(sphere.three?.geometry == "SphereGeometry" && sphere.parentId == container.id &&
                      sphere.three?.values["position.z"] == 0.5, "Wrong parent or geometry")
            return
        }
        if name == "threeContext" {
            let mcp = MCPWorkbenchBridge(store: store)
            let result = await mcp.callTool(name:"motif_select_layer",arguments:["layerId":.string(sun.id)])
            let commands = store.layerCommands(for:sun)
            guard let select = commands.first(where:{ $0.title == "选择作品摄影机" })?.run else {
                throw Failure("Spatial menu missing \(commands.map(\.title))")
            }
            try check(!result.isError && result.content.first?.text.contains("\"attached\":true") == true,
                      "Selection missing camera evidence")
            select()
            for _ in 0..<40 where store.selectedLayerId != camera.id { try await Task.sleep(for:.milliseconds(10)) }
            try check(store.selectedLayerId == camera.id && store.threeView.attached,"Wrong active camera")
            let monitor = store.threeView
            guard let render = monitor.render else { throw Failure("Missing free view renderer") }
            var renders = 0
            monitor.render = { view in
                renders += 1
                try await Task.sleep(for:.milliseconds(15))
                return try await render(view)
            }
            monitor.detach()
            for _ in 0..<15 {
                monitor.navigate(yaw:0.015,pitch:0.02,panX:0,panY:0,zoom:0)
                try await Task.sleep(for:.milliseconds(1))
            }
            await monitor.pending?.value
            guard let free = monitor.preview?.tiffRepresentation else { throw Failure("No free view") }
            try check(renders < 6 && abs(monitor.navigation.pitch - 0.30) < 1e-8, "Orbit updates \(renders)")
            await store.setLayerVisibilityAsync(sun.id,visible:false)
            await monitor.pending?.value
            try check(monitor.preview?.tiffRepresentation != free && !monitor.attached,"Free isolation was stale")
            let context = await store.canvasCommands(x:0.36,y:0.54)
            try check(store.dirty == false && !context.isEmpty, "Free context or view changed source")
            return
        }
        if name == "threeVisibility" {
            let before = store.draft.version
            let original = try await webView.takeSnapshot(configuration:nil)
            await store.setLayerVisibilityAsync(sun.id,visible:false)
            try await Task.sleep(for:.milliseconds(60))
            let filtered = try await webView.takeSnapshot(configuration:nil)
            let hit = await store.hitTestCanvas(normX:0.36,normY:0.54,select:false)
            let report = await store.inspectRuntimeNodes(layerIds:[sun.id])
            try check(try !object("sun").visible && !hit.matchedLayerIds.contains(sun.id) &&
                      report?.nodes.first?.renderedVisible == false && filtered.tiffRepresentation != original.tiffRepresentation,
                      "Hidden mesh still presented \(hit.matchedLayerIds) \(String(describing:report))")
            await store.setLayerVisibilityAsync(sun.id,visible:true)
            await store.setLayerSoloAsync(sun.id)
            try check(try object("sun").visible && !object("moon").visible && object("rig").visible &&
                      store.findLayer(id:"caption",in:store.layers)?.visible == false,"3D solo projection")
            let stack = await store.hitTestCanvas(normX:0.36,normY:0.54,select:false)
            try check(stack.matchedLayerIds.contains(sun.id),"Solo hid its target")
            await store.setLayerSoloAsync(nil)
            try await Task.sleep(for:.milliseconds(60))
            let restored = try await webView.takeSnapshot(configuration:nil)
            try check(restored.tiffRepresentation == original.tiffRepresentation && before == store.draft.version,
                      "Visibility touched the author scene or history")
            return
        }
        if name == "threeMonitor" || name == "threeNamed" { return try await threeMonitor(canvas: canvas, label: label) }
        if name == "threeMotion" || name == "threeNamedMotion" { return try await threeAnimation() }
        if name == "threeProperties" {
            let base = store.files
            try await property("sun","position.x","-2.5")
            try check(try object("sun").three?.world[12] == -2 && object("moon").three?.values == moon.three?.values,
                      "Unselected object changed")
            await store.undo()
            try await reload()
            try check(store.files == base, "Three undo")
            await store.redo()
            try await reload()
            try await property("sun","scale.y","1.35")
            try await property("sun","rotation.z","0.3")
            try await property("key","intensity","2.5")
            try await property("lens","lookAt.y","0.2")
            try await property("lens","position.z","8.2")
            try await property("lens","fov","34")
            try check(try object("lens").three?.projection != camera.three?.projection, "No projection change")
            let code = store.files["studio.js"] ?? ""
            try check(!code.contains("motif") && code.contains("lens.lookAt(0, 0.2, 0)") && code.contains("1,1.35,1") &&
                      code.contains("sun.rotation.z = 0.3") && code.contains("PerspectiveCamera(34,16/9") &&
                      code.contains("moon.rotation.x = time / 2") && store.files["index.html"] == base["index.html"],
                      "Unexpected 3D writeback")
            try check(await store.saveProject(), "Save studio")
            try check(await store.openProject(url: root), "Reopen studio")
            try await reload()
            await store.seek(to: 1.25)
            try check(try object("sun").permanentId == sun.permanentId && object("lens").three?.values["fov"] == 34,
                      "Lost permanent identities or camera")
            return
        }
        if name == "threeMaterials" {
            let change = await store.changeProperty(layerId: moon.id, key: "material.color", value: "#da617a", confirmShared: false)
            try check(!change.applied && change.needsScopeConfirmation == true && change.scopeInfo?.affectedObjects.count == 2 &&
                      !store.draft.canUndo, "Unreviewed shared material \(change.reason ?? "")")
            try await property("moon","material.color","#da617a",scope:.local)
            try check(try object("moon").three?.material != object("fleck").three?.material &&
                      object("fleck").three?.values["material.color"] == 0x5bcaed, "Local material changed shared consumer")
            try await property("moon","material.color","#dd9977")
            await store.undo()
            try await reload()
            await store.undo()
            try await reload()
            try await property("moon","material.roughness","0.55",scope:.global)
            try check(try object("fleck").three?.values["material.roughness"] == 0.55 &&
                      object("sun").three?.values["material.roughness"] == 0.4,"Wrong material scope")
            return
        }
        await store.seek(to: 8.25)
        try check(try object("flat").three?.camera == true && object("flat").three?.kind == "OrthographicCamera",
                  "Orthographic pass missing")
        await store.seek(to: 0.5)
        try check(try object("sun").permanentId == sun.permanentId &&
                  object("sun").three?.values["rotation.y"] != sun.three?.values["rotation.y"],"Animation identity failed")
    }

    func threeMonitor(canvas: MotifLayer, label: MotifLayer) async throws {
        let monitor = store.threeView
        let key = "motif-monitor-\(UUID())"
        guard let defaults = UserDefaults(suiteName: key) else { throw Failure("Temporary preferences") }
        defer { defaults.removePersistentDomain(forName: key) }
        monitor.loadPreference(from: defaults)
        let sun = try object("sun")
        let before = store.files, revision = store.draft.version
        let pixels = try await webView.takeSnapshot(configuration: nil)
        store.selectLayer(canvas.id,jumpToSource:false)
        try check(monitor.attached && monitor.camera?.symbol == "lens" && monitor.preview == nil,
                  "Did not enter through the real camera")
        let original = monitor.camera
        store.selectLayer(sun.id,jumpToSource:false)
        let hit = await store.hitTestCanvas(normX:0.36,normY:0.54,select:false)
        try check(hit.matchedLayerIds.contains(sun.id), "Ray cast missed \(hit)")
        monitor.detach()
        await monitor.pending?.value
        guard let attached = monitor.preview?.tiffRepresentation else { throw Failure(monitor.warning ?? "No free observation") }
        monitor.navigate(yaw:0.58,pitch:0.32,panX:0.1,panY:0,zoom:0.25)
        await monitor.pending?.value
        guard let newView = monitor.preview?.tiffRepresentation else { throw Failure("No orbit") }
        try check(!monitor.attached && attached != newView, "Orbit did not change the 3D view")
        let angles = monitor.navigation
        store.selectLayer(try object("key").id,jumpToSource:false)
        try check(!monitor.attached && monitor.navigation == angles, "Child selection reset view")
        await store.seek(to: 1.5)
        await monitor.pending?.value
        try check(!monitor.attached && monitor.navigation == angles && original?.world == monitor.camera?.world &&
                  monitor.preview != nil, "Free view reset on seek")
        await store.seek(to: 1.25)
        await monitor.pending?.value
        let after = try await webView.takeSnapshot(configuration:nil)
        try check(pixels.tiffRepresentation == after.tiffRepresentation && store.files == before && store.draft.version == revision &&
                  !store.draft.canUndo, "Editing the observer changed composition or history")
        store.selectLayer(label.id, jumpToSource:false)
        try check(monitor.camera == nil && monitor.preview == nil, "2D selection retained free view")
        store.selectLayer(try object("sun").id,jumpToSource:false)
        try check(monitor.attached && monitor.navigation == .init(), "Reentry kept stale view")
        monitor.requestAutomatic(false)
        try check(monitor.needsConfirmation && monitor.automatic, "Preference changed without confirmation")
        monitor.confirmDisable(false)
        try check(monitor.automatic, "Cancel did not retain automatic attachment")
        monitor.requestAutomatic(false)
        monitor.confirmDisable(true)
        monitor.loadPreference(from:defaults)
        store.selectLayer(nil)
        store.selectLayer(try object("lens").id,jumpToSource:false)
        await monitor.pending?.value
        try check(!monitor.automatic && !monitor.attached && !monitor.needsConfirmation && monitor.preview != nil, "Disable did not persist")
        monitor.attach()
        try check(monitor.attached && !monitor.automatic, "Manual attachment unavailable")
        monitor.requestAutomatic(true)
        monitor.detach()
        await store.seek(to: 8.1)
        store.selectLayer(try object("flat").id,jumpToSource:false)
        try check(monitor.attached && monitor.camera?.kind == "OrthographicCamera", "Scene switch did not attach")
        monitor.detach()
        await monitor.pending?.value
        try check(monitor.preview != nil, monitor.warning ?? "No orthographic detached projection")
        monitor.attach()
        try check(monitor.preview == nil && store.files == before, "Manual return changed source")
    }

    func threeAnimation() async throws {
        await store.seek(to: 3.25)
        let key = "rotation.y"
        func track(_ name: String, _ property: String) throws -> AnimationTrack {
            let owner = try object(name)
            let list = store.tracks(for: owner, key: property)
            guard list.count == 1, let current = list.first, current.mechanism == .threeKeyframes,
                  current.editable else {
                throw Failure("No singular editable track for \(name).\(property) \(list.map(\.displayName)) \(owner.three?.mixers ?? [])")
            }
            return current
        }
        let sun = try object("sun")
        let rotation = try track("sun",key)
        try check(rotation.phase?.sourceTime == 1.5 && rotation.keyframes.count == 3, "Wrong loop phase")
        try check(rotation.timelineSeconds(forSource: 1.5) == 3.25 && rotation.sourceSeconds(at: 1.25) == 1.5,
                  "Linear time replaced the active loop")
        let sample = await store.evaluateObservedTrack(trackId:rotation.id,atSeconds:2.75)
        try check(sample != nil && store.currentTime == 3.25 && store.selectedTrackId == nil,
                  "Offline observation missing or selection moved")
        let hidden = await store.evaluateObservedTrack(trackId:rotation.id,atSeconds:8)
        try check(hidden == nil && store.currentTime == 3.25, "Reported a stopped scene")
        let expected = try KeyframeEvaluator.evaluate(keys:rotation.keyframes,at:.fromSeconds(0.75))
            .map { result -> Double in
                if case .scalar(let value) = result { return value }
                throw Failure("Expected a scalar")
            }
        guard let expected, let sample, let observed = Double(sample.valueString) else { throw Failure("Expected native curve") }
        try check(abs(expected-observed) < 0.0001, "Wrong native curve \(observed) vs \(expected)")
        await store.selectTimelineTrack(rotation,key:rotation.keyframes[1],jump:true)
        try check(store.currentTime == 3.25 && store.selectedTrackId == rotation.id, "Jump selected the wrong loop")
        let initial = store.files["studio.js"] ?? ""
        let change = await store.editAnimationKeyframe(action: "upsert", layerId: sun.id, propertyKey: key,
            mechanism: .threeKeyframes, time: 3.25, value: "1.125", expectedTrack: rotation)
        try check(change.applied, "Repeated stop \(change.reason ?? "")")
        try await reload()
        try check(store.files["studio.js"] == initial.replacingOccurrences(of: "0,0.75,2.5", with: "0,1.125,2.5"),
                  "Unexpected rewrite of native track")
        await store.seek(to: 1.25)
        let revised = try track("sun",key)
        try check(try revised.id == rotation.id && object("sun").three?.values[key] == 1.125, "Wrong observed key")
        let smooth = await store.editAnimationKeyframe(action: "setInterpolation", layerId: sun.id, propertyKey: key,
            mechanism:.threeKeyframes, outInterp:.linear, expectedTrack: revised)
        try check(smooth.applied, smooth.reason ?? "Track interpolation")
        try await reload()
        await store.seek(to: 0.75)
        let linear = try track("sun",key)
        try check(try object("sun").three?.values[key] == 0.5625 && linear.keyframes.first?.outInterp == .linear, "Interpolation ignored")
        let extra = await store.editAnimationKeyframe(action: "upsert", layerId: sun.id, propertyKey: key, time:0.75,
            value:"0.9", expectedTrack:linear)
        try check(extra.applied, extra.reason ?? "Insert stop")
        try await reload()
        try check(try track("sun",key).keyframes.count == 4, "Missing stop")
        let camera = try object("lens")
        let move = await store.editAnimationKeyframe(action:"upsert", layerId:camera.id, propertyKey:"position.x",
            time:1.5,value:"2.5",valueType:"scalar")
        try check(move.applied, move.reason ?? "Animate camera")
        try await reload()
        let lens = try track("lens","position.x")
        try check(lens.keyframes.count == 2, "Wrong camera animation")
        await store.seek(to: 0.75)
        try check(try object("lens").three?.values["position.x"] == 1.75, "No animated camera at half time")
        let baseline = store.files
        let rejected = await store.editAnimationKeyframe(action:"upsert", layerId:try object("moon").id,
            propertyKey:"rotation.x", time:0.75,value:"4",valueType:"scalar")
        try check(!rejected.applied && store.files == baseline,"Programmatic movement lost")
        store.errorBanner = nil
        try check(await store.saveProject(), "Save native animation")
        try check(await store.openProject(url:root), "Reopen animations")
        try await reload()
        await store.seek(to: 3.25)
        try check(try track("sun",key).id == rotation.id && track("lens","position.x").id == lens.id &&
                  object("lens").three?.values["position.x"] == 2.5,"Animation failed to persist")
    }

    func object(_ name: String, line: Int = #line) throws -> MotifLayer {
        var layers = store.layers
        while let item = layers.popLast() {
            if item.three?.symbol == name { return item }
            layers += item.children
        }
        throw Failure("No presented object \(name) at line \(line), t=\(store.currentTime), \(store.statusMessage), \(store.diagnosticLogs.suffix(2).map(\.message))")
    }

    func property(_ name: String, _ key: String, _ value: String, scope: EditScopeChoice? = nil) async throws {
        let layer = try object(name)
        let trial = try await store.inspectPropertyEdit(layer: layer, key: key, value: value, target:.requested(nil), scope:scope)
        try check(trial.ok, trial.reason ?? "No plan for \(key)")
        let result = await store.changeProperty(layerId: layer.id, key: key, value: value, confirmShared: scope != nil,
                                                target: .requested(nil), scope: scope, reviewed: trial.digest)
        try check(result.applied, "\(name).\(key) · \(result.reason ?? "")")
        try await reload()
    }
}

extension EditorRoundTripProbe {
    func spatialAssets(_ name: String) async throws {
        let fs = FileManager.default
        let outside = root.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        try fs.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? fs.removeItem(at: outside) }
        let code = store.files
        let before = store.draft.version
        var input: [String:MotifJSONValue] = [
            "layerId": .string("piece-1"), "parentId": .string(try object("rig").permanentId),
            "start": .number(1), "end": .number(5), "x": .number(-0.25), "y": .number(-1.5), "z": .number(1)]
        if name == "threePrimitive" {
            input["primitive"] = .string("box")
        } else if name == "threeTexture" {
            let file = outside.appending(path: "pattern.png")
            input["sourcePath"] = .string(file.path)
            try Data("not an image".utf8).write(to: file)
            let invalid = await store.changeAsset("asset.place",input)
            try check(!invalid.applied && before == store.draft.version && store.draft.pendingAssets.isEmpty,
                      "Invalid image changed the workspace")
            store.errorBanner = nil
            try Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+j4ZkAAAAASUVORK5CYII=")!.write(to: file)
        } else {
            let binary = name == "threeGLB"
            let positions: [Float] = [-0.5,-0.5,0, 0.5,-0.5,0, 0,0.5,0]
            let bytes = positions.withUnsafeBytes { Data($0) }
            let file = outside.appending(path: binary ? "prism.glb" : "prism.gltf")
            let link = binary ? "" : #","uri":"data.bin""#
            var json = Data(#"""
              {"asset":{"version":"2.0"},"scene":0,"scenes":[{"nodes":[0]}],"nodes":[{"mesh":0,"name":"Prism"}],
               "meshes":[{"primitives":[{"attributes":{"POSITION":0}}]}],
               "accessors":[{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3","min":[-0.5,-0.5,0],"max":[0.5,0.5,0]}],
               "buffers":[{"byteLength":36\#(link)}],"bufferViews":[{"buffer":0,"byteOffset":0,"byteLength":36}]}
              """#.utf8)
            if binary {
                while json.count % 4 != 0 { json.append(0x20) }
                let header: [UInt32] = [0x46546c67,2,UInt32(json.count+bytes.count+28),UInt32(json.count),0x4e4f534a]
                let segment: [UInt32] = [UInt32(bytes.count),0x004e4942]
                try (header.withUnsafeBytes { Data($0) } + json + segment.withUnsafeBytes { Data($0) } + bytes).write(to: file)
            } else {
                try json.write(to:file)
                try bytes.write(to:outside.appending(path:"data.bin"))
            }
            input["sourcePath"] = .string(file.path)
        }
        if name == "threeGLTF" || name == "threeGLB" {
            let staged = try await store.bridge!.assetPreview(input)
            let image = try await OffscreenWKRenderer.previewAsset(staged)
            try check(staged.files["studio.js"] == nil && image.size.width == 640 &&
                      store.draft.version == before && store.draft.pendingAssets.isEmpty, "Model preview exposed the author entry")
        }
        let imported = await store.changeAsset("asset.place",input)
        let expected = name == "threePrimitive" ? 0 : name == "threeGLTF" ? 2 : 1
        try check(imported.applied && store.draft.pendingAssets.count == expected,
                  "Asset \(name) failed \(imported.reason ?? store.statusMessage)")
        try await reload()
        await store.seek(to: 1.25)
        let item = try object("piece_1")
        try check(item.three?.label == "piece-1" && item.visible && item.three?.world[12] == 0.25 &&
                  item.three?.world[14] == 1 && item.persistentIdentity != nil, "Wrong placement")
        switch name {
        case "threePrimitive": try check(item.three?.geometry == "BoxGeometry", "Missing box")
        case "threeTexture": try check(item.three?.texture != nil && item.three?.geometry == "PlaneGeometry", "Missing map")
        default:
            let mesh = item.children.first?.children.first
            try check(mesh?.three?.geometry != nil && mesh?.three?.label == "Prism" &&
                      mesh?.three?.source?.hasSuffix("#nodes/0") == true, "No GLTF node and provenance")
        }
        await store.seek(to: 0.999)
        try check(try !object("piece_1").visible, "Before in point")
        await store.seek(to: 5)
        try check(try !object("piece_1").visible, "Past out point")
        await store.undo()
        try await reload()
        try check(store.files == code && store.draft.pendingAssets.isEmpty, "3D assets escaped undo")
        await store.redo()
        try await reload()
        await store.seek(to: 2)
        try check(store.draft.pendingAssets.count == expected, "Asset redo")
        try await property("piece_1","position.y","-1.875")
        guard let placement = store.placement(for: try object("piece_1")) else { throw Failure("Missing 3D timing") }
        try check(placement.start == 1 && placement.end == 5 && store.livePlacementRoots([placement.id])[placement.id]?.permanentId == item.permanentId, "3D timeline ownership")
        if name == "threePrimitive" || name == "threeGLTF" {
            let moved = await store.editTimeline(store.placementIntent("move",[placement.id],delta:0.5))
            try check(moved.applied, moved.reason ?? "Move spatial object")
            try await reload()
            await store.seek(to: 1.25)
            try check(try !object("piece_1").visible && store.placement(for:object("piece_1"))?.id == placement.id,"Wrong moved in point")
            await store.seek(to: 1.5)
            try check(try object("piece_1").visible, "Missed moved edge")
            let trimmed = await store.editTimeline(store.placementIntent("trimEnd",[placement.id],at:3.5))
            try check(trimmed.applied, trimmed.reason ?? "Trim spatial object")
            try await reload()
            await store.seek(to: 3.5)
            try check(try !object("piece_1").visible, "Moved end should be exclusive")
        }
        try check(await store.saveProject(), "Save 3D assets")
        try fs.removeItem(at:outside)
        try check(await store.openProject(url:root), "Reopen \(name)")
        try await reload()
        await store.seek(to: 3)
        try check(try object("piece_1").permanentId == item.permanentId &&
                  object("piece_1").three?.world[13] == -1.875, "3D reference did not survive reopen")
        if name != "threePrimitive" {
            try fs.createDirectory(at: outside, withIntermediateDirectories: true)
            try await spatialReview(outside: outside, name: name)
            guard let path = imported.assetPath else { throw Failure("Lost staged path") }
            let single = store.files
            input["sourcePath"] = nil
            input["assetPath"] = .string(path)
            input["parentId"] = .string(try object("rig").permanentId)
            input["layerId"] = .string("piece-2")
            input["x"] = .number(1.25)
            let second = await store.changeAsset("asset.place", input)
            try check(second.applied && second.assetPath == path && store.draft.pendingAssets.isEmpty,
                      second.reason ?? "Could not reuse a model or texture")
            try await reload()
            let pair = store.files
            let first = try object("piece_1"), copy = try object("piece_2")
            try check(first.permanentId == item.permanentId && first.permanentId != copy.permanentId,
                      "Two placements share an identity")
            if name != "threeTexture" {
                let a = first.children.first?.children.first, b = copy.children.first?.children.first
                try check(a?.three?.label == "Prism" && b?.three?.label == "Prism" && a?.permanentId != b?.permanentId,
                          "Loaded nodes collapsed")
            }
            let catalogue = try await store.bridge!.assetCatalog().items.first { $0.path == path }
            try check(catalogue?.uses.count == 2, "Wrong model consumers")
            try await property("piece_2", "position.x", "1.625")
            let movedPair = store.files
            await store.undo()
            try await reload()
            try check(store.files == pair, "Undo changed original model")
            await store.undo()
            try await reload()
            try check(store.files == single, "Undo removed shared resource")
            await store.redo()
            try await reload()
            await store.redo()
            try await reload()
            try check(store.files == movedPair, "Lost model edit after redo")
            try check(await store.saveProject(), "Save two models")
            try check(await store.openProject(url:root), "Reopen two models")
            try await reload()
            await store.seek(to: 3)
            let a = try object("piece_1"), b = try object("piece_2")
            try check(a.three?.world[12] == 0.25 && a.three?.world[13] == -1.875 && b.three?.world[12] == 2.125 &&
                      a.permanentId == first.permanentId && b.permanentId == copy.permanentId, "Model changes leaked or rebound")
        }
    }
}

extension EditorRoundTripProbe {
    func spatialReview(outside: URL, name: String) async throws {
        // Read synchronously after the author's render, before presentation
        // clears the drawing buffer. No editor camera or layer markers needed.
        let digest = """
            const canvas = win.document.getElementById('glass'), gl = canvas.getContext('webgl2')
            const data = new Uint8Array(canvas.width*canvas.height*4)
            return [2.5,0.8,3,2.5].map(t=>{
              win.__seek(t)
              gl.readPixels(0,0,canvas.width,canvas.height,gl.RGBA,gl.UNSIGNED_BYTE,data)
              return data.reduce((n,x)=>Math.imul(n ^ x,16777619),2166136261)
            })
            """
        let normal: [Int] = try await read("const win=window;\n" + digest)
        try check(Set(normal).count == 3 && normal[0] == normal[3],"Non-repeatable source image")
        await store.seek(to: 3)
        store.selectLayer(try object("rig").id,jumpToSource:false)
        store.threeView.detach()
        store.threeView.navigate(yaw:0.8,pitch:0.1,panX:0,panY:0,zoom:0.2)
        await store.threeView.pending?.value
        try check(store.threeView.preview != nil,"Detached preview unavailable \(store.threeView.warning ?? "")")
        let bundle = name == "threeGLB"
        store.exportFormat = bundle ? .htmlReviewDir : .htmlReviewSingle
        store.exportRangeMode = .inOut
        store.exportFPS = .fps24
        store.inTime = 2.5
        store.outTime = 3
        let url = outside.appending(path:bundle ? "review" : "review.html")
        _ = try await store.runExport(to: url)
        let file = bundle ? url.appending(path:"index.html") : url
        let html = try String(contentsOf:file,encoding:.utf8)
        try check(!html.contains("motif.scene.three") && !html.contains(root.path), "Observer or absolute path leaked")
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame:webView.frame,configuration:cfg)
        let window = NSWindow(contentRect:view.frame, styleMask:[.borderless], backing:.buffered, defer:false)
        window.ignoresMouseEvents = true
        window.contentView = view
        defer { view.stopLoading(); window.contentView = nil }
        view.loadFileURL(file,allowingReadAccessTo:outside)
        for _ in 0..<100 {
            try await Task.sleep(for:.milliseconds(80))
            if (try? await view.evaluateJavaScript("!!window.motionReview")) as? Bool == true {
                let test = """
                  const bar=document.querySelector('#timeline')
                  if (Number(bar.min)!==60 || Number(bar.max)!==71) return [-1,+bar.min,+bar.max];
                  const win=document.querySelector('iframe').contentWindow;
                  if (win.document.querySelector('#caption').textContent!=='QUARTZ') return [-2];
                  """
                let observed = try await view.callAsyncJavaScript(test+"\n"+digest,arguments:[:],contentWorld:.page) as? [Int]
                try check(observed == normal, "Review diverged \(String(describing:observed)) vs \(normal)")
                print(name,"offline GL hashes",normal)
                return
            }
        }
        let issue = try? await view.evaluateJavaScript("document.body.innerText.slice(-300)")
        throw Failure("Offline \(name) failed \(String(describing:issue))")
    }
}

extension EditorRoundTripProbe {
    func spatialOutput() async throws {
        let fs = FileManager.default
        let dir = root.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        try fs.createDirectory(at: dir, withIntermediateDirectories:true)
        defer { try? fs.removeItem(at: dir) }
        store.isAudioMuted = true
        store.exportWidth = 640
        store.exportHeight = 360
        store.exportRangeMode = .inOut
        store.exportFPS = .fps24
        store.inTime = 1.25
        store.outTime = 1.75
        let expected: [[Int]] = try await read("""
            const gl = glass.getContext('webgl2'), bytes = new Uint8Array(640*360*4)
            return Array.from({length:12},(_,i)=>{
              window.__seek(1.25+i/24)
              gl.readPixels(0,0,640,360,gl.RGBA,gl.UNSIGNED_BYTE,bytes)
              let warm=0, cool=0
              for (let k=0;k<bytes.length;k+=4) {
                const r=bytes[k], g=bytes[k+1], b=bytes[k+2]
                if (bytes[k+3]>200 && r>100 && r>b*1.7) warm++
                if (bytes[k+3]>200 && b>95 && g>r*1.2 && b>r*1.2) cool++
              }
              return [warm,cool]
            })
            """)
        await store.seek(to:1.25)
        store.selectLayer(try object("rig").id,jumpToSource:false)
        store.threeView.detach()
        store.threeView.navigate(yaw:0.91,pitch:0.2,panX:0.03,panY:0,zoom:0.3)
        await store.threeView.pending?.value
        try check(store.threeView.preview != nil, "Missing comparison view")
        let png = dir.appending(path:"png")
        store.exportFormat = .pngSequence
        _ = try await store.runExport(to:png)
        let frames = try fs.contentsOfDirectory(at:png,includingPropertiesForKeys:nil)
            .filter { $0.pathExtension == "png" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        try check(frames.count == 12, "Expected 12 three frames")
        for (i,file) in frames.enumerated() { try fs.linkItem(at:file,to:dir.appending(path:"image-\(i).png")) }
        let movie = dir.appending(path:"mix.mp4")
        store.exportFormat = .mp4H264
        _ = try await store.runExport(to:movie)
        try check(store.exportVerification?.valid == true,"3D video verification")
        func readPixels(_ input: String, rec709: Bool = false) throws -> Data {
            let file = dir.appending(path:UUID().uuidString+".rgb")
            // Compare both outputs as full-range sRGB. The H.264 deliverable
            // has an explicit BT.709 transfer and a limited-range matrix.
            let transform = "scale=in_range=limited:out_range=full:in_color_matrix=bt709:" +
                "in_primaries=bt709:out_primaries=bt709:in_transfer=bt709:out_transfer=iec61966-2-1,format=rgb24"
            try transcode(["-i",input] + (rec709 ? ["-vf",transform] : []) + ["-pix_fmt","rgb24","-f","rawvideo",file.path])
            return try Data(contentsOf:file)
        }
        let pixels = try readPixels(dir.appending(path:"image-%d.png").path)
        let decoded = try readPixels(movie.path, rec709:true)
        let stride = 640*360*3
        try check(pixels.count == decoded.count && decoded.count == stride*12,"Decoded count")
        var errors: [Double] = []
        for i in 0..<12 {
            var warm = 0, cool = 0, caption = 0, difference = 0
            for j in 0..<640*360 {
                let at = i*stride+3*j, r = Int(pixels[at]), g = Int(pixels[at+1]), b = Int(pixels[at+2])
                if j/640 < 290 {
                    if r > 100 && 10*r > b*17 { warm += 1 }
                    if b > 95 && 10*g > r*12 && 10*b > r*12 { cool += 1 }
                } else if r > 175 && g > 140 { caption += 1 }
                for c in 0..<3 { difference += abs(Int(pixels[at+c]) - Int(decoded[at+c])) }
            }
            let error = Double(difference) / Double(stride)
            errors.append(error)
            try check(warm>500 && cool>500 && caption>75 && error<6 &&
                      abs(warm-expected[i][0])*100 < 5*expected[i][0] && abs(cool-expected[i][1])*100 < 5*expected[i][1],
                      "Frame \(i) GL \(expected[i]), PNG \([warm,cool,caption]), movie MAE \(error)")
        }
        print("Three 12 frames",expected,"max movie RGB MAE",errors.max() ?? -1)
    }
}

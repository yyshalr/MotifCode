import Foundation
import MotifCore
import WebKit

extension EditorRoundTripProbe {
    // cloneNode copies trace markers in the isolated page. The independent
    // x=12 rectangle still runs the regular property and keyframe round trip.
    func clonedSVGInstances(edit: Bool) async throws {
        await store.seek(to: 0.25)
        let source = store.files
        let (_, previous) = try await element("rect[x='88']")
        let (first, original) = try await element("rect[x='110']")
        let (second, clone) = try await element("rect[x='130']")
        try check(first.anonymous && second.anonymous && first.opacity == 1 && second.opacity == 1 &&
                  original.permanentId != clone.permanentId && original.runtimeToken != clone.runtimeToken,
                  "Cloned and original rectangles lost independent runtime targets")
        for layer in [original, clone] {
            try keys([], for: layer.id)
            let plans = await store.inspectLayerProperties(forLayerId: layer.permanentId)
            guard let caps = plans.first(where: { $0.propertyKey == "opacity" })?.capabilities else {
                throw Failure("Missing clone opacity plan")
            }
            try check(caps.runtime && caps.confirmShared && !caps.modify && !caps.persist &&
                      !caps.createTrack && !caps.editTrack, "Shared SVG source offered a local edit: \(caps)")
            if edit {
                let key = await store.editAnimationKeyframe(action: "upsert", layerId: layer.permanentId,
                                                            propertyKey: "opacity", confirmShared: false)
                try check(!key.applied, "A cloned node acquired a local first key in its shared source")
            }
        }
        if edit {
            let result = await store.changeProperty(layerId: clone.permanentId, key: "opacity", value: "0.37")
            let (peer, _) = try await element("rect[x='110']")
            let (shown, _) = try await element("rect[x='130']")
            try check(!result.applied && result.previewOnly == true && peer.opacity == 1 &&
                      abs(shown.opacity - 0.37) < 0.001, "Clone preview reached the original or failed to render")
            await store.seek(to: 0.5)
            let (reset, _) = try await element("rect[x='130']")
            try check(reset.opacity == 1, "Clone preview survived a seek")
        }
        if !edit { await store.seek(to: 0.5) }
        let (_, replacement) = try await element("rect[x='88']")
        let plans = await store.inspectLayerProperties(forLayerId: replacement.permanentId)
        let caps = plans.first { $0.propertyKey == "opacity" }?.capabilities
        try check(replacement.permanentId != previous.permanentId && replacement.runtimeToken != previous.runtimeToken &&
                  replacement.bindingOrigin?.reusedMarkup == true && caps?.runtime == true &&
                  caps?.modify == false && caps?.createTrack == false && caps?.confirmShared == true,
                  "A copied marker inherited the departed node at the same path")
        try check(store.files == source && !store.dirty && !store.canUndo, "Cloned SVG edit leaked into history")
        print("PASS cloned SVG nodes preserve separate targets and require shared source confirmation")
    }

    func groupBlending() async throws {
        let baseline = store.files
        let selector = "g.stack"
        let (_, group) = try await element(selector)
        let plans = await store.inspectLayerProperties(forLayerId: group.id)
        let mode = plans.first { $0.propertyKey == "mix-blend-mode" }?.capabilities
        try check(mode?.modify == true && mode?.persist == true && group.compositing.blendMode == .passThrough,
                  "Unexpected initial SVG blend plan")
        func verify(_ expected: LayerBlendMode) async throws {
            let (_, current) = try await element(selector)
            let css: [String] = try await read("""
                const style = getComputedStyle(document.querySelector('g.stack'));
                return [style.mixBlendMode, style.isolation]
                """)
            try check(current.permanentId == group.permanentId && current.compositing.blendMode == expected &&
                      css == [expected.cssValue, expected.requiresIsolation ? "isolate" : "auto"], "Wrong group isolation \(css)")
        }
        let change = await store.changeProperty(layerId: group.id, key: "mix-blend-mode", value: "multiply")
        try check(change.applied, change.reason ?? "Cannot write blend mode")
        try await reload()
        try await verify(.multiply)
        for mode in [LayerBlendMode.normal, .passThrough] {
            try check(await store.updateLayerCompositing(layerId: group.id, blendMode: mode), "Cannot reset to \(mode)")
            try await reload()
            try await verify(mode)
        }
        for _ in 0..<3 {
            await store.undo()
            try await reload()
        }
        try await verify(.passThrough)
        try check(store.files == baseline && !store.dirty, "Blend edits left a draft")
        print("PASS SVG blend property, normal isolation, pass through and undo")
    }

    func multipleEffects() async throws {
        let selector = "rect[x='64']"
        await store.seek(to: 1.5)
        let (base, layer) = try await element(selector)
        let baseline = store.files
        store.selectLayer(layer.id, jumpToSource: false)
        store.selectedTrackId = nil
        let previous = await store.changeProperty(layerId: layer.id, key: "opacity", value: "0.47")
        let (preview, _) = try await element(selector)
        try check(abs(base.opacity - 0.8) < 0.002 && previous.previewOnly == true && !previous.applied &&
                  abs(preview.opacity - 0.47) < 0.002 && store.files == baseline, "Ambiguous opacity preview failed")
        await store.seek(to: 2.5)
        let (start, target) = try await element(selector)
        let tracks = store.tracks(for: target, key: "opacity")
        guard tracks.count == 2, let second = tracks.first(where: { $0.keyframes.first?.time.seconds == 2 }),
              abs(start.opacity - 0.4) < 0.002 else { throw Failure("Missing two overlapping property owners") }
        await store.selectTimelineTrack(second)
        let update = await store.changeProperty(layerId: target.id, key: "opacity", value: "0.65")
        try check(update.applied, update.reason ?? "Cannot address the selected SMIL track")
        try await reload()
        let (after, _) = try await element(selector)
        try check(abs(after.opacity - 0.65) < 0.002, "Second SMIL track did not receive selected stop")
        await store.seek(to: 0.5)
        let (peer, _) = try await element(selector)
        try check(abs(peer.opacity - 0.3) < 0.002, "First SMIL track was edited along with second")
        await store.undo()
        try await reload()
        await store.seek(to: 2.5)
        let (_, current) = try await element(selector)
        guard let track = store.tracks(for: current, key: "opacity").first(where: { $0.keyframes.first?.time.seconds == 2 })
        else { throw Failure("Lost second SMIL track on undo") }
        await store.selectTimelineTrack(track)
        let mcp = MCPWorkbenchBridge(store: store)
        let untargeted = await mcp.callTool(name: "motif_set_property", arguments: [
            "layerId": .string(current.permanentId), "propertyKey": .string("opacity"), "value": .string("0.41")
        ])
        try check(untargeted.content.first?.text.contains("\"previewOnly\":true") == true && store.files == baseline,
                  "An MCP request inherited an unrelated GUI selection")
        await store.seek(to: 2.5)
        let result = await mcp.callTool(name: "motif_set_layer_compositing", arguments: [
            "layerId": .string(current.permanentId), "trackId": .string(track.id), "opacity": .number(0.68)
        ])
        try check(result.content.first?.text.contains("\"applied\":true") == true, "Did not apply explicit MCP track \(result)")
        try await reload()
        let (edited, _) = try await element(selector)
        try check(abs(edited.opacity - 0.68) < 0.002, "MCP changed a different track")
        await store.undo()
        try await reload()
        try check(store.files == baseline && !store.dirty && !store.canUndo, "Native effect edits changed another declaration")
        print("PASS SMIL on the same property, temporary preview, selected second effect, independent MCP choice and undo")
    }

    func switchMorphTrack() async throws {
        let source = store.files
        let selector = "path.outline"
        await store.seek(to: 2.5)
        let (_, layer) = try await element(selector)
        let tracks = store.tracks(for: layer, key: "d")
        guard tracks.count == 2, let first = tracks.first(where: { $0.keyframes.first?.time.seconds == 0 }),
              let second = tracks.first(where: { $0.keyframes.first?.time.seconds == 2 }) else {
            throw Failure("Missing two path tracks")
        }
        await store.selectTimelineTrack(first)
        await store.enterVectorEditMode(for: layer)
        guard let session = store.vectorSessionID else { throw Failure("Could not start vector session") }
        guard let selected = second.keyframes.first, let other = first.keyframes.first else {
            throw Failure("Missing authored SMIL stops")
        }
        await store.selectTimelineTrack(second, key: selected)
        try check(store.vectorSessionID != session, "Path session survived a change of target track")
        try check(store.isKeyframeSelected(selected, on: second) && !store.isKeyframeSelected(other, on: first) &&
                  store.trackPropertyLabel(first) != store.trackPropertyLabel(second),
                  "Two native effects with the same property and stop index shared a selection or label")
        let client = MCPWorkbenchBridge(store: store)
        var args: [String: MotifJSONValue] = [
            "action": .string("moveAnchor"), "layerId": .string(layer.permanentId),
            "index": .number(0), "dx": .number(2), "dy": .number(0), "coordSpace": .string("local")
        ]
        let ambiguous = await client.callTool(name: "motif_vector_edit", arguments: args)
        try check(ambiguous.content.first?.text.contains("\"applied\":true") != true && store.files == source,
                  "An unscoped vector request inherited a selected track")
        store.exitVectorEditMode()
        await store.seek(to: 2.5)
        args["trackId"] = .string(second.id)
        let result = await client.callTool(name: "motif_vector_edit", arguments: args)
        try check(result.content.first?.text.contains("\"applied\":true") == true, "Explicit path track refused \(result)")
        try await reload()
        for (time, x) in [(0.5, 15.0), (2.5, 37.0)] {
            await store.seek(to: time)
            let measured: Double = try await read("return document.querySelector('path.outline').getPointAtLength(0).x")
            try check(abs(x - measured) < 0.005, "Unexpected independent morph value at \(time), got \(measured)")
        }
        await store.undo()
        try await reload()
        try check(store.files == source && !store.dirty && !store.canUndo, "Path edit left changes after undo")
        print("PASS track switch invalidated vector session, explicit path operation touched only the second animation")
    }

    func htmlDocument(edit: Bool, record: URL) async throws {
        struct Reference: Codable {
            let tile: String
            let badge: String
            let x: Double
            let y: Double
        }
        struct State: Decodable {
            let path: [Int]
            let color: String
            let x, y, opacity: Double
        }
        func inspect(_ selector: String) async throws -> (State, MotifLayer) {
            let state: State = try await read("""
                if (document.querySelector('svg')) throw Error('Unexpected SVG');
                const el = document.querySelector(selector), cs = getComputedStyle(el), path = [];
                for (let n=el; n!==document.body; n=n.parentElement)
                  path.unshift(Array.from(n.parentElement.children).indexOf(n));
                const rect = el.getBoundingClientRect();
                return {path, color:cs.backgroundColor, opacity:Number(cs.opacity), x:rect.x, y:rect.y};
                """, ["selector":selector])
            guard let layer = store.findLayer(elementPath: state.path, in: store.layers),
                  layer.isHTML, layer.runtimeOperable, layer.bindingOrigin != nil, layer.domId == nil else {
                throw Failure("Expected an anonymous bound HTML element \(selector) at \(state.path): \(store.layers.map(\.tag))")
            }
            return (state, layer)
        }
        func keysFor(_ layer: MotifLayer, key: String, expected: [Double]) throws {
            let track = store.singleTrack(for: layer, key: key)
            let times = track?.keyframes.map { $0.time.seconds } ?? []
            try check(times.count == expected.count && zip(times,expected).allSatisfy { abs($0 - $1) < 0.001 },
                      "Expected \(key) @ \(expected), found \(times)")
        }
        let reference: Reference
        await store.seek(to: 0.5)
        try check(store.documentViewport?.w == 824 && store.documentViewport?.h == 486,
                  "HTML viewport was not preserved: \(String(describing: store.documentViewport))")
        if edit {
            let original = store.files
            let (before, layer) = try await inspect("section > div")
            let (initialBadge, badge) = try await inspect(".badge")
            reference = Reference(tile: layer.permanentId, badge: badge.permanentId, x: before.x, y: before.y)
            try JSONEncoder().encode(reference).write(to: record)
            try check(before.path == [1,0] && abs(before.x - 118) < 0.02 && abs(before.y - 78.6) < 0.05,
                      "Unexpected original HTML layout \(before.path), \(before.x), \(before.y)")
            try check(abs(initialBadge.opacity - 0.35) < 0.001, "CSS animation timing was lost")
            try keysFor(badge, key: "opacity", expected: [0,2])
            try await opacityPlan(badge, existingTrack: true)
            let plans = await store.inspectLayerProperties(forLayerId: layer.permanentId)
            for key in ["opacity","background-color","transform"] {
                guard let plan = plans.first(where: { $0.propertyKey == key }) else { throw Failure("Missing HTML plan for \(key)") }
                try check(plan.capabilities.runtime && plan.capabilities.modify && plan.capabilities.createTrack &&
                          !plan.capabilities.editTrack && plan.capabilities.persist, "HTML \(key): \(plan.capabilities)")
            }
            try check(!plans.contains { ["d","stroke","fill"].contains($0.propertyKey) && $0.capabilities.createTrack },
                      "HTML offered SVG-specific animation")
            let result = await store.commitTransform(objectId: layer.permanentId, delta: TransformDelta(dx: 9, dy: -6))
            try check(result?.applied == true, result?.reason ?? "No HTML transform")
            try await reload()
            let (after, moved) = try await inspect("section > div")
            try check(moved.permanentId == reference.tile && abs(after.x - before.x - 9) < 0.02 &&
                      abs(after.y - before.y + 6) < 0.02, "HTML transform used the wrong coordinate space")
            await store.undo()
            try await reload()
            try check(store.files == original, "Undo lost authored HTML")
            await store.redo()
            try await reload()
            try check(await store.setProperty(layerId: reference.tile, key: "background-color", value: "#2468ac"),
                      "No HTML color edit")
            try await reload()
            let first = await store.editAnimationKeyframe(action: "upsert", layerId: reference.tile, propertyKey: "opacity")
            try check(first.applied, first.reason ?? "Could not add the first HTML key")
            try await reload()
            let (one, firstOwner) = try await inspect("section > div")
            try check(abs(one.opacity - 0.6) < 0.001 && firstOwner.permanentId == reference.tile,
                      "First HTML key changed opacity or identity")
            try keysFor(firstOwner, key: "opacity", expected: [0.5])
            let second = await store.editAnimationKeyframe(action: "upsert", layerId: reference.tile,
                propertyKey: "opacity", time: 1.5, value: "0.2")
            try check(second.applied, second.reason ?? "Could not extend the first HTML key")
            try await reload()
            // A second property on an already animated node must leave its original CSS effect alone.
            let color = await store.editAnimationKeyframe(action: "upsert", layerId: reference.badge,
                propertyKey: "background-color", time: 0.5, value: "#ff0000")
            try check(color.applied, color.reason ?? "Could not combine Web Animations and CSS")
            try await reload()
            let endColor = await store.editAnimationKeyframe(action: "upsert", layerId: reference.badge,
                propertyKey: "background-color", time: 1.5, value: "#0000ff")
            try check(endColor.applied, endColor.reason ?? "Could not add a second background stop")
            try await reload()
            for step in [9.0,3.0] {
                let (_, aside) = try await inspect("aside")
                let plans = await store.inspectLayerProperties(forLayerId: aside.permanentId)
                let relative = plans.first { $0.propertyKey == "transform" }?.capabilities.relative
                try check(relative?.translate == true && relative?.scale == false && relative?.rotate == false,
                          "Responsive HTML component plans \(String(describing: relative))")
                let displacement = await store.commitTransform(objectId: aside.permanentId, delta: TransformDelta(dx: step))
                try check(displacement?.applied == true, displacement?.reason ?? "Cannot move responsive element")
                try await reload()
            }
            try check(await store.saveProject(), "HTML save failed")
        } else {
            reference = try JSONDecoder().decode(Reference.self, from: Data(contentsOf: record))
        }
        for (t, expectedOpacity, color) in [(1.5, 0.2, "rgb(0, 0, 255)"), (1, 0.4, "rgb(128, 0, 128)"), (0.5, 0.6, "rgb(255, 0, 0)")] {
            await store.seek(to: t)
            let (tile, owner) = try await inspect("section > div")
            let (badge, peer) = try await inspect(".badge")
            try check(owner.permanentId == reference.tile && peer.permanentId == reference.badge &&
                      abs(tile.x - reference.x - 9) < 0.02 && abs(tile.y - reference.y + 6) < 0.02 &&
                      tile.color == "rgb(36, 104, 172)" && abs(tile.opacity - expectedOpacity) < 0.002,
                      "Lost HTML state \(tile) at \(t)s")
            try check(abs(badge.opacity - (0.2 + 0.3*t)) < 0.002 && badge.color == color,
                      "Lost CSS effect or WAAPI color \(badge) at \(t)s")
            try keysFor(owner, key: "opacity", expected: [0.5,1.5])
            try keysFor(peer, key: "background-color", expected: [0.5,1.5])
            try keysFor(peer, key: "opacity", expected: [0,2])
        }
        let (small, _) = try await inspect("aside")
        try check(abs(small.x - 63.5) < 0.02, "Bad initial CSS offset \(small.x)")
        webView.setFrameSize(NSSize(width: 1024, height: 600))
        await store.seek(to: 0.5)
        let (large, _) = try await inspect("aside")
        try check(abs(large.x - 76) < 0.02, "Responsive CSS transform was baked into the source \(large.x)")
        let html = store.files[store.entry] ?? ""
        try check(!html.contains("<svg") && !html.contains("<animate") && html.contains("animation: fade 2s linear both") &&
                  !store.dirty, "Original HTML mechanism changed")
        print("PASS anonymous HTML in 824×486 viewport: scaled and responsive transforms, colors, independent CSS and WAAPI, identity and history")
    }
}

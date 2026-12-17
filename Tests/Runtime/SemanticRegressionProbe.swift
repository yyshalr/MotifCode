import AppKit
import MotifCore
import WebKit

extension EditorRoundTripProbe {
    static func regressions(in scratch: URL, names: [String]) async throws {
        let cases = Self.continuousCases + Self.workspaceCases + Self.consumerCases + ["customWA", "customSMIL", "staticSMIL", "resumedSMIL", "pageShiftedSMIL", "constantWA", "staticWA", "rateWA", "pauseCSS", "delayBefore", "delayFill", "alternateBoundary", "afterFill",
                     "external", "single", "manual", "collateral", "nestedCollateral", "mixed", "replacement", "batch", "alias", "overlap", "validBatch", "mixedAliases", "invalidBatch", "emptyBatch", "lockedBatch", "lockedChildBatch", "booleanAlias", "motionID", "sharedPaint", "rulePaint", "sharedEffect", "stopSelection", "review", "customProbe", "resources",
                     "localObject", "optionalPair", "cssDOM", "attrDOM", "lateRef", "literalRef", "literalClone", "literalGap",
                     "literalLocal", "lateSavedReceipt", "conflictDiscard", "motionLoop", "nativeEffects", "motionCollateral",
                     "dormantCSS", "dormantWA", "cancelledWA", "sameIdWA", "inheritedEase", "jsHidden", "jsIdle", "jsLocal"]
        guard Set(names).isSubset(of: cases) else { throw Failure("Unknown regression case") }
        var failed: [String] = []
        let selected = Set(names.isEmpty ? cases : names)
        for name in cases where selected.contains(name) {
            let root = scratch.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            let probe = EditorRoundTripProbe(root: root)
            do {
                try await probe.regression(name)
                FileHandle.standardOutput.write(Data("PASS \(name)\n".utf8))
            } catch {
                FileHandle.standardOutput.write(Data("FAIL \(name) \(error)\n".utf8))
                failed.append(name)
            }
            await probe.store.bridge?.shutdown()
        }
        if !failed.isEmpty { throw Failure("Failed native regressions \(failed)") }
    }

    // Seek beyond the validator's finite checkpoints. These examples depend
    // on consumer/attribute/reference evidence even if t=0…2 are identical.
    private func laterConsumer(_ name: String) async throws {
        let body: String
        switch name {
        case "localObject":
            body = #"const x={cache:pair(10)};return "<svg>"+x.cache+(t>=10?x.cache:"")+"</svg>""#
        case "optionalPair":
            body = #"return "<svg>"+(t<10?pair(1):pair(20))+"</svg>""#
        case "lateRef":
            body = ##"return `<svg><circle id="dot" r="2"/>${t>3?`<use id="q" href="#dot" x="20"/>`:""}</svg>`"##
        case "attrDOM":
            body = #"return `<svg><rect id="z" width="8" height="6" ${t>5?`x="${t}"`:""}/></svg>`"#
        default:
            body = #"return `<svg><rect id="z" x="10" width="8" height="6" style="${t>5?`x:${t}px`:""}"/></svg>`"#
        }
        let condition = name == "localObject" ? "dot(x+1)" : #"((x>5)?dot(x+1):"")"#
        let source = #"export const duration=16; const dot=x=>`<circle cx="${x}" r="2"/>`;function pair(x){return dot(x)+"# +
            condition + "} export function frameSVG(t){" + body + "}"
        try source.write(to: root.appendingPathComponent("scene.js"), atomically: true, encoding: .utf8)
        try check(await store.openProject(url: root), "Open failed")
        try await reload()
        let geometry = name.hasSuffix("DOM")
        let observe = geometry ? "return String(document.querySelector('#z').getBBox().x)" : "return document.querySelector('svg').innerHTML"
        await store.seek(to: 12)
        let before: String = try await read(observe)
        await store.seek(to: 0)
        let (_, layer) = try await element(geometry ? "#z" : "circle:first-of-type")
        store.selectLayer(layer.id, jumpToSource: false)
        let applied: Bool
        if geometry {
            try check(before == "12", "Dynamic input did not run")
            await store.enterVectorEditMode(for: layer)
            applied = await store.moveVectorAnchor(index: 0, dx: 1, dy: 0)?.applied == true
        } else {
            applied = await store.changeProperty(layerId: layer.permanentId, key: "opacity", value: "0.3").applied
        }
        if geometry || name == "lateRef" {
            try check(!applied && !store.canUndo && !store.dirty && store.files[store.entry] == source,
                      "Unproven scope changed the draft")
        } else {
            try check(applied, "Could not isolate a proved consumer")
            try await reload()
            let value: String = try await read("return document.querySelector('circle').getAttribute('opacity')")
            try check(value == "0.3", "Target not changed")
        }
        await store.seek(to: 12)
        let after: String = try await read(observe)
        if name == "localObject" {
            let opacities: String = try await read("return [...document.querySelectorAll('circle')].map(c=>c.getAttribute('opacity')||'-').join(',')")
            try check(opacities == "0.3,-,-,-", "Changed second consumer in a later frame")
        } else {
            try check(before == after, "Different output in a later frame")
        }
    }

    private func literalAndWorkspace(_ name: String) async throws {
        let meta = name == "literalGap" ?
            #"<script>window.animationReview={meta:{duration:3,cuts:[{id:"A",start:0,end:1},{id:"B",start:1.5,end:2}]}}</script>"# : ""
        let uses = name == "literalRef" ? ##"<use id="a" href="#dot" x="25"/><use id="b" href="#dot" x="50"/>"## : ""
        let source = ##"<!doctype html><body><svg viewBox="0 0 120 60"><circle id="dot" fill="#ff0000" cx="10" cy="10" r="10"/>"## +
            uses + "</svg>" + meta + "</body>"
        let url = root.appendingPathComponent("index.html")
        try source.write(to: url, atomically: true, encoding: .utf8)
        try check(await store.openProject(url: root), "Open failed")
        try await reload()
        guard let bridge = store.bridge else { throw Failure("Missing bridge") }
        if name == "literalGap" { await store.seek(to: 1.25); await store.setEditTimeTarget(.cue()) }
        if name == "literalClone" {
            _ = try await webView.evaluateJavaScript("const old=document.getElementById('dot');old.replaceWith(old.cloneNode(true)); true")
        }
        let expected = source.replacingOccurrences(of: "#ff0000", with: "#0000ff")
        if name.hasPrefix("literal") {
            guard let fill = store.literals.first(where: { $0.name == "fill" }) else { throw Failure("No fill") }
            await store.editLiteral(fill, newRawValue: "#0000ff")
            if name != "literalLocal" {
                try check(!store.dirty && !store.canUndo && store.files["index.html"] == source, "Applied implicit global or stale edit")
            }
            if name == "literalRef" {
                try check(fill.confirmShared, "Did not describe shared reference owners")
                await store.editLiteral(fill, newRawValue: "#0000ff", scope: .global)
            }
            if ["literalLocal", "literalRef"].contains(name) {
                try check(store.files["index.html"] == expected && store.canUndo, "Lost authorized literal edit \(store.errorBanner ?? "")")
                await store.undo()
                try check(!store.dirty && store.files["index.html"] == source, "Literal edit did not undo cleanly")
            }
            return
        }
        let (_, layer) = try await element("#dot")
        let result = await store.changeProperty(layerId: layer.permanentId, key: "opacity", value: "0.3")
        try check(result.applied, "Edit failed")
        if name == "conflictDiscard" {
            try expected.write(to: url, atomically: true, encoding: .utf8)
            let scan = await store.scanExternalChanges()
            let saved = await store.saveProject()
            let disk = try String(contentsOf: url, encoding: .utf8)
            try check(scan?.conflicts.count == 1 && !saved && expected == disk, "Changed disk despite conflict")
            try check(store.statusMessage.contains("保存失败") && store.errorBanner?.contains("EXTERNAL_CONFLICT") == true, "Stale save status on conflict")
            let discarded = await store.runUnsavedGuard(context: .closeTab(file: "index.html"), overrideChoice: .discard)
            try check(discarded.proceed && !store.dirty && store.files["index.html"] == expected, "Cannot discard after conflict")
            try check(store.statusMessage.contains("放弃") && store.errorBanner == nil, "Conflict status survived discard")
            return
        }
        guard let revision = store.draft.revision else { throw Failure("Missing revision") }
        let pending = try await bridge.workspaceSnapshot(expectedRevision: revision)
        let saved = await store.saveProject()
        try check(pending.dirty && saved, "Save failed")
        let adopted = store.draft.adopt(pending)
        try check(!adopted && !store.dirty, "Stale dirty state after save")
    }

    private func motionEvidence(_ name: String) async throws {
        let loop = #"<animate attributeName="opacity" values="0;.3;1" dur="1s" repeatCount="indefinite" keyTimes="0;0.4;1"/>"#
        let rotation = #"<animateTransform attributeName="transform" type="rotate" values="0;90" dur="3s" repeatCount="indefinite"/>"#
        let rect = #"<rect id="tile" width="12" height="10">"# + rotation + (["motionLoop", "motionID"].contains(name) ? loop : "") + "</rect>"
        let inactive = """
            <style>#tile{animation:pulse 1s}#tile{animation:none}@keyframes pulse{from{opacity:0}to{opacity:1}}</style>
            <script>if(false) document.querySelector('#tile').animate([{opacity:0},{opacity:1}],1000)</script>
            """
        let observer = """
            <script>if(document.querySelector('animateMotion,animateTransform[type=translate]'))
              document.querySelector('animateTransform[type=rotate]').setAttribute('dur','1.5s')</script>
            """
        let source = #"<!doctype html><body><svg viewBox="0 0 50 50">"# + rect + "</svg>" +
            (name == "nativeEffects" ? inactive : name == "motionCollateral" ? observer : "") + "</body>"
        let url = root.appendingPathComponent("index.html")
        try source.write(to: url, atomically: true, encoding: .utf8)
        try check(await store.openProject(url: root), "Unable to open effect fixture")
        try await reload()
        await store.seek(to: 2.5)
        let (_, layer) = try await element("#tile")
        try check(layer.runtimeSMIL?.first?.duration == 3 && layer.runtimeSMIL?.first?.time != nil, "No SVG container timing")
        if !["motionLoop", "motionID"].contains(name) {
            try check(store.tracks(for: layer, key: "opacity").isEmpty, "Activated a cancelled or unreachable effect")
            let added = await store.editAnimationKeyframe(action: "upsert", layerId: layer.permanentId,
                propertyKey: "transform", time: 2.5, value: "translate(3 4)")
            if name == "motionCollateral" {
                try check(!added.applied && !store.dirty && !store.canUndo && store.files["index.html"] == source,
                          "An unrelated native clock on the same target changed")
                return
            }
            try check(added.applied, added.reason ?? "Unable to add independent translation")
            try await reload()
            let (_, live) = try await element("#tile")
            try check(store.tracks(for: live, key: "transform").count == 1 &&
                      store.tracks(for: live, key: "transform.rotation").count == 1 &&
                      store.files["index.html"]?.contains(rotation) == true, "Rotation was replaced")
            let matrix: [Double] = try await read("""
                const el=document.querySelector('#tile');
                const m=el.ownerSVGElement.getScreenCTM().inverse().multiply(el.getScreenCTM());
                return [m.a,m.b,m.e,m.f];
                """)
            try check(abs(matrix[0] - cos(75.0 * .pi / 180)) < 0.001 && abs(hypot(matrix[2],matrix[3]) - 5) < 0.01,
                      "WebKit did not compose the rotation and translation \(matrix)")
        } else {
            guard let track = store.singleTrack(for: layer, key: "opacity") else { throw Failure("No loop track") }
            if name == "motionID" {
                let wrong = store.evaluateAnimationTrack(trackId: "\(layer.id):opacity", atSeconds: 2.5)
                try check(wrong == nil, "An unbound layer:property pair was accepted as an effect")
                return
            }
            try check(abs((track.playheadSample?.sourceTime ?? -99) - 0.5) < 0.0001, "Did not sample the third iteration")
            let current = store.evaluateAnimationTrack(trackId: track.id, atSeconds: 2.5)
            try check((current?.speed ?? 0) > 0.1, "Velocity sampled outside the SMIL iteration")
            let added = await store.editAnimationKeyframe(action: "upsert", layerId: layer.permanentId, propertyKey: "opacity",
                mechanism: .svgSMIL, time: 2.5, value: "0.55", expectedTrack: track)
            try check(added.applied, added.reason ?? "Cannot edit a repeating effect")
            try await reload()
            let actual = store.files["index.html"] ?? ""
            try check(actual.contains(#"dur="1s" repeatCount="indefinite" keyTimes="0;0.4;0.5;1""#) &&
                      actual.contains(rotation), "Simple duration or other effect changed")
            for time in [0.5,3.5,1.5,2.5] {
                await store.seek(to: time)
                let (state, _) = try await element("#tile")
                try check(abs(state.opacity - 0.55) < 0.002, "Wrong opacity at \(time)")
            }
        }
        try check(await store.saveProject(), "Unable to save both native tracks")
        let saved = try String(contentsOf: url, encoding: .utf8)
        try check(saved == store.files["index.html"] && saved.contains(rotation), "Native source was not saved")
    }

    private func localClock(_ name: String) async throws {
        let animation = #"const a=document.getElementById("tile").animate([{opacity:0},{opacity:1}],{id:"real",duration:1000,fill:"both",iterations:4});"#
        var within = "", t = 0.5
        let script: String
        let expected: Double
        switch name {
        case "customWA":
            script = "<script>" + animation + "a.pause();window.__seek=s=>a.currentTime=s*250</script>"
            expected = 0.125
        case "customSMIL":
            within = #"<animate attributeName="opacity" dur="1s" values="0;1" repeatCount="indefinite"/>"#
            script = #"<script>const svg=document.querySelector('svg');svg.pauseAnimations();window.__seek=s=>svg.setCurrentTime(s*.25)</script>"#
            expected = 0.125
        case "resumedSMIL", "pageShiftedSMIL":
            within = #"<animate attributeName="opacity" dur="1s" values="0;1" repeatCount="indefinite"/>"#
            script = ""
            expected = 0.5
        case "staticSMIL":
            within = #"<animate attributeName="opacity" dur="1s" values="0;1" repeatCount="indefinite"/>"#
            script = #"<script>const svg=document.querySelector('svg');svg.pauseAnimations();svg.setCurrentTime(0)</script>"#
            expected = 0
        case "constantWA":
            script = "<script>" + animation + "window.__seek=s=>a.currentTime=0</script>"
            expected = 0
        case "staticWA":
            script = "<script>" + animation + "a.pause();a.currentTime=250</script>"
            expected = 0.25
        case "rateWA":
            script = "<script>" + animation + "a.playbackRate=0.25;</script>"
            expected = 0.125
        case "pauseCSS":
            script = "<style>#tile{animation:fade 1s linear paused both}@keyframes fade{from{opacity:0}to{opacity:1}}</style>"
            expected = 0
        default:
            t = name == "alternateBoundary" ? 2 : name == "afterFill" ? 4 : 0.5
            let fill = name == "delayBefore" ? "none" : "both"
            script = "<style>#tile{animation:fade 1s linear 1s 2 alternate " + fill + "}@keyframes fade{from{opacity:0}to{opacity:1}}</style>"
            expected = name == "delayBefore" || name == "alternateBoundary" ? 1 : 0
        }
        let source = #"<!doctype html><body><svg viewBox="0 0 50 50"><rect id="tile" width="12" height="10">"# + within + "</rect></svg>" + script + "</body>"
        try source.write(to: root.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        try check(await store.openProject(url: root), "Open failed")
        try await reload()
        for time in [t, 1.1, t] {
            await store.seek(to: time)
            let (state, _) = try await element("#tile")
            if time == t { try check(abs(state.opacity - expected) < 0.001, "Expected \(expected), got \(state.opacity)") }
        }
        let (_, layer) = try await element("#tile")
        guard let track = store.singleTrack(for: layer, key: "opacity") else { throw Failure("No active track") }
        if name == "resumedSMIL" || name == "pageShiftedSMIL" {
            // Native suspension does not call the page's JS setters. Exercise
            // both paths on a real SMIL animation, between binding and write.
            let shifted: Double = try await read("""
                const svg = document.querySelector('svg');
                if (author) svg.setCurrentTime(.75);
                else {
                  const {original} = window[Symbol.for('motif.scene.clock.observation')];
                  original.unpauseAnimations.call(svg);
                  original.setCurrentTime.call(svg,.75);
                }
                return svg.getCurrentTime();
                """, ["author": name == "pageShiftedSMIL"])
            try check(abs(shifted - 0.75) < 0.02, "SVG clock did not change")
        }
        let edit = await store.editAnimationKeyframe(action: "upsert", layerId: layer.id, propertyKey: "opacity",
                                                    time: t, value: "0.6", expectedTrack: track)
        if name == "pageShiftedSMIL" {
            let (state, _) = try await element("#tile")
            try check(!edit.applied && !store.canUndo && store.files["index.html"] == source &&
                abs(state.opacity - 0.75) < 0.001, "Overrode an explicit author seek")
            return
        }
        if name == "delayBefore" {
            try check(!edit.applied && !store.dirty, "Invented a pre-delay phase")
            return
        }
        try check(edit.applied, edit.reason ?? "Cannot edit the observed clock")
        try await reload()
        let (updated, _) = try await element("#tile")
        try check(abs(updated.opacity - 0.6) < 0.001, "Edited the wrong local stop")
    }

    func animationOwnership(_ name: String) async throws {
        let js = name.hasPrefix("js")
        let path = js ? "scene.js" : "index.html"
        let source: String
        if js {
            let sample: String = switch name {
            case "jsIdle": "if(false) return keys[0].v; return .5+Math.sin(t)*.1"
            case "jsLocal": "return keys.findLast(k=>k.t<=(t%1)).v"
            default: "return keys.findLast(k=>k.t<=t).v"
            }
            let rest = name == "jsHidden" ? #"${t>9?`<rect id="late" x="${keys[0].v*90}" width="6" height="4"/>`:""}"# : ""
            source = "export const duration=16; const keys=[{t:0,v:.3},{t:1,v:.7}];function sample(t){\(sample)}" +
                #"export function frameSVG(t){return `<svg><circle id="tile" r="4" opacity="${sample(t)}"/>"# + rest + "</svg>`}"
        } else {
            let script: String
            switch name {
            case "inheritedEase":
                script = "<style>#tile{animation:fade 1s cubic-bezier(.1,.2,.6,.8) both}@keyframes fade{0%{opacity:0}50%{opacity:.3}100%{opacity:1}}</style>"
            case "dormantCSS":
                script = #"<style media="not all">@keyframes fade{0%{opacity:0}100%{opacity:1}}</style><style>#tile{animation:fade 1s linear both}</style><script>document.styleSheets[1].insertRule('@keyframes fade{0%{opacity:0}50%{opacity:.3}100%{opacity:1}}',1)</script>"#
            default:
                let keys = name == "sameIdWA" ? "[{opacity:0},{opacity:1}]" : "[{opacity:0},{opacity:.37},{opacity:1}]"
                let active = #";const keys="# + keys + #";document.getElementById("tile").animate(keys,{id:"real",duration:1000,fill:"both"});"#
                let dead = #"document.getElementById("tile").animate([{opacity:0},{opacity:1}],{id:"real",duration:1000,fill:"both"})"#
                script = "<script>" + (name == "cancelledWA" ? dead + ".cancel()" : "if(false) " + dead) + active + "</script>"
            }
            source = #"<!doctype html><body><svg viewBox="0 0 50 50"><rect id="tile" width="12" height="10"/></svg>"# + script + "</body>"
        }
        try source.write(to: root.appendingPathComponent(path), atomically: true, encoding: .utf8)
        try check(await store.openProject(url: root), "Open failed")
        try await reload()
        await store.seek(to: name == "jsLocal" ? 2.5 : name == "jsHidden" ? 0 : 0.5)
        let (_, layer) = try await element("#tile")
        let tracks = store.tracks(for: layer, key: "opacity")
        if name == "jsIdle" || name == "dormantCSS" {
            try check(tracks.isEmpty, "Unexecuted table was exposed as an active effect")
            return
        }
        if name == "jsHidden" {
            if let track = tracks.first {
                let result = await store.editAnimationKeyframe(action: "update", layerId: layer.id, propertyKey: "opacity",
                    value: "0.6", keyframeId: track.keyframes[0].id, expectedTrack: track)
                try check(!result.applied && !store.dirty && !store.canUndo, "Shared table was changed")
            }
            await store.seek(to: 12)
            let x: String = try await read("return document.querySelector('#late').getAttribute('x')")
            try check(x == "27", "Altered another object")
            return
        }
        guard let track = store.singleTrack(for: layer, key: "opacity") else { throw Failure("Missing active source") }
        if name == "jsLocal" {
            let current = store.evaluateAnimationTrack(trackId: track.id, atSeconds: 2.5)
            try check(abs((Double(current?.valueString ?? "") ?? -1) - 0.3) < 0.001,
                      "Evaluator missed local JS phase \(current?.valueString ?? "nil")")
            let edit = await store.editAnimationKeyframe(action: "upsert", layerId: layer.id, propertyKey: "opacity", time: 2.5,
                                                        value: "0.6", expectedTrack: track)
            try check(edit.applied, edit.reason ?? "Local insertion failed")
            try await reload()
            for t in [0.5, 2.5, 3.5, 1.1] {
                await store.seek(to: t)
                let (tile, _) = try await element("#tile")
                try check(abs(tile.opacity - (t == 1.1 ? 0.3 : 0.6)) < 0.001, "Wrong local stop at \(t)")
            }
            return
        }
        let edit = await store.editAnimationKeyframe(action: "setEase", layerId: layer.id, propertyKey: "opacity",
            keyframeId: track.keyframes[1].id, inInterp: .bezier, inEase: TemporalEase(speed: 0, influence: 0.25), expectedTrack: track)
        try check(edit.applied, edit.reason ?? "Could not edit the active effect")
        try await reload()
        let easing: String = try await read("return document.getElementById('tile').getAnimations()[0].effect.getKeyframes()[0].easing")
        if name == "inheritedEase" {
            try check(easing.contains("0.1, 0.2, 0.75, 1"), "Overwrote opposite handle \(easing)")
        } else {
            try check(easing.contains("0.75, 1") &&
                store.files[path]?.components(separatedBy: "const keys=").first == source.components(separatedBy: "const keys=").first,
                "Changed a dormant declaration or left live easing untouched")
        }
    }

    private func verifyEditDecisions(_ name: String) async throws {
        let file = name == "rulePaint" ? "scene.mjs" : "index.html"
        let source: String = switch name {
        case "rulePaint":
            #"export const duration=2;export function frameSVG(t){return '<svg viewBox="0 0 100 60">'+Array.from({length:3},(_,i)=>`<rect x="${t+20*i}" width="8" height="6"/>`).join("")+'</svg>'}"#
        case "sharedPaint":
            ##"<!doctype html><body><svg><circle id="dot" fill="red" cx="4" cy="4" r="2"/><use id="a" x="12" href="#dot"/><use id="b" x="12" href="#a"/></svg></body>"##
        case "sharedEffect":
            #"<!doctype html><style>.pulse{animation:fade 1s linear both}@keyframes fade{from{opacity:0}to{opacity:1}}</style><body><svg><circle id="dot" class="pulse" cx="4" cy="4" r="2"/><rect class="pulse" id="a" x="10" width="8" height="10"/></svg></body>"#
        default:
            #"<!doctype html><body><svg><circle id="dot" cx="4" cy="4" r="2"><animate attributeName="opacity" dur="1s" values="0;.2;.8;1" keyTimes="0;0.2;0.8;1"/></circle></svg></body>"#
        }
        try source.write(to: root.appendingPathComponent(file), atomically: true, encoding: .utf8)
        try check(await store.openProject(url: root), "Unable to open decision fixture")
        try await reload()
        await store.seek(to: 0.5)
        let (_, target) = try await element(name == "rulePaint" ? "rect:nth-of-type(2)" : "#dot")
        let mcp = MCPWorkbenchBridge(store: store)
        let baseline = store.draft.version
        let before = store.selectedLayerIds
        if name == "stopSelection" {
            store.selectLayer(target.id)
            guard let track = store.singleTrack(for: target, key: "opacity") else { throw Failure("Missing SMIL") }
            let copied = await store.editAnimationKeyframe(action: "copy", layerId: target.id, propertyKey: "opacity", time: 0.1,
                keyframeIds: track.keyframes[1...2].map(\.id), expectedTrack: track)
            try check(copied.applied, copied.reason ?? "Copy failed")
            try await reload()
            func selected() throws -> [AnimationKeyframe] {
                guard let current = store.animationTracks.first(where: { $0.id == track.id && $0.id == store.selectedTrackId })
                else { throw Failure("Lost effect selection") }
                return current.keyframes.filter { store.isKeyframeSelected($0, on: current) }
            }
            let selection = try selected()
            try check(selection.map(\.time.seconds) == [0.1, 0.7], "Copy remapped by index")
            let moved = await store.editAnimationKeyframe(action: "batchMove", layerId: target.id, propertyKey: "opacity",
                deltaTime: 0.05, keyframeIds: selection.map(\.id), expectedTrack: store.animationTracks.first)
            try check(moved.applied, moved.reason ?? "Move failed")
            try await reload()
            let movedStops = try selected()
            try check(movedStops.map(\.time.seconds) == [0.15, 0.75], "Batch move selected wrong stop")
            let removed = await store.editAnimationKeyframe(action: "delete", layerId: target.id, propertyKey: "opacity",
                keyframeIds: movedStops.map(\.id), expectedTrack: store.animationTracks.first)
            try check(removed.applied, removed.reason ?? "Delete failed")
            try await reload()
            try check(store.selectedKeyframeIds.isEmpty && store.animationTracks.first?.keyframes.map(\.time) == track.keyframes.map(\.time),
                      "An unrelated stop moved or was deleted")
            return
        }
        if name == "sharedEffect" {
            let (_, peer) = try await element("#a")
            let props = await store.inspectLayerProperties(forLayerId: target.id)
            let raw = props.first(where: { $0.propertyKey == "opacity" })
            try check(Set(raw?.affectedInstances ?? []) == [target.id, peer.id] && raw?.capabilities.confirmShared == true,
                      "Inspector missed a shared CSS user")
            let result = await store.changeProperty(layerId: target.id, key: "opacity", value: "0.42", confirmShared: true)
            try check(result.applied, result.reason ?? "Shared effect failed")
            try await reload()
            let (a, _) = try await element("#a")
            let (dot, _) = try await element("#dot")
            try check(abs(a.opacity-0.42)<0.001 && abs(dot.opacity-0.42)<0.001, "CSS owners differ")
            return
        }
        let rule = name == "rulePaint"
        let scope = rule ? "generator" : "global"
        let fields: [String: MotifJSONValue] = [
            "layerId": .string(target.permanentId), "propertyKey": .string("fill"), "value": .string("blue"), "scope": .string(scope)
        ]
        if !rule {
            let dry = await store.changeProperty(layerId: target.id, key: "fill", value: "blue")
            try check(!dry.applied && dry.needsScopeConfirmation == true && store.pendingScopePrompt?.scopeInfo.affectedObjects.count == 3,
                      "Inspector did not offer a shared definition choice")
            store.pendingScopePrompt = nil
        }
        let preview = await mcp.callTool(name: "motif_plan_edit", arguments: fields)
        let info = preview.content.first?.text ?? ""
        try check(!preview.isError && info.contains("\"ok\":true") && info.contains("ranges") && info.contains(target.permanentId),
                  "Missing plan evidence \(info)")
        try check(store.selectedLayerIds == before && store.draft.version == baseline && !store.dirty && !store.canUndo, "Preflight mutated the draft")
        guard let digest = (try JSONSerialization.jsonObject(with: Data(info.utf8)) as? [String: Any])?["digest"] as? String else {
            throw Failure("Missing plan digest")
        }
        var confirmed = fields
        confirmed["planDigest"] = .string(digest)
        var altered = confirmed
        altered["value"] = .string("orange")
        let stale = await mcp.callTool(name: "motif_set_property", arguments: altered)
        try check(stale.content.first?.text.contains("\"applied\":true") != true && store.draft.version == baseline && !store.dirty,
                  "Old confirmation authorized another color")
        let result = await mcp.callTool(name: "motif_set_property", arguments: confirmed)
        try check(!result.isError && result.content.first?.text.contains("\"applied\":true") == true, "Scope submission failed \(result)")
        try await reload()
        let blue: Bool = try await read(rule ?
            "return [...document.querySelectorAll('rect')].every(n=>getComputedStyle(n).fill==='rgb(0, 0, 255)')" :
            "return getComputedStyle(document.querySelector('#dot')).fill==='rgb(0, 0, 255)'")
        try check(blue && store.canUndo && store.dirty, "Uncommitted color")
        await store.undo()
        try check(store.files[file] == source && !store.canUndo, "Unexpected source after undo")
    }

    func regression(_ name: String) async throws {
        if Self.continuousCases.contains(name) { return try await continuousRegression(name) }
        if Self.consumerCases.contains(name) { return try await consumerRegression(name) }
        if Self.workspaceCases.contains(name) { return try await workspaceRegression(name) }
        if ["sharedPaint", "rulePaint", "sharedEffect", "stopSelection"].contains(name) { return try await verifyEditDecisions(name) }
        if ["customWA", "customSMIL", "staticSMIL", "resumedSMIL", "pageShiftedSMIL", "constantWA", "staticWA", "rateWA", "pauseCSS", "delayBefore", "delayFill", "alternateBoundary", "afterFill"].contains(name) {
            return try await localClock(name)
        }
        if ["dormantCSS", "dormantWA", "cancelledWA", "sameIdWA", "inheritedEase", "jsHidden", "jsIdle", "jsLocal"].contains(name) {
            return try await animationOwnership(name)
        }
        if ["motionLoop", "nativeEffects", "motionCollateral", "motionID"].contains(name) { return try await motionEvidence(name) }
        if name.hasPrefix("literal") || name == "lateSavedReceipt" || name == "conflictDiscard" {
            return try await literalAndWorkspace(name)
        }
        if ["localObject", "optionalPair", "cssDOM", "attrDOM", "lateRef"].contains(name) {
            return try await laterConsumer(name)
        }
        let file = "index.html"
        let url = root.appendingPathComponent(file)
        let svg = #"<svg viewBox="0 0 120 60"><rect id="tile" x="10" width="20" height="40" fill="red"/><circle id="peer" cx="60" cy="30" r="8"/></svg>"#
        let content = name == "mixed" ? "<div id='caption'>Caption</div>" + svg +
            "<svg><rect id='other' width='18' height='9'/></svg>" : svg
        let image = name == "review" ? "<style>.unused { background: url(missing.png) }</style>" : ""
        let rule = name == "collateral" ? "<style>#tile[opacity] ~ #peer { fill: lime !important }</style>" : ""
        let nested = content.replacingOccurrences(of: "<circle", with: "<g id=\"nest\"><circle")
            .replacingOccurrences(of: "</svg>", with: "</g></svg>")
        let markup = ["overlap", "lockedChildBatch"].contains(name) ? nested : name == "nestedCollateral" ? nested + "<style>#nest:has(path) #peer { fill: lime !important }</style>" : content
        let source = "<!doctype html><body>" + markup + image + rule + "</body>"
        let asset = root.appendingPathComponent("data.json")
        if name == "resources" { try Data("42".utf8).write(to: asset) }
        try source.write(to: url, atomically: true, encoding: .utf8)
        if name == "single" {
            try "export const extra = 2".write(to: root.appendingPathComponent("unrelated.mjs"), atomically: true, encoding: .utf8)
        }
        try check(await store.openProject(url: name == "single" ? url : root), "Open failed")
        try await reload()
        guard let bridge = store.bridge else { throw Failure("Missing bridge") }
        let baseline = store.draft.revision
        let originalVersion = store.draft.version
        switch name {
        case "external":
            let fresh = source.replacingOccurrences(of: "red", with: "blue")
            try fresh.write(to: url, atomically: true, encoding: .utf8)
            try check(await store.saveProject(), "Unable to adopt clean external change")
            try check(store.files[file] == fresh && store.editorText(for: file) == fresh &&
                      store.draft.revision != baseline, "Stale source after clean save")
            store.enqueueSourceText(file: file, newText: store.editorText(for: file) + "<!--note-->")
            try check(await store.saveProject(), "Failed to append to refreshed source")
            try check(try String(contentsOf: url, encoding: .utf8) == fresh + "<!--note-->", "External edit overwritten")
        case "single":
            let snapshot = try await bridge.prepareSave()
            try check(store.files == snapshot.files, "Editor has files outside the transaction manifest")
            store.enqueueSourceText(file: file, newText: source + "<!--note-->")
            try check(await store.flushSourceText(), "Writer blocked after opening a single file")
        case "manual":
            let broken = source + "<script>throw new Error('manual sentinel')</script>"
            store.enqueueSourceText(file: file, newText: broken)
            let accepted = await store.flushSourceText()
            try check(!accepted && store.editorText(for: file) == broken && store.files[file] == source &&
                      store.draft.revision == baseline && store.dirty, "Invalid manual draft replaced valid revision")
            let color: String = try await read("return getComputedStyle(document.querySelector('#tile')).fill")
            try check(color == "rgb(255, 0, 0)", "Previous valid preview lost")
            try check(await !store.saveProject(), "Saved invalid input")
            try check(store.statusMessage.contains("未接受"), "Stale status for invalid input")
            let discarded = await store.runUnsavedGuard(context: .closeTab(file: file), overrideChoice: .discard)
            try check(discarded.proceed && store.editorText(for: file) == source && !store.dirty &&
                      !store.canUndo, "Rejected input could not be discarded without history")
            let fixed = source.replacingOccurrences(of: "red", with: "blue")
            store.enqueueSourceText(file: file, newText: fixed)
            try check(await store.flushSourceText(), "Unable to fix invalid draft")
            try check(store.files[file] == fixed && store.canUndo, "Corrected edit not committed")
            try check(store.statusMessage.contains("草稿") && store.errorBanner == nil, "Stale status for corrected input")
            await store.undo()
            try check(store.files[file] == source && !store.dirty && store.canRedo, "Undo returned to invalid revision")
            try check(store.draft.revision == baseline && originalVersion != store.draft.version, "Undo reused a stale frame token")
            if let baseline {
                let restored = try await bridge.workspaceSnapshot(expectedRevision: baseline)
                await store.redo()
                try check(!store.draft.adopt(restored), "A delayed undo receipt replaced the redone source")
            }
            try check(store.files[file] == fixed, "Redo missed corrected revision")
            try check(try String(contentsOf: url, encoding: .utf8) == source, "Changed disk without a save")
        case "collateral":
            let (_, target) = try await element("#tile")
            let result = await store.changeProperty(layerId: target.permanentId, key: "opacity", value: "0.27")
            try check(!result.applied && !store.dirty && store.files[file] == source &&
                      store.draft.revision == baseline && !store.canUndo &&
                      result.reason?.contains("peer") == true, "Non-target computed fill escaped validation: \(result.reason ?? "-")")
            let safe = await store.changeProperty(layerId: target.permanentId, key: "fill", value: "#123456")
            try check(safe.applied && store.canUndo, "Independent change did not recover after rejection")
        case "nestedCollateral":
            let result = await store.createVectorShape(kind: .rectangle, parentId: "nest")
            try check(result?.applied != true && !store.dirty && store.files[file] == source &&
                      store.draft.revision == baseline && !store.canUndo &&
                      (result?.reason ?? store.errorBanner ?? store.statusMessage).contains("peer"), "An insertion changed an existing child \(store.statusMessage)")
        case "mixed":
            for id in ["caption", "tile", "peer", "other"] {
                let layer = store.findLayer(id: id, in: store.layers)
                try check(layer?.runtimeOperable == true && layer?.bindingOrigin != nil, "Missing mixed document layer \(id)")
            }
        case "review":
            store.exportFormat = .htmlReviewSingle
            _ = try await store.runExport(to: root.deletingLastPathComponent().appendingPathComponent("review.html"))
            try check(store.statusMessage.contains("missing.png") ||
                      store.diagnosticLogs.contains { $0.message.contains("missing.png") }, "Review warning lost")
        case "customProbe":
            store.exportCustomFFmpegPath = URL(fileURLWithPath: "dist/ffmpeg/bin/ffmpeg").path
            store.exportWidth = 320
            store.exportHeight = 180
            store.inTime = 0
            store.outTime = 0.125
            let mp4 = root.deletingLastPathComponent().appendingPathComponent("part.mp4")
            _ = try await store.runExport(to: mp4)
            try check(store.exportVerification?.valid == true, "Custom FFprobe did not verify the encoded file")
        case "resources":
            let before = try await webView.callAsyncJavaScript(
                "return (await fetch('data.json')).text()", contentWorld: .page
            ) as? String
            try check(before == "42", "Could not fetch the admitted resource")
            try Data("99".utf8).write(to: asset, options: .atomic)
            let changed = try await webView.callAsyncJavaScript("""
                try { const res = await fetch("data.json", {cache:"no-store"}); return res.ok ? await res.text() : ""; }
                catch { return ""; }
                """, contentWorld: .page) as? String
            try check(changed != "99", "Preview mixed the former revision with replacement bytes")
            _ = await store.scanExternalChanges()
            try check(store.draft.revision != baseline, "Asset replacement did not advance the workspace revision")
            try await reload()
            let after = try await webView.callAsyncJavaScript(
                "return (await fetch('data.json')).text()", contentWorld: .page
            ) as? String
            try check(after == "99", "Reload did not publish replacement bytes")
        case "replacement":
            let (_, target) = try await element("#tile")
            _ = try await webView.evaluateJavaScript("""
                Promise.resolve().then(() => {
                  const tile = document.getElementById('tile');
                  tile.replaceWith(tile.cloneNode(true));
                }); true;
                """)
            let result = await store.changeProperty(layerId: target.permanentId, key: "opacity", value: "0.27")
            try check(!result.applied && !store.dirty && store.files[file] == source, "Committed against departed node")
            await store.refreshRuntimeLayers()
            let (_, replacement) = try await element("#tile")
            try check(replacement.runtimeToken != target.runtimeToken, "Clone inherited the live token")
            let inspect = store.onStageInspectRuntimeNodes
            var checks = 0
            store.onStageInspectRuntimeNodes = { [webView] requests in
                checks += 1
                if checks == 2 {
                    _ = try? await webView.evaluateJavaScript("""
                        const cloneTarget = document.getElementById('tile');
                        cloneTarget.replaceWith(cloneTarget.cloneNode(true)); true
                        """)
                }
                return await inspect?(requests)
            }
            let late = await store.changeProperty(layerId: replacement.permanentId, key: "opacity", value: "0.34")
            store.onStageInspectRuntimeNodes = inspect
            let opacity: String = try await read("return getComputedStyle(document.getElementById('tile')).opacity")
            try check(checks == 2 && !late.applied && opacity == "1" && !store.canUndo &&
                      store.draft.version == originalVersion, "X2 did not abort the in-flight proposal")
            await store.refreshRuntimeLayers()
            let (_, rebound) = try await element("#tile")
            try check(rebound.runtimeToken != replacement.runtimeToken, "Second replacement lost")
            store.selectLayer(rebound.id)
            let deliberate = await store.changeProperty(layerId: rebound.id, key: "opacity", value: "0.42")
            try check(deliberate.applied && store.canUndo, "Unable to edit a newly selected, rebound element")
        default:
            let (_, target) = try await element("#tile")
            let (_, peer) = try await element("#peer")
            store.selectLayer(peer.id, jumpToSource: false)
            var ids = [target.id, name == "batch" ? target.id : target.permanentId]
            if name == "overlap" { ids = [peer.id, try await element("#nest").1.permanentId] }
            if name == "invalidBatch" { ids = [target.id, "missing"] }
            if name == "mixedAliases" { ids = [target.id, "tile"] }
            if name == "emptyBatch" { ids = [] }
            if name == "lockedBatch" {
                store.setLayerLocks(ids: [target.id], locks: LayerLocks(all: true))
                ids = [peer.id, target.id]
            }
            if name == "lockedChildBatch" {
                store.setLayerLocks(ids: [peer.id], locks: LayerLocks(content: true))
                ids = [target.id, try await element("#nest").1.id]
            }
            if name == "validBatch" {
                let reply = await MCPWorkbenchBridge(store: store).callTool(name: "motif_layer_structure", arguments: [
                    "action": .string("delete"), "layerIds": .array([.string(target.id), .string(peer.permanentId)])
                ])
                try check(!reply.isError && store.dirty && store.canUndo &&
                          store.files[file]?.contains("tile") == false && store.files[file]?.contains("peer") == false,
                          "Valid batch did not delete both nodes")
                await store.undo()
                try check(!store.canUndo && store.canRedo && store.files[file] == source, "Expected just one history event")
                return
            }
            let selection = store.selectedLayerIds
            let operands = MotifJSONValue.array(ids.map { .string($0) })
            let boolean = name == "booleanAlias"
            let reply = await MCPWorkbenchBridge(store: store).callTool(
                name: boolean ? "motif_vector_boolean" : "motif_layer_structure",
                arguments: boolean ? ["op": .string("unite"), "sourceIds": operands]
                    : ["action": .string("delete"), "layerIds": operands]
            )
            let expected = ["emptyBatch": "选择图层", "invalidBatch": "missing", "overlap": "祖先",
                            "lockedBatch": "tile", "lockedChildBatch": "子图层"][name] ?? "重复"
            let reason = reply.content.first?.text ?? ""
            try check(reply.isError && reason == store.statusMessage && reason.contains(expected),
                      "Expected a matching GUI and MCP refusal for \(name), got \(reason)")
            try check(reply.isError && store.selectedLayerIds == selection && !store.dirty &&
                      store.draft.version == originalVersion && !store.canUndo && store.files[file] == source,
                      "A duplicate or aliased batch modified selection, source or history")
        }
    }
}

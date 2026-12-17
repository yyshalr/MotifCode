import AppKit
import MotifCore
import WebKit

extension EditorRoundTripProbe {
    static var continuousCases: [String] {
        threeCases + ["expressionClock", "expressionPanel", "expressionResave", "generatorTime", "generatorReject", "timelineDrag", "timelineGroupDrag", "implicitTimeline", "implicitDuration", "timelineViewport", "timelineFrames", "timelineHole", "timelineBlank", "timelineInventory", "timelineObservation", "timelineSwitch", "tideLetter", "tideOutput", "rigDuet", "nativeBeacon", "continuous", "placementLocks", "clockFallback", "library", "libraryArguments", "libraryImage", "libraryScope", "libraryViewport", "libraryPortable", "libraryMedia", "libraryMix", "libraryDependencies", "librarySilent", "libraryPage", "libraryStyle", "stars", "stackMenu", "placementRows", "timelineEdit", "moveB", "paintOrder", "effectIdentity", "timingBatch", "timingClocks", "nestedClock", "window", "cueGap", "continuousFixture", "continuousTransport"]
    }

    func continuousRegression(_ name: String) async throws {
        if name == "implicitTimeline" || name == "implicitDuration" { return try await implicitTimeline(name) }
        if name == "expressionClock" { return try await expressionClock() }
        if name == "expressionPanel" { return try await expressionPanel() }
        if name == "expressionResave" { return try await expressionResave() }
        if name.hasPrefix("generator") { return try await generatorTime(name) }
        if name == "timelineDrag" { return try await timelineDrag() }
        if name == "timelineGroupDrag" { return try await timelineGroupDrag() }
        if name == "timelineViewport" { return try await timelineViewport() }
        if name == "timelineFrames" {
            let fps = RationalFPS.fps29_97
            let duration = fps.frameTime(index: 150_003)
            let edge = fps.frameTime(index: 24)
            var schedule = TimelineProbeTimes(marks: [0, edge, edge.nextUp, duration - 0.001],
                                              duration: duration, fps: fps, evidence: .frames)
            var seen = 0, last = -1.0
            while schedule.nextTime < duration {
                let start = schedule.nextTime
                let batch = schedule.takeBatch()
                try check(batch.first == start && batch.count <= 24, "Wrong batch start or over-allocation")
                for t in batch {
                    try check(t > last && t < duration, "Duplicate frame or probe beyond the end")
                    last = t
                    if t == edge.nextUp || t == duration - 0.001 { continue }
                    try check(t == fps.frameTime(index: seen), "Skipped frame \(seen)")
                    seen += 1
                }
            }
            try check(seen == 150_003 && last == duration - 0.001 && schedule.nextTime == duration,
                      "Truncated a long or fractional timeline")
            return
        }
        if name == "timelineHole" {
            try await openModule(#"""
                export const duration=3;
                export function frameSVG(t) {
                  if(t>=1 && t<1.5) throw Error("Unobservable");
                  return '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 16"><circle id="dot" r="6"/></svg>';
                }
                """#)
            try await awaitProjection(incomplete: true)
            let spans = store.timelineRows.flatMap(\.observations).first { $0.label == "dot" }?.appearances
            try check(spans == [.init(start: 0, end: 1, evidence: .frames),
                                .init(start: 1.5, end: 3, evidence: .frames)] && store.currentTime == 0,
                      "A failed time either filled the hole or erased valid observations")
            return
        }
        if name == "timelineBlank" {
            try await openModule(#"""
                export const duration=6;
                export function frameSVG(t) {
                  if(t<2 || t>=4) return '';
                  return '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 16"><circle id="late" r="6"/></svg>';
                }
                """#)
            try await awaitProjection()
            guard let late = store.timelineRows.flatMap(\.observations).first(where: { $0.label == "late" }) else {
                throw Failure("An empty start suppressed the rest of the timeline")
            }
            try check(store.currentTime == 0 && late.appearances == [.init(start: 2, end: 4, evidence: .source)],
                      "Filled blank head or tail")
            try check(await store.revisit(late), "Could not navigate from empty opening")
            await store.seek(to: 5)
            try check(await store.revisit(late), "Could not navigate from empty ending")
            return
        }
        if name == "timelineInventory" { return try await timelineInventory() }
        if name == "timelineObservation" || name == "timelineSwitch" { return try await timelineObservation(name) }
        if name.hasPrefix("tide") { return try await tideLetter(export: name == "tideOutput") }
        if name == "rigDuet" { return try await rigDuet() }
        if name == "nativeBeacon" { return try await nativeBeacon() }
        if name.hasPrefix("three") { return try await threeRegression(name) }
        if name == "continuousFixture" { return try await continuousFixture() }
        if name == "continuousTransport" {
            let source = #"""
            export const shots=[{id:'first',start:0,end:1},{id:'second',start:1,end:4}];
            export const duration=4;
            export async function frameSVG(seconds) {
              if(seconds===.25||seconds===1.25) await new Promise(done=>setTimeout(done,100));
              if(seconds===3.75) throw Error('refused frame');
              const shape=seconds<1?'<rect id="tile" x="4" y="0" width="12" height="12"/>':
                                    '<rect id="tile" x="34" y="0" width="12" height="12"/>';
              return '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 32">'+shape+'</svg>';
            }
            """#
            try await openModule(source)
            return try await transport()
        }
        if name.hasPrefix("library") { return try await libraryRegression(name) }
        if name == "stars" { return try await stars() }
        if name == "stackMenu" { return try await stackMenu() }
        if name == "paintOrder" { return try await paintOrder() }
        if name == "placementLocks" || name == "clockFallback" {
            let source = #"""
              const draw=(u,r)=>'<circle id="pin" cx="'+(100+u*10)+'" cy="20" r="'+r+'"/>';
              const windows=[{a:2,b:5,o:2,r:null}];
              export const duration=12;
              export function frameSVG(t) {
                return '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 800 90"><g id="wrapper">'+
                  windows.filter(w=>w.a<=t && t<w.b).map(w=>draw(t-w.o,w.r ?? w.o)).join("")+'</g></svg>';
              }
              """#
            try await openModule(name == "clockFallback" ? source : source.replacingOccurrences(of: "r:null", with: "r:8"))
            guard let id = store.placements.first?.id, let wrapper = store.findLayer(id: "wrapper", in: store.layers)
            else { throw Failure("Missing placement or persistent parent") }
            let version = store.draft.version
            if name == "clockFallback" {
                let request = store.placementIntent("slip", [id], delta: -4)
                let plan = try await store.planTimelineEdit(request)
                let result = await store.editTimeline(request)
                try check(!plan.ok && !result.applied && !store.canUndo && version == store.draft.version,
                          "Shifted a fallback radius with the origin")
                return
            }
            let mcp = MCPWorkbenchBridge(store: store)
            let move = store.placementIntent("move", [id], delta: 1)
            store.setLayerLocks(ids: [wrapper.id], locks: .init(all: true))
            for time in [0.0, 3, 10] {
                await store.seek(to: time)
                if time == 3 {
                    try check(store.findLayer(id: "pin", in: store.layers)?.locked == true, "No inherited lock")
                }
                let plan = try await store.planTimelineEdit(move)
                let result = await store.editTimeline(move)
                let external = await mcp.callTool(name: "motif_timeline_control", arguments: [
                    "action": .string("move"), "placementIds": .array([.string(id)]), "delta": .number(1)
                ])
                try check(!plan.ok && !result.applied && external.isError && !store.canUndo && version == store.draft.version,
                          "Parent lock bypassed at \(time)")
            }
            store.setLayerLocks(ids: [wrapper.id], locks: .init())
            let unlocked = await store.editTimeline(move)
            try check(unlocked.applied, unlocked.reason ?? "Unlock did not permit move")
            return
        }
        if name == "nestedClock" {
            try await openModule(#"""
              export const duration=12;
              const one=[{a:2,b:8,z:2}], two=[{a:1,b:5,z:1}];
              const draw=u=>'<circle cx="'+(u*10+10)+'" r="8"/>';
              const child=(time,placements)=>placements.filter(p=>p.a<=time && time<p.b).map(p=>draw(time-p.z)).join("");
              export function frameSVG(t) {
                return '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 80 40">'+
                  child(Math.floor(t*24)/24,one)+child(t*2,two)+'<path d="M0 0H'+t+'"/></svg>'
              }
              """#)
            await store.seek(to: 2.15)
            guard store.placements.count == 2, let first = store.placements.first, first.clock.parentFPS == 24 else {
                throw Failure("Separate parent calls not projected")
            }
            let failed = await store.editTimeline(store.placementIntent("move", [first.id], delta: 1/30))
            try check(!failed.applied && !store.dirty, "Unrepresentable child movement changed the source")
            let result = await store.editTimeline(store.placementIntent("move", [first.id], delta: 1/24))
            try check(result.applied, result.reason ?? "Child movement failed")
            try await reload()
            for frame in [60,62,63,64,66,69,72,76,241] {
                let time = Double(frame)/30
                await store.seek(to: time)
                let data: [Double] = try await read("return Array.from(document.querySelectorAll('circle'),n=>+n.getAttribute('cx'))")
                let x = store.placements.filter { $0.contains(time) }.compactMap { $0.clock.localTime(time).map { 10 * $0 + 10 } }
                try check(data == x, "Wrong child quantization \(data) vs \(x)")
            }
            return
        }
        if name == "effectIdentity" { return try await effectIdentity() }
        if name == "timingBatch" || name == "timingClocks" { return try await timingBatch(name) }
        if name == "timelineEdit" { return try await timelineEdit() }
        if name == "placementRows" {
            try await openModule(#"""
              export const duration=10;
              const sparkle = u => '<circle cx="' + (u * 10) + '" cy="12" r="8"/>';
              function draw(t, windows) {
                return windows.filter(w => w.a <= t && t < w.b)
                              .map(w => sparkle(t - w.zero)).join("")
              }
              const original = [{a:2,b:8,zero:2},{a:4,b:10,zero:4}];
              export function frameSVG(t){return '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 120 40">'+draw(t,original)+'</svg>'}
              """#)
            try check(store.placements.count == 2, "Missing off-screen source consumers")
            var members: [String: String] = [:]
            for t in [2.1, 4.002, 9, 6, 1, 4] {
                await store.seek(to: t)
                var pending = store.layers
                var count = 0
                while let layer = pending.popLast() {
                    pending += layer.children
                    guard layer.tag == "circle", layer.runtimeToken != nil else { continue }
                    count += 1
                    guard let placement = store.placement(for: layer), placement.contains(t),
                          let local = placement.clock.localTime(t) else { throw Failure("Missing active row \(t) \(layer)") }
                    try check(abs((Double(layer.svgAttrs?["cx"] ?? "") ?? -1) - local * 10) < 0.0001, "Wrong factory origin")
                    try check(members[placement.id] == nil || members[placement.id] == layer.permanentId, "Filtered rows changed identity at \(t)")
                    members[placement.id] = layer.permanentId
                }
                try check(count == store.placements.filter { $0.contains(t) }.count, "Unexpected row count")
            }
            try check(Set(members.values).count == 2, "Duplicate record identity")
            return
        }
        let cues = name == "cueGap" ? "export const cuts=[{id:'a',start:0,end:1},{id:'b',start:0.5,end:2}];" : ""
        let source = cues + #"""
        export const duration=8;
        export function frameSVG(t) {
          return `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 160 90">
          ${t>=0 && t<4 ? '<rect id="bgA" width="160" height="90" fill="blue"/>' : ''}
          ${t>=3.5 && t<8 ? '<rect id="bgB" width="160" height="90" opacity="0.5" fill="red"/>' : ''}
          ${t>=1 && t<7 ? `<circle id="actor" cx="${10*t}" cy="25" r="9" fill="gold"/>` : ''}
          ${t>=3.75 && t<4.25 ? `<text id="subtitle" x="${(t-3.75)*100}" y="70">word</text>` : ''}
          <path id="title" d="M0 0H20V8Z" fill="red"/></svg>`
        }
        """#
        try await openModule(source)
        try check(store.authorCues.count == (cues.isEmpty ? 0 : 2), "Unexpected fabricated author intervals")
        if name == "cueGap" {
            await store.setEditTimeTarget(.cue())
            for time in [0.75, 2, 8] {
                await store.seek(to: time)
                let (_, title) = try await element("#title")
                let res = await store.changeProperty(layerId: title.permanentId, key: "fill", value: "black")
                try check(!res.applied && !store.canUndo && store.files[store.entry] == source,
                          "Missing local target wrote through to the entire instance")
            }
            await store.seek(to: 0.75)
            await store.setEditTimeTarget(.instance)
        }
        if name == "moveB" {
            await store.seek(to: 3.9)
            let (_, actor) = try await element("#actor")
            guard let b = store.placements.first(where: { $0.label == "bgB" }) else { throw Failure("Missing bgB") }
            let intent = store.placementIntent("move", [b.id], delta: -0.5)
            let option = try await store.planTimelineEdit(intent)
            try check(option.ok, option.reason ?? "Move B refused")
            let result = await store.editTimeline(intent, reviewed: option.digest)
            try check(result.applied, result.reason ?? "Could not move B")
            try await reload()
            for t in [2.99,3,3.49,3.8,4,4.25,7.49,7.5] {
                await store.seek(to: t)
                let ok: Bool = try await read("""
                const sub=document.getElementById('subtitle')
                return !!document.getElementById('bgB')===(t>=3 && t<7.5) &&
                    !!document.getElementById('bgA')===(t<4) &&
                    (!sub || +sub.getAttribute('x')===(t-3.75)*100)
                """, ["t":t])
                try check(ok, "B residual or subtitle phase")
                if t < 7 {
                    let (_, same) = try await element("#actor")
                    try check(same.permanentId == actor.permanentId, "B changed existing actor")
                }
            }
            await store.seek(to: 3.9)
            let edit = await store.changeProperty(layerId: actor.permanentId, key: "fill", value: "white")
            try check(edit.applied, edit.reason ?? "Actor edit after move")
            try await reload()
            for t in [4.24, 3.4, 2.5, 3.9] {
                await store.seek(to: t)
                let valid: Bool = try await read("""
                    const a=document.getElementById('actor'), sub=document.getElementById('subtitle')
                    return a.getAttribute('fill')==='white' && +a.getAttribute('cx')===10*t &&
                        !!document.getElementById('bgB')===(t>=3) &&
                        (t<3.75 ? !sub : +sub.getAttribute('x')===(t-3.75)*100)
                    """, ["t":t])
                try check(valid, "Retiming and actor edit changed another layer")
            }
            return
        }
        if name != "continuous" {
            if name == "window" {
                await store.seek(to: 0.125)
                await store.setEditTimeTarget(.window(0.125, 0.12525))
            }
            let (_, title) = try await element("#title")
            let res = await store.changeProperty(layerId: title.permanentId, key: "fill", value: "black")
            try check(res.applied, res.reason ?? "Time-targeted property failed")
            try await reload()
            for t in [0.12499, 0.125, 0.12524, 0.12525, 3.9] {
                await store.seek(to: t)
                let fill: String = try await read("return document.querySelector('#title').getAttribute('fill')")
                try check(fill == (name == "cueGap" || (0.125..<0.12525).contains(t) ? "black" : "red"),
                          "Incorrect local time domain")
            }
            return
        }
        try check(store.placements.count == 4, "Expected four known windows")
        var identity: String?, token: String?
        for t in [3.9, 4.25, 3.5, 4, 3.49, 3.9] {
            await store.seek(to: t)
            let ids: [String] = try await read("return [...document.querySelectorAll('svg [id]')].map(n=>n.id)")
            try check(ids.contains("bgA") == (t < 4) && ids.contains("bgB") == (t >= 3.5)
                      && ids.contains("subtitle") == (3.75..<4.25).contains(t), "Window mismatch")
            for id in ids { try check(store.findLayer(id: id, in: store.layers) != nil, "Unselectable \(id)") }
            let (_, actor) = try await element("#actor")
            try check(store.placement(for: actor)?.start == 1, "Missing actor window")
            try check(identity == nil || identity == actor.permanentId, "Actor identity split")
            try check(token != actor.runtimeToken, "Node token reused")
            identity = actor.permanentId
            token = actor.runtimeToken
        }
        let change = await store.changeProperty(layerId: identity!, key: "fill", value: "white")
        try check(change.applied, change.reason ?? "Actor edit failed")
        try await reload()
        for t in [3.9, 2, 4, 6, 7] {
            await store.seek(to: t)
            let ok: Bool = try await read("""
                const a=document.getElementById('actor'),sub=document.getElementById('subtitle');
                return (t>=7 ? !a : a.getAttribute('fill')==='white' && +a.getAttribute('cx')===t*10)
                    && (!sub || +sub.getAttribute('x')===(t-3.75)*100)
                """, ["t": t])
            try check(ok, "Unrequested movement or sibling phase change")
        }
    }

    func paintOrder() async throws {
        let source = #"""
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 120 90">
          <defs>
            <clipPath id="clip"><circle cx="60" cy="45" r="39"/></clipPath>
            <mask id="reveal"><rect width="90" height="90" fill="white"/></mask>
            <filter id="soft"><feGaussianBlur stdDeviation="0.2"/></filter>
            <symbol id="base"><rect width="3" height="3" fill="gold"/></symbol>
            <g id="copy"><use href="#base"/></g>
          </defs>
          <rect id="mat" width="120" height="90" fill="white"/>
          <g id="stack" clip-path="url(#clip)" mask="url(#reveal)" transform="translate(1 0)" opacity="0.82">
            <rect id="red" x="10" y="8" width="62" height="72" fill="red" opacity="0.82"/>
            <rect id="blue" x="48" y="18" width="61" height="60" fill="blue" opacity="0.78"/>
          </g>
          <g id="other" opacity=".4"><use href="#copy" x="110" filter="url(#soft)"/></g>
        </svg>
        """#
        try source.write(to: root.appendingPathComponent("test.svg"), atomically: true, encoding: .utf8)
        try check(await store.openProject(url: root), "Open alpha group")
        try await reload()
        func sample() async throws -> ([String],[NSColor]) {
            let hits: [String] = try await read("""
                const svg=document.querySelector('svg'), p=new DOMPoint(60,45).matrixTransform(svg.getScreenCTM());
                return document.elementsFromPoint(p.x,p.y).map(el=>el.id).filter(s=>s==='red'||s==='blue')
                """)
            let shot = try await webView.takeSnapshot(configuration: nil)
            guard let data = shot.tiffRepresentation, let image = NSBitmapImageRep(data: data) else { throw Failure("Missing composite") }
            let samples = [0.5,0.37,0.05].compactMap { x in
                image.colorAt(x: Int(Double(image.pixelsWide) * x), y: image.pixelsHigh / 2)?.usingColorSpace(.sRGB)
            }
            try check(samples.count == 3, "Missing pixel samples")
            return (hits, samples)
        }
        let (before, a) = try await sample()
        try check(before == ["blue","red"] && a[0].blueComponent > a[0].redComponent, "Incorrect initial paint \(before) \(a)")
        let (_, red) = try await element("#red")
        let result = await store.reorderSelectedLayer(direction: "up", layerId: red.id)
        try check(result?.applied == true, result?.reason ?? "Cannot change paint order")
        try await reload()
        let (after, b) = try await sample()
        try check(after == ["red","blue"] && b[0].redComponent > b[0].blueComponent &&
                  a[1] == b[1] && a[2] == b[2], "Changed nonoverlap, or no overlap change \(after) \(b)")
        let (_, moved) = try await element("#red")
        try check(moved.permanentId == red.permanentId && moved.svgParentMatrix == red.svgParentMatrix,
                  "Order changed source identity or parent transform")
        let prior = store.files
        let (_, other) = try await element("#other")
        let rejected = await store.reorderSelectedLayer(direction: "up", targetParentId: other.id, layerId: moved.id)
        try check(rejected?.applied == false && store.files == prior, "Cross-mask change leaked")
        await store.undo()
        try await reload()
        let (restored, c) = try await sample()
        try check(restored == before && a == c && store.files[store.entry] == source, "Paint order undo did not restore source or pixels")
    }

    func effectIdentity() async throws {
        let first = #"<animate attributeName="opacity" values="0;1" begin="0s" dur="2s" fill="freeze"/>"#
        let second = #"<animate attributeName="opacity" values="0.1;0.5;0.9" keyTimes="0;0.5;1" begin="1s" dur="2s" fill="freeze"/>"#
        let added = #"<animate attributeName="opacity" values="0.3;0.4" begin="0s" dur="1s"/>"#
        let source = #"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 120 120"><rect id="x" width="100" height="100">"# + first + second + "</rect></svg>"
        try source.write(to: root.appendingPathComponent("test.svg"), atomically: true, encoding: .utf8)
        try check(await store.openProject(url: root), "Open stacked effects")
        try await reload()
        await store.seek(to: 2)
        let (_, target) = try await element("#x")
        let tracks = store.tracks(for: target, key: "opacity")
        guard tracks.count == 2, let track = tracks.first(where: { $0.keyframes.count == 3 }) else {
            throw Failure("Stacked SMIL tracks not projected")
        }
        await store.selectTimelineTrack(track, key: track.keyframes[1])
        let moved = await store.editAnimationKeyframe(action: "move", layerId: target.id, propertyKey: "opacity",
            mechanism: track.mechanism, time: 2.12525, keyframeId: track.keyframes[1].id, expectedTrack: track)
        try check(moved.applied, moved.reason ?? "Cannot move source stop")
        try await reload()
        guard let revised = store.files[store.entry], revised.contains(first) else { throw Failure("First effect damaged") }
        try check(store.selectedTrackId == track.id, "Edited effect lost its source anchor")
        store.enqueueSourceText(file: store.entry, newText: revised.replacingOccurrences(of: first, with: added + first))
        try check(await store.flushSourceText(), "Manual insertion failed")
        try await reload()
        let (_, owner) = try await element("#x")
        let updated = store.tracks(for: owner, key: "opacity")
        try check(updated.count == 3 && store.selectedTrackId == track.id &&
                  updated.first { $0.id == track.id }?.keyframes[1].time == MediaTick.fromSeconds(2.12525),
                  "Preceding effect stole selection \(updated.map(\.id)) / \(String(describing: store.selectedTrackId))")
    }

    func timingBatch(_ name: String) async throws {
        let source = #"""
        export const duration=15
        const draw=u=>'<circle cx="'+(150 + u*10)+'" cy="10" r="8"/>'
        const spans=[{a:1,b:4,o:1,v:1,z:0},{a:6,b:8,o:5,v:-2,z:3},{a:10,b:11,o:10,v:0,z:5}]
        export function frameSVG(t){
          return '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 500 80">'+
            spans.filter(w=>t>=w.a && t<w.b).map(w=>draw(((t-w.o)*w.v+w.z)%7)).join("")+
            '<text id="keep" y="60">'+t+'</text></svg>'
        }
        """#
        try await openModule(source)
        let ids = store.placements.map(\.id)
        try check(ids.count == 3, "Missing known consumers")
        await store.seek(to: 6.125)
        if name == "timingClocks" {
            for command in [store.placementIntent("slip", [ids[1]], delta: 0.25),
                            store.placementIntent("stretch", [ids[1]], at: 9),
                            store.placementIntent("rate", [ids[1]], rate: 0)] {
                let changed = await store.editTimeline(command)
                try check(changed.applied, changed.reason ?? "Clock edit failed")
                try await reload()
            }
            for t in [6,7,8.75] {
                await store.seek(to: t)
                let x: Double = try await read("return +document.querySelector('circle').getAttribute('cx')")
                try check(abs(x - 162.5) < 0.00001, "Freeze phase \(x)")
            }
            return
        }
        let args: [String: MotifJSONValue] = [
            "action":.string("ripple"),"placementIds":.array(ids.suffix(2).map(MotifJSONValue.string)),
            "gaps":.array([.object(["start":.number(4),"end":.number(6)]),.object(["start":.number(8),"end":.number(10)])]),
            "dryRun":.bool(true)
        ]
        let mcp = MCPWorkbenchBridge(store: store)
        let gaps = [4,8].map { MediaTimeRange(start: .fromSeconds(Double($0)), duration: .fromSeconds(2)) }
        let request = store.placementIntent("ripple", Array(ids.suffix(2)), gaps: gaps)
        let local = try await store.planTimelineEdit(request)
        let plan = try jsonResult(await mcp.callTool(name: "motif_timeline_control", arguments: args))
        try check(plan["digest"] as? String == local.digest && local.ok, "Different GUI and MCP plan")
        store.motion.lockedPlacements.insert(ids[2])
        let failed = await store.editTimeline(request)
        try check(!failed.applied && !store.canUndo && store.files[store.entry] == source, "Locked member wrote partially")
        store.motion.lockedPlacements.remove(ids[2])
        let applied = await store.editTimeline(request, reviewed: local.digest)
        try check(applied.applied, applied.reason ?? "Ripple failed")
        try await reload()
        try check(store.placements.map(\.start) == [1,4,6], "Wrong ripple destinations")
        await store.undo()
        try await reload()
        try check(!store.canUndo && store.files[store.entry] == source, "Ripple history is not atomic")
    }

    private func expressionResave() async throws {
        let source = #"""
            export const duration=6;
            export function frameSVG(t) {
              const y = t < 3 ? t * 4 : t < 3.0001 ? 12 : 12 + (t - 3.0001) * 50;
              return `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 640 480">
                <circle id="tip" cx="${t>=2 && t<2.0001 ? 20.00001 : 20}" cy="${y}" r="5"/>
              </svg>`;
            }
            """#
        try await openModule(source)
        let (_, layer) = try await element("#tip")
        let times = [0.0, 1, 2, 2.0001, 3, 4]
        for (t,v) in zip(times, [0, 0.25, 0.5, 0.50001, 0.75, 1]) {
            let edit = await store.editAnimationKeyframe(action: "upsert", layerId: layer.permanentId,
                                                         propertyKey: "opacity", time: t, value: String(v))
            try check(edit.applied, edit.reason ?? "Write opacity")
            try await reload()
        }
        try check(await store.saveProject(), "Save baseline")
        let file = root.appendingPathComponent(store.entry)
        let bytes = try Data(contentsOf: file)
        func sample() async throws -> [String] {
            try await read("""
                return [0,1,1.99999,2,2.00005,2.0001,3,3.00005,3.0001,3.001,4].map(t => {
                  const svg = new DOMParser().parseFromString(window.__motifMod.frameSVG(t),'image/svg+xml');
                  const el = svg.getElementById('tip');
                  return ['cx','cy','opacity'].map(key=>el.getAttribute(key)).join('/');
                });
                """)
        }
        let baseline = try await sample()
        try check(baseline[4].hasPrefix("20.00001/") && baseline[5].hasSuffix("/0.50001") &&
                  baseline[6].contains("/12/") && baseline[7].contains("/12/") && !baseline[9].contains("/12/"),
                  "Pulse, pause or precision lost in baseline · \(baseline)")
        var documents = Set<String>()
        for round in 1...100 {
            try check(await store.openProject(url: root), "Reopen \(round)")
            try await reload()
            guard let documentId = store.draft.version?.documentId, documents.insert(documentId).inserted else {
                throw Failure("Reused document \(round)")
            }
            let tracks = store.animationTracks.filter { $0.propertyKey == "opacity" }
            try check(tracks.count == 1 && tracks[0].editable && tracks[0].keyframes.map { $0.time.seconds } == times,
                      "Authored stops changed at \(round)")
            try check(try await sample() == baseline, "Animation drift at \(round)")
            try check(await store.saveProject(), "Save \(round)")
            try check(!store.dirty && !store.canUndo && (try Data(contentsOf: file)) == bytes, "Source drift at \(round)")
        }
    }

    private func expressionClock() async throws {
        let expression = "300 + Math.sin(seconds * 3) * 20"
        let source = #"""
            export const duration=6;
            export function frameSVG(seconds) {
              const height = 300 + Math.sin(seconds * 3) * 20;
              return `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 640 480">
                <rect id="flag" x="${seconds>=2 && seconds<2.0001 ? 20.00001 : 20}" y="${height}" width="8" height="9"/>
              </svg>`;
            }
            """#
        try await openModule(source)
        await store.seek(to: 2)
        let (_, layer) = try await element("#flag")
        let id = layer.permanentId
        let before = store.draft.version
        let props = await store.inspectLayerProperties(forLayerId: id)
        guard let field = props.first(where: { $0.propertyKey == "y" }), field.expressionText == expression,
              let calculation = field.calculation, let base = field.confirmedParams.first,
              let loc = base.sourceLocation, field.canExpressionWrite else {
            throw Failure("Missing private expression or operand · \(props.first { $0.propertyKey == "y" }?.expressionText ?? "-")")
        }
        try check(calculation.samples.count == 129 && abs(calculation.value-(300+sin(6.0)*20)) < 1e-9, "Bad evaluation")
        let mcp = MCPWorkbenchBridge(store: store)
        let proposed = try jsonResult(await mcp.callTool(name: "motif_calculate_expression", arguments: [
            "layerId": .string(id), "propertyKey": .string("y"), "expected": .string(expression),
            "values": .object([base.id:.number(270)])
        ]))
        try check(abs((proposed["value"] as? Double ?? 0) - (calculation.value - 30)) < 1e-9 &&
                  store.draft.version == before && !store.canUndo && store.animationTracks.isEmpty,
                  "Parameter preview mutated source or produced stops")
        store.autoUpdate = false
        let reply = try jsonResult(await mcp.callTool(name: "motif_edit_expression", arguments: [
            "layerId": .string(id), "propertyKey": .string("y"), "expected": .string("300"),
            "file": .string(loc.file), "start": .number(Double(loc.start)), "end": .number(Double(loc.end)),
            "replacement": .string("270")
        ]))
        let accepted = source.replacingOccurrences(of: "300", with: "270")
        try check(reply["applied"] as? Bool == true && store.files[store.entry] == accepted, "Wrong operand edit · \(reply)")
        await store.manualRefreshStage()
        try await reload()
        store.autoUpdate = true
        let marks = [(0.0,0.0), (1.0,-10.0), (2.0,-20.0), (3.0,-30.0), (3.0001,-30.00001), (3.0002,-30.0), (5.0,0.0)]
        for (t,y) in marks {
            let edit = await store.editAnimationKeyframe(action:"upsert",layerId:id,propertyKey:"transform",time:t,
                                                        value:"translate(0 \(y))")
            try check(edit.applied, "Additive transform at \(t) · \(edit.reason ?? "")")
            try await reload()
        }
        try check(await store.saveProject(), "Save adjustment")
        let path = root.appendingPathComponent(store.entry)
        let edited = try String(contentsOf: path, encoding: .utf8)
        let revised = edited.replacingOccurrences(of: "sampleMotion", with: "interpolate")
            .replacingOccurrences(of: "sequence", with: "curveData")
            .replacingOccurrences(of: "function interpolate(curveData, time, fallback) {",
                                  with: "function interpolate(curveData,\n time, fallback) { /* human edit */")
        try check(revised != edited && revised.contains("270 + Math.sin(seconds * 3) * 20"), "Lost program or sampler")
        try revised.write(to: path, atomically: true, encoding: .utf8)
        try check(await store.openProject(url: root), "Reopen adjustment after rename")
        try await reload()
        await store.seek(to: 2)
        let (_, rebound) = try await element("#flag")
        let tracks = store.animationTracks.filter { $0.propertyKey == "transform" }
        guard tracks.count == 1, let track = tracks.first, track.isRealKeyframeTrack, track.editable,
              track.keyframes.count == marks.count else { throw Failure("Missing editable manual adjustment after refactor · \(tracks.count)") }
        try check(zip(track.keyframes, marks).allSatisfy { abs($0.time.seconds-$1.0) < 1e-9 }, "Manual stop simplified")
        let changed = await store.editAnimationKeyframe(action: "update", layerId: rebound.permanentId, propertyKey: "transform",
            time: 1, value: "translate(0 -12)", keyframeId: track.keyframes[1].id, expectedTrack: track)
        try check(changed.applied, changed.reason ?? "Edit after rename")
        try await reload()
        try check(store.files[store.entry]?.components(separatedBy: "function interpolate(").count == 2 &&
                  store.files[store.entry]?.contains("human edit") == true, "Duplicated or reformatted sampler")
        for (t,dy) in [(1.0,-12.0), (2.0,-20.0), (2.00005,-20.0005), (3.0,-30.0), (3.0001,-30.00001), (5,0)] {
            await store.seek(to:t)
            let actual: [Double] = try await read("""
                const el=document.getElementById('flag'), root=document.querySelector('svg');
                const world=root.getScreenCTM().inverse().multiply(el.getScreenCTM());
                return [+el.getAttribute('x'),+el.getAttribute('y'),world.f];
                """)
            try check(actual[0] == (t >= 2 && t < 2.0001 ? 20.00001 : 20) &&
                      abs(actual[1]-(270+sin(t*3)*20)) < 1e-9 && abs(actual[2]-dy) < 0.00001, "Lost pulse or adjustment \(t) · \(actual)")
        }
        await store.seek(to: 2)
        guard let clip = store.placement(for: rebound) else { throw Failure("Adding a manual track lost the clip") }
        for intent in [store.placementIntent("trimEnd", [clip.id], at: 4),
                       store.placementIntent("move", [clip.id], delta: 1),
                       store.placementIntent("trimStart", [clip.id], at: 2),
                       store.placementIntent("trimStart", [clip.id], at: 1),
                       store.placementIntent("trimEnd", [clip.id], at: 3),
                       store.placementIntent("trimEnd", [clip.id], at: 5),
                       store.placementIntent("stretch", [clip.id], at: 3)] {
            let result = await store.editTimeline(intent)
            try check(result.applied, "Retiming the adjusted layer failed · \(result.reason ?? "")")
            try await reload()
        }
        await store.seek(to: 1.5)
        let (_, shifted) = try await element("#flag")
        let properties = await store.inspectLayerProperties(forLayerId: shifted.permanentId)
        guard let mapped = store.animationTracks.first(where: { $0.propertyKey == "transform" }), mapped.editable,
              let equation = properties.first(where: { $0.propertyKey == "y" })?.calculation else {
            throw Failure("Adjustment or expression unavailable after retiming")
        }
        try check(mapped.phase?.sourceTime == 1 && mapped.phase?.rate == 2 &&
                  mapped.sourceSeconds(at: 2.5) == 3 && mapped.timelineSeconds(forSource: 2) == 2 &&
                  abs(equation.value - (270+sin(3.0)*20)) < 1e-9,
                  "Time domains disagree · \(mapped.phase?.sourceTime ?? -1), \(mapped.phase?.rate ?? -1), \(equation.value)")
        // A new stop is requested in project seconds. Moving an existing stop
        // uses the source times shown on the curve and checks its global pose.
        let insert = await store.editAnimationKeyframe(action: "upsert", layerId: shifted.permanentId,
            propertyKey: "transform", time: 1.75, value: "translate(0 -16)", expectedTrack: mapped)
        try check(insert.applied, "Retimed keyframe · \(insert.reason ?? "")")
        try await reload()
        guard let updated = store.animationTracks.first(where: { $0.propertyKey == "transform" }),
              let key = updated.keyframes.first(where: { $0.time.seconds == 1.5 }) else {
            throw Failure("Stop inserted at project time instead of source time")
        }
        let moved = await store.editAnimationKeyframe(action: "move", layerId: shifted.permanentId,
            propertyKey: "transform", time: 0.5, keyframeId: key.id, expectedTrack: updated)
        try check(moved.applied, "Retimed move · \(moved.reason ?? "")")
        try await reload()
        await store.seek(to: 1.25)
        let shift: String = try await read("return document.getElementById('flag').getAttribute('transform')")
        try check(shift == "translate(0 -16)", "Wrong adjustment after moving a key · \(shift)")
        try check(await store.saveProject(), "Save retimed adjustment")
        try check(await store.openProject(url: root), "Reopen retimed adjustment")
        try await reload()
        await store.seek(to: 2.000025)
        let x: Double = try await read("return +document.getElementById('flag').getAttribute('x')")
        try check(x == 20.00001 && store.animationTracks.first?.keyframes.count == marks.count+1,
                  "Retimed pulse or key lost after reopening")
    }

    private func generatorTime(_ name: String) async throws {
        let reject = name == "generatorReject"
        let source = #"""
            export const duration=15;
            const draw=(i,t)=>`<circle id="orb-${i}" r="4" cx="${10+t*2}" cy="${10+i*10}"/>`;
            export function frameSVG(t) {
              return `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 60">${Array.from({length:3}, (_,i)=>draw(i,t)).join("")}</svg>`
            }
            """#.replacingOccurrences(of: "10+t*2", with: reject ? "10+t*2+Math.random()" : "10+t*2")
        try await openModule(source)
        await store.seek(to: 4)
        let (_, selected) = try await element("#orb-1")
        if reject {
            try check(store.placement(for: selected) == nil && store.placements.isEmpty, "Random generator has a placement")
            let invalid = store.placementIntent("move", [selected.permanentId], delta: 1)
            try check(!(await store.editTimeline(invalid)).applied && !store.dirty && !store.canUndo &&
                      store.files[store.entry] == source, "Unproven member changed state")
            return
        }
        guard let actor = store.placement(for: selected) else { throw Failure("No generator member \(store.placements.map(\.label))") }
        let ids = store.placements.map(\.id)
        try check(ids.count == 3 && ids[1] == actor.id && Set(ids).count == 3, "Ambiguous index projection")
        store.revealInTimeline(selected)
        store.timelineSnapEnabled = false
        try await dragPlacement(actor, at: 0.5, by: 2)
        try check(store.placements.map(\.id) == ids, "Index lost after promotion")
        let offset = store.placements[1].start
        try check(abs(offset - 2) < 0.03, "Unexpected index shift \(offset)")
        let result = await store.editTimeline(store.placementIntent("split", [actor.id], at: 7))
        try check(result.applied, result.reason ?? "Cannot split one member")
        try await reload()
        let split = store.placements.map(\.id)
        try check(split.count == 4 && [split[0], split[1], split[3]] == ids, "Another ordinal was split")
        try check(await store.saveProject(), "Save generator")
        try check(await store.openProject(url: root), "Reopen generator")
        try await reload()
        let moved = await store.editTimeline(store.placementIntent("move", [split[2]], delta: 1))
        try check(moved.applied, moved.reason ?? "Right half failed after reopen")
        try await reload()
        for t in [0.0, 6, 8, 10, 7, 1, 3] {
            await store.seek(to: t)
            let x: [Double] = try await read("""
              return [0,1,2].map(i=>+(document.getElementById('orb-'+i)?.getAttribute('cx')??-1));
              """)
            let expected = t < offset || t == 7 ? -1 : 10 + 2 * (t - offset - (t >= 8 ? 1 : 0))
            try check(x[0] == x[2] && x[0] == 10 + 2 * t && abs(x[1]-expected) < 1e-8, "Generator changed peers at \(t) · \(x)")
        }
    }

    private func implicitTimeline(_ name: String) async throws {
        let source = (name == "implicitDuration" ? "export const duration = 5 * 3;\n" : "export const duration = 15;\n") + #"""
        const draw=(id,s)=>`<circle id="${id}" cx="${10+s*3}" cy="20" r="4"/>`;
        export function frameSVG(seconds) {
          return `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 60">${draw("a",seconds)}${draw("b",seconds)}
            <rect id="blink" x="${seconds}" y="${seconds>=3&&seconds<3.0001?0.1:0}" width="4" height="5"/></svg>`
        }
        """#
        try await openModule(source)
        await store.seek(to: 3)
        let (_, layer) = try await element("#a")
        let (_, blink) = try await element("#blink")
        guard let actor = store.placement(for: layer), let pulse = store.placement(for: blink) else {
            throw Failure("No implicit placement binding: \(store.placements.map(\.label)), \(store.statusMessage)")
        }
        try check(actor.end == 15 && pulse.id != actor.id && store.placements.count == 3, "Incorrect initial source extents")
        func edit(_ action: String, _ id: String, at: Double? = nil, delta: Double? = nil) async throws {
            let request = store.placementIntent(action, [id], at: at, delta: delta)
            let option = try await store.planTimelineEdit(request)
            try check(option.ok, option.reason ?? "Missing \(action) plan")
            let result = await store.editTimeline(request, reviewed: option.digest)
            try check(result.applied, "\(action): \(result.reason ?? "")")
            try await reload()
        }
        try await edit("move", actor.id, delta: 2)
        try check(store.placements.first?.end == 17 && store.duration == 15, "Tail truncated or duration changed")
        let (_, moved) = try await element("#a")
        try check(layer.permanentId == moved.permanentId, "Lost identity while creating a window")
        await store.undo()
        try await reload()
        try check(store.files[store.entry] == source && !store.canUndo && !store.dirty, "First gesture was not atomic")
        await store.redo()
        try await reload()
        try await edit("trimEnd", actor.id, at: 8)
        try await edit("trimStart", actor.id, at: 3)
        try await edit("trimStart", actor.id, at: 2)
        try await edit("stretch", actor.id, at: 14)
        try await edit("stretchStart", actor.id, at: 8)
        try await edit("split", actor.id, at: 10)
        let right = store.placements[1]
        try check(right.id != actor.id && right.start == 10, "No separate right side")
        try await edit("move", pulse.id, delta: 1)
        try check(try String(contentsOf: root.appendingPathComponent(store.entry), encoding: .utf8) == source,
                  "Editing wrote without explicit save")
        try check(await store.saveProject(), "Could not save generated windows")
        try check(await store.openProject(url: root), "Could not reopen generated windows")
        try await reload()
        try await edit("move", right.id, delta: 0.5)
        for (time, expected) in [(10.5,16.0), (4.00005,-1.0), (4.001,-1.0), (3.0,-1.0), (9.0,13.0), (10.0,-1.0), (8.0,10.0)] {
            await store.seek(to: time)
            let values: [Double] = try await read("""
                return [+(document.getElementById('a')?.getAttribute('cx') ?? -1),
                        +document.getElementById('b').getAttribute('cx'),
                        +document.getElementById('blink').getAttribute('y')];
                """)
            try check(values == [expected, 10 + time * 3, time == 4.00005 ? 0.1 : 0], "Wrong time mapping or pulse \(values)")
        }
    }

    func timelineEdit() async throws {
        let source = #"""
        const sparkle = u => '<circle cx="' + (u * 100) + '" cy="10" r="8"/>';
        function draw(t, windows) {
            return windows.filter(w => w.a <= t && t < w.b).map(w => sparkle(t - w.zero)).join("")
        }
        const original = [{a:2,b:8,zero:2}]; // keep
        export const duration = 12;
        export function frameSVG(t) {
            return '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 800 90">'+draw(t,original)+'<path d="M'+t+' 0h1"/></svg>'
        }
        """#
        try await openModule(source)
        try check(store.inTime == 0 && store.outTime == 12, "Default work area did not follow the first bound duration")
        try check(store.setExportMarks(start: 3.2, end: 7.7), "Cannot set explicit work area")
        guard let id = store.placements.first?.id else { throw Failure("No JS placement") }
        func edit(_ action: String, _ id: String, at: Double? = nil, delta: Double? = nil) async throws {
            let request = store.placementIntent(action, [id], at: at, delta: delta)
            let option = try await store.planTimelineEdit(request)
            try check(option.ok, option.reason ?? "No plan for \(action)")
            let result = await store.editTimeline(request, reviewed: option.digest)
            try check(result.applied, "\(action) failed \(result.reason ?? "")")
            try await reload()
        }
        try await edit("move",id,delta:1)
        try check(store.files[store.entry] == source.replacingOccurrences(of: "a:2,b:8,zero:2", with: "a:3,b:9,zero:3"), "Move wrote unrelated bytes")
        await store.undo()
        try await reload()
        try check(store.files[store.entry] == source, "Undo move")
        await store.redo()
        try await reload()
        await store.seek(to: 5)
        try await edit("trimStart",id,at:3.75)
        try await edit("trimEnd",id,at:8.25)
        await store.seek(to: 5.12525)
        guard let original = store.placements.first, await store.selectPlacement(original) else { throw Failure("Cannot select original") }
        try await edit("split",id,at:5.12525)
        guard let right = store.placements.last, right.id != id else { throw Failure("Split right identity") }
        try check(store.selectedPlacementIDs == [right.id] && store.selectedLayer.flatMap { store.placement(for: $0) } == right,
                  "Split at playhead must select the validated half-open right consumer")
        try check(store.inTime == 3.2 && store.outTime == 7.7, "Rebinding reset explicit work area")
        try await edit("move",right.id,delta:0.25)
        try check(await store.saveProject(), "Save edited JS")
        try check(await store.openProject(url: root), "Reopen edited JS")
        try await reload()
        try check(store.placements.map(\.id) == [id,right.id], "Placement IDs changed after reopen")
        for t in [3.74,3.75,5.125249,5.12525,5.375249,5.37525,7,8.49,8.5] {
            await store.seek(to: t)
            let x: [Double] = try await read("return [...document.querySelectorAll('circle')].map(n=>+n.getAttribute('cx'))")
            let expected = (3.75..<5.12525).contains(t) ? [(t-3)*100] : (5.37525..<8.5).contains(t) ? [(t-3.25)*100] : []
            try check(x == expected, "Reopened phase \(x) instead of \(expected)")
        }
        try await edit("trimStart",right.id,at:5.75)
        try check(store.placements.first?.end == 5.12525, "Retiming right changed left")
    }

    func openModule(_ source: String) async throws {
        try source.write(to: root.appendingPathComponent("scene.js"), atomically: true, encoding: .utf8)
        try check(await store.openProject(url: root), "Open module")
        try await reload()
    }

    func awaitProjection(seconds: Double = 15, incomplete: Bool = false) async throws {
        let deadline = ContinuousClock.now + .seconds(seconds)
        while store.timelineSurvey.progress != nil && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(40))
        }
        try check(store.timelineSurvey.progress == nil && store.timelineSurvey.incomplete == incomplete,
                  "Missing complete timeline evidence for \(store.entry)")
    }

    private func timelineInventory() async throws {
        try await openModule(#"""
            export const duration=8, cuts=[{id:'unrelated',start:2.5,end:5.5}];
            export function frameSVG(t) {
              let body='<rect id="paper" width="24" height="24"/>';
              if(t>=1 && t<2.00025 || t>=6 && t<7) body+='<text id="caption" y="12">Line</text>';
              if(t>=5.001 && t<5.002) body+='<path id="flash" d="M0 0H8"/>';
              return '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24">'+body+
                (t<3?'<g id="early"/>':'<g id="late"/>')+'</svg>';
            }
            """#)
        let version = store.draft.version
        try await awaitProjection()
        let rows = store.timelineRows
        let members = rows.flatMap(\.observations)
        func item(_ name: String) throws -> TimelineLane.Observation {
            guard let info = members.first(where: { $0.label == name }) else {
                throw Failure("No \(name) in initial projection \(members.map(\.label))")
            }
            return info
        }
        let paper = try item("paper"), caption = try item("caption"), flash = try item("flash")
        try check(store.currentTime == 0 && store.placements.isEmpty && store.selectedLayer == nil,
                  "Survey moved the stage, selected a layer or invented an editable placement")
        try check(paper.appearances == [.init(start: 0, end: 8, evidence: .source)] &&
                  flash.appearances == [.init(start: 5.001, end: 5.002, evidence: .source)] &&
                  caption.appearances == [.init(start: 1, end: 2.00025, evidence: .source),
                                          .init(start: 6, end: 7, evidence: .source)], "Wrong appearance evidence")
        await store.seek(to: 4)
        try check(rows.map(\.id) == store.timelineRows.map(\.id), "Moving through the gap replaced the inventory")
        store.timelineView.activeOnly = true
        try check(!store.timelineRows.flatMap(\.observations).contains { $0.id == caption.id }, "Active filter filled gap")
        store.timelineView.activeOnly = false
        try check(await store.revisit(flash, at: 5.001), "Sub-frame witness did not resolve")
        try check(await store.revisit(caption, at: 1), "Past witness did not resolve")
        let (_, real) = try await element("#caption")
        try check(real.permanentId == caption.identity, "Wrong live caption")
        await store.seek(to: 4)
        let mcp = MCPWorkbenchBridge(store: store)
        let reply = try jsonResult(await mcp.callTool(name: "motif_timeline_control", arguments: [
            "action": .string("view"), "query": .string("caption"), "layerId": .string(caption.identity), "pin": .bool(true)
        ]))
        let row = (reply["rows"] as? [[String:Any]])?.first
        let mapped = (row?["members"] as? [[String:Any]])?.first
        let spans = mapped?["appearances"] as? [[String:Any]]
        try check(store.currentTime == 4 && reply["rowCount"] as? Int == 1 &&
                  row?["permanentId"] as? String == real.permanentId && spans?.count == 2 &&
                  spans?.last?["evidence"] as? String == "source" && spans?.last?["start"] as? Double == 6,
                  "View did not return both offline intervals")
        let action: [String:MotifJSONValue] = ["action": .string("selectAppearance"), "layerId": .string(caption.identity)]
        let invalid = await mcp.callTool(name: "motif_timeline_control", arguments: action.merging(["time": .number(4)]) { $1 })
        try check(invalid.isError && store.currentTime == 4, "Accepted a gap as a witness")
        let selected = try jsonResult(await mcp.callTool(name: "motif_timeline_control",
                                    arguments: action.merging(["time": .number(6)]) { $1 }))
        try check(selected["selectedPermanentId"] as? String == caption.identity && store.currentTime == 6 &&
                  store.draft.version == version && !store.dirty && !store.canUndo, "Selecting an interval changed the project")
    }

    private func timelineObservation(_ name: String) async throws {
        let source = #"""
            export const duration=4;
            export function frameSVG(t) {
              const u=t%2;
              let body='<rect id="steady" width="24" height="24"/>';
              if(u>=.5 && u<1) body+='<circle id="pulse" r="3"/>';
              return '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24">'+body+'</svg>';
            }
            """#
        try await openModule(name == "timelineSwitch" ? source.replacingOccurrences(of: "duration=4", with: "duration=300") : source)
        if name == "timelineSwitch" {
            guard let original = store.timelineRows.flatMap(\.observations).first(where: { $0.label == "steady" }) else {
                throw Failure("Missing initial observation")
            }
            try check(store.timelineSurvey.progress != nil, "Expected an in-flight observation")
            try check(await store.closeProject(), "Closing the surveyed project")
            let other = root.appendingPathComponent("other")
            try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
            try source.replacingOccurrences(of: "pulse", with: "fresh")
                .write(to: other.appendingPathComponent("scene.js"), atomically: true, encoding: .utf8)
            try check(await store.openProject(url: other), "Open replacement")
            try await reload()
            try await awaitProjection()
            let after = store.timelineRows.flatMap(\.observations)
            try check(after.contains { $0.label == "fresh" } && !after.contains { $0.label == "pulse" },
                      "Previous scan leaked across project versions")
            try check(!(await store.revisit(original)), "Accepted a stale observation in a new document")
            return
        }
        try await awaitProjection()
        let rows = store.timelineRows
        guard let pulse = rows.flatMap(\.observations).first(where: { $0.label == "pulse" }) else {
            throw Failure("Missing offscreen pulse")
        }
        try check(pulse.appearances == [.init(start: 0.5, end: 1, evidence: .frames),
                                        .init(start: 2.5, end: 3, evidence: .frames)],
                  "Invented a continuous pulse or certified programmatic motion")
        try check(await store.revisit(pulse, at: 2.5), "Could not seek to the second pulse")
        try check(store.selectedLayer?.persistentIdentity == pulse.identity && store.timelineRows.map(\.id) == rows.map(\.id),
                  "New frame replaced the selected row")
    }

    func continuousFixture() async throws {
        let copy = root.appendingPathComponent("demo")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "fixtures/standard-layer-demo"), to: copy)
        try check(await store.openProject(url: copy), "Open unadapted standard demo copy")
        try await reload()
        await store.seek(to: 3.9)
        let (_, group) = try await element("#hero-emblem")
        store.selectLayer(group.id, jumpToSource: false)
        let left = store.findLayer(id: "badge-left", in: store.layers)?.permanentId
        let right = store.findLayer(id: "badge-right", in: store.layers)?.permanentId
        try check(left != nil && right != nil && left != right, "Shared badge instances merged")
        await store.seek(to: 4.5)
        let (_, rebound) = try await element("#hero-emblem")
        try check(rebound.permanentId == group.permanentId && store.selectedLayer?.permanentId == group.permanentId &&
                  rebound.runtimeToken != group.runtimeToken, "Persistent object split or token reused")
        let result = await store.changeProperty(layerId: group.permanentId, key: "opacity", value: "0.43")
        try check(result.applied, result.reason ?? "Whole instance edit")
        try await reload()
        for t in [4.5, 0, 4, 3.99] {
            await store.seek(to: t)
            let ok: Bool = try await read("""
                return +getComputedStyle(document.getElementById('hero-emblem')).opacity===.43 &&
                    getComputedStyle(document.getElementById('emblem-halo')).mixBlendMode==='multiply'
                """)
            try check(ok, "Whole-instance edit or compositing failed")
        }
        await store.setEditTimeTarget(.window(3.75, 4.25))
        let created = await store.createVectorShape(kind: .rectangle)
        guard let id = created?.layerId, created?.applied == true else { throw Failure(created?.reason ?? "Interval insert") }
        try await reload()
        for t in [4.25, 3.75, 4.1, 3, 7] {
            await store.seek(to: t)
            try check((store.findLayer(id: id, in: store.layers) != nil) == (3.75..<4.25).contains(t),
                      "Insertion crossed explicit boundaries")
        }
    }
}

extension EditorRoundTripProbe {
    func stars() async throws {
        let groups = (0..<100).map { i in
            "${t>=\(i / 10) && t<\(i / 10 + 1) ? '<circle id=\"star-\(i)\" cx=\"\(5 + i%10 * 9)\" cy=\"10\" r=\"3\" fill=\"gold\"/>' : ''}"
        }
        try await openModule("""
            export const duration=10;
            export function frameSVG(t){return `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 24">
              \(groups.joined(separator: "\n  "))
            </svg>`}
            """)
        let original = store.files
        let mcp = MCPWorkbenchBridge(store: store)
        let clips = store.placements
        let rows = store.timelineRows
        try check(clips.count == 100 && rows.count == 10, "Expected 100 clips / 10 rows, got \(clips.count) / \(rows.count)")
        guard let target = clips.first(where: { $0.label == "star-59" }) else { throw Failure("Unknown off-screen target") }
        let pick = try jsonResult(await mcp.callTool(name: "motif_timeline_control", arguments: [
            "action": .string("selectPlacement"), "placementId": .string(target.id)
        ]))
        let (_, live) = try await element("#star-59")
        let snapshot = try jsonResult(await mcp.callTool(name:"motif_get_layers",arguments:["flat":.bool(true)]))
        let observed = (snapshot["layers"] as? [[String:Any]])?.first { $0["permanentId"] as? String == live.permanentId }
        try check(observed?["placementId"] as? String == target.id && snapshot["shotId"] == nil,
                  "MCP did not expose the same placement as the timeline")
        try check(store.selectedLayer?.permanentId == live.permanentId && store.selectedPlacementIDs == [target.id] &&
                  pick["selectedPermanentId"] as? String == live.permanentId, "Off-screen ordinal or stale target")
        let view = try jsonResult(await mcp.callTool(name: "motif_timeline_control", arguments: [
            "action": .string("view"), "query": .string("star-59"), "activeOnly": .bool(true),
            "placementId": .string(target.id), "pin": .bool(true)
        ]))
        try check(view["rowCount"] as? Int == 1 && store.timelineRows.first?.clips.map(\.id) == [target.id],
                  "View filter or selected binding drift")
        store.timelineView.activeOnly = false
        store.timelineView.query = ""
        try check(store.timelineRows.count == 11 && !store.dirty && store.files == original, "Pinned row authored source")
        let result = await store.changeProperty(layerId: live.id, key: "fill", value: "red")
        try check(result.applied && result.previewOnly != true, result.reason ?? "Could not write star")
        try await reload()
        for t in [5.5,9,4,5,1.999,6,0] {
            await store.seek(to: t)
            let ids: [String] = try await read("return Array.from(document.querySelectorAll('circle[fill=red]'),n=>n.id)")
            try check(ids == ((5..<6).contains(t) ? ["star-59"] : []), "Display lane changed other instances")
        }
    }

    func stackMenu() async throws {
        try await openModule(#"""
            export const duration=2;
            export function frameSVG(t){return `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64">
              <rect id="back" width="64" height="64" fill="blue"/>
              <circle id="front" cx="32" cy="32" r="24" fill="red"/>
            </svg>`}
            """#)
        let (_, back) = try await element("#back")
        let (_, front) = try await element("#front")
        let commands = await store.canvasCommands(x: 0.5, y: 0.5)
        guard let select = commands.first?.children, select.count >= 2 else { throw Failure("Missing overlap menu") }
        try check(store.selectedLayerId == front.id, "No top selection")
        select[1].run?()
        try check(store.selectedLayerId == back.id && store.scrollToLayerId == back.id && !store.dirty,
                  "Overlap selection did not reveal timeline row")
        let binding = store.canvasBinding
        // At the initial 1180 pt width the library leaves room for just one side pane.
        store.canSplitRightPanes = false
        try check(store.showInspectorPanel && !store.showSourceDrawer, "Toolbar reported a hidden source pane")
        store.showSourceDrawer.toggle()
        try check(store.showSourceDrawer && !store.showInspectorPanel, "Source toggle did not reveal the editor")
        let menu = store.layerCommands(for: back)
        guard let inspect = menu.first(where: { $0.title == "显示属性" })?.run,
              let locate = menu.first(where: { $0.title.hasPrefix("定位调用") || $0.title.hasPrefix("定位定义") })?.run else {
            throw Failure("Expected location and inspector commands")
        }
        inspect()
        for _ in 0..<30 where !store.showInspectorPanel { try await Task.sleep(for: .milliseconds(10)) }
        store.selectLayer(front.id)
        store.selectLayer(back.id)
        try check(store.showInspectorPanel && !store.showSourceDrawer, "Automatic source following displaced the inspector")
        locate()
        for _ in 0..<30 where !store.showSourceDrawer { try await Task.sleep(for: .milliseconds(10)) }
        try check(store.showSourceDrawer && !store.showInspectorPanel && store.highlightedLocation?.file == "scene.js",
                  "Explicit source location stayed hidden")
        store.showInspectorPanel = true
        let mcp = MCPWorkbenchBridge(store: store)
        _ = try jsonResult(await mcp.callTool(name: "motif_select_layer", arguments: [
            "layerId": .string(front.id), "mode": .string("toggle"), "jumpToSource": .bool(false)
        ]))
        try check(store.showInspectorPanel && store.highlightedLocation == (back.mapping.callsite ?? back.mapping.definition),
                  "Toggling a selection ignored jumpToSource=false")
        _ = try jsonResult(await mcp.callTool(name: "motif_select_layer", arguments: [
            "layerId": .string(back.id), "jumpToSource": .bool(true)
        ]))
        try check(store.showSourceDrawer && !store.showInspectorPanel, "An explicit MCP jump stayed hidden")
        store.canSplitRightPanes = true
        try check(store.showInspectorPanel && store.showSourceDrawer, "Widening the window lost the other pane")
        store.showSourceDrawer.toggle()
        store.selectLayer(back.id)
        try check(store.showInspectorPanel && !store.showSourceDrawer && store.selectedLayerId == back.id &&
                  store.canvasBinding == binding && !store.dirty && !store.canUndo, "Panel navigation changed the edit context")
        // Zoomed, scrolled content lies behind the frozen labels and ruler.
        // Only the visible, current row may supply a container or reorder target.
        let areas: [TimelineDropArea] = [
            .init(kind: .viewport(column: 100), frame: .init(x: 20, y: 50, width: 300, height: 100)),
            .init(kind: .ruler, frame: .init(x: 20, y: 50, width: 400, height: 20)),
            .init(kind: .lane(back.permanentId), frame: .init(x: 20, y: 46, width: 400, height: 29)),
            .init(kind: .lane(front.permanentId), frame: .init(x: 20, y: 75, width: 400, height: 29)),
            .init(kind: .lane(nil), frame: .init(x: 20, y: 104, width: 400, height: 29))
        ]
        func hit(_ x: Double, _ y: Double) -> TimelineDropArea.Hit? {
            TimelineDropArea.hit(.init(x: x, y: y), in: areas)
        }
        try check(TimelineDropArea.hit(.init(x: 220, y: 60), in: areas.reversed()) == .time(0.5, nil),
                  "A clipped lane intercepted the ruler when view preferences changed order")
        try check(hit(220, 60) == .time(0.5, nil) && hit(220, 80) == .time(0.5, front.permanentId) &&
                  hit(220, 105) == .time(0.5, nil), "Wrong time or container at a scrolled position")
        try check(hit(60, 60) == nil && hit(60, 105) == nil && hit(65, 45) == nil &&
                  hit(321, 90) == nil && hit(220, 142) == nil, "Clipped rows or empty labels accepted drops")
        guard case .header(let target) = hit(60, 75), target == front.permanentId,
              let layer = store.findLayer(id: target, in: store.layers) else { throw Failure("Frozen label hit the time lane") }
        await store.dropLayer(back.permanentId, on: layer, in: binding)
        try check(store.dirty, "Physical drop not applied · \(store.statusMessage)")
        try await reload()
        let result: String = try await read("return document.querySelector('svg').lastElementChild.id")
        try check(result == "back", "No physical paint order change")
        let selected = store.selectedLayerId
        select.first?.run?()
        try check(store.selectedLayerId == selected, "Stale menu changed selection")
    }
}

extension EditorRoundTripProbe {
    private func rigDuet() async throws {
        let fm = FileManager.default
        let from = URL(fileURLWithPath: "examples/shared-rig-demo/src")
        let src = root.appending(path: "src")
        try fm.createDirectory(at: src, withIntermediateDirectories: false)
        for file in try fm.contentsOfDirectory(atPath: from.path) {
            try fm.copyItem(at: from.appending(path: file), to: src.appending(path: file))
        }
        try check(await store.openProject(url: root), "Open duet")
        try await reload()
        let initial = store.files
        try check(store.entry == "src/main.js", "Duet entry \(store.entry)")
        await store.seek(to: 0.25)
        let (_, solo) = try await element("#hero")
        store.selectLayer(solo.id, jumpToSource: false)
        await store.seek(to: 2.25)
        let (_, hero) = try await element("#hero")
        let (_, partner) = try await element("#partner")
        try check(solo.permanentId != hero.permanentId && partner.permanentId != hero.permanentId &&
                  store.selectedLayer?.permanentId != hero.permanentId, "Unrelated hero inherited identity or selection")
        let changed = await store.commitTransform(objectId: hero.permanentId, delta: TransformDelta(dx: 7))
        try check(changed?.applied == true, changed?.reason ?? "No duet transform")
        try await reload()
        let edited = store.files
        try check(edited.keys.filter { edited[$0] != initial[$0] } == ["src/scene-duet.js"], "Edited outside the duet")
        for pass in 0...1 {
            for t in [3.25, 0.25, 2, 2.25, 1, 3.9] {
                await store.seek(to: t)
                let ok: Bool = try await read("""
                    const at=id=>{
                        const n=document.getElementById(id)
                        if(n)return n.ownerSVGElement.getScreenCTM().inverse().multiply(n.getScreenCTM())
                    }
                    const h=at('hero'), p=at('partner'), wave=Math.sin(t*2*Math.PI)
                    const eq=(a,b)=>Math.abs(a-b)<.001
                    const pose=(m,x,y,tilt,scale)=>{
                        const angle=tilt*Math.PI/180
                        return eq(m.e,x) && eq(m.f,y) && eq(m.a,Math.cos(angle)*scale) &&
                               eq(m.b,Math.sin(angle)*scale) && eq(m.b,-m.c) && eq(m.a,m.d)
                    }
                    if(t<2)return !p && pose(h,640+wave*24,560,-4,1.1)
                    return pose(h,707,580-Math.abs(wave)*28,6,1) && pose(p,1220,580-Math.abs(wave)*12,-6,.95)
                    """, ["t": t])
                if !ok {
                    let transforms: [String] = try await read("return Array.from(document.querySelectorAll('#hero,#partner'),n=>n.getAttribute('transform'))")
                    throw Failure("Duet sibling, tilt or independent hop modified at \(t) \(transforms)")
                }
            }
            if pass == 0 {
                try check(await store.saveProject(), "Save duet")
                try check(await store.closeProject(), "Close duet")
                try check(await store.openProject(url: root), "Reopen duet")
                try await reload()
                try check(store.files == edited && !store.dirty, "Reopened duet mismatch")
            }
        }
    }

    private func nativeBeacon() async throws {
        let url = root.appending(path: "index.html")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "examples/native-css/index.html"), to: url)
        try await open(.html)
        await store.seek(to: 1)
        let (_, beacon) = try await element("#beacon")
        guard let track = store.singleTrack(for: beacon, key: "opacity"),
              track.mechanism == .cssKeyframes, track.keyframes.count == 3 else { throw Failure("Missing CSS stops") }
        let edit = await store.editAnimationKeyframe(action: "update", layerId: beacon.permanentId, propertyKey: "opacity",
            value: "0.48", keyframeId: track.keyframes[1].id, expectedTrack: track)
        try check(edit.applied, edit.reason ?? "CSS stop rejected")
        try await reload()
        for t in [1, 0, 3, 2, 1] {
            await store.seek(to: Double(t))
            let alpha: Double = try await read("return +getComputedStyle(document.querySelector('#beacon')).opacity")
            try check(abs(alpha - (t%2 == 1 ? 0.48 : 1)) < 0.001, "CSS loop retimed at \(t)")
        }
        let old = try String(contentsOf: url, encoding: .utf8)
        try check(store.files[store.entry] == old.replacingOccurrences(of: "0.25", with: "0.48"), "Edited beyond CSS stop")
        try check(await store.saveProject(), "Save beacon")
        try check(try String(contentsOf: url, encoding: .utf8) == store.files[store.entry], "CSS edit not persisted")
    }
}

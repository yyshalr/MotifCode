import Foundation
import MotifCore
import WebKit

extension EditorRoundTripProbe {
    static let reuseCases = [
        "repeatDirect", "repeatCache", "closureMap", "closureRaw", "loopAppend",
        "factorySafe", "repeatRows", "closureRows", "mapFlip"
    ]
    static let collateralCases = ["latePeer", "lateExternal", "helperPeer", "independentClock", "inlineLoss", "extraAttribute", "inlineControl"]
    static let consumerCases = reuseCases + collateralCases + [
        "cacheWrite", "cacheAssign", "sharedKey", "separateKey", "sideValue", "idleLogical", "idleConst", "linearJS", "activeStep",
        "cssFuture", "waFuture", "cssSingle",
        "authorPath", "authorTransform", "authorOverlay", "authorLinear", "authorBezier"
    ]

    func consumerRegression(_ name: String) async throws {
        if Self.collateralCases.contains(name) { return try await verifyCollateral(name) }
        if Self.reuseCases.contains(name) { return try await reuseFragment(name) }
        if name.hasPrefix("author") { return try await insertAtObservedValue(name) }
        try await effectConsumer(name)
    }

    private func loadConsumerSource(_ source: String, html: Bool = false) async throws {
        let url = root.appendingPathComponent(html ? "index.html" : "scene.mjs")
        try source.write(to: url, atomically: true, encoding: .utf8)
        try check(await store.openProject(url: root), "Could not open consumer example")
        try await reload()
    }

    private func verifyCollateral(_ name: String) async throws {
        let action: String = switch name {
        case "helperPeer": "if (later(time)) peer.setAttribute('fill','orange')"
        case "independentClock": "if (between(time*2-1, 22)) peer.setAttribute('fill','orange')"
        case "latePeer": "if (time>10 && time<11) peer.setAttribute('fill','orange')"
        case "lateExternal": "if (time>=start && time<start+0.05) peer.setAttribute('cx','37')"
        case "inlineLoss": "tile.style.removeProperty('--author-token')"
        case "extraAttribute": "tile.removeAttribute('tabindex')"
        default: ""
        }
        let script = """
        const later=s=>s>11, between=(t,lo)=>t>lo && t<lo+.05
        const start=13.5
        const tile=document.getElementById('tile'),peer=document.getElementById('peer')
        window.__seek=async time=>{
          if(tile.hasAttribute('opacity')){\(action)}
        }
        """
        var tag = "<script>\(script)</script>"
        if name == "lateExternal" {
            try script.write(to: root.appendingPathComponent("timing.js"), atomically: true, encoding: .utf8)
            tag = "<script src='./timing.js'></script>"
        }
        let source = """
        <!doctype html><body><svg viewBox="0 0 120 40">
        <rect id="tile" width="10" height="12" style="--author-token: ok; stroke: blue" tabindex="0"/>
        <circle id="peer" cx="50" cy="10" r="3"/></svg>\(tag)
        """
        try await loadConsumerSource(source, html: true)
        let (_, tile) = try await element("#tile")
        let result = await store.changeProperty(layerId: tile.permanentId, key: "opacity", value: "0.4")
        if name == "inlineControl" {
            return try check(result.applied && store.canUndo, "Refused an independent presentation attribute")
        }
        try check(!result.applied && !store.dirty && !store.canUndo && store.files[store.entry] == source,
                  "Accepted an unrelated DOM change in \(name)")
    }

    private func reuseFragment(_ name: String) async throws {
        let rows = "Array.from({length:2},(_,i)=>dot(i+1)).join('')"
        let (setup, fragment): (String, String) = switch name {
        case "repeatDirect": ("", "dot(1).repeat(t>10?2:1)")
        case "repeatCache": ("const one=dot(1);", "one.repeat(t>10?2:1)")
        case "closureMap": ("const one=dot(1);", "Array.from({length:t>10?2:1},()=>one).join('')")
        case "closureRaw": (#"const one=`<circle cx="1" r="3"/>`;const read=()=>one;"#, "read()+(t>10?read():'')")
        case "loopAppend": ("const one=dot(1);let out='';for(let j=0;j<(t>10?2:1);j++)out+=one;", "out")
        case "repeatRows": ("", rows + ".repeat(t>10?2:1)")
        case "closureRows": ("const one=\(rows);const read=()=>one;", "read()+(t>10?read():'')")
        case "mapFlip": ("const rows=t>10?['B','A']:['A','B'];", "rows.map(k=>mark(k)).join('')")
        default: ("const emit=()=>dot(1);", "emit()+(t>10?emit():'')")
        }
        let source = """
        export const duration=16
        const dot=x=>`<circle cx="${x}" r="3"/>`, mark=k=>`<circle id="${k}" r="3"/>`
        export function frameSVG(t){\(setup)return '<svg viewBox="0 0 120 40">'+(\(fragment))+'</svg>'}
        """
        try await loadConsumerSource(source)
        let (_, tile) = try await element("circle:first-of-type")
        let edit = await store.changeProperty(layerId: tile.permanentId, key: "opacity", value: "0.4", confirmShared: false)
        if !edit.applied {
            try check(name != "factorySafe" && !store.canUndo && !store.dirty && store.files[store.entry] == source,
                      "Rejected an independent call or left a partial change")
            return
        }
        try await reload()
        await store.seek(to: 12)
        let values: [String] = try await read("""
        return Array.from(document.querySelectorAll('circle'),el=>[el.id,getComputedStyle(el).opacity].join(':'))
        """)
        let expected = name == "mapFlip" ? "A:0.4" : ":0.4"
        try check(values.filter { $0.hasSuffix(":0.4") } == [expected], "Another instance also changed \(values)")
    }

    private func effectConsumer(_ name: String) async throws {
        let js = !name.hasPrefix("css") && !name.hasPrefix("wa")
        let source: String
        if name == "sharedKey" || name == "separateKey" || name == "cacheAssign" {
            let other = name == "separateKey" ? "sample('a',0,'b')*90" : name == "sharedKey" ? "sample('b',0,'a')*90" : "27"
            let storeValue = name == "cacheAssign" ? "Object.assign(snapshot,{x:curves[key][0].v*90});" : ""
            source = """
            export const duration=16;const curves={a:[{id:"a0",t:0,v:.3},{id:"a1",t:1,v:.7}],b:[{id:"b",t:0,v:.9}]}
            function sample(label,time,key){const row=curves[key].findLast(k=>k.t<=time);\(storeValue)return row.v}
            export const snapshot={x:\(other)};
            const show=t=>t>11;
            export function frameSVG(t){return `<svg><rect id="tile" opacity="${sample("a",t,"a")}" width="20" height="18"/>${show(t)?`<rect id="peer" x="${snapshot.x}" width="3" height="2"/>`:""}</svg>`}
            """
        } else if js {
            let sample: String = switch name {
            case "cacheWrite": "const row=keys.findLast(k=>k.t<=t);cache=keys[0].v*90;return row.v"
            case "sideValue": "const row=keys.findLast(k=>k.t<=t);if(t>10)cache=row.v*90;return row.v"
            case "idleLogical": "return .48 || keys.findLast(k=>k.t<=t).v"
            case "idleConst": "const enabled=false; if(enabled)return keys.findLast(k=>k.t<=t).v;return .48"
            case "linearJS": "const lo=keys.findLast(k=>k.t<=t),hi=keys.find(k=>k.t>t);if(!hi)return lo.v;return lo.v+(hi.v-lo.v)*(t-lo.t)/(hi.t-lo.t)"
            default: "return keys.findLast(k=>k.t<=t).v"
            }
            source = """
            export const duration=16;let cache=5;const keys=[{id:"a",t:0,v:.3},{id:"b",t:1,v:.7}]
            function sample(t){\(sample)}
            export function frameSVG(t){return `<svg><rect id="tile" opacity="${sample(t)}" width="20" height="18"/>${t>10?`<rect id="peer" x="${cache}" width="3" height="2"/>`:""}</svg>`}
            """
        } else {
            let css = name == "waFuture" ? "" : "<style>.live{animation:fade 1s linear infinite both}@keyframes fade{from{opacity:0}to{opacity:1}}</style>"
            let script: String = switch name {
            case "waFuture":
                """
                a.classList.toggle('live',t<=10);b.classList.toggle('live',t>10);last?.cancel();
                last=document.querySelector('.live').animate([{opacity:0},{opacity:1}],{duration:1000,iterations:Infinity});
                last.pause();last.currentTime=500
                """
            case "cssFuture": "b.classList.toggle('live',t>10)"
            default: "b.classList.toggle('other',t>10)"
            }
            source = """
            <!doctype html>\(css)<body><svg><rect class="live" id="tile" width="20" height="18"/><rect id="peer" x="35" width="20" height="18"/></svg>
            <script>const a=document.getElementById('tile'),b=document.getElementById('peer');let last;
            window.__seek=t=>{\(script)};window.animationReview={meta:{duration:16},seekTime:window.__seek}</script></body>
            """
        }
        try await loadConsumerSource(source, html: !js)
        let getPeer = "const q=document.getElementById('peer');return [q.getAttribute('x'),getComputedStyle(q).opacity].join('/')"
        await store.seek(to: 12.5)
        let before: String = try await read(getPeer)
        await store.seek(to: 0.5)
        let (_, tile) = try await element("#tile")
        let selected = store.singleTrack(for: tile, key: "opacity")
        if name.hasPrefix("idle") {
            return try check(selected == nil, "Unreachable table was classified as an active track")
        }
        guard let track = selected else { throw Failure("No track for an active sampler") }
        let applied: Bool
        if name == "linearJS" {
            try check(track.keyframes.first?.outInterp == .linear, "Linear interpolation shown as hold")
            applied = await store.insertKeyframeOnTrack(track)
        } else if js {
            let edit = await store.editAnimationKeyframe(action: "update", layerId: tile.permanentId, propertyKey: "opacity",
                value: "0.6", keyframeId: track.keyframes[name == "sideValue" ? 1 : 0].id, confirmShared: false, expectedTrack: track)
            applied = edit.applied
        } else {
            let edit = await store.changeProperty(layerId: tile.permanentId, key: "opacity", value: "0.68", confirmShared: false)
            applied = edit.applied
        }
        let safe = ["activeStep", "linearJS", "cssSingle", "separateKey"].contains(name)
        if !applied {
            try check(!safe && !store.dirty && !store.canUndo, "Private effect was rejected")
            return
        }
        try await reload()
        await store.seek(to: 0.5)
        let (tileNow, _) = try await element("#tile")
        await store.seek(to: 12.5)
        let after: String = try await read(getPeer)
        try check(before == after && safe, "Changed a later consumer \(before) → \(after)")
        let expected = name == "linearJS" ? 0.5 : js ? 0.6 : 0.68
        try check(abs(tileNow.opacity - expected) < 0.001, "Wrong edited opacity")
    }

    private func insertAtObservedValue(_ name: String) async throws {
        let path = name == "authorPath", transform = name == "authorTransform", overlay = name == "authorOverlay"
        let key = path ? "d" : transform ? "transform" : "opacity"
        let a = path ? "'M 0 1 L 10 1'" : transform ? "'translate(10 0)'" : "0.2"
        let b = path ? "'M 0 1 L 30 1'" : transform ? "'translate(30 0)'" : "0.8"
        let number = path ? "v=>Number(v.match(/[-0-9.]+/g)[2])" : transform ? "v=>Number(v.match(/[-0-9.]+/g)[0])" : "Number"
        let format = path ? "'M 0 1 L '+n+' 1'" : transform ? "'translate('+n+' 0)'" : "n"
        let factor = name == "authorBezier" ? "u*u" : "u"
        let open = path ? #"<path stroke="red" fill="none""# : #"<rect width="10" height="12""#
        let close = overlay ? #"><animate attributeName="opacity" values=".6;.7" dur="1s" repeatCount="indefinite"/></rect>"# : "/>"
        let source = """
        export const duration=16;const keys=[{id:"a",t:0,v:\(a)},{id:"b",t:1,v:\(b)}]
        const number=\(number)
        function sample(t){
            const a=keys.findLast(k=>k.t<=t),b=keys.find(k=>k.t>t);if(!b||t===a.t)return a.v
            const u=(t-a.t)/(b.t-a.t);const n=number(a.v)+(number(b.v)-number(a.v))*\(factor);return \(format)
        }
        export function frameSVG(t){return `<svg viewBox="0 0 120 60">\(open) id="tile" \(key)="${sample(t)}"\(close)</svg>`}
        """
        try await loadConsumerSource(source)
        func values() async throws -> [Double] {
            let getter = path ? "el.getTotalLength()" : transform ? "el.transform.baseVal.getItem(0).matrix.e" : "+el.getAttribute('opacity')"
            var results: [Double] = []
            for time in [0.25, 0.75, 0.5] {
                await store.seek(to: time)
                results.append(try await read("const el=document.querySelector('#tile');return " + getter))
            }
            return results
        }
        let before = try await values()
        let (_, tile) = try await element("#tile")
        guard let track = store.tracks(for: tile, key: key).first(where: { $0.mechanism == .jsKeyframes }) else {
            throw Failure("Missing JS track")
        }
        let inserted = await store.insertKeyframeOnTrack(track)
        if !inserted && name == "authorBezier" {
            return try check(!store.dirty && !store.canUndo && store.files[store.entry] == source, "Partial nonlinear insertion")
        }
        try check(inserted, "Could not insert the selected track's own value")
        try await reload()
        let after = try await values()
        try check(zip(before, after).allSatisfy { abs($0 - $1) < 0.001 }, "Neutral key altered \(key) from \(before) to \(after)")
        if overlay { try check(store.files[store.entry]?.contains(close) == true, "Rewrote the overlay") }
    }
}

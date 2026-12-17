import AppKit
import MotifCore
import WebKit

// Compile like RuntimeBindingProbe. Uses a scratch document and no visible windows.
@main @MainActor
enum HTMLRuntimeProbe {
    static func main() async {
        NSApplication.shared.setActivationPolicy(.prohibited)
        do {
            let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("html-probe-\(UUID())")
            defer { try? FileManager.default.removeItem(at: scratch) }
            try await embeddedSVG(scratch)
            for explicit in [false, true] { try await exercise(scratch, explicit: explicit) }
        } catch {
            print("HTML runtime probe failed", error, error.localizedDescription)
            exit(1)
        }
    }

    private static func check(_ ok: Bool, _ label: String) throws {
        guard ok else { throw NSError(domain: label, code: 1) }
    }

    final class Messages: NSObject, WKScriptMessageHandler {
        var ready = false
        var viewport: StageViewBox?
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let body = message.body as? [String: Any], body["stageVersion"] as? Int == 13 else { return }
            if body["type"] as? String == "ready" { ready = true }
            if body["type"] as? String == "viewportChanged", let w = body["width"] as? Double,
               let h = body["height"] as? Double { viewport = StageViewBox(x: 0, y: 0, w: w, h: h) }
        }
    }

    private static func embeddedSVG(_ scratch: URL) async throws {
        let root = scratch.appendingPathComponent("embedded"), entry = "index.html"
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = """
        <!doctype html><style>
        body { margin:17px }
        svg { display:block }
        @media(min-width:800px){rect{ transform:translate(5px,3px) }}
        </style>
        <svg width="500" height="200" viewBox="10 20 100 100"><rect x="12" y="24" width="8" height="10"/></svg>
        <script>function update(){document.querySelector('svg').dataset.viewport=innerWidth+'x'+innerHeight} onresize=update;update()</script>
        """
        try source.write(to: root.appendingPathComponent(entry), atomically: true, encoding: .utf8)
        let bridge = SourceBridgeClient(appDataURL: scratch.appendingPathComponent("data"))
        _ = try await bridge.openProject(path: root.path, entry: entry)
        let draft = try await bridge.traceDraft()
        await bridge.shutdown()
        let handler = MotifDraftSchemeHandler(), config = WKWebViewConfiguration(), messages = Messages()
        config.setURLSchemeHandler(handler, forURLScheme: "motif")
        config.userContentController.add(messages, name: "motifStage")
        let request = MotifHarnessBuilder.prepareRequest(
            scheme: handler, controller: config.userContentController, projectRoot: root, files: [entry:source],
            binaryAssets: [:], entry: entry, interactive: true, transparent: false, stageVersion: 13
        )!
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 740, height: 410), configuration: config)
        view.load(request)
        for _ in 0..<100 where !messages.ready { try await Task.sleep(for: .milliseconds(50)) }
        try check(messages.ready, "embedded SVG ready")
        try await StageSeekRequests().seek(0.5, in: view)
        for width in [740, 840] {
            let shifted = width == 840
            let viewport = StageViewBox(x: 0, y: 0, w: Double(width), h: 410)
            if shifted {
                view.frame.size = NSSize(width: width, height: 410)
                for _ in 0..<40 where messages.viewport != viewport { try await Task.sleep(for: .milliseconds(50)) }
                try check(messages.viewport == viewport, "embedded SVG viewport resize")
            }
            let frame = try await OffscreenWKRenderer.inspectFrame(in: view)!
            let rect = frame.inputs[0]
            let x: Double = shifted ? 17 : 12, y: Double = shifted ? 27 : 24
            try check(frame.viewBox == StageViewBox(x: 10, y: 20, w: 100, h: 100) &&
                      rect.rect == LayerRect(x: x, y: y, width: 8, height: 10, pivotX: x + 4, pivotY: y + 5),
                      "viewBox excludes host margins and letterboxing \(String(describing: rect.rect))")
            guard let projection = frame.projection.canvas(size: view.bounds.size), let box = rect.rect else {
                throw NSError(domain: "Missing canvas projection", code: 1)
            }
            let screen = projection.bounds(box)
            let drag = projection.delta(CGSize(width: 10, height: 6))
            let center = projection.toStage.apply(point: CGPoint(x: screen.midX, y: screen.midY))
            try check(frame.projection.viewport == viewport &&
                      screen == CGRect(x: shifted ? 181 : 171, y: shifted ? 31 : 25, width: 16, height: 20) &&
                      center == CGPoint(x: x+4, y: y+5) && drag == CGVector(dx: 5, dy: 3), "canvas projection and gestures")
            let result = try await view.callAsyncJavaScript("""
                const hit = window.__motifHitTestStack((x+4-10)/100,(y+5-20)/100)[0];
                const box = window.__motifInspectRuntimeNodes([{runtimeToken:token}]).nodes[0].rect;
                return hit?.runtimeToken === token && box.x === x && box.y === y && box.width === 8 && box.height === 10;
                """, arguments: ["token":rect.runtimeToken!, "x":x, "y":y], contentWorld: .page)
            try check(result as? Bool == true, "embedded SVG hit and bounds")
            let traced = try await OffscreenWKRenderer.bindingInputs(draft: draft, time: 0.5, frame: frame)
            try check(traced.root != nil && traced.inputs.first?.bindingOrigin != nil, "embedded SVG trace viewport")
            let fields: [String: Any] = [
                "time": 0.5, "elementPath": [0], "tag": "rect", "namespaceURI": "http://www.w3.org/2000/svg",
                "values": [:] as [String: String], "worldMatrix": [1,0,0,1,x - 12,y - 24]
            ]
            let expected = try JSONDecoder().decode(BridgeRenderCheck.self,
                                                     from: JSONSerialization.data(withJSONObject: fields))
            try await OffscreenWKRenderer.validate(projectRoot: root, files: [entry:source], binaryAssets: [:],
                                                    entry: entry, times: [0.5], checks: [expected], viewport: viewport)
        }
        print("Embedded SVG margins, letterboxing, hit, viewport trace and responsive candidate checked")
    }

    private static func exercise(_ scratch: URL, explicit: Bool) async throws {
        let entry = "index.html"
        let root = scratch.appendingPathComponent(explicit ? "explicit" : "implicit")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = """
        <!doctype html><style>
        body { margin:0 }
        main { position:absolute;left:90px;top:45px;transform:scale(2);transform-origin:0 0;width:200px;height:150px }
        .card { position:absolute;left:15px;top:9px;height:25px;width:40px;border-radius:5px;
          color:blue!important;background-color:red;transform:translate(5px,2px);transform-origin:25% 40%;animation:fade 2s linear both }
        @media(min-width:1000px){.card{left:20px}}
        @keyframes fade { from {opacity:0.2} to {opacity:1} }
        .motion { position:absolute;left:100px;height:20px;width:30px }
        </style>\(explicit ? "<body>" : "")
        <main><script>function stamp(){document.body.dataset.viewport=innerWidth+'x'+innerHeight} stamp(); onresize=stamp</script>
        <div class="card" aria-label="Tile">Tile</div>
        <div class="motion" style="background-color:green"></div></main>
        <script>document.querySelector('.motion').animate([{transform:'translateX(0px)'},{transform:'translateX(20px)'}],
          {duration:2000,fill:'both'})</script>
        \(explicit ? "</body>" : "")
        """
        try source.write(to: root.appendingPathComponent(entry), atomically: true, encoding: .utf8)
        let bridge = SourceBridgeClient(appDataURL: scratch.appendingPathComponent("data"))
        _ = try await bridge.openProject(path: root.path, entry: entry)
        let draft = try await bridge.traceDraft()
        await bridge.shutdown()
        let playback = OffscreenWKRenderer()
        defer { playback.teardown() }
        let handler = MotifDraftSchemeHandler(), config = WKWebViewConfiguration(), messages = Messages()
        config.setURLSchemeHandler(handler, forURLScheme: "motif")
        config.userContentController.add(messages, name: "motifStage")
        let request = MotifHarnessBuilder.prepareRequest(
            scheme: handler, controller: config.userContentController, projectRoot: root, files: [entry:source],
            binaryAssets: [:], entry: entry, interactive: true, transparent: false, stageVersion: 13
        )!
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 1240, height: 630), configuration: config)
        view.load(request)
        for _ in 0..<100 where !messages.ready { try await Task.sleep(for: .milliseconds(50)) }
        try check(messages.ready, "ready")
        try await StageSeekRequests().seek(0.5, in: view)
        let frame = try await OffscreenWKRenderer.inspectFrame(in: view)!
        let viewport = StageViewBox(x: 0, y: 0, w: 1240, h: 630)
        try check(frame.rootTag == "body" && frame.viewBox == viewport && frame.rootAttributes["data-viewport"] == "1240x630", "body viewport")
        try check(frame.inputs.count == 1 && frame.inputs.first?.children.count == 2, "HTML hierarchy")
        let traced = try await OffscreenWKRenderer.bindingInputs(draft: draft, time: 0.5, frame: frame, playback: playback)
        let tile = traced.inputs[0].children[0], motion = traced.inputs[0].children[1]
        try check((traced.root != nil) == explicit && tile.bindingOrigin != nil && motion.bindingOrigin != nil, "body-relative evidence")
        try check(tile.namespaceURI == "http://www.w3.org/1999/xhtml" && tile.elementPath == [0,1] &&
                  tile.domId == nil && tile.label == "Tile" && tile.svgAttrs?["class"] == "card", "anonymous node")
        let styles = tile.computedStyles
        try check(styles["position"] == "absolute" && styles["height"] == "25px" && styles["left"] == "20px" &&
                  styles["transform-origin"] == "10px 10px" && styles["background-color"] == "rgb(255, 0, 0)" &&
                  styles["translate"] == "none" && styles["scale"] == "none" && styles["rotate"] == "none" &&
                  styles["border-radius"] == "5px" && tile.matchedStyles["color"] == "important", "CSS evidence \(styles)")
        try check(tile.svgParentMatrix == [2,0,0,2,130,63] && tile.svgWorldMatrix == [2,0,0,2,140,67] &&
                  tile.rect?.x == 140 && tile.rect?.y == 67, "layout and transforms \(String(describing: tile.svgWorldMatrix))")
        try check(tile.runtimeAnimations.first?.name == "fade" && tile.opacity == 0.4 &&
                  motion.runtimeAnimations.first?.kind == "Animation" && motion.runtimeAnimations.first?.currentTime == 500 &&
                  motion.runtimeAnimations.first?.composite == "replace" &&
                  motion.svgWorldMatrix?[4] == 300, "CSS and WAAPI sampling")
        try await previews(view, tile: tile, motion: motion)
        if explicit { try await validation(root, source: source, viewport: viewport) }
        view.frame.size = NSSize(width: 800, height: 430)
        for _ in 0..<40 where messages.viewport == nil { try await Task.sleep(for: .milliseconds(50)) }
        let resized = try await OffscreenWKRenderer.inspectFrame(in: view)!
        try check(resized.viewBox?.w == 800 && messages.viewport == resized.viewBox && resized.time == 0.5,
                  "interactive resize \(String(describing: messages.viewport)) \(String(describing: resized.viewBox)) \(resized.rootAttributes)")
        let rebound = try await OffscreenWKRenderer.bindingInputs(draft: draft, time: 0.5, frame: resized, playback: playback)
        try check(rebound.inputs[0].children[0].bindingOrigin != nil && resized.inputs[0].children[0].rect?.x == 130, "resized trace")
        print("HTML \(explicit ? "explicit" : "implicit") body, native animation, hit testing, preview and responsive trace checked")
    }

    private static func previews(_ view: WKWebView, tile: RuntimeDOMLayerInput, motion: RuntimeDOMLayerInput) async throws {
        let result = try await view.callAsyncJavaScript(#"""
            const el = document.querySelector('.card'), base = el.outerHTML;
            const hit = window.__motifHitTestStack(150/innerWidth,70/innerHeight)[0];
            if (hit?.runtimeToken !== token || hit.elementPath.join('.') !== '0.1') return 'hit';
            const move = window.__motifLiveTransform;
            if (!move(token,{dx:8,dy:-3}) || el.getBoundingClientRect().left !== 148 ||
                el.getBoundingClientRect().top !== 64 || el.style.left || el.hasAttribute('transform')) return 'delta';
            if (!move(token,null) || el.outerHTML !== base) return 'cancel';
            if (!move(token,{rotation:90,pivotX:180,pivotY:92}) ||
                Math.abs(el.getBoundingClientRect().left-155) > 0.01 ||
                Math.abs(el.getBoundingClientRect().top-52) > 0.01 || !move(token,null)) return 'pivot';
            if (el.outerHTML !== base) return 'pivot rollback ' + el.outerHTML;
            if (!window.__motifPreviewCompositing(token,{opacity:0.59}) || getComputedStyle(el).opacity !== '0.59')
                return 'opacity ' + getComputedStyle(el).opacity + ' ' + el.outerHTML;
            if (!window.__motifPreviewCompositing(token,null) || el.outerHTML !== base) return 'opacity rollback ' + el.outerHTML;
            if (window.__motifPreviewProperties(token, {width:'80',fill:'green'}) || el.outerHTML !== base) return 'batch';
            if (!window.__motifPreviewProperties(token, {width:'80',color:'red','background-color':'#00ff00','mix-blend-mode':'multiply'}) ||
                el.hasAttribute('width') || el.offsetWidth !== 80 || getComputedStyle(el).color !== 'rgb(255, 0, 0)' ||
                getComputedStyle(el).mixBlendMode !== 'multiply') return 'style';
            if (!window.__motifPreviewStructure({action:'rename', tokens:[token], label:'Renamed'}).ok ||
                window.__motifInspectLayers()[0].children[0].label !== 'Renamed' || el.getAttribute('aria-label') !== 'Tile') return 'rename';
            window.__motifApplyVisibilityPlan({hiddenTokens:[other]});
            if (getComputedStyle(document.querySelector('.motion')).visibility !== 'hidden') return 'hide';
            if (!(await window.__motifSeek(0.5)).ok || el.outerHTML !== base ||
                getComputedStyle(document.querySelector('.motion')).visibility !== 'visible') return 'seek rollback';
            window.__motifInspectLayers();
            const replacement=el.cloneNode(true);
            el.replaceWith(replacement);
            if (move(token,{dx:7}) || window.__motifPreviewProperties(token,{color:'red'})) return 'stale token';
            replacement.replaceWith(el);
            await window.__motifSeek(0.5);
            return 'ok';
            """#, arguments: ["token":tile.runtimeToken!, "other":motion.runtimeToken!], contentWorld: .page)
        try check(result as? String == "ok", "HTML preview \(String(describing: result))")
    }

    private static func validation(_ root: URL, source: String, viewport: StageViewBox) async throws {
        let key = "<script>document.querySelector('.card').animate([{offset:1,backgroundColor:'red'}]," +
                  "{delay:500,duration:0,fill:'forwards'})</script>"
        let candidate = source.replacingOccurrences(of: "</body>", with: key + "</body>")
        func validate(_ html: String, at time: Double, wrong: Bool = false) async throws {
            let fields: [String: Any] = [
                "time": time, "elementPath": [0,1], "tag": "div", "namespaceURI": "http://www.w3.org/1999/xhtml",
                "values": ["background-color":"#ff0000"], "worldMatrix":[2,0,0,2,140,67],
                "effectProperty":"background-color", "effectTime":0.5
            ]
            let expected = try JSONDecoder().decode(BridgeRenderCheck.self, from: JSONSerialization.data(withJSONObject: fields))
            do {
                try await OffscreenWKRenderer.validate(projectRoot: root, files: ["index.html":html], binaryAssets: [:],
                    entry: "index.html", times: [time], checks: [expected], viewport: viewport)
                try check(!wrong, "ineffective candidate accepted")
            } catch let error as NSError where wrong && error.domain == "MotifRuntime" && error.code == 504 {
                return
            }
        }
        try await validate(candidate, at: 0.5)
        try await validate(candidate, at: 0.25)
        try await validate(source, at: 0.5, wrong: true)
        try await validate(candidate.replacingOccurrences(of: "delay:500", with: "delay:600"), at: 0.5, wrong: true)
        print("HTML viewport, correct activation, scheduled stop and absent/wrong WAAPI effect checked")
    }
}

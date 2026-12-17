import AppKit
import MotifCore
import WebKit

// Build like WorkspaceRuntimeProbe. Use --structure or pass directory, entry, seconds, authored name, previous seconds.
@main
enum RuntimeBindingProbe {
    @MainActor
    static func main() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let args = CommandLine.arguments
        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.appendingPathComponent("runtime-binding-\(UUID())")
        let root = scratch.appendingPathComponent("project")
        try fm.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: scratch) }
        if args.dropFirst().elementsEqual(["--structure"]) {
            try fm.createDirectory(at: root, withIntermediateDirectories: false)
            try await verifyNativeCSS(in: root)
            return
        }
        if args.count == 6 {
            try fm.copyItem(at: URL(fileURLWithPath: args[1]), to: root)
        } else {
            try fm.createDirectory(at: root, withIntermediateDirectories: false)
            let raw = """
            export function frameSVG(seconds) {
              const ring = '<g opacity=".6"><circle r="10"/></g>';
              const subject = '<g id="subject"><path d="M0 0H20"/></g>';
              const shapes = Array.from({length:7}, (_, i) => i%2 ?
                `<rect x="${i}" width="4" height="4"/>` : `<circle cx="${i}" r="3"/>`).join('');
              return `<svg xmlns="http://www.w3.org/2000/svg">${seconds < 1 ? ring : subject}${shapes}<circle r="11"/></svg>`;
            }
            """
            try raw.write(to: root.appendingPathComponent("art.mjs"), atomically: true, encoding: .utf8)
        }
        let (file, time, name, earlier) = args.count == 6
            ? (args[2], Double(args[3])!, args[4], Double(args[5])!)
            : ("art.mjs", 61.0 / 24.0, "subject", 0)
        let workspace = try ProjectWorkspace(selection: root, entry: file)
        let scheme = MotifDraftSchemeHandler()
        let cfg = WKWebViewConfiguration()
        cfg.setURLSchemeHandler(scheme, forURLScheme: "motif")
        let request = MotifHarnessBuilder.prepareRequest(
            scheme: scheme, controller: cfg.userContentController, projectRoot: workspace.root,
            files: workspace.files, binaryAssets: [:], entry: workspace.entry, interactive: true, transparent: false
        )!
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 960, height: 540), configuration: cfg)
        view.load(request)
        let bridge = SourceBridgeClient(appDataURL: scratch.appendingPathComponent("app-data"))
        _ = try await bridge.openProject(path: root.path, entry: workspace.entry)
        let draft = try await bridge.traceDraft()
        for _ in 0..<50 {
            if (try? await view.evaluateJavaScript("!!document.querySelector('svg')") as? Bool) == true { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        try await StageSeekRequests().seek(time, in: view)
        if args.count != 6 {
            _ = try await view.evaluateJavaScript("""
                const effect = document.querySelector('#subject path').animate(
                    [{opacity: 0}, {opacity: 1}], {duration: 1000, iterations: Infinity});
                effect.pause();
                effect.currentTime = 1250;
                """)
        }
        guard let frame = try await OffscreenWKRenderer.inspectFrame(in: view) else {
            throw NSError(domain: "Missing runtime snapshot", code: 1)
        }
        let traced = try await OffscreenWKRenderer.bindingInputs(draft: draft, time: time, frame: frame)
        print("frame", frame.time, "root", traced.root?.index as Any)
        if args.count != 6 {
            precondition(traced.root != nil)
            let stale = try await OffscreenWKRenderer.bindingInputs(draft: draft, time: earlier, frame: frame)
            precondition(stale.root == nil && stale.inputs.allSatisfy { $0.bindingOrigin == nil })
            _ = try await view.evaluateJavaScript("document.querySelector('#subject').setAttribute('opacity', '.7')")
            let changed = try await OffscreenWKRenderer.inspectFrame(in: view)!
            let mismatch = try await OffscreenWKRenderer.bindingInputs(draft: draft, time: time, frame: changed)
            precondition(mismatch.root == nil && mismatch.inputs.first?.bindingOrigin == nil)
            _ = try await view.evaluateJavaScript("document.querySelector('#subject').removeAttribute('opacity')")
        }
        var engine = LayerEngine()
        var layers = engine.buildLayerTree(navigationHint: "A", inputs: traced.inputs, originTable: draft.originTable, traceRevision: draft.revision)
        var all: [MotifLayer] = []
        while let layer = layers.popLast() {
            all.append(layer)
            layers.append(contentsOf: layer.children)
        }
        for group in all where group.kind == .dynamic {
            print("members", group.children.count, Set(group.children.map(\.tag)),
                  group.children.compactMap { $0.bindingOrigin?.iterationIndex })
        }
        if args.count != 6 {
            precondition(all.filter { $0.kind == .dynamic }.map { $0.children.count } == [7])
            let path = all.first { $0.tag == "path" }!
            let animation = path.runtimeAnimations.first!
            precondition(animation.currentTime == 1250 && animation.playState == "paused")
            precondition(animation.computedTiming?.progress == 0.25 && animation.computedTiming?.infiniteIterations == true)
            precondition(animation.computedTiming?.duration == 1000 && animation.computedTiming?.currentIteration == 1)
            precondition(animation.keyframes.map { $0.properties["opacity"] } == ["0", "1"])
            precondition(path.computedStyles["opacity"] == "0.25")
            let dPreview = try await view.callAsyncJavaScript(
                "return window.__motifPreviewProperties(token, {d: 'M0 0 L10 10'})",
                arguments: ["token": path.runtimeToken!], contentWorld: .page
            )
            precondition(dPreview as? Bool == true, "Path preview rejected")
            precondition(all.filter { $0.tag != "path" }.allSatisfy { $0.computedStyles["d"] == nil })
            print("WebKit timing, keyframes, computed opacity, root and mismatched frame checked")
        }
        let subject = all.first { $0.id == name }!
        precondition(subject.bindingOrigin != nil)
        print("source", subject.bindingOrigin!, "node count", all.count, "bound", all.compactMap(\.bindingOrigin).count)
        let verified = try await view.callAsyncJavaScript("""
            const root = () => document.querySelector('svg');
            const target = () => path.reduce((el, i) => el?.children[i], root());
            const first = target();
            if (!window.__motifPreviewCompositing(token, {opacity:0.54}) || getComputedStyle(first).opacity !== '0.54') return false;
            if (!window.__motifPreviewProperties(token, {fill: 'red'})) return false;
            window.__motifApplyVisibilityPlan({ hiddenTokens: [token] });
            if (getComputedStyle(first).visibility !== 'hidden') return false;
            await window.__motifSeek(earlier);
            window.__motifInspectLayers();
            const replacement = target();
            if (!replacement || first === replacement) return false;
            if (window.__motifPreviewCompositing(token, {opacity:0.54}) || window.__motifLiveTransform(token, {dx:5})) return false;
            if (window.__motifPreviewProperties(token, {fill: 'green'}) ||
                window.__motifPreviewStructure({action:'delete', tokens:[token]}).ok) return false;
            return getComputedStyle(replacement).visibility !== 'hidden' && getComputedStyle(replacement).opacity !== '0.54';
            """, arguments: ["path": subject.elementPath!, "token": subject.runtimeToken!, "earlier": earlier], contentWorld: .page)
        precondition(verified as? Bool == true)
        print("Stale node preview refused after seek")
        await bridge.shutdown()
        if args.count != 6 { try await verifyNativeCSS(in: root) }
    }

    @MainActor
    private static func verifyNativeCSS(in root: URL) async throws {
        let html = """
        <!doctype html><style>
          @keyframes fade { from {opacity:0} to {opacity:1} }
          rect { animation: fade 2s linear infinite }
          #dot { transform:translate(2px,3px); transform-origin: 5px 5px; }
        </style><svg><rect id="box" class="tile" style="fill:blue" fill="red" width="40" height="20"/><circle id="dot" r="5"/>
        <g id="guard"><path onclick="window.invalidClone=true" d="M1 2H3"/></g></svg>
        """
        let scheme = MotifDraftSchemeHandler()
        let cfg = WKWebViewConfiguration()
        cfg.setURLSchemeHandler(scheme, forURLScheme: "motif")
        let request = MotifHarnessBuilder.prepareRequest(
            scheme: scheme, controller: cfg.userContentController, projectRoot: root,
            files: ["index.html": html], binaryAssets: [:], entry: "index.html", interactive: true, transparent: false
        )!
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 960, height: 540), configuration: cfg)
        view.load(request)
        for _ in 0..<50 {
            try await Task.sleep(for: .milliseconds(100))
            if (try? await StageSeekRequests().seek(0.5, in: view)) != nil { break }
        }
        let frame = try await OffscreenWKRenderer.inspectFrame(in: view)
        guard let rect = frame?.inputs.first, let animation = rect.runtimeAnimations.first else {
            throw NSError(domain: "Missing CSS animation", code: 2)
        }
        precondition(rect.svgAttrs?["class"] == "tile" && rect.svgAttrs?["style"] == "fill:blue")
        precondition(rect.svgAttrs?["fill"] == "red" && rect.computedStyles["fill"] == "rgb(0, 0, 255)")
        precondition(animation.name == "fade" && animation.kind == "CSSAnimation")
        precondition(animation.currentTime == 500 && animation.computedTiming?.duration == 2000)
        precondition(rect.computedStyles["opacity"] == "0.25" && rect.computedStyles["d"] == nil)
        try await OffscreenWKRenderer.validate(projectRoot: root, files: ["index.html": html], binaryAssets: [:],
                                               entry: "index.html", times: [0.5])
        print("HTML CSS animation seek and WebKit candidate validation checked")
        let result = try await view.callAsyncJavaScript("""
            const svg = document.querySelector('svg');
            const initial = svg.outerHTML;
            const nodes = window.__motifInspectLayers();
            const [rect, circle, unsafe] = nodes.map(n => n.runtimeToken);
            const batch = window.__motifPreviewProperties;
            const update = (token, key, value) => batch(token, {[key]: value});
            const edit = (action, tokens, args = {}) => window.__motifPreviewStructure({action, tokens, ...args}).ok;
            const box = svg.querySelector('#box');
            const dot = svg.querySelector('#dot');
            const transform = window.__motifLiveTransform;
            const initialMatrix = dot.getCTM();
            if (!transform(circle, {dx:7,dy:0,scaleX:1,scaleY:1,rotation:0})) return 'CSS transform rejected';
            if (Math.abs(dot.getCTM().e - initialMatrix.e - 7) > 0.001)
                return 'CSS transform ' + [initialMatrix.e, dot.getCTM().e, dot.outerHTML, getComputedStyle(dot).transform];
            if (!transform(circle, null) || Math.abs(dot.getCTM().e - initialMatrix.e) > 0.001 || dot.hasAttribute('style'))
                return 'CSS cancellation ' + [initialMatrix.e, dot.getCTM().e, dot.outerHTML];
            if (edit('duplicate', [unsafe]) || update(rect, 'onclick', 'x') ||
                update(rect, 'fill', 'url(https://invalid.invalid/foo.svg#x)')) return 'unsafe mutation';
            if (batch(rect, {fill:'yellow', 'stroke-opacity':'2'}) || svg.outerHTML !== initial)
                return 'partial batch mutated the node';
            if (!batch(rect, {fill:'green', 'stroke-width':'3'}) || getComputedStyle(box).fill !== 'rgb(0, 128, 0)' ||
                box.getAttribute('stroke-width') !== '3') return 'batch preview';
            if (!update(rect, 'width', '64') || box.width.baseVal.value !== 64 ||
                !update(rect, 'fill', '#ff0000') || getComputedStyle(box).fill !== 'rgb(255, 0, 0)') return 'property';
            if (!update(rect, 'transform', 'translate(4 1)') || box.transform.baseVal.numberOfItems !== 1 ||
                update(rect, 'width', '-12') || update(rect, 'r', '14')) return 'geometry';
            if (!update(rect, 'width', '96') || box.width.baseVal.value !== 96) return 'repeat';
            if (!edit('group', [circle, rect], {label:'pair'})) return 'group';
            const frame = window.__motifInspectFrame();
            const group = frame.inputs[0];
            if (!frame.hasStructurePreview || group.label !== 'pair' || group.children[0].domId !== 'box') return 'group evidence';
            if (!edit('rename', [group.runtimeToken], {label:'shapes'}) ||
                window.__motifInspectLayers()[0].label !== 'shapes') return 'rename';
            if (!edit('ungroup', [group.runtimeToken]) || box.parentNode !== svg || dot.parentNode !== svg) return 'ungroup';
            if (!edit('reorder', [rect], {direction:'up'}) || box.previousElementSibling !== dot) return 'reorder';
            if (!edit('duplicate', [rect]) || box.nextElementSibling.localName !== 'rect' ||
                box.nextElementSibling.id !== 'box-copy' || svg.querySelectorAll('#box').length !== 1 ||
                getComputedStyle(box.nextElementSibling).opacity !== getComputedStyle(box).opacity) return 'duplicate';
            if (!edit('delete', [circle]) || dot.isConnected) return 'delete';
            if (!(await window.__motifSeek(1)).ok || svg.outerHTML !== initial || svg.querySelector('#box') !== box ||
                window.__motifInspectFrame().hasStructurePreview) return 'restore';
            box.id = 'reused';
            const replacement = window.__motifInspectFrame().inputs[0].runtimeToken;
            if (replacement === rect || update(rect, 'width', '22') || edit('delete', [rect]) ||
                !update(replacement, 'width', '25') || box.width.baseVal.value !== 25) return 'recycled node';
            return 'ok';
            """, arguments: [:], contentWorld: .page)
        guard result as? String == "ok" else {
            throw NSError(domain: "Runtime preview failure at " + String(describing: result), code: 3)
        }
        print("Native DOM preview operations, active-content guard and exact seek restoration checked")
        try await verifyStructure(in: view)
    }

    @MainActor
    private static func verifyStructure(in view: WKWebView) async throws {
        let result = try await view.callAsyncJavaScript(#"""
            const svg = document.querySelector('svg');
            svg.innerHTML = `
              <style>#blended {mix-blend-mode:multiply} #target {transform:translateX(5px)}
                #clockGroup > rect {animation-duration:4s}
                g:last-child > path {fill:maroon}</style>
              <g id="pack-copy"></g>
              <g id="pack" aria-labelledby="caption outside" data-layer="hero" data-color="#ink">
                <title id="caption">caption</title>
                <defs><linearGradient id="ink"><stop offset="0" stop-color="blue"/></linearGradient>
                  <clipPath id="window"><circle r="10"/></clipPath></defs>
                <path id="shape" clip-path="url(#window)" style="fill:url('#ink')" d="M0 0H10V5Z">
                  <animate id="fade" attributeName="opacity" values="0;1" begin="shape.click;4s" dur="1s"/>
                </path>
                <use href="#shape" x="12"/>
              </g>
              <use id="link" xlink:href="#shape" aria-describedby="caption"/>
              <text id="outside">outside</text>
              <g id="plain" transform="translate(10 5)" fill="red" style="fill:blue;stroke-width:3" stroke="black">
                <path id="line" d="M0 0H6" transform="scale(2)"/>
                <circle id="point" r="4" fill="green" style="stroke:orange"/>
              </g>
              <g id="alpha" opacity=".5"><circle r="4"/><circle r="5"/></g>
              <g id="blended"><circle r="5"/></g>
              <g id="clipped" clip-path="url(#window)"><circle r="4"/></g>
              <g id="masked" mask="url(#mask)"><circle r="4"/></g>
              <g id="referenced"><circle r="4"/></g><use href="#referenced"/>
              <g id="cascade" fill="blue" transform="translate(8)"><path id="target" d="M0 0H8"/></g>
              <g id="clockGroup"><rect id="clockBox" width="4" height="4"/></g>
              <g id="external"><animate href="#outside" attributeName="opacity" begin="4s" values="0;1" dur="1s"/></g>
              <g id="active"><path onclick="void 0" d="M0 0H6"/></g>
              <g id="last"><path d="M0 0H6"/></g>`;
            if (!(await window.__motifSeek(1)).ok) return 'initial seek';
            const byId = id => document.getElementById(id);
            const get = id => window.__motifInspectLayers().find(node => node.domId === id)?.runtimeToken;
            const act = (action,...ids) => window.__motifPreviewStructure({action,tokens:ids.map(get)});
            const initial = svg.outerHTML;
            const clock = () => byId('clockBox').getAnimations()[0];
            const opacity = getComputedStyle(byId('clockBox')).opacity;
            if (act('ungroup','clockGroup').ok || clock().playState !== 'paused' || clock().currentTime !== 1000 ||
                getComputedStyle(byId('clockBox')).opacity !== opacity) return 'animation rollback';
            if (act('duplicate','external').ok) return 'animation redirected to unselected original';
            if (act('duplicate','last').ok) return 'sibling selector changed original paint';
            for (const id of ['alpha','blended','clipped','masked','referenced','cascade','active']) {
                const failed = id === 'active' ? act('duplicate','pack',id) : act('ungroup',id);
                if (failed?.ok !== false || !failed.reason || svg.outerHTML !== initial ||
                    window.__motifInspectFrame().hasStructurePreview) return 'unsafe preview ' + id;
            }
            const copy = act('duplicate','link','pack');
            if (!copy.ok) return 'copy ' + copy.reason;
            const pack = byId('pack-copy-2');
            if (pack?.dataset.layer !== 'hero' || pack.dataset.color !== '#ink' ||
                pack.getAttribute('aria-labelledby') !== 'caption-copy outside' ||
                pack.querySelector('use').getAttribute('href') !== '#shape-copy' ||
                byId('link-copy').getAttribute('xlink:href') !== '#shape-copy' ||
                byId('link-copy').getAttribute('aria-describedby') !== 'caption-copy' ||
                byId('shape-copy').getAttribute('clip-path') !== 'url(#window-copy)' ||
                !byId('shape-copy').style.fill.includes('#ink-copy') ||
                byId('fade-copy').getAttribute('begin') !== 'shape-copy.click;4s' ||
                byId('link').getAttribute('xlink:href') !== '#shape') return 'local references';
            const line = byId('line'), dot = byId('point');
            function appearance(el) {
                const m = el.getCTM(), s = getComputedStyle(el);
                return [m.a,m.b,m.c,m.d,m.e,m.f,s.fill,s.stroke,s.strokeWidth].join('|');
            }
            const before = [line,dot].map(appearance).join('/');
            const ungrouped = act('ungroup','plain');
            if (!ungrouped.ok || line.parentNode !== svg || dot.parentNode !== svg ||
                before !== [line,dot].map(appearance).join('/')) return 'inheritance ' + ungrouped.reason;
            if (!(await window.__motifSeek(0.5)).ok || svg.outerHTML !== initial ||
                byId('line') !== line || byId('point') !== dot ||
                window.__motifInspectFrame().hasStructurePreview) return 'rollback';
            return 'ok';
            """#, arguments: [:], contentWorld: .page)
        guard result as? String == "ok" else {
            throw NSError(domain: "Structure preview failure at " + String(describing: result), code: 4)
        }
        print("Preview copies preserve scoped references and data, ungroup checks inheritance and compositing")
    }
}

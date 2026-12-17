import AppKit
import AVFoundation
import Foundation
import MotifCore
import WebKit

/// Custom WKURLSchemeHandler serving in-memory draft files and streaming >8 MiB binary assets with Range 206.
@MainActor
final class MotifDraftSchemeHandler: NSObject, WKURLSchemeHandler {
    var resolveMissing: ((String) async -> BridgeWorkspaceSnapshot?)?
    var noteMissing: ((String) -> Void)?
    private(set) var requests = DocumentRequests()
    let moduleWaiter = "__motif_modules_\(UUID().uuidString).mjs"
    private var servedModules = Set<String>()
    private var lookups: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var generation = 0
    private var projectRoot: URL?
    private var resourceStamps: [String: String]?
    private var memoryFiles: [String: Data] = [:]
    private var harnessHTML: Data = Data()
    private var videoFrames: [String: VideoFrames] = [:]

    func configure(
        projectRoot: URL?,
        files: [String: String],
        binaryAssets: [String: Data] = [:],
        resourceStamps: [String: String]? = nil,
        harnessHTML: String
    ) {
        generation += 1
        videoFrames.removeAll()
        requests = DocumentRequests()
        servedModules.removeAll()
        self.projectRoot = projectRoot?.standardizedFileURL
        self.resourceStamps = resourceStamps
        self.harnessHTML = Data(harnessHTML.utf8)
        var map: [String: Data] = [:]
        map.reserveCapacity(files.count + binaryAssets.count)
        for (rel, text) in files {
            map[normalizeRel(rel)] = Data(text.utf8)
        }
        for (rel, bytes) in binaryAssets {
            map[normalizeRel(rel)] = bytes
        }
        self.memoryFiles = map
    }

    private func normalizeRel(_ path: String) -> String {
        var s = path
        while s.hasPrefix("/") { s.removeFirst() }
        return s
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url, url.scheme == "motif", url.host == "work" else {
            urlSchemeTask.didFailWithError(NSError(domain: "MotifScheme", code: 400))
            return
        }
        let rel = normalizeRel(url.path)
        guard ProjectWorkspace.isResourcePath(rel) else {
            respond404(task: urlSchemeTask, url: url)
            return
        }

        if rel == moduleWaiter {
            // This private import has no exports. Join only a previously served
            // URL, including its query and fragment, in this document's map.
            guard let target = url.query?.removingPercentEncoding, servedModules.contains(target),
                  let literal = try? JSONEncoder().encode(target) else {
                respond404(task: urlSchemeTask, url: url)
                return
            }
            let script = "import " + String(decoding: literal, as: UTF8.self) + ";"
            respond(task: urlSchemeTask, url: url, data: Data(script.utf8), mime: "text/javascript; charset=utf-8")
            return
        }
        if rel == "__motif_harness__.html", !harnessHTML.isEmpty {
            respond(task: urlSchemeTask, url: url, data: harnessHTML, mime: "text/html; charset=utf-8")
            return
        }
        if memoryFiles[rel] == nil, resourceStamps != nil, resourceStamps?[rel] == nil {
            if let resolveMissing {
                let key = ObjectIdentifier(urlSchemeTask)
                let current = generation
                lookups[key] = Task { @MainActor [weak self] in
                    let expanded = await resolveMissing(rel)
                    guard let self, lookups.removeValue(forKey: key) != nil else { return }
                    guard let expanded, generation == current else {
                        respond404(task: urlSchemeTask, url: url)
                        return
                    }
                    // All previously admitted inputs were checked by the bridge.
                    // Never read an unknown path from disk to answer a request.
                    for (file, text) in expanded.files where memoryFiles[file] == nil {
                        memoryFiles[file] = Data(text.utf8)
                    }
                    resourceStamps = expanded.resourceStamps
                    serve(urlSchemeTask, url, rel)
                }
                return
            }
            noteMissing?(rel)
        }
        serve(urlSchemeTask, url, rel)
    }

    private func serve(_ urlSchemeTask: any WKURLSchemeTask, _ url: URL, _ rel: String) {
        let root = projectRoot
        let stamps = resourceStamps
        if mimeType(for: rel).hasPrefix("video/"), urlSchemeTask.request.value(forHTTPHeaderField: "Accept") == "image/png",
           let value = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "_frame" })?.value,
           let seconds = Double(value), seconds.isFinite, seconds >= 0 {
            servePicture(urlSchemeTask, url: url, file: rel, seconds: seconds)
            return
        }
        if ["js", "mjs"].contains(url.pathExtension.lowercased()) {
            requests.modules.insert(rel)
            servedModules.insert(url.absoluteString)
        }
        if ["json", "lrc", "vtt"].contains(url.pathExtension.lowercased()) ||
            urlSchemeTask.request.value(forHTTPHeaderField: "Sec-Fetch-Dest") == "empty" {
            requests.data.insert(rel)
        }
        if let data = memoryFiles[rel] {
            respond(task: urlSchemeTask, url: url, data: data, mime: mimeType(for: rel))
            return
        }

        guard let root, stamps == nil || stamps?[rel] != nil,
              let (handle, totalSize) = ProjectWorkspace.openFile(rel, in: root) else {
            respond404(task: urlSchemeTask, url: url)
            return
        }
        defer { try? handle.close() }
        if let stamp = stamps?[rel], !ProjectWorkspace.matches(stamp, descriptor: handle.fileDescriptor) {
            respond404(task: urlSchemeTask, url: url)
            return
        }

        var first = Int64(0)
        var last = totalSize - 1
        var headers = [
            "Content-Type": mimeType(for: rel),
            "Access-Control-Allow-Origin": "*",
            "Cache-Control": "no-store",
            "Accept-Ranges": "bytes"
        ]
        let range = urlSchemeTask.request.value(forHTTPHeaderField: "Range")
        if let range {
            guard let requested = Self.byteRange(range, size: totalSize) else {
                let response = HTTPURLResponse(url: url, statusCode: 416, httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Range": "bytes */\(totalSize)"])!
                urlSchemeTask.didReceive(response)
                urlSchemeTask.didFinish()
                return
            }
            first = requested.lowerBound
            last = min(requested.upperBound, first + 2 * 1024 * 1024 - 1)
            headers["Content-Range"] = "bytes \(first)-\(last)/\(totalSize)"
        }
        let length = last - first + 1
        headers["Content-Length"] = String(length)
        do {
            try handle.seek(toOffset: UInt64(first))
            let response = HTTPURLResponse(url: url, statusCode: range == nil ? 200 : 206,
                httpVersion: "HTTP/1.1", headerFields: headers)!
            urlSchemeTask.didReceive(response)
            var remaining = length
            while remaining > 0 {
                let chunk = try handle.read(upToCount: Int(min(remaining, 2 * 1024 * 1024))) ?? Data()
                guard !chunk.isEmpty, stamps?[rel].map({ ProjectWorkspace.matches($0, descriptor: handle.fileDescriptor) }) != false
                else { throw CocoaError(.fileReadCorruptFile) }
                urlSchemeTask.didReceive(chunk)
                remaining -= Int64(chunk.count)
            }
            urlSchemeTask.didFinish()
        } catch {
            urlSchemeTask.didFailWithError(error)
        }
    }

    /// Native video surfaces may report HAVE_ENOUGH_DATA while returning
    /// transparent pixels to WebKit. Decode the same immutable resource for
    /// composition. No project URL is ever handed directly to AVFoundation.
    @MainActor private final class VideoFrames {
        let temporary: URL
        let generator: AVAssetImageGenerator

        init(bytes: Data, name: String) throws {
            temporary = FileManager.default.temporaryDirectory.appending(path: "motif-frame-\(UUID())")
                .appendingPathExtension((name as NSString).pathExtension)
            try bytes.write(to: temporary, options: .withoutOverwriting)
            generator = AVAssetImageGenerator(asset: AVURLAsset(url: temporary))
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            generator.appliesPreferredTrackTransform = true
        }

        func frame(at seconds: Double) async throws -> Data {
            let duration = try await generator.asset.load(.duration).seconds
            guard duration.isFinite, duration > 0, seconds >= 0, seconds <= duration + 0.0001 else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let time = CMTime(seconds: min(seconds, max(0, duration - 0.0001)), preferredTimescale: 600_000_000)
            let picture: CGImage = try await withCheckedThrowingContinuation { continuation in
                generator.generateCGImageAsynchronously(for: time) { image, _, error in
                    if let image { continuation.resume(returning: image) }
                    else { continuation.resume(throwing: error ?? CocoaError(.fileReadCorruptFile)) }
                }
            }
            guard let data = NSBitmapImageRep(cgImage: picture).representation(using: .png, properties: [:]) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return data
        }

        deinit { try? FileManager.default.removeItem(at: temporary) }
    }

    private func servePicture(_ task: any WKURLSchemeTask, url: URL, file: String, seconds: Double) {
        let key = ObjectIdentifier(task)
        let current = generation
        lookups[key] = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { lookups.removeValue(forKey: key) }
            do {
                let decoder: VideoFrames
                if let cached = videoFrames[file] {
                    decoder = cached
                } else {
                    let data: Data
                    if let memory = memoryFiles[file] { data = memory }
                    else {
                        guard let root = projectRoot, let stamp = resourceStamps?[file],
                              let (handle, _) = ProjectWorkspace.openFile(file, in: root) else { throw CocoaError(.fileNoSuchFile) }
                        defer { try? handle.close() }
                        guard ProjectWorkspace.matches(stamp, descriptor: handle.fileDescriptor),
                              let bytes = try handle.readToEnd(),
                              ProjectWorkspace.matches(stamp, descriptor: handle.fileDescriptor) else {
                            throw CocoaError(.fileReadCorruptFile)
                        }
                        data = bytes
                    }
                    decoder = try VideoFrames(bytes: data, name: file)
                    if videoFrames.count >= 4, let old = videoFrames.keys.first { videoFrames[old] = nil }
                    videoFrames[file] = decoder
                }
                let image = try await decoder.frame(at: seconds)
                guard lookups[key] != nil, !Task.isCancelled else { return }
                guard current == generation else { throw CocoaError(.userCancelled) }
                respond(task: task, url: url, data: image, mime: "image/png")
            } catch {
                if lookups[key] != nil && !Task.isCancelled { task.didFailWithError(error) }
            }
        }
    }

    private static func byteRange(_ value: String, size: Int64) -> ClosedRange<Int64>? {
        guard size > 0, value.hasPrefix("bytes=") else { return nil }
        let bounds = value.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
        guard bounds.count == 2 else { return nil }
        if bounds[0].isEmpty {
            guard let suffix = Int64(bounds[1]), suffix > 0 else { return nil }
            return max(0, size - suffix)...(size - 1)
        }
        guard let start = Int64(bounds[0]), start >= 0, start < size else { return nil }
        guard let end = bounds[1].isEmpty ? size - 1 : Int64(bounds[1]), end >= start else { return nil }
        return start...min(end, size - 1)
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {
        lookups.removeValue(forKey: ObjectIdentifier(urlSchemeTask))?.cancel()
    }

    private func respond(task: any WKURLSchemeTask, url: URL, data: Data, mime: String) {
        var headers: [String: String] = [
            "Content-Type": mime,
            "Content-Length": "\(data.count)",
            "Accept-Ranges": "bytes",
            "Access-Control-Allow-Origin": "*",
            "Cache-Control": "no-store"
        ]
        let range = task.request.value(forHTTPHeaderField: "Range")
        var chunk = data
        if let range {
            let size = Int64(data.count)
            guard let requested = Self.byteRange(range, size: size) else {
                task.didReceive(HTTPURLResponse(url: url, statusCode: 416, httpVersion: "HTTP/1.1",
                                headerFields: ["Content-Range": "bytes */\(size)"])!)
                task.didFinish()
                return
            }
            let lower = Int(requested.lowerBound)
            let upper = min(Int(requested.upperBound) + 1, lower + 2 * 1024 * 1024)
            chunk = data.subdata(in: lower..<upper)
            headers["Content-Range"] = "bytes \(lower)-\(upper - 1)/\(size)"
            headers["Content-Length"] = String(chunk.count)
        }
        let resp = HTTPURLResponse(url: url, statusCode: range == nil ? 200 : 206,
            httpVersion: "HTTP/1.1", headerFields: headers)!
        task.didReceive(resp)
        task.didReceive(chunk)
        task.didFinish()
    }

    private func respond404(task: any WKURLSchemeTask, url: URL) {
        let resp = HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: nil)!
        task.didReceive(resp)
        task.didFinish()
    }

    private func mimeType(for path: String) -> String {
        switch (path as NSString).pathExtension.lowercased() {
        case "js", "mjs": return "application/javascript; charset=utf-8"
        case "json": return "application/json; charset=utf-8"
        case "html", "htm": return "text/html; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "svg": return "image/svg+xml"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "webp": return "image/webp"
        case "woff2": return "font/woff2"
        case "woff": return "font/woff"
        case "ttf": return "font/ttf"
        case "otf": return "font/otf"
        case "flac": return "audio/flac"
        case "wav": return "audio/wav"
        case "mp3": return "audio/mpeg"
        case "m4a": return "audio/mp4"
        case "aac": return "audio/aac"
        case "aif", "aiff": return "audio/aiff"
        case "ogg", "opus": return "audio/ogg"
        case "gif": return "image/gif"
        case "avif": return "image/avif"
        case "bmp": return "image/bmp"
        case "ico": return "image/x-icon"
        case "mp4", "m4v": return "video/mp4"
        case "mov": return "video/quicktime"
        case "webm": return "video/webm"
        case "gltf": return "model/gltf+json"
        case "glb": return "model/gltf-binary"
        default: return "application/octet-stream"
        }
    }
}

/// Shared harness builder for both interactive stage and offscreen sequence rendering.
enum MotifHarnessBuilder {
    private static let clockScript = (try? SourceBridgeClient.sceneClockScript()) ??
        "throw Error('无法读取工程播放时钟，请检查应用包中的源码桥资源');"

    /// Unified stage runtime JS shared by both standalone HTML/SVG entries and ESM module entries.
    private static func sharedStageRuntimeJS(rootSelectorExpr: String, interactive: Bool) -> String {
        """
          const NON_RENDER_TAGS = new Set(['defs','symbol','clippath','mask','pattern','marker','filter','lineargradient','radialgradient','style','script','title','desc','metadata','stop','animate','animatetransform','animatemotion','set','mpath']);
          const htmlNS = 'http://www.w3.org/1999/xhtml';
          const htmlNonLayers = new Set(['base','head','link','meta','noscript','param','script','source','style','template','title','track']);
          const isHTML = el => el?.namespaceURI === htmlNS;
          const unboxedInline = (el, style) => style.display === 'inline' && !/^(img|video|canvas|iframe|input)$/.test(el.localName);
          const skipLayer = el => (isHTML(el) ? htmlNonLayers : NON_RENDER_TAGS).has(el.localName.toLowerCase());
          const driveScene = window[Symbol.for('motif.scene.clock.driver')];
          const three = window[Symbol.for('motif.scene.three')];
          let currentTime = 0;
          // A WeakMap tracks actual nodes, never sibling positions. Tokens belong to a
          // single document and cannot match a replacement node at the same address.
          const issued = new WeakMap();
          const inspected = new Map();
          const documentKey = crypto.getRandomValues(new Uint32Array(4)).join('-');
          let serial = 0;
          function tokenOf(el) {
            // A seek hook may recycle the same Node for another named instance.
            // Temporary labels, geometry and paint edits never change this stamp.
            const prior = issued.get(el);
            const key = authoredKeyOf(el);
            if (prior && prior.key === key && prior.id === el.id) return prior.token;
            if (prior) inspected.delete(prior.token);
            const token = documentKey + '-' + (++serial);
            issued.set(el, {token, key, id: el.id});
            return token;
          }
          function resolveNode(token) {
            const el = inspected.get(token);
            return el?.isConnected && stageRoot()?.contains(el) && tokenOf(el) === token ? el : null;
          }
          const liveOverrides = new Map();
          const compositingOverrides = new Map();
          const hiddenNodes = new Set();
          const hiddenAttr = 'data-view-' + documentKey;
          let pathPreview = null;

          // SVG-only documents use their own user space. Mixed documents
          // and sibling SVG viewports share the CSS layout viewport.
          function documentRoot() {
            const body = document.body;
            if (!body) return document.documentElement;
            const roots = [...body.children].filter(el => !skipLayer(el));
            if (roots.length === 1 && roots[0].localName === 'svg' &&
                ![...body.childNodes].some(n => n.nodeType === 3 && n.data.trim())) return roots[0];
            return body;
          }

          function stageRoot() {
            return \(rootSelectorExpr);
          }

          const viewportBox = () => ({x:0, y:0, w:innerWidth, h:innerHeight});
          function rootMatrix(svg) {
            if (!svg) return null;
            if (isHTML(svg)) return new DOMMatrix();
            try {
              const m = svg.getScreenCTM?.();
              return m && m.is2D !== false && [m.a,m.b,m.c,m.d,m.e,m.f].every(Number.isFinite) ? m : null;
            } catch { return null; }
          }
          function stageInverse(svg) {
            try {
              const m = rootMatrix(svg)?.inverse();
              return m && [m.a,m.b,m.c,m.d,m.e,m.f].every(Number.isFinite) ? m : null;
            } catch { return null; }
          }
          function projection(svg) {
            const m = rootMatrix(svg);
            return {viewport:viewportBox(), rootToViewport:m ? {a:m.a,b:m.b,c:m.c,d:m.d,tx:m.e,ty:m.f} : null};
          }
          function stageBounds(el, rootInv) {
            if (!rootInv) return null;
            let r = el.getBoundingClientRect();
            let m = rootInv;
            // A rotated screen-aligned bounding box would expand twice. Start
            // from the element's local geometry when the root axes are skewed.
            if ((m.b || m.c) && el.getBBox && el.getScreenCTM) {
              r = el.getBBox();
              m = m.multiply(el.getScreenCTM());
            }
            const cx = r.x + r.width / 2, cy = r.y + r.height / 2;
            const pivotX = m.a * cx + m.c * cy + m.e, pivotY = m.b * cx + m.d * cy + m.f;
            const width = Math.abs(m.a) * r.width + Math.abs(m.c) * r.height;
            const height = Math.abs(m.b) * r.width + Math.abs(m.d) * r.height;
            if (![pivotX, pivotY, width, height].every(Number.isFinite) || !(width || height)) return null;
            return {x:pivotX - width / 2, y:pivotY - height / 2, width, height, pivotX, pivotY};
          }

          function getViewBox(svg) {
            if (!svg) return { x: 0, y: 0, w: 1920, h: 1080 };
            if (isHTML(svg)) return viewportBox();
            const vb = svg.viewBox?.animVal ?? svg.viewBox?.baseVal;
            if (vb && vb.width > 0 && vb.height > 0) {
              return { x: vb.x, y: vb.y, w: vb.width, h: vb.height };
            }
            const r = svg.getBoundingClientRect();
            const w = svg.width?.animVal?.value || r.width || 1920;
            const h = svg.height?.animVal?.value || r.height || 1080;
            return { x: 0, y: 0, w: Math.max(1, w), h: Math.max(1, h) };
          }

          function ensureViewAidsStyle() {
            let styleEl = document.getElementById('__motif_view_aids__');
            if (!styleEl) {
              styleEl = document.head ? document.createElement('style')
                : document.createElementNS('http://www.w3.org/2000/svg', 'style');
              styleEl.id = '__motif_view_aids__';
              (document.head || document.documentElement).appendChild(styleEl);
            }
            return styleEl;
          }

          function authoredKeyOf(el) {
            if (!el || !el.getAttribute) return null;
            return el.getAttribute('data-character')
              || el.getAttribute('data-camera')
              || el.getAttribute('data-motif-id')
              || el.getAttribute('data-motion-id')
              || el.getAttribute('data-layer')
              || el.getAttribute('data-group')
              || el.getAttribute('data-track')
              || (el.id || null);
          }

          function elementPathOf(el, svg) {
            if (!el || !svg || el === svg) return null;
            const path = [];
            let cur = el;
            while (cur && cur !== svg) {
              const par = cur.parentElement;
              if (!par) return null;
              path.unshift(Array.prototype.indexOf.call(par.children, cur));
              cur = par;
            }
            return cur === svg ? path : null;
          }

          function applyVisibilityRules(svg, plan) {
            for (const el of hiddenNodes) el.removeAttribute(hiddenAttr);
            hiddenNodes.clear();
            if (!svg || !plan) return;
            const skip = new Set((plan.hiddenTokens || []).map(resolveNode).filter(Boolean));
            const soloTargets = (plan.soloTokens || []).map(token => resolveNode(token) ?? three?.container(token)).filter(Boolean);
            if (soloTargets.length > 0) {
              const keep = new Set();
              const siblings = new Set();
              for (const focus of soloTargets) {
                let node = focus;
                while (node && node !== svg) {
                  keep.add(node);
                  const par = node.parentElement;
                  if (par) {
                    for (const peer of par.children) {
                      if (peer !== node && !skipLayer(peer)) {
                        siblings.add(peer);
                      }
                    }
                  }
                  node = par;
                }
              }
              for (const peer of siblings) {
                if (!keep.has(peer)) skip.add(peer);
              }
            }

            const style = ensureViewAidsStyle();
            const rules = [`[${hiddenAttr}=""], [${hiddenAttr}=""] * { opacity: 0 !important; visibility: hidden !important; pointer-events: none !important; }`];
            for (const {canvas,tag} of three?.isolate(plan) ?? []) {
              if (skip.has(canvas)) continue;
              const key = 'canvas' + rules.length;
              const effect = getComputedStyle(canvas).filter;
              rules.push(`canvas[${hiddenAttr}="${key}"] { filter: url("#${tag}") ${effect==='none'?'':effect} !important; }`);
              hiddenNodes.add(canvas);
              canvas.setAttribute(hiddenAttr, key);
            }
            const next = rules.join('');
            if (style.textContent !== next) style.textContent = next;
            for (const el of skip) {
              hiddenNodes.add(el);
              el.setAttribute(hiddenAttr, '');
            }
          }

          function invertMatrix2D(m) {
            if (!Array.isArray(m) || m.length !== 6) return null;
            const [a, b, c, d, e, f] = m;
            const det = a * d - b * c;
            if (!Number.isFinite(det) || Math.abs(det) < 1e-12) return null;
            const ia = d / det, ib = -b / det, ic = -c / det, id = a / det;
            return [ia, ib, ic, id, -(ia * e + ic * f), -(ib * e + id * f)];
          }

          function parseUrlRef(raw) {
            if (!raw) return null;
            const s = String(raw);
            const idx = s.indexOf('#');
            if (idx < 0) return null;
            return s.slice(idx + 1).replace(/['"\\)\\s].*$/, '') || null;
          }

          function svgMatrixInViewBox(node, rootInv) {
            if (!rootInv || !node || typeof node.getScreenCTM !== 'function') return null;
            try {
              const screen = node.getScreenCTM();
              if (!screen || screen.is2D === false) return null;
              const m = rootInv.multiply(screen);
              const arr = [m.a, m.b, m.c, m.d, m.e, m.f];
              return arr.every(Number.isFinite) ? arr : null;
            } catch {
              return null;
            }
          }

          // WebKit maps border-box points through the actual layout, scroll offsets
          // and transforms. Remove only the element's own CSS transform to recover
          // the frame in which a new transform can be composed without moving layout.
          function htmlGeometry(el, style) {
            if (typeof webkitConvertPointFromNodeToPage !== 'function' || typeof WebKitPoint !== 'function' ||
                el.getClientRects().length !== 1 || ['contents','none'].includes(style.display) ||
                unboxedInline(el, style) ||
                !['view-box','border-box','stroke-box'].includes(style.transformBox)) return null;
            try {
              for (let n = el; n; n = n.parentElement) {
                const cs = n === el ? style : getComputedStyle(n);
                if (cs.perspective !== 'none' || cs.transform.startsWith('matrix3d(')) return null;
              }
              const point = (x,y) => webkitConvertPointFromNodeToPage(el, new WebKitPoint(x,y));
              const p = point(0,0), u = point(256,0), v = point(0,256), end = point(256,256);
              if (Math.hypot(end.x + p.x - u.x - v.x, end.y + p.y - u.y - v.y) > 0.01) return null;
              const world = [(u.x-p.x)/256, (u.y-p.y)/256, (v.x-p.x)/256, (v.y-p.y)/256,
                             p.x - scrollX, p.y - scrollY];
              const [x,y] = style.transformOrigin.split(' ').map(parseFloat);
              const local = new DOMMatrix(style.transform === 'none' ? undefined : style.transform);
              if (![...world,x,y].every(Number.isFinite) || !local.is2D || !invertMatrix2D(world)) return null;
              const m = new DOMMatrix(world).translate(x,y).multiply(local.inverse()).translate(-x,-y);
              const parent = [m.a,m.b,m.c,m.d,m.e,m.f];
              return parent.every(Number.isFinite) ? {world, parent} : null;
            } catch { return null; }
          }

          function isElementRenderedVisible(el) {
            if (!el) return false;
            try {
              const cs = getComputedStyle(el);
              if (cs.display === 'none' || cs.visibility === 'hidden') return false;
              const op = parseFloat(cs.opacity);
              if (Number.isFinite(op) && op <= 0.001) return false;
              if (isHTML(el)) {
                for (let n = el.parentElement; n; n = n.parentElement) {
                  const parent = getComputedStyle(n);
                  if (parent.display === 'none' || Number(parent.opacity) <= 0.001) return false;
                }
              }
              return true;
            } catch {
              return true;
            }
          }

          const lengths = new Set(['x','y','x1','y1','x2','y2','width','height','r','rx','ry','cx','cy']);
          const htmlLengths = new Set(['left','top','width','height','border-radius']);
          const htmlEditable = new Set([...htmlLengths,'transform','opacity','color','background-color','visibility','mix-blend-mode']);
          const htmlStyles = [...htmlEditable,'position','display','transform-origin','transform-box','pointer-events',
                              'translate','rotate','scale','font-size','font-family','font-weight','filter','clip-path','mask','mask-image','z-index','order','float','isolation','mix-blend-mode'];
          const paints = new Set(['opacity','fill','stroke','stroke-width','stroke-opacity','fill-opacity','fill-rule',
            'stroke-linecap','stroke-linejoin','stroke-dasharray','stroke-dashoffset','stroke-miterlimit','paint-order',
            'color','visibility','font-size','font-family','font-style','font-weight','text-anchor','letter-spacing',
            'mix-blend-mode','vector-effect','filter','mask','clip-path']);
          // Keep authored declarations separate from the resolved cascade. The translator
          // must see both when a style or a class overrides a presentation attribute.
          const svgAttributes = [...lengths, ...paints, 'id','class','style','aria-label','data-label','viewBox',
            'display','pointer-events','transform','transform-origin','transform-box','d','points','href',
            'xlink:href','preserveAspectRatio','animation','animation-name'];
          function layerAttributes(el, marker) {
            const out = {};
            if (isHTML(el)) {
              for (const {name, value} of el.attributes) {
                if (name === hiddenAttr || name === marker || name === marker + '-peer' || name === marker + '-key' || name === marker + '-placement') continue;
                if (/^(?:id|class|style|role|title|alt|width|height|hidden|src|href|(?:aria|data)-.+)$/.test(name))
                  out[name] = value;
              }
              return Object.keys(out).length ? out : null;
            }
            // Ordinary data attributes can carry an argument from a repeated
            // render call. Compare them against the clean stage before binding.
            for (const { name, value } of el.attributes) {
              if (name.startsWith('data-') && name !== hiddenAttr &&
                  (!marker || ![marker, marker + '-peer', marker + '-key', marker + '-placement'].includes(name))) out[name] = value;
            }
            for (const name of svgAttributes) {
              if (name === 'd' && el.localName.toLowerCase() !== 'path') continue;
              const v = el.getAttribute(name);
              if (v !== null) out[name] = v;
            }
            return Object.keys(out).length ? out : null;
          }

          function rootAttributes(svg, marker) {
            return Object.fromEntries([...svg.attributes]
              .filter(a => !marker || (a.name !== marker && a.name !== marker + '-peer' && a.name !== marker + '-key' && a.name !== marker + '-placement'))
              .map(a => [a.name, a.value]));
          }

          const containers = new Set(['svg', 'g', 'a', 'switch', 'foreignobject']);
          function layerText(el) {
            if (isHTML(el)) return [...el.childNodes].filter(n => n.nodeType === Node.TEXT_NODE)
              .map(n => n.textContent).join(' ').trim().slice(0, 80) || null;
            return el.localName === 'text' ? (el.textContent || '').trim().slice(0, 80) : null;
          }
          window.__motifTraceBindings = (attr, timeline = false) => {
            const svg = stageRoot();
            if (currentTime == null) return null;
            if (!svg) return timeline ? {hits: []} : null;
            const groups = new Map();
            const hits = [];
            function visit(el, path) {
              const tag = el.localName.toLowerCase();
              if (skipLayer(el)) return;
              const key = globalThis[attr]?.get?.(el) ?? el.getAttribute(attr);
              const chain = key && /^[0-9]+(:[0-9]+)*$/.test(key) ? key.split(':').map(Number) : [];
              const peer = el.getAttribute(attr + '-peer');
              const placement = el.getAttribute(attr + '-placement');
              const iteration = peer && /^[0-9]+$/.test(peer) ? Number(peer) : null;
              const keyAttribute = el.getAttribute(attr + '-key');
              // The overview needs source and hierarchy, never sampled geometry,
              // paint, computed effects or handles from a different document.
              let attrs;
              if (timeline) {
                attrs = {};
                for (const n of ['data-character','data-camera','data-motif-id','data-motion-id',
                                 'data-group','data-layer','data-track','aria-label','data-label',keyAttribute]) {
                  if (n && el.hasAttribute(n)) attrs[n] = el.getAttribute(n);
                }
              }
              const hit = {
                path, tag, namespaceURI: el.namespaceURI, id: el.id || null, name: authoredKeyOf(el),
                text: layerText(el), attrs: attrs ?? layerAttributes(el, attr), chain: chain.every(Number.isSafeInteger) ? chain : [],
                keyAttribute,
                canvas: timeline && three && tag === 'canvas' ? tokenOf(el) : undefined,
                placementIndex: placement && /^[0-9]+$/.test(placement) ? Number(placement) : null,
                reusedMarkup: globalThis[attr + '-reused']?.has(key) || undefined,
                effects: timeline ? [] : (el.getAnimations?.() || []).map(animation => ({
                  ...animationSnapshot(animation),
                  observedSource: globalThis[attr + '-effects']?.get(animation)
                })),
                iterationIndex: Number.isSafeInteger(iteration) ? iteration : null
              };
              hits.push(hit);
              if (hit.chain.length) {
                if (!groups.has(key)) groups.set(key, []);
                groups.get(key).push(hit);
              }
              if (isHTML(el) || containers.has(tag)) {
                Array.from(el.children).forEach((child, i) => visit(child, [...path, i]));
              }
            }
            visit(svg, []);
            for (const group of groups.values()) {
              if (group.length > 1) group.forEach((hit, i) => {
                hit.memberIndex = i;
                hit.memberCount = group.length;
              });
            }
            if (timeline) return {hits, three:three?.read(tokenOf)};
            return { time: currentTime, rootAttributes: rootAttributes(svg, attr), viewBox:getViewBox(svg), viewport:viewportBox(), hits };
          };

          // Ask WebKit which selectors match. Only declaration presence and priority
          // are needed to choose an inline override instead of a presentation attribute.
          let frameRules = [];
          function collectRules(container, html) {
            try {
              if (container.disabled || (container.media?.mediaText && !matchMedia(container.media.mediaText).matches)) return;
              for (const rule of container.cssRules || []) {
                if (rule instanceof CSSStyleRule) {
                  if (rule.selectorText.includes(hiddenAttr)) continue;
                  const names = html ? htmlStyles.filter(name => rule.style.getPropertyValue(name)) :
                    Array.from(rule.style).filter(name =>
                      paints.has(name) || lengths.has(name) || ['transform','translate','rotate','scale','d','isolation'].includes(name));
                  if (names.length) frameRules.push({rule, names});
                } else if (rule instanceof CSSImportRule) {
                  if (rule.styleSheet) collectRules(rule.styleSheet, html);
                } else if (rule.cssRules && (!rule.conditionText || !(rule instanceof CSSSupportsRule) ||
                           CSS.supports(rule.conditionText))) collectRules(rule, html);
              }
            } catch {} // Cross-origin style sheets can still contribute to getComputedStyle.
          }
          function matchedStyles(el) {
            const out = {};
            for (const {rule, names} of frameRules) {
              let matches = false;
              try { matches = el.matches(rule.selectorText); } catch {}
              if (!matches) continue;
              for (const name of names) {
                if (out[name] !== 'important') out[name] = rule.style.getPropertyPriority(name) || 'normal';
              }
            }
            return out;
          }

          function readStyles(el, computed) {
            const style = {};
            for (const name of isHTML(el) ? htmlStyles : [...paints, 'transform','transform-origin','transform-box','translate','rotate','scale',
                                'display','pointer-events','isolation','mask-image','filter','clip-path']) {
              const value = computed.getPropertyValue(name);
              if (value) style[name] = value;
            }
            if (isHTML(el)) return style;
            for (const name of lengths) {
              if (!(name in el)) continue;
              const value = computed.getPropertyValue(name);
              if (value && value !== 'auto') style[name] = value;
            }
            if (el.localName.toLowerCase() === 'path') {
              const d = computed.getPropertyValue('d');
              if (d && d !== 'none') style.d = d;
            }
            return style;
          }

          function animationSnapshot(animation) {
            const finite = value => Number.isFinite(value) ? value : null;
            const effect = animation.effect;
            const timing = effect?.getComputedTiming?.();
            const computedTiming = timing ? {
              delay: finite(timing.delay), endDelay: finite(timing.endDelay), duration: finite(timing.duration),
              iterations: finite(timing.iterations), infiniteIterations: timing.iterations === Infinity,
              iterationStart: finite(timing.iterationStart), direction: timing.direction, fill: timing.fill,
              easing: timing.easing, endTime: finite(timing.endTime), activeDuration: finite(timing.activeDuration),
              localTime: finite(timing.localTime), progress: finite(timing.progress),
              currentIteration: finite(timing.currentIteration)
            } : null;
            const keyframes = (effect?.getKeyframes?.() || []).map(frame => {
              const {offset, computedOffset, easing, composite, ...values} = frame;
              const properties = Object.fromEntries(Object.entries(values)
                .filter(([, v]) => typeof v === 'string' || Number.isFinite(v)).map(([k,v]) => [k,String(v)]));
              return {offset:finite(offset), computedOffset:finite(computedOffset), easing, composite, properties};
            });
            return {
              kind: animation.constructor.name, id: animation.id, composite: effect?.composite,
              name: animation.animationName || animation.transitionProperty || null,
              playState: animation.playState, currentTime: finite(animation.currentTime),
              startTime: finite(animation.startTime), playbackRate: finite(animation.playbackRate),
              computedTiming, keyframes
            };
          }

          function readBlend(el, computed) {
            if (el.localName === 'g' && computed.mixBlendMode === 'normal' && computed.isolation === 'auto') return 'passThrough';
            return computed.mixBlendMode || null;
          }
          function applyBlend(el, mode) {
            el.style.setProperty('mix-blend-mode', mode === 'passThrough' ? 'normal' : mode, 'important');
            if (el.localName === 'g') el.style.setProperty('isolation', mode === 'passThrough' ? 'auto' : 'isolate', 'important');
          }

          function applyLiveOverrides() {
            const svg = stageRoot();
            if (!svg) return;
            const rootInv = stageInverse(svg);
            for (const [token, ov] of liveOverrides) {
              const el = resolveNode(token);
              if (!el) { liveOverrides.delete(token); continue; }
              const base = ov.base || '';
              const parentMat = ov.css?.parentMatrix ?? svgMatrixInViewBox(el.parentElement, rootInv);
              const parentInv = invertMatrix2D(parentMat);
              let ldx = ov.dx || 0;
              let ldy = ov.dy || 0;
              let lpx = ov.pivotX ?? 0;
              let lpy = ov.pivotY ?? 0;
              if (parentInv) {
                ldx = parentInv[0] * (ov.dx || 0) + parentInv[2] * (ov.dy || 0);
                ldy = parentInv[1] * (ov.dx || 0) + parentInv[3] * (ov.dy || 0);
                lpx = parentInv[0] * (ov.pivotX ?? 0) + parentInv[2] * (ov.pivotY ?? 0) + parentInv[4];
                lpy = parentInv[1] * (ov.pivotX ?? 0) + parentInv[3] * (ov.pivotY ?? 0) + parentInv[5];
              }
              if (ov.css) {
                const {originX, originY, transform} = ov.css;
                const dx = lpx - originX, dy = lpy - originY;
                const matrix = new DOMMatrix().translate(ldx, ldy).translate(dx, dy)
                  .rotate(ov.rotation || 0).scale(ov.scaleX ?? 1, ov.scaleY ?? 1).translate(-dx, -dy);
                el.style.setProperty('transform', matrix + (transform === 'none' ? '' : ' ' + transform), 'important');
                ov.css.applied = el.getAttribute('style');
                recordWrites(el,'style');
                continue;
              }
              const parts = [];
              if (ldx || ldy) parts.push(`translate(${ldx.toFixed(2)} ${ldy.toFixed(2)})`);
              if ((ov.scaleX && ov.scaleX !== 1) || (ov.scaleY && ov.scaleY !== 1) || ov.rotation) {
                parts.push(`translate(${lpx.toFixed(2)} ${lpy.toFixed(2)})`);
                if (ov.rotation) parts.push(`rotate(${ov.rotation.toFixed(3)})`);
                if (ov.scaleX !== 1 || ov.scaleY !== 1) parts.push(`scale(${ov.scaleX.toFixed(4)} ${ov.scaleY.toFixed(4)})`);
                parts.push(`translate(${(-lpx).toFixed(2)} ${(-lpy).toFixed(2)})`);
              }
              el.setAttribute('transform', (parts.join(' ') + ' ' + base).trim());
              recordWrites(el,'transform');
            }
            for (const [token, comp] of compositingOverrides) {
              const el = resolveNode(token);
              if (!el) { compositingOverrides.delete(token); continue; }
              if (typeof comp.opacity === 'number') el.style.setProperty('opacity', String(comp.opacity), 'important');
              if (comp.blendMode && comp.blendMode !== readBlend(el, getComputedStyle(el))) applyBlend(el, comp.blendMode);
              if (comp.maskRef !== undefined) {
                if (comp.maskRef) el.setAttribute('mask', `url(#${comp.maskRef})`);
                else el.removeAttribute('mask');
              }
              if (comp.clipPathRef !== undefined) {
                if (comp.clipPathRef) el.setAttribute('clip-path', `url(#${comp.clipPathRef})`);
                else el.removeAttribute('clip-path');
              }
              recordWrites(el,'style','mask','clip-path');
            }
          }

          function smilTargets() {
            const result = new Map();
            const seconds = read => {
              try { const n = read(); return Number.isFinite(n) ? n : null; }
              catch { return null; } // Event clocks have no start before the event.
            };
            for (const a of document.querySelectorAll('animate,animateTransform,animateMotion,set')) {
              if (a.namespaceURI !== 'http://www.w3.org/2000/svg') continue;
              const ref = a.getAttribute('href') || a.getAttribute('xlink:href');
              const target = a.targetElement || (ref ? ref[0] === '#' && document.getElementById(ref.slice(1)) : a.parentElement);
              if (!target) continue;
              if (!result.has(target)) result.set(target, []);
              result.get(target).push({
                tag:a.localName.toLowerCase(), attributes:Object.fromEntries([...a.attributes].map(attr=>[attr.name,attr.value])),
                time:seconds(()=>a.getCurrentTime()), start:seconds(()=>a.getStartTime()), duration:seconds(()=>a.getSimpleDuration())
              });
            }
            return result;
          }

          function extractLayerNode(el, svg, rootInv, smil) {
            if (!el || pathPreview?.proxy === el) return null;
            const tag = el.tagName ? el.tagName.toLowerCase() : '';
            if (skipLayer(el)) return null;
            const motifId = el.getAttribute('data-motif-id');
            const dataLayer = el.getAttribute('data-layer');
            const dataGroup = el.getAttribute('data-group');
            const dataLabel = isHTML(el) ? el.getAttribute('data-label') || el.getAttribute('aria-label')
                                         : el.getAttribute('aria-label') || el.getAttribute('data-label');
            const dataChar = el.getAttribute('data-character');
            const dataCam = el.getAttribute('data-camera');
            const dataMotionId = el.getAttribute('data-motion-id');
            const dataTrack = el.getAttribute('data-track');
            const domId = el.id || null;
            const textContent = layerText(el);

            const computed = getComputedStyle(el);
            const rawOpacity = computed.opacity;
            const parsedOpacity = rawOpacity !== null && rawOpacity !== '' ? parseFloat(rawOpacity) : null;
            const blendMode = readBlend(el, computed);
            const maskRef = parseUrlRef(el.getAttribute('mask') || el.style?.mask);
            const clipPathRef = parseUrlRef(el.getAttribute('clip-path') || el.style?.clipPath);
            const patternRef = parseUrlRef(el.getAttribute('fill') || el.style?.fill);
            const patternIds = patternRef && document.getElementById(patternRef)?.localName?.toLowerCase() === 'pattern' ? [patternRef] : [];
            const renderedVisible = isElementRenderedVisible(el);

            let rect = null;
            try { rect = stageBounds(el, rootInv); } catch {}

            const children = [];
            if (isHTML(el) || containers.has(tag)) {
              for (const child of el.children) {
                const item = extractLayerNode(child, svg, rootInv, smil);
                if (item) children.push(item);
              }
            }
            const label = dataLabel || motifId || dataMotionId || dataLayer || dataGroup || domId || dataChar || textContent || tag;
            const geometry = isHTML(el) ? htmlGeometry(el, computed) : null;
            const runtimeToken = tokenOf(el);
            inspected.set(runtimeToken, el);
            return {
              runtimeToken,
              domId,
              tag,
              namespaceURI: el.namespaceURI,
              label,
              parentDomId: el.parentElement?.id || null,
              motifId,
              dataLayer,
              dataGroup,
              dataCharacter: dataChar,
              dataCamera: dataCam,
              dataMotionId,
              dataTrack,
              textContent,
              patternIds,
              rect,
              children,
              opacity: Number.isFinite(parsedOpacity) ? parsedOpacity : null,
              blendMode,
              maskRef,
              clipPathRef,
              isCameraWrapper: Boolean(dataCam),
              elementPath: elementPathOf(el, svg),
              svgWorldMatrix: isHTML(el) ? geometry?.world ?? null : svgMatrixInViewBox(el, rootInv),
              svgParentMatrix: isHTML(el) ? geometry?.parent ?? null : svgMatrixInViewBox(el.parentElement, rootInv),
              svgAttrs: layerAttributes(el),
              computedStyles: readStyles(el, computed),
              matchedStyles: matchedStyles(el),
              runtimeAnimations: (el.getAnimations?.() || []).map(animationSnapshot),
              runtimeSMIL: smil.get(el) || [],
              renderedVisible
            };
          }

          // Used only inside the candidate document. Compare rendered values before accepting
          // a source patch, including attributes that script or a CSS rule can override.
          window.__motifCheckValues = (token, values) => {
            const el = resolveNode(token);
            if (!el) return '目标已失效';
            const style = getComputedStyle(el);
            const numbers = text => text.split(/[\\s,]+/).filter(Boolean).map(s => Number(s.replace(/px$/i,'')));
            const same = (a,b) => a.length > 0 && a.length === b.length &&
              a.every((n,i) => Number.isFinite(n) && Math.abs(n-b[i]) < 0.0001 + 0.00001*Math.abs(n));
            const color = text => {
              if (!CSS.supports('color', text)) return null;
              const ctx = document.createElement('canvas').getContext('2d');
              ctx.fillStyle = text;
              return ctx.fillStyle;
            };
            const normalize = text => text.trim().replace(/url\\(["']?[^#)]*#/g, 'url(#')
              .replace(/['"]\\)/g, ')').replace(/["']/g,'').replace(/\\s*,\\s*/g,',');
            for (const [key, expected] of Object.entries(values)) {
              const attr = el.getAttribute(key);
              let actual = style.getPropertyValue(key)?.trim() || attr || '';
              if (key === 'd') {
                const match = actual.match(/^path\\(["'](.+)["']\\)$/);
                if (match) actual = match[1];
                const pathTokens = path => path.match(/[a-z]|[-+]?(?:\\d+\\.?\\d*|\\.\\d+)(?:e[-+]?\\d+)?/ig) ?? [];
                const a = pathTokens(actual), b = pathTokens(expected);
                if (a.length && a.length === b.length && a.every((v,i) => v === b[i] ||
                    (v.toLowerCase() === 'z' && b[i].toLowerCase() === 'z') || same([Number(v)],[Number(b[i])]))) continue;
                if (actual === 'none' && !CSS.supports('d','path("M0 0")')) actual = attr || '';
              }
              if (normalize(actual) === normalize(expected) || same(numbers(actual),numbers(expected))) continue;
              if (['fill','stroke','color','background-color'].includes(key) && color(expected) && color(expected) === color(actual)) continue;
              if (key === 'transform') {
                try {
                  let m;
                  if (isHTML(el)) m = new DOMMatrix(expected === 'none' ? undefined : expected);
                  else {
                    const g = document.createElementNS(el.namespaceURI, 'g');
                    g.setAttribute('transform',expected);
                    m = g.transform.baseVal.consolidate()?.matrix ?? new DOMMatrix(expected);
                  }
                  const n = new DOMMatrix(actual === 'none' ? undefined : actual);
                  if (m.is2D !== false && n.is2D && same([m.a,m.b,m.c,m.d,m.e,m.f],[n.a,n.b,n.c,n.d,n.e,n.f])) continue;
                } catch {}
              }
              // A relative authored unit can resolve to a different number of pixels.
              if (attr === expected && /^[-+0-9.]+(?:em|rem|ex|ch|pt|pc|cm|mm|in|vw|vh)$/i.test(attr)) continue;
              return key + ' 期望 ' + expected.slice(0,80) + '，实际 ' + actual.slice(0,80);
            }
            return '';
          };

          window.__motifReadLayerStyle = token => {
            const svg = stageRoot();
            if (!svg) return null;
            const el = resolveNode(token);
            if (!el) return null;
            return {attrs: layerAttributes(el) || {}, computed: readStyles(el, getComputedStyle(el))};
          };

          function restoreAttribute(el, key, value) {
            // Materialize pending CSSOM writes before removal. Otherwise WebKit can
            // serialize an empty style attribute after cancelling a temporary edit.
            if (key === 'style' && value == null && el.getAttribute(key) == null) return;
            if (value == null) el.removeAttribute(key);
            else el.setAttribute(key, value);
          }

          // Undo against the original node objects, including native documents that do not
          // rebuild on seek. A structural preview invalidates all source evidence for this frame.
          const structureUndo = [];
          const previewBases = new Map();
          function rememberAttribute(el, key) {
            if (!previewBases.has(el)) previewBases.set(el, new Map());
            const attributes = previewBases.get(el);
            if (!attributes.has(key)) attributes.set(key, el.getAttribute(key));
          }

          const svgNS = 'http://www.w3.org/2000/svg';
          const passiveTags = new Set(['g','rect','path','circle','ellipse','line','polyline','polygon','text','tspan','title','desc']);
          const copyTags = new Set(['use','defs','lineargradient','radialgradient','stop','clippath','mask','marker','pattern',
            'symbol','animate','animatetransform','animatemotion','set','mpath']);
          const localPaint = /url\\(\\s*(["']?)#([^\\s)"']+)\\1\\s*\\)/gi;
          const inherited = new Set(['fill','fill-opacity','fill-rule','stroke','stroke-width','stroke-opacity','stroke-linecap',
            'stroke-linejoin','stroke-miterlimit','stroke-dasharray','stroke-dashoffset','color','visibility','pointer-events',
            'paint-order','clip-rule','font-size','font-family','font-style','font-weight','text-anchor']);
          const subtree = el => [el, ...el.querySelectorAll('*')];

          function passiveTree(root, copying) {
            return subtree(root).every(el => {
              const tag = el.localName.toLowerCase();
              if (el.namespaceURI !== svgNS || !(passiveTags.has(tag) || (copying && copyTags.has(tag)))) return false;
              if (/^(?:animate|set)/.test(tag) && /^(?:on|href|xlink:href|style|id)/i.test(el.getAttribute('attributeName'))) return false;
              return [...el.attributes].every(a => {
                if (/^on/i.test(a.localName) || a.name === 'xml:base') return false;
                if (a.name.startsWith('data-')) return true;
                if (a.localName === 'href' || a.name === 'xlink:href') return copying && /^\\s*#[^\\s#]+\\s*$/.test(a.value);
                return !/javascript:|@import|url\\s*\\(/i.test(a.value.replace(localPaint, ''));
              });
            });
          }

          function remapReference(name, raw, ids) {
            const map = id => ids.get(id) ?? id;
            if (/^aria-(?:labelledby|describedby|controls|owns|flowto|activedescendant|details|errormessage)$/.test(name))
              return raw.replace(/\\S+/g, map);
            if (name === 'begin' || name === 'end')
              return raw.replace(/(^|;)(\\s*)([^;\\s]+)(?=\\.[a-zA-Z])/g, (_, sep, gap, id) => sep + gap + map(id));
            if (name === 'href' || name === 'xlink:href')
              return raw.replace(/^(\\s*)#([^\\s]+)(\\s*)$/, (_, left, id, right) => left + '#' + map(id) + right);
            if (!/^(?:style|fill|stroke|filter|mask|clip-path|cursor|marker(?:-start|-mid|-end)?)$/.test(name)) return raw;
            return raw.replace(localPaint, (url, quote, id) => url.replace('#' + id, () => '#' + map(id)));
          }

          function duplicateForPreview(nodes, move, undo) {
            // Allocate all IDs before resolving references, including forward links across selected roots.
            const ids = new Map(), used = new Set();
            const copies = nodes.map(node => node.cloneNode(true));
            const elements = copies.flatMap(subtree);
            for (const el of elements) {
              el.removeAttribute(hiddenAttr);
              if (!el.hasAttribute('id')) continue;
              const id = el.id;
              if (!id || /\\s/.test(id) || ids.has(id)) throw Error('无法唯一重定向空白或重复的 ID');
              let fresh = id + '-copy', suffix = 1;
              while (used.has(fresh) || document.getElementById(fresh)) fresh = id + '-copy-' + (++suffix);
              used.add(fresh);
              ids.set(id, fresh);
              el.id = fresh;
            }
            for (const el of elements) for (const attr of el.attributes) {
              const value = remapReference(attr.name, attr.value, ids);
              if ((attr.localName === 'href' || attr.name === 'xlink:href') &&
                  /^(?:animate|set)/i.test(el.localName) && value === attr.value)
                throw Error('副本中的动画会作用于未选中的原始节点');
              if (value !== attr.value) attr.value = value;
            }
            const originals = nodes.flatMap(subtree);
            const check = captureAppearance(originals, undo);
            nodes.forEach((node, i) => move(copies[i], node.parentNode, node.nextSibling));
            check(elements, ids);
            check(originals); // Sibling selectors may also change the original.
          }

          function captureAppearance(originals, undo) {
            const snapshot = el => {
              const values = readStyles(el, getComputedStyle(el));
              delete values.transform; // An ungrouped child's local transform changes, its world matrix must not.
              const matrix = el.getCTM?.();
              return {values, matrix:matrix && [matrix.a,matrix.b,matrix.c,matrix.d,matrix.e,matrix.f]};
            };
            const before = originals.map(snapshot);
            const clocks = originals.map(el => el.getAnimations().map(a => ({
              name:a.animationName, time:a.currentTime, paused:a.playState === 'paused'
            })));
            function restoreTime(el, i, rollback = false) {
              const effects = el.getAnimations();
              if (!rollback && effects.length !== clocks[i].length) throw Error('无法保持目标的运行时动画');
              effects.forEach((effect, j) => {
                const clock = clocks[i][j];
                if (!clock || effect.animationName !== clock.name || !Number.isFinite(clock.time)) {
                  if (rollback) return;
                  throw Error('无法确认动画的当前时刻');
                }
                if (clock.paused) effect.pause();
                effect.currentTime = clock.time;
              });
            }
            // Reparenting can restart a CSS animation. Restore its playhead *after*
            // the original ancestry and author attributes have been put back.
            if (clocks.some(list => list.length))
              undo.push(() => originals.forEach((el, i) => restoreTime(el, i, true)));
            return (targets, ids) => {
              targets.forEach((el, i) => {
                restoreTime(el, i);
                const after = snapshot(el), prior = before[i];
                const expected = {...prior.values};
                if (ids) for (const name of Object.keys(expected)) expected[name] = remapReference(name, expected[name], ids);
                if (JSON.stringify(after.values) !== JSON.stringify(expected) || !!prior.matrix !== !!after.matrix ||
                    prior.matrix?.some((v, j) => Math.abs(v - after.matrix[j]) > 1e-5 * Math.max(1, Math.abs(v))))
                  throw Error('结构变化会改变图形的计算样式或坐标');
              });
            };
          }

          function ungroupForPreview(group, move, undo) {
            const style = getComputedStyle(group);
            if (Number(style.opacity) !== 1 || style.filter !== 'none' || style.clipPath !== 'none' ||
                style.maskImage !== 'none' || style.mixBlendMode !== 'normal' || style.isolation !== 'auto' ||
                style.display === 'none' || group.getAnimations().length)
              throw Error('组级合成、隐藏或动画无法等价分配给各子图层');
            if (group.id) {
              const refs = new Map([[group.id, '']]);
              for (const el of document.querySelectorAll('*')) {
                if ([...el.attributes].some(a => a.value !== remapReference(a.name, a.value, refs)))
                  throw Error('其他节点仍在引用此组');
              }
            }
            const values = new Map();
            for (const {name, value} of group.attributes) {
              if (inherited.has(name)) values.set(name, value);
              else if (!['id','style','aria-label','transform'].includes(name) && !name.startsWith('data-') &&
                       !(name === 'opacity' && Number(value) === 1)) throw Error('无法将组属性 ' + name + ' 等价下放');
            }
            for (const name of group.style) {
              if (name === 'opacity' && Number(group.style.opacity) === 1) continue;
              if (!inherited.has(name) || group.style.getPropertyPriority(name))
                throw Error('无法将组样式 ' + name + ' 等价下放');
              values.set(name, group.style.getPropertyValue(name));
            }
            const children = [...group.children];
            if (!children.length || children.some(child => !child.transform)) throw Error('组内含有无法独立绘制的元素');
            const elements = children.flatMap(subtree);
            const check = captureAppearance(elements, undo);
            const transform = group.getAttribute('transform');
            for (const child of [...group.childNodes]) {
              if (child.nodeType === Node.ELEMENT_NODE) {
                if (transform) {
                  const base = child.getAttribute('transform');
                  child.setAttribute('transform', (transform + ' ' + (base || '')).trim());
                  undo.push(() => restoreAttribute(child, 'transform', base));
                }
                for (const [name, value] of values) {
                  if (child.hasAttribute(name) || child.style.getPropertyValue(name)) continue;
                  child.setAttribute(name, value);
                  undo.push(() => child.removeAttribute(name));
                }
              }
              move(child, group.parentNode, group);
            }
            move(group, null);
            check(elements);
          }

          window.__motifPreviewStructure = command => {
            const {action, tokens, direction, parentToken, targetIndex, label} = command || {};
            const reject = reason => ({ok:false, reason});
            if (!Array.isArray(tokens) || !tokens.length || new Set(tokens).size !== tokens.length)
              return reject('请指定不重复的图层');
            const nodes = tokens.map(resolveNode);
            if (nodes.some(el => !el || (el.namespaceURI !== svgNS && !(action === 'rename' && isHTML(el))) ||
                nodes.some(other => el !== other && el.contains(other)))) return reject('目标已变化或选区包含父子节点');
            const first = nodes[0];
            const parent = first.parentNode;
            const undo = [];
            function move(node, destination, before = null) {
              const former = node.parentNode;
              const next = node.nextSibling;
              if (destination) destination.insertBefore(node, before);
              else node.remove();
              undo.push(() => {
                if (node.parentNode !== destination) return;
                if (!former) node.remove();
                else former.insertBefore(node, next?.parentNode === former ? next : null);
              });
            }
            if (action !== 'rename' && !nodes.every(el => passiveTree(el, action === 'duplicate')))
              return reject('选区包含活动内容、外部资源或无法安全移动的节点');
            try {
              switch (action) {
                case 'rename': {
                  if (nodes.length !== 1 || !label?.trim()) return reject('请指定一个图层和非空名称');
                  const name = isHTML(first) ? 'data-label' : 'aria-label';
                  const prior = first.getAttribute(name);
                  first.setAttribute(name, label.trim());
                  undo.push(() => restoreAttribute(first, name, prior));
                  break;
                }
                case 'delete':
                  for (const node of nodes) move(node, null);
                  break;
                case 'duplicate':
                  duplicateForPreview(nodes, move, undo);
                  break;
                case 'group': {
                  if (nodes.some(node => node.parentNode !== parent)) return reject('只能合并同一父节点下的图层');
                  const ordered = [...parent.children].filter(child => nodes.includes(child));
                  const group = document.createElementNS(svgNS, 'g');
                  if (label?.trim()) group.setAttribute('aria-label', label.trim());
                  move(group, parent, ordered[0]);
                  for (const node of ordered) move(node, group);
                  break;
                }
                case 'ungroup': {
                  if (nodes.length !== 1 || first.localName !== 'g') return reject('请选择一个 SVG 组');
                  ungroupForPreview(first, move, undo);
                  break;
                }
                case 'reorder': {
                  if (nodes.length !== 1) return reject('请选择一个图层调整顺序');
                  const dest = parentToken == null ? parent : resolveNode(parentToken);
                  if (!dest || !['svg','g'].includes(dest.localName) || first.contains(dest)) return reject('目标容器无效');
                  const list = [...dest.children].filter(el => !NON_RENDER_TAGS.has(el.localName.toLowerCase()));
                  const index = list.indexOf(first);
                  const peers = list.filter(el => el !== first);
                  const next = targetIndex ?? (parent !== dest ? peers.length :
                    direction === 'up' ? index + 1 : direction === 'down' ? index - 1 : null);
                  if (!Number.isSafeInteger(next) || next < 0 || next > peers.length || index === next)
                    return reject('该位置不可用或顺序未变化');
                  move(first, dest, peers[next] || null);
                  break;
                }
                default: return reject('不支持的结构操作');
              }
            } catch (error) {
              for (const revert of undo.reverse()) revert();
              return reject(error.message || '当前节点无法安全预览结构变化');
            }
            structureUndo.push(...undo);
            return {ok:true};
          };

          function planPreviewValue(el, key, value) {
            if (typeof value !== 'string' || !value.trim()) return false;
            const v = value.trim();
            if (key === 'mix-blend-mode' && v === 'passThrough' && el.localName === 'g') return {key, inline: v};
            let inline;
            if (['opacity','fill-opacity','stroke-opacity'].includes(key) && !(Number(v) >= 0 && Number(v) <= 1)) return false;
            if (isHTML(el)) {
              if (!htmlEditable.has(key) || /[;{}\\\\]|@import|javascript:|(?:url|var)\\s*\\(/i.test(v)) return false;
              const style = getComputedStyle(el);
              if (['left','top'].includes(key) && style.position === 'static') return false;
              if (['width','height'].includes(key) && unboxedInline(el, style)) return false;
              inline = htmlLengths.has(key) && Number.isFinite(Number(v)) ? Number(v) + 'px' : v;
              if (!CSS.supports(key, inline)) return false;
              if (key === 'transform') {
                try {
                  if (!htmlGeometry(el, style) || !new DOMMatrix(v === 'none' ? undefined : v).is2D) return false;
                } catch { return false; }
              }
              return {key, inline};
            }
            if (paints.has(key)) {
              if (!CSS.supports(key, v) || /[;{}\\\\]|@import|javascript:|var\\s*\\(/i.test(v)) return false;
              if (v.includes('(') && !/^(?:url\\(#[\\w:.-]+\\)|(?:rgba?|hsla?)\\([\\d.,% +\\/-]+\\))$/i.test(v)) return false;
              inline = v;
            } else if (lengths.has(key)) {
              if (!(key in el)) return false;
              try {
                const length = stageRoot().createSVGLength();
                length.valueAsString = v;
                if (['width','height','r','rx','ry'].includes(key) && length.valueInSpecifiedUnits < 0) return false;
                if (el.style.getPropertyValue(key) || matchedStyles(el)[key]) {
                  const css = length.unitType === 1 ? length.valueInSpecifiedUnits + 'px' : v;
                  if (!CSS.supports(key, css)) return false;
                  inline = css;
                }
              } catch { return false; }
            } else if (key === 'd') {
              if (el.localName !== 'path' || !CSS.supports('clip-path', 'path("' + v + '")')) return false;
            } else if (key === 'points' || key === 'transform') {
              const check = document.createElementNS(svgNS, el.localName);
              check.setAttribute(key, v);
              if (key === 'points' ? !check.points?.numberOfItems : !check.transform?.baseVal.numberOfItems) return false;
            } else return false;
            return {key, value: v, inline};
          }

          window.__motifPreviewProperties = (token, values) => {
            const el = resolveNode(token);
            if (!el || (!isHTML(el) && el.namespaceURI !== svgNS) || !values || typeof values !== 'object') return false;
            // A composite edit must validate every value before touching the live node.
            const plan = Object.entries(values).map(([key, value]) => planPreviewValue(el, key, value));
            if (!plan.length || !plan.every(Boolean)) return false;
            for (const {key, value, inline} of plan) {
              if (key === 'mix-blend-mode') {
                rememberAttribute(el, 'style');
                applyBlend(el, inline);
                recordWrites(el,'style');
                continue;
              }
              if (inline != null) {
                rememberAttribute(el, 'style');
                el.style.setProperty(key, inline, 'important');
                recordWrites(el,'style');
              }
              if (!isHTML(el)) {
                rememberAttribute(el, key);
                el.setAttribute(key, value);
                recordWrites(el,key);
              }
            }
            return true;
          };

          window.__motifLiveTransform = (token, delta) => {
            const el = resolveNode(token);
            if (!el) return false;
            const prior = liveOverrides.get(token);
            if (!delta) {
              if (prior?.css) {
                const {inline, priority, original, applied} = prior.css;
                if (el.getAttribute('style') === applied) restoreAttribute(el, 'style', original);
                else if (inline) el.style.setProperty('transform', inline, priority);
                else el.style.removeProperty('transform');
              } else if (prior) restoreAttribute(el, 'transform', prior.base);
              liveOverrides.delete(token);
            } else {
              const html = isHTML(el);
              if (!html) {
                const parent = el.parentElement?.getScreenCTM?.();
                if (!parent || !Number.isFinite(parent.inverse().a)) return false;
              }
              let css = prior?.css;
              if (!prior && (html || el.style.transform || matchedStyles(el).transform || el.getAnimations?.().some(a =>
                  a.effect?.getKeyframes?.().some(frame => Object.hasOwn(frame, 'transform'))))) {
                const style = getComputedStyle(el);
                const [x, y] = style.transformOrigin.split(' ').map(parseFloat);
                const geometry = html ? htmlGeometry(el, style) : null;
                if (html && !geometry) return false;
                const box = html ? {x:0,y:0} : style.transformBox === 'fill-box' ? el.getBBox() : getViewBox(stageRoot());
                css = {transform:style.transform, originX:x + box.x, originY:y + box.y,
                  parentMatrix:geometry?.parent,
                  original:el.getAttribute('style'), inline:el.style.transform, priority:el.style.getPropertyPriority('transform')};
                if (![css.originX, css.originY].every(Number.isFinite)) return false;
              }
              rememberAttribute(el, css ? 'style' : 'transform');
              liveOverrides.set(token, { ...delta, css, base: prior ? prior.base : el.getAttribute('transform') });
              applyLiveOverrides();
            }
            return true;
          };

          window.__motifApplyVisibilityPlan = plan => {
            applyVisibilityRules(stageRoot(), plan);
            return true;
          };

          window.__motifPreviewCompositing = (token, comp) => {
            const el = resolveNode(token);
            if (!el) return false;
            if (isHTML(el) && (comp?.maskRef != null || comp?.clipPathRef != null ||
                (comp?.opacity != null && !(comp.opacity >= 0 && comp.opacity <= 1)))) return false;
            const prior = compositingOverrides.get(token);
            if (!comp) {
              if (prior) {
                for (const [key, value] of prior.base) restoreAttribute(el, key, value);
                compositingOverrides.delete(token);
              }
            } else {
              const base = prior?.base || ['style', 'mask', 'clip-path'].map(key => [key, el.getAttribute(key)]);
              for (const [key] of base) rememberAttribute(el, key);
              compositingOverrides.set(token, { ...comp, base });
              applyLiveOverrides();
            }
            return true;
          };

          window.__motifInspectDefs = () => {
            const svg = stageRoot();
            if (!svg) return { masks: [], clipPaths: [], gradients: [], patterns: [], filters: [] };
            const allDefs = [...svg.querySelectorAll('defs *[id]')];
            return {
              masks: allDefs.filter(e => e.localName.toLowerCase() === 'mask').map(e => e.id),
              clipPaths: allDefs.filter(e => e.localName.toLowerCase() === 'clippath').map(e => e.id),
              gradients: allDefs.filter(e => ['lineargradient', 'radialgradient'].includes(e.localName.toLowerCase())).map(e => e.id),
              patterns: allDefs.filter(e => e.localName.toLowerCase() === 'pattern').map(e => e.id),
              filters: allDefs.filter(e => e.localName.toLowerCase() === 'filter').map(e => e.id)
            };
          };

          window.__motifInspectViewBox = () => {
            return getViewBox(stageRoot());
          };

          window.__motifInspectLayers = () => {
            inspected.clear();
            frameRules = [];
            const svg = stageRoot();
            if (!svg) return [];
            inspected.set(tokenOf(svg), svg);
            for (const sheet of [...document.styleSheets, ...(document.adoptedStyleSheets || [])]) collectRules(sheet, isHTML(svg));
            const rootInv = stageInverse(svg);
            const smil = smilTargets();
            const out = [];
            for (const child of svg.children) {
              const node = extractLayerNode(child, svg, rootInv, smil);
              if (node) out.push(node);
            }
            return out;
          };

          // Preserve a page-local observation. A token/path only proves the target still
          // exists. References, definitions, siblings or effects can change independently.
          // Keep the (possibly large) witness in WebKit and return a serial to the app.
          let lastObservation, observed = 0;
          const previewWrites = new Map();
          function recordWrites(el, ...keys) {
            if (!previewWrites.has(el)) previewWrites.set(el, new Map());
            for (const key of keys) previewWrites.get(el).set(key, el.getAttribute(key));
          }
          function observationVersion() {
            const witness = [];
            for (const el of document.querySelectorAll('*')) {
              if (el === pathPreview?.proxy || el.id === '__motif_view_aids__') continue;
              const attributes = new Map();
              for (const attr of el.attributes)
                if (attr.name !== hiddenAttr) attributes.set(attr.name, attr.value);
              // Ignore exactly the values written by a reversible editor preview.
              // Author mutations to the same attribute are still observable.
              for (const [key, value] of previewWrites.get(el) || []) {
                if (el.getAttribute(key) !== value) continue;
                const base = previewBases.get(el)?.get(key);
                if (base == null) attributes.delete(key); else attributes.set(key,base);
              }
              if (pathPreview?.target === el && pathPreview.proxy && el.getAttribute('style') === pathPreview.applied) {
                if (pathPreview.base == null) attributes.delete('style'); else attributes.set('style',pathPreview.base);
              }
              const text = Array.from(el.childNodes).filter(n => n.nodeType === 3 || n.nodeType === 4).map(n => n.data);
              witness.push([tokenOf(el),el.parentElement && tokenOf(el.parentElement),el.localName,
                Array.from(attributes).sort(([a],[b]) => a < b ? -1 : a > b ? 1 : 0),text,
                el.animationsPaused?.() ? el.getCurrentTime() : null]);
            }
            for (const sheet of [...document.styleSheets, ...(document.adoptedStyleSheets || [])]) {
              if (sheet.ownerNode?.id === '__motif_view_aids__') continue;
              try { witness.push([sheet.disabled, Array.from(sheet.cssRules, rule => rule.cssText)]); }
              catch { witness.push([sheet.disabled, sheet.href]); }
            }
            for (const a of document.getAnimations?.() || []) {
              const effect = a.effect;
              if (!effect?.target || effect.target === pathPreview?.proxy) continue;
              witness.push([tokenOf(effect.target), a.id, a.animationName, a.playState, a.playbackRate,
                a.playState === 'paused' ? a.currentTime : null, effect.getTiming(), effect.getKeyframes?.()]);
            }
            if (three) witness.push(three.read(tokenOf));
            const next = JSON.stringify(witness);
            if (lastObservation !== next) { observed++; lastObservation = next; }
            return observed;
          }

          // A <use> shadow tree is not a list of DOM layers. Follow live
          // fragment references, including consumers hidden inside a symbol.
          function useConsumers() {
            const edges = new Map();
            for (const owner of document.getElementsByTagNameNS(svgNS, 'use')) {
              const raw = owner.href?.animVal || owner.getAttribute('href') || owner.getAttribute('xlink:href');
              if (!raw) continue;
              let source;
              try {
                const url = new URL(raw, document.baseURI);
                if (url.href.split('#')[0] !== document.URL.split('#')[0]) continue;
                source = document.getElementById(decodeURIComponent(url.hash.slice(1)));
              } catch { continue; }
              if (!source) continue;
              if (!edges.has(source)) edges.set(source, []);
              edges.get(source).push(owner);
            }
            return el => {
              const uses = [];
              if (!edges.size || el.namespaceURI !== svgNS) return uses;
              const pending = [el], visited = new Set();
              while (pending.length) {
                const item = pending.pop();
                if (!item || visited.has(item)) continue;
                visited.add(item);
                pending.push(item.parentElement);
                for (const owner of edges.get(item) || []) {
                  uses.push({fragment: item.id, owner: owner.id});
                  pending.push(owner);
                }
              }
              return uses;
            };
          }

          function declarations() {
            const consumers = useConsumers();
            return Object.fromEntries(Array.from(inspected, ([token, el]) => [token, {
              uses: consumers(el),
              attributes: Object.fromEntries([...el.attributes].filter(a => a.name !== hiddenAttr && a.name !== 'style')
                .map(a => [a.name, a.value])),
              inlineStyle: Object.fromEntries(Array.from(el.style || [], key =>
                [key, el.style.getPropertyValue(key) + (el.style.getPropertyPriority(key) ? ' !important' : '')])),
              text: [...el.childNodes].filter(n => n.nodeType === Node.TEXT_NODE && n.textContent.trim()).map(n => n.textContent)
            }]));
          }

          window.__motifInspectFrame = (compare = false) => {
            const svg = stageRoot();
            if (currentTime == null) return null;
            driveScene.restoreSVG();
            return {
              time: currentTime, projection: projection(svg), viewBox: svg ? getViewBox(svg) : null, rootTag: svg?.localName.toLowerCase() || '', rootID: svg?.id || null, rootToken: svg ? tokenOf(svg) : null,
              rootAttributes: svg ? rootAttributes(svg) : {}, inputs: window.__motifInspectLayers(),
              three: three?.read(tokenOf),
              declarations: compare ? declarations() : undefined,
              previewProperties: isHTML(svg) && !svg.querySelector('svg') ? [...htmlEditable] : [...new Set([...(isHTML(svg) ? htmlEditable : []), ...paints, ...lengths, 'd','points','transform'])],
              observation: observationVersion(), hasStructurePreview: structureUndo.length > 0
            };
          };

          window.__motifInspectRuntimeNodes = (targets) => {
            const svg = stageRoot();
            if (!svg) return { ok: false, hasSvg: false, nodes: [] };
            if (currentTime != null) driveScene.restoreSVG();
            const viewBox = getViewBox(svg);
            const rootInv = stageInverse(svg);
            const list = Array.isArray(targets) ? targets : [];
            const nodes = list.map(req => {
              if (req.runtimeToken?.startsWith('three-')) {
                const found = !!three?.valid(req.runtimeToken);
                return {id:req.id,found,renderedVisible:found && three.visible(req.runtimeToken)};
              }
              const el = resolveNode(req.runtimeToken);
              if (!el) return { id: req.id || null, found: false, renderedVisible: false };
              const cs = getComputedStyle(el);
              let rect = null;
              try { rect = stageBounds(el, rootInv); } catch {}
              return {
                id: req.id || authoredKeyOf(el),
                found: true,
                tag: (el.localName || '').toLowerCase(),
                elementPath: elementPathOf(el, svg),
                computedVisibility: cs.visibility,
                computedOpacity: parseFloat(cs.opacity),
                computedDisplay: cs.display,
                computedPointerEvents: cs.pointerEvents,
                renderedVisible: isElementRenderedVisible(el),
                transformAttr: isHTML(el) ? cs.transform : el.getAttribute('transform') || '',
                rect
              };
            });
            return { ok: true, hasSvg: !isHTML(svg), time: currentTime, observation: observationVersion(), viewBox, nodes };
          };

          window.__motifHitTestStack = (normX, normY, view) => {
            const svg = stageRoot();
            if (view && three) {
              const canvas = three.canvasFor(view);
              if (!canvas) return [];
              const rect = canvas.getBoundingClientRect();
              const elementPath = elementPathOf(canvas,svg);
              return three.raycast(canvas,rect.left+normX*rect.width,rect.top+normY*rect.height,view)
                .map(runtimeToken=>({runtimeToken,elementPath}));
            }
            const m = rootMatrix(svg);
            if (!m) return [];
            const vb = getViewBox(svg);
            const x = vb.x + normX * vb.w, y = vb.y + normY * vb.h;
            return hitsAt(svg, m.a * x + m.c * y + m.e, m.b * x + m.d * y + m.f);
          };
          function hitsAt(svg, cx, cy) {
            const hits = document.elementsFromPoint(cx, cy);
            const out = [];
            const seen = new Set();
            for (const raw of hits) {
              if (!svg.contains(raw) || raw === svg) continue;
              if (!isElementRenderedVisible(raw)) continue;
              for (let cur = raw; cur && cur !== svg; cur = cur.parentElement) {
                if (!isElementRenderedVisible(cur) || skipLayer(cur)) break;
                if (seen.has(cur)) continue;
                seen.add(cur);
                const elementPath = elementPathOf(cur, svg);
                if (elementPath && cur.localName === 'canvas' && three) {
                  for (const runtimeToken of three.raycast(cur,cx,cy)) out.push({runtimeToken,elementPath});
                }
                if (elementPath) out.push({runtimeToken: tokenOf(cur), elementPath});
              }
            }
            return out;
          }

          function animatedGeometry(el) {
            const names = new Set((smilTargets().get(el) || []).map(item => item.attributes.attributeName));
            for (const animation of el.getAnimations?.() || []) {
              if (animation.playState === 'idle') continue;
              for (const frame of animation.effect?.getKeyframes?.() || []) {
                for (const name of Object.keys(frame)) names.add(name);
              }
            }
            return names;
          }

          function resolvedGeometry(el) {
            const attrs = layerAttributes(el) || {};
            const computed = getComputedStyle(el), matched = matchedStyles(el);
            const animated = animatedGeometry(el);
            // WebKit shortens numbers when serializing computed CSS and animated lengths.
            // Only replace authored coordinates when another source controls that geometry.
            const driven = key => matched[key] || el.style.getPropertyValue(key) || animated.has(key);
            for (const key of lengths) {
              if (!driven(key) && attrs[key] != null && Number.isFinite(Number(attrs[key]))) continue;
              if (!el[key]?.animVal || (!el.hasAttribute(key) && !driven(key))) continue;
              const css = computed.getPropertyValue(key);
              const value = css.endsWith('px') ? Number(css.slice(0,-2)) : el[key].animVal.value;
              if (Number.isFinite(value)) attrs[key] = String(value);
            }
            if (el.animatedPoints?.length && driven('points')) {
              attrs.points = Array.from(el.animatedPoints, p => p.x + ',' + p.y).join(' ');
            }
            const styleD = computed.getPropertyValue('d');
            const path = /^path\\(\\s*['"]([Mm][A-Za-z0-9, .+\\s-]*)['"]\\s*\\)$/.exec(styleD);
            return {attrs, renderedD: driven('d') ? path?.[1] || null : null};
          }

          window.__motifReadPath = token => {
            const svg = stageRoot();
            if (!svg) return null;
            const target = resolveNode(token);
            const vectorTags = new Set(['path', 'rect', 'circle', 'ellipse', 'line', 'polygon', 'polyline']);
            if (!target || !vectorTags.has(target.localName.toLowerCase())) return null;
            const viewBox = getViewBox(svg);
            const rootInv = stageInverse(svg);
            return {
              tag: (target.localName || target.tagName || '').toLowerCase(),
              d: target.getAttribute('d') || null,
              ...resolvedGeometry(target),
              worldMatrix: svgMatrixInViewBox(target, rootInv),
              parentMatrix: svgMatrixInViewBox(target.parentElement, rootInv),
              viewBox,
              elementPath: elementPathOf(target, svg)
            };
          };

          window.__motifClearPathPreview = token => {
            if (!pathPreview || (token && pathPreview.token !== token)) return true;
            const {target, proxy, base} = pathPreview;
            if (proxy) {
              proxy.remove();
              restoreAttribute(target, 'style', base);
            } else {
              restoreAttribute(target, 'd', base);
            }
            pathPreview = null;
            return true;
          };

          window.__motifPreviewPath = (token, d) => {
            const target = resolveNode(token);
            if (!target || typeof d !== 'string') return false;
            if (target !== pathPreview?.target) {
              window.__motifClearPathPreview();
              const animated = animatedGeometry(target).has('d');
              if (target.localName === 'path' && !animated && !target.style.d && !matchedStyles(target).d) {
                rememberAttribute(target, 'd');
                pathPreview = {token, target, base: target.getAttribute('d')};
              } else {
                const proxy = document.createElementNS('http://www.w3.org/2000/svg', 'path');
                // A clone of the geometry alone must not participate in author
                // selectors, restart the original animation, or jump to the front.
                const computed = getComputedStyle(target);
                for (const key of paints) {
                  const value = computed.getPropertyValue(key);
                  if (value) proxy.style.setProperty(key, value, 'important');
                }
                const parent = target.parentElement;
                const matrix = parent.getScreenCTM()?.inverse().multiply(target.getScreenCTM());
                if (!matrix || ![matrix.a,matrix.b,matrix.c,matrix.d,matrix.e,matrix.f].every(Number.isFinite)) return false;
                const components = [matrix.a,matrix.b,matrix.c,matrix.d,matrix.e,matrix.f];
                proxy.style.setProperty('transform', 'matrix(' + components.join(',') + ')', 'important');
                proxy.style.setProperty('transform-origin', '0 0', 'important');
                proxy.style.setProperty('animation', 'none', 'important');
                proxy.style.setProperty('pointer-events', 'none', 'important');
                pathPreview = {token, target, proxy, base: target.getAttribute('style')};
                target.style.setProperty('visibility', 'hidden', 'important');
                pathPreview.applied = target.getAttribute('style');
                parent.insertBefore(proxy, target.nextSibling);
              }
            }
            (pathPreview.proxy || target).setAttribute('d', d);
            if (!pathPreview.proxy) recordWrites(target,'d');
            return true;
          };

          // Await page promises, native fonts and any images introduced by this frame.
          // Detached or suspended WebViews cannot rely on a fixed number of animation frames.
          const decoded = new Map();
          async function readyForDisplay() {
            const images = new Set();
            for (const image of document.querySelectorAll('img, image')) {
              const src = image.localName === 'img' ? image.currentSrc || image.src :
                image.href?.animVal || image.getAttribute('href') || image.getAttribute('xlink:href');
              if (!src || src.startsWith('#')) continue;
              const absolute = new URL(src, image.baseURI).href;
              images.add(absolute);
              if (!decoded.has(absolute)) {
                const bitmap = typeof image.decode === 'function' ? image : new Image();
                if (bitmap !== image) bitmap.src = absolute;
                const job = bitmap.decode().catch(() => {
                  if (bitmap.complete && bitmap.naturalWidth > 0) return;
                  throw Error('无法解码工程图像 ' + absolute.slice(0,200));
                });
                decoded.set(absolute, job);
              }
            }
            for (const key of decoded.keys()) if (!images.has(key)) decoded.delete(key);
            if (document.fonts?.size) document.documentElement.getBoundingClientRect();
            await Promise.all([document.fonts?.ready, ...decoded.values()]);
          }

          let sequence = 0, queue = Promise.resolve(), failed = false;
          function seekFrame(seconds, renderer) {
            const serial = ++sequence;
            const job = queue.then(async () => {
              if (serial !== sequence) return {ok:false, superseded:true};
              if (failed) throw Error('上次渲染超时，请重新加载舞台');
              let timer;
              const deadline = new Promise((_, reject) => {
                timer = setTimeout(() => {
                  failed = true;
                  reject(Error('寻帧或资源加载超时 (' + seconds + 's)'));
                }, 12000);
              });
              try {
                return await Promise.race([renderAt(seconds, renderer), deadline]);
              } finally { clearTimeout(timer); }
            });
            queue = job.catch(() => {});
            return job;
          }

          async function renderAt(seconds, renderer) {
            if (!Number.isFinite(seconds) || seconds < 0) return {ok:false};
            currentTime = null;
            while (structureUndo.length) structureUndo.pop()();
            window.__motifClearPathPreview();
            for (const [el, attrs] of previewBases) {
              for (const [key, base] of attrs) restoreAttribute(el, key, base);
            }
            previewBases.clear();
            previewWrites.clear();
            applyVisibilityRules(null, null);
            inspected.clear();
            liveOverrides.clear();
            compositingOverrides.clear();
            three?.begin();
            await driveScene(seconds, renderer);
            await readyForDisplay();
            if (failed) return {ok:false};
            currentTime = seconds;
            return {ok:true, time:seconds};
          }

          \(interactive ? """
          let viewportPending = false, scrolled = false;
          function reportViewport(ev) {
            scrolled ||= ev.type === 'scroll';
            if (viewportPending) return;
            viewportPending = true;
            const publish = () => {
              viewportPending = false;
              window.__motifPost({type:'viewportChanged', width:innerWidth, height:innerHeight, scrolled});
              scrolled = false;
            };
            // WebKit suspends animation frames in occluded and unattached views.
            if (document.hidden) setTimeout(publish, 16);
            else requestAnimationFrame(publish);
          }
          window.addEventListener('resize', reportViewport);
          document.addEventListener('visibilitychange', () => {
            if (!document.hidden) requestAnimationFrame(() => {
              if (currentTime != null) driveScene.restoreSVG();
            });
          });
          document.addEventListener('scroll', reportViewport, true);
          document.addEventListener('pointerdown', (ev) => {
            if (ev.button !== 0) return;
            const svg = stageRoot();
            if (!svg) return;
            const candidates = hitsAt(svg, ev.clientX, ev.clientY);
            window.__motifPost({
              type: 'canvasHit',
              altKey: Boolean(ev.altKey),
              candidates
            });
          });
          """ : "")
        """
    }

    @MainActor
    static func prepareRequest(
        scheme: MotifDraftSchemeHandler,
        controller: WKUserContentController,
        projectRoot: URL?,
        files: [String: String],
        binaryAssets: [String: Data],
        resourceStamps: [String: String]? = nil,
        entry: String,
        interactive: Bool,
        transparent: Bool,
        stageVersion: Int = 0,
        three: ThreeProgram? = nil
    ) -> URLRequest? {
        guard ProjectWorkspace.isResourcePath(entry),
              let entryURL = projectURL(entry) else { return nil }
        let isModule = ["js", "mjs"].contains(entryURL.pathExtension.lowercased())
        controller.removeAllUserScripts()
        var observed = files
        if let three, let source = try? SourceBridgeClient.threeObserverScript() {
            controller.addUserScript(WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true))
            observed.merge(three.files) { _, replacement in replacement }
        }
        let messenger = """
            window.__motifPost = message => window.webkit?.messageHandlers?.motifStage?.postMessage({
              ...message, stageVersion: \(stageVersion)
            });
            """
        // Install before the first project script so an explicit pause at zero
        // is distinguishable from WebKit's default suspended offscreen state.
        let clock = """
            ;(() => {
              \(clockScript)
              Object.defineProperty(window, Symbol.for('motif.scene.clock.driver'), {value:createSceneClock(window,{offscreen:\(!interactive)})});
            })();
            """
        controller.addUserScript(WKUserScript(source: messenger + "\n" + runtimeErrorsJS + "\n" + clock,
                                              injectionTime: .atDocumentStart, forMainFrameOnly: true))
        if !isModule {
            controller.addUserScript(WKUserScript(source: documentModulesJS(scheme.moduleWaiter, files: files),
                injectionTime: .atDocumentStart, forMainFrameOnly: true))
            controller.addUserScript(WKUserScript(source: documentRuntimeJS(interactive: interactive),
                injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        }
        scheme.configure(
            projectRoot: projectRoot,
            files: observed,
            binaryAssets: binaryAssets, resourceStamps: resourceStamps,
            harnessHTML: isModule ? buildModuleHarnessHTML(entry: entry, interactive: interactive, transparent: transparent) : ""
        )
        return URLRequest(url: isModule ? URL(string: "motif://work/__motif_harness__.html")! : entryURL)
    }

    private static func projectURL(_ entry: String) -> URL? {
        var parts = URLComponents()
        parts.scheme = "motif"
        parts.host = "work"
        parts.path = "/" + entry
        return parts.url
    }

    private static let runtimeErrorsJS = """
        window.addEventListener('error', event => {
          const element = event.target;
          const tag = element?.localName;
          const source = tag === 'image' ? element.href?.baseVal :
            tag === 'script' || tag === 'img' ? element.src :
            tag === 'link' && element.rel === 'stylesheet' ? element.href : null;
          const message = event.message || (source ? '无法加载工程资源 ' + source : null);
          if (message) window.__motifPost({type:'error', message});
        }, true);
        window.addEventListener('unhandledrejection', event => {
          window.__motifPost({type:'error', message:String(event.reason)});
        });
        """

    // DOMContentLoaded and even window.load can precede top-level await.
    // Join the cached record itself for an entry without exports. A page
    // restricted to specific script tags need not allow loading another URL.
    // If there can be exports, use a side-effect-only import to avoid calling
    // an author function named 'then' during promise resolution.
    private static func documentModulesJS(_ waiter: String, files: [String:String]) -> String {
        let direct = files.compactMap { path, text -> String? in
            guard ["js","mjs"].contains((path as NSString).pathExtension.lowercased()),
                  !text.contains("export") else { return nil }
            return projectURL(path)?.absoluteString
        }
        let urls = String(decoding: (try? JSONEncoder().encode(direct)) ?? Data("[]".utf8), as: UTF8.self)
        return """
        (() => {
          const jobs = new Map(), changed = new WeakSet(), direct = new Set(\(urls));
          const observer = new MutationObserver(records => {
            for (const r of records) if (r.target instanceof HTMLScriptElement) changed.add(r.target);
          });
          observer.observe(document, {subtree:true, attributes:true, attributeFilter:['src','type']});
          function loaded(event) {
            const tag = event.target;
            if (!event.isTrusted || !(tag instanceof HTMLScriptElement) || changed.has(tag) ||
                tag.type.trim().toLowerCase() !== 'module' || !tag.src.startsWith('motif://work/') ||
                jobs.has(tag.src)) return;
            const url = direct.has(tag.src.split(/[?#]/,1)[0]) ?
              tag.src : 'motif://work/\(waiter)?' + encodeURIComponent(tag.src);
            jobs.set(tag.src, import(url)
              .then(() => null, error => String(error)));
          }
          document.addEventListener('load', loaded, true);
          Object.defineProperty(window, Symbol.for('motif.document.modules'), {value:async () => {
            document.removeEventListener('load', loaded, true);
            observer.disconnect();
            for (const job of jobs.values()) {
              const message = await job;
              if (message) throw Error(message);
            }
          }});
        })();
        """
    }

    private static func documentRuntimeJS(interactive: Bool) -> String {
        let runtime = sharedStageRuntimeJS(
            rootSelectorExpr: "documentRoot()",
            interactive: interactive
        )
        return """
        (() => {
          if (window.__motifInspectLayers) return;
        \(runtime)
          window.__motifSeek = t => seekFrame(t);

          let booted = false;
          async function bootMotifHTMLStage() {
            if (booted) return;
            booted = true;
            try {
              await window[Symbol.for('motif.document.modules')]();
            } catch (error) {
              window.__motifPost({type:'error',message:'无法确认作品模块就绪 · ' + error});
              return;
            }
            let duration = 10;
            let cuts = [];
            try {
              const api = window.animationReview ?? window.motionReview;
              await api?.ready;
              await api?.pause?.();
              const meta = api?.meta;
              if (meta?.duration > 0) duration = Number(meta.duration);
              if (Array.isArray(meta?.cuts || meta?.shots)) {
                cuts = (meta.cuts || meta.shots).map((c, idx) => ({
                  id: c.id || ('cue-' + idx),
                  label: c.label || c.title || c.id || ('段落 ' + (idx + 1)),
                  start: Number(c.start ?? c.startSeconds),
                  end: Number(c.end ?? c.endSeconds)
                }));
              }
              if (typeof document.getAnimations === 'function') {
                for (const a of document.getAnimations()) {
                  const t = a.effect?.getComputedTiming?.();
                  if (t && Number.isFinite(t.duration) && t.duration > 0) {
                    duration = Math.max(duration, (Number(t.delay || 0) + Number(t.duration)) / 1000);
                  }
                }
              }
              for (const smil of document.querySelectorAll('animate, animateTransform, animateMotion, set')) {
                const durAttr = smil.getAttribute('dur') || '';
                const sec = durAttr.endsWith('ms') ? parseFloat(durAttr) / 1000 : parseFloat(durAttr);
                if (Number.isFinite(sec) && sec > 0) duration = Math.max(duration, sec);
              }
            } catch {}
            await window.__motifSeek(0);
            const viewBox = getViewBox(stageRoot());
            window.__motifPost({ type: 'ready', duration, cuts, markers: [], viewBox });
          }

          if (document.readyState === 'complete') {
            setTimeout(bootMotifHTMLStage, 0);
          } else {
            window.addEventListener('load', () => setTimeout(bootMotifHTMLStage, 0), { once: true });
            document.addEventListener('DOMContentLoaded', () => setTimeout(bootMotifHTMLStage, 50), { once: true });
          }
        })();
        """
    }

    static func buildModuleHarnessHTML(entry: String, interactive: Bool, transparent: Bool) -> String {
        let entryURL = projectURL(entry)?.absoluteString ?? ""
        let importURL = String(decoding: try! JSONEncoder().encode(entryURL), as: UTF8.self)
        let bg = transparent ? "transparent" : "#FFFFFF"
        let runtime = sharedStageRuntimeJS(
            rootSelectorExpr: "stage.querySelector('svg') || document.querySelector('svg')",
            interactive: interactive
        )
        return """
        <!doctype html>
        <html>
        <head>
        <meta charset="utf-8">
        <style>
          html, body { margin: 0; padding: 0; width: 100%; height: 100%; overflow: hidden; background: \(bg); }
          #stage { width: 100vw; height: 100vh; display: flex; align-items: center; justify-content: center; background: \(bg); position: relative; }
          #stage > svg { width: 100%; height: 100%; display: block; }
        </style>
        <style id="__motif_view_aids__"></style>
        </head>
        <body>
        <div id="stage"></div>
        <script type="module">
          const stage = document.getElementById('stage');
          let mod = null;
        \(runtime)

          window.__motifSeek = t => mod ? seekFrame(t, typeof mod.frameSVG === 'function'
            ? async seconds => { stage.innerHTML = await mod.frameSVG(seconds); } : null) : {ok:false};

          try {
            mod = await import(\(importURL));
            window.__motifMod = mod;
            const rawCuts = mod.cuts || mod.shots || mod.CUTS || mod.SHOTS || mod.timeline?.shots || mod.timeline?.cuts || [];
            const cuts = (Array.isArray(rawCuts) ? rawCuts : []).map((c, idx) => {
              const baseId = c.id || c.mode || ('cue-' + idx);
              const uniqueId = c.id ? c.id : `${baseId}-${String(idx + 1).padStart(2, '0')}`;
              const title = c.label || c.title || (mod.sceneTitles && (mod.sceneTitles[c.id] || mod.sceneTitles[c.mode])) || baseId;
              return {
                id: uniqueId,
                label: c.section ? `${c.section} · ${title}` : title,
                start: Number(c.start ?? c.startSeconds),
                end: Number(c.end ?? c.endSeconds)
              };
            });
            const cues = (Array.isArray(mod.cues) ? mod.cues : []).map((c, idx) => ({
              id: c.id || ('cue-' + idx),
              time: Number(c.start ?? c.time ?? 0),
              endTime: c.end != null ? Number(c.end) : null,
              label: String(c.text || c.label || ''),
              kind: 'lyric'
            }));
            const sections = (Array.isArray(mod.sections) ? mod.sections : []).map((s, idx) => ({
              id: s.id || ('sec-' + idx),
              time: Number(s.start ?? 0),
              endTime: s.end != null ? Number(s.end) : null,
              label: String(s.title || s.label || s.id || ''),
              kind: 'section'
            }));
            const duration = Number(mod.duration || mod.timeline?.duration || 10);
            await window.__motifSeek(0);
            const viewBox = getViewBox(stageRoot());
            window.__motifPost({
              type: 'ready',
              duration,
              cuts,
              markers: [...sections, ...cues],
              viewBox
            });
          } catch (err) {
            window.__motifPost({
              type: 'error',
              message: String(err && err.stack || err)
            });
          }
        </script>
        </body>
        </html>
        """
    }
}

/// Navigation can discard an unresolved JavaScript promise without delivering a
/// completion. Own requests per document and finish each continuation only once.
@MainActor
final class StageSeekRequests {
    private var pending: [UUID: CheckedContinuation<Void, Error>] = [:]

    func cancelAll() {
        let abandoned = pending.values
        pending.removeAll()
        for request in abandoned { request.resume(throwing: CancellationError()) }
    }

    func seek(_ time: Double, in webView: WKWebView) async throws {
        let id = UUID()
        let deadline = Task { @MainActor in
            try? await Task.sleep(for: .seconds(15))
            guard !Task.isCancelled, let request = pending.removeValue(forKey: id) else { return }
            request.resume(throwing: NSError(domain: "MotifRuntime", code: 504,
                userInfo: [NSLocalizedDescriptionKey: "舞台寻帧超时 \(time)s"]))
        }
        defer { deadline.cancel() }
        try await withCheckedThrowingContinuation { request in
            pending[id] = request
            webView.callAsyncJavaScript("return await window.__motifSeek(time)",
                                        arguments: ["time": time], in: nil, in: .page) { [weak self] result in
                guard let request = self?.pending.removeValue(forKey: id) else { return }
                do {
                    guard let response = try result.get() as? [String: Any],
                          response["ok"] as? Bool == true, response["time"] as? Double == time else {
                        throw NSError(domain: "MotifRuntime", code: 502,
                                      userInfo: [NSLocalizedDescriptionKey: "舞台未完成寻帧 \(time)s"])
                    }
                    request.resume()
                } catch let error as NSError {
                    var info = error.userInfo
                    if let reason = info["WKJavaScriptExceptionMessage"] as? String {
                        info[NSLocalizedDescriptionKey] = "\(time)s · \(reason)"
                    }
                    request.resume(throwing: NSError(domain: error.domain, code: error.code, userInfo: info))
                }
            }
        }
    }
}

/// Native offscreen WKWebView sequence renderer (1x exact pixel capture, true Alpha unpremultiply, manifest resume).
@MainActor
public final class OffscreenWKRenderer: NSObject, WKScriptMessageHandler {
    private var window: NSWindow?
    private var webView: WKWebView?
    private var schemeHandler: MotifDraftSchemeHandler?
    private let seeks = StageSeekRequests()
    private var readyContinuation: CheckedContinuation<Void, Error>?
    private var measuredDuration: Double?
    private var cancelled = false
    private var runtimeFailure: NSError?
    private struct TraceDocument: Equatable {
        let root, entry, revision, attribute: String
        let viewport: StageViewBox?
    }
    private var traceDocument: TraceDocument?

    public func cancel() {
        cancelled = true
        seeks.cancelAll()
    }

    struct TraceHit: Decodable, Sendable {
        let path: [Int]
        let tag: String
        let namespaceURI: String?
        let name: String?
        let text: String?
        let id: String?
        let attrs: [String: String]?
        let chain: [Int]
        let placementIndex: Int?
        let memberIndex: Int?
        let memberCount: Int?
        let iterationIndex: Int?
        let keyAttribute: String?
        let reusedMarkup: Bool?
        let canvas: String?
        let effects: [RuntimeAnimation]

        func origin(in draft: BridgeTraceDraft) -> BridgeRuntimeOrigin? {
            guard let index = chain.first, chain.allSatisfy(draft.originTable.indices.contains),
                  draft.originTable[index].tag?.lowercased() == tag else { return nil }
            return BridgeRuntimeOrigin(index: index, revision: draft.revision, memberIndex: memberIndex,
                                       memberCount: memberCount, callsiteIndices: chain.count > 1 ? Array(chain.dropFirst()) : nil,
                                       iterationIndex: iterationIndex, keyAttribute: keyAttribute, reusedMarkup: reusedMarkup,
                                       placementIndex: placementIndex)
        }
    }

    private struct TraceFrame: Decodable {
        let time: Double
        let rootAttributes: [String: String]
        let hits: [TraceHit]
        let viewBox: StageViewBox
        let viewport: StageViewBox
    }

    /// Run one bounded batch in a private WebKit document. Compress *identical*
    /// trees only after seeking each requested instant. Non-adjacent samples
    /// remain separate in the projection, even when the trees are identical.
    func timelineFrames(_ times: [Double], attribute: String) async throws -> String {
        try Task.checkCancellation()
        guard let view = webView, !cancelled else { throw CancellationError() }
        let script = """
            let previous, changes = [];
            for (const [offset,time] of times.entries()) {
              try {
                const result = await window.__motifSeek(time);
                if (!result?.ok || result.time !== time) throw Error("图层观测未完成");
                const frame = window.__motifTraceBindings(attribute,true);
                if (!frame) throw Error("缺少图层观测");
                const signature = JSON.stringify(frame);
                if (previous !== signature) changes.push({offset,...frame});
                previous = signature;
              } catch (error) {
                // Preserve the gap, even if the same tree returns later.
                if (previous !== null) changes.push({offset,hits:[],error:String(error).slice(0,240)});
                previous = null;
              }
            }
            return JSON.stringify(changes);
            """
        guard let json = try await view.callAsyncJavaScript(script, arguments: ["times": times, "attribute": attribute],
                                                           contentWorld: .page) as? String else {
            throw SourceBridgeError.invalidResponse
        }
        if let runtimeFailure { throw runtimeFailure }
        return json
    }

    static func inspectFrame(in view: WKWebView, comparing: Bool = false) async throws -> RuntimeFrameInput? {
        guard let text = try await view.evaluateJavaScript(
            "JSON.stringify(window.__motifInspectFrame?.(\(comparing)))"
        ) as? String else { return nil }
        return try JSONDecoder().decode(RuntimeFrameInput?.self, from: Data(text.utf8))
    }

    struct UpdatedSceneTable: LocalizedError {
        let json: String
        var errorDescription: String? { "作品的场景区间发生变化" }
    }

    // The clean live frame and one instrumented seek provide all node and root origins together.
    static func bindingInputs(
        draft: BridgeTraceDraft, time: Double, frame: RuntimeFrameInput, playback: OffscreenWKRenderer? = nil
    ) async throws -> (inputs: [RuntimeDOMLayerInput], root: BridgeRuntimeOrigin?) {
        guard !frame.hasStructurePreview, time.isFinite, time >= 0, frame.time == time,
              frame.rootTag == "svg" || (frame.rootTag == "body" && frame.viewBox != nil),
              !draft.originTable.isEmpty else { return (frame.inputs, nil) }
        let renderer = playback ?? OffscreenWKRenderer()
        defer { if playback == nil { renderer.teardown() } }
        let viewport = frame.projection.viewport
        let context = TraceDocument(root: draft.root, entry: draft.entry, revision: draft.revision,
                                    attribute: draft.attribute, viewport: viewport)
        if renderer.traceDocument != context { renderer.teardown() }
        if renderer.webView == nil {
            try await renderer.setupOffscreenWebView(
                projectRoot: URL(fileURLWithPath: draft.root), files: draft.files, binaryAssets: draft.pendingAssets,
                resourceStamps: draft.resourceStamps, entry: draft.entry, width: 960, height: 540, transparent: false, viewport: viewport,
                traceAttribute: draft.attribute
            )
            renderer.traceDocument = context
        }
        if draft.sceneProbe == true {
            guard let rows = try await renderer.webView?.callAsyncJavaScript(
                "return globalThis[key]", arguments: ["key": draft.attribute + "-dispatch"], contentWorld: .page
            ) as? String else { throw verificationError("无法确认场景的完整区间") }
            if rows != draft.sceneTable { throw UpdatedSceneTable(json: rows) }
        }
        try await renderer.seekFrame(time)
        try Task.checkCancellation()
        guard let text = try await renderer.webView?.callAsyncJavaScript(
            "return JSON.stringify(window.__motifTraceBindings(attribute))",
            arguments: ["attribute": draft.attribute], contentWorld: .page
        ) as? String else { return (frame.inputs, nil) }
        guard let trace = try JSONDecoder().decode(TraceFrame?.self, from: Data(text.utf8)),
              trace.time == time, trace.rootAttributes == frame.rootAttributes,
              trace.viewport == viewport, trace.viewBox == frame.viewBox,
              let root = trace.hits.first, root.path.isEmpty,
              root.tag == frame.rootTag, root.id == frame.rootID else { return (frame.inputs, nil) }
        let hits = Dictionary(grouping: trace.hits, by: \.path)
        var matchedPaths: Set<[Int]> = [[]]
        var complete = true
        func bind(_ input: RuntimeDOMLayerInput) -> RuntimeDOMLayerInput {
            var node = input
            let name = input.dataCharacter ?? input.dataCamera ?? input.motifId ?? input.dataMotionId
                ?? input.dataLayer ?? input.dataGroup ?? input.dataTrack ?? input.domId
            guard let path = input.elementPath, let candidates = hits[path], candidates.count == 1,
                  let hit = candidates.first, hit.tag == input.tag, hit.namespaceURI == input.namespaceURI,
                  hit.text == input.textContent,
                  hit.id == input.domId, hit.name == name, hit.attrs == input.svgAttrs,
                  matchedPaths.insert(path).inserted else {
                complete = false
                return node
            }
            // Pair the isolated witness with the actual effects, in composite
            // order. A different declaration with matching timing is not a hit.
            if input.runtimeAnimations.count == hit.effects.count {
                for (i, other) in hit.effects.enumerated() {
                    let observed = input.runtimeAnimations[i]
                    if observed.kind == other.kind, observed.id == other.id, observed.name == other.name,
                       observed.composite == other.composite, observed.keyframes == other.keyframes,
                       observed.computedTiming?.duration == other.computedTiming?.duration,
                       observed.computedTiming?.delay == other.computedTiming?.delay {
                        node.runtimeAnimations[i].observedSource = other.observedSource
                    }
                }
            }
            node.children = input.children.map(bind)
            if let origin = hit.origin(in: draft) {
                node.originIndex = origin.index
                node.bindingOrigin = origin
            }
            return node
        }
        let inputs = frame.inputs.map(bind)
        let exactFrame = complete && root.memberCount == nil && root.reusedMarkup != true && matchedPaths.count == trace.hits.count
        return (inputs, exactFrame ? root.origin(in: draft) : nil)
    }

    /// Observe an isolated, clean seek. Never move the user's playhead or
    /// match by an element path from a different time.
    static func observe(_ layer: MotifLayer, time: Double, snapshot: BridgeWorkspaceSnapshot,
                        proof: BridgeTraceDraft, viewport: StageViewBox?) async throws -> RuntimeDOMLayerInput? {
        guard let origin = layer.bindingOrigin, origin.revision == snapshot.revision,
              proof.version == snapshot.version else { return nil }
        let renderer = OffscreenWKRenderer()
        defer { renderer.teardown() }
        try await renderer.setupOffscreenWebView(
            projectRoot: URL(fileURLWithPath: snapshot.root), files: snapshot.files, binaryAssets: snapshot.pendingAssets,
            resourceStamps: snapshot.resourceStamps, entry: snapshot.entry, width: 960, height: 540,
            transparent: false, viewport: viewport
        )
        try await renderer.seekFrame(time)
        guard let view = renderer.webView, let frame = try await inspectFrame(in: view) else { return nil }
        let bound = try await bindingInputs(draft: proof, time: time, frame: frame)
        var nodes = bound.inputs
        var match: RuntimeDOMLayerInput?
        while var node = nodes.popLast() {
            nodes.append(contentsOf: node.children)
            guard node.bindingOrigin == origin, node.domId == layer.domId, node.tag == layer.tag else { continue }
            if let key = origin.keyAttribute, node.svgAttrs?[key] != layer.svgAttrs?[key] { continue }
            guard match == nil else { return nil }
            node.children = []
            match = node
        }
        return match
    }

    @discardableResult
    public static func validate(
        projectRoot: URL,
        files: [String: String],
        binaryAssets: [String: Data],
        resourceStamps: [String: String]? = nil,
        entry: String,
        times: [Double],
        plan: BridgeValidationPlan? = nil,
        proof: BridgeTraceDraft? = nil,
        checks: [BridgeRenderCheck] = [],
        viewport: StageViewBox? = nil,
        originalThree: ThreeProgram? = nil,
        proposedThree: ThreeProgram? = nil,
        noteMissing: ((String) -> Void)? = nil
    ) async throws -> (duration: Double, requests: DocumentRequests) {
        let renderer = OffscreenWKRenderer()
        defer { renderer.teardown() }
        try await renderer.setupOffscreenWebView(
            projectRoot: projectRoot, files: files, binaryAssets: binaryAssets, resourceStamps: resourceStamps, entry: entry,
            width: 960, height: 540, transparent: false, viewport: viewport, noteMissing: noteMissing
        )
        let readbacks = (plan?.checks ?? []) + checks
        let compareAt = Set(plan?.compareAt ?? [])
        let checkpoints = Set(times + [0] + readbacks.map(\.time)).union(compareAt)
        let baseline = OffscreenWKRenderer()
        let witness = OffscreenWKRenderer()
        let proposedWitness = OffscreenWKRenderer()
        let priorScene = OffscreenWKRenderer(), nextScene = OffscreenWKRenderer()
        var addedInActiveScene = false
        let spatialTiming = plan?.timing?.changes.contains(where: { $0.old.threeSource != nil }) == true
        let compareThree = plan?.three != nil || spatialTiming || (originalThree != nil && proposedThree != nil &&
            plan?.targets.isEmpty == false && plan?.timing == nil)
        defer {
            baseline.teardown()
            witness.teardown()
            proposedWitness.teardown()
            priorScene.teardown()
            nextScene.teardown()
        }
        if let plan {
            try verifyRanges(plan, files: files)
            if !compareAt.isEmpty {
                var originals = files.merging(plan.originals) { _, original in original }
                for file in plan.addedSources ?? [] { originals.removeValue(forKey: file) }
                let assets = binaryAssets.filter { plan.baseAssets.contains($0.key) }
                try await baseline.setupOffscreenWebView(
                    projectRoot: projectRoot, files: originals, binaryAssets: assets, resourceStamps: resourceStamps, entry: entry,
                    width: 960, height: 540, transparent: false, viewport: viewport
                )
                if compareThree {
                    guard let originalThree, let proposedThree else { throw verificationError("缺少三维观察证据") }
                    try await priorScene.setupOffscreenWebView(projectRoot: projectRoot, files: originals,
                        binaryAssets: assets, resourceStamps: resourceStamps, entry: entry,
                        width: 960, height: 540, transparent: false, viewport: viewport, three: originalThree)
                    try await nextScene.setupOffscreenWebView(projectRoot: projectRoot, files: files,
                        binaryAssets: binaryAssets, resourceStamps: resourceStamps, entry: entry,
                        width: 960, height: 540, transparent: false, viewport: viewport, three: proposedThree)
                }
            }
        }
        for time in checkpoints.filter({ $0.isFinite && $0 >= 0 }).sorted() {
            try await renderer.seekFrame(time)
            let requested = readbacks.filter { $0.time == time }
            if !compareAt.contains(time) && requested.isEmpty { continue }
            guard let view = renderer.webView, let frame = try await inspectFrame(in: view, comparing: compareAt.contains(time)) else {
                throw verificationError("候选画面没有可读取的图层")
            }
            if let plan, compareAt.contains(time) {
                let baseTime = plan.clockPairs.first(where: { $0.time == time })?.base ?? time
                try await baseline.seekFrame(baseTime)
                guard let reference = baseline.webView, let original = try await inspectFrame(in: reference, comparing: true) else {
                    throw verificationError("基线画面没有可读取的图层")
                }
                if let timing = plan.timing, !spatialTiming {
                    guard let proof, proof.revision == plan.baseRevision, proof.epoch == plan.baseEpoch, proof.entry == entry else {
                        throw verificationError("无法匹配编辑前的时间轴修订")
                    }
                    try await compareTiming(timing, old: original, new: frame, baseline: baseline, proof: proof,
                                            before: witness, after: proposedWitness)
                    continue
                }
                // Paths refer only to one inspection. At other times seek a clean
                // baseline and match a separate trace against that exact frame.
                var bound: [RuntimeDOMLayerInput]?
                let inScope = plan.window.map { $0.start <= time && time < $0.end } ?? true
                if let proof, inScope, time != plan.observedAt, !plan.targets.isEmpty,
                   plan.baseRevision == proof.revision, plan.baseEpoch == proof.epoch, proof.entry == entry {
                    bound = try await bindingInputs(draft: proof, time: time, frame: original, playback: witness).inputs
                }
                try compare(original, frame, bound: bound, plan: plan, time: time, baseTime: baseTime)
                if compareThree {
                    let old = try await priorScene.comparisonFrame(at: baseTime)
                    let new = try await nextScene.comparisonFrame(at: time)
                    if try compareThreeScenes(old, new, plan: plan) { addedInActiveScene = true }
                }
            }
            for check in requested {
                // Read the same-time candidate only. A frame path never becomes a mutation target.
                var items = frame.inputs
                var matches = [RuntimeDOMLayerInput]()
                while let node = items.popLast() {
                    if (check.id == nil || node.domId == check.id),
                       (check.elementPath == nil || node.elementPath == check.elementPath),
                       (check.namespaceURI == nil || node.namespaceURI == check.namespaceURI),
                       (check.tag == nil || node.tag == check.tag) {
                        matches.append(node)
                    }
                    items.append(contentsOf: node.children)
                }
                func failure(_ message: String) -> NSError {
                    NSError(domain: "MotifRuntime", code: 504,
                            userInfo: [NSLocalizedDescriptionKey: "候选画面验证失败，已撤销修改。\(message)"])
                }
                guard abs(frame.time - time) < 0.0001, matches.count == 1, let target = matches.first,
                      let token = target.runtimeToken else { throw failure("目标没有在指定场景唯一出现") }
                if let viewport, viewport != frame.projection.viewport {
                    throw failure("候选页面与舞台视口不一致")
                }
                if let property = check.effectProperty {
                    // A new stop can equal the original style. Require the actual effect
                    // on this node, including when its activation is still in the future.
                    let start = check.effectTime ?? time
                    let jsName = property.split(separator: "-").enumerated().map { index, part in
                        index == 0 ? String(part) : part.prefix(1).uppercased() + part.dropFirst()
                    }.joined()
                    let found = target.runtimeAnimations.contains { animation in
                        guard animation.kind == "Animation", let timing = animation.computedTiming,
                              let delay = timing.delay, abs(delay - start * 1000) < 0.1,
                              let position = animation.currentTime, abs(position - time * 1000) < 0.1,
                              timing.duration == 0, timing.fill == "forwards", animation.keyframes.count == 1,
                              let stop = animation.keyframes.first, stop.computedOffset == 1,
                              let value = stop.properties[property] ?? stop.properties[jsName], !value.isEmpty
                        else { return false }
                        return position < delay ? timing.progress == nil : timing.progress == 1
                    }
                    guard found else { throw failure("当前目标上没有可核实的 \(property) 首个关键帧") }
                }
                if let expected = check.worldMatrix {
                    guard let matrix = target.svgWorldMatrix, matrix.count == 6, expected.count == 6,
                          zip(matrix, expected).allSatisfy({ abs($0 - $1) < 0.001 + abs($1) * 0.00001 }) else {
                        throw failure("实际变换矩阵与指令不一致")
                    }
                }
                if let values = check.values {
                    let issue = try await view.callAsyncJavaScript(
                        "return window.__motifCheckValues(token, values)",
                        arguments: ["token": token, "values": values], contentWorld: .page
                    ) as? String
                    guard issue == "" else { throw failure(issue ?? "无法核实属性值") }
                }
            }
        }
        try await Task.sleep(for: .milliseconds(20))
        if let error = renderer.runtimeFailure ?? baseline.runtimeFailure ?? priorScene.runtimeFailure ?? nextScene.runtimeFailure {
            throw error
        }
        if plan?.three?.insert != nil && !addedInActiveScene { throw verificationError("指定区间没有核实到三维场景和新增对象") }
        guard let duration = renderer.measuredDuration else { throw verificationError("无法确认候选的作品时长") }
        return (duration, renderer.schemeHandler?.requests ?? DocumentRequests())
    }

    static func previewAsset(_ preview: AssetPreview, time: Double = 0.5) async throws -> NSImage {
        let renderer = OffscreenWKRenderer()
        defer { renderer.teardown() }
        try await renderer.setupOffscreenWebView(
            projectRoot: FileManager.default.temporaryDirectory, files: preview.files, binaryAssets: preview.assets,
            resourceStamps: [:], entry: preview.entry, width: 640, height: 360, transparent: true)
        try await renderer.seekFrame(time)
        guard let view = renderer.webView else { throw SourceBridgeError.invalidResponse }
        if let failure = renderer.runtimeFailure { throw failure }
        if ["glb","gltf"].contains((preview.assetPath as NSString).pathExtension.lowercased()) {
            let response = try await view.callAsyncJavaScript("return await window.animationReview?.ready", contentWorld:.page)
            guard let uri = response as? String, uri.hasPrefix("data:image/png;base64,"),
                  let bytes = Data(base64Encoded:String(uri.dropFirst("data:image/png;base64,".count))),
                  let image = NSImage(data:bytes) else {
                throw verificationError("未取得实际模型缩略图")
            }
            return image
        }
        // Frame the already evaluated geometry. The preview owns this viewBox.
        _ = try await view.callAsyncJavaScript("""
            const svg = document.querySelector("svg");
            const box = svg?.getBBox();
            if (box?.width > 0 && box.height > 0) {
              const inset = Math.max(box.width,box.height) * .08;
              svg.setAttribute("viewBox", [box.x-inset,box.y-inset,box.width+inset*2,box.height+inset*2].join(" "));
            }
            """, contentWorld: .page)
        return try await view.takeSnapshot(configuration: nil)
    }

    func timingPreview(draft: ProjectDraft, changed: [String: String], time: Double,
                       viewport: StageViewBox?, bounds: StageViewBox) async throws -> NSImage {
        guard let root = draft.root, bounds.w > 0, bounds.h > 0 else { throw CancellationError() }
        let scale = min(960 / bounds.w, 720 / bounds.h)
        try await setupOffscreenWebView(
            projectRoot: root, files: draft.files.merging(changed) { _, new in new },
            binaryAssets: draft.pendingAssets, resourceStamps: draft.resourceStamps,
            entry: draft.entry, width: max(1, Int((bounds.w * scale).rounded())),
            height: max(1, Int((bounds.h * scale).rounded())), transparent: false, viewport: viewport, three: draft.three
        )
        try Task.checkCancellation()
        try await seekFrame(time)
        guard let webView else { throw CancellationError() }
        let config = WKSnapshotConfiguration()
        config.snapshotWidth = NSNumber(value: min(960, webView.bounds.width))
        return try await webView.takeSnapshot(configuration: config)
    }

    func comparisonFrame(at time: Double) async throws -> RuntimeFrameInput {
        try await seekFrame(time)
        guard let webView, let frame = try await Self.inspectFrame(in: webView, comparing: true) else {
            throw Self.verificationError("无法读取 \(time) 秒的作品")
        }
        return frame
    }

    private func seekFrame(_ time: Double) async throws {
        if let runtimeFailure { throw runtimeFailure }
        guard let webView else { throw CancellationError() }
        try await seeks.seek(time, in: webView)
        if let runtimeFailure { throw runtimeFailure }
    }

    public func renderSequence(
        projectRoot: URL,
        files: [String: String],
        binaryAssets: [String: Data] = [:],
        resourceStamps: [String: String]? = nil,
        entry: String,
        request: ExportRequest,
        framesDir: URL,
        frozenRoot: URL? = nil,
        onProgress: @escaping @Sendable (ExportProgress) -> Void
    ) async throws -> (manifest: SequenceManifest, renderDurationMs: Double) {
        cancelled = false
        try FileManager.default.createDirectory(at: framesDir, withIntermediateDirectories: true)

        let renderHash = await SequenceManifest.renderDigest(
            projectRoot: projectRoot, files: files, binaryAssets: binaryAssets,
            entry: entry, request: request, framesDir: framesDir, resourceStamps: resourceStamps
        )
        try Task.checkCancellation()
        if cancelled { throw CancellationError() }

        let totalFrames = max(1, request.fps.frameCount(inTime: request.inTime, outTime: request.outTime))
        let initialManifest = SequenceManifest(
            renderHash: renderHash,
            width: request.width,
            height: request.height,
            fpsNum: request.fps.num,
            fpsDen: request.fps.den,
            inTime: request.inTime,
            outTime: request.outTime,
            totalFrames: totalFrames,
            completedIndices: []
        )
        var manifest = try initialManifest.resuming(in: framesDir)
        let alreadyDone = Set(manifest.completedIndices)

        let tStart = CFAbsoluteTimeGetCurrent()

        if alreadyDone.count < totalFrames {
            defer { teardown() }
            try await setupOffscreenWebView(
                projectRoot: frozenRoot ?? projectRoot,
                files: files,
                binaryAssets: binaryAssets, resourceStamps: frozenRoot == nil ? resourceStamps : nil,
                entry: entry,
                width: request.width,
                height: request.height,
                transparent: request.includeAlpha
            )

            guard let webView, let window else {
                throw NSError(domain: "MotifExport", code: 500, userInfo: [NSLocalizedDescriptionKey: "Offscreen WebView failed to initialize"])
            }
            // CSS layout must not depend on the display that hosts the export.
            // Only WKSnapshotConfiguration converts the requested pixels to points.
            let snapshotWidth = Double(request.width) / max(1, window.backingScaleFactor)
            guard let matches = try await webView.evaluateJavaScript(
                "innerWidth === \(request.width) && innerHeight === \(request.height)"
            ) as? Bool, matches else {
                throw NSError(domain: "MotifExport", code: 501,
                              userInfo: [NSLocalizedDescriptionKey: "离屏视口与导出尺寸不一致"])
            }

            var doneCount = alreadyDone.count
            var completed = alreadyDone

            for index in 0..<totalFrames {
                if cancelled || Task.isCancelled {
                    manifest.completedIndices = completed.sorted()
                    try manifest.save(to: framesDir)
                    throw CancellationError()
                }
                if completed.contains(index) {
                    continue
                }
                let t = request.fps.frameTime(index: index, inTime: request.inTime)
                try await seekFrame(t)
                if let runtimeFailure { throw runtimeFailure }

                let snapConfig = WKSnapshotConfiguration()
                snapConfig.rect = webView.bounds
                snapConfig.snapshotWidth = NSNumber(value: snapshotWidth)

                let nsImage = try await webView.takeSnapshot(configuration: snapConfig)
                guard let cgImage = nsImage.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                    throw NSError(domain: "MotifExport", code: 501, userInfo: [NSLocalizedDescriptionKey: "Failed to capture frame \(index)"])
                }

                let finalImage = ensureExactPixelDimensions(cgImage, width: request.width, height: request.height, includeAlpha: request.includeAlpha)
                let pngData = try AlphaUnpremultiplier.pngData(from: finalImage)
                let frameURL = SequenceManifest.frameURL(in: framesDir, index: index)
                try pngData.write(to: frameURL, options: .atomic)

                completed.insert(index)
                doneCount += 1

                if doneCount % 8 == 0 || doneCount == totalFrames {
                    manifest.completedIndices = completed.sorted()
                    try manifest.save(to: framesDir)
                    let elapsed = max(0.001, CFAbsoluteTimeGetCurrent() - tStart)
                    let renderedNow = max(1, doneCount - alreadyDone.count)
                    let fps = Double(renderedNow) / elapsed
                    let remaining = Double(totalFrames - doneCount) / max(0.1, fps)
                    onProgress(ExportProgress(
                        phase: "render",
                        completedFrames: doneCount,
                        totalFrames: totalFrames,
                        fps: fps,
                        etaSeconds: remaining,
                        fraction: Double(doneCount) / Double(totalFrames)
                    ))
                }
            }
            manifest.completedIndices = completed.sorted()
            try manifest.save(to: framesDir)
        } else {
            onProgress(ExportProgress(phase: "render", completedFrames: totalFrames, totalFrames: totalFrames, fps: 0, etaSeconds: 0, fraction: 1.0))
        }

        let elapsedMs = (CFAbsoluteTimeGetCurrent() - tStart) * 1000.0
        return (manifest, elapsedMs)
    }

    private func ensureExactPixelDimensions(_ image: CGImage, width: Int, height: Int, includeAlpha: Bool) -> CGImage {
        if image.width == width && image.height == height {
            return image
        }
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let alphaInfo: CGImageAlphaInfo = includeAlpha ? .premultipliedLast : .noneSkipLast
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: alphaInfo.rawValue
        ) else {
            return image
        }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage() ?? image
    }

    func setupOffscreenWebView(
        projectRoot: URL,
        files: [String: String],
        binaryAssets: [String: Data] = [:],
        resourceStamps: [String: String]? = nil,
        entry: String,
        width: Int,
        height: Int,
        transparent: Bool,
        viewport: StageViewBox? = nil,
        traceAttribute: String? = nil,
        three: ThreeProgram? = nil,
        noteMissing: ((String) -> Void)? = nil
    ) async throws {
        runtimeFailure = nil
        measuredDuration = nil
        let handler = MotifDraftSchemeHandler()
        handler.noteMissing = noteMissing
        self.schemeHandler = handler
        let cfg = WKWebViewConfiguration()
        cfg.setURLSchemeHandler(handler, forURLScheme: "motif")
        cfg.userContentController.add(self, name: "motifStage")
        guard let request = MotifHarnessBuilder.prepareRequest(
            scheme: handler, controller: cfg.userContentController,
            projectRoot: projectRoot, files: files, binaryAssets: binaryAssets,
            resourceStamps: resourceStamps, entry: entry, interactive: false, transparent: transparent, three: three
        ) else {
            throw CocoaError(.fileReadInvalidFileName, userInfo: [NSFilePathErrorKey: entry])
        }

        if let traceAttribute, ["html", "htm", "svg"].contains((entry as NSString).pathExtension.lowercased()) {
            // Only the isolated markup trace observes parsed nodes. Moving an
            // existing node keeps its reference. cloneNode / outerHTML can copy
            // the marker even if the previous owner is gone before the seek.
            let attribute = String(decoding: try JSONEncoder().encode(traceAttribute), as: UTF8.self)
            let observer = """
                (() => {
                  const attr = \(attribute), seen = new WeakSet(), owners = new Set();
                  const reused = globalThis[attr + '-reused'] = new Set();
                  new MutationObserver(records => {
                    for (const record of records) {
                      const stack = Array.from(record.addedNodes);
                      while (stack.length) {
                        const node = stack.pop();
                        if (node.nodeType !== Node.ELEMENT_NODE || seen.has(node)) continue;
                        seen.add(node);
                        const key = node.getAttribute(attr);
                        if (key) {
                          if (owners.has(key)) reused.add(key);
                          owners.add(key);
                        }
                        for (const child of node.children) stack.push(child);
                      }
                    }
                  }).observe(document, {childList: true, subtree: true});
                })();
                """
            cfg.userContentController.addUserScript(WKUserScript(source: observer, injectionTime: .atDocumentStart,
                                                                forMainFrameOnly: true))
        }

        // Keep the offscreen render window inside the active display coordinate space at near-zero alpha
        // so macOS WindowServer & WebKit never throttle compositing or stall `takeSnapshot` in headless hosts.
        let screenOrigin = NSScreen.main?.frame.origin ?? .zero
        let initW = viewport?.w ?? Double(width)
        let initH = viewport?.h ?? Double(height)
        guard initW.isFinite, initH.isFinite, initW > 0, initH > 0 else { throw CocoaError(.coderInvalidValue) }
        let size = NSSize(width: initW, height: initH)
        let wv = WKWebView(frame: NSRect(origin: .zero, size: size), configuration: cfg)
        wv.setValue(!transparent, forKey: "drawsBackground")
        // Keep the web view at its requested CSS size before author scripts run.
        // A window may be constrained to the display even for a 4K/8K sequence.
        // Detached WKWebViews stay at HAVE_NOTHING for native media.
        // An unordered host is sufficient for validation and provenance.
        if viewport == nil || files.values.contains(where: { $0.contains("<video") || $0.contains("<audio") }) {
            let win = NSWindow(
                contentRect: NSRect(origin: screenOrigin, size: NSSize(width: min(960, initW), height: min(540, initH))),
                styleMask: [.borderless], backing: .buffered, defer: false
            )
            win.isOpaque = !transparent
            win.backgroundColor = transparent ? .clear : .white
            win.alphaValue = 0.005
            win.ignoresMouseEvents = true
            win.canHide = false
            win.collectionBehavior = [.transient, .ignoresCycle]
            win.contentView?.addSubview(wv)
            if viewport == nil { win.orderBack(nil) }
            self.window = win
        }
        self.webView = wv

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            self.readyContinuation = cont
            wv.load(request)
            Task { @MainActor [weak self, weak wv] in
                try? await Task.sleep(for: .seconds(15))
                if let wv, self?.webView === wv, let pending = self?.readyContinuation {
                    self?.readyContinuation = nil
                    pending.resume(throwing: NSError(
                        domain: "MotifExport",
                        code: 504,
                        userInfo: [NSLocalizedDescriptionKey: "离屏渲染舞台加载超时（15s），请确认工程入口可正常运行"]
                    ))
                }
            }
        }
    }

    func teardown() {
        seeks.cancelAll()
        readyContinuation?.resume(throwing: CancellationError())
        readyContinuation = nil
        traceDocument = nil
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: "motifStage")
        window?.orderOut(nil)
        window?.contentView = nil
        webView = nil
        window = nil
        schemeHandler = nil
    }

    public func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
        if type == "ready" {
            guard readyContinuation != nil else { return }
            if let duration = body["duration"] as? Double, duration.isFinite, duration > 0 { measuredDuration = duration }
            readyContinuation?.resume()
            readyContinuation = nil
        } else if type == "error" {
            let msg = body["message"] as? String ?? "Unknown WebView render error"
            let error = NSError(domain: "MotifRuntime", code: 502, userInfo: [NSLocalizedDescriptionKey: msg])
            runtimeFailure = runtimeFailure ?? error
            readyContinuation?.resume(throwing: error)
            readyContinuation = nil
        }
    }
}

extension OffscreenWKRenderer {
    static func verificationError(_ reason: String) -> NSError {
        NSError(domain: "MotifRuntime", code: 504, userInfo: [
            NSLocalizedDescriptionKey: "候选对照未通过，已保留原稿。\(reason)"
        ])
    }

    /// Reconstruct the edited files from the declared UTF-16 patches. The base
    /// and the candidate are also loaded into separate, same-viewport pages.
    static func verifyRanges(_ plan: BridgeValidationPlan, files: [String: String]) throws {
        guard !plan.ranges.isEmpty else { return }
        let groups = Dictionary(grouping: plan.ranges, by: \.file)
        guard Set(groups.keys) == Set(plan.originals.keys) else { throw verificationError("变更文件超出计划") }
        for (file, edits) in groups {
            guard let source = plan.originals[file], let candidate = files[file] else {
                throw verificationError("缺少 \(file) 的原始版本")
            }
            let text = NSMutableString(string: source)
            var limit = text.length
            for edit in edits.sorted(by: { $0.start == $1.start ? $0.end > $1.end : $0.start > $1.start }) {
                guard edit.start >= 0, edit.start <= edit.end, edit.end <= limit else { throw verificationError("\(file) 的补丁范围重叠或越界") }
                let range = NSRange(location: edit.start, length: edit.end - edit.start)
                guard text.substring(with: range).utf8.elementsEqual(edit.before.utf8) else {
                    throw verificationError("\(file) 的原文已变化")
                }
                text.replaceCharacters(in: range, with: edit.after)
                limit = edit.start
            }
            guard (text as String).utf8.elementsEqual(candidate.utf8) else { throw verificationError("\(file) 含计划外差异") }
        }
    }

    /// Remove identical effects in order. Only the one authored effect selected
    /// by this command may change, and it may not retime a sibling property.
    static func effectsPreserved(_ lhs: RuntimeDOMLayerInput, _ rhs: RuntimeDOMLayerInput,
                                 changing motion: BridgeValidationPlan.Motion?, requireChange: Bool) -> Bool {
        func changed<T>(_ a: [T], _ b: [T], same: (T, T) -> Bool) -> ([T], [T]) {
            var i = 0, j = a.count, k = b.count
            while i < min(j,k), same(a[i],b[i]) { i += 1 }
            while j > i, k > i, same(a[j-1],b[k-1]) { j -= 1; k -= 1 }
            return (Array(a[i..<j]), Array(b[i..<k]))
        }
        func close(_ a: Double?, _ b: Double?) -> Bool {
            if let a, let b { return abs(a-b) < 0.0001 }
            return a == b
        }
        func countMatches(_ before: Int, _ after: Int, _ motion: BridgeValidationPlan.Motion) -> Bool {
            guard before <= 1, after <= 1 else { return false }
            if motion.creating { return before == 0 && after == 1 }
            if motion.action == "delete" { return before == 1 }
            return before == 1 && after == 1
        }
        let (oldSVG, newSVG) = changed(lhs.runtimeSMIL ?? [], rhs.runtimeSMIL ?? []) { a, b in
            a.tag == b.tag && a.attributes == b.attributes && close(a.duration,b.duration) &&
                close(a.time,b.time) && close(a.start,b.start)
        }
        if !oldSVG.isEmpty || !newSVG.isEmpty {
            guard let motion, motion.kind == "svgSMIL", countMatches(oldSVG.count,newSVG.count,motion) else { return false }
            for effect in oldSVG + newSVG {
                let key = effect.tag == "animatemotion" ? "transform" : effect.attributes["attributeName"]
                guard key == motion.property.components(separatedBy: ".").first else { return false }
                if let type = motion.component, (effect.tag == "animatemotion" ? "translate" : effect.attributes["type"] ?? "") != type {
                    return false
                }
            }
            if let a = oldSVG.first, let b = newSVG.first {
                var fields: Set<String> = ["values","from","to","by","keyTimes","keySplines","calcMode"]
                if motion.editableLength { fields.formUnion(["begin","dur"]) }
                guard a.tag == b.tag, close(a.time,b.time),
                      a.attributes.filter({ !fields.contains($0.key) }) == b.attributes.filter({ !fields.contains($0.key) }),
                      motion.editableLength || close(a.duration,b.duration) && close(a.start,b.start) else { return false }
            }
        }
        let sameOwner: (RuntimeAnimation, RuntimeAnimation) -> Bool = { a, b in
            a.kind == b.kind && a.name == b.name && a.id == b.id && a.playbackRate == b.playbackRate &&
                a.playState == b.playState && a.composite == b.composite
        }
        let (old, new) = changed(lhs.runtimeAnimations, rhs.runtimeAnimations) { a, b in
            sameOwner(a,b) && a.computedTiming == b.computedTiming && a.keyframes == b.keyframes
        }
        if old.isEmpty && new.isEmpty {
            if requireChange, let motion, motion.kind != "jsKeyframes" {
                return !oldSVG.isEmpty || !newSVG.isEmpty
            }
            return true
        }
        guard let motion, ["waapi","cssKeyframes"].contains(motion.kind), countMatches(old.count,new.count,motion) else { return false }
        func authorized(_ key: String) -> Bool {
            if motion.property == "border-radius", key.hasPrefix("border"), key.hasSuffix("Radius") { return true }
            let name = key.flatMap { $0.isUppercase ? Array("-" + $0.lowercased()) : [$0] }
            return String(name) == motion.property
        }
        for effect in old + new {
            guard effect.kind == (motion.kind == "waapi" ? "Animation" : "CSSAnimation"),
                  motion.name == nil || motion.name == effect.name, motion.id == nil || motion.id == effect.id else { return false }
        }
        func otherStops(_ list: [RuntimeAnimation]) -> [RuntimeAnimation.Keyframe] {
            list.flatMap { animation in
                animation.keyframes.compactMap { frame in frame.excluding(authorized) }
            }
        }
        guard otherStops(old) == otherStops(new) else { return false }
        if let a = old.first, let b = new.first {
            guard sameOwner(a,b), motion.editableLength || a.computedTiming == b.computedTiming else { return false }
        }
        return true
    }

    static func compare(_ base: RuntimeFrameInput, _ result: RuntimeFrameInput,
                        bound: [RuntimeDOMLayerInput]?, plan: BridgeValidationPlan, time: Double, baseTime: Double) throws {
        let outside = plan.window.map { time < $0.start || time >= $0.end } ?? false
        let structural = plan.structural && !outside
        guard abs(base.time - baseTime) < 0.0001, abs(result.time - time) < 0.0001,
              base.projection.viewport == result.projection.viewport, base.rootTag == result.rootTag,
              base.rootID == result.rootID, base.rootAttributes == result.rootAttributes, base.viewBox == result.viewBox else {
            throw verificationError("\(time) 秒时的文档根、时钟或视口变化")
        }
        func flatten(_ nodes: [RuntimeDOMLayerInput]) -> [RuntimeDOMLayerInput] {
            nodes.flatMap { [$0] + flatten($0.children) }
        }
        let old = flatten(bound ?? base.inputs), new = flatten(result.inputs)
        let beforeIDs = Dictionary(grouping: old.compactMap(\.domId), by: { $0 })
        let afterIDs = Dictionary(grouping: new.filter { $0.domId != nil }, by: { $0.domId ?? "" })
        let afterPaths = Dictionary(grouping: new, by: { $0.elementPath ?? [] })
        func owner(of node: RuntimeDOMLayerInput) -> BridgeValidationPlan.Target? {
            guard !outside else { return nil }
            return plan.targets.first { owner in
                guard time == plan.observedAt else {
                    guard let expected = owner.origin, let hit = node.bindingOrigin, hit.index == expected.index,
                          hit.revision == expected.revision, hit.callsiteIndices == expected.callsiteIndices,
                          hit.placementIndex == expected.placementIndex,
                          hit.iterationIndex == expected.iterationIndex, hit.keyAttribute == expected.keyAttribute else { return false }
                    if let key = hit.keyAttribute { return node.svgAttrs?[key] == owner.memberKey }
                    return hit.iterationIndex != nil || hit.memberIndex == expected.memberIndex
                }
                if let id = owner.id, beforeIDs[id]?.count == 1 { return node.domId == id }
                return owner.tag == node.tag && owner.path != nil && node.elementPath == owner.path
            }
        }
        let paths = old.filter { owner(of: $0) != nil }.compactMap(\.elementPath)
        let configuring = structural && plan.operation == "asset.configure"
        if configuring {
            guard paths.count == 1, let path = paths.first, let id = plan.targets.first?.id,
                  beforeIDs[id]?.count == 1, afterIDs[id]?.count == 1,
                  afterIDs[id]?.first?.elementPath == path else { throw verificationError("生成器实例发生变化") }
        }
        let permitted = Set(plan.properties)
        let converting = plan.operation == "vector.replacePath" && permitted.contains("width")
        if !structural && old.count != new.count {
            throw verificationError("\(time) 秒时对象数量从 \(old.count) 变为 \(new.count)")
        }
        if let created = plan.createdId, outside, afterIDs[created]?.count != beforeIDs[created]?.count {
            throw verificationError("新增的 \(created) 超出指定时间范围")
        }
        if structural, let created = plan.createdId, time == plan.observedAt || plan.operation == "asset.place" {
            guard let added = afterIDs[created], added.count == 1, beforeIDs[created] == nil else {
                throw verificationError("新增对象没有在画面中独立出现")
            }
            if let container = plan.containerPath, added[0].elementPath?.dropLast() != container[...] {
                throw verificationError("图形没有插入指定父级")
            }
        }
        let deleting = plan.operation == "layer.delete" || plan.operation == "vector.booleanOp" && !plan.keepOriginals
        let ungrouping = plan.operation == "layer.ungroup"
        var indexes: [[Int]: Int] = [:]
        for (index, node) in new.enumerated() {
            guard let address = node.elementPath, indexes.updateValue(index, forKey: address) == nil else {
                throw verificationError("候选画面含重复或缺失的节点位置")
            }
        }
        var matched = Set<[Int]>()
        var removed = 0, duplicates = 0, lastPeer = -1
        for node in old {
            let path = node.elementPath ?? []
            let selected = owner(of: node)
            let target = selected != nil
            let child = paths.contains { path.count > $0.count && path.starts(with: $0) }
            let ancestor = paths.contains { $0.count > path.count && $0.starts(with: path) }
            let label = node.domId ?? "\(node.tag) \(path)"
            func failure(_ key: String) -> NSError {
                verificationError("\(time) 秒，\(label) 的 \(key) 发生计划外变化")
            }
            func verifyUses(_ uses: [RuntimeSVGUse]) throws {
                guard let selected, !uses.isEmpty else { return }
                var approved = selected.approvedUses ?? []
                for use in uses {
                    guard let index = approved.firstIndex(of: use) else {
                        throw failure("未确认的 SVG 引用 #\(use.fragment) → \(use.owner.isEmpty ? "use" : use.owner)")
                    }
                    approved.remove(at: index)
                }
            }
            guard let left = node.runtimeToken.flatMap({ base.declarations?[$0] }) else { throw failure("原有声明") }
            if !structural || deleting || ungrouping || configuring { try verifyUses(left.uses) }
            if configuring && child {
                guard left.uses.isEmpty else { throw failure("成员的共享引用") }
                removed += 1
                continue
            }
            if structural && (target || child) {
                if deleting || (target && ungrouping) { removed += 1; continue }
                if plan.operation == "layer.duplicate" { duplicates += 1 }
            }
            let paired: RuntimeDOMLayerInput?
            if let paint = plan.paintOrder, time == plan.observedAt, paint.path == path {
                guard target, let destination = afterPaths[paint.destination], destination.count == 1,
                      destination[0].elementPath != node.elementPath else { throw failure("预期绘制位置") }
                paired = destination.first
            } else if configuring {
                paired = afterPaths[path]?.first
            } else if structural, let id = node.domId, beforeIDs[id]?.count == 1, afterIDs[id]?.count == 1 {
                paired = afterIDs[id]?.first
            } else if structural {
                // A structural operation can renumber siblings. An unmatched
                // anonymous sibling must still occur with its own attributes.
                paired = new.first { candidate in
                    candidate.tag == node.tag && candidate.domId == node.domId && candidate.svgAttrs == node.svgAttrs &&
                        candidate.textContent == node.textContent && !matched.contains(candidate.elementPath ?? [])
                }
            } else {
                paired = afterPaths[path]?.first
            }
            guard let peer = paired, matched.insert(peer.elementPath ?? []).inserted,
                  node.domId == peer.domId, node.namespaceURI == peer.namespaceURI,
                  node.tag == peer.tag || (target && converting && peer.tag == "path") else { throw failure("实例或层级") }
            if structural, !target, !child, let address = peer.elementPath, let order = indexes[address] {
                guard order > lastPeer else { throw failure("其他对象的相对顺序") }
                lastPeer = order
            }
            let allowed = target || child ? permitted : []
            func check(_ a: [String: String], _ b: [String: String], markup: Bool) throws {
                for key in Set(a.keys).union(b.keys) where a[key] != b[key] {
                    if (!markup || target) && allowed.contains(key) {
                        if target && plan.motion?.preserveMotion == true {
                            if let lhs = a[key].flatMap(Double.init), let rhs = b[key].flatMap(Double.init),
                               lhs.isFinite && rhs.isFinite && abs(lhs - rhs) < 0.0000001 { continue }
                            throw failure("插帧改变了原有的 \(key) 插值")
                        }
                        continue
                    }
                    // Subtracting different shot origins can change the last
                    // bits of an otherwise identical numeric local sample.
                    if plan.operation == "timeline.reorderShots",
                       let lhs = a[key].flatMap(Double.init), let rhs = b[key].flatMap(Double.init),
                       lhs.isFinite, rhs.isFinite,
                       abs(lhs - rhs) <= 8 * max(lhs.ulp, rhs.ulp, baseTime.ulp, time.ulp) { continue }
                    if markup && structural && ungrouping && child &&
                        ["transform", "fill", "stroke", "font-family", "font-size", "stroke-width"].contains(key) { continue }
                    if markup && target && key == "class" && plan.selectorClass != nil && b[key] == plan.selectorClass { continue }
                    if !markup && key == "transform-origin" && (ancestor || !allowed.isDisjoint(with: ["transform","width","height","d"])) { continue }
                    throw failure(key)
                }
            }
            guard let right = peer.runtimeToken.flatMap({ result.declarations?[$0] }) else { throw failure("候选声明") }
            if !structural { try verifyUses(right.uses) }
            if structural && plan.operation == "layer.reorder" && left.uses != right.uses { throw failure("SVG 引用") }
            try check(left.attributes, right.attributes, markup: true)
            try check(left.inlineStyle, right.inlineStyle, markup: true)
            try check(node.computedStyles, peer.computedStyles, markup: false)
            guard left.text == right.text && node.textContent == peer.textContent else { throw failure("文本") }
            if allowed.isDisjoint(with: ["transform", "translate"]) && !ancestor && !(target && converting) {
                if let a = node.svgWorldMatrix, let b = peer.svgWorldMatrix {
                    if a.count != b.count || !zip(a,b).allSatisfy({ abs($0 - $1) < 0.001 + abs($1) * 0.00001 }) {
                        throw failure("世界矩阵")
                    }
                } else if node.svgWorldMatrix != peer.svgWorldMatrix { throw failure("坐标系") }
            }
            guard effectsPreserved(node, peer, changing: target ? plan.motion : nil,
                                   requireChange: target && time == plan.observedAt) else {
                throw failure("动画、其他属性的缓动或局部时钟")
            }
        }
        if structural {
            var expected = old.count - removed + duplicates
            switch plan.operation {
            case "layer.group": if !paths.isEmpty { expected += 1 }
            case "layer.create", "asset.importImage", "vector.createShape", "vector.booleanOp":
                if plan.createdId.flatMap({ afterIDs[$0] }) != nil { expected += 1 }
            case "asset.configure":
                if let path = paths.first {
                    expected += new.filter { ($0.elementPath?.count ?? 0) > path.count && $0.elementPath?.starts(with: path) == true }.count
                }
            case "vector.importSVG", "asset.place":
                if let id = plan.createdId, let root = afterIDs[id]?.first?.elementPath {
                    expected += new.filter { $0.elementPath?.starts(with: root) == true }.count
                }
            default: break
            }
            if expected != new.count {
                throw verificationError("\(time) 秒，\(plan.operation) 预期 \(expected) 个对象，实际 \(new.count) 个")
            }
        }
    }
}

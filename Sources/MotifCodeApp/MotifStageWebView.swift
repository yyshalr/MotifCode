import AppKit
import Foundation
import MotifCore
import SwiftUI
import WebKit

/// Live WKWebView canvas hosting the project animation via motif://work/ in-memory draft protocol.
public struct MotifStageWebView: NSViewRepresentable {
    let store: WorkbenchStore

    public func makeCoordinator() -> Coordinator {
        Coordinator(store: store)
    }

    public func makeNSView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.setURLSchemeHandler(context.coordinator.schemeHandler, forURLScheme: "motif")
        cfg.userContentController.add(context.coordinator, name: "motifStage")
        cfg.preferences.setValue(true, forKey: "developerExtrasEnabled")

        let webView = WKWebView(frame: .zero, configuration: cfg)
        webView.setValue(false, forKey: "drawsBackground")
        context.coordinator.attach(webView: webView)
        return webView
    }

    public func updateNSView(_ webView: WKWebView, context: Context) {
        context.coordinator.syncIfNeeded(stageVersion: store.stageVersion)
    }

    public static func dismantleNSView(_ webView: WKWebView, coordinator: Coordinator) {
        coordinator.detach()
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "motifStage")
    }

    @MainActor
    public final class Coordinator: NSObject, WKScriptMessageHandler {
        let store: WorkbenchStore
        let schemeHandler = MotifDraftSchemeHandler()
        weak var webView: WKWebView?
        private let seeks = StageSeekRequests()
        private var loadedVersion: Int = -1
        private var loadedRevision: String?
        private var lookup: Task<BridgeWorkspaceSnapshot?, Never>?
        private var viewportRefresh: Task<Void, Never>?
        private var latestViewport: CGSize?

        init(store: WorkbenchStore) {
            self.store = store
        }

        private func canvasHits(_ raw: [[String: Any]]) -> [CanvasHitCandidate] {
            raw.compactMap { item in
                guard let path = item["elementPath"] as? [Int], let token = item["runtimeToken"] as? String else { return nil }
                return CanvasHitCandidate(elementPath: path, runtimeToken: token)
            }
        }

        func attach(webView: WKWebView) {
            self.webView = webView
            store.onStageRequests = { [weak self] revision in
                guard let self, revision == loadedRevision, loadedVersion == store.stageVersion else { return DocumentRequests() }
                return schemeHandler.requests
            }
            store.onStageSeek = { [weak self] t in
                guard let self, let wv = self.webView else { throw CancellationError() }
                try await self.seeks.seek(t, in: wv)
            }
            store.threeView.render = { [weak self] view in
                guard let self, let wv = self.webView, self.loadedVersion == store.stageVersion else {
                    throw CancellationError()
                }
                let encoded = try JSONEncoder().encode(view)
                guard let png = try await wv.callAsyncJavaScript(
                    "return window[Symbol.for('motif.scene.three')].observe(JSON.parse(input))",
                    arguments: ["input": String(decoding: encoded, as: UTF8.self)], contentWorld: .page
                ) as? String, let data = Data(base64Encoded: png), let image = NSImage(data: data) else {
                    throw SourceBridgeError.invalidResponse
                }
                return image
            }
            store.onStageInspectLayers = { [weak self] in
                guard let wv = self?.webView else { return nil }
                return try? await OffscreenWKRenderer.inspectFrame(in: wv)
            }
            store.onStagePreviewStructure = { [weak self] command in
                guard let wv = self?.webView, let data = try? JSONEncoder().encode(command),
                      let reply = try? await wv.callAsyncJavaScript(
                        "return window.__motifPreviewStructure(JSON.parse(command))",
                        arguments: ["command": String(decoding: data, as: UTF8.self)], contentWorld: .page
                      ) as? [String: Any] else { return (false, nil) }
                return (reply["ok"] as? Bool == true, reply["reason"] as? String)
            }
            store.onStagePreviewProperties = { [weak self] token, values in
                guard let wv = self?.webView else { return false }
                return (try? await wv.callAsyncJavaScript(
                    "return window.__motifPreviewProperties(token, values)",
                    arguments: ["token": token, "values": values], contentWorld: .page
                ) as? Bool) == true
            }
            store.onStageLiveTransform = { [weak self] _, delta, token in
                guard let wv = self?.webView, let token,
                      let data = try? JSONEncoder().encode(delta) else { return false }
                return (try? await wv.callAsyncJavaScript("return window.__motifLiveTransform(token, JSON.parse(delta))",
                    arguments: ["token": token, "delta": String(decoding: data, as: UTF8.self)], contentWorld: .page) as? Bool) == true
            }
            store.onStageApplyVisibilityPlan = { [weak self] plan in
                guard let wv = self?.webView else { throw CancellationError() }
                let data = try JSONEncoder().encode(plan)
                let json = String(decoding: data, as: UTF8.self)
                guard try await wv.evaluateJavaScript("window.__motifApplyVisibilityPlan(\(json))") as? Bool == true else {
                    throw SourceBridgeError.invalidResponse
                }
            }
            store.onStageHitTestStack = { [weak self] normX, normY in
                guard let self, let wv = self.webView else { return [] }
                var view = "null"
                if let free = store.threeView.independent, let bytes = try? JSONEncoder().encode(free) {
                    view = String(decoding: bytes, as: UTF8.self)
                }
                guard let hits = try? await wv.callAsyncJavaScript(
                    "return window.__motifHitTestStack(x,y,JSON.parse(view))",
                    arguments: ["x":normX,"y":normY,"view":view], contentWorld:.page) as? [[String: Any]]
                else { return [] }
                return self.canvasHits(hits)
            }
            store.onStageInspectRuntimeNodes = { [weak self] targets in
                guard let self, let wv = self.webView else { return nil }
                guard let reqData = try? JSONEncoder().encode(targets) else { return nil }
                let reqJSON = String(decoding: reqData, as: UTF8.self)
                guard let jsonStr = try? await wv.evaluateJavaScript("JSON.stringify(window.__motifInspectRuntimeNodes ? window.__motifInspectRuntimeNodes(\(reqJSON)) : null)") as? String,
                      let data = jsonStr.data(using: .utf8),
                      let decoded = try? JSONDecoder().decode(RuntimeDOMInspectionReport.self, from: data) else {
                    return nil
                }
                return decoded
            }
            store.onStagePreviewCompositing = { [weak self] _, comp, token in
                guard let wv = self?.webView, let token else { return false }
                var value: Any = NSNull()
                if let comp {
                    value = ["opacity": comp.opacity, "blendMode": comp.blendMode == .passThrough ? "passThrough" : comp.blendMode.cssValue,
                             "maskRef": comp.maskRef as Any? ?? NSNull(), "clipPathRef": comp.clipPathRef as Any? ?? NSNull()] as [String: Any]
                }
                return (try? await wv.callAsyncJavaScript("return window.__motifPreviewCompositing(token, comp)",
                    arguments: ["token": token, "comp": value], contentWorld: .page) as? Bool) == true
            }
            store.onStageInspectDefs = { [weak self] in
                guard let wv = self?.webView,
                      let dict = try? await wv.evaluateJavaScript("window.__motifInspectDefs ? window.__motifInspectDefs() : {masks:[],clipPaths:[],gradients:[],patterns:[],filters:[]}") as? [String: Any] else {
                    return StageDefsCatalog()
                }
                return StageDefsCatalog(
                    masks: dict["masks"] as? [String] ?? [],
                    clipPaths: dict["clipPaths"] as? [String] ?? [],
                    gradients: dict["gradients"] as? [String] ?? [],
                    patterns: dict["patterns"] as? [String] ?? [],
                    filters: dict["filters"] as? [String] ?? []
                )
            }
            store.onStageReadLayerStyle = { [weak self] _, token in
                guard let wv = self?.webView, let token,
                      let dict = try? await wv.callAsyncJavaScript("return window.__motifReadLayerStyle(token)",
                        arguments: ["token": token], contentWorld: .page) as? [String: Any] else { return nil }
                return (dict["attrs"] as? [String: String] ?? [:], dict["computed"] as? [String: String] ?? [:])
            }
            store.onStageReadPath = { [weak self] _, token in
                guard let wv = self?.webView, let token,
                      let json = try? await wv.callAsyncJavaScript("return JSON.stringify(window.__motifReadPath(token))",
                        arguments: ["token": token], contentWorld: .page) as? String else { return nil }
                return try? JSONDecoder().decode(StagePathSnapshot.self, from: Data(json.utf8))
            }
            store.onStagePreviewPath = { [weak self] _, pathD, token in
                guard let wv = self?.webView, let token else { return false }
                return (try? await wv.callAsyncJavaScript("return window.__motifPreviewPath(token, d)",
                    arguments: ["token": token, "d": pathD], contentWorld: .page) as? Bool) == true
            }
            store.onStageClearPathPreview = { [weak self] token in
                _ = try? await self?.webView?.callAsyncJavaScript("return window.__motifClearPathPreview?.(token)",
                    arguments: ["token": token], in: nil, contentWorld: .page)
            }
            store.onStageCaptureSnapshot = { [weak self] in
                guard let wv = self?.webView, wv.bounds.width > 1, wv.bounds.height > 1 else { return nil }
                let cfg = WKSnapshotConfiguration()
                cfg.rect = wv.bounds
                return try? await wv.takeSnapshot(configuration: cfg)
            }
            syncIfNeeded(stageVersion: store.stageVersion)
        }

        func detach() {
            seeks.cancelAll()
            viewportRefresh?.cancel()
            webView?.stopLoading()
            webView = nil
        }

        func syncIfNeeded(stageVersion: Int) {
            guard stageVersion != loadedVersion, stageVersion > 0, let webView else { return }
            viewportRefresh?.cancel()
            seeks.cancelAll()
            loadedVersion = stageVersion
            loadedRevision = store.draft.revision
            schemeHandler.resolveMissing = nil
            if store.draft.single {
                schemeHandler.resolveMissing = { [weak self] path in
                    guard let self else { return nil }
                    let preceding = lookup
                    let request = Task { @MainActor [weak self] () -> BridgeWorkspaceSnapshot? in
                        _ = await preceding?.value
                        guard let self, stageVersion == loadedVersion, let revision = loadedRevision else { return nil }
                        let snapshot = await store.requestStageResource(path, stage: stageVersion, revision: revision)
                        if let snapshot, stageVersion == loadedVersion { loadedRevision = snapshot.revision }
                        return snapshot
                    }
                    lookup = request
                    return await request.value
                }
            }
            latestViewport = nil
            guard store.projectRoot != nil else {
                webView.stopLoading()
                webView.configuration.userContentController.removeAllUserScripts()
                schemeHandler.configure(projectRoot: nil, files: [:], harnessHTML: "")
                webView.loadHTMLString("", baseURL: nil)
                return
            }
            guard let request = MotifHarnessBuilder.prepareRequest(
                scheme: schemeHandler, controller: webView.configuration.userContentController,
                projectRoot: store.projectRoot, files: store.files, binaryAssets: store.memoryBinaryAssets,
                resourceStamps: store.draft.resourceStamps, entry: store.entry, interactive: true, transparent: false, stageVersion: stageVersion,
                three: store.draft.three
            ) else { return }
            webView.load(request)
        }

        private func scheduleViewportRefresh(scrolled: Bool = false) {
            viewportRefresh?.cancel()
            let version = loadedVersion
            viewportRefresh = Task { @MainActor [weak self] in
                // Coalesce live window resizing before starting another origin trace.
                try? await Task.sleep(for: .milliseconds(100))
                guard let self, !Task.isCancelled, store.stageVersion == version, !store.isPlaying,
                      let size = latestViewport, let box = store.documentViewport,
                      scrolled || size.width != box.w || size.height != box.h else { return }
                viewportRefresh = nil
                await store.refreshRuntimeLayers(reapplyStageState: true)
                if store.stageVersion == version, size != latestViewport { scheduleViewportRefresh() }
            }
        }

        public func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
            guard body["stageVersion"] as? Int == loadedVersion, loadedVersion == store.stageVersion,
                  message.frameInfo.isMainFrame, message.frameInfo.request.url == webView?.url else { return }
            if type == "ready" {
                let duration = body["duration"] as? Double ?? 10.0
                let rawCuts = body["cuts"] as? [[String: Any]] ?? []
                let palette = ["#7966E9", "#8F7CEB", "#A86BD9", "#6E85E8", "#5EA6D8", "#9D7BE0"]
                let cuts: [AuthorCue] = rawCuts.enumerated().compactMap { idx, item in
                    guard let start = item["start"] as? Double, let end = item["end"] as? Double,
                          start.isFinite, end.isFinite, start >= 0, end > start else { return nil }
                    return AuthorCue(id: item["id"] as? String ?? "cue-\(idx)",
                                     label: item["label"] as? String ?? "段落 \(idx + 1)",
                                     start: start, end: end, colorHex: palette[idx % palette.count])
                }
                let rawMarkers = body["markers"] as? [[String: Any]] ?? []
                let markers: [TimelineMarker] = rawMarkers.compactMap { item in
                    guard let id = item["id"] as? String,
                          let time = item["time"] as? Double,
                          let label = item["label"] as? String else { return nil }
                    let kindStr = item["kind"] as? String ?? "section"
                    let kind: MarkerKind = kindStr == "lyric" ? .lyric : (kindStr == "beat" ? .beat : .section)
                    return TimelineMarker(id: id, time: time, endTime: item["endTime"] as? Double, label: label, kind: kind)
                }
                var parsedVB: StageViewBox? = nil
                if let vbDict = body["viewBox"] as? [String: Any],
                   let w = vbDict["w"] as? Double, let h = vbDict["h"] as? Double, w > 0, h > 0 {
                    parsedVB = StageViewBox(
                        x: vbDict["x"] as? Double ?? 0,
                        y: vbDict["y"] as? Double ?? 0,
                        w: w,
                        h: h
                    )
                }
                let version = loadedVersion
                Task { @MainActor in
                    guard self.store.stageVersion == version, self.loadedRevision == self.store.draft.revision else { return }
                    await store.handleStageReady(duration: duration, cuts: cuts, markers: markers, viewBox: parsedVB)
                    // SwiftUI may fit the viewBox while the initial trace is in flight.
                    if store.stageVersion == version, latestViewport != nil { scheduleViewportRefresh() }
                }
            } else if type == "viewportChanged",
                      let width = body["width"] as? Double, let height = body["height"] as? Double,
                      width > 0, height > 0 {
                latestViewport = CGSize(width: width, height: height)
                scheduleViewportRefresh(scrolled: body["scrolled"] as? Bool == true)
            } else if type == "canvasHit", store.hasCurrentRuntimeFrame {
                let altKey = body["altKey"] as? Bool ?? false
                let rawCandidates = body["candidates"] as? [[String: Any]] ?? []
                let candidates = canvasHits(rawCandidates)
                _ = store.handleCanvasHit(candidates: candidates, altKey: altKey)
            } else if type == "error" {
                let msg = body["message"] as? String ?? "WebView 运行错误"
                store.recordDiagnostic(level: "error", source: "stage", message: msg)
                store.errorBanner = msg
            }
        }
    }
}

/// Interactive Stage Canvas wrapping WKWebView (or lightweight vector mock in Xcode Previews) with
/// true viewBox-accurate selection boxes, multi-selection, live move/scale/rotate handles,
/// CTM-projected vector anchor editing, viewport zoom/pan, and A/B compare overlay.
public struct StageCanvasView: View {
    @Bindable var store: WorkbenchStore
    var showEditOverlay: Bool = true
    @State private var dragStartOffset: CGSize = .zero
    @State private var pendingCommitOffset: CGSize = .zero
    @State private var isDraggingObject = false
    @State private var liveScaleFactor: Double = 1.0
    @State private var isScalingObject = false
    @State private var liveRotationDeg: Double = 0.0
    @State private var isRotatingObject = false
    @State private var shapeDragStart: CGPoint?
    @State private var shapeDragCurrent: CGPoint?
    @State private var freehandPoints: [VectorPoint2D] = []
    private struct VectorDrag {
        let session: UUID
        let subpath: Int
        let anchor: Int
        let outgoing: Bool?
        let base: VectorPath
        var preview: VectorPath
        var committing = false
    }
    @State private var vectorDrag: VectorDrag?
    @State private var panDragBase: CGSize?

    public var body: some View {
        GeometryReader { geo in
            let vb = store.stageViewBox
            let aspect = max(0.2, min(5.0, CGFloat(vb.w / vb.h)))
            let hasToolRail = showEditOverlay && (store.projectRoot != nil || store.isPreviewMock)
            let railInset: CGFloat = hasToolRail ? 54 : 0
            let fitBounds = CGSize(
                width: max(200, geo.size.width - railInset - 16),
                height: max(140, geo.size.height - 56)
            )
            let baseSize = fitAspect(in: fitBounds, aspect: aspect)
            let stageSize = CGSize(
                width: baseSize.width * store.stageZoom,
                height: baseSize.height * store.stageZoom
            )

            ZStack {
                MotifTheme.canvasBackdrop.ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture {
                        if showEditOverlay && store.activeTool == .select {
                            store.selectLayer(nil, jumpToSource: false, expandAndScroll: false)
                        }
                    }

                // Central composition canvas scaled by true viewBox aspect ratio + viewport zoom/pan
                ZStack {
                    if store.isPreviewMock {
                        #if DEBUG
                        MockPreviewStageCanvas(store: store)
                        #endif
                    } else if store.projectRoot != nil {
                        MotifStageWebView(store: store)
                    } else {
                        emptyProjectHero
                    }

                    if let preview = store.timelinePreview.image, store.timelinePreview.isCurrent(store) {
                        Image(nsImage: preview).resizable()
                            .background(.white)
                            .overlay(alignment: .topLeading) {
                                Text("时间预览").font(.caption).padding(5).background(.thinMaterial, in: Capsule()).padding(8)
                            }
                            .allowsHitTesting(false)
                            .zIndex(1)
                    }

                    // A/B Comparison Overlay
                    if store.abMode != .single, let baseline = store.baselineSnapshot {
                        abComparisonOverlay(baseline: baseline, size: stageSize)
                    }

                    if showEditOverlay, !store.isPlaying, let image = store.threeView.preview {
                        FreeCameraSurface(store: store, image: image)
                    }
                    if showEditOverlay, store.threeView.scene == nil, store.hasCurrentRuntimeFrame,
                       let canvas = canvasProjection(size: stageSize) {
                        if store.showSelectionBounds, store.selectedLayerIds.count > 1 {
                            multiSelectionOutlines(canvas: canvas)
                        }
                        if store.activeTool == .select || store.activeTool == .directSelect {
                            if store.showSelectionBounds, let selected = store.selectedLayer, let rect = selected.rect {
                                selectionOverlay(layer: selected, rect: rect, canvas: canvas)
                                    .id(store.canvasBinding)
                            }
                        } else {
                            drawingCanvasOverlay(canvas: canvas)
                                .id(store.canvasBinding)
                        }
                    }
                }
                .frame(width: stageSize.width, height: stageSize.height)
                .overlay {
                    if showEditOverlay, store.projectRoot != nil, store.isPlaying || store.threeView.preview == nil {
                        CanvasMenuSurface(store: store)
                    }
                }
                .background(Color.white)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(MotifTheme.hairline, lineWidth: 1)
                )
                .shadow(color: Color(red: 0.22, green: 0.18, blue: 0.42).opacity(0.10), radius: 22, y: 8)
                .offset(x: store.stagePanOffset.width + railInset / 2, y: store.stagePanOffset.height)

                if showEditOverlay, !store.isPlaying, store.threeView.scene != nil || store.threeView.warning != nil {
                    VStack {
                        ThreeCameraTools(store: store)
                            .disabled(!store.hasCurrentRuntimeFrame)
                            .padding(.top, 10)
                        Spacer()
                    }
                }
                // Keep the same canvas framing while changing the active toolset.
                if showEditOverlay && store.threeView.scene == nil && (store.projectRoot != nil || store.isPreviewMock) {
                    HStack {
                        DrawingToolbarView(store: store, compact: geo.size.height < 270)
                            .padding(.leading, 12)
                        Spacer()
                    }
                }

                // Contextual tool options pill at top-center of canvas
                if showEditOverlay, store.threeView.scene == nil, store.activeTool != .select {
                    VStack {
                        DrawingToolContextBar(store: store)
                            .padding(.top, 10)
                        Spacer()
                    }
                    .allowsHitTesting(true)
                }

                // Compact Viewport Zoom & Status HUD (bottom-right of canvas)
                if showEditOverlay && (store.projectRoot != nil || store.isPreviewMock) {
                    VStack {
                        Spacer()
                        HStack {
                            // Subtle live status toast on bottom-left of canvas
                            if !store.statusMessage.isEmpty {
                                Text(store.statusMessage)
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(MotifTheme.inkSecondary)
                                    .lineLimit(1)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 4)
                                    .motifCapsuleGlass()
                                    .allowsHitTesting(false)
                            }
                            Spacer()
                            viewportZoomHUD
                        }
                        .padding(.leading, geo.size.height < 340 ? railInset : 0)
                        .padding(.horizontal, 12)
                        .padding(.bottom, 10)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
        }
        // Receive the initiating press even when the canvas is activating its window.
        .allowsWindowActivationEvents()
        .onChange(of: store.vectorSessionID) { _, _ in vectorDrag = nil }
        .onChange(of: store.canvasBinding) { previous, _ in
            if isDraggingObject || isRotatingObject || isScalingObject { store.cancelLiveDrag(previous) }
            isDraggingObject = false
            isRotatingObject = false
            isScalingObject = false
            liveScaleFactor = 1
            liveRotationDeg = 0
            dragStartOffset = .zero
            pendingCommitOffset = .zero
            shapeDragStart = nil
            shapeDragCurrent = nil
            freehandPoints = []
            store.cancelPenPress()
        }
    }

    private var viewportZoomHUD: some View {
        HStack(spacing: 5) {
            Button {
                withAnimation(.easeOut(duration: 0.14)) {
                    store.stageZoom = max(0.25, (store.stageZoom / 1.25 * 20).rounded() / 20)
                }
            } label: {
                Image(systemName: "minus")
                    .font(.system(size: 9.5, weight: .semibold))
                    .frame(width: 18, height: 18)
            }
            .buttonStyle(.plain)
            .help("缩小画布")

            Button {
                withAnimation(.easeOut(duration: 0.16)) {
                    store.resetStageViewport()
                }
            } label: {
                Text("\(Int((store.stageZoom * 100).rounded()))%")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(MotifTheme.inkPrimary)
                    .frame(minWidth: 38)
            }
            .buttonStyle(.plain)
            .help("重置画布视图至适应窗口 (⌘0)")

            Button {
                withAnimation(.easeOut(duration: 0.14)) {
                    store.stageZoom = min(4.0, (store.stageZoom * 1.25 * 20).rounded() / 20)
                }
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 9.5, weight: .semibold))
                    .frame(width: 18, height: 18)
            }
            .buttonStyle(.plain)
            .help("放大画布")

            if store.stagePanOffset != .zero || abs(store.stageZoom - 1.0) > 0.01 {
                Divider().frame(height: 11)
                Button {
                    withAnimation(.easeOut(duration: 0.16)) {
                        store.resetStageViewport()
                    }
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(MotifTheme.accent)
                }
                .buttonStyle(.plain)
                .help("适应画布")
            }
        }
        .foregroundStyle(MotifTheme.inkSecondary)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .motifCapsuleGlass()
    }

    private func fitAspect(in container: CGSize, aspect: CGFloat) -> CGSize {
        let leadingReserve: CGFloat = showEditOverlay ? 64 : 24
        let padW = max(200, container.width - leadingReserve - 28)
        let padH = max(140, container.height - 64)
        if padW / padH > aspect {
            return CGSize(width: padH * aspect, height: padH)
        }
        return CGSize(width: padW, height: padW / aspect)
    }

    private var emptyProjectHero: some View {
        VStack(spacing: 16) {
            Image(systemName: "sparkles.rectangle.stack")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(MotifTheme.accent)

            VStack(spacing: 4) {
                Text("Motif Code")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(MotifTheme.inkPrimary)
                Text("源码优先的可视化动画工作台 · HTML / SVG / JavaScript / CSS")
                    .font(.system(size: 12.5))
                    .foregroundStyle(MotifTheme.inkSecondary)
            }

            HStack(spacing: 10) {
                Button {
                    store.createNewProjectPanel()
                } label: {
                    Label("新建标准工程", systemImage: "plus.rectangle.on.folder")
                        .font(.system(size: 12, weight: .semibold))
                }
                .buttonStyle(.borderedProminent)
                .tint(MotifTheme.accent)

                Button {
                    store.openProjectPanel()
                } label: {
                    Label("打开工程文件夹 / HTML…", systemImage: "folder")
                        .font(.system(size: 12, weight: .medium))
                }
                .buttonStyle(.bordered)
            }

            if !store.recentProjects.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("最近打开")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(MotifTheme.inkSecondary)
                    VStack(spacing: 4) {
                        ForEach(store.recentProjects.prefix(4), id: \.self) { path in
                            Button {
                                Task { _ = await store.openProjectWithGuard(url: URL(fileURLWithPath: path)) }
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: "folder.fill")
                                        .font(.system(size: 11))
                                        .foregroundStyle(MotifTheme.accent)
                                    Text((path as NSString).lastPathComponent)
                                        .font(.system(size: 11.5, weight: .medium))
                                        .foregroundStyle(MotifTheme.inkPrimary)
                                    Spacer()
                                    Text(((path as NSString).deletingLastPathComponent as NSString).abbreviatingWithTildeInPath)
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(MotifTheme.inkSecondary)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(Color.white.opacity(0.82), in: RoundedRectangle(cornerRadius: 8))
                                .overlay(RoundedRectangle(cornerRadius: 8).stroke(MotifTheme.hairline, lineWidth: 0.8))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxWidth: 420)
                .padding(.top, 4)
            }
        }
        .padding(28)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(MotifTheme.surfaceSubtle.opacity(0.45))
    }

    private func canvasProjection(size: CGSize) -> StageProjection.Canvas? {
        #if DEBUG
        if store.isPreviewMock {
            return StageProjection(viewport: store.stageViewBox, rootToViewport: .identity).canvas(size: size)
        }
        #endif
        return store.stageProjection?.canvas(size: size)
    }

    @ViewBuilder
    private func multiSelectionOutlines(canvas: StageProjection.Canvas) -> some View {
        ZStack(alignment: .topLeading) {
            ForEach(Array(store.selectedLayerIds).sorted(), id: \.self) { id in
                if id != store.selectedLayerId,
                   let layer = store.findLayer(id: id, in: store.layers),
                   let r = layer.rect {
                    let box = canvas.bounds(r)
                    Rectangle()
                        .stroke(MotifTheme.accent.opacity(0.55), style: StrokeStyle(lineWidth: 1.2, dash: [4, 3]))
                        .frame(width: max(12, box.width), height: max(12, box.height))
                        .position(x: box.midX, y: box.midY)
                        .allowsHitTesting(false)
                }
            }
        }
        .frame(width: canvas.size.width, height: canvas.size.height, alignment: .topLeading)
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private func abComparisonOverlay(baseline: NSImage, size: CGSize) -> some View {
        switch store.abMode {
        case .single:
            EmptyView()
        case .toggle:
            if store.abShowBaseline {
                Image(nsImage: baseline)
                    .resizable()
                    .frame(width: size.width, height: size.height)
                    .overlay(alignment: .topLeading) {
                        Text("A · 基准版本")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .motifCapsuleGlass()
                            .padding(12)
                    }
            }
        case .split:
            let splitX = size.width * store.abSplitPosition
            ZStack(alignment: .leading) {
                Image(nsImage: baseline)
                    .resizable()
                    .frame(width: size.width, height: size.height)
                    .mask(HStack(spacing: 0) {
                        Rectangle().frame(width: splitX)
                        Spacer(minLength: 0)
                    })
                Rectangle()
                    .fill(MotifTheme.accent)
                    .frame(width: 2, height: size.height)
                    .offset(x: splitX)
                    .gesture(
                        DragGesture().onChanged { val in
                            store.abSplitPosition = min(0.95, max(0.05, val.location.x / max(1, size.width)))
                        }
                    )
            }
        case .sideBySide:
            HStack(spacing: 2) {
                Image(nsImage: baseline)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: size.width / 2, height: size.height)
                    .background(Color.white)
                Color.clear.frame(width: size.width / 2, height: size.height)
            }
        case .onion:
            Image(nsImage: baseline)
                .resizable()
                .frame(width: size.width, height: size.height)
                .opacity(0.38)
                .allowsHitTesting(false)
        }
    }

    @ViewBuilder
    private func selectionOverlay(layer: MotifLayer, rect: LayerRect, canvas: StageProjection.Canvas) -> some View {
        let binding = store.canvasBinding
        let vb = store.stageViewBox
        let box = canvas.bounds(rect)
        let center = canvas.toView.apply(point: CGPoint(x: rect.pivotX, y: rect.pivotY))
        let activeOffset = isDraggingObject ? dragStartOffset : pendingCommitOffset
        let rawBoxW = max(14, box.width)
        let rawBoxH = max(14, box.height)
        let boxW = rawBoxW * (isScalingObject ? liveScaleFactor : 1.0)
        let boxH = rawBoxH * (isScalingObject ? liveScaleFactor : 1.0)
        let centerViewX = center.x + activeOffset.width
        let centerViewY = center.y + activeOffset.height
        let boxX = centerViewX - boxW * 0.5
        let boxY = centerViewY - boxH * 0.5
        let transformDescriptor = store.layerProperties.first(where: { $0.propertyKey == "transform" })
        let canDirectTransform = store.activeTool == .select && !store.vectorEditMode && !store.isPlaying
            && layer.canOperate("transform") && (transformDescriptor?.capabilities.runtime ?? true)

        ZStack(alignment: .topLeading) {
            if !store.vectorEditMode {
                // Selection bounding box + live drag translation
                ZStack {
                    Rectangle()
                        .stroke(
                            layer.visible
                                ? (canDirectTransform ? MotifTheme.accent : MotifTheme.amberDirty)
                                : MotifTheme.inkSecondary.opacity(0.45),
                            style: StrokeStyle(lineWidth: 1.5, dash: canDirectTransform ? [] : [5, 3])
                        )
                        .background(MotifTheme.accent.opacity(isDraggingObject ? 0.08 : 0.012))

                    // Center Pivot Reticle
                    Circle()
                        .stroke(MotifTheme.accent, lineWidth: 1.4)
                        .background(Circle().fill(Color.white))
                        .frame(width: 7, height: 7)
                        .allowsHitTesting(false)
                }
                .frame(width: boxW, height: boxH)
                .rotationEffect(.degrees(isRotatingObject ? liveRotationDeg : 0))
                .overlay(alignment: .topLeading) {
                    // Contextual Label & Quick Action Capsule above box
                    HStack(spacing: 5) {
                        Text(layer.label)
                            .font(.system(size: 10, weight: .semibold))
                            .lineLimit(1)
                        if isScalingObject {
                            Text(String(format: "%.2f×", liveScaleFactor))
                                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        } else if isRotatingObject {
                            Text(String(format: "%+.1f°", liveRotationDeg))
                                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        } else if !layer.visible {
                            Text("已隐藏")
                                .font(.system(size: 8.5, weight: .semibold))
                        } else if layer.locked {
                            Text("已锁定")
                                .font(.system(size: 8.5, weight: .semibold))
                        } else if !canDirectTransform, let td = transformDescriptor, td.canExpressionWrite {
                            Button("编辑表达式") {
                                store.openExpressionEditor(for: td)
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 9, weight: .bold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.white.opacity(0.24), in: Capsule())
                        }
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(canDirectTransform ? MotifTheme.accent : MotifTheme.amberDirty, in: Capsule())
                    .fixedSize()
                    .offset(y: -26)
                }
                .offset(x: boxX, y: boxY)
                .allowsHitTesting(canDirectTransform)
                .onTapGesture(count: 2) {
                    let vectorTags: Set<String> = ["path", "rect", "circle", "ellipse", "line", "polygon", "polyline"]
                    if vectorTags.contains(layer.tag.lowercased()) {
                        Task { await store.enterVectorEditMode(for: layer) }
                    }
                }
                .gesture(
                    DragGesture(minimumDistance: 0, coordinateSpace: .named("stageCanvasCoord"))
                        .onChanged { value in
                            guard canDirectTransform, store.canvasBinding == binding else { return }
                            if hypot(value.translation.width, value.translation.height) < 3 && !isDraggingObject {
                                return
                            }
                            isDraggingObject = true
                            dragStartOffset = value.translation
                            let delta = canvas.delta(value.translation)
                            store.previewLiveDrag(
                                objectId: layer.id,
                                delta: TransformDelta(dx: delta.dx, dy: delta.dy, scaleX: 1, scaleY: 1, rotation: 0, pivotX: rect.pivotX, pivotY: rect.pivotY)
                            )
                        }
                        .onEnded { value in
                            guard canDirectTransform, store.canvasBinding == binding else { return }
                            let wasDragging = isDraggingObject
                            let finalTranslation = value.translation
                            let delta = canvas.delta(finalTranslation)
                            let dx = (delta.dx * 10.0).rounded() / 10.0
                            let dy = (delta.dy * 10.0).rounded() / 10.0
                            isDraggingObject = false
                            if wasDragging && hypot(dx, dy) > 0.5 {
                                pendingCommitOffset = finalTranslation
                                dragStartOffset = .zero
                                Task {
                                    guard store.canvasBinding == binding else { return }
                                    let prevGen = store.stageReadyGeneration
                                    let res = await store.commitTransform(
                                        objectId: layer.id,
                                        delta: TransformDelta(dx: dx, dy: dy, scaleX: 1, scaleY: 1, rotation: 0, pivotX: rect.pivotX, pivotY: rect.pivotY)
                                    )
                                    if res?.applied == true && store.autoUpdate {
                                        _ = await store.waitForStageReload(previousGeneration: prevGen, timeoutSeconds: 2.5)
                                    }
                                    pendingCommitOffset = .zero
                                }
                            } else {
                                dragStartOffset = .zero
                                pendingCommitOffset = .zero
                                if wasDragging {
                                    store.cancelLiveDrag(binding)
                                    return
                                }
                                let point = canvas.toStage.apply(point: value.location)
                                let stageX = (point.x - vb.x) / vb.w
                                let stageY = (point.y - vb.y) / vb.h
                                let altKey = NSApp.currentEvent?.modifierFlags.contains(.option) ?? false
                                Task {
                                    guard store.canvasBinding == binding else { return }
                                    _ = await store.hitTestCanvas(normX: stageX, normY: stageY, altKey: altKey, select: true)
                                }
                            }
                        }
                )

                // Direct Corner Scale Handles & Top Rotation Handle (only when directly transformable)
                if canDirectTransform && !isDraggingObject {
                    let corners: [(CGFloat, CGFloat)] = [
                        (boxX, boxY),
                        (boxX + boxW, boxY),
                        (boxX, boxY + boxH),
                        (boxX + boxW, boxY + boxH)
                    ]
                    ForEach(0..<4, id: \.self) { cIdx in
                        let pt = corners[cIdx]
                        RoundedRectangle(cornerRadius: 2)
                            .fill(Color.white)
                            .overlay(RoundedRectangle(cornerRadius: 2).stroke(MotifTheme.accent, lineWidth: 1.6))
                            .frame(width: 8, height: 8)
                            .position(x: pt.0, y: pt.1)
                            .gesture(
                                DragGesture(minimumDistance: 1, coordinateSpace: .named("stageCanvasCoord"))
                                    .onChanged { val in
                                        guard store.canvasBinding == binding else { return }
                                        let baseDist = max(12, hypot(rawBoxW * 0.5, rawBoxH * 0.5))
                                        let curDist = hypot(val.location.x - centerViewX, val.location.y - centerViewY)
                                        let nextScale = max(0.15, min(6.0, Double(curDist / baseDist)))
                                        isScalingObject = true
                                        liveScaleFactor = nextScale
                                        store.previewLiveDrag(
                                            objectId: layer.id,
                                            delta: TransformDelta(dx: 0, dy: 0, scaleX: nextScale, scaleY: nextScale, rotation: 0, pivotX: rect.pivotX, pivotY: rect.pivotY)
                                        )
                                    }
                                    .onEnded { _ in
                                        guard store.canvasBinding == binding else { return }
                                        let committed = (liveScaleFactor * 1000.0).rounded() / 1000.0
                                        isScalingObject = false
                                        liveScaleFactor = 1.0
                                        guard abs(committed - 1.0) > 0.01 else {
                                            store.cancelLiveDrag(binding)
                                            return
                                        }
                                        Task {
                                            guard store.canvasBinding == binding else { return }
                                            let prevGen = store.stageReadyGeneration
                                            let res = await store.commitTransform(
                                                objectId: layer.id,
                                                delta: TransformDelta(dx: 0, dy: 0, scaleX: committed, scaleY: committed, rotation: 0, pivotX: rect.pivotX, pivotY: rect.pivotY)
                                            )
                                            if res?.applied == true && store.autoUpdate {
                                                _ = await store.waitForStageReload(previousGeneration: prevGen, timeoutSeconds: 2.5)
                                            }
                                        }
                                    }
                            )
                    }

                    // Rotation Handle Stem + Knob (top-center)
                    let rotKnobPt = CGPoint(x: centerViewX, y: max(12, boxY - 22))
                    Path { p in
                        p.move(to: CGPoint(x: centerViewX, y: boxY))
                        p.addLine(to: rotKnobPt)
                    }
                    .stroke(MotifTheme.accent.opacity(0.65), lineWidth: 1)
                    .allowsHitTesting(false)

                    Circle()
                        .fill(Color.white)
                        .overlay(Circle().stroke(MotifTheme.accent, lineWidth: 1.6))
                        .frame(width: 9, height: 9)
                        .position(rotKnobPt)
                        .help("拖拽绕中心旋转（按住 Shift 吸附 15°）")
                        .gesture(
                            DragGesture(minimumDistance: 1, coordinateSpace: .named("stageCanvasCoord"))
                                .onChanged { val in
                                    guard store.canvasBinding == binding else { return }
                                    let angleRad = atan2(val.location.y - centerViewY, val.location.x - centerViewX) + .pi / 2
                                    var deg = Double(angleRad * 180.0 / .pi)
                                    while deg > 180 { deg -= 360 }
                                    while deg < -180 { deg += 360 }
                                    if NSApp.currentEvent?.modifierFlags.contains(.shift) == true {
                                        deg = (deg / 15.0).rounded() * 15.0
                                    }
                                    isRotatingObject = true
                                    liveRotationDeg = deg
                                    store.previewLiveDrag(
                                        objectId: layer.id,
                                        delta: TransformDelta(dx: 0, dy: 0, scaleX: 1, scaleY: 1, rotation: deg, pivotX: rect.pivotX, pivotY: rect.pivotY)
                                    )
                                }
                                .onEnded { _ in
                                    guard store.canvasBinding == binding else { return }
                                    let committed = (liveRotationDeg * 10.0).rounded() / 10.0
                                    isRotatingObject = false
                                    liveRotationDeg = 0
                                    guard abs(committed) > 0.3 else {
                                        store.cancelLiveDrag(binding)
                                        return
                                    }
                                    Task {
                                        guard store.canvasBinding == binding else { return }
                                        let prevGen = store.stageReadyGeneration
                                        let res = await store.commitTransform(
                                            objectId: layer.id,
                                            delta: TransformDelta(dx: 0, dy: 0, scaleX: 1, scaleY: 1, rotation: committed, pivotX: rect.pivotX, pivotY: rect.pivotY)
                                        )
                                        if res?.applied == true && store.autoUpdate {
                                            _ = await store.waitForStageReload(previousGeneration: prevGen, timeoutSeconds: 2.5)
                                        }
                                    }
                                }
                        )
                }
            }

            // Exact CTM-projected Bezier path contour, anchors & control handles
            if store.vectorEditMode, let session = store.vectorSessionID, let vectorPath = store.activeVectorPath {
                vectorEditOverlay(path: vectorPath, canvas: canvas, session: session)
                    .id(session)
            }
        }
        .coordinateSpace(name: "stageCanvasCoord")
        .frame(width: canvas.size.width, height: canvas.size.height, alignment: .topLeading)
    }

    private func stagePointToView(_ stagePt: VectorPoint2D, canvas: StageProjection.Canvas) -> CGPoint {
        canvas.toView.apply(point: CGPoint(x: stagePt.x, y: stagePt.y))
    }

    private func viewPointToStage(_ viewPt: CGPoint, canvas: StageProjection.Canvas) -> VectorPoint2D {
        let point = canvas.toStage.apply(point: viewPt)
        return VectorPoint2D(x: point.x, y: point.y)
    }

    private func localPointToView(_ localPt: VectorPoint2D, canvas: StageProjection.Canvas) -> CGPoint {
        let stagePt = VectorPathEngine.projectPointToStage(localPt, worldMatrix: store.vectorPathWorldMatrix)
        return stagePointToView(stagePt, canvas: canvas)
    }

    private func swiftUIPath(for vectorPath: VectorPath, canvas: StageProjection.Canvas, applyWorldMatrix: Bool) -> Path {
        let worldM = applyWorldMatrix ? store.vectorPathWorldMatrix : nil
        return Path { p in
            func map(_ pt: VectorPoint2D) -> CGPoint {
                let stagePt = worldM != nil ? VectorPathEngine.projectPointToStage(pt, worldMatrix: worldM) : pt
                return canvas.toView.apply(point: CGPoint(x: stagePt.x, y: stagePt.y))
            }
            for sp in vectorPath.subpaths where !sp.anchors.isEmpty {
                p.move(to: map(sp.anchors[0].point))
                let count = sp.anchors.count
                let segCount = sp.closed ? count : max(0, count - 1)
                for i in 0..<segCount {
                    let a = sp.anchors[i]
                    let b = sp.anchors[(i + 1) % count]
                    if a.handleOut != nil || b.handleIn != nil {
                        p.addCurve(
                            to: map(b.point),
                            control1: map(a.handleOut ?? a.point),
                            control2: map(b.handleIn ?? b.point)
                        )
                    } else {
                        p.addLine(to: map(b.point))
                    }
                }
                if sp.closed { p.closeSubpath() }
            }
        }
    }

    private func vectorGesture(
        session: UUID, path: VectorPath, subpath: Int, anchor: Int, outgoing: Bool?, canvas: StageProjection.Canvas
    ) -> some Gesture {
        func update(_ value: DragGesture.Value, ended: Bool) {
            guard store.vectorSessionID == session, store.vectorEditMode else { return }
            if vectorDrag == nil {
                guard !ended, store.activeVectorPath == path else { return }
                vectorDrag = VectorDrag(session: session, subpath: subpath, anchor: anchor,
                                        outgoing: outgoing, base: path, preview: path)
                if outgoing == nil {
                    store.selectedSubpathIndex = subpath
                    store.selectedAnchorIndex = anchor
                }
            }
            guard var drag = vectorDrag, drag.session == session, !drag.committing,
                  drag.subpath == subpath, drag.anchor == anchor, drag.outgoing == outgoing else { return }
            guard store.activeVectorPath == drag.preview else {
                vectorDrag = nil
                return
            }
            let change: VectorEditIntent.Action
            if let outgoing {
                change = .handle(outgoing: outgoing, point: viewPointToStage(value.location, canvas: canvas),
                                 breakSymmetry: NSApp.currentEvent?.modifierFlags.contains(.option) ?? false, local: false)
            } else {
                let delta = canvas.delta(value.translation)
                change = .move(delta: .init(x: delta.dx, y: delta.dy), local: false)
            }
            let intent = VectorEditIntent(action: change, subpath: subpath, anchor: anchor)
            drag.preview = intent.resolve(drag.base, matrix: store.vectorPathWorldMatrix)?.path ?? drag.base
            drag.committing = ended
            vectorDrag = drag
            store.activeVectorPath = drag.preview
            store.previewActiveVectorPath()
            guard ended else { return }
            Task { @MainActor [drag] in
                guard store.vectorSessionID == session, vectorDrag?.session == session else { return }
                defer { if vectorDrag?.session == session { vectorDrag = nil } }
                guard store.activeVectorPath == drag.preview else { return }
                await store.applyVectorChange(drag.preview, subpath: subpath, anchor: anchor, scope: nil, dragBase: drag.base)
            }
        }
        return DragGesture(minimumDistance: 1, coordinateSpace: .named("stageCanvasCoord"))
            .onChanged { update($0, ended: false) }
            .onEnded { update($0, ended: true) }
    }

    @ViewBuilder
    private func vectorEditOverlay(path: VectorPath, canvas: StageProjection.Canvas, session: UUID) -> some View {
        ZStack(alignment: .topLeading) {
            swiftUIPath(for: path, canvas: canvas, applyWorldMatrix: true)
                .stroke(MotifTheme.accent.opacity(0.85), lineWidth: 1.5)
                .allowsHitTesting(false)

            ForEach(Array(path.subpaths.enumerated()), id: \.offset) { spIdx, sp in
                ForEach(Array(sp.anchors.enumerated()), id: \.element.id) { aIdx, anchor in
                    let ptView = localPointToView(anchor.point, canvas: canvas)
                    let isSelected = store.selectedSubpathIndex == spIdx && store.selectedAnchorIndex == aIdx

                    if let hIn = anchor.handleIn {
                        let hView = localPointToView(hIn, canvas: canvas)
                        Path { l in l.move(to: ptView); l.addLine(to: hView) }
                            .stroke(MotifTheme.accent.opacity(0.65), lineWidth: 1)
                            .allowsHitTesting(false)

                        Circle()
                            .fill(Color.white)
                            .overlay(Circle().stroke(MotifTheme.accent, lineWidth: 1.5))
                            .frame(width: 8, height: 8)
                            .position(hView)
                            .gesture(vectorGesture(session: session, path: path, subpath: spIdx, anchor: aIdx,
                                                   outgoing: false, canvas: canvas))
                    }

                    if let hOut = anchor.handleOut {
                        let hView = localPointToView(hOut, canvas: canvas)
                        Path { l in l.move(to: ptView); l.addLine(to: hView) }
                            .stroke(MotifTheme.accent.opacity(0.65), lineWidth: 1)
                            .allowsHitTesting(false)

                        Circle()
                            .fill(Color.white)
                            .overlay(Circle().stroke(MotifTheme.accent, lineWidth: 1.5))
                            .frame(width: 8, height: 8)
                            .position(hView)
                            .gesture(vectorGesture(session: session, path: path, subpath: spIdx, anchor: aIdx,
                                                   outgoing: true, canvas: canvas))
                    }

                    Group {
                        if anchor.kind == .corner {
                            Rectangle()
                                .fill(isSelected ? MotifTheme.amberDirty : Color.white)
                                .overlay(Rectangle().stroke(MotifTheme.accent, lineWidth: 1.8))
                                .frame(width: 9, height: 9)
                        } else {
                            Circle()
                                .fill(isSelected ? MotifTheme.amberDirty : Color.white)
                                .overlay(Circle().stroke(MotifTheme.accent, lineWidth: 1.8))
                                .frame(width: 10, height: 10)
                        }
                    }
                    .position(ptView)
                    .onTapGesture(count: 2) {
                        guard store.vectorSessionID == session else { return }
                        store.selectedSubpathIndex = spIdx
                        store.selectedAnchorIndex = aIdx
                        Task {
                            guard store.vectorSessionID == session, store.activeVectorPath == path else { return }
                            _ = await store.performPathOperation(.setAnchorKind, subpath: spIdx, anchor: aIdx)
                        }
                    }
                    .onTapGesture {
                        guard store.vectorSessionID == session else { return }
                        store.selectedSubpathIndex = spIdx
                        store.selectedAnchorIndex = aIdx
                    }
                    .gesture(vectorGesture(session: session, path: path, subpath: spIdx, anchor: aIdx,
                                           outgoing: nil, canvas: canvas))
                }
            }
        }
    }

    @ViewBuilder
    private func drawingCanvasOverlay(canvas: StageProjection.Canvas) -> some View {
        let _ = store.penDraftRevision
        let binding = store.canvasBinding
        ZStack(alignment: .topLeading) {
            Color.clear
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { val in
                            guard store.canvasBinding == binding, !store.isPlaying else { return }
                            let stagePt = viewPointToStage(val.location, canvas: canvas)
                            let altKey = NSApp.currentEvent?.modifierFlags.contains(.option) ?? false
                            let shiftKey = NSApp.currentEvent?.modifierFlags.contains(.shift) ?? false

                            switch store.activeTool {
                            case .pen:
                                if shapeDragStart == nil {
                                    let startStage = viewPointToStage(val.startLocation, canvas: canvas)
                                    guard store.beginPenPress(at: startStage, altKey: altKey) else { return }
                                    shapeDragStart = val.startLocation
                                }
                                store.penSession.pointerDrag(to: stagePt, altKey: altKey, shiftKey: shiftKey)
                                store.penDraftRevision += 1
                            case .pencil:
                                if freehandPoints.isEmpty {
                                    freehandPoints.append(viewPointToStage(val.startLocation, canvas: canvas))
                                }
                                if let last = freehandPoints.last, last.distance(to: stagePt) >= 2.5 {
                                    freehandPoints.append(stagePt)
                                }
                            case .rectangle, .ellipse, .line, .polygon, .star:
                                if shapeDragStart == nil {
                                    shapeDragStart = val.startLocation
                                }
                                shapeDragCurrent = val.location
                            case .text:
                                shapeDragStart = val.startLocation
                            case .select, .directSelect:
                                break
                            }
                        }
                        .onEnded { val in
                            guard store.canvasBinding == binding, !store.isPlaying else { return }
                            let endStage = viewPointToStage(val.location, canvas: canvas)
                            let shiftKey = NSApp.currentEvent?.modifierFlags.contains(.shift) ?? false

                            switch store.activeTool {
                            case .pen:
                                shapeDragStart = nil
                                if store.finishPenPress(at: endStage) {
                                    Task {
                                        guard store.canvasBinding == binding else { return }
                                        _ = await store.commitPenSession(close: true)
                                    }
                                }
                            case .pencil:
                                let pts = freehandPoints
                                freehandPoints = []
                                if pts.count >= 2 {
                                    Task {
                                        guard store.canvasBinding == binding else { return }
                                        _ = await store.createVectorShape(kind: .pencil, points: pts)
                                    }
                                }
                            case .rectangle, .ellipse, .line, .polygon, .star:
                                let startView = shapeDragStart ?? val.startLocation
                                shapeDragStart = nil
                                shapeDragCurrent = nil
                                let startStage = viewPointToStage(startView, canvas: canvas)
                                let rect = makeConstrainedRect(from: startStage, to: endStage, constrain: shiftKey)
                                if store.activeTool == .line {
                                    let p1 = constrainLineEnd(from: startStage, to: endStage, constrain: shiftKey)
                                    if startStage.distance(to: p1) >= 4 {
                                        Task {
                                            guard store.canvasBinding == binding else { return }
                                            _ = await store.createVectorShape(kind: .line, points: [startStage, p1])
                                        }
                                    }
                                } else if rect.width >= 4 && rect.height >= 4 {
                                    Task {
                                        guard store.canvasBinding == binding else { return }
                                        _ = await store.createVectorShape(kind: store.activeTool, rect: rect)
                                    }
                                }
                            case .text:
                                shapeDragStart = nil
                                let rect = LayerRect(x: endStage.x, y: endStage.y, width: 220, height: 52, pivotX: endStage.x + 110, pivotY: endStage.y + 26)
                                Task {
                                    guard store.canvasBinding == binding else { return }
                                    _ = await store.createVectorShape(kind: .text, rect: rect, text: "Motif Text")
                                }
                            case .select, .directSelect:
                                break
                            }
                        }
                )
                .onTapGesture(count: 2) {
                    if store.activeTool == .pen && store.penSession.draft.anchors.count >= 2 {
                        Task {
                            guard store.canvasBinding == binding else { return }
                            _ = await store.commitPenSession(close: false)
                        }
                    }
                }

            if store.activeTool == .pen && store.penScopeIsCurrent {
                let preview = store.penSession.currentPreviewPath()
                swiftUIPath(for: preview, canvas: canvas, applyWorldMatrix: false)
                    .stroke(MotifTheme.accent, style: StrokeStyle(lineWidth: 2, dash: [6, 3]))
                    .allowsHitTesting(false)
                if let sp = preview.subpaths.first {
                    ForEach(Array(sp.anchors.enumerated()), id: \.element.id) { idx, anchor in
                        let pt = stagePointToView(anchor.point, canvas: canvas)
                        if let hOut = anchor.handleOut {
                            let hv = stagePointToView(hOut, canvas: canvas)
                            Path { l in l.move(to: pt); l.addLine(to: hv) }
                                .stroke(MotifTheme.accent.opacity(0.6), lineWidth: 1)
                                .allowsHitTesting(false)
                            Circle().fill(Color.white).overlay(Circle().stroke(MotifTheme.accent, lineWidth: 1.5))
                                .frame(width: 7, height: 7).position(hv).allowsHitTesting(false)
                        }
                        if let hIn = anchor.handleIn {
                            let hv = stagePointToView(hIn, canvas: canvas)
                            Path { l in l.move(to: pt); l.addLine(to: hv) }
                                .stroke(MotifTheme.accent.opacity(0.6), lineWidth: 1)
                                .allowsHitTesting(false)
                            Circle().fill(Color.white).overlay(Circle().stroke(MotifTheme.accent, lineWidth: 1.5))
                                .frame(width: 7, height: 7).position(hv).allowsHitTesting(false)
                        }
                        Circle()
                            .fill(idx == 0 ? MotifTheme.emeraldOK : Color.white)
                            .overlay(Circle().stroke(MotifTheme.accent, lineWidth: 2))
                            .frame(width: idx == 0 ? 11 : 9, height: idx == 0 ? 11 : 9)
                            .position(pt)
                            .allowsHitTesting(false)
                    }
                }
            }

            if store.activeTool == .pencil && freehandPoints.count >= 2 {
                let viewPts = freehandPoints.map { stagePointToView($0, canvas: canvas) }
                Path { p in
                    p.move(to: viewPts[0])
                    for pt in viewPts.dropFirst() {
                        p.addLine(to: pt)
                    }
                }
                .stroke(MotifTheme.accent, style: StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round))
                .allowsHitTesting(false)
            }

            if let sView = shapeDragStart, let cView = shapeDragCurrent,
               [.rectangle, .ellipse, .line, .polygon, .star].contains(store.activeTool) {
                let sStage = viewPointToStage(sView, canvas: canvas)
                let cStage = viewPointToStage(cView, canvas: canvas)
                let shiftKey = NSApp.currentEvent?.modifierFlags.contains(.shift) ?? false
                let previewPath = buildShapePreviewPath(tool: store.activeTool, from: sStage, to: cStage, constrain: shiftKey)
                swiftUIPath(for: previewPath, canvas: canvas, applyWorldMatrix: false)
                    .fill(MotifTheme.accent.opacity(store.activeTool == .line ? 0 : 0.14))
                    .allowsHitTesting(false)
                swiftUIPath(for: previewPath, canvas: canvas, applyWorldMatrix: false)
                    .stroke(MotifTheme.accent, style: StrokeStyle(lineWidth: 1.8, dash: [5, 3]))
                    .allowsHitTesting(false)
            }
        }
        .frame(width: canvas.size.width, height: canvas.size.height, alignment: .topLeading)
    }

    private func makeConstrainedRect(from a: VectorPoint2D, to b: VectorPoint2D, constrain: Bool) -> LayerRect {
        var dx = b.x - a.x
        var dy = b.y - a.y
        if constrain {
            let side = max(abs(dx), abs(dy))
            dx = dx >= 0 ? side : -side
            dy = dy >= 0 ? side : -side
        }
        let x = min(a.x, a.x + dx)
        let y = min(a.y, a.y + dy)
        let w = abs(dx)
        let h = abs(dy)
        return LayerRect(x: x, y: y, width: w, height: h, pivotX: x + w / 2, pivotY: y + h / 2)
    }

    private func constrainLineEnd(from a: VectorPoint2D, to b: VectorPoint2D, constrain: Bool) -> VectorPoint2D {
        guard constrain else { return b }
        let dx = b.x - a.x
        let dy = b.y - a.y
        let len = hypot(dx, dy)
        guard len > 0 else { return b }
        let angle = atan2(dy, dx)
        let snapped = (angle / (.pi / 4)).rounded() * (.pi / 4)
        return VectorPoint2D(x: a.x + cos(snapped) * len, y: a.y + sin(snapped) * len)
    }

    private func buildShapePreviewPath(tool: DrawingToolKind, from a: VectorPoint2D, to b: VectorPoint2D, constrain: Bool) -> VectorPath {
        let r = makeConstrainedRect(from: a, to: b, constrain: constrain)
        switch tool {
        case .rectangle:
            return VectorPathEngine.makeRectangle(x: r.x, y: r.y, width: max(1, r.width), height: max(1, r.height), cornerRadius: store.shapeCornerRadius)
        case .ellipse:
            return VectorPathEngine.makeEllipse(cx: r.x + r.width / 2, cy: r.y + r.height / 2, rx: max(1, r.width / 2), ry: max(1, r.height / 2))
        case .line:
            return VectorPathEngine.makeLine(from: a, to: constrainLineEnd(from: a, to: b, constrain: constrain))
        case .polygon:
            return VectorPathEngine.makePolygon(cx: r.x + r.width / 2, cy: r.y + r.height / 2, radius: max(1, min(r.width, r.height) / 2), sides: store.polygonSides)
        case .star:
            let outerR = max(1, min(r.width, r.height) / 2)
            return VectorPathEngine.makeStar(cx: r.x + r.width / 2, cy: r.y + r.height / 2, outerRadius: outerR, innerRadius: outerR * store.starInnerRatio, points: store.starPoints)
        default:
            return VectorPath()
        }
    }
}

#if DEBUG
/// Lightweight native SwiftUI stage preview used inside Xcode Previews (zero WKWebView / Node / FFmpeg overhead).
struct MockPreviewStageCanvas: View {
    let store: WorkbenchStore

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            ZStack {
                LinearGradient(
                    colors: [Color(red: 0.97, green: 0.96, blue: 1.0), Color(red: 0.93, green: 0.92, blue: 0.99)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                ZStack {
                    Circle()
                        .stroke(MotifTheme.amberDirty.opacity(0.8), lineWidth: 3)
                        .frame(width: w * 0.21, height: w * 0.21)
                    Circle()
                        .fill(MotifTheme.accent.opacity(0.18))
                        .frame(width: w * 0.14, height: w * 0.14)
                }
                .position(x: w * 0.50, y: h * 0.39)

                ForEach([(0.273, Color(red: 0.96, green: 0.85, blue: 0.85), "duet-0"),
                         (0.726, Color(red: 0.85, green: 0.90, blue: 0.96), "duet-1")], id: \.2) { xFrac, fill, label in
                    VStack(spacing: 4) {
                        Capsule()
                            .fill(fill)
                            .overlay(Capsule().stroke(MotifTheme.accent.opacity(0.6), lineWidth: 1.5))
                            .frame(width: w * 0.08, height: h * 0.24)
                        Text(label)
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .foregroundStyle(MotifTheme.inkSecondary)
                    }
                    .position(x: w * xFrac, y: h * 0.72)
                    .onTapGesture { store.selectLayer(label) }
                }

                Text("ディスコティック")
                    .font(.system(size: max(14, w * 0.032), weight: .bold))
                    .foregroundStyle(MotifTheme.inkPrimary.opacity(0.78))
                    .position(x: w * 0.50, y: h * 0.17)
            }
        }
    }
}

#Preview("Stage Canvas · Mock") {
    StageCanvasView(store: .previewMock())
        .frame(width: 820, height: 500)
}
#endif

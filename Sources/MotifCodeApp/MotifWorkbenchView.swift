import AppKit
import MotifCore
import SwiftUI

/// Configures the hosting macOS `NSWindow` so traffic lights align vertically inside the single-row
/// top Liquid Glass bar and intercepts window close events with the Unsaved Protection Guard.
struct MotifWindowConfigurator: NSViewRepresentable {
    let store: WorkbenchStore

    func makeCoordinator() -> Coordinator {
        Coordinator(store: store)
    }

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        DispatchQueue.main.async {
            if let window = view.window {
                context.coordinator.configure(window: window)
            }
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if let window = nsView.window {
            context.coordinator.configure(window: window)
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSWindowDelegate {
        let store: WorkbenchStore
        private weak var configuredWindow: NSWindow?
        private var approvedClose = false

        init(store: WorkbenchStore) {
            self.store = store
        }

        func configure(window: NSWindow) {
            if configuredWindow !== window {
                configuredWindow = window
                window.titleVisibility = .hidden
                window.titlebarAppearsTransparent = true
                window.styleMask.insert(.fullSizeContentView)
                window.isMovableByWindowBackground = false
                window.toolbarStyle = .unifiedCompact
                window.delegate = self
            }
            positionTrafficLights(in: window)
        }

        private func positionTrafficLights(in window: NSWindow) {
            guard let closeBtn = window.standardWindowButton(.closeButton),
                  let minBtn = window.standardWindowButton(.miniaturizeButton),
                  let zoomBtn = window.standardWindowButton(.zoomButton),
                  let container = closeBtn.superview else { return }
            let barHeight: CGFloat = 48
            let btnH = closeBtn.frame.height
            let targetY = container.isFlipped
                ? (barHeight - btnH) * 0.5
                : container.bounds.height - (barHeight + btnH) * 0.5
            let spacing: CGFloat = 20
            let startX: CGFloat = 16
            closeBtn.setFrameOrigin(NSPoint(x: startX, y: targetY))
            minBtn.setFrameOrigin(NSPoint(x: startX + spacing, y: targetY))
            zoomBtn.setFrameOrigin(NSPoint(x: startX + spacing * 2, y: targetY))
        }

        func windowDidResize(_ notification: Notification) {
            if let win = notification.object as? NSWindow {
                positionTrafficLights(in: win)
            }
        }

        func windowDidExitFullScreen(_ notification: Notification) {
            if let win = notification.object as? NSWindow {
                positionTrafficLights(in: win)
            }
        }

        func windowShouldClose(_ sender: NSWindow) -> Bool {
            if approvedClose || store.isPreviewMock || (!store.dirty && !store.projectInUse) {
                return true
            }
            Task { @MainActor in
                let outcome = await store.runUnsavedGuard(context: .closeWindow)
                if outcome.proceed {
                    approvedClose = true
                    sender.close()
                }
            }
            return false
        }
    }
}

/// Subtle interactive resize divider between adjacent workspace panes.
private struct WorkspaceResizeDivider: View {
    static let thickness: CGFloat = 8
    enum Axis { case horizontal, vertical }
    let axis: Axis
    let onDrag: (CGFloat) -> Void
    @State private var isHovered = false
    @State private var lastTranslation: CGFloat = 0

    var body: some View {
        ZStack {
            Color.clear
            Capsule()
                .fill(isHovered ? MotifTheme.accent.opacity(0.55) : MotifTheme.hairline.opacity(0.65))
                .frame(
                    width: axis == .vertical ? (isHovered ? 3 : 1.5) : 34,
                    height: axis == .vertical ? 34 : (isHovered ? 3 : 1.5)
                )
        }
        .frame(
            width: axis == .vertical ? Self.thickness : nil,
            height: axis == .horizontal ? Self.thickness : nil
        )
        .contentShape(Rectangle())
        .onHover { hovering in
            isHovered = hovering
            if hovering {
                (axis == .vertical ? NSCursor.resizeLeftRight : NSCursor.resizeUpDown).push()
            } else {
                NSCursor.pop()
            }
        }
        .gesture(
            DragGesture(minimumDistance: 1, coordinateSpace: .named("timelineWorkspace"))
                .onChanged { val in
                    let cur = axis == .vertical ? val.translation.width : val.translation.height
                    let delta = cur - lastTranslation
                    lastTranslation = cur
                    onDrag(delta)
                }
                .onEnded { _ in
                    lastTranslation = 0
                }
        )
    }
}

/// Fluid, resizable, unified Motif Code Workbench.
/// Guarantees central canvas priority across all window sizes with zero hardcoded panel collisions.
public struct MotifWorkbenchView: View {
    @Bindable var store: WorkbenchStore

    public init(store: WorkbenchStore) {
        self.store = store
    }

    public var body: some View {
        ZStack {
            MotifTheme.canvasBackdrop.ignoresSafeArea()
            if !store.isPreviewMock {
                MotifWindowConfigurator(store: store)
                    .frame(width: 0, height: 0)
            }

            VStack(spacing: 6) {
                // Unified Single-Row Top Bar
                FloatingToolbarView(store: store)

                // Persistent Syntax Error Banner vs Dismissible Transient Notice
                if let syntaxErr = store.sourceSyntaxError, !syntaxErr.isEmpty {
                    bannerBar(
                        icon: "xmark.octagon.fill",
                        color: MotifTheme.roseWarn,
                        text: "源码语法错误（已保留上一有效预览）：\(syntaxErr)",
                        actionTitle: "打开源码",
                        action: { store.showSourceDrawer = true },
                        dismissable: false
                    )
                } else if let notice = store.errorBanner, !notice.isEmpty {
                    bannerBar(
                        icon: "exclamationmark.triangle.fill",
                        color: MotifTheme.amberDirty,
                        text: notice,
                        actionTitle: nil,
                        action: nil,
                        dismissable: true
                    )
                }

                if store.workspaceMode == .edit {
                    editWorkspaceBody
                } else {
                    ExportWorkspaceView(store: store)
                }
            }
            .ignoresSafeArea(.container, edges: .top)
        }
        .sheet(isPresented: $store.showDiffSheet) {
            DiffSheetView(store: store)
        }
        .sheet(isPresented: $store.showQASheet) {
            qaFilmstripSheet
        }
        .sheet(item: $store.pendingScopePrompt) { prompt in
            scopeConfirmationSheet(prompt)
        }
        .sheet(item: $store.activeExpressionDescriptor) { descriptor in
            ExpressionEditorView(store: store, descriptor: descriptor)
        }
    }

    @ViewBuilder
    private func bannerBar(
        icon: String,
        color: Color,
        text: String,
        actionTitle: String?,
        action: (() -> Void)?,
        dismissable: Bool
    ) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon).foregroundStyle(color)
            Text(text)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(MotifTheme.inkPrimary)
                .lineLimit(2)
            Spacer()
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
            }
            if dismissable {
                Button("关闭") { store.errorBanner = nil }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(color)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(color.opacity(0.11), in: Capsule())
        .overlay(Capsule().stroke(color.opacity(0.28), lineWidth: 0.8))
        .padding(.horizontal, 14)
    }

    private var editWorkspaceBody: some View {
        GeometryReader { totalGeo in
            let minCanvasW: CGFloat = 380
            let totalW = max(800, totalGeo.size.width - 24)
            let bottomInset: CGFloat = 10
            let splitHeight = max(0, totalGeo.size.height - bottomInset - WorkspaceResizeDivider.thickness)

            // Adapt right side panes gracefully so canvas is NEVER crushed on narrower windows
            let leftW: CGFloat = store.showLibraryPanel
                ? min(max(210, store.libraryPanelWidth), totalW * 0.26)
                : 0

            let availableAfterLeft = max(minCanvasW, totalW - leftW - (store.showLibraryPanel ? 8 : 0))
            let maxRightBudget = max(0, availableAfterLeft - minCanvasW)

            let showInspector = store.showInspectorPanel
            let showSource = store.showSourceDrawer

            let inspectorW: CGFloat = {
                guard showInspector else { return 0 }
                let desired = min(max(264, store.inspectorPanelWidth), 380)
                if showSource {
                    return min(desired, maxRightBudget * 0.44)
                }
                return min(desired, maxRightBudget)
            }()

            let sourceW: CGFloat = {
                guard showSource else { return 0 }
                let remaining = max(260, maxRightBudget - (showInspector ? inspectorW + 8 : 0))
                let desired = min(max(320, store.sourcePanelWidth), 640)
                return min(desired, remaining)
            }()

            VStack(spacing: 0) {
                // Upper Split Row: [Library] | [Stage Canvas + Tool Rail] | [Inspector] | [Source Editor]
                HStack(spacing: 0) {
                    if store.showLibraryPanel {
                        AssetLibraryView(store: store)
                            .frame(width: leftW)
                            .transition(.move(edge: .leading).combined(with: .opacity))

                        WorkspaceResizeDivider(axis: .vertical) { delta in
                            store.libraryPanelWidth = min(360, max(210, store.libraryPanelWidth + delta))
                        }
                    }

                    // Central Stage Canvas (Always gets generous remaining center space)
                    StageCanvasView(store: store)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                    if showInspector {
                        WorkspaceResizeDivider(axis: .vertical) { delta in
                            store.inspectorPanelWidth = min(380, max(264, store.inspectorPanelWidth - delta))
                        }
                        InspectorPanelView(store: store)
                            .frame(width: inspectorW)
                            .transition(.move(edge: .trailing).combined(with: .opacity))
                    }

                    if showSource {
                        WorkspaceResizeDivider(axis: .vertical) { delta in
                            store.sourcePanelWidth = min(680, max(320, store.sourcePanelWidth - delta))
                        }
                        SourceEditorView(store: store)
                            .frame(width: sourceW)
                            .transition(.move(edge: .trailing).combined(with: .opacity))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                // Resizable Bottom Timeline & Curve Dock
                if store.showTimelineDock {
                    WorkspaceResizeDivider(axis: .horizontal) { delta in
                        store.resizeTimelineDock(by: delta, availableHeight: splitHeight)
                    }

                    TimelineDockView(store: store)
                        .frame(height: store.timelineHeight(in: splitHeight))
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .coordinateSpace(name: "timelineWorkspace")
            .onChange(of: maxRightBudget >= 560, initial: true) { _, fits in
                store.canSplitRightPanes = fits
            }
            .onPreferenceChange(TimelineDropAreas.self) { store.timelineDropAreas = $0 }
            .overlayPreferenceValue(TimelineDragPreview.self, alignment: .topLeading) { drag in
                if let drag {
                    Label(drag.title, systemImage: "arrow.down.to.line")
                        .font(.caption).lineLimit(1).truncationMode(.middle)
                        .frame(maxWidth: 180, alignment: .leading)
                        .padding(7).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
                        .offset(x: drag.point.x + 9, y: drag.point.y - 32)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, bottomInset)
        }
    }

    private func scopeConfirmationSheet(_ prompt: PendingScopePrompt) -> some View {
        let info = prompt.scopeInfo
        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.shield.fill")
                    .font(.system(size: 20))
                    .foregroundStyle(MotifTheme.amberDirty)
                Text("确认编辑作用范围（\(info.scopeKind.rawValue)）")
                    .font(.system(size: 16, weight: .semibold))
            }

            Text(info.reason ?? "当前操作涉及共享生成器或公共定义，请选择作用范围：")
                .font(.system(size: 12.5))
                .foregroundStyle(MotifTheme.inkPrimary)

            if !info.affectedObjects.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("受影响实例（\(info.affectedObjects.count)）")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(MotifTheme.inkSecondary)
                    Text(info.affectedObjects.joined(separator: ", "))
                        .font(.system(size: 11, design: .monospaced))
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.white, in: RoundedRectangle(cornerRadius: 8))
                }
            }

            if let interval = info.affectedIntervals.first {
                Text("作用时间 [\(interval.start.formatted()), \(interval.end.formatted())) 秒")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(MotifTheme.accent)
            }

            HStack(spacing: 10) {
                Button("取消") { store.pendingScopePrompt = nil }
                    .buttonStyle(.bordered)

                Spacer()

                if info.canLocal {
                    Button("仅修改当前实例") {
                        Task { await store.confirmPendingScope(.local) }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(MotifTheme.accent)
                }

                if info.canGenerator {
                    Button("修改共享生成器") {
                        Task { await store.confirmPendingScope(.generator) }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(MotifTheme.amberDirty)
                }

                if info.canGlobal {
                    Button("全局修改公共定义") {
                        Task { await store.confirmPendingScope(.global) }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(MotifTheme.amberDirty)
                }
            }
        }
        .padding(20)
        .frame(width: 480)
        .background(MotifTheme.canvasBackdrop)
    }

    private var qaFilmstripSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("QA 连续帧胶片条（7 帧抽样）", systemImage: "film.stack")
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                if store.isRunningQA { ProgressView().controlSize(.small) }
                Button("关闭") { store.showQASheet = false }
                    .buttonStyle(.bordered)
            }

            ScrollView(.horizontal) {
                HStack(spacing: 10) {
                    ForEach(store.qaFrames) { item in
                        VStack(spacing: 6) {
                            Image(nsImage: item.image)
                                .resizable()
                                .aspectRatio(16.0 / 9.0, contentMode: .fit)
                                .frame(width: 200)
                                .background(Color.white)
                                .clipShape(RoundedRectangle(cornerRadius: 8))
                                .overlay(RoundedRectangle(cornerRadius: 8).stroke(MotifTheme.hairline))
                            HStack {
                                Text("F\(item.frameIndex)")
                                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                Spacer()
                                Text(String(format: "%.2fs", item.time))
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(MotifTheme.inkSecondary)
                                Text(item.status)
                                    .font(.system(size: 9.5, weight: .bold))
                                    .foregroundStyle(MotifTheme.emeraldOK)
                            }
                        }
                        .padding(8)
                        .background(Color.white, in: RoundedRectangle(cornerRadius: 10))
                        .onTapGesture {
                            Task { await store.seek(to: item.time) }
                        }
                    }
                }
            }
        }
        .padding(18)
        .frame(width: 780, height: 280)
        .background(MotifTheme.canvasBackdrop)
    }
}

#if DEBUG
#Preview("Motif Code · Full Workbench (Edit)") {
    MotifWorkbenchView(store: .previewMock(mode: .edit))
        .frame(width: 1440, height: 860)
}

#Preview("Motif Code · Full Workbench (Export)") {
    MotifWorkbenchView(store: .previewMock(mode: .export))
        .frame(width: 1440, height: 860)
}
#endif

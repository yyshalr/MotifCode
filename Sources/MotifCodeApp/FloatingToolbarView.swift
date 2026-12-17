import AppKit
import MotifCore
import SwiftUI

/// Draggable titlebar background allowing standard macOS window dragging anywhere on empty top-bar space.
struct WindowDragArea: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        DragHandleNSView()
    }
    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class DragHandleNSView: NSView {
        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            layer?.backgroundColor = NSColor.clear.cgColor
        }
        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }
        override var isOpaque: Bool { false }
        override var mouseDownCanMoveWindow: Bool { true }
        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 {
                window?.performZoom(nil)
            } else {
                window?.performDrag(with: event)
            }
        }
    }
}

/// Streamlined single-row macOS titlebar + Liquid Glass capsule toolbar integrated seamlessly
/// with native red/yellow/green traffic lights.
public struct FloatingToolbarView: View {
    @Environment(\.motifSoftwareSnapshot) private var softwareSnapshot
    @Bindable var store: WorkbenchStore
    @State private var showMCPPopover: Bool = false
    @State private var showSettingsPopover: Bool = false
    @State private var copiedHint: String?

    public init(store: WorkbenchStore) {
        self.store = store
    }

    public var body: some View {
        ZStack {
            if !store.isPreviewMock {
                WindowDragArea()
            }

            if softwareSnapshot {
                toolbarRow
            } else {
                GlassEffectContainer(spacing: 10) {
                    toolbarRow
                }
            }
        }
        .frame(height: 48)
    }

    private var toolbarRow: some View {
        HStack(spacing: 8) {
            Color.clear
                .frame(width: 72, height: 28)
                .allowsHitTesting(false)

            leftProjectCapsule

            Spacer(minLength: 6)

            centerWorkspaceCapsule

            Spacer(minLength: 6)

            rightActionsCapsule
        }
        .padding(.trailing, 12)
        .padding(.leading, 8)
    }

    // MARK: - Left Project & Entry Pill

    private var leftProjectCapsule: some View {
        HStack(spacing: 7) {
            Image(systemName: "globe.americas.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(MotifTheme.accent)

            Menu {
                Button("新建标准工程… (⌘N)") {
                    store.createNewProjectPanel()
                }
                Button("打开工程文件夹 / HTML… (⌘O)") {
                    store.openProjectPanel()
                }
                if !store.recentProjects.isEmpty {
                    Menu("最近打开") {
                        ForEach(store.recentProjects, id: \.self) { path in
                            Button((path as NSString).lastPathComponent) {
                                Task { _ = await store.openProjectWithGuard(url: URL(fileURLWithPath: path)) }
                            }
                        }
                    }
                }
                if store.projectRoot != nil {
                    Divider()
                    Button("关闭当前工程") {
                        Task { _ = await store.closeProject() }
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Text(store.projectName)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(MotifTheme.inkPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: 165, alignment: .leading)
                    if store.dirty {
                        Circle()
                            .fill(MotifTheme.amberDirty)
                            .frame(width: 7, height: 7)
                    }
                }
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .help(store.dirty ? "有未保存的内存修改" : "工程与文件操作")
            .fixedSize()

            if store.entries.count > 1 {
                Divider().frame(height: 13)
                Menu {
                    ForEach(store.entries, id: \.self) { entry in
                        Button {
                            Task { await store.selectEntry(entry) }
                        } label: {
                            HStack {
                                Text(entry)
                                if entry == store.entry {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 3) {
                        Text((store.entry as NSString).lastPathComponent)
                            .font(.system(size: 10.5, design: .monospaced))
                            .lineLimit(1)
                    }
                    .foregroundStyle(MotifTheme.accent)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2.5)
                    .background(MotifTheme.accentSoft, in: Capsule())
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 6)
        .motifCapsuleGlass()
    }

    // MARK: - Center Mode Capsule

    private var centerWorkspaceCapsule: some View {
        HStack(spacing: 3) {
            ForEach(WorkspaceMode.allCases) { mode in
                Button {
                    withAnimation(.easeOut(duration: 0.16)) {
                        store.workspaceMode = mode
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: mode == .edit ? "slider.horizontal.3" : "square.and.arrow.up")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text(mode.rawValue)
                            .font(.system(size: 11.5, weight: .semibold))
                    }
                    .foregroundStyle(store.workspaceMode == mode ? .white : MotifTheme.inkSecondary)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 4.5)
                    .background(
                        store.workspaceMode == mode ? MotifTheme.accent : Color.clear,
                        in: Capsule()
                    )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3.5)
        .motifCapsuleGlass()
    }

    // MARK: - Right Controls + Panel Toggles + MCP + Settings + Save

    private var rightActionsCapsule: some View {
        HStack(spacing: 6) {
            if store.workspaceMode == .edit {
                // Undo / Redo
                Button { Task { await store.undo() } } label: {
                    Image(systemName: "arrow.uturn.backward").font(.system(size: 10.5, weight: .semibold))
                }
                .buttonStyle(.plain)
                .disabled(!store.canUndo)
                .help("撤销 (⌘Z)")

                Button { Task { await store.redo() } } label: {
                    Image(systemName: "arrow.uturn.forward").font(.system(size: 10.5, weight: .semibold))
                }
                .buttonStyle(.plain)
                .disabled(!store.canRedo)
                .help("重做 (⇧⌘Z)")

                Divider().frame(height: 13)

                // A/B Compare, Diff, QA
                Menu {
                    ForEach(ABCompareMode.allCases) { mode in
                        Button(mode.rawValue) { store.abMode = mode }
                    }
                    if store.abMode == .toggle {
                        Divider()
                        Button(store.abShowBaseline ? "切回当前 B" : "查看基准 A") {
                            store.abShowBaseline.toggle()
                        }
                    }
                } label: {
                    Image(systemName: "rectangle.split.2x1")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(store.abMode == .single ? MotifTheme.inkSecondary : MotifTheme.accent)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("A/B 对比模式")

                toolbarIcon("doc.text.magnifyingglass", active: store.showDiffSheet, help: "查看内存 Diff") {
                    Task { await store.loadDiffs() }
                }
                toolbarIcon("film.stack", active: store.showQASheet, help: "QA 连续帧胶片条") {
                    Task { await store.runQAFilmstrip() }
                }

                Divider().frame(height: 13)

                // Unified Workspace Pane Toggles (Layers / Inspector / Source / Timeline)
                HStack(spacing: 3) {
                    panelToggle("sidebar.left", active: store.showLibraryPanel, help: "素材库") {
                        withAnimation(.easeOut(duration: 0.16)) { store.showLibraryPanel.toggle() }
                    }
                    panelToggle("slider.horizontal.3", active: store.showInspectorPanel, help: "属性检查器") {
                        withAnimation(.easeOut(duration: 0.16)) { store.showInspectorPanel.toggle() }
                    }
                    panelToggle("chevron.left.forwardslash.chevron.right", active: store.showSourceDrawer, help: "源码编辑器") {
                        withAnimation(.easeOut(duration: 0.16)) { store.showSourceDrawer.toggle() }
                    }
                    panelToggle("rectangle.bottomthird.inset.filled", active: store.showTimelineDock, help: "时间轴与曲线") {
                        withAnimation(.easeOut(duration: 0.16)) { store.showTimelineDock.toggle() }
                    }
                }

                Divider().frame(height: 13)
            }

            // Prominent MCP Switch & Connection Status Pill
            mcpSwitchPill

            // Settings Popover
            Button {
                showSettingsPopover.toggle()
            } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(showSettingsPopover ? MotifTheme.accent : MotifTheme.inkSecondary)
                    .frame(width: 22, height: 22)
                    .background(showSettingsPopover ? MotifTheme.accentSoft : Color.clear, in: RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(.plain)
            .help("工作台设置")
            .popover(isPresented: $showSettingsPopover, arrowEdge: .bottom) {
                settingsPopoverView
            }

            // Primary Save or Start Export button
            if store.workspaceMode == .edit {
                let hasSyntaxErr = (store.sourceSyntaxError?.isEmpty == false)
                Button {
                    Task { _ = await store.saveProject() }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: hasSyntaxErr ? "exclamationmark.triangle.fill" : "tray.and.arrow.down.fill")
                            .font(.system(size: 9.5))
                        Text("保存")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4.5)
                    .background(
                        hasSyntaxErr ? MotifTheme.roseWarn : (store.dirty ? MotifTheme.amberDirty : MotifTheme.accent),
                        in: Capsule()
                    )
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)
                .disabled(hasSyntaxErr)
                .help(hasSyntaxErr ? "源码存在语法错误，请先修复后再保存" : "保存更改 (⌘S)")
            } else {
                Button {
                    store.startExportInteractive()
                } label: {
                    Label("导出", systemImage: "arrow.up.circle.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4.5)
                        .background(MotifTheme.accent, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(store.isExporting)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5.5)
        .motifCapsuleGlass()
    }

    // MARK: - MCP Switch Pill & Popover

    private var mcpIndicatorColor: Color {
        switch store.mcpStatus {
        case .off: MotifTheme.inkSecondary.opacity(0.45)
        case .waiting: MotifTheme.amberDirty
        case .connected: MotifTheme.emeraldOK
        case .error: MotifTheme.roseWarn
        }
    }

    private var mcpShortStatus: String {
        switch store.mcpStatus {
        case .off: "MCP"
        case .waiting: "MCP 等待"
        case .connected(_, _, let sessions): "MCP · \(sessions.count)"
        case .error: "MCP 异常"
        }
    }

    private var mcpSwitchPill: some View {
        Button {
            showMCPPopover.toggle()
        } label: {
            HStack(spacing: 5) {
                Circle().fill(mcpIndicatorColor).frame(width: 7, height: 7)
                Text(mcpShortStatus)
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(store.mcpStatus.isRunning ? MotifTheme.inkPrimary : MotifTheme.inkSecondary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(
                store.mcpStatus.isRunning ? mcpIndicatorColor.opacity(0.14) : Color.black.opacity(0.05),
                in: Capsule()
            )
            .overlay(
                Capsule()
                    .stroke(store.mcpStatus.isRunning ? mcpIndicatorColor.opacity(0.45) : Color.clear, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
        .help("Motif Code MCP 本地服务开关与连接状态（默认关闭，仅本机按需连接）")
        .popover(isPresented: $showMCPPopover, arrowEdge: .bottom) {
            mcpPopoverView
        }
    }

    private var mcpPopoverView: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Circle().fill(mcpIndicatorColor).frame(width: 9, height: 9)
                Text("Motif Code MCP 服务")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Toggle("", isOn: Binding(
                    get: { store.mcpStatus.isRunning },
                    set: { enabled in
                        if enabled { Task { _ = await store.startMCP() } }
                        else { store.stopMCP() }
                    }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .tint(MotifTheme.accent)
            }

            Text(mcpStatusDetail)
                .font(.system(size: 11))
                .foregroundStyle(MotifTheme.inkSecondary)

            if let desc = store.mcpDescriptor {
                Divider()
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text("Streamable HTTP 端点（仅本机 127.0.0.1）")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(MotifTheme.inkSecondary)
                        Spacer()
                        Text("v\(desc.appVersion) · \(desc.toolCount) 工具")
                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(MotifTheme.accent)
                    }
                    Text(desc.url)
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                        .padding(6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.black.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))

                    HStack(spacing: 6) {
                        Button("复制临时令牌") {
                            copyToPasteboard(desc.token, hint: "已复制 Bearer 令牌")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Button("复制 Codex 按需命令") {
                            let cmd = "MOTIF_MCP_TOKEN=\"\(desc.token)\" codex exec -c 'mcp_servers.motif_code={url=\"\(desc.url)\",bearer_token_env_var=\"MOTIF_MCP_TOKEN\"}'"
                            copyToPasteboard(cmd, hint: "已复制 Codex 临时连接命令")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    if let copiedHint {
                        Text(copiedHint)
                            .font(.system(size: 10))
                            .foregroundStyle(MotifTheme.emeraldOK)
                    }
                }

                if case .connected(_, _, let sessions) = store.mcpStatus, !sessions.isEmpty {
                    Divider()
                    VStack(alignment: .leading, spacing: 4) {
                        Text("活跃客户端 (\(sessions.count))")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(MotifTheme.inkSecondary)
                        ForEach(sessions) { sess in
                            HStack {
                                Image(systemName: "bolt.horizontal.circle.fill")
                                    .font(.system(size: 10))
                                    .foregroundStyle(MotifTheme.emeraldOK)
                                Text("\(sess.clientName) \(sess.clientVersion)")
                                    .font(.system(size: 11, design: .monospaced))
                                Spacer()
                            }
                        }
                    }
                }

                Divider()
                Button(role: .destructive) {
                    store.stopMCP()
                } label: {
                    Label("关闭服务并断开所有连接", systemImage: "stop.circle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            } else {
                Text("默认关闭，绝不写入任何 Agent 全局 MCP 配置文件。开启后仅监听本机回环地址，退出应用时自动终止。")
                    .font(.system(size: 10.5))
                    .foregroundStyle(MotifTheme.inkSecondary)
            }
        }
        .padding(14)
        .frame(width: 340)
    }

    private var mcpStatusDetail: String {
        switch store.mcpStatus {
        case .off: "状态：已关闭（未监听端口）"
        case .waiting(_, let port): "状态：等待连接（127.0.0.1:\(port)）"
        case .connected(_, let port, let sessions): "状态：已连接 · \(sessions.count) 个活跃会话（127.0.0.1:\(port)）"
        case .error(let msg): "状态：异常 · \(msg)"
        }
    }

    private var settingsPopoverView: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("工作台设置")
                .font(.system(size: 13, weight: .semibold))

            Toggle("画布显示选中边界框", isOn: $store.showSelectionBounds)
                .font(.system(size: 11.5))
            Toggle("编辑源码自动热更新预览", isOn: $store.autoUpdate)
                .font(.system(size: 11.5))
            Toggle("源码编辑器自动换行", isOn: $store.editorWordWrap)
                .font(.system(size: 11.5))
            Toggle("时间轴智能吸附", isOn: $store.timelineSnapEnabled)
                .font(.system(size: 11.5))
            Toggle("进入三维编辑器时自动附着摄影机", isOn: Binding(
                get: { store.threeView.automatic }, set: { store.threeView.requestAutomatic($0) }))
                .font(.system(size: 11.5))
                .alert("关闭自动附着摄影机？", isPresented: Binding(
                    get: { store.threeView.needsConfirmation },
                    set: { if !$0 { store.threeView.confirmDisable(false) } }
                )) {
                    Button("保持开启", role: .cancel) { store.threeView.confirmDisable(false) }
                    Button("仍然关闭", role: .destructive) { store.threeView.confirmDisable(true) }
                } message: {
                    Text("关闭后进入三维编辑器时将不再自动同步作品摄影机，编辑视口可能与当前作品画面不一致。仍可手动返回摄影机。")
                }

            HStack {
                Text("源码字号").font(.system(size: 11.5))
                Spacer()
                Stepper("\(Int(store.editorFontSize)) pt", value: $store.editorFontSize, in: 9...20, step: 1)
                    .font(.system(size: 11, design: .monospaced))
                    .controlSize(.small)
            }

            if !store.recentProjects.isEmpty {
                Divider()
                HStack {
                    Text("最近工程")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(MotifTheme.inkSecondary)
                    Spacer()
                    Button("清空") {
                        store.recentProjects = []
                        UserDefaults.standard.removeObject(forKey: "MotifCode.recentProjects")
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 10))
                    .foregroundStyle(MotifTheme.roseWarn)
                }
                ForEach(store.recentProjects.prefix(4), id: \.self) { path in
                    Button {
                        showSettingsPopover = false
                        Task { _ = await store.openProjectWithGuard(url: URL(fileURLWithPath: path)) }
                    } label: {
                        Text((path as NSString).lastPathComponent)
                            .font(.system(size: 11, design: .monospaced))
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(14)
        .frame(width: 265)
    }

    private func copyToPasteboard(_ text: String, hint: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copiedHint = hint
        Task {
            try? await Task.sleep(for: .seconds(2.5))
            await MainActor.run {
                if copiedHint == hint { copiedHint = nil }
            }
        }
    }

    private func toolbarIcon(_ icon: String, active: Bool, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(active ? MotifTheme.accent : MotifTheme.inkSecondary)
                .frame(width: 22, height: 22)
                .background(active ? MotifTheme.accentSoft : Color.clear, in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private func panelToggle(_ icon: String, active: Bool, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(active ? MotifTheme.accent : MotifTheme.inkSecondary)
                .frame(width: 22, height: 22)
                .background(active ? MotifTheme.accentSoft : Color.clear, in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .help(help)
    }
}

#if DEBUG
#Preview("Floating Toolbar · Edit Mode") {
    ZStack(alignment: .top) {
        MotifTheme.canvasBackdrop
        FloatingToolbarView(store: .previewMock(mode: .edit))
    }
    .frame(width: 1180, height: 64)
}

#Preview("Floating Toolbar · Export Mode") {
    ZStack(alignment: .top) {
        MotifTheme.canvasBackdrop
        FloatingToolbarView(store: .previewMock(mode: .export))
    }
    .frame(width: 1180, height: 64)
}
#endif

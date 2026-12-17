import MotifCore
import SwiftUI

/// Converged source-first vertical Liquid Glass tool rail.
/// Consolidates redundant traditional shape buttons into a single SVG Primitive group while
/// preserving every underlying VectorPathEngine & DrawingToolKind capability.
public struct DrawingToolbarView: View {
    @Bindable var store: WorkbenchStore
    private let compact: Bool

    public init(store: WorkbenchStore, compact: Bool = false) {
        self.store = store
        self.compact = compact
    }

    private var buttonHeight: CGFloat { compact ? 22 : 30 }

    private var isShapeToolActive: Bool {
        switch store.activeTool {
        case .rectangle, .ellipse, .line, .polygon, .star: true
        default: false
        }
    }

    private var activeShapeTool: DrawingToolKind {
        isShapeToolActive ? store.activeTool : .rectangle
    }

    public var body: some View {
        VStack(spacing: compact ? 1 : 4) {
            toolButton(.select)
            toolButton(.directSelect)

            Divider().frame(width: 20).padding(.vertical, 2)

            toolButton(.pen)
            toolButton(.pencil)

            // Consolidated SVG Shape Primitives (Rect / Ellipse / Line / Polygon / Star)
            Menu {
                ForEach([DrawingToolKind.rectangle, .ellipse, .line, .polygon, .star], id: \.self) { shape in
                    Button {
                        store.selectTool(shape)
                    } label: {
                        Label("\(shape.displayName) (\(shape.shortcutKey))", systemImage: shape.sfSymbol)
                    }
                }
            } label: {
                Image(systemName: activeShapeTool.sfSymbol)
                    .font(.system(size: 13, weight: isShapeToolActive ? .semibold : .medium))
                    .foregroundStyle(isShapeToolActive ? .white : MotifTheme.inkPrimary)
                    .frame(width: 30, height: buttonHeight)
                    .background(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(isShapeToolActive ? MotifTheme.accent : Color.clear)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 9))
            } primaryAction: {
                store.selectTool(activeShapeTool)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("SVG 基础图形（点击绘制，长按切换矩形/椭圆/直线/多边形/星形）")

            toolButton(.text)

            Divider().frame(width: 20).padding(.vertical, 2)

            // Unified Source Asset Import Menu (SVG / PNG·JPG / BGM Audio)
            Menu {
                Button {
                    store.importSVGFilePanel()
                } label: {
                    Label("导入 SVG 矢量（保留层级）", systemImage: "square.on.circle")
                }
                Button {
                    store.importImageFilePanel()
                } label: {
                    Label("导入图片资源（PNG / JPG）", systemImage: "photo")
                }
                Button {
                    store.importAudioFilePanel()
                } label: {
                    Label("导入 BGM 音频（WAV / MP3 / M4A / FLAC）", systemImage: "waveform")
                }
            } label: {
                Image(systemName: "square.and.arrow.down")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(MotifTheme.inkPrimary)
                    .frame(width: 30, height: buttonHeight)
                    .contentShape(RoundedRectangle(cornerRadius: 8))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("导入标准资源（SVG 矢量 / PNG·JPG 图片 / BGM 音频）")
        }
        .padding(.vertical, 7)
        .padding(.horizontal, 5)
        .motifFloatingGlass(cornerRadius: 16)
    }

    private func toolSymbol(for tool: DrawingToolKind) -> String {
        tool == .text ? "t.square" : tool.sfSymbol
    }

    private func toolButton(_ tool: DrawingToolKind) -> some View {
        let active = store.activeTool == tool
        return Button {
            store.selectTool(tool)
        } label: {
            Image(systemName: toolSymbol(for: tool))
                .font(.system(size: 13, weight: active ? .semibold : .medium))
                .foregroundStyle(active ? .white : MotifTheme.inkPrimary)
                .frame(width: 30, height: buttonHeight)
                .background(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(active ? MotifTheme.accent : Color.clear)
                )
                .contentShape(RoundedRectangle(cornerRadius: 9))
        }
        .buttonStyle(.plain)
        .help("\(tool.displayName) (\(tool.shortcutKey))")
    }
}

/// Contextual floating capsule above the canvas showing live controls for the active drawing or path-editing tool.
public struct DrawingToolContextBar: View {
    @Bindable var store: WorkbenchStore

    public init(store: WorkbenchStore) {
        self.store = store
    }

    public var body: some View {
        if store.activeTool != .select {
            HStack(spacing: 8) {
                Image(systemName: store.activeTool.sfSymbol)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(MotifTheme.accent)
                Text(store.activeTool.displayName)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(MotifTheme.inkPrimary)

                Divider().frame(height: 14)

                // Quick shape switcher when any SVG primitive tool is active
                if [.rectangle, .ellipse, .line, .polygon, .star].contains(store.activeTool) {
                    HStack(spacing: 3) {
                        ForEach([DrawingToolKind.rectangle, .ellipse, .line, .polygon, .star], id: \.self) { kind in
                            Button {
                                store.selectTool(kind)
                            } label: {
                                Image(systemName: kind.sfSymbol)
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(store.activeTool == kind ? .white : MotifTheme.inkPrimary)
                                    .frame(width: 22, height: 20)
                                    .background(store.activeTool == kind ? MotifTheme.accent : Color.white.opacity(0.75), in: RoundedRectangle(cornerRadius: 5))
                            }
                            .buttonStyle(.plain)
                            .help(kind.displayName)
                        }
                    }
                    Divider().frame(height: 14)
                }

                switch store.activeTool {
                case .pen:
                    let count = store.penSession.draft.anchors.count
                    Text(!store.penScopeIsCurrent ? "钢笔草稿已暂停，请返回原对象与编辑范围或取消" :
                         count == 0 ? "点击放点 · 拖拽拉出贝塞尔手柄" : "已放 \(count) 点 · 点击首点闭合")
                        .font(.system(size: 10.5))
                        .foregroundStyle(MotifTheme.inkSecondary)
                    if count >= 2 {
                        Button("完成开放") {
                            Task { _ = await store.commitPenSession(close: false) }
                        }
                        .disabled(!store.penScopeIsCurrent)
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                    if count >= 3 {
                        Button("闭合路径") {
                            Task { _ = await store.commitPenSession(close: true) }
                        }
                        .disabled(!store.penScopeIsCurrent)
                        .buttonStyle(.borderedProminent)
                        .tint(MotifTheme.accent)
                        .controlSize(.mini)
                    }
                    if count > 0 {
                        Button("取消") {
                            store.cancelPenDraft()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }

                case .directSelect:
                    if let path = store.activeVectorPath, !path.subpaths.isEmpty {
                        let spIdx = min(store.selectedSubpathIndex, path.subpaths.count - 1)
                        let sp = path.subpaths[spIdx]
                        Text("\(sp.anchors.count) 锚点 · \(sp.closed ? "闭合" : "开放")")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(MotifTheme.inkSecondary)

                        Button("中点加点") {
                            Task { _ = await store.performPathOperation(.insertAnchor) }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)

                        Button("删点") {
                            Task { _ = await store.performPathOperation(.deleteAnchor) }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)

                        Button("平滑/尖角") {
                            Task { _ = await store.performPathOperation(.setAnchorKind) }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)

                        Button(sp.closed ? "断开" : "闭合") {
                            Task { _ = await store.performPathOperation(.toggleClose) }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)

                        Button("拆分") {
                            Task { _ = await store.performPathOperation(.splitAtAnchor) }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)

                        if path.subpaths.count > 1 || !sp.closed {
                            Button("连接") {
                                Task { _ = await store.performPathOperation(.joinSubpaths) }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }
                    } else {
                        Text("选择矢量图层以编辑锚点与控制柄")
                            .font(.system(size: 10.5))
                            .foregroundStyle(MotifTheme.inkSecondary)
                    }

                case .rectangle:
                    Text("圆角")
                        .font(.system(size: 10.5))
                        .foregroundStyle(MotifTheme.inkSecondary)
                    Slider(value: $store.shapeCornerRadius, in: 0...120, step: 2)
                        .frame(width: 80)
                        .tint(MotifTheme.accent)
                    Text("\(Int(store.shapeCornerRadius))")
                        .font(.system(size: 10.5, design: .monospaced))
                        .frame(width: 26, alignment: .trailing)

                case .polygon:
                    Text("边数")
                        .font(.system(size: 10.5))
                        .foregroundStyle(MotifTheme.inkSecondary)
                    Stepper("\(store.polygonSides)", value: $store.polygonSides, in: 3...24)
                        .font(.system(size: 10.5, design: .monospaced))
                        .controlSize(.small)

                case .star:
                    Text("角数")
                        .font(.system(size: 10.5))
                        .foregroundStyle(MotifTheme.inkSecondary)
                    Stepper("\(store.starPoints)", value: $store.starPoints, in: 3...20)
                        .font(.system(size: 10.5, design: .monospaced))
                        .controlSize(.small)
                    Text("内径")
                        .font(.system(size: 10.5))
                        .foregroundStyle(MotifTheme.inkSecondary)
                    Slider(value: $store.starInnerRatio, in: 0.2...0.85, step: 0.05)
                        .frame(width: 66)
                        .tint(MotifTheme.accent)

                case .pencil:
                    Text("拖拽绘制自由路径（自动简化为贝塞尔）")
                        .font(.system(size: 10.5))
                        .foregroundStyle(MotifTheme.inkSecondary)

                case .ellipse, .line:
                    Text("拖拽绘制（Shift 锁定比例/45°）")
                        .font(.system(size: 10.5))
                        .foregroundStyle(MotifTheme.inkSecondary)

                case .text:
                    Text("点击画布插入标准 <text> 图层")
                        .font(.system(size: 10.5))
                        .foregroundStyle(MotifTheme.inkSecondary)

                case .select:
                    EmptyView()
                }

                Button {
                    store.selectTool(.select)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(MotifTheme.inkSecondary)
                }
                .buttonStyle(.plain)
                .help("返回选择工具 (V / Esc)")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .motifCapsuleGlass()
        }
    }
}

#if DEBUG
#Preview("Drawing Toolbar · Converged Liquid Glass") {
    ZStack {
        MotifTheme.canvasBackdrop
        HStack(spacing: 18) {
            DrawingToolbarView(store: .previewMock())
            VStack(spacing: 12) {
                let s1 = WorkbenchStore.previewMock()
                let _ = (s1.activeTool = .pen)
                DrawingToolContextBar(store: s1)
                let s2 = WorkbenchStore.previewMock()
                let _ = (s2.activeTool = .star)
                DrawingToolContextBar(store: s2)
            }
        }
        .padding(20)
    }
    .frame(width: 660, height: 340)
}
#endif

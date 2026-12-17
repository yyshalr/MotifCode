import AppKit
import MotifCore
import SwiftUI

/// High-clarity solid white multi-tab source editor backed by AppKit `NSTextView` + `LineNumberRulerView`.
/// Fills its resizable workspace pane with zero cramped clipping, clear callsite/definition breadcrumbs,
/// and non-intrusive inline find.
public struct SourceEditorView: View {
    @Bindable var store: WorkbenchStore
    @State private var fileFilter: String = ""
    @State private var showFilePopover: Bool = false
    @State private var findMatchIndex: Int = 0

    public init(store: WorkbenchStore) {
        self.store = store
    }

    public var body: some View {
        VStack(spacing: 0) {
            // Multi-tab header bar
            HStack(spacing: 6) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(store.openTabs, id: \.self) { file in
                            tabChip(file)
                        }
                    }
                    .padding(.vertical, 5)
                }

                // File switcher (+)
                Button {
                    showFilePopover.toggle()
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(MotifTheme.accent)
                        .frame(width: 22, height: 22)
                        .background(MotifTheme.accentSoft, in: Circle())
                }
                .buttonStyle(.plain)
                .help("打开工程中的其它源文件")
                .popover(isPresented: $showFilePopover) {
                    filePickerPopover
                }

                if !store.autoUpdate {
                    Button {
                        Task { await store.manualRefreshStage() }
                    } label: {
                        Label("刷新预览", systemImage: "arrow.clockwise")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(MotifTheme.accent, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("自动热更新已关闭，点击手动刷新画布预览")
                }

                Divider().frame(height: 12)

                Button {
                    store.editorWordWrap.toggle()
                } label: {
                    Image(systemName: "arrow.turn.down.left")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(store.editorWordWrap ? MotifTheme.accent : MotifTheme.inkSecondary)
                }
                .buttonStyle(.plain)
                .help(store.editorWordWrap ? "关闭自动换行" : "开启自动换行")

                HStack(spacing: 2) {
                    Button { store.editorFontSize = max(9, store.editorFontSize - 1) } label: {
                        Text("A-").font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(MotifTheme.inkSecondary)
                    }
                    .buttonStyle(.plain)
                    .help("缩小字号")

                    Button { store.editorFontSize = min(20, store.editorFontSize + 1) } label: {
                        Text("A+").font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(MotifTheme.inkSecondary)
                    }
                    .buttonStyle(.plain)
                    .help("放大字号")
                }

                Button {
                    store.showFindBar.toggle()
                } label: {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11))
                        .foregroundStyle(store.showFindBar ? MotifTheme.accent : MotifTheme.inkSecondary)
                }
                .buttonStyle(.plain)
                .help("行内查找 (⌘F)")
            }
            .padding(.horizontal, 10)
            .background(MotifTheme.surfaceSubtle)

            Divider().overlay(MotifTheme.hairline)

            // Find bar (⌘F)
            if store.showFindBar {
                let totalMatches = matchCount(in: currentText, query: store.findQuery)
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 10.5))
                        .foregroundStyle(MotifTheme.inkSecondary)
                    TextField("在当前文件查找…", text: $store.findQuery)
                        .textFieldStyle(.plain)
                        .font(.system(size: 11.5, design: .monospaced))
                        .onChange(of: store.findQuery) { _, _ in findMatchIndex = 0 }
                        .onSubmit {
                            if totalMatches > 0 { findMatchIndex = (findMatchIndex + 1) % totalMatches }
                        }
                    if !store.findQuery.isEmpty {
                        Text(totalMatches > 0 ? "\(min(findMatchIndex + 1, totalMatches))/\(totalMatches)" : "0 匹配")
                            .font(.system(size: 10, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(MotifTheme.inkSecondary)
                        Button {
                            if totalMatches > 0 { findMatchIndex = (findMatchIndex - 1 + totalMatches) % totalMatches }
                        } label: {
                            Image(systemName: "chevron.up").font(.system(size: 9.5, weight: .semibold))
                        }
                        .buttonStyle(.plain)
                        Button {
                            if totalMatches > 0 { findMatchIndex = (findMatchIndex + 1) % totalMatches }
                        } label: {
                            Image(systemName: "chevron.down").font(.system(size: 9.5, weight: .semibold))
                        }
                        .buttonStyle(.plain)
                    }
                    Button { store.showFindBar = false } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.white)
                Divider().overlay(MotifTheme.hairline)
            }

            // Context Breadcrumb Bar (Selected Layer Callsite ↔ Definition + Highlighted Range)
            if let loc = store.highlightedLocation, loc.file == store.activeTab {
                let resolvedLine = resolvedLogicalLine(for: loc)
                HStack(spacing: 6) {
                    Image(systemName: "scope")
                        .font(.system(size: 10))
                        .foregroundStyle(MotifTheme.accent)
                    Text("\(loc.label ?? (loc.file as NSString).lastPathComponent) · 第 \(resolvedLine) 行")
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(MotifTheme.accent)
                        .lineLimit(1)
                    Spacer()

                    if let sel = store.selectedLayer {
                        if let call = sel.mapping.callsite, call != loc {
                            Button("切至调用位置") { store.jumpToLocation(call) }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                        }
                        if let def = sel.mapping.definition, def != loc {
                            Button("切至公共定义") { store.jumpToLocation(def) }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                        }
                    }

                    Button { store.highlightedLocation = nil } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9))
                            .foregroundStyle(MotifTheme.inkSecondary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(MotifTheme.accentSoft)
            } else if !store.activeTab.isEmpty {
                // Subtle file path & memory sync bar
                HStack(spacing: 6) {
                    Text(store.activeTab)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(MotifTheme.inkSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    if store.dirtyFiles.contains(store.activeTab) {
                        Text("内存草稿 · 未落盘")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(MotifTheme.amberDirty)
                    } else {
                        Text(store.autoUpdate ? "内存实时同步" : "手动刷新模式")
                            .font(.system(size: 9.5))
                            .foregroundStyle(MotifTheme.inkSecondary.opacity(0.8))
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Color.white)
                Divider().overlay(MotifTheme.hairline.opacity(0.6))
            }

            // Native synchronized line-number + code editor
            if !store.activeTab.isEmpty {
                codeBody
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "doc.plaintext")
                        .font(.system(size: 26, weight: .light))
                        .foregroundStyle(MotifTheme.inkSecondary)
                    Text("选择文件或在画布中定位对象以查看源码")
                        .font(.system(size: 12))
                        .foregroundStyle(MotifTheme.inkSecondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.white)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(MotifTheme.surfaceSolid)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(MotifTheme.hairline, lineWidth: 1)
        )
        .shadow(color: Color(red: 0.20, green: 0.17, blue: 0.38).opacity(0.07), radius: 14, y: 5)
    }

    private var currentText: String {
        store.editorText(for: store.activeTab)
    }

    @ViewBuilder
    private var codeBody: some View {
        let file = store.activeTab
        let documentID = store.draft.version?.documentId
        let loc = (store.highlightedLocation?.file == file) ? store.highlightedLocation : nil
        let targetRange: NSRange? = loc.flatMap { l in
            let len = (currentText as NSString).length
            guard l.start >= 0, l.start <= len else { return nil }
            let end = min(max(l.start, l.end), len)
            return NSRange(location: l.start, length: max(0, end - l.start))
        }
        let targetLine: Int? = loc.map(resolvedLogicalLine(for:))

        MotifCodeTextView(
            text: currentText,
            highlightedRange: targetRange,
            highlightedLine: targetLine,
            findQuery: store.showFindBar ? store.findQuery : "",
            findMatchIndex: findMatchIndex,
            fontSize: CGFloat(store.editorFontSize),
            wordWrap: store.editorWordWrap
        ) { previous, current in
            guard store.draft.version?.documentId == documentID else { return }
            store.enqueueSourceText(file: file, newText: current, basedOn: previous)
        }
        .id([documentID, file])
        .background(Color.white)
    }

    private func resolvedLogicalLine(for loc: SourceLocation) -> Int {
        let nsText = currentText as NSString
        if loc.start >= 0 && loc.start <= nsText.length && (loc.end > loc.start || loc.line == nil) {
            return MotifCodeTextView.Coordinator.logicalLineNumber(in: nsText, utf16Offset: loc.start)
        }
        return max(1, loc.line ?? 1)
    }

    private func tabChip(_ file: String) -> some View {
        let active = store.activeTab == file
        let dirty = store.dirtyFiles.contains(file)
        return HStack(spacing: 5) {
            if dirty {
                Circle()
                    .fill(MotifTheme.amberDirty)
                    .frame(width: 6, height: 6)
            }
            Text((file as NSString).lastPathComponent)
                .font(.system(size: 11, weight: active ? .semibold : .regular, design: .monospaced))
                .foregroundStyle(active ? MotifTheme.inkPrimary : MotifTheme.inkSecondary)
            Button {
                store.closeFileTab(file)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(MotifTheme.inkSecondary.opacity(0.7))
            }
            .buttonStyle(.plain)
            .help(dirty ? "关闭标签页（将提示保存未保存修改）" : "关闭标签页")
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4.5)
        .background(active ? Color.white : Color.clear, in: RoundedRectangle(cornerRadius: 7))
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .stroke(active ? MotifTheme.hairline : Color.clear, lineWidth: 1)
        )
        .onTapGesture { store.activeTab = file }
    }

    private var filePickerPopover: some View {
        let allFiles = store.files.keys.sorted()
        let filtered = fileFilter.isEmpty
            ? allFiles
            : allFiles.filter { $0.localizedCaseInsensitiveContains(fileFilter) }
        return VStack(spacing: 8) {
            if allFiles.count > 6 {
                TextField("筛选源文件 (\(allFiles.count))…", text: $fileFilter)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11.5))
            }
            List(filtered, id: \.self) { file in
                Button {
                    store.openFileTab(file)
                    showFilePopover = false
                } label: {
                    HStack {
                        Text(file)
                            .font(.system(size: 11.5, design: .monospaced))
                        Spacer()
                        if store.dirtyFiles.contains(file) {
                            Circle().fill(MotifTheme.amberDirty).frame(width: 6, height: 6)
                        }
                    }
                }
                .buttonStyle(.plain)
            }
            .listStyle(.plain)
        }
        .padding(10)
        .frame(width: 310, height: 320)
    }

    private func matchCount(in text: String, query: String) -> Int {
        guard !query.isEmpty else { return 0 }
        return max(0, text.lowercased().components(separatedBy: query.lowercased()).count - 1)
    }
}

public struct DiffSheetView: View {
    @Bindable var store: WorkbenchStore
    @Environment(\.dismiss) private var dismiss

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("内存草稿 Diff 审查", systemImage: "doc.text.magnifyingglass")
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                Button("关闭") { dismiss() }
                    .buttonStyle(.bordered)
            }

            if store.diffItems.isEmpty {
                Text("当前无未保存修改（工作区与磁盘一致）。")
                    .foregroundStyle(MotifTheme.inkSecondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(store.diffItems) { item in
                            VStack(alignment: .leading, spacing: 6) {
                                Text(item.file)
                                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(MotifTheme.accent)
                                VStack(alignment: .leading, spacing: 2) {
                                    ForEach(Array(item.unifiedDiff.components(separatedBy: "\n").enumerated()), id: \.offset) { _, line in
                                        Text(line)
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(
                                                line.hasPrefix("+") ? MotifTheme.emeraldOK :
                                                line.hasPrefix("-") ? MotifTheme.roseWarn :
                                                MotifTheme.inkPrimary
                                            )
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 1)
                                            .background(
                                                line.hasPrefix("+") ? MotifTheme.emeraldOK.opacity(0.08) :
                                                line.hasPrefix("-") ? MotifTheme.roseWarn.opacity(0.08) :
                                                Color.clear
                                            )
                                    }
                                }
                                .padding(8)
                                .background(Color.white, in: RoundedRectangle(cornerRadius: 8))
                                .overlay(RoundedRectangle(cornerRadius: 8).stroke(MotifTheme.hairline))
                            }
                        }
                    }
                }
            }
        }
        .padding(18)
        .frame(width: 680, height: 460)
        .background(MotifTheme.canvasBackdrop)
    }
}

#if DEBUG
#Preview("Source Editor · High Clarity") {
    ZStack {
        MotifTheme.canvasBackdrop
        SourceEditorView(store: .previewMock())
            .frame(width: 460, height: 540)
            .padding()
    }
    .frame(width: 500, height: 580)
}
#endif

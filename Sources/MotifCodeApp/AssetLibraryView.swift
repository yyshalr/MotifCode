import AVFoundation
import MotifCore
import SwiftUI

struct AssetLibraryView: View {
    @Bindable var store: WorkbenchStore
    @State private var query = ""
    @State private var category = ""
    @State private var preview: NSImage?
    @State private var waveform: AudioWaveform?
    @State private var previewNote: String?
    @State private var remove: LibraryAsset?
    @State private var showHidden = false
    @State private var previewTask: Task<Void, Never>?
    @State private var previewKey: String?

    private var library: AssetLibrary { store.library }
    private static let groups = [
        ("image", "图片", "photo"), ("svg", "矢量", "point.topleft.down.to.point.bottomright.curvepath"),
        ("audio", "音频", "waveform"), ("video", "视频", "film"), ("generator", "生成器", "sparkles"),
        ("html", "HTML", "rectangle.on.rectangle"), ("style", "CSS", "paintbrush"),
        ("script", "脚本", "curlybraces"), ("model", "三维模型", "cube")
    ]
    private var rows: [LibraryAsset] {
        let items = library.personalTab ? library.favorites : library.records
        return items.filter { asset in
            (showHidden || !library.hidden.contains(asset.id)) &&
            (category.isEmpty || category == asset.item.kind || category == "missing" && asset.item.missing) &&
            (query.isEmpty || asset.item.path.localizedCaseInsensitiveContains(query) ||
             asset.title.localizedCaseInsensitiveContains(query))
        }.sorted {
            if $0.item.kind == $1.item.kind { return $0.title.localizedStandardCompare($1.title) == .orderedAscending }
            return $0.item.kind < $1.item.kind
        }
    }

    var body: some View {
        @Bindable var library = library
        let items = rows
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("素材库", systemImage: "square.grid.2x2").font(.system(size: 13, weight: .semibold))
                Spacer()
                Button { library.importPanel(store) } label: { Image(systemName: "plus") }
                    .help("添加素材及依赖到工程").accessibilityLabel("添加工程素材")
                    .disabled(store.projectRoot == nil)
                Menu {
                    Toggle("显示已移除的列表项", isOn: $showHidden)
                    Divider()
                    Button("添加文件…") { library.importPanel(store) }
                    Button("导入图片至画布…") { store.importImageFilePanel() }
                    Button("导入 SVG 图层…") { store.importSVGFilePanel() }
                    Button("设为背景音乐…") { store.importAudioFilePanel() }
                } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).fixedSize()
            }
            .buttonStyle(.plain)
            Picker("范围", selection: $library.personalTab) {
                Text("工程").tag(false)
                Text("收藏").tag(true)
            }
            .pickerStyle(.segmented).labelsHidden()
            HStack(spacing: 6) {
                TextField("查找素材", text: $query).textFieldStyle(.roundedBorder)
                Picker("分类", selection: $category) {
                    Text("全部").tag("")
                    ForEach(Self.groups, id: \.0) { group in Text(group.1).tag(group.0) }
                    Text("缺失").tag("missing")
                }
                .labelsHidden().frame(width: 74)
            }
            .controlSize(.small)
            if let error = library.error {
                HStack(alignment: .top) {
                    Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled)
                    Button { library.error = nil } label: { Image(systemName: "xmark") }.buttonStyle(.plain)
                }
            }
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(items) { asset in
                        row(asset).contentShape(Rectangle())
                            .onTapGesture { library.selection = asset.id }
                            .modifier(TimelineDragSource(store: store, item: .asset(asset.drag), title: asset.title))
                            .contextMenu { menu(asset) }
                    }
                    if items.isEmpty {
                        Text(library.personalTab ? "在工程素材上选择“加入收藏”可跨工程使用。" : "没有匹配的素材")
                            .font(.caption).foregroundStyle(.secondary).padding(.top, 8)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let asset = items.first(where: { $0.id == library.selection }) {
                Divider()
                details(asset)
            } else {
                Text("拖至时间轴，选择区间和容器").font(.caption).foregroundStyle(.secondary)
            }
        }
        .font(.system(size: 11))
        .padding(11)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .motifFloatingGlass(cornerRadius: 16)
        .task(id: store.bridge == nil ? nil : store.draft.version) {
            resetPreview()
            await library.update(store)
        }
        .onChange(of: library.selection) { if previewKey != library.selection { resetPreview() } }
        .onDisappear { resetPreview() }
        .sheet(item: $library.placement) { placement in
            AssetPlacementSheet(store: store, placement: placement)
        }
        .confirmationDialog("移除“\(remove?.title ?? "")”的收藏副本？", isPresented: Binding(
            get: { remove != nil }, set: { if !$0 { remove = nil } }), presenting: remove) { asset in
                Button("将收藏副本移到废纸篓", role: .destructive) {
                    do { if let key = asset.favorite { try library.removeFavorite(key) } }
                    catch { library.error = error.localizedDescription }
                }
                Button("取消", role: .cancel) {}
            } message: { _ in Text("已放入工程的文件和实例会保留。") }
    }

    private func row(_ asset: LibraryAsset) -> some View {
        let kind = Self.groups.first { $0.0 == asset.item.kind }
        return HStack(spacing: 7) {
            Image(systemName: asset.item.missing ? "exclamationmark.triangle" : kind?.2 ?? "paperclip")
                .font(.system(size: 14, weight: .medium)).frame(width: 21)
                .foregroundStyle(asset.item.missing ? MotifTheme.amberDirty : MotifTheme.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text(asset.title).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                Text(asset.item.missing ? "文件缺失" : library.hidden.contains(asset.id) ? "已从列表移除" : kind?.1 ?? "依赖")
                    .font(.system(size: 9.5)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if !asset.item.uses.isEmpty {
                Text("\(asset.item.uses.count)").monospacedDigit().foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 5).padding(.horizontal, 6)
        .background(asset.id == library.selection ? MotifTheme.accentSoft : .clear, in: RoundedRectangle(cornerRadius: 7))
        .help(asset.item.path)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("素材 \(asset.title)")
    }

    @ViewBuilder private func menu(_ asset: LibraryAsset) -> some View {
        if !asset.item.missing {
            Button("摆放到播放头…") { place(asset) }
            Button("隔离预览") { showPreview(asset) }
        }
        if asset.favorite == nil {
            if store.files[asset.item.path] != nil {
                Button("在源码中打开") { store.openFileTab(asset.item.path); store.showSourceDrawer = true }
            }
            Button("加入收藏") {
                Task {
                    do { try await library.save(asset, from: store) }
                    catch { library.error = error.localizedDescription }
                }
            }.disabled(asset.item.missing)
            if library.hidden.contains(asset.id) {
                Button("恢复列表项") { library.hidden.remove(asset.id) }
            } else {
                Button("从列表移除，保留工程文件") { library.hidden.insert(asset.id) }
            }
        } else {
            Button("移除收藏副本…") { remove = asset }
        }
    }

    @ViewBuilder private func details(_ asset: LibraryAsset) -> some View {
        if let waveform {
            Canvas { context, size in
                var line = Path()
                let step = size.width / CGFloat(max(1, waveform.peaks.count))
                let scale = size.height * 0.46 / CGFloat(max(0.001, waveform.peaks.max() ?? 1))
                for (index, peak) in waveform.peaks.enumerated() {
                    let x = (CGFloat(index) + 0.5) * step
                    let h = max(0.5, CGFloat(peak) * scale)
                    line.move(to: CGPoint(x: x, y: size.height * 0.5 - h))
                    line.addLine(to: CGPoint(x: x, y: size.height * 0.5 + h))
                }
                context.stroke(line, with: .color(.accentColor), lineWidth: max(step * 0.8, 0.6))
            }.frame(height: 72).accessibilityLabel("音频波形")
        } else if let preview {
            Image(nsImage: preview).resizable().scaledToFit().frame(maxHeight: 110)
                .frame(maxWidth: .infinity).background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
        }
        Text(asset.item.path).font(.system(size: 10)).lineLimit(2).textSelection(.enabled)
        if let previewNote { Text(previewNote).font(.caption).foregroundStyle(.secondary) }
        if !asset.item.uses.isEmpty {
            Menu("定位使用处 · \(asset.item.uses.count)") {
                ForEach(Array(asset.item.uses.enumerated()), id: \.offset) { _, use in
                    let name = use.symbol ?? use.layerId ?? "\(use.file) · \(use.start)"
                    let time = use.time.map { " · " + $0.formatted(.number.precision(.fractionLength(0...6))) + "s" } ?? ""
                    Button(name + time) {
                        Task { await library.visit(use, in: store) }
                    }
                    if let args = use.args, !args.isEmpty, let key = use.layerId, asset.item.definition != nil {
                        Button("修改 \(key) 的参数" + time + "…") {
                            Task { await library.configure(use, of: asset, in: store) }
                        }
                    }
                }
            }
            .controlSize(.small)
        }
        HStack {
            Button("预览") { showPreview(asset) }.disabled(asset.item.missing)
            Button("摆放…") { place(asset) }.disabled(asset.item.missing || store.projectRoot == nil)
            Spacer()
            Menu { menu(asset) } label: { Image(systemName: "ellipsis") }.fixedSize()
        }
        .controlSize(.small)
    }

    private func place(_ asset: LibraryAsset) {
        library.drop(asset.drag, in: store, at: store.currentTime, on: store.selectedLayer)
    }

    private func resetPreview() {
        previewTask?.cancel()
        previewKey = nil
        preview = nil
        waveform = nil
        previewNote = nil
    }

    private func showPreview(_ asset: LibraryAsset) {
        library.selection = asset.id
        resetPreview()
        previewKey = asset.id
        previewTask = Task {
            do {
                guard let client = store.bridge, let version = library.version, version == store.draft.version else { return }
                var source = try library.source(asset)
                if let params = asset.item.parameters, !params.isEmpty {
                    source["args"] = .array(params.map { _ in .number(8) })
                }
                let input = try await client.assetPreview(source)
                if asset.item.kind == "audio" {
                    let wave = try await input.audioEnvelope()
                    try Task.checkCancellation()
                    guard version == store.draft.version, library.selection == asset.id else { return }
                    waveform = wave
                    previewNote = String(format: "波形 · %.3g 秒 · 静音预览", wave.duration)
                    return
                }
                let result = try await OffscreenWKRenderer.previewAsset(input)
                try Task.checkCancellation()
                guard version == store.draft.version, library.selection == asset.id else { return }
                preview = result
                if asset.item.kind == "model" {
                    previewNote = "模型预览 · 独立取景"
                } else {
                    previewNote = asset.item.parameters?.isEmpty == false ? "示例参数为 8 · 0.5 秒" : "0.5 秒 · 静音预览"
                }
            } catch {
                if !Task.isCancelled { previewNote = error.localizedDescription }
            }
        }
    }
}

// SwiftUI's numeric TextField parses its formatted text on focus loss.
// Keep untouched values bit-exact, including the inclusive edge at 52/24.
struct PlacementNumberField: View {
    let title: String
    @Binding var value: Double
    @State private var input: String?

    var body: some View {
        TextField(title, text: Binding(get: { input ?? String(value) }, set: {
            input = $0
            value = Double($0.replacingOccurrences(of: ",", with: ".")) ?? .nan
        }))
    }
}

private struct AssetPlacementSheet: View {
    @Bindable var store: WorkbenchStore
    let placement: AssetLibrary.Placement
    @State private var start: Double
    @State private var end: Double
    @State private var offset: Double = 0
    @State private var rate: Double = 1
    @State private var volume: Double = 1
    @State private var x: Double = 0
    @State private var y: Double = 0
    @State private var z: Double = 0
    @State private var planeWidth = 1.0
    @State private var planeHeight = 1.0
    @State private var width: Double
    @State private var height: Double
    @State private var bindTime = true
    @State private var fixedFirst = "8"
    @State private var arguments: [String]
    @State private var parent: String
    @State private var busy = false
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss

    init(store: WorkbenchStore, placement: AssetLibrary.Placement) {
        self.store = store
        self.placement = placement
        _start = State(initialValue: placement.start)
        _end = State(initialValue: min(placement.start + 3, store.duration))
        _width = State(initialValue: store.stageViewBox.w)
        _height = State(initialValue: store.stageViewBox.h)
        _parent = State(initialValue: placement.parentId ?? "")
        let names = placement.asset.item.parameters ?? []
        if let args = placement.configure?.arguments, placement.asset.item.firstParameter != nil, args.count == names.count + 1 {
            _bindTime = State(initialValue: false)
            _fixedFirst = State(initialValue: args[0])
            _arguments = State(initialValue: Array(args.dropFirst()))
        } else {
            _arguments = State(initialValue: placement.configure?.arguments ?? names.map { _ in "8" })
        }
    }

    private var groups: [MotifLayer] {
        func collect(_ layers: [MotifLayer]) -> [MotifLayer] {
            layers.flatMap { layer in
                let kind = placement.asset.item.kind
                let include = (["g","svg","a"].contains(layer.tag) && !layer.isHTML && kind != "model")
                    || (["model","image"].contains(kind) && layer.spatialContainer)
                return (include ? [layer] : []) + collect(layer.children)
            }
        }
        return collect(store.layers)
    }

    private var spatial: Bool {
        !parent.isEmpty && store.findLayer(id: parent, in: store.layers)?.three != nil
    }

    var body: some View {
        let item = placement.asset.item
        VStack(alignment: .leading, spacing: 14) {
            Label(placement.configure.map { "修改 \($0.layerId) 的参数" } ?? "摆放素材", systemImage: "square.and.arrow.down")
                .font(.headline)
            Text(placement.asset.title).font(.system(.body, design: .monospaced)).lineLimit(2)
            if placement.configure == nil {
                Picker("容器", selection: $parent) {
                    Text(item.kind == "model" ? "选择场景或三维组" : "画面根节点").tag("")
                    ForEach(groups, id: \.permanentId) { group in Text(group.label).tag(group.permanentId) }
                }
                HStack { field("入点（秒）", $start); field("出点（秒）", $end) }
                HStack {
                    field("X", $x)
                    field("Y", $y)
                    if spatial { field("Z", $z) }
                }
                if spatial && item.kind == "image" {
                    HStack { field("平面宽", $planeWidth); field("平面高", $planeHeight) }
                } else if !["script","generator","model"].contains(item.kind) {
                    HStack { field("宽度", $width); field("高度", $height) }
                }
                if let first = item.firstParameter {
                    Toggle("将 \(first) 绑定到局部时间（秒）", isOn: $bindTime)
                }
                if ["audio","video"].contains(item.kind) || (bindTime && item.firstParameter != nil) {
                    HStack { field("取源偏移", $offset); field("速率", $rate) }
                    if ["audio","video"].contains(item.kind) {
                        Slider(value: $volume, in: 0...1) { Text("音量 \(Int((volume * 100).rounded()))%") }
                    }
                }
            }
            if !bindTime, let name = item.firstParameter {
                LabeledContent(name) { TextField("数字或文本", text: $fixedFirst).frame(maxWidth: 220) }
            }
            ForEach(arguments.indices, id: \.self) { i in
                if let names = item.parameters, i < names.count {
                    LabeledContent(names[i]) { TextField("数字或文本", text: $arguments[i]).frame(maxWidth: 220) }
                }
            }
            if let error { Text(error).font(.callout).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(placement.configure == nil ? "摆放" : "应用") { submit() }
                    .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
            }
        }
        .disabled(busy)
        .interactiveDismissDisabled(busy)
        .padding(22)
        .frame(width: 420)
    }

    private func field(_ title: String, _ value: Binding<Double>) -> some View {
        LabeledContent(title) {
            PlacementNumberField(title: title, value: value)
                .labelsHidden().multilineTextAlignment(.trailing).frame(width: 84)
        }
        .frame(maxWidth: .infinity)
    }

    private func submit() {
        guard [start, end, x, y, z, width, height, planeWidth, planeHeight, rate, offset].allSatisfy(\.isFinite) else {
            error = "请输入有效数值"
            return
        }
        guard store.draft.version == placement.version else { error = "工作区已变化，请重新选择素材"; return }
        busy = true
        Task {
            defer { busy = false }
            do {
                let id = placement.configure?.layerId ?? store.nextAssetID()
                var intent = placement.configure?.target ?? ["layerId": .string(id)]
                if placement.configure == nil {
                    intent.merge(try store.library.source(placement.asset)) { $1 }
                    intent["parentId"] = parent.isEmpty ? nil : .string(parent)
                    intent["start"] = .number(start)
                    intent["end"] = .number(end)
                    intent["x"] = .number(x)
                    intent["y"] = .number(y)
                    if spatial {
                        intent["z"] = .number(z)
                        if placement.asset.item.kind == "image" {
                            intent["width"] = .number(planeWidth)
                            intent["height"] = .number(planeHeight)
                        }
                    } else {
                        intent["rate"] = .number(rate)
                        intent["offset"] = .number(offset)
                        intent["volume"] = .number(volume)
                        intent["width"] = .number(width)
                        intent["height"] = .number(height)
                    }
                }
                if placement.configure == nil, placement.asset.item.firstParameter != nil {
                    intent["bindTime"] = .bool(bindTime)
                }
                let values = bindTime ? arguments : [fixedFirst] + arguments
                if !values.isEmpty {
                    intent["args"] = .array(values.map { value in
                        (try? JSONDecoder().decode(MotifJSONValue.self, from: Data(value.utf8))) ?? .string(value)
                    })
                }
                let previous = store.stageReadyGeneration
                let method = placement.configure == nil ? "asset.place" : "asset.configure"
                let receipt = await store.changeAsset(method, intent, expectedVersion: placement.version)
                guard receipt.applied else { error = receipt.reason ?? "无法验证素材"; return }
                if placement.configure == nil, store.autoUpdate, await store.waitForStageReload(previousGeneration: previous) {
                    await store.seek(to: start)
                    if let layer = store.placedObject(id, parent: parent) {
                        store.selectLayer(layer.id, jumpToSource: false)
                        store.revealInTimeline(layer)
                    }
                }
                dismiss()
            } catch { self.error = error.localizedDescription }
        }
    }
}

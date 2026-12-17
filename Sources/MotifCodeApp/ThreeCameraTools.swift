import MotifCore
import SwiftUI

struct ThreeCameraTools: View {
    let store: WorkbenchStore
    private var monitor: ThreeMonitor { store.threeView }
    @State private var adding = false

    var body: some View {
        HStack(spacing: 10) {
            if let lens = monitor.camera {
                Image(systemName: monitor.attached ? "camera.fill" : "rotate.3d")
                    .foregroundStyle(MotifTheme.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text(monitor.attached ? "作品摄影机" : "自由观察")
                        .font(.caption.bold())
                    Text(monitor.attached
                         ? (lens.symbol ?? lens.label) + (lens.kind == "OrthographicCamera" ? " · 正交" : " · 透视")
                         : "拖动旋转 · ⇧ 拖动平移 · 捏合缩放")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                if !monitor.attached {
                    Button { monitor.navigate(yaw:0,pitch:0,panX:0,panY:0,zoom:-0.15) } label: {
                        Image(systemName: "minus.magnifyingglass")
                    }.help("拉远")
                    Button { monitor.navigate(yaw:0,pitch:0,panX:0,panY:0,zoom:0.15) } label: {
                        Image(systemName: "plus.magnifyingglass")
                    }.help("拉近")
                    Button("返回摄影机") { monitor.attach() }
                } else {
                    Button("脱离摄影机") { monitor.detach() }
                }
            }
            if let parent = store.spatialParent(for: store.selectedLayer) {
                Button { adding = true } label: {
                    Image(systemName: "plus.viewfinder")
                }
                .help("在三维容器中创建几何体")
                .accessibilityLabel("创建三维几何体")
                .popover(isPresented: $adding, arrowEdge: .top) {
                    GeometryInsertion(store: store, parent: parent)
                }
            }
            if let warning = monitor.warning {
                Label(warning, systemImage: "info.circle").font(.caption)
                    .frame(maxWidth: 280).lineLimit(2).help(warning)
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .padding(.horizontal,14)
        .padding(.vertical,7)
        .motifCapsuleGlass()
    }
}

struct FreeCameraSurface: View {
    let store: WorkbenchStore
    let image: NSImage
    @State private var last: CGSize = .zero
    @State private var scale = 1.0

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let monitor = store.threeView
            let factor = min(size.width/max(1,image.size.width),size.height/max(1,image.size.height))
            let w = max(1,image.size.width*factor), h = max(1,image.size.height*factor)
            ZStack {
                Color(red:0.065,green:0.07,blue:0.095)
                Image(nsImage:image).resizable().scaledToFit()
                    .frame(width:w,height:h)
                    .contentShape(Rectangle())
                    .overlay { CanvasMenuSurface(store:store) }
                    .gesture(SpatialTapGesture().onEnded { gesture in
                        let point = gesture.location
                        Task { _ = await store.hitTestCanvas(normX:point.x/w,normY:point.y/h) }
                    })
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance:3).onChanged { event in
                let shift = NSEvent.modifierFlags.contains(.shift)
                let dx = (event.translation.width-last.width)/w, dy = (event.translation.height-last.height)/h
                last = event.translation
                monitor.navigate(yaw:shift ? 0 : -dx*4,pitch:shift ? 0 : -dy*3,
                                 panX:shift ? -dx : 0,panY:shift ? dy : 0,zoom:0)
            }.onEnded { _ in last = .zero })
            .simultaneousGesture(MagnifyGesture().onChanged { event in
                let change = max(0.01,event.magnification)
                monitor.navigate(yaw:0,pitch:0,panX:0,panY:0,zoom:log(change/scale))
                scale = change
            }.onEnded { _ in scale = 1 })
        }
    }
}

private struct GeometryInsertion: View {
    let store: WorkbenchStore
    let parent: MotifLayer
    let version: BridgeWorkspaceVersion?
    @State private var primitive = "box"
    @State private var width = 1.0
    @State private var height = 1.0
    @State private var depth = 1.0
    @State private var start: Double
    @State private var end: Double
    @State private var pending = false
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss

    init(store: WorkbenchStore, parent: MotifLayer) {
        self.store = store
        self.parent = parent
        version = store.draft.version
        _start = State(initialValue: store.currentTime)
        _end = State(initialValue: store.duration)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text("添加到 \(parent.label)").font(.headline)
            Picker("形状",selection: $primitive) {
                Text("立方体").tag("box")
                Text("平面").tag("plane")
                Text("球体").tag("sphere")
            }.pickerStyle(.segmented).labelsHidden()
            HStack {
                field(primitive == "sphere" ? "直径" : "宽", $width)
                if primitive != "sphere" { field("高", $height) }
                if primitive == "box" { field("深", $depth) }
            }
            HStack { field("入点（秒）", $start); field("出点（秒）", $end) }
            Text("在容器原点创建，可在属性面板修改位置。").foregroundStyle(.secondary)
            if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                if pending { ProgressView().controlSize(.small) }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("创建") { insert() }.keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
            }
        }
        .frame(width: 340)
        .padding(18)
        .controlSize(.regular)
        .disabled(pending)
        .interactiveDismissDisabled(pending)
    }

    private func field(_ title: String, _ value: Binding<Double>) -> some View {
        LabeledContent(title) {
            PlacementNumberField(title: title, value: value)
                .labelsHidden().multilineTextAlignment(.trailing).frame(width: 70)
        }
    }

    private func insert() {
        guard version == store.draft.version else { error = "画面已变化，请重新选择"; return }
        let id = store.nextAssetID(), ancestor = parent.permanentId
        let values: [String: Double] = ["width":width, "height":primitive == "sphere" ? 1 : height,
            "depth":primitive == "box" ? depth : 1, "start":start, "end":end]
        guard values.values.allSatisfy(\.isFinite) else { error = "请输入有效数值"; return }
        var command = values.mapValues(MotifJSONValue.number)
        command["layerId"] = .string(id)
        command["parentId"] = .string(ancestor)
        command["primitive"] = .string(primitive)
        pending = true
        Task {
            defer { pending = false }
            let old = store.stageReadyGeneration
            let result = await store.changeAsset("asset.place",command)
            guard result.applied else { error = result.reason ?? "无法验证几何体"; return }
            if store.autoUpdate, await store.waitForStageReload(previousGeneration: old) {
                await store.seek(to:start)
                if let object = store.placedObject(id, parent: ancestor) {
                    store.selectLayer(object.id,jumpToSource:false)
                    store.revealInTimeline(object)
                }
            }
            dismiss()
        }
    }
}

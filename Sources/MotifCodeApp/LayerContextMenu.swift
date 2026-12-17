import AppKit
import MotifCore
import SwiftUI

/// The native canvas menu and the SwiftUI row menu dispatch the same
/// commands. Eligibility and the resulting scope come from editor actions.
@MainActor
struct LayerCommand {
    let title: String
    let children: [LayerCommand]
    let run: (() -> Void)?
    init(_ title: String, children: [LayerCommand] = [], action: (() -> Void)? = nil) {
        self.title = title
        self.children = children
        self.run = action
    }
    static var divider: Self { .init("") }
}

extension WorkbenchStore {
    func layerCommands(for layer: MotifLayer) -> [LayerCommand] {
        let version = draft.version
        let binding = canvasBinding
        let active = hasCurrentRuntimeFrame
        let identity = layer.permanentId
        let batch = selectedLayerIds.contains(layer.id) ? selectedLayerIds.sorted() : [layer.id]
        func command(_ title: String, _ dispatch: @escaping @MainActor (MotifLayer) async -> Void) -> LayerCommand {
            LayerCommand(title) {
                guard self.draft.version == version, !active || binding == self.canvasBinding else {
                    self.statusMessage = "目标已变化，请重新打开菜单"
                    return
                }
                self.withCurrentLayer(identity) { live in
                    guard !active || layer.runtimeToken == live.runtimeToken else {
                        self.statusMessage = "原节点已替换，请重新选择"
                        return
                    }
                    await dispatch(live)
                }
            }
        }
        func select(_ item: MotifLayer) {
            if self.selectedLayerId != item.id { self.selectLayer(item.id, jumpToSource: false) }
        }
        var items = [command("在时间轴中定位") { item in select(item); self.revealInTimeline(item) }]
        if let loc = layer.mapping.callsite {
            items.append(command("定位调用 · \(loc.file)") { _ in self.jumpToLocation(loc) })
        }
        if let loc = layer.mapping.definition, loc != layer.mapping.callsite {
            items.append(command("定位定义 · \(loc.file)") { _ in self.jumpToLocation(loc) })
        }
        if !layer.mapping.locatable {
            items.append(command("追踪当前帧源码") { await self.traceSelectedSource(layerId: $0.id) })
        }
        items += [
            command(timelineView.pinned.contains(identity) ? "取消独立显示" : "独立显示") { _ in self.toggleTimelinePin(identity) },
            .divider,
            command(layer.locks.any || layer.selfLocked ? "解锁图层" : "锁定图层") { self.toggleLayerLock($0.permanentId) },
            command(layer.selfVisible ? "在工作台隐藏" : "在工作台显示") { self.toggleLayerVisibility($0.permanentId) },
            command(layer.solo ? "取消独奏" : "独奏图层") { self.toggleLayerSolo($0.permanentId) },
            LayerCommand("标签颜色", children: LayerLabelColor.allCases.map { color in
                command(color.rawValue) { _ in self.setLayerLabelColor(ids: batch, color: color) }
            }),
            .divider,
            command("显示属性") { item in select(item); self.showInspectorPanel = true }
        ]
        if layer.kind == .dynamic {
            items.append(command("展开生成成员") { self.expandedLayerIds.insert($0.id) })
            return items
        }
        if let lens = threeView.presentedCamera(for: layer, among: layers) {
            if lens.id != layer.id {
                items.append(command("选择作品摄影机") { item in
                    guard let camera = self.threeView.presentedCamera(for: item, among: self.layers),
                          camera.runtimeToken == lens.runtimeToken else { return }
                    select(camera)
                    self.revealInTimeline(camera)
                })
            }
            let free = threeView.camera?.token == lens.runtimeToken && !threeView.attached
            items.append(command(free ? "返回摄影机" : "脱离摄影机") { item in
                select(item)
                guard self.threeView.camera?.token == lens.runtimeToken else { return }
                if free { self.threeView.attach() } else { self.threeView.detach() }
            })
            if let parent = spatialParent(for: layer), parent.id != layer.id {
                items.append(command("选择三维容器 · " + parent.label) { item in
                    guard let container = self.spatialParent(for: item), container.runtimeToken == parent.runtimeToken else { return }
                    select(container)
                    self.revealInTimeline(container)
                })
            }
        }
        if ["path", "circle", "rect", "ellipse", "polyline", "polygon", "line"].contains(layer.tag.lowercased()) {
            items.append(command("编辑矢量与锚点") { item in select(item); await self.enterVectorEditMode(for: item) })
        }
        for (mask, ids) in [(true, availableDefsMasks), (false, availableDefsClipPaths)] {
            guard layer.three == nil, !ids.isEmpty || (mask ? layer.compositing.maskRef : layer.compositing.clipPathRef) != nil else { continue }
            let choices: [String?] = [nil] + ids.map(Optional.some)
            items.append(LayerCommand(mask ? "蒙版" : "裁剪路径", children: choices.map { ref in
                command(ref.map { "#" + $0 } ?? "移除") { item in
                    _ = await self.updateLayerCompositing(layerId: item.id, maskRef: mask ? .some(ref) : nil,
                                                          clipPathRef: mask ? nil : .some(ref))
                }
            }))
        }
        let descriptors = selectedLayerId == layer.id ? layerProperties : motion.plans[identity] ?? []
        let newKeys = descriptors.filter { $0.instanceId == layer.id && $0.capabilities.createTrack }
        if !newKeys.isEmpty {
            items.append(LayerCommand("添加关键帧", children: newKeys.map { property in
                command(property.displayName) { item in
                    select(item)
                    await self.refreshSelectedLayerProperties()
                    guard self.draft.version == version, self.selectedLayer?.permanentId == identity,
                          let current = self.layerProperties.first(where: { $0.id == property.id }) else { return }
                    MotionControls.insertFirstKey(current, in: self)
                }
            }))
        }
        let tracks = animationTracks.filter { $0.objectPermanentId == identity && $0.isRealKeyframeTrack }
        if !tracks.isEmpty {
            items.append(LayerCommand("曲线与关键帧", children: tracks.flatMap { track in
                [command("曲线 · " + self.trackPropertyLabel(track)) { _ in
                    await self.selectTimelineTrack(track, showCurve: true)
                }, command("插入 · " + self.trackPropertyLabel(track)) { _ in
                    _ = await self.insertKeyframeOnTrack(track)
                }]
            }))
        }
        items += [
            .divider,
            command("重命名…") { item in
                let alert = NSAlert()
                alert.messageText = "重命名图层"
                let name = NSTextField(string: item.label)
                name.frame.size = NSSize(width: 244, height: 24)
                alert.accessoryView = name
                alert.window.initialFirstResponder = name
                alert.addButton(withTitle: "确定")
                alert.addButton(withTitle: "取消")
                guard alert.runModal() == .alertFirstButtonReturn, self.canvasBinding == binding else { return }
                await self.renameLayer(id: item.id, newLabel: name.stringValue)
            },
            command("上移一层") { await self.reorderSelectedLayer(direction: "up", layerId: $0.id) },
            command("下移一层") { await self.reorderSelectedLayer(direction: "down", layerId: $0.id) },
            command("复制图层") { _ in await self.duplicateSelectedLayers(requestedIDs: batch) },
            command("将所选编组") { _ in await self.groupSelectedLayers(requestedIDs: batch) }
        ]
        if layer.kind == .group { items.append(command("解除编组") { await self.ungroupLayer(groupId: $0.id) }) }
        items.append(command("删除图层") { _ in await self.deleteSelectedLayers(requestedIDs: batch) })
        return items
    }

    func canvasCommands(x: Double, y: Double) async -> [LayerCommand] {
        guard await pauseForInteraction() else { return [] }
        let binding = canvasBinding
        let hits = await hitTestCanvas(normX: x, normY: y, select: false)
        guard binding == canvasBinding else { return [] }
        let live = hits.matchedLayerIds.compactMap { findLayer(id: $0, in: layers) }
        let locked = hits.skippedLockedIds.compactMap { findLayer(id: $0, in: layers) }
        let focus = live.first { selectedLayerIds.contains($0.id) } ?? live.first
        if let focus, !selectedLayerIds.contains(focus.id) { selectLayer(focus.id, jumpToSource: false) }
        var items: [LayerCommand] = []
        let frame = canvasBinding
        if !live.isEmpty {
            items.append(LayerCommand("选择重叠对象 · \(live.count)", children: live.map { target in
                LayerCommand("\(target.label) · \(target.hierarchyAddress)") {
                    guard frame == self.canvasBinding, self.hasCurrentRuntimeFrame else { return }
                    self.selectLayer(target.id, jumpToSource: false)
                    self.revealInTimeline(target)
                }
            }))
        }
        if !locked.isEmpty {
            items.append(LayerCommand("解锁下方图层", children: locked.map { target in
                LayerCommand("\(target.label) · \(target.hierarchyAddress)") {
                    guard frame == self.canvasBinding, self.hasCurrentRuntimeFrame else { return }
                    self.toggleLayerLock(target.permanentId)
                }
            }))
        }
        if let focus { items += [.divider] + layerCommands(for: focus) }
        if items.isEmpty { items.append(LayerCommand("取消选择") { self.selectLayer(nil) }) }
        return items
    }
}

struct LayerMenuItems: View {
    let commands: [LayerCommand]

    var body: some View {
        ForEach(commands.indices, id: \.self) { index in
            let command = commands[index]
            if command.title.isEmpty { Divider() }
            else if let run = command.run { Button(command.title, action: run) }
            else {
                Menu(command.title) {
                    ForEach(command.children.indices, id: \.self) { i in
                        let nested = command.children[i]
                        Button(nested.title) { nested.run?() }
                    }
                }
            }
        }
    }
}

struct CanvasMenuSurface: NSViewRepresentable {
    let store: WorkbenchStore

    @MainActor final class Item: NSMenuItem {
        var invoke: (() -> Void)?

        @objc func dispatch() { invoke?() }

        static func menu(_ items: [LayerCommand]) -> NSMenu {
            let menu = NSMenu()
            for command in items {
                if command.title.isEmpty { menu.addItem(.separator()); continue }
                let item = Item(title: command.title, action: #selector(dispatch), keyEquivalent: "")
                item.invoke = command.run
                item.target = item
                if !command.children.isEmpty { item.submenu = Self.menu(command.children) }
                menu.addItem(item)
            }
            return menu
        }
    }

    final class Surface: NSView {
        weak var store: WorkbenchStore?
        override var isFlipped: Bool { true }

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let event = NSApp.currentEvent, event.type == .rightMouseDown ||
                    (event.type == .leftMouseDown && event.modifierFlags.contains(.control)) else { return nil }
            return super.hitTest(point)
        }

        override func mouseDown(with event: NSEvent) { rightMouseDown(with: event) }

        override func rightMouseDown(with event: NSEvent) {
            let point = convert(event.locationInWindow, from: nil)
            guard let store, bounds.width > 0, bounds.height > 0 else { return }
            let x = point.x / bounds.width, y = point.y / bounds.height
            Task { @MainActor [weak self] in
                let items = await store.canvasCommands(x: x, y: y)
                guard let self, self.window != nil, !items.isEmpty else { return }
                Item.menu(items).popUp(positioning: nil, at: point, in: self)
            }
        }
    }

    func makeNSView(context: Context) -> Surface {
        let view = Surface()
        view.store = store
        return view
    }
    func updateNSView(_ nsView: Surface, context: Context) { nsView.store = store }
}

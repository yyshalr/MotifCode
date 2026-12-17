import AppKit
import Foundation
import MotifCore
import SwiftUI

@main
struct MotifCodeAppMain: App {
    @State private var store = WorkbenchStore()
    @NSApplicationDelegateAdaptor(MotifAppDelegate.self) private var appDelegate

    init() {
        let args = CommandLine.arguments
        #if DEBUG
        if let idx = args.firstIndex(of: "--verify-previews"), idx + 1 < args.count {
            MotifAppDelegate.pendingPreviewVerifyDir = args[idx + 1]
        }
        #endif
        if args.contains("--cold-launch-probe") {
            MotifAppDelegate.coldLaunchProbe = true
        }
        if let idx = args.firstIndex(of: "--open-project"), idx + 1 < args.count {
            MotifAppDelegate.initialOpenProject = args[idx + 1]
        }
        if args.contains("--enable-mcp") {
            MotifAppDelegate.autoEnableMCP = true
            if let idx = args.firstIndex(of: "--mcp-port"), idx + 1 < args.count, let port = UInt16(args[idx + 1]) {
                MotifAppDelegate.mcpPreferredPort = port
            }
        }
        if args.contains("--headless-mcp-host") {
            MotifAppDelegate.headlessMCPHost = true
        }
    }

    @MainActor
    private static func isCanvasKeyboardShortcutSafe() -> Bool {
        // Never intercept single-key canvas shortcuts while any modal panel, file picker, sheet, or text field is active.
        guard NSApp.modalWindow == nil else { return false }
        guard let win = NSApp.keyWindow, !(win is NSPanel), win.attachedSheet == nil else { return false }
        if let fr = win.firstResponder {
            if fr is NSTextView || fr is NSText || fr is NSTextField { return false }
            let cls = String(describing: type(of: fr))
            if cls.contains("TextField") || cls.contains("TextView") || cls.contains("FieldEditor") { return false }
        }
        return true
    }

    var body: some Scene {
        WindowGroup("Motif Code") {
            MotifWorkbenchView(store: store)
                .frame(minWidth: 1180, minHeight: 740)
                .onAppear {
                    appDelegate.mainStore = store
                    if MotifAppDelegate.coldLaunchProbe {
                        print("MOTIF_APP_READY")
                        fflush(stdout)
                        NSApp.terminate(nil)
                    }
                }
                .task {
                    // A headless host owns its offscreen store and listener.
                    // A restored WindowGroup must not consume its project or
                    // replace the runtime descriptor with a second listener.
                    guard !MotifAppDelegate.headlessMCPHost else { return }
                    appDelegate.mainStore = store
                    if MotifAppDelegate.autoEnableMCP {
                        MotifAppDelegate.autoEnableMCP = false
                        if let desc = await store.startMCP(preferredPort: MotifAppDelegate.mcpPreferredPort) {
                            print("MOTIF_MCP_READY \(desc.url)")
                            fflush(stdout)
                        }
                    }
                    if let openPath = MotifAppDelegate.initialOpenProject {
                        MotifAppDelegate.initialOpenProject = nil
                        await store.openProject(url: URL(fileURLWithPath: openPath))
                    }
                }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultLaunchBehavior(MotifAppDelegate.headlessMCPHost ? .suppressed : .automatic)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("新建标准工程…") {
                    store.createNewProjectPanel()
                }
                .keyboardShortcut("n", modifiers: .command)

                Button("打开工程文件夹…") {
                    store.openProjectPanel()
                }
                .keyboardShortcut("o", modifiers: .command)

                Button("关闭当前工程") {
                    Task { _ = await store.closeProject() }
                }
                .keyboardShortcut("w", modifiers: [.command, .shift])
                .disabled(store.projectRoot == nil)
            }
            CommandGroup(replacing: .saveItem) {
                Button("保存更改") {
                    Task { _ = await store.saveProject() }
                }
                .keyboardShortcut("s", modifiers: .command)
            }
            CommandGroup(replacing: .undoRedo) {
                Button("撤销") {
                    Task { await store.undo() }
                }
                .keyboardShortcut("z", modifiers: .command)
                .disabled(!store.canUndo)

                Button("重做") {
                    Task { await store.redo() }
                }
                .keyboardShortcut("z", modifiers: [.command, .shift])
                .disabled(!store.canRedo)
            }
            CommandMenu("工作区") {
                Button("编辑工作区") { store.workspaceMode = .edit }
                    .keyboardShortcut("1", modifiers: .command)
                Button("导出工作区") { store.workspaceMode = .export }
                    .keyboardShortcut("2", modifiers: .command)

                Divider()

                Button("播放 / 暂停") {
                    if Self.isCanvasKeyboardShortcutSafe() {
                        store.togglePlayback()
                    }
                }
                .keyboardShortcut(.space, modifiers: [])

                Button("在播放头分割片段") {
                    if Self.isCanvasKeyboardShortcutSafe() { store.splitSelectedPlacements() }
                }
                .keyboardShortcut("b", modifiers: .command)
                .disabled(!store.canSplitSelectedPlacements)

                Button("查找源码") {
                    store.showSourceDrawer = true
                    store.showFindBar = true
                }
                .keyboardShortcut("f", modifiers: .command)

                Divider()

                Button("重置画布缩放") {
                    store.resetStageViewport()
                }
                .keyboardShortcut("0", modifiers: .command)

                Button("显示 / 隐藏时间轴") {
                    store.showTimelineDock.toggle()
                }
                .keyboardShortcut("\\", modifiers: .command)

                Divider()

                Button("选择工具") {
                    if Self.isCanvasKeyboardShortcutSafe() { store.selectTool(.select) }
                }
                .keyboardShortcut("v", modifiers: [])

                Button("锚点编辑工具") {
                    if Self.isCanvasKeyboardShortcutSafe() { store.selectTool(.directSelect) }
                }
                .keyboardShortcut("a", modifiers: [])

                Button("钢笔工具") {
                    if Self.isCanvasKeyboardShortcutSafe() { store.selectTool(.pen) }
                }
                .keyboardShortcut("p", modifiers: [])

                Button("退出当前工具") {
                    if Self.isCanvasKeyboardShortcutSafe() { store.selectTool(.select) }
                }
                .keyboardShortcut(.escape, modifiers: [])
            }
            CommandMenu("图层") {
                Button("编组所选图层") {
                    Task { await store.groupSelectedLayers() }
                }
                .keyboardShortcut("g", modifiers: .command)
                .disabled(store.selectedLayerIds.isEmpty)

                Button("解除编组") {
                    if let gid = store.selectedLayer?.id {
                        Task { await store.ungroupLayer(groupId: gid) }
                    }
                }
                .keyboardShortcut("g", modifiers: [.command, .shift])
                .disabled(store.selectedLayer?.kind != .group)

                Button("复制所选图层") {
                    Task { await store.duplicateSelectedLayers() }
                }
                .keyboardShortcut("d", modifiers: .command)
                .disabled(store.selectedLayerIds.isEmpty)
            }
        }
    }
}

final class MotifAppDelegate: NSObject, NSApplicationDelegate {
    #if DEBUG
    nonisolated(unsafe) static var pendingPreviewVerifyDir: String?
    #endif
    nonisolated(unsafe) static var coldLaunchProbe: Bool = false
    nonisolated(unsafe) static var initialOpenProject: String?
    nonisolated(unsafe) static var autoEnableMCP: Bool = false
    nonisolated(unsafe) static var mcpPreferredPort: UInt16 = 48215
    nonisolated(unsafe) static var headlessMCPHost: Bool = false
    static let bootTimestamp = CFAbsoluteTimeGetCurrent()
    weak var mainStore: WorkbenchStore?
    private var cliWindow: NSWindow?
    private var cliStore: WorkbenchStore?

    func applicationDidFinishLaunching(_ notification: Notification) {
        #if DEBUG
        let isCLI = Self.pendingPreviewVerifyDir != nil || Self.headlessMCPHost
        #else
        let isCLI = Self.headlessMCPHost
        #endif
        NSApp.setActivationPolicy(isCLI ? .accessory : .regular)
        if Self.headlessMCPHost {
            Task { @MainActor in
                let hostStore = WorkbenchStore()
                self.cliStore = hostStore
                self.mainStore = hostStore
                let win = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 1280, height: 800), styleMask: [.borderless], backing: .buffered, defer: false)
                win.contentView = NSHostingView(rootView: MotifWorkbenchView(store: hostStore).frame(width: 1280, height: 800))
                win.orderBack(nil)
                self.cliWindow = win
                if let desc = await hostStore.startMCP(preferredPort: Self.mcpPreferredPort) {
                    print("MOTIF_MCP_READY url=\(desc.url) port=\(desc.port) pid=\(desc.pid)")
                    fflush(stdout)
                }
                if let openPath = Self.initialOpenProject {
                    Self.initialOpenProject = nil
                    await hostStore.openProject(url: URL(fileURLWithPath: openPath))
                }
            }
            return
        }
        #if DEBUG
        if let previewDir = Self.pendingPreviewVerifyDir {
            Self.pendingPreviewVerifyDir = nil
            Task { @MainActor in
                await NativePreviewVerifier.run(outputDir: previewDir)
                NSApp.terminate(nil)
            }
        }
        #endif
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let isCLI = Self.headlessMCPHost || Self.coldLaunchProbe
        guard !isCLI, let store = mainStore, !store.isPreviewMock, store.dirty || store.projectInUse else {
            mainStore?.stopMCP()
            return .terminateNow
        }
        Task { @MainActor in
            let outcome = await store.runUnsavedGuard(context: .quitApp)
            if outcome.proceed {
                store.stopMCP()
                sender.reply(toApplicationShouldTerminate: true)
            } else {
                sender.reply(toApplicationShouldTerminate: false)
            }
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        mainStore?.stopMCP()
        cliStore?.stopMCP()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !Self.headlessMCPHost
    }
}

@MainActor
enum ProcessMetrics {
    static func currentRSSMB() -> Double {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size) / 4
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: 1) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? (Double(info.resident_size) / (1024.0 * 1024.0) * 10).rounded() / 10 : -1
    }

}

#if DEBUG
/// Live SwiftUI preview & interaction verifier confirming every #Preview module renders real pixels and responds to state changes.
@MainActor
enum NativePreviewVerifier {
    static func run(outputDir: String) async {
        let dir = URL(fileURLWithPath: outputDir)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let editStore = WorkbenchStore.previewMock(mode: .edit)
        let exportStore = WorkbenchStore.previewMock(mode: .export)

        let cases: [(String, CGSize, AnyView)] = [
            ("01-toolbar", CGSize(width: 1120, height: 90), AnyView(ZStack(alignment: .top) { MotifTheme.canvasBackdrop; FloatingToolbarView(store: editStore) })),
            ("02-library", CGSize(width: 320, height: 560), AnyView(ZStack { MotifTheme.canvasBackdrop; AssetLibraryView(store: editStore).padding() })),
            ("03-inspector", CGSize(width: 340, height: 640), AnyView(ZStack { MotifTheme.canvasBackdrop; InspectorPanelView(store: editStore).padding() })),
            ("04-source-editor", CGSize(width: 440, height: 560), AnyView(ZStack { MotifTheme.canvasBackdrop; SourceEditorView(store: editStore).padding() })),
            ("05-timeline-curves", CGSize(width: 980, height: 340), AnyView({
                let s = WorkbenchStore.previewMock(mode: .edit)
                s.showCurveEditor = true
                return ZStack(alignment: .bottom) { MotifTheme.canvasBackdrop; TimelineDockView(store: s).padding() }
            }())),
            ("06-workbench-edit", CGSize(width: 1440, height: 860), AnyView(MotifWorkbenchView(store: editStore))),
            ("07-workbench-export", CGSize(width: 1440, height: 860), AnyView(MotifWorkbenchView(store: exportStore)))
        ]

        var results: [[String: Any]] = []
        for (name, size, view) in cases {
            let win = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
            let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height).environment(\.motifSoftwareSnapshot, true))
            win.contentView = host
            win.orderBack(nil)
            host.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(120))

            var pngBytes = 0
            var nonUniform = false
            if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                host.cacheDisplay(in: host.bounds, to: rep)
                if let png = rep.representation(using: .png, properties: [:]) {
                    pngBytes = png.count
                    try? png.write(to: dir.appendingPathComponent("\(name).png"))
                    // Check pixels are non-uniform (real rendered content, not blank)
                    if let ptr = rep.bitmapData {
                        let sampleCount = min(4000, rep.pixelsWide * rep.pixelsHigh)
                        let stride = max(1, (rep.pixelsWide * rep.pixelsHigh) / max(1, sampleCount))
                        let firstR = ptr[0], firstG = ptr[1], firstB = ptr[2]
                        for i in 0..<sampleCount {
                            let off = i * stride * 4
                            if ptr[off] != firstR || ptr[off + 1] != firstG || ptr[off + 2] != firstB {
                                nonUniform = true
                                break
                            }
                        }
                    }
                }
            }
            win.orderOut(nil)
            results.append(["name": name, "width": Int(size.width), "height": Int(size.height), "pngBytes": pngBytes, "nonUniform": nonUniform])
        }

        // Verify live interactive responses in preview mock store (zero engine/FFmpeg needed)
        editStore.selectLayer("duet-1")
        let selectedDuet1 = editStore.selectedLayerId == "duet-1" && editStore.activeTab == "src/full-v2-stage-night.js"
        editStore.showCurveEditor.toggle()
        let curveToggled = editStore.showCurveEditor
        editStore.workspaceMode = .export
        let switchedToExport = editStore.workspaceMode == .export
        editStore.toggleLayerVisibility("duet-0")
        let toggledVisibility = editStore.findLayer(id: "duet-0", in: editStore.layers)?.visible == false

        let summary: [String: Any] = [
            "previewsRendered": results.count,
            "allNonBlank": results.allSatisfy { ($0["nonUniform"] as? Bool) == true && ($0["pngBytes"] as? Int ?? 0) > 2000 },
            "interactions": [
                "selectLayerToSource": selectedDuet1,
                "toggleCurveEditor": curveToggled,
                "switchWorkspaceMode": switchedToExport,
                "toggleLayerVisibility": toggledVisibility
            ],
            "items": results
        ]
        if let data = try? JSONSerialization.data(withJSONObject: summary, options: [.prettyPrinted, .sortedKeys]),
           let text = String(data: data, encoding: .utf8) {
            print("PREVIEW_VERIFY_JSON:\n\(text)")
        }
    }
}
#endif

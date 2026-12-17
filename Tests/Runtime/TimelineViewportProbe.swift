import AppKit
import MotifCore
import SwiftUI

// Only this private panel receives the events. Never post to the system or
// change the active application, pointer, keyboard focus or project.
private final class TimelineTestPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class TimelinePinchEvent: NSEvent, @unchecked Sendable {
    var point = NSPoint.zero
    var number = 0
    var step: Phase = .began
    var delta: CGFloat = 0
    private let time = ProcessInfo.processInfo.systemUptime
    override var type: EventType { .magnify }
    override var phase: Phase { step }
    override var magnification: CGFloat { delta }
    override var locationInWindow: NSPoint { point }
    override var windowNumber: Int { number }
    override var timestamp: TimeInterval { time }
    override var modifierFlags: ModifierFlags { [] }
}

extension EditorRoundTripProbe {
    func timelineViewport() async throws {
        try check(NSApp.activationPolicy() == .prohibited, "Requires a background test process")
        let rect = NSRect(x: 0, y: 0, width: 1180, height: 740)
        let window = TimelineTestPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel],
                                       backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        window.alphaValue = 0
        window.isFloatingPanel = false
        window.hidesOnDeactivate = false
        window.setFrameOrigin(.init(x: -40000, y: -40000))
        defer { window.close() }

        // Enough rows to test the vertical position while changing time scale.
        let items = (0..<40).map { i in
            MotifLayer(id: "layer-\(i)", permanentId: "id-\(i)", hierarchyAddress: "\(i)", label: "Layer \(i)",
                       kind: .standalone, stability: .semantic, mapping: .init(status: .unmapped, precision: .unmapped))
        }
        store.timelineView.observe(items, at: 0)
        let host = NSHostingView(rootView: MotifWorkbenchView(store: store).environment(\.motifSoftwareSnapshot, true))
        window.contentView = host
        host.frame = rect
        window.orderBack(nil)
        func settle() async throws {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(150))
            host.layoutSubtreeIfNeeded()
            try check(!NSApp.isActive && !window.isKeyWindow && !window.isMainWindow, "Test panel activated")
        }
        func findTracks(_ view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView, scroll.frame.width > rect.width * 0.9 { return scroll }
            return view.subviews.lazy.compactMap(findTracks).first
        }
        try await settle()
        guard let tracks = findTracks(host),
              let area = store.timelineDropAreas.first(where: { if case .viewport = $0.kind { true } else { false } }),
              case .viewport(let column) = area.kind else { throw Failure("Missing timeline viewport") }

        let height: CGFloat = 740 - 48 - 6 - 8 - 10 // toolbar, spacing, divider, bottom inset
        try check(store.timelineHeight(in: height) == height / 2 && store.timelineHeight(in: 1100) == 550,
                  "Default height did not follow the workspace")
        let clip = tracks.contentView
        let frame = tracks.convert(tracks.bounds, to: nil)
        func pinch(y: CGFloat, delta: CGFloat, rapid: Bool = false, pivot: CGFloat = 420) async throws {
            for phase: NSEvent.Phase in [.began, .changed, .changed, .ended] {
                let event = TimelinePinchEvent()
                event.number = window.windowNumber
                event.point = NSPoint(x: frame.minX + column + pivot, y: y)
                event.step = phase
                event.delta = phase == .changed ? delta : 0
                window.sendEvent(event)
                if !rapid { try await Task.sleep(for: .milliseconds(40)) }
            }
            try await settle()
        }
        clip.scroll(to: CGPoint(x: 0, y: 60))
        tracks.reflectScrolledClipView(clip)
        try await settle()
        try check(clip.bounds.minY == 60, "Initial scroll failed")
        for (y, delta, zoom, offset) in [(frame.midY, 0.25, 1.5, 210.0), (frame.maxY + 12, 0.25, 2.25, 525.0),
                                        (frame.midY, -0.25, 1.125, 52.5), (frame.midY, -0.25, 1.0, 0.0)] {
            try await pinch(y: y, delta: delta)
            try check(store.timelineZoom == zoom && abs(clip.bounds.minX - offset) <= 1 && abs(clip.bounds.minY - 60) <= 1,
                      "Expected \(zoom)× at (\(offset), 60), got \(store.timelineZoom)× at \(clip.bounds.origin)")
            let ruler = store.timelineDropAreas.first { $0.kind == .ruler }
            try check(abs((ruler?.frame.minX ?? -1) + offset - column) <= 1, "Ruler detached from tracks")
        }

        // The second step needs more scroll range than the first layout
        // had available. AppKit must use the new content width each time.
        for _ in 0..<2 {
            try await pinch(y: frame.midY, delta: 0.25, pivot: 800)
            try check(abs(clip.bounds.minX - 400) <= 1 && abs(clip.bounds.minY - 60) <= 1,
                      "Right-edge pinch used a stale width at \(clip.bounds.origin)")
            try await pinch(y: frame.maxY + 12, delta: -0.25, rapid: true, pivot: 800)
            try check(store.timelineZoom == 1 && clip.bounds.minX == 0, "Right-edge pinch failed to fit")
        }

        // Direct dispatch to the test window only. Stop inside the panel
        // but beyond each limit to exercise the actual divider and clamp.
        func dragDivider(to fraction: CGFloat) async throws {
            let start = 14 + store.timelineHeight(in: height)
            let end = 14 + fraction * height
            let path: [(NSEvent.EventType, CGFloat)] = [
                (.leftMouseDown, start), (.leftMouseDragged, (start + end) / 2),
                (.leftMouseDragged, end), (.leftMouseUp, end)
            ]
            for (type, y) in path {
                guard let event = NSEvent.mouseEvent(with: type, location: NSPoint(x: rect.midX, y: y), modifierFlags: [],
                                                     timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                                     context: nil, eventNumber: 1, clickCount: 1, pressure: 1)
                else { throw Failure("Couldn't create divider input") }
                window.sendEvent(event)
                try await Task.sleep(for: .milliseconds(45))
            }
            try await settle()
        }
        try await dragDivider(to: 0.05)
        try check(store.timelineHeight(in: height) == height * 0.1 && clip.bounds.height >= 27, "Minimum hides the first row")
        let compactRuler = tracks.convert(tracks.bounds, to: nil).maxY + 12
        try await pinch(y: compactRuler, delta: 0.25, rapid: true)
        try check(store.timelineZoom == 1.5 && abs(clip.bounds.minX - 210) <= 1, "Lost a brief pinch or its anchor")
        try check(clip.bounds.height >= 27, "Horizontal scrollbar obscured the first row")
        try await pinch(y: compactRuler, delta: 8)
        try check(store.timelineZoom == 24 && abs(clip.bounds.minX - 9660) <= 1, "Maximum zoom moved the anchor")
        let mcp = MCPWorkbenchBridge(store: store)
        let reply = try jsonResult(await mcp.callTool(name: "motif_timeline_control", arguments: [
            "action": .string("setZoom"), "zoom": .number(0.25)
        ]))
        try await settle()
        try check(reply["zoom"] as? Double == 1 && store.timelineZoom == 1 && clip.bounds.minX == 0,
                  "MCP and pinch zoom disagree on fit")
        store.showCurveEditor = true
        try await settle()
        try check(clip.bounds.height >= 27 && store.timelineHeight(in: height) <= height * 0.7, "Curves hid the timeline")
        store.showCurveEditor = false
        try await settle()
        try check(store.timelineHeight(in: height) == height * 0.1, "Closing curves changed the split")
        try await dragDivider(to: 0.8)
        try check(store.timelineHeight(in: height) == height * 0.7 && clip.bounds.height > 370, "Incorrect maximum")
        store.showCurveEditor = true
        try await settle()
        try await dragDivider(to: 0.05)
        try check(!store.showCurveEditor && store.timelineHeight(in: height) == height * 0.1,
                  "Curves blocked a deliberate resize to the minimum")
        try check(store.currentTime == 0 && store.stageZoom == 1 && !store.dirty, "Timeline gesture edited the work")
    }
}

extension EditorRoundTripProbe {
    /// Dispatch the real gesture to a private timeline. No system-wide event
    /// posting, focus changes, pointer movement, or application activation.
    func dragPlacement(_ clip: SourcePlacement, at fraction: Double, by seconds: Double,
                       flags: NSEvent.ModifierFlags = [], expectEdit: Bool = true, cancel: Bool = false,
                       inspectPreview: (() async throws -> Void)? = nil) async throws {
        try check(NSApp.activationPolicy() == .prohibited, "Requires a background test process")
        let rect = NSRect(x: 0, y: 0, width: 1320, height: 520)
        let window = TimelineTestPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel],
                                       backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        window.alphaValue = 0
        window.hidesOnDeactivate = false
        window.setFrameOrigin(.init(x: -40000, y: -40000))
        defer { window.close() }
        let view = TimelineDockView(store: store)
            .coordinateSpace(name: "timelineWorkspace")
            .onPreferenceChange(TimelineDropAreas.self) { store.timelineDropAreas = $0 }
            .environment(\.motifSoftwareSnapshot, true)
        let host = NSHostingView(rootView: view)
        window.contentView = host
        host.frame = rect
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(300))
        host.layoutSubtreeIfNeeded()
        guard let row = store.timelineRows.first(where: { $0.clips.contains(clip) }),
              let lane = store.timelineDropAreas.first(where: { $0.kind == .lane(row.layer?.permanentId) }),
              let ruler = store.timelineDropAreas.first(where: { $0.kind == .ruler }) else {
            throw Failure("Missing visible lane for \(clip.label)")
        }
        let scale = ruler.frame.width / store.duration
        let start = ruler.frame.minX + clip.start * scale
        let span = (min(clip.end, store.duration) - clip.start) * scale
        let x = start + max(2, min(span - 3, span * fraction))
        let y = rect.height - lane.frame.midY
        let version = store.draft.version
        let history = store.canUndo
        let prior = store.files
        let path: [(NSEvent.EventType, Double)] = [
            (.leftMouseDown, 0), (.leftMouseDragged, 0.5), (.leftMouseDragged, 1), (.leftMouseUp, 1)
        ]
        for (type, distance) in path {
            let point = NSPoint(x: x + scale * seconds * distance, y: y)
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: flags,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1) else { throw Failure("No event") }
            window.sendEvent(event)
            try await Task.sleep(for: .milliseconds(50))
            if type == .leftMouseDragged && distance == 1 && (expectEdit || cancel) {
                let timeout = ContinuousClock.now + .seconds(6)
                while store.timelinePreview.image == nil && ContinuousClock.now < timeout {
                    try await Task.sleep(for: .milliseconds(30))
                }
                try check((store.timelinePreview.image?.size.width ?? 0) > 1, "No WebKit gesture preview · \(store.statusMessage)")
                try await inspectPreview?()
                if cancel {
                    guard let escape = NSEvent.keyEvent(with: .keyDown, location: point, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                        characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53) else {
                        throw Failure("Missing Escape event")
                    }
                    window.sendEvent(escape)
                    try check(store.timelinePreview.image == nil, "Escape did not clear the in-flight preview")
                }
            }
            if type != .leftMouseUp {
                try check(store.draft.version == version && store.files == prior && store.canUndo == history,
                          "Mouse movement mutated the project before release")
            }
        }
        let deadline = ContinuousClock.now + .seconds(expectEdit ? 15 : 0.6)
        while store.draft.version == version && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(30)) }
        try check(!NSApp.isActive && !window.isKeyWindow && !window.isMainWindow, "Test panel activated")
        try check(store.timelinePreview.image == nil, "Stale preview after mouseUp")
        if expectEdit {
            try check(store.files != prior, "Drag \(fraction), \(seconds)s at \(x),\(y) failed · \(store.statusMessage) \(store.errorBanner ?? "")")
            try await reload()
        } else {
            try check(store.files == prior && store.canUndo == history && store.draft.version == version, "Rejected drag wrote source")
        }
    }

    func timelineDrag() async throws {
        let source = #"""
            export const duration=15;
            const actor=t=>`<rect id="actor" x="${10+t*5}" y="21" width="8" height="8" fill="#1055dd"/>`;
            export function frameSVG(t){return `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 50">${actor(t)}</svg>`}
            """#
        try await openModule(source)
        await store.seek(to: 4)
        store.timelineSnapEnabled = false
        guard let initial = store.placements.first else { throw Failure("No direct placement") }
        func drag(_ fraction: Double, _ seconds: Double, _ start: Double, _ end: Double,
                  _ speed: Double = 1, stretch: Bool = false,
                  inspectPreview: (() async throws -> Void)? = nil) async throws {
            guard let clip = store.placements.first else { throw Failure("Lost the placement") }
            try await dragPlacement(clip, at: fraction, by: seconds, flags: stretch ? [.option] : [],
                                    inspectPreview: inspectPreview)
            guard let updated = store.placements.first else { throw Failure("Missing clip after drag") }
            try check(updated.id == initial.id && abs(updated.start-start) < 0.03 && abs(updated.end-end) < 0.03 &&
                      abs((updated.clock.rate ?? -1)-speed) < 0.02,
                      "Unexpected drag \(fraction) to [\(updated.start),\(updated.end)) × \(updated.clock.rate ?? -1)")
        }
        let readX = "return +document.getElementById('actor').getAttribute('x')"
        try await drag(0.5, 2, 2, 17) {
            // At t=4 the actor moves from [30,38) to [20,28). The first
            // coalesced result may still show the halfway position [25,33).
            let deadline = ContinuousClock.now + .seconds(6)
            var last: NSImage?
            var matched = false
            while !matched && ContinuousClock.now < deadline {
                if let preview = self.store.timelinePreview.image, preview !== last,
                   let data = preview.tiffRepresentation, let bitmap = NSBitmapImageRep(data: data) {
                    last = preview
                    func blue(_ percent: Int) -> Bool {
                        guard let pixel = bitmap.colorAt(x: bitmap.pixelsWide * percent / 100,
                            y: bitmap.pixelsHigh / 2)?.usingColorSpace(.sRGB) else { return false }
                        return pixel.blueComponent > 0.65 && pixel.redComponent < 0.25
                    }
                    matched = blue(24) && !blue(34)
                }
                if !matched { try await Task.sleep(for: .milliseconds(30)) }
            }
            let actual: Double = try await self.read(readX)
            try self.check(matched && actual == 30 && self.store.currentTime == 4,
                           "Preview did not show the final pose independently of the live frame")
        }
        let committedX: Double = try await read(readX)
        try check(committedX == 20, "The committed pose differs from the drag preview")
        try check(store.selectedPlacementIDs == [initial.id] && store.canSplitSelectedPlacements,
                  "A drag should select the moved clip and allow immediate splitting")
        try await dragPlacement(store.placements[0], at: 0.5, by: -1, expectEdit: false, cancel: true)
        await store.undo()
        try await reload()
        try check(store.files[store.entry] == source && !store.canUndo, "One drag was not exactly one transaction")
        await store.redo()
        try await reload()
        try await drag(1, -7, 2, 8)
        try await drag(0, 1, 3, 8)
        try await drag(0, -1, 2, 8)
        try await drag(1, 6, 2, 14, 0.5, stretch: true)
        try await drag(0, 6, 8, 14, 1, stretch: true)
        let mcp = MCPWorkbenchBridge(store: store)
        let reply = try jsonResult(await mcp.callTool(name: "motif_timeline_control", arguments: [
            "action": .string("stretchStart"), "placementIds": .array([.string(initial.id)]),
            "time": .number(2), "dryRun": .bool(true)
        ]))
        try check(reply["ok"] as? Bool == true && reply["digest"] != nil, "MCP left stretch unavailable")
        await store.seek(to: 10)
        guard let moved = store.placements.first else { throw Failure("Lost stretched clip") }
        store.motion.lockedPlacements.insert(moved.id)
        try await dragPlacement(moved, at: 0.5, by: -1, expectEdit: false)
        store.motion.lockedPlacements.remove(moved.id)
        try check(await store.selectPlacement(moved) && store.canSplitSelectedPlacements, "Cannot split selection")
        let version = store.draft.version
        store.splitSelectedPlacements()
        let deadline = ContinuousClock.now + .seconds(12)
        while store.draft.version == version && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(30)) }
        try check(version != store.draft.version, "Split failed · \(store.statusMessage)")
        try await reload()
        try check(store.placements.count == 2 && store.placements[0].end == 10 && store.placements[1].start == 10 &&
                  store.selectedPlacementIDs == [store.placements[1].id], "Split seam, selection or independence was lost")
        let splitFiles = store.files, splitVersion = store.draft.version
        let overlap = await store.editTimeline(store.placementIntent("move", [store.placements[1].id], delta: -1))
        try check(!overlap.applied && store.files == splitFiles && store.draft.version == splitVersion,
                  "Overlapping two copies of the author's same DOM id must fail atomically")
    }

    func timelineGroupDrag() async throws {
        let source = #"""
        export const duration=15;
        const dot=(id,t)=>`<circle id="${id}" cx="${5+t}" cy="10" r="4"/>`;
        export function frameSVG(t) {
          let content="";
          content+=t>=2 && t<6 ? dot("first",t-2) : "";
          content+=t>=3 && t<8 ? dot("last",t-3) : "";
          content+=dot("untouched",t);
          return `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 60">${content}</svg>`;
        }
        """#
        try await openModule(source)
        await store.seek(to: 3.5)
        try check(store.placements.count == 3, "Missing append consumers")
        let clips = store.placements, ids = Set(clips.prefix(2).map(\.id))
        store.timelineSnapEnabled = false
        try check(await store.selectPlacement(clips[0]), "Failed to select first clip")
        try await dragPlacement(clips[1], at: 0.5, by: -3, flags: [.shift])
        try check(store.selectedPlacementIDs == ids && store.placements.map(\.start) == [0, 1, 0] &&
                  store.placements.map(\.end) == [4, 6, 15], "Multi-select drag did not clamp by common delta")
        let positions: [Double] = try await read("return [...document.querySelectorAll('circle')].map(e=>+e.getAttribute('cx'))")
        try check(positions == [8.5, 7.5, 8.5], "Wrong source phase or peer changed · \(positions)")
        store.timelineSnapEnabled = true
        try await dragPlacement(store.placements[0], at: 0.5, by: 2.48)
        try check(store.placements.map(\.start) == [2.5, 3.5, 0], "The group missed the playhead snap")
        store.motion.lockedPlacements.insert(clips[0].id)
        try await dragPlacement(store.placements[1], at: 0.5, by: 1, expectEdit: false)
        store.motion.lockedPlacements.remove(clips[0].id)
        for _ in 0..<2 { await store.undo(); try await reload() }
        try check(store.files[store.entry] == source && !store.canUndo, "Group edits were not atomic")
    }
}

extension EditorRoundTripProbe {
    func expressionPanel() async throws {
        let source = #"""
        export const duration=6;
        export function frameSVG(t) {
          const height = 300 + Math.sin(t * 3) * 20;
          return `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 640 480">
            <rect id="flag" y="${height}" width="20" height="30"/>
          </svg>`;
        }
        """#
        try await openModule(source)
        await store.seek(to: 2)
        let (_, layer) = try await element("#flag")
        store.selectLayer(layer.id, jumpToSource: false)
        let window = TimelineTestPanel(contentRect: .init(x: -40000, y: -40000, width: 540, height: 560),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        window.alphaValue = 0
        window.hidesOnDeactivate = false
        defer { window.close() }
        func panel() async throws -> NSView {
            let deadline = ContinuousClock.now + .seconds(3)
            while !store.layerProperties.contains(where: { $0.propertyKey == "y" && $0.calculation != nil }) &&
                    ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
            guard let property = store.layerProperties.first(where: { $0.propertyKey == "y" && $0.calculation != nil }) else {
                throw Failure("Expression inspector was not populated · \(store.selectedLayerId ?? "-")")
            }
            store.openExpressionEditor(for: property)
            let host = NSHostingView(rootView: ExpressionEditorView(store: store, descriptor: property)
                .environment(\.motifSoftwareSnapshot, true))
            window.contentView = host
            window.setContentSize(host.fittingSize)
            window.setFrameOrigin(.init(x: -40000, y: -40000))
            window.orderBack(nil)
            try await Task.sleep(for: .milliseconds(250))
            host.layoutSubtreeIfNeeded()
            try check(host.bounds.width == 540 && host.bounds.height < 680, "Expression sheet does not fit · \(host.bounds)")
            return host
        }
        func descendants(_ view: NSView) -> [NSView] {
            var result = [view]
            for child in view.subviews { result.append(contentsOf: descendants(child)) }
            return result
        }
        func capture(_ host: NSView, _ name: String) throws {
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
            host.cacheDisplay(in: host.bounds, to: rep)
            let scratch = root.deletingLastPathComponent()
            try rep.representation(using: .png, properties: [:])?.write(to: scratch.appendingPathComponent(name + ".png"))
        }
        func click(_ view: NSView, fromBottom y: Double) async throws {
            let point = view.convert(NSPoint(x: view.bounds.width - 70, y: view.isFlipped ? view.bounds.height - y : y), to: nil)
            let previous = store.draft.version
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1) else { throw Failure("Missing click") }
                window.sendEvent(event)
                try await Task.sleep(for: .milliseconds(70))
            }
            let deadline = ContinuousClock.now + .seconds(7)
            while store.draft.version == previous && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(30))
            }
            try check(store.draft.version != previous, "Panel click failed · \(point) · \(store.statusMessage)")
            try await reload()
        }
        let host = try await panel()
        try capture(host, "calculator")
        let fields = descendants(host).compactMap { $0 as? NSTextField }.filter { $0.isEditable }
        try check(fields.map(\.stringValue) == ["300", "3", "20"], "Unexpected controls · \(fields.map(\.stringValue))")
        let base = fields[0]
        guard window.makeFirstResponder(base), let editor = base.currentEditor() as? NSTextView else {
            throw Failure("Unable to focus the numeric field in the test window")
        }
        editor.selectAll(nil)
        editor.insertText("270", replacementRange: editor.selectedRange())
        try await Task.sleep(for: .milliseconds(500))
        try capture(host, "preview")
        try check(store.files[store.entry] == source && !store.dirty && store.animationTracks.isEmpty,
                  "Entering a parameter mutated the document")
        try await click(host, fromBottom: 28)
        let edited = source.replacingOccurrences(of: "300", with: "270")
        try check(store.files[store.entry] == edited && store.animationTracks.isEmpty, "Unexpected calculator patch")
        let next = try await panel()
        try await click(next, fromBottom: 78)
        try check(store.animationTracks.count == 1 && store.animationTracks.first?.propertyKey == "transform" &&
            store.animationTracks.first?.keyframes.count == 1 && store.files[store.entry]?.contains("270 + Math.sin(t * 3) * 20") == true,
            "The adjustment button did not write just one manual offset")
        try check(!NSApp.isActive && !window.isKeyWindow && !window.isMainWindow, "Expression test took focus")
    }
}

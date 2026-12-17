import AppKit
import MotifCore
import WebKit

extension EditorRoundTripProbe {
    private static let vectorCases = ["pathAmbiguous", "pathRepeat", "pathCount", "pathDetail", "pathReceipt", "pathPrecision", "pathInvalid", "pathShared", "runtimeKeys", "pathCancel", "runtimePlan", "runtimeMove", "runtimePaint", "runtimeOpacity"]
    private static let receiptCases = ["structureDecision", "transformDecision", "compositionDecision", "paintDecision", "imageDecision", "badAudio", "badTransform", "badReorder", "badVectorKind", "badOpacity", "badBlend", "badAppearance",
        "badPoints", "badPairs", "badParent", "badSides", "badBoolean", "badHistory", "emptyHistory", "pendingClose", "pendingOpen", "exportingClose",
        "badDeleteGroup", "badDeleteParent", "badBoolAlias", "badBoolEmpty", "badAnchor", "badSegment", "badShapeDestination", "badToolAction", "badTrim", "badRangeOrder", "paintPreview", "paintCancel",
        "badDeleteIndex", "badIndexCode", "badSelectMode", "badSoloAction", "badHandleOperation", "badSplitArgument", "badBlankTargets", "badTransformScope", "badReorderMode", "badSelectEmpty"]
    static let workspaceCases = vectorCases + receiptCases + [
        "pendingProp", "pendingBatch", "asyncRef", "asyncScope", "activeEffects", "staleBinding", "duringText", "branchLock", "scopeLock",
        "mcpJSRead", "mcpInvalidated", "mcpReceiptLive", "mcpSample", "mcpPreset", "mcpReceipt", "malformedEase",
        "pressedMCP", "staleMCP", "rejectedMCP", "saveRace", "saveLease", "staleEditor", "queuedEditor", "saveEditor", "invalidExternal", "discardTyping", "discardConflictTyping", "editorOrder", "renamedInput", "renamedQueue",
        "baseHref", "aliasHref", "cloneSelector", "joinHref", "boundHref", "independentHref",
        "attributeHref", "spreadHref", "assignedHref", "symbolHref", "symbolIndependentHref",
        "filteredHref", "symbolFilteredHref", "independentFilteredHref",
        "slowPreflight", "cancelPreflight", "stalePreflight", "exportEntry", "exportBundle", "exportOther", "unboundExport", "badExportOptions", "badInOut", "reviewWarning", "rasterSwap", "rasterClean", "reviewFetch", "reviewBundle", "reviewControl", "singleFetch", "folderFetch", "draftFetch", "singleImport", "singleImportReview", "singleImportFetch", "singleImportMeta", "singleNewResource", "singleRejectedDependency", "singleLateResource", "singleSourceAdd", "shortDuration", "draftDuration", "nativeDuration"
    ]

    func jsonResult(_ reply: MotifMCPToolCallResult) throws -> [String: Any] {
        guard !reply.isError, let text = reply.content.first?.text,
              let value = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
        else { throw Failure(reply.content.first?.text ?? "No MCP result") }
        return value
    }

    // The child waits for an acknowledgement from the editor. A main-thread
    // probe cannot send it until the child has already timed out and exited.
    private func slowPreflight(_ name: String, _ mcp: MCPWorkbenchBridge) async throws {
        let bin = root.deletingLastPathComponent().appending(path: "preflight-\(UUID())")
        let fm = FileManager.default
        try fm.createDirectory(at: bin, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: bin) }
        let tool = bin.appending(path: "ffmpeg")
        let script = #"""
        #!/bin/sh
        cd "${0%/*}" || exit 2
        trap ': > stopped; exit 2' TERM
        : > started
        i=0
        while [ ! -f release ] && [ "$i" -lt 100 ]; do
            /bin/sleep 0.02
            i=$((i+1))
        done
        : > finished
        : > stopped
        exit 1
        """#
        try script.write(to: tool, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        func exists(_ name: String) -> Bool { fm.fileExists(atPath: bin.appending(path: name).path) }
        func waitFor(_ name: String) async throws {
            for _ in 0..<250 where !exists(name) { try await Task.sleep(for: .milliseconds(15)) }
            try check(exists(name), "Missing FFmpeg probe marker \(name)")
        }

        store.exportCustomFFmpegPath = tool.path
        store.exportFormat = .mp4H264
        store.exportFPS = .fps24
        store.exportRangeMode = .inOut
        store.inTime = 0
        store.outTime = 0.25
        if name == "cancelPreflight" {
            let destination = bin.appending(path: "cancelled.mp4")
            let job = Task { try await store.runExport(to: destination) }
            try await waitFor("started")
            try check(store.isExporting && !exists("finished"), "Run blocked the main actor during preflight")
            store.cancelExport()
            do {
                _ = try await job.value
                throw Failure("Cancelled job was reported as complete")
            } catch is CancellationError {}
            try await waitFor("stopped")
            try check(!store.isExporting && !exists("finished") && !exists("cancelled.mp4"),
                      "Cancelled probe waited for the tool to time out or published an output")
            return
        }
        if name == "stalePreflight" {
            let job = Task { await mcp.callTool(name: "motif_export", arguments: ["action": .string("preflight")]) }
            try await waitFor("started")
            try check(!exists("finished"), "Explicit preflight blocked the UI")
            store.outTime = 0.5
            try Data().write(to: bin.appending(path: "release"))
            let reply = await job.value
            try check(reply.isError && reply.content.first?.text.contains("STALE_MAPPING") == true &&
                      store.exportPreflight == nil, "MCP returned a stale range")
            return
        }
        store.refreshExportPreflight()
        try await Task.sleep(for: .milliseconds(160))
        try check(!exists("started"), "An edit-only session started an encoder")
        store.workspaceMode = .export
        try await waitFor("started")
        try check(!exists("finished"), "Slow FFmpeg inspection blocked the workbench")
        store.outTime = 0.5
        let result = try jsonResult(await mcp.callTool(name: "motif_export", arguments: [
            "action": .string("preflight"), "format": .string("pngSequence")
        ]))
        try check(result["ok"] as? Bool == true && result["totalFrames"] as? Int == 12 &&
                  !exists("finished"), "A newer request waited for or reused the old preflight")
        try Data().write(to: bin.appending(path: "release"))
        try await waitFor("stopped")
        try await Task.sleep(for: .milliseconds(100))
        try check(store.exportPreflight?.ok == true && store.exportPreflight?.totalFrames == 12 &&
                  !store.dirty && !store.canUndo, "Superseded preflight published late")
    }

    func workspaceRegression(_ name: String) async throws {
        guard root.deletingLastPathComponent().lastPathComponent.hasPrefix("motif-roundtrip."),
              root.lastPathComponent == name else { throw Failure("Use a private copy") }
        let file = "index.html"
        let entry = root.appendingPathComponent(file), data = root.appendingPathComponent("data.json")
        let resource = #"{"color":"lime","key":"asset459163"}"#
        let mcp = MCPWorkbenchBridge(store: store)
        if name == "pathAmbiguous" || name == "pathRepeat" {
            return try await pathEffect(name, file: entry, mcp: mcp)
        }
        if name.hasSuffix("Duration") { return try await exportDuration(name, entry: entry, mcp: mcp) }
        if Self.receiptCases.contains(name) { return try await receiptReport(name, mcp: mcp) }
        if Self.vectorCases.contains(name) { return try await vectorReport(name, mcp: mcp) }
        if ["mcpJSRead", "mcpInvalidated", "mcpReceiptLive", "mcpSample", "mcpPreset", "mcpReceipt", "malformedEase"].contains(name) {
            return try await motionCommand(name, mcp: mcp)
        }
        if ["pendingProp", "pendingBatch", "asyncRef", "asyncScope", "activeEffects", "staleBinding", "duringText", "branchLock", "scopeLock"].contains(name) {
            return try await pendingOrStaleOperation(name, mcp: mcp)
        }
        if name.hasSuffix("Href") || name == "cloneSelector" {
            return try await laterReference(name, mcp: mcp)
        }
        if ["singleImport", "singleImportReview", "singleImportFetch", "singleImportMeta", "singleNewResource", "singleRejectedDependency", "singleLateResource", "singleSourceAdd"].contains(name) {
            return try await singleResource(name, entry: entry, file: file)
        }
        let delay = name.hasPrefix("save") ? "await new Promise(r=>setTimeout(r,160));" : ""
        let computed = ["singleFetch", "folderFetch", "draftFetch"].contains(name)
        let address = computed ? "['da','ta'].join('')+'.json?at='+s" : "'data.json?at='+s"
        let payload = name == "reviewControl" || name == "draftFetch" ? "{color:'lime'}" : "await (await fetch(\(address),{cache:'no-store'})).json()"
        let missing = name == "reviewWarning" ? "<style>.unused{background:url(unavailable.png)}</style>" : ""
        let source = """
        <!doctype html>\(missing)<style>html,body,svg{margin:0;width:100%;height:100%}</style><body>
        <svg viewBox="0 0 120 60"><rect id="tile" width="120" height="60" fill="red"/></svg>
        <script>window.__seek=async s=>{
            const el=document.querySelector('#tile');
            \(delay)
            el.dataset.sample=String(s)
            try {const value=\(payload);el.setAttribute('fill',value.color);el.dataset.result='ok'}
            catch {el.setAttribute('fill','red');el.dataset.result='missing'}
        }</script></body>
        """
        let second = "palette.js"
        let multiple = ["discardTyping", "discardConflictTyping", "editorOrder", "renamedInput", "renamedQueue"].contains(name)
        if multiple { try "let color = 1".write(to: root.appendingPathComponent(second), atomically: true, encoding: .utf8) }
        try source.write(to: entry, atomically: true, encoding: .utf8)
        try resource.write(to: data, atomically: true, encoding: .utf8)
        if computed { try "other".write(to: root.appendingPathComponent("private.json"), atomically: true, encoding: .utf8) }
        try check(await store.openProject(url: ["singleFetch", "draftFetch"].contains(name) ? entry : root), "Open failed")
        try await reload()
        let preview: String = try await read("return document.querySelector('#tile').getAttribute('fill')")
        try check(preview == "lime", "Missing preview data")
        if name.hasSuffix("Preflight") { return try await slowPreflight(name, mcp) }
        if name == "draftFetch" {
            store.autoUpdate = false
            let revised = source.replacingOccurrences(of: "{color:'lime'}", with: "await (await fetch(\(address))).json()")
            store.enqueueSourceText(file: file, newText: revised)
            try check(await store.flushSourceText(), "Dynamic fetch refused")
            try check(store.files[file] == revised && store.draft.needsReload, "Expected newer draft")
        }
        if name == "singleFetch" || name == "draftFetch" {
            try check(Set(store.draft.assetFiles) == ["data.json"] && store.dirty == (name == "draftFetch"), "Dynamic dependency scope not reflected in snapshot")
        }
        if multiple {
            return try await editorQueue(name, file: file, source: source, other: second, mcp: mcp)
        }
        if name.hasSuffix("MCP") {
            let args: [String: MotifJSONValue] = ["action": .string("read"), "file": .string(file)]
            let before = try jsonResult(await mcp.callTool(name: "motif_source_inspect", arguments: args))
            let manual = source + (name == "rejectedMCP" ? "<script>throw Error('pending')</script>" : "") + "<!-- GUI -->"
            store.autoUpdate = false
            store.enqueueSourceText(file: file, newText: manual)
            let accepted = await store.flushSourceText()
            try check(accepted == (name != "rejectedMCP"), "Unexpected validation result")
            let current = try jsonResult(await mcp.callTool(name: "motif_source_inspect", arguments: args))
            let basis = name == "staleMCP" ? before : current
            var write: [String: MotifJSONValue] = [
                "action": .string("setText"), "file": .string(file), "text": .string((basis["content"] as? String ?? source) + "<!-- MCP -->")
            ]
            if let token = basis["version"] as? String { write["expectedVersion"] = .string(token) }
            let result = await mcp.callTool(name: "motif_source_inspect", arguments: write)
            if name == "pressedMCP" {
                try check(!result.isError && store.files[file] == manual + "<!-- MCP -->", "Valid write failed")
                await store.undo()
            } else {
                try check(result.isError, "Overwrote newer or unaccepted input")
            }
            try check(current["content"] as? String == manual && current["pending"] as? Bool == !accepted &&
                      current["revision"] != nil && current["version"] != nil, "Read hid editor state")
            try check(store.editorText(for: file) == manual, "Lost manual input")
            return
        }
        if name == "invalidExternal" {
            let invalid = source + "<script>let =</script>"
            try invalid.write(to: entry, atomically: true, encoding: .utf8)
            try check(await !store.saveProject(), "Invalid external source passed validation")
            try check(store.files[file] == invalid && store.sourceSyntaxError != nil && !store.dirty,
                      "Failed clean save left editor on old projection")
            let corrected = source + "<!-- corrected outside -->"
            try corrected.write(to: entry, atomically: true, encoding: .utf8)
            try check(await store.saveProject(), "Could not accept external correction")
            try check(store.files[file] == corrected && store.sourceSyntaxError == nil, "Stale analysis after repair")
            return
        }
        if name == "saveEditor" || name == "staleEditor" || name == "queuedEditor" {
            return try await editorRace(file, entry: entry, source: source, queued: name != "staleEditor", saving: name == "saveEditor")
        }
        if name == "saveLease" {
            let initial = source + "<!-- first -->", newer = source + "<!-- newer -->"
            store.enqueueSourceText(file: file, newText: initial)
            try check(await store.flushSourceText(), "Could not prepare dirty source")
            let task = Task { @MainActor in
                try await Task.sleep(nanoseconds: 90_000_000)
                let leave = await store.runUnsavedGuard(context: .switchProject, overrideChoice: .discard)
                store.enqueueSourceText(file: file, newText: newer)
                return leave.proceed
            }
            let saved = await store.saveProject()
            let switched = try await task.value
            try check(await store.flushSourceText(), "Save blocked further input")
            let disk = try String(contentsOf: entry, encoding: .utf8)
            try check(!saved && disk == source && store.files[file] == newer && store.dirty, "Saved over newer input")
            try check(!switched, "Allowed a switch with an outstanding save")
            try check(await store.saveProject(), "Retry failed")
            try check(try String(contentsOf: entry, encoding: .utf8) == newer && !store.dirty, "Wrong retry revision")
            return
        }
        if name == "saveRace" {
            let manual = source + "<!-- GUI -->"
            store.enqueueSourceText(file: file, newText: manual)
            try check(await store.flushSourceText(), "Manual edit unexpectedly failed")
            let task = Task { @MainActor in
                try await Task.sleep(nanoseconds: 85_000_000)
                try resource.replacingOccurrences(of: "lime", with: "blue").write(to: data, atomically: true, encoding: .utf8)
            }
            let saved = await store.saveProject()
            try await task.value
            let disk = try String(contentsOf: entry, encoding: .utf8)
            try check(!saved && disk == source && store.editorText(for: file) == manual && store.canUndo, "Saved over changed resource")
            return
        }
        let fm = FileManager.default
        let output = root.deletingLastPathComponent().appendingPathComponent(name + "-output")
        if name == "unboundExport" {
            store.exportWidth = 160
            store.exportHeight = 90
            store.exportRangeMode = .inOut
            store.outTime = 1.0 / 24.0
            let connection = store.bridge
            store.bridge = nil
            defer { store.bridge = connection }
            let args: [String: MotifJSONValue] = ["format": .string("pngSequence"), "outputPath": .string(output.path)]
            let pre = try jsonResult(await mcp.callTool(name: "motif_export", arguments: args))
            let reply = await mcp.callTool(name: "motif_export", arguments: args.merging(["action": .string("run")]) { _, new in new })
            return try check(pre["ok"] as? Bool == false && reply.isError && !fm.fileExists(atPath: output.path),
                             "Exported a mix of unverified document sources and disk assets")
        }
        if name == "badExportOptions" {
            let args: [String: MotifJSONValue] = ["format": .string("htmlReviewSingle"), "action": .string("run"),
                                                 "width": .string("invalid"), "outputPath": .string(output.path)]
            let initial = store.exportFormat
            let reply = await mcp.callTool(name: "motif_export", arguments: args)
            return try check(reply.isError && store.exportFormat == initial && !fm.fileExists(atPath: output.path),
                             "Malformed export options changed the UI or wrote output")
        }
        if name == "badInOut" {
            let start = store.inTime, end = store.outTime
            for candidate: MotifJSONValue in [.number(0.2), .number(0.5), .number(store.duration + 1), .string("0.6")] {
                let reply = await mcp.callTool(name: "motif_timeline_control", arguments: [
                    "action": .string("setInOut"), "inTime": .number(0.5), "outTime": candidate
                ])
                try check(reply.isError && store.inTime == start && store.outTime == end, "Changed both boundaries for an invalid range")
            }
            return
        }
        if name == "reviewWarning" {
            store.exportFPS = .fps24
            store.exportRangeMode = .inOut
            store.inTime = 0
            store.outTime = 0.5
            let args: [String: MotifJSONValue] = ["format": .string("htmlReviewSingle"), "action": .string("run"),
                                                 "outputPath": .string(output.path)]
            let result = try jsonResult(await mcp.callTool(name: "motif_export", arguments: args))
            try check(result["totalFrames"] as? Int == 12 && store.exportPreflight?.totalFrames == 12 &&
                      store.exportProgress?.completedFrames == 12 && store.exportProgress?.totalFrames == 12,
                      "HTML completion reports a different frame count from preflight")
            return try check(result["revision"] as? String == store.draft.revision &&
                             (result["warnings"] as? [String])?.contains { $0.contains("unavailable.png") } == true,
                             "Export hid its source version or missing asset")
        }
        if name.hasPrefix("export") {
            let path = name == "exportEntry" ? entry : name == "exportBundle" ? root : output
            let format = name == "exportEntry" ? "htmlReviewSingle" : "htmlReviewDir"
            try fm.createDirectory(at: output, withIntermediateDirectories: false)
            let guardFile = output.appendingPathComponent("existing.txt")
            try "guard".write(to: guardFile, atomically: true, encoding: .utf8)
            let args: [String: MotifJSONValue] = ["format": .string(format), "outputPath": .string(path.path)]
            let pre = try jsonResult(await mcp.callTool(name: "motif_export", arguments: args))
            let reply = await mcp.callTool(name: "motif_export", arguments: args.merging(["action": .string("run")]) { _, new in new })
            try check((try? String(contentsOf: entry, encoding: .utf8)) == source &&
                      (try? String(contentsOf: data, encoding: .utf8)) == resource &&
                      (try? String(contentsOf: guardFile, encoding: .utf8)) == "guard", "Destroyed existing files")
            try check(reply.isError && pre["ok"] as? Bool == false, "Dangerous destination accepted")
            return
        }
        if name.hasPrefix("raster") {
            store.exportRangeMode = .inOut
            store.inTime = 0
            store.outTime = 1
            store.exportWidth = 320
            store.exportHeight = 180
            let replace = Task { @MainActor in
                guard name == "rasterSwap" else { return }
                while !Task.isCancelled {
                    if let progress = store.exportProgress, progress.phase == "render", progress.completedFrames >= 8 {
                        try resource.replacingOccurrences(of: "lime", with: "blue").write(to: data, atomically: true, encoding: .utf8)
                        return
                    }
                    try await Task.sleep(nanoseconds: 1_000_000)
                }
            }
            defer { replace.cancel() }
            let result = await mcp.callTool(name: "motif_export", arguments: [
                "action": .string("run"), "format": .string("pngSequence"), "outputPath": .string(output.path)
            ])
            try check(!result.isError, result.content.first?.text ?? "Export failed")
            try await replace.value
            let frames = try fm.contentsOfDirectory(at: output, includingPropertiesForKeys: nil).filter { $0.pathExtension == "png" }
            try check(frames.count == 24, "Expected 24 frames")
            for url in frames {
                guard let image = NSBitmapImageRep(data: try Data(contentsOf: url)),
                      let color = image.colorAt(x: image.pixelsWide / 2, y: image.pixelsHigh / 2)?.usingColorSpace(.sRGB),
                      color.greenComponent > 0.7 else { throw Failure("Wrong resource at \(url.lastPathComponent)") }
            }
            return
        }
        try fm.createDirectory(at: output, withIntermediateDirectories: false)
        let bundle = name == "reviewBundle"
        let destination = output.appendingPathComponent(bundle ? "review" : "review.html")
        store.exportFormat = bundle ? .htmlReviewDir : .htmlReviewSingle
        if name != "reviewControl" {
            store.exportFPS = .fps24
            store.exportRangeMode = .inOut
            let end = 0.02 + (bundle ? 1 / 24.0 : 0.5)
            let reply = try jsonResult(await mcp.callTool(name: "motif_timeline_control", arguments: [
                "action": .string("setInOut"), "inTime": .number(0.02), "outTime": .number(end)
            ]))
            try check(reply["outTime"] as? Double == end, "Expanded the user-selected export interval")
        }
        let receipt = try await store.runExport(to: destination)
        let html = bundle ? destination.appendingPathComponent("index.html") : destination
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let offline = WKWebView(frame: webView.frame, configuration: config)
        offline.loadFileURL(html, allowingReadAccessTo: output)
        for _ in 0..<60 {
            try await Task.sleep(nanoseconds: 50_000_000)
            if let result = try? await offline.evaluateJavaScript("""
                (()=>{const el=document.querySelector("iframe")?.contentDocument?.querySelector('#tile');
                return el?.dataset.result ? el.getAttribute('fill') : null})()
                """) as? String {
                try check(result == preview, "Review lost local fetch data")
                if name != "reviewControl" {
                    guard (try? await offline.evaluateJavaScript("!!window.motionReview")) as? Bool == true else { continue }
                    let expected = bundle ? 1 : 12
                    let matches = try await offline.callAsyncJavaScript("""
                        const timeline = document.querySelector('#timeline'), player = window.motionReview
                        if (+timeline.min !== 0 || +timeline.max !== count - 1) return false
                        for (const index of [count,0,1]) {
                            await player.seekFrame(index)
                            const tile = document.querySelector("iframe").contentDocument.querySelector("#tile")
                            const t = .02 + Math.min(index,count-1)/24
                            if (Math.abs(player.time - t) > 1e-9 || !(Math.abs(+tile.dataset.sample - t) < 1e-9)) return false
                        }
                        return true
                        """, arguments: ["count": expected], in: nil, contentWorld: .page)
                    try check(matches as? Bool == true && receipt.totalFrames == expected,
                              "Offline review clock, frame count or sample differs from PNG export")
                }
                return
            }
        }
        throw Failure("Review never became ready")
    }

    private func exportDuration(_ name: String, entry: URL, mcp: MCPWorkbenchBridge) async throws {
        let manual = name == "draftDuration", native = name == "nativeDuration"
        let measured = native ? 0.4 : manual ? 0.125 : 0.04
        let start = native ? 0.23 : 0, end = native ? 0.36 : measured
        let effect = native ? "<style>circle{animation:fade .4s linear both}@keyframes fade{from{opacity:0}to{opacity:1}}</style>" : ""
        func source(_ seconds: Double) -> String {
            """
            <!doctype html>\(effect)<svg viewBox="0 0 16 9"><circle r="1"/></svg>
            <script>window.animationReview={meta:{duration:\(seconds)},seekTime:t=>document.body.dataset.t=t}</script>
            """
        }
        try source(native ? 0.18 : manual ? 0.25 : measured).write(to: entry, atomically: true, encoding: .utf8)
        try check(await store.openProject(url: root), "Open failed")
        try await reload()
        store.exportFPS = .fps24
        store.exportWidth = 160
        store.exportHeight = 90
        store.autoUpdate = false
        if manual {
            store.enqueueSourceText(file: "index.html", newText: source(measured))
            try check(await store.flushSourceText(), "Duration edit failed")
        }
        let revision = store.draft.revision
        let expected = store.exportFPS.frameCount(inTime: start, outTime: end)
        if native { try check(store.setExportMarks(start: start, end: end), "Missing measured CSS time") }
        let output = root.deletingLastPathComponent().appendingPathComponent(name + "-review.html")
        for (format, destination) in [("pngSequence", output.deletingPathExtension()), ("htmlReviewSingle", output)] {
            let reply = try jsonResult(await mcp.callTool(name: "motif_export", arguments: [
                "format": .string(format), "action": .string("run"), "rangeMode": .string(native ? "inOut" : "full"),
                "outputPath": .string(destination.path)
            ]))
            try check(reply["revision"] as? String == revision && reply["totalFrames"] as? Int == expected &&
                      store.exportPreflight?.totalFrames == expected && store.exportProgress?.totalFrames == expected,
                      "Export did not follow the accepted revision's measured duration")
            if format == "pngSequence" {
                let frames = try FileManager.default.contentsOfDirectory(at: destination, includingPropertiesForKeys: nil)
                try check(frames.filter { $0.pathExtension == "png" }.count == expected, "Unexpected PNG frame count")
            }
        }
        let offline = WKWebView(frame: webView.frame)
        offline.loadFileURL(output, allowingReadAccessTo: output)
        for _ in 0..<60 {
            try await Task.sleep(for: .milliseconds(50))
            guard (try? await offline.evaluateJavaScript("!!window.motionReview")) as? Bool == true else { continue }
            let matches = try await offline.callAsyncJavaScript("""
                const player = motionReview, slider = document.getElementById('timeline')
                if (Math.abs(player.duration - duration) > 1e-9 || +slider.max - +slider.min + 1 !== count) return false
                for (let i = 0; i < count; ++i) {
                  await player.seekFrame(i + +slider.min)
                  const doc = document.querySelector('iframe').contentDocument
                  if (!(Math.abs(+doc.body.dataset.t - (start+i/24)) < 1e-9)) return false
                }
                return true
                """, arguments: ["start": start, "duration": measured, "count": expected], in: nil, contentWorld: .page)
            try check(matches as? Bool == true, "Offline playback used a different clock")
            if manual {
                await store.manualRefreshStage()
                try await reload()
                try check(store.draft.revision == revision && store.duration == measured, "Refresh changed the same revision's duration")
                await store.undo()
                try check(store.duration == 0.25, "Undo did not restore the accepted duration")
            }
            return
        }
        throw Failure("Review rejected its own range")
    }

    private func pendingOrStaleOperation(_ name: String, mcp: MCPWorkbenchBridge) async throws {
        let file = "index.html"
        let firstUse = ["scopeLock", "asyncScope"].contains(name) ? ##"<use id="copy" href="#tile" x="18"/>"## : ""
        let otherUse = name.hasPrefix("async") ? ##"<use id="b" href="#peer" x="40"/>"## : ""
        let effects = name == "activeEffects" ? """
        <script>for (const phase of [1]) {
            document.querySelector('#tile').animate([{opacity:0},{opacity:1}],{id:'a',duration:1000})
            document.querySelector('#tile').animate([{opacity:0},{opacity:1}],{id:'b',duration:1000})
        }</script>
        """ : ""
        let source = """
        <!doctype html><svg viewBox="0 0 120 60"><g id="group"><rect id="tile" x="10" width="20" height="40" fill="red"/></g>
        <circle id="peer" cx="60" cy="30" r="8"/>\(firstUse)\(otherUse)</svg>\(effects)
        """
        try source.write(to: root.appendingPathComponent(file), atomically: true, encoding: .utf8)
        try check(await store.openProject(url: root), "Open failed")
        try await reload()
        await store.seek(to: 0.5)
        let (_, tile) = try await element("#tile"), (_, peer) = try await element("#peer")
        let (_, group) = try await element("#group")
        let before = store.draft.version
        let key = effects.isEmpty ? "fill" : "opacity"
        var args: [String: MotifJSONValue] = [
            "layerId": .string(tile.permanentId), "propertyKey": .string(key), "value": .string(effects.isEmpty ? "blue" : "0.71")
        ]
        if !firstUse.isEmpty { args["scope"] = .string("global") }
        let decision = try jsonResult(await mcp.callTool(name: "motif_plan_edit", arguments: args))
        guard let digest = decision["digest"] as? String else { throw Failure("No digest") }
        args["planDigest"] = .string(digest)
        if name.hasSuffix("Lock") {
            let owner = name == "scopeLock" ? "copy" : tile.permanentId
            let result = await mcp.callTool(name: "motif_set_layer_lock", arguments: ["layerId": .string(owner), "locked": .bool(true)])
            try check(!result.isError && store.findLayer(id: owner, in: store.layers)?.locked == true, "Missing lock")
        }
        store.selectLayer(peer.id, jumpToSource: false)
        let selection = store.selectedLayerIds
        if name.hasPrefix("pending") {
            store.enqueueSourceText(file: file, newText: source + "<script>throw Error('editor pending')</script>")
            try check(!(await store.flushSourceText()), "Unexpectedly accepted invalid text")
            args["value"] = .string("orange")
        }
        if !otherUse.isEmpty {
            _ = try await webView.evaluateJavaScript(#"document.getElementById('b').setAttribute('href','#tile');true"#)
        }
        if name == "staleBinding" {
            _ = try await webView.evaluateJavaScript("document.getElementById('tile').id='changed';true")
        }
        if name == "activeEffects" { args["value"] = .string("0.22") }
        store.autoUpdate = false
        let inspect = store.onStageInspectRuntimeNodes
        var count = 0
        if name == "duringText" {
            store.onStageInspectRuntimeNodes = { [store] requests in
                count += 1
                if count == 2 { store.enqueueSourceText(file: file, newText: source + "<!-- manual -->") }
                return await inspect?(requests)
            }
        }
        if name == "pendingBatch" || name == "branchLock" {
            _ = await mcp.callTool(name: "motif_layer_structure", arguments: [
                "action": .string("delete"), "layerIds": .array([.string(group.permanentId), .string(peer.id)])
            ])
        } else {
            _ = await mcp.callTool(name: "motif_set_property", arguments: args)
        }
        store.onStageInspectRuntimeNodes = inspect
        if name == "duringText" {
            _ = await store.flushSourceText()
            return try check(store.files[file] == source + "<!-- manual -->", "Lost concurrent text input")
        }
        if name.hasPrefix("pending") { await store.undo() }
        try check(store.files[file] == source && store.draft.version == before && !store.canUndo, "Changed draft")
        let stable: Bool = try await read("""
        const el=document.querySelector('rect')
        return !!el && getComputedStyle(el).fill === 'rgb(255, 0, 0)' && getComputedStyle(el).opacity !== '0.22'
        """)
        try check(stable && store.selectedLayerIds == selection, "Refused edit affected preview or selection")
    }
}

extension EditorRoundTripProbe {
    private func motionCommand(_ name: String, mcp: MCPWorkbenchBridge) async throws {
        let js = name == "mcpJSRead"
        let source = js ? """
        export const duration=4;
        const poses=[{time:0,value:.1},{time:1,value:.9}];
        function sample(t){
          const a=poses[0], b=poses[1];
          return t >= b.time ? b.value : a.value + (b.value-a.value)*t*t;
        }
        export function frameSVG(t){return `<svg viewBox="0 0 50 50"><circle id="tile" r="5" opacity="${sample(t)}"/></svg>`}
        """ : """
        <!doctype html><svg viewBox="0 0 50 50"><rect id="tile" width="12" height="10">
        <animate attributeName="opacity" dur="1s" values="0;1" repeatCount="indefinite"/>
        </rect></svg><script>
        const svg=document.querySelector('svg');svg.pauseAnimations();window.__seek=s=>svg.setCurrentTime(s*.25)
        </script>
        """
        try source.write(to: root.appendingPathComponent(js ? "scene.js" : "index.html"), atomically: true, encoding: .utf8)
        try check(await store.openProject(url: root), "Open failed")
        try await reload()
        await store.seek(to: 0.5)
        let (_, target) = try await element("#tile")
        guard let track = store.singleTrack(for: target, key: "opacity"), let first = track.keyframes.first else {
            throw Failure("No active track")
        }
        let generation = store.frameGeneration
        var args: [String: MotifJSONValue] = [
            "layerId": .string(target.permanentId), "trackId": .string(track.id), "propertyKey": .string("opacity")
        ]
        store.autoUpdate = name == "mcpReceiptLive"
        switch name {
        case "mcpInvalidated":
            _ = try await webView.evaluateJavaScript("document.querySelector('animate').setAttribute('dur','2s');true")
            args["time"] = .number(0.5)
            let result = await mcp.callTool(name: "motif_evaluate_track", arguments: args)
            try check(result.isError, "Returned a stale phase after a DOM change")
        case "mcpReceiptLive":
            let update = Task { @MainActor in
                while !Task.isCancelled {
                    stage.syncIfNeeded(stageVersion: store.stageVersion)
                    try? await Task.sleep(for: .milliseconds(20))
                }
            }
            defer { update.cancel() }
            args["action"] = .string("upsert")
            args["time"] = .number(0.5)
            args["value"] = .string("0.45")
            let reply = try jsonResult(await mcp.callTool(name: "motif_edit_keyframe", arguments: args))
            try check(reply["applied"] as? Bool == true && reply["trackId"] as? String == track.id &&
                      reply["keyframeCount"] as? Int == 3, "No published keyframe count")
        case "mcpJSRead", "mcpSample":
            for t in js ? [0.25, 0.75, 0.5] : [1.25, 2.5, 0.5] {
                let payload: [String: MotifJSONValue] = ["trackId": .string(track.id), "time": .number(t)]
                let result = try jsonResult(await mcp.callTool(name: "motif_evaluate_track", arguments: payload))
                let value = Double(result["value"] as? String ?? "") ?? -1
                let expected = js ? (0.1 + 0.8 * t * t) : t / 4
                try check(abs(value - expected) < 0.001, "Expected \(expected), got \(value)")
                try check(store.currentTime == 0.5 && store.frameGeneration == generation && !store.dirty, "Read changed the live preview")
            }
        case "mcpReceipt":
            args["value"] = .string("0.72")
            let plan = try jsonResult(await mcp.callTool(name: "motif_plan_edit", arguments: args))
            guard let digest = plan["digest"] as? String else { throw Failure("Missing digest") }
            args["planDigest"] = .string(digest)
            let result = try jsonResult(await mcp.callTool(name: "motif_set_property", arguments: args))
            let decision = result["decision"] as? [String: Any]
            try check(result["applied"] as? Bool == true && decision?["digest"] as? String == digest,
                      "Lost the actual track decision")
            try check(store.files["index.html"]?.contains("0;0.125;1") == true, "Wrong source phase")
        default:
            args["action"] = .string(name == "mcpPreset" ? "setPreset" : "setEase")
            args["keyframeId"] = .string(first.id)
            args["outInterp"] = .string("bezier")
            if name == "mcpPreset" { args["inInterp"] = .string("bezier") }
            else { args["outEase"] = .object(["speed": .string("invalid")]) }
            let result = await mcp.callTool(name: "motif_edit_keyframe", arguments: args)
            if name == "mcpPreset" {
                let object = try jsonResult(result)
                try check(object["applied"] as? Bool == true && object["decision"] is [String: Any] &&
                          store.files["index.html"]?.contains("keySplines=") == true, "No preset receipt")
            } else {
                try check(result.isError && !store.dirty && store.files["index.html"] == source, "Malformed handle changed a stop")
            }
        }
    }
}

extension EditorRoundTripProbe {
    private func laterReference(_ name: String, mcp: MCPWorkbenchBridge) async throws {
        let head = #"<svg viewBox="0 0 130 40"><rect id="tile" x="1" y="2" width="20" height="18"/><rect id="peer" x="30" y="2" width="8" height="14"/>"#
        let module = name == "joinHref" || name == "independentHref"
        let file = module ? "scene.mjs" : "index.html"
        let source: String
        if module {
            let id = name == "joinHref" ? "tile" : "peer"
            source = """
            export const duration=16
            export function frameSVG(t){return `\(head)`+(t>2.2?'<use id="copy" href="#'+'\(id)'+'" x="55"/>':'')+'</svg>'}
            """
        } else {
            let change: String = switch name {
            case "filteredHref", "symbolFilteredHref", "independentFilteredHref":
                "Array.from(u.attributes).filter(a=>a.localName==='href').forEach(a=>a.value=" +
                    (name == "independentFilteredHref" ? "'#peer'" : "next") + ")"
            case "attributeHref", "symbolHref": "u.getAttributeNode('href').value=next"
            case "spreadHref": "const args=['href',next];u.setAttribute(...args)"
            case "assignedHref": "Object.assign(u.href,{baseVal:next})"
            case "symbolIndependentHref": "u.getAttributeNode('href').value='#peer'"
            case "baseHref": "u.href.baseVal=t>2.2?'#tile':'#peer'"
            case "aliasHref": "const link=u.href; if(t>2.2)link.baseVal='#tile';else link.baseVal='#peer'"
            case "cloneSelector":
                "if(t>2.2&&u.localName==='use'){const n=document.querySelector('rect:first-of-type').cloneNode(true);n.id='copy';u.replaceWith(n)}"
            default: "const write=u.setAttribute.bind(u);write('href',t>2.2?'#tile':'#peer')"
            }
            let nested = name.hasPrefix("symbol")
            let uses = nested ?
                ##"<symbol id="icon"><use id="link" href="#peer"/></symbol><use id="copy" href="#icon" x="55"/>"## :
                ##"<use id="copy" href="#peer" x="55"/>"##
            source = """
            <!doctype html><body>\(head)\(uses)</svg>
            <script>const isLate=s=>s>2.2;
            window.__seek=t=>{const u=document.getElementById('\(nested ? "link" : "copy")'),next=isLate(t)?'#tile':'#peer';\(change)};
            window.animationReview={meta:{duration:16},seekTime:window.__seek}</script></body>
            """
        }
        try source.write(to: root.appendingPathComponent(file), atomically: true, encoding: .utf8)
        try check(await store.openProject(url: root), "Failed to open reference example")
        try await reload()
        await store.seek(to: 12)
        let measure = #"return document.getElementById("copy").getBBox().width"#
        let before: Double = try await read(measure)
        let independent = name == "independentHref" || name == "symbolIndependentHref" || name == "independentFilteredHref"
        try check(before == (independent ? 8 : 20), "Expected later use")
        if name == "cloneSelector" {
            store.stageVersion += 1
            await store.seek(to: 0)
            try await reload()
        }
        await store.seek(to: 0)
        let (_, tile) = try await element("#tile")
        let plan = try jsonResult(await mcp.callTool(name: "motif_plan_edit", arguments: [
            "layerId": .string(tile.permanentId), "propertyKey": .string("width"), "value": .string("32")
        ]))
        let edit = await store.changeProperty(layerId: tile.permanentId, key: "width", value: "32")
        if edit.applied { try await reload() }
        await store.seek(to: 12)
        let after: Double = try await read(measure)
        try check(after == before, "Edited a later instance from \(before) to \(after)")
        // An opaque DOM callback may first reveal its consumers during the
        // candidate comparison. The planning result is provisional until then.
        let observedOnly = ["filteredHref","symbolFilteredHref"].contains(name)
        try check((observedOnly || plan["ok"] as? Bool == independent) && edit.applied == independent &&
                  store.canUndo == independent && store.dirty == independent, "Scope disagrees with source consumers")
    }
}

extension EditorRoundTripProbe {
    private func pathEffect(_ name: String, file: URL, mcp: MCPWorkbenchBridge) async throws {
        let ambiguous = name == "pathAmbiguous"
        let first = ambiguous ? #"<animate attributeName="d" dur="1s" values="M10 53 L16 57;M20 53 L26 57"/>"# : ""
        let source = """
        <!doctype html><svg viewBox="0 0 150 60"><path id="line" d="M8 53 L14 57" stroke="black">
          \(first)<animate attributeName="d" begin="2s" dur="1s" repeatCount="indefinite" values="M30 53 L36 57;M40 53 L46 57"/>
        </path></svg>
        """
        try source.write(to: file, atomically: true, encoding: .utf8)
        try check(await store.openProject(url: root), "Missing vector project")
        try await reload()
        await store.seek(to: ambiguous ? 2.5 : 5.5)
        let (_, layer) = try await element("#line")
        let measured: Double = try await read("return document.querySelector('#line').getPointAtLength(0).x")
        let tracks = store.tracks(for: layer, key: "d")
        guard tracks.count == (ambiguous ? 2 : 1), let track = tracks.first(where: { $0.keyframes.first?.time.seconds == 2 })
        else { throw Failure("Missing native d track") }
        await store.selectTimelineTrack(track)
        await store.enterVectorEditMode(for: layer)
        guard let session = store.vectorSessionID else { throw Failure("Missing path session") }
        var args: [String: MotifJSONValue] = ["action": .string("inspect"), "layerId": .string(layer.id)]
        if ambiguous {
            for command in [args, args.merging(["action": .string("moveAnchor"), "index": .number(0),
                                                "dx": .number(1), "dy": .number(0)]) { _, new in new }] {
                let reply = await mcp.callTool(name: "motif_vector_edit", arguments: command)
                try check(reply.isError && store.selectedTrackId == track.id && store.vectorSessionID == session &&
                          !store.dirty && !store.canUndo, "Ambiguous request replaced the GUI's track or anchors")
            }
            args["trackId"] = .string(track.id)
        }
        let report = try jsonResult(await mcp.callTool(name: "motif_vector_edit", arguments: args))
        let nodes = (report["subpaths"] as? [[String: Any]])?.first?["anchors"] as? [[String: Any]]
        let x = nodes?.first?["localX"] as? Double ?? -1
        try check(abs(measured - 35) < 0.001 && abs(x - measured) < 0.001, "Anchor \(x) differs from WebKit \(measured)")
        try check(report["trackId"] as? String == track.id, "Path receipt omits the chosen effect")
        let moved = await store.moveVectorAnchor(index: 0, dx: 2, dy: 0)
        try check(moved?.applied == true && store.files["index.html"]?.contains("M37 53 L41 57") == true &&
                  store.files["index.html"]?.contains("keyTimes=\"0;0.5;1\"") == true, "Edited the wrong phase")
        try await reload()
        for time in [2.5, 4.5, 3.5] {
            await store.seek(to: time)
            let value: Double = try await read("return document.querySelector('#line').getPointAtLength(0).x")
            try check(abs(value - 37) < 0.005, "Lost the path period or used the base path")
        }
    }

    private func vectorReport(_ name: String, mcp: MCPWorkbenchBridge) async throws {
        let path = name == "pathDetail" ? "M0 0 " + (1...53).map { "L\($0) 4" }.joined(separator: " ") :
            "M1.125 2.333333 L11.123456789 4.56789 L10 12 Z M18 5 L21 7"
        let other = ["pathShared", "pathCancel"].contains(name) ? ##"<use href="#line" id="copy" x="40"/>"## :
            #"<g id="eyes"></g><script>document.getElementById('eyes').innerHTML='\x3ccircle r="2"/\x3e'.repeat(2)</script>"#
        let source = """
        <!doctype html><body><svg viewBox="0 0 100 50"><path id="line" d="\(path)"/>
        \(other)</svg></body>
        """
        try source.write(to: root.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        try check(await store.openProject(url: root), "Failed to open vector example")
        try await reload()
        let (_, layer) = try await element("#line")
        if name.hasPrefix("runtime"), name != "runtimeKeys" {
            let (_, eye) = try await element("#eyes circle:first-of-type")
            var fields: [String: MotifJSONValue] = ["layerId": .string(eye.id)]
            let tool: String
            switch name {
            case "runtimeMove":
                tool = "transform_layer"
                fields["dx"] = .number(3)
            case "runtimePaint":
                tool = "vector_appearance"
                fields["fill"] = .string("#336699")
            case "runtimeOpacity":
                tool = "set_layer_compositing"
                fields["opacity"] = .number(0.3)
            default:
                tool = "set_property"
                fields["propertyKey"] = .string("opacity")
                fields["value"] = .string("0.3")
                let plan = try jsonResult(await mcp.callTool(name: "motif_plan_edit", arguments: fields))
                guard let digest = plan["digest"] as? String else { throw Failure("Missing preview plan") }
                fields["planDigest"] = .string(digest)
            }
            let reply = try jsonResult(await mcp.callTool(name: "motif_" + tool, arguments: fields))
            try check(!store.dirty && !store.canUndo && reply["applied"] as? Bool == false &&
                      reply["previewOnly"] as? Bool == true, "Not a runtime preview: \(reply["reason"] ?? "")")
            guard let decision = reply["decision"] as? [String: Any], let digest = decision["digest"] as? String else {
                throw Failure("Lost source decision while rendering the preview")
            }
            let identity = (decision["identity"] as? [[String: Any]])?.first
            try check(identity?["permanentId"] is NSNull && identity?["target"] as? String == eye.id &&
                      decision["reason"] is String && (fields["planDigest"] == nil || fields["planDigest"] == .string(digest)),
                      "Transient target, limitation or reviewed decision changed")
            let untouched: Bool = try await read("""
              const [a,b] = document.querySelectorAll('#eyes circle');
              return a.outerHTML !== b.outerHTML && !b.hasAttribute('style') && !b.hasAttribute('transform');
            """)
            return try check(untouched, "Runtime-only change affected sibling")
        }
        if name == "runtimeKeys" {
            let report = try jsonResult(await mcp.callTool(name: "motif_get_layers", arguments: ["flat": .bool(true)]))
            let layers = report["layers"] as? [[String: Any]] ?? []
            let eyes = layers.filter { $0["tag"] as? String == "circle" }
            try check(eyes.count == 2 && Set(eyes.compactMap { $0["id"] as? String }).count == 2,
                      "Did not expose both runtime nodes")
            try check(eyes.allSatisfy { $0["permanentId"] is NSNull && $0["identityStability"] as? String == "structural" &&
                        $0["runtimeOperable"] as? Bool == true }, "Presented transient handles as permanent identities")
            let named = layers.first { $0["id"] as? String == layer.id }
            return try check(named?["permanentId"] as? String == layer.permanentId, "Lost the authored path identity")
        }
        store.autoUpdate = false // The harness reloads its isolated WKWebView explicitly.
        var args: [String: MotifJSONValue] = ["action": .string("inspect"), "layerId": .string(layer.id)]
        let report = try jsonResult(await mcp.callTool(name: "motif_vector_edit", arguments: args))
        let paths = report["subpaths"] as? [[String: Any]] ?? []
        if name == "pathCount" {
            return try check(report["anchorCount"] as? Int == 5 && paths.count == 2, "Close and move commands were counted as extra anchors")
        }
        if name == "pathDetail" {
            let nodes = paths.first?["anchors"] as? [[String: Any]] ?? []
            return try check(nodes.count == 54 && nodes.last?["index"] as? Int == 53, "MCP silently omitted valid handles")
        }
        if name == "pathCancel" {
            let original = store.activeVectorPath
            _ = await store.moveVectorAnchor(index: 0, dx: 2, dy: 0)
            try check(store.pendingScopePrompt != nil, "No shared-definition prompt")
            store.pendingScopePrompt = nil
            try check(store.activeVectorPath == original && !store.dirty, "Cancel retained provisional path geometry")
            _ = await store.moveVectorAnchor(index: 0, dx: 2, dy: 0)
            await store.confirmPendingScope(.global)
            let start = store.activeVectorPath?.subpaths.first?.anchors.first?.point
            return try check(start == .init(x: 3.125, y: 2.333333), "Cancelled delta leaked into the next confirmation")
        }
        if name == "pathShared" {
            let result = await store.moveVectorAnchor(index: 0, dx: 2, dy: 0)
            try check(!store.dirty && store.pendingScopePrompt?.scopeInfo.canGlobal == true &&
                      result?.needsScopeConfirmation == true, "Expected a shared-definition choice")
            await store.confirmPendingScope(.global)
            try check(store.dirty && store.canUndo, store.statusMessage)
            await store.manualRefreshStage()
            try await reload()
            let same: Bool = try await read("""
            const a=document.querySelector('#line'), b=document.querySelector('#copy');
            return a.getPointAtLength(0).x===3.125 && Math.abs(a.getBBox().x-b.getBBox().x+40)<.001;
            """)
            return try check(same, "Confirmed reference did not reflect the requested anchor")
        }
        args["action"] = .string("moveAnchor")
        args["index"] = .number(0)
        args["dx"] = .number(2)
        args["dy"] = .number(0)
        args["coordSpace"] = .string("local")
        if name == "pathInvalid" {
            args["subpath"] = .number(0.5)
            let response = await mcp.callTool(name: "motif_vector_edit", arguments: args)
            return try check(response.isError && !store.dirty && !store.canUndo, "Fractional subpath redirected to the active subpath")
        }
        let reply = try jsonResult(await mcp.callTool(name: "motif_vector_edit", arguments: args))
        try check(reply["applied"] as? Bool == true && store.dirty, "No vector change")
        if name == "pathReceipt" {
            return try check((reply["decision"] as? [String: Any])?["digest"] is String && reply["anchorCount"] as? Int == 5,
                             "Missing decision or wrong anchor count after commit")
        }
        await store.manualRefreshStage()
        try await reload()
        let current: String = try await read("return document.getElementById('line').getAttribute('d')")
        let geometry = try VectorPathEngine.parse(current)
        try check(geometry.subpaths[0].anchors[0].point == .init(x: 3.125, y: 2.333333) &&
                  geometry.subpaths[0].anchors[1].point == .init(x: 11.123456789, y: 4.56789),
                  "One move rounded unrelated coordinates (\(current))")
    }
}

extension EditorRoundTripProbe {
    private func receiptReport(_ name: String, mcp: MCPWorkbenchBridge) async throws {
        let shared = name == "paintPreview" || name == "paintCancel"
        let reference = shared ? ##"<use href="#tile" x="60"/>"## : ""
        let source = """
        <!doctype html><body><svg viewBox="0 0 100 60">
        <rect id="tile" x="3" y="6" width="15" height="18" fill="red"/>
        <circle id="peer" cx="44" cy="20" r="5"/>\(reference)</svg></body>
        """
        try source.write(to: root.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        try check(await store.openProject(url: root), "Could not open receipt fixture")
        try await reload()
        store.autoUpdate = false
        let file = root.deletingLastPathComponent().appendingPathComponent(name + ".png")
        let (_, tile) = try await element("#tile")
        let (_, peer) = try await element("#peer")
        store.selectLayer(peer.id, jumpToSource: false)
        if ["badBoolAlias", "badBoolEmpty"].contains(name) { store.toggleLayerSelection(tile.id) }
        let selection = store.selectedLayerIds, version = store.draft.version, files = store.files
        let audioBefore = store.audioSelection, appearance = store.activeAppearance, toolBefore = store.activeTool
        let tool: String
        var args: [String: MotifJSONValue] = ["layerId": .string(tile.id)]
        switch name {
        case "badDeleteIndex", "badIndexCode", "badHandleOperation", "badSplitArgument":
            tool = "vector_edit"
            args["action"] = .string("deleteAnchor")
            if name == "badIndexCode" { args["segmentIndex"] = .number(1) }
            if name == "badHandleOperation" {
                args["index"] = .number(1)
                args["isOutgoing"] = .bool(false)
            }
            if name == "badSplitArgument" {
                args["action"] = .string("insertAnchor")
                args["index"] = .number(0)
                args["segmentIndex"] = .number(1)
            }
        case "badSelectMode", "badSelectEmpty":
            tool = "select_layer"
            args["mode"] = .string(name == "badSelectMode" ? "tgl" : "clear")
        case "badSoloAction":
            tool = "set_layer_solo"
            args["action"] = .string("maybe")
        case "badBlankTargets":
            tool = "layer_structure"
            args = ["action": .string("delete"), "layerIds": .array([])]
        case "badTransformScope":
            tool = "transform_layer"
            args["dx"] = .number(2)
            args["scope"] = .number(5)
        case "badReorderMode":
            tool = "layer_structure"
            args["action"] = .string("reorder")
            args["direction"] = .string("up")
            args["targetIndex"] = .number(1)
        case "badDeleteGroup", "badDeleteParent":
            tool = "layer_structure"
            args = ["action": .string("delete"), name == "badDeleteGroup" ? "groupId" : "parentId": .string(tile.id)]
        case "badBoolAlias", "badBoolEmpty":
            tool = "vector_boolean"
            args = ["op": .string("unite")]
            if name == "badBoolAlias" { args["layerIds"] = .array([.string(peer.id), .string("missing")]) }
            else { args["sourceIds"] = .array([]) }
        case "badAnchor", "badSegment":
            tool = "vector_edit"
            if name == "badAnchor" {
                args.merge(["action": .string("moveAnchor"), "index": .number(18), "dx": .number(1), "dy": .number(2)]) { a, _ in a }
            } else {
                args["action"] = .string("splitSegment")
                args["segmentIndex"] = .number(73)
            }
        case "badShapeDestination":
            tool = "vector_create"
            args = ["kind": .string("rectangle"), "parentId": .string("noGroup"), "width": .number(9), "height": .number(6)]
        case "badToolAction":
            tool = "check_unsaved_guard"
            args = ["action": .string("discard"), "target": .string("wrong")]
        case "badTrim", "badRangeOrder":
            tool = "audio_control"
            args = ["action": .string("setRange"), "inSeconds": name == "badTrim" ? .string("wrong") : .number(0.8),
                    "outSeconds": .number(0.45)]
        case "paintPreview", "paintCancel":
            if name == "paintCancel" {
                let result = await store.setVectorAppearance(objectId: tile.id, appearance: VectorAppearance(fill: "#ff34d0"))
                try check(store.pendingScopePrompt != nil && result?.needsScopeConfirmation == true, "No shared paint proposal")
                store.pendingScopePrompt = nil
            } else {
                args["fill"] = .string("#ff34d0")
                let result = try jsonResult(await mcp.callTool(name: "motif_vector_appearance", arguments: args))
                try check(result["applied"] as? Bool == false, "Unconfirmed edit reached other SVG users")
            }
            try check(!store.dirty && store.files == files && store.activeAppearance == appearance, "Pending paint changed drawing defaults")
            let created = await store.createVectorShape(kind: .rectangle, rect: store.stageViewBox.insertionRect(x: 12, y: 24, width: 10, height: 11))
            return try check(created?.applied == true && store.files["index.html"]?.contains("#ff34d0") == false, "Leaked into new shape")
        case "badPoints", "badPairs":
            tool = "vector_create"
            let broken: MotifJSONValue = name == "badPairs" ? .string("3 bad 5") : .object(["x": .string("bad")])
            args = ["kind": .string("line"), "points": .array([.string("2 1"), broken, .string("40 35")])]
        case "badParent", "badSides":
            tool = "vector_create"
            args = ["kind": .string("polygon"), "width": .number(10), "height": .number(10)]
            if name == "badParent" { args["parentId"] = .number(7) }
            if name == "badSides" { args["sides"] = .number(5.1) }
        case "badBoolean":
            tool = "vector_boolean"
            args = ["op": .string("unite"), "sourceIds": .array([.string(tile.id), .string(peer.id)]),
                    "keepOriginals": .string("true")]
        case "badHistory":
            tool = "history"
            args = ["action": .string("oops")]
        case "emptyHistory":
            let empty = try jsonResult(await mcp.callTool(name: "motif_history", arguments: ["action": .string("undo")]))
            return try check(empty["applied"] as? Bool == false && !store.dirty && store.draft.version == version,
                             "Reported undo without a change")
        case "pendingClose", "pendingOpen", "exportingClose":
            if name == "exportingClose" { store.isExporting = true }
            else { try check(store.editorActions.begin(), "Could not reserve edit") }
            defer {
                if name == "exportingClose" { store.isExporting = false }
                else { store.editorActions.end(store) }
            }
            let replaced = name == "pendingOpen"
                ? await store.openProjectWithGuard(url: root, discardUnsaved: true)
                : await store.closeProject(discardUnsaved: true)
            return try check(!replaced && store.draft.version == version && store.files == files,
                             "Replaced a workspace in use")
        case "badAudio":
            tool = "audio_control"
            let audio = file.deletingPathExtension().appendingPathExtension("wav")
            try Data("not audio".utf8).write(to: audio)
            args = ["action": .string("import"), "sourcePath": .string(audio.path)]
        case "imageDecision":
            tool = "import_image"
            guard let pixel = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 1,
                                                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
                  let data = pixel.representation(using: .png, properties: [:]) else { throw Failure("Image fixture failed") }
            try data.write(to: file)
            args = ["sourcePath": .string(file.path), "width": .number(8)]
        case "badTransform", "transformDecision":
            tool = "transform_layer"
            args["dx"] = .number(3)
            if name == "badTransform" { args["scaleY"] = .string("invalid") }
        case "badOpacity", "badBlend", "compositionDecision":
            tool = "set_layer_compositing"
            args["opacity"] = .number(0.45)
            if name == "badOpacity" { args["opacity"] = .number(1.7) }
            if name == "badBlend" { args["blendMode"] = .string("invalid") }
        case "badAppearance", "paintDecision":
            tool = "vector_appearance"
            args["fill"] = .string("blue")
            if name == "badAppearance" { args["strokeWidth"] = .string("invalid") }
        case "badVectorKind":
            tool = "vector_create"
            args = ["kind": .string("invalid"), "width": .number(10), "height": .number(9)]
        case "badReorder":
            tool = "layer_structure"
            args["action"] = .string("reorder")
            args["targetIndex"] = .number(0.7)
        default:
            tool = "layer_structure"
            args = ["action": .string("delete"), "layerIds": .array([.string(tile.id), .string(peer.permanentId)])]
        }
        let reply = await mcp.callTool(name: "motif_" + tool, arguments: args)
        if name.hasPrefix("bad") {
            let object = try? jsonResult(reply)
            try check(reply.isError || object?["applied"] as? Bool == false, "Accepted malformed input")
            return try check(!store.dirty && store.draft.version == version && store.files == files && !store.canUndo &&
                             store.selectedLayerIds == selection && store.memoryBinaryAssets.isEmpty && store.audioURL == nil &&
                             store.audioSelection == audioBefore && store.activeTool == toolBefore && !store.vectorEditMode,
                             "Rejected request had side effects")
        }
        let result = try jsonResult(reply)
        try check(result["applied"] as? Bool == true && store.dirty, "No change for \(tool)")
        guard let decision = result["decision"] as? [String: Any], let digest = decision["digest"] as? String,
              let ranges = decision["ranges"] as? [[String: Any]] else { throw Failure("Lost the decision for \(tool)") }
        let targets = decision["targets"] as? [String] ?? []
        try check(decision["operation"] is String, "Lost the name of the planned operation")
        try check(digest.count == 64 && ranges.first?["file"] as? String == "index.html", "Incomplete source proof")
        if name == "imageDecision" {
            try check((decision["resources"] as? [[String: Any]])?.count == 1, "Lost new resource fingerprint")
        } else {
            try check(Set(targets) == (name == "structureDecision" ? [tile.id, peer.id] : [tile.id]), "Wrong objects")
        }
        let undone = try jsonResult(await mcp.callTool(name: "motif_history", arguments: ["action": .string("undo")]))
        try check(undone["applied"] as? Bool == true && (undone["version"] as? [String: Any])?["revision"] as? String == version?.revision,
                  "Undo must report the resulting source revision")
        try check(!store.canUndo && store.files == files && !store.dirty, "Expected exactly one history item")
    }
}

extension EditorRoundTripProbe {
    // Deliver a native edit from the last displayed buffer either during disk
    // adoption or just after publication, before the representable refreshes.
    private func editorRace(_ file: String, entry: URL, source: String, queued: Bool, saving: Bool) async throws {
        let view = MotifCodeTextView(text: source) { previous, current in
            self.store.enqueueSourceText(file: file, newText: current, basedOn: previous)
        }
        let editor = NSTextView(usingTextLayoutManager: false)
        editor.string = source
        let coordinator = view.makeCoordinator()
        coordinator.textView = editor
        editor.delegate = coordinator
        func append(_ suffix: String) {
            editor.insertText(suffix, replacementRange: NSRange(location: (editor.string as NSString).length, length: 0))
        }
        let disk = source.replacingOccurrences(of: "red", with: "cyan")
        try disk.write(to: entry, atomically: true, encoding: .utf8)
        let first = "<!--a-->", next = "<!--b-->"
        let event = Task { @MainActor in
            if queued {
                guard self.store.editorActions.busy else { throw Failure("Missed the publication window") }
                append(first)
            }
        }
        if saving {
            try check(await !store.saveProject(), "Save should report the newer input")
        } else {
            _ = await store.scanExternalChanges()
        }
        try await event.value
        try check(store.files[file] == disk, "Clean external change not adopted")
        if !queued { append(first) }
        try check(await !store.flushSourceText(), "Accepted an edit from the stale text view")
        try check(store.editorText(for: file) == source + first, "Lost visible input")
        append(next)
        try check(await !store.saveProject(), "Second keystroke rebased stale bytes onto new version")
        try check(store.files[file] == disk && store.editorText(for: file) == source + first + next &&
                  store.canUndo, "Lost an input side or cannot discard")
        let outcome = await store.undo()
        try check(outcome.discardedInput && store.editorText(for: file) == disk && !store.dirty &&
                  !store.canUndo, "Stale text moved history")
        try check(try String(contentsOf: entry, encoding: .utf8) == disk, "Overwrote external bytes")
    }
}

extension EditorRoundTripProbe {
    private func editorQueue(_ name: String, file: String, source: String, other: String,
                             mcp: MCPWorkbenchBridge) async throws {
        guard let original = store.files[other] else { throw Failure("Missing second editor") }
        let first = source + "<!--1-->", last = first + "<!--2-->", sibling = original + " // later"
        let disk = root.appendingPathComponent(file)
        func waitForAction() async throws {
            for _ in 0..<500 {
                if store.editorActions.busy { return }
                await Task.yield()
            }
            throw Failure("Missed pending action")
        }
        if name.hasPrefix("renamed") {
            store.openFileTab(other)
            let moved = root.appendingPathComponent("other.js")
            try FileManager.default.moveItem(at: root.appendingPathComponent(other), to: moved)
            let input = Task { @MainActor in
                if name == "renamedQueue" {
                    try await waitForAction()
                    store.enqueueSourceText(file: other, newText: sibling, basedOn: original)
                }
            }
            _ = await store.scanExternalChanges()
            try await input.value
            try check(store.files[other] == nil && store.files["other.js"] == original, "Rename not adopted")
            if name == "renamedInput" { store.enqueueSourceText(file: other, newText: sibling, basedOn: original) }
            try check(await !store.saveProject(), "Dropped text for removed file")
            store.openFileTab(other)
            let read = await mcp.callTool(name: "motif_source_inspect", arguments: ["file": .string(other)])
            let text = try jsonResult(read)
            try check(store.activeTab == other && store.openTabs.contains(other) && text["content"] as? String == sibling &&
                      text["pending"] as? Bool == true && store.canUndo, "Input for removed file is unreachable")
            if name == "renamedInput" { await store.undo() }
            else { _ = await store.requestCloseFileTab(other, overrideChoice: .discard) }
            try check(!store.dirty && !store.openTabs.contains(other) && store.activeTab != other, "Cannot dismiss recovered text")
            try check(try String(contentsOf: moved, encoding: .utf8) == original &&
                      !FileManager.default.fileExists(atPath: root.appendingPathComponent(other).path), "Wrote an old file back")
            return
        }
        store.openFileTab(file)
        store.enqueueSourceText(file: file, newText: first)
        if name == "editorOrder" {
            try await waitForAction()
            store.enqueueSourceText(file: other, newText: sibling)
            store.enqueueSourceText(file: file, newText: last, basedOn: first)
            try check(await store.flushSourceText(), "Blocked coalesced input")
            await store.undo()
            try check(store.files[file] == first && store.files[other] == sibling, "Undo skipped the most recent keystroke")
            await store.redo()
            try check(store.files[file] == last && store.files[other] == sibling, "Redo lost text")
            return
        }
        try check(await store.flushSourceText(), "Rejected initial text")
        let external = name == "discardConflictTyping" ? source + "<!--other-->" : source
        if external != source {
            try external.write(to: disk, atomically: true, encoding: .utf8)
            _ = await store.scanExternalChanges()
        }
        let typing = Task { @MainActor in
            try await waitForAction()
            store.enqueueSourceText(file: file, newText: last, basedOn: first)
        }
        let result = await store.requestCloseFileTab(file, overrideChoice: .discard)
        try await typing.value
        _ = await store.flushSourceText()
        try check(!result.proceed && store.openTabs.contains(file) && store.editorText(for: file) == last &&
                  store.dirty, "Discarded newer input with the previous close request")
        try check(try String(contentsOf: disk, encoding: .utf8) == external, "Discard overwrote disk")
    }
}

extension EditorRoundTripProbe {
    private func singleResource(_ name: String, entry: URL, file: String) async throws {
        let module = name.hasPrefix("singleImport"), late = name == "singleLateResource"
        let broken = name == "singleRejectedDependency"
        func page(_ request: Bool) -> String {
            let runtime = module || name == "singleSourceAdd"
                ? "const {tone}=await import('./'+['pal','ette'].join('')+'.js')"
                : "const {tone}=await (await fetch(['rh','ythm'].join('')+'.json')).json()"
            return """
            <!doctype html><svg viewBox="0 0 80 50"><rect width="25" height="25" fill="red" id="tile"/></svg>
            <script>window.__seek=async s=>{
                if (!\(request) || (\(late) && s<1)) return
                \(runtime)
                document.querySelector('#tile').setAttribute('fill',tone)
                \(broken ? "throw Error('after resource')" : "")
            }</script>
            """
        }
        let source = page(module || late)
        for (path, text) in [file:source, "palette.js":"export {tone} from './tone.mjs'", "tone.mjs":"export const tone='teal'",
                             "other.js":"throw Error('unrelated')", "rhythm.json":#"{"tone":"lime"}"#] {
            try text.write(to: root.appendingPathComponent(path), atomically: true, encoding: .utf8)
        }
        let nested = name == "singleImportFetch" || name == "singleImportMeta"
        let relativeToModule = name == "singleImportMeta"
        if nested {
            let folder = root.appendingPathComponent("lib")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            func write(_ path: String, _ content: String) throws {
                try content.write(to: root.appendingPathComponent(path), atomically: true, encoding: .utf8)
            }
            let fetch = relativeToModule ? "fetch(new URL('./theme.json',import.meta.url))" : "fetch('./theme.json')"
            try write("palette.js", "export {tone} from './lib/tone.mjs'")
            try write("lib/tone.mjs", "const response=await \(fetch);export const tone=(await response.json()).tone")
            let value = #"{"tone":"teal"}"#, unused = #"{"tone":"tan","private":"unexpected"}"#
            try write("theme.json", relativeToModule ? unused : value)
            try write("lib/theme.json", relativeToModule ? value : unused)
        }
        try check(await store.openProject(url: entry), "Cannot open single HTML")
        let base = store.draft.version
        try await reload()
        if module {
            let expected: Set<String> = nested ? [relativeToModule ? "lib/theme.json" : "theme.json"] : []
            try check(Set(store.files.keys) == [file, "palette.js", nested ? "lib/tone.mjs" : "tone.mjs"] && Set(store.draft.assetFiles) == expected &&
                      store.draft.version != base && !store.dirty && !store.canUndo, "Dynamic module not in projection")
            if name == "singleImportReview" || nested {
                let output = root.deletingLastPathComponent().appendingPathComponent(name+"-review.html")
                store.exportFormat = .htmlReviewSingle
                let receipt = try await store.runExport(to: output)
                let browser = WKWebView(frame: webView.frame)
                browser.loadFileURL(output, allowingReadAccessTo: output)
                for _ in 0..<50 {
                    try await Task.sleep(for: .milliseconds(50))
                    if let fill = try? await browser.evaluateJavaScript("""
                        document.querySelector("iframe")?.contentDocument?.querySelector('#tile')?.getAttribute('fill')
                        """) as? String, fill == "teal" { return }
                }
                throw Failure("Review lost observed module \(receipt.warnings ?? [])")
            }
            store.enqueueSourceText(file: "tone.mjs", newText: "export const tone='gray'")
            try check(await store.flushSourceText(), "Could not edit observed import")
            await store.undo()
            try check(store.files["tone.mjs"] == "export const tone='teal'" && !store.dirty, "Module edit not reversible")
            return
        }
        try check(store.draft.assetFiles.isEmpty && Set(store.files.keys) == [file], "Unrelated files admitted")
        let proposed = late ? source + "<!--manual-->" : page(true)
        store.enqueueSourceText(file: file, newText: proposed)
        let accepted = await store.flushSourceText()
        if broken {
            try check(!accepted && store.draft.version == base && store.files[file] == source && store.draft.assetFiles.isEmpty &&
                      !store.draft.canUndo, "Rejected dependency leaked into accepted state")
            await store.undo()
            return
        }
        try check(accepted, "New dependency blocked manual text \(store.errorBanner ?? "")")
        if name == "singleSourceAdd" {
            store.openFileTab("palette.js")
            try check(store.activeTab == "palette.js" && store.files["tone.mjs"] != nil, "New imports not editable")
            await store.undo()
            try check(store.files["palette.js"] == nil && store.draft.revision == base?.revision &&
                      store.activeTab == file && !store.openTabs.contains("palette.js"), "Tab still refers to undone dependency")
            await store.redo()
            try check(await store.saveProject(), "Imported module not restored")
            return
        }
        if late {
            try await reload()
            await store.seek(to: 1.5)
            let fill: String = try await read("return document.querySelector('#tile').getAttribute('fill')")
            try check(fill == "lime", "Could not admit dependency during later seek")
        }
        try check(Set(store.draft.assetFiles) == ["rhythm.json"] && store.canUndo && store.files[file] == proposed,
                  "Dynamic data missed or history changed")
        await store.undo()
        try check(store.files[file] == source && store.canRedo && !store.dirty, "Dependency erased previous history")
        if !late {
            try check(store.draft.revision == base?.revision && store.draft.assetFiles.isEmpty,
                      "Undone input kept its private dependency")
        }
        await store.redo()
        try check(await store.saveProject(), "Could not publish source after dependency expansion")
        try check(try String(contentsOf: entry, encoding: .utf8) == proposed, "Wrong file bytes")
    }
}

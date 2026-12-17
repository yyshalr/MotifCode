import AppKit
import MotifCore
import WebKit

extension EditorRoundTripProbe {
    private struct TideFrame: Codable, Equatable {
        let performer, particles, light, sea: String
        let card, text, color: String?
        let starCount: Int
    }

    private func tideFrame(_ t: Double) async throws -> TideFrame {
        await store.seek(to: t)
        return try await read("""
          const byID=id=>document.getElementById(id)?.outerHTML;
          const caption=document.querySelector('#signal text,#answer text');
          return {performer:byID('lin'), particles:byID('salt'), light:byID('sun-glass'),
                  card:byID('postcard'), sea:(byID('jetty')??'')+(byID('last-ferry')??''),
                  text:caption?.textContent,color:caption?getComputedStyle(caption).fill:null,
                  starCount:document.querySelectorAll('#salt use').length};
          """)
    }

    func tideLetter(export: Bool) async throws {
        let fm = FileManager.default
        let project = URL(fileURLWithPath: "examples/tide-letter")
        // Set the project name via the real directory, as an author would.
        let directory = export ? root.appending(path: "潮汐来信") : root
        // Copy ordinary files into directories created by the same account.
        // Recursive Foundation copies under /tmp can give a file the parent
        // group's old ID before restoring the directory's group.
        try fm.createDirectory(at:directory.appending(path:"src"), withIntermediateDirectories:true)
        let scripts = try fm.contentsOfDirectory(atPath:project.appending(path:"src").path)
        for name in ["play.html"] + scripts.map({ "src/" + $0 }) {
            try fm.copyItem(at: project.appending(path: name), to: directory.appending(path: name))
        }
        store.isAudioMuted = true
        try check(await store.openProject(url: directory), "Open plain PV project")
        try await reload()
        let guards = store.placements.filter { $0.type == "guard" }
        let additional = store.placements.filter { $0.type == "implicit" }
        try check(store.entry == "src/scene.js" && store.authorCues.isEmpty && store.duration == 8 &&
                  guards.count == 8 && additional.map(\.label) == ["circle","path","fade"] &&
                  additional.allSatisfy { $0.start == 0 && $0.end == 8 && $0.reason == nil },
                  "PV entry, duration or windows \(store.entry), \(store.placements.count)")
        for (selector,placement) in zip(["circle[cx='69'][cy='59']", "path[d^='M186 59v']", "#fade"], additional) {
            let (_, layer) = try await element(selector)
            try check(store.placement(for: layer)?.id == placement.id, "Wrong live consumer for \(selector)")
        }
        if export { return try await tideOutput() }
        let initial = store.files
        let times = [3.75, 2, 4.25, 0.75, 5.25, 3.125, 6.875, 3.75]
        var original = [TideFrame]()
        var identity = ""
        for time in times {
            let state = try await tideFrame(time)
            guard let owner = store.findLayer(id: "lin", in: store.layers) else { throw Failure("No operator") }
            if identity.isEmpty { identity = owner.permanentId }
            try check(identity == owner.permanentId && state.starCount == 23, "Unstable operator or salt at \(time)")
            original.append(state)
        }
        let active = guards.filter { $0.contains(3.75) }
        try check(active.count == 7 && original.first == original.last && original[0].color == original[4].color &&
                  original[0].sea.contains("horizon-wipe") && original[0].sea.contains("jetty") &&
                  original[0].card?.contains("url(#unfold)") == true, "PV overlap, mask, or deterministic seek")
        for id in ["jetty","last-ferry","lin","postcard","sun-glass","salt","signal"] {
            guard let target = store.findLayer(id:id, in:store.layers) else { throw Failure("Layer missing: \(id)") }
            store.selectLayer(target.id,jumpToSource:false)
            try check(store.selectedLayer?.permanentId == target.permanentId, "Layer not selectable: \(id)")
        }
        guard let clip = active.first(where: { $0.label == "letter" }) else { throw Failure("Missing postcard placement") }
        let shifted = try await tideFrame(3.5)
        let move = store.placementIntent("move",[clip.id],delta:0.25)
        let option = try await store.planTimelineEdit(move)
        try check(option.ok, option.reason ?? "No plan for postcard")
        let moved = await store.editTimeline(move,reviewed:option.digest)
        try check(moved.applied, moved.reason ?? "Cannot move postcard")
        try await reload()
        try check(try await tideFrame(3.75).card == shifted.card, "Moving reset the card animation")
        let (_, line) = try await element("#signal text")
        let recolor = await store.changeProperty(layerId:line.permanentId,key:"fill",value:"#ffd395",confirmShared:false)
        try check(recolor.applied, recolor.reason ?? "Could not isolate a caption")
        try await reload()
        let result = store.files
        try check(Set(result.keys.filter { initial[$0] != result[$0] }) == ["src/scene.js"], "Changed artwork or player")
        for (t,before) in zip(times,original) {
            let after = try await tideFrame(t)
            try check(after.text == before.text && after.performer == before.performer && after.sea == before.sea &&
                      after.light == before.light && after.particles == before.particles &&
                      after.color == (t>=1.5 && t<4.8 ? "rgb(255, 211, 149)" : before.color) &&
                      (after.card != nil) == (t>=0.89 && t<6.99), "PV collateral at \(t)")
        }
        await store.undo()
        try await reload()
        try check(try await tideFrame(3.75).color == original[0].color, "Undo failed")
        await store.redo()
        try await reload()
        try check(store.files == result, "Redo lost the instance")
        try check(await store.saveProject(), "PV save")
        try check(await store.closeProject(), "PV close")
        try fm.moveItem(at:root.appending(path:".motif"), to:root.deletingLastPathComponent().appending(path:"tide-ledger"))
        try await open(.fixture)
        let reopened = try await tideFrame(3.75)
        try check(reopened.card == shifted.card && reopened.color == "rgb(255, 211, 149)" &&
                  reopened.performer == original[0].performer && store.files == result, "PV cannot replay from plain source")
        print("PV 8 guards + 3 implicit, 10 simultaneous, 23 glints, postcard +0.25s, one recolored caption, saved without metadata")
    }
}

extension EditorRoundTripProbe {
    private func tideOutput() async throws {
        let report = root.deletingLastPathComponent().appending(path:"tide-gallery")
        try FileManager.default.createDirectory(at:report, withIntermediateDirectories:false)
        let revision = store.draft.version
        let script = """
          const attr=(id,field)=>document.getElementById(id)?.getAttribute(field);
          return [attr('lin','transform'),attr('postcard','transform'),
                  document.querySelector('#salt use')?.getAttribute('transform'),
                  document.querySelector('#horizon-wipe path')?.getAttribute('d'),
                  document.querySelector('#signal text,#answer text')?.textContent]
          """
        let times = [2.0,3.75,6.25,2.0]
        var observations = [[String?]]()
        for t in times {
            await store.seek(to:t)
            observations.append(try await read(script))
        }
        try check(observations[0] == observations[3] && observations[1][3] != nil &&
                  observations[1][4] != observations[2][4],"Preview state")
        store.timelineView.query = "salt"
        store.exportWidth = 1280
        store.exportHeight = 720
        store.exportFPS = .fps24
        store.exportRangeMode = .full
        store.exportFormat = .htmlReviewSingle
        let file = report.appending(path:"Tide-Letter.html")
        _ = try await store.runExport(to:file)
        let html = try String(contentsOf:file,encoding:.utf8)
        try check(!html.contains(root.path) && !html.contains("motif.scene.three"), "Review contains editor paths")
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame:webView.frame,configuration:config)
        let window = NSWindow(contentRect:view.frame, styleMask:.borderless, backing:.buffered, defer:false)
        window.ignoresMouseEvents = true
        window.contentView = view
        defer { view.stopLoading(); window.contentView = nil }
        view.loadFileURL(file,allowingReadAccessTo:report)
        for _ in 0..<125 {
            try await Task.sleep(for:.milliseconds(60))
            if (try? await view.evaluateJavaScript("!!window.motionReview")) as? Bool == true { break }
        }
        let title = try await view.evaluateJavaScript("document.getElementById('title').textContent") as? String
        try check(title?.contains("潮汐来信") == true, "Review lost the project title")
        let reader = "await motionReview.seek(t); const doc = document.querySelector('iframe').contentDocument;" +
            "return JSON.stringify((document=>{\n"+script+"\n})(doc))"
        for (t,expected) in zip(times,observations) {
            guard let json = try await view.callAsyncJavaScript(reader,arguments:["t":t],contentWorld:.page) as? String,
                  try JSONDecoder().decode([String?].self,from:Data(json.utf8)) == expected else {
                throw Failure("Review diverged at \(t)")
            }
        }
        store.exportRangeMode = .inOut
        for (name, start, span, count) in [("half",2.0,0.5,12), ("one",2.0,1.0/24,1), ("part",2.013,0.009,1)] {
            store.inTime = start
            store.outTime = start+span
            store.exportFormat = .pngSequence
            let folder = report.appending(path:name)
            let png = try await store.runExport(to:folder)
            let frames = try FileManager.default.contentsOfDirectory(at:folder,includingPropertiesForKeys:nil)
                .filter { $0.pathExtension=="png" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
            try check(png.totalFrames == count && frames.count == count && store.draft.version == revision, "PNG \(name)")
            for (index,url) in frames.enumerated() {
                try FileManager.default.linkItem(at:url,to:report.appending(path:"\(name)-\(index).png"))
            }
            store.exportFormat = .mp4H264
            let movie = try await store.runExport(to:report.appending(path:name+".mp4"))
            try check(movie.totalFrames == count && store.exportVerification?.valid == true &&
                      store.draft.version == revision, "MP4 \(name)")
        }
        let first = try Data(contentsOf:report.appending(path:"half-0.png"))
        try check(try first == Data(contentsOf:report.appending(path:"one-0.png")) &&
                  first != Data(contentsOf:report.appending(path:"part-0.png")), "Subframe offset or PNG repeat")
        print("PV HTML, PNG and MP4 12+1+1", revision?.revision ?? "", report.path)
    }
}

import AppKit
import MotifCore
import WebKit

// Compile as WorkspaceRuntimeProbe.swift and pass the local path to gsap.min.js.
@main
enum LibraryProbe {
    @MainActor
    static func main() async throws {
        _ = NSApplication.shared
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent("motif-library-\(UUID())")
        let root = tmp.appendingPathComponent("ordinary")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmp) }
        try fm.copyItem(at: URL(fileURLWithPath: CommandLine.arguments[1]), to: root.appendingPathComponent("library.js"))
        let html = """
        <!doctype html><svg><rect id="tile" width="60" height="50"/></svg>
        <script src="./library.js"></script>
        <script>gsap.to("#tile", {duration:2, opacity:0.2, ease:"none"})</script>
        """
        try html.write(to: root.appendingPathComponent("artwork.html"), atomically: true, encoding: .utf8)
        let workspace = try ProjectWorkspace(selection: root, entry: nil)
        // First seek before even constructing a source bridge.
        try await inspect(workspace, expected: [0.4, 0.8, 0.4])
        let bridge = SourceBridgeClient(appDataURL: tmp.appendingPathComponent("journal"), version: nil) { candidate in
            try await OffscreenWKRenderer.validate(projectRoot: root, files: candidate.files, binaryAssets: [:],
                                                    entry: candidate.entry, times: [0.5, 1.5])
        }
        let opened = try await bridge.openProject(path: root.path)
        guard let p = opened.model?.properties.first(where: { $0.name == "gsap.opacity" }) else {
            throw NSError(domain: "Missing GSAP property", code: 1)
        }
        let edit = try await bridge.applyLiteral(file: p.file, start: p.start, end: p.end, replacement: "0.6", expected: p.raw)
        precondition(edit.applied)
        let draft = try await bridge.prepareSave()
        let saved = try await bridge.save(draft)
        precondition(saved.saved)
        await bridge.shutdown()
        let reopened = try ProjectWorkspace(selection: root, entry: nil)
        precondition(reopened.files[workspace.entry] == html.replacingOccurrences(of: "0.2", with: "0.6"))
        try await inspect(reopened, expected: [0.7, 0.9, 0.7])
    }

    @MainActor
    static func inspect(_ workspace: ProjectWorkspace, expected: [Double]) async throws {
        let scheme = MotifDraftSchemeHandler(), config = WKWebViewConfiguration()
        config.setURLSchemeHandler(scheme, forURLScheme: "motif")
        let request = MotifHarnessBuilder.prepareRequest(
            scheme: scheme, controller: config.userContentController, projectRoot: workspace.root,
            files: workspace.files, binaryAssets: [:], entry: workspace.entry, interactive: true, transparent: false
        )!
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 180), configuration: config)
        view.load(request)
        for _ in 0..<60 {
            try await Task.sleep(for: .milliseconds(50))
            if (try? await view.evaluateJavaScript("!!window.gsap && !!window.__motifSeek && document.readyState === 'complete'") as? Bool) == true { break }
        }
        var actual: [Double] = []
        for time in [1.5, 0.5, 1.5] {
            try await StageSeekRequests().seek(time, in: view)
            if let opacity = try await view.evaluateJavaScript(
                "Number(getComputedStyle(document.getElementById('tile')).opacity)"
            ) as? Double { actual.append(opacity) }
        }
        guard actual.count == expected.count, zip(actual, expected).allSatisfy({ abs($0 - $1) < 0.001 }) else {
            throw NSError(domain: "Wrong GSAP opacity \(String(describing: actual))", code: 2)
        }
        print("GSAP", actual)
    }
}

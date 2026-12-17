import AppKit
import Foundation
import WebKit

// Run from the repository root after swift build:
// swiftc -swift-version 6 Sources/MotifCodeApp/{ProjectWorkspace,OffscreenWKRenderer,PlacementValidation,ThreeValidation}.swift Tests/Runtime/WorkspaceRuntimeProbe.swift -I .build/debug -L .build/debug -lMotifCore -o /tmp/motif-runtime-probe
// /tmp/motif-runtime-probe
@main
enum WorkspaceRuntimeProbe {
    @MainActor
    static func main() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.appendingPathComponent("motif-runtime-\(UUID())")
        let root = scratch.appendingPathComponent("project")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: scratch) }

        let entries = [
            "page.html": """
                <!doctype html><svg xmlns="http://www.w3.org/2000/svg"><rect id="native" width="20" height="20"/></svg>
                """,
            "mixed.html": """
                <!doctype html><canvas id="native" width="8" height="8"></canvas><div id="late"></div>
                <script>
                  const canvas=document.getElementById('native'), ctx=canvas.getContext('2d')
                  const cancelled=canvas.animate([{opacity:.2},{opacity:1}],1000)
                  cancelled.cancel()
                  window.__seek=async t=>{
                    ctx.fillStyle='rgb(23,45,'+Math.floor(Math.random()*256)+')'
                    ctx.fillRect(0,0,8,8)
                    await Promise.resolve()
                    document.getElementById('late').textContent='time '+t
                  }
                </script>
                """,
            "drawing.svg": """
                <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 20 20"><rect id="native" width="20" height="20"/></svg>
                """,
            "任意 source&'.mjs": """
                const canvas = document.createElementNS('http://www.w3.org/2000/svg', 'svg');
                canvas.innerHTML = '<rect id="native" width="20" height="20"/>';
                document.body.append(canvas);
                """
        ]
        let outside = scratch.appendingPathComponent("outside.txt")
        try Data("private".utf8).write(to: outside)
        try fm.createSymbolicLink(at: root.appendingPathComponent("link.txt"), withDestinationURL: outside)
        try fm.createSymbolicLink(at: root.appendingPathComponent("linked"), withDestinationURL: scratch)
        try fm.linkItem(at: outside, to: root.appendingPathComponent("hard.txt"))
        for unsafe in ["../outside.txt", "link.txt", "linked/outside.txt", "hard.txt", ".motif/state.json"] {
            try require(ProjectWorkspace.openFile(unsafe, in: root) == nil, "Resource escaped Workspace: \(unsafe)")
        }

        for name in entries.keys.sorted() {
            let source = entries[name]!
            let file = root.appendingPathComponent(name)
            try source.write(to: file, atomically: true, encoding: .utf8)
            let workspace = try ProjectWorkspace(selection: file, entry: nil)
            try require(workspace.entry == name && workspace.files[name] == source, "Workspace didn't preserve \(name)")
            try await inspect(workspace)
            print("PASS \(name): raw source rendered, seek resolved, native DOM layer found")
        }

        do {
            try await OffscreenWKRenderer.validate(
                projectRoot: root, files: ["bad.js": """
                  export function frameSVG(t) {
                    if (t > 0) throw new Error('frame sentinel');
                    return '<svg xmlns="http://www.w3.org/2000/svg"/>';
                  }
                """], binaryAssets: [:], entry: "bad.js", times: [0.5]
            )
            throw NSError(domain: "RuntimeProbe", code: 1, userInfo: [NSLocalizedDescriptionKey: "Validation accepted broken later frame"])
        } catch let error as NSError {
            try require(error.domain == "WKErrorDomain", "Unexpected later-frame validation result: \(error)")
            print("PASS validation rejected an exception on a later frame")
        }
    }

    @MainActor
    private static func inspect(_ workspace: ProjectWorkspace) async throws {
        let scheme = MotifDraftSchemeHandler()
        let config = WKWebViewConfiguration()
        config.setURLSchemeHandler(scheme, forURLScheme: "motif")
        let request = MotifHarnessBuilder.prepareRequest(
            scheme: scheme, controller: config.userContentController, projectRoot: workspace.root,
            files: workspace.files, binaryAssets: [:], entry: workspace.entry, interactive: true, transparent: false
        )!
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 320, height: 180), configuration: config)
        webView.load(request)
        for _ in 0..<40 {
            try await Task.sleep(for: .milliseconds(100))
            let passed = try? await webView.callAsyncJavaScript("""
                if ((await window.__motifSeek?.(0))?.ok !== true) return false
                const layer=window.__motifInspectLayers?.().find(item=>item.domId==='native')
                if (!layer) return false
                const canvas=document.querySelector('canvas#native')
                if (!canvas) return true
                for (const t of [2,0.125,2]) {
                  if (!(await window.__motifSeek(t)).ok) return false
                  const pixel=canvas.getContext('2d').getImageData(2,2,1,1).data
                  if (pixel[0]!==23 || pixel[1]!==45 || pixel[3]!==255 ||
                      document.getElementById('late').textContent!=='time '+t) return false
                }
                return !canvas.getAnimations().length && !layer.bindingOrigin && !layer.runtimeAnimations?.length
            """, contentWorld: .page) as? Bool
            if passed == true { return }
        }
        try require(false, "No raw rendering, seek, or native layer for \(workspace.entry)")
    }

    private static func require(_ condition: Bool, _ description: String) throws {
        if !condition { throw NSError(domain: "RuntimeProbe", code: 1, userInfo: [NSLocalizedDescriptionKey: description]) }
    }
}

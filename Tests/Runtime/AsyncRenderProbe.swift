import AppKit
import MotifCore

// From the repository root, using the current debug MotifCore library:
// swiftc -swift-version 6 Sources/MotifCodeApp/{ProjectWorkspace,OffscreenWKRenderer,PlacementValidation,ThreeValidation}.swift Tests/Runtime/AsyncRenderProbe.swift -I .build/debug -L .build/debug -lMotifCore -o /tmp/motif-async-render
// /tmp/motif-async-render
@main
@MainActor
enum AsyncRenderProbe {
    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    static func main() async {
        NSApplication.shared.setActivationPolicy(.prohibited)
        do {
            try await run()
        } catch {
            print("Async render probe failed:", error, (error as NSError).userInfo)
            exit(1)
        }
    }

    static func run() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: "motif-async-\(UUID())")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let frames = root.appending(path: "frames")
        let asset = root.appending(path: "art.png")
        let module = """
        export async function frameSVG(x) {
          await new Promise(resolve => setTimeout(resolve, 80));
          const shape = x < 1
            ? '<rect width="64" height="64" fill="#ff0000"/>'
            : '<image width="64" height="64" href="art.png"/>';
          return '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64">'+shape+'</svg>';
        }
        """
        try module.write(to: root.appending(path: "art.mjs"), atomically: true, encoding: .utf8)
        let workspace = try ProjectWorkspace(selection: root, entry: "art.mjs")
        try writeImage([0,255,0,255], to: asset)
        let first = try await render(workspace, to: frames)
        try check(frames, expected: ["red", "green"])

        let retained = SequenceManifest.frameURL(in: frames, index: 0)
        let missing = SequenceManifest.frameURL(in: frames, index: 1)
        let stamp = Date(timeIntervalSince1970: 1_600_000_000)
        try fm.setAttributes([.modificationDate: stamp], ofItemAtPath: retained.path)
        try fm.removeItem(at: missing)
        let resumed = try await render(workspace, to: frames)
        let retainedTime = try fm.attributesOfItem(atPath: retained.path)[.modificationDate] as? Date
        guard resumed.renderHash == first.renderHash && retainedTime == stamp else {
            throw Failure("Resume replaced a verified frame")
        }
        try check(frames, expected: ["red", "green"])
        print("Resumed one missing frame without replacing frame zero")

        try writeImage([0,0,255,255], to: asset)
        let second = try await render(workspace, to: frames)
        guard first.renderHash != second.renderHash else { throw Failure("Replacement retained the render hash") }
        try check(frames, expected: ["red", "blue"])

        try fm.removeItem(at: asset)
        try await OffscreenWKRenderer.validate(projectRoot: workspace.root, files: workspace.files,
                                                binaryAssets: [:], entry: workspace.entry, times: [0])
        do {
            try await OffscreenWKRenderer.validate(projectRoot: workspace.root, files: workspace.files,
                                                    binaryAssets: [:], entry: workspace.entry, times: [0,1])
            throw Failure("Candidate accepted a missing image at t=1")
        } catch {
            let details = String(describing: (error as NSError).userInfo)
            guard details.contains("art.png") else { throw error }
            print("Missing image rejected at t=1:", details)
        }

        let html = """
        <!doctype html><style>body{margin:0}</style>
        <svg width="100vw" height="100vh"><rect width="100%" height="100%"/></svg>
        <script>
          window.__seek = async seconds => {
            await new Promise(resolve => setTimeout(resolve, 80));
            document.querySelector('rect').setAttribute('fill', seconds < 1 ? '#0000ff' : '#ff0000');
          };
        </script>
        """
        try html.write(to: root.appending(path: "art.html"), atomically: true, encoding: .utf8)
        _ = try await render(ProjectWorkspace(selection: root, entry: "art.html"), to: frames)
        try check(frames, expected: ["blue", "red"])

        let viewport = """
        <!doctype html><style>body{margin:0}</style>
        <svg width="100vw" height="100vh"><rect width="100%" height="100%"/></svg>
        <script>
          const matchesOutput = () => innerWidth === 128 && innerHeight === 128;
          const loadedAtOutputSize = matchesOutput();
          window.__seek = () => document.querySelector('rect').setAttribute(
            'fill', loadedAtOutputSize && matchesOutput() ? '#00ff00' : '#ff0000');
        </script>
        """
        try viewport.write(to: root.appending(path: "viewport.html"), atomically: true, encoding: .utf8)
        _ = try await render(ProjectWorkspace(selection: root, entry: "viewport.html"), to: frames)
        try check(frames, expected: ["green", "green"])

        // The requested viewport is larger than the offscreen host. Confirm the
        // far corner is rendered at its CSS position, not cropped or stretched.
        let large = """
        <!doctype html><style>body{margin:0;background:red}</style>
        <div style="position:absolute;left:1200px;top:640px;width:80px;height:80px"></div>
        <script>
          if (innerWidth === 1280 && innerHeight === 720)
            document.querySelector('div').style.background = 'blue';
        </script>
        """
        try large.write(to: root.appending(path: "wide.html"), atomically: true, encoding: .utf8)
        _ = try await render(ProjectWorkspace(selection: root, entry: "wide.html"), to: frames, width: 1280, height: 720)
        try check(frames, expected: ["blue", "blue"], width: 1280, height: 720, x: 1250, y: 700)
        try check(frames, expected: ["red", "red"], width: 1280, height: 720, x: 1190, y: 700)
    }

    static func render(_ workspace: ProjectWorkspace, to frames: URL, width: Int = 128, height: Int = 128) async throws -> SequenceManifest {
        let request = ExportRequest(format: .pngSequence, width: width, height: height, fps: .init(num: 1),
                                    outTime: 2, outputURL: frames)
        let result = try await OffscreenWKRenderer().renderSequence(
            projectRoot: workspace.root, files: workspace.files, entry: workspace.entry,
            request: request, framesDir: frames, onProgress: { _ in }
        )
        guard result.manifest.completedIndices == [0,1] else { throw Failure("Incomplete two-frame render") }
        return result.manifest
    }

    static func writeImage(_ rgba: [UInt8], to url: URL) throws {
        guard let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1, pixelsHigh: 1,
                                           bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                           isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 4, bitsPerPixel: 32),
              let pixels = image.bitmapData
        else { throw Failure("Cannot allocate test bitmap") }
        for i in rgba.indices { pixels[i] = rgba[i] }
        guard let png = image.representation(using: .png, properties: [:]) else { throw Failure("Cannot encode bitmap") }
        try png.write(to: url, options: .atomic)
    }

    static func check(_ frames: URL, expected: [String], width: Int = 128, height: Int = 128,
                      x: Int = 64, y: Int = 64) throws {
        for (index, name) in expected.enumerated() {
            let data = try Data(contentsOf: SequenceManifest.frameURL(in: frames, index: index))
            guard let frame = NSBitmapImageRep(data: data), frame.pixelsWide == width, frame.pixelsHigh == height,
                  frame.bitsPerSample == 8, frame.colorSpace.colorSpaceModel == .rgb, frame.samplesPerPixel >= 3 else {
                throw Failure("Unreadable frame \(index)")
            }
            var samples = Array(repeating: 0, count: frame.samplesPerPixel)
            frame.getPixel(&samples, atX: x, y: y)
            let rgb = ["red":samples[0], "green":samples[1], "blue":samples[2]]
            guard rgb.allSatisfy({ $0.key == name ? $0.value >= 250 : $0.value <= 5 }) else {
                throw Failure("Frame \(index) expected \(name), got \(rgb)")
            }
            print("Frame \(index):", name, rgb)
        }
    }
}

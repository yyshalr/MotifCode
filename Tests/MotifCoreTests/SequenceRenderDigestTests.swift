import Foundation
import Testing
@testable import MotifCore

struct SequenceRenderDigestTests {
    private func digest(_ root: URL, files: [String: String] = [:], pending: [String: Data] = [:],
                        alpha: Bool = false) async -> String {
        let frames = root.appending(path: "out")
        let request = ExportRequest(format: .pngSequence, width: 64, height: 64, fps: .fps24,
                                    outTime: 1, outputURL: frames, includeAlpha: alpha)
        return await SequenceManifest.renderDigest(projectRoot: root, files: files, binaryAssets: pending,
                                                   entry: "art.svg", request: request, framesDir: frames)
    }

    private func workspace() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root.appending(path: "out"), withIntermediateDirectories: true)
        return root
    }

    @Test func detectsSameSizeReplacementAndUsesEffectiveBytes() async throws {
        let root = try workspace()
        defer { try? FileManager.default.removeItem(at: root) }
        let image = root.appending(path: "图像.png")
        try Data([1,2]).write(to: image)
        let initial = await digest(root)
        let repeated = await digest(root)
        #expect(repeated == initial)
        try Data([3,4]).write(to: image)
        let replaced = await digest(root)
        #expect(replaced != initial)
        let overlaid = await digest(root, files: ["图像.png":"old"], pending: ["图像.png":Data([1,2])])
        #expect(overlaid == initial)
        let changed = await digest(root, pending: ["图像.png":Data([1,3])])
        #expect(changed != initial && changed != replaced)
    }

    @Test func separatesFieldsAndRenderOptions() async throws {
        let root = try workspace()
        defer { try? FileManager.default.removeItem(at: root) }
        let left = await digest(root, files: ["a":"bc"])
        let right = await digest(root, files: ["ab":"c"])
        let alpha = await digest(root, files: ["a":"bc"], alpha: true)
        #expect(left != right && left != alpha)
    }

    @Test func ignoresMetadataSymlinksAndOnlyTheActualSequenceOutputs() async throws {
        let root = try workspace()
        defer { try? FileManager.default.removeItem(at: root) }
        let initial = await digest(root)
        let hidden = root.appending(path: ".motif")
        try FileManager.default.createDirectory(at: hidden, withIntermediateDirectories: true)
        try Data([1]).write(to: hidden.appending(path: "state"))
        try FileManager.default.createSymbolicLink(at: root.appending(path: "alias"), withDestinationURL: hidden)
        try Data([2]).write(to: root.appending(path: "out/frame_000000.png"))
        try Data([3]).write(to: root.appending(path: "out/manifest.json"))
        let same = await digest(root)
        #expect(same == initial)
        try Data([4]).write(to: root.appending(path: "frame_000000.png"))
        let changed = await digest(root)
        #expect(changed != initial)
    }

    @Test func incompleteScansNeverResume() async throws {
        let root = try workspace()
        defer { try? FileManager.default.removeItem(at: root) }
        let missing = root.appending(path: "missing")
        let first = await digest(missing)
        let next = await digest(missing)
        #expect(first != next)
        let huge = root.appending(path: "large.bin")
        try Data().write(to: huge)
        let file = try FileHandle(forWritingTo: huge)
        try file.truncate(atOffset: 1 << 30)
        try file.close()
        let oversized = await digest(root)
        let retry = await digest(root)
        #expect(oversized != retry)
    }
}

import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import Synchronization
import Testing
@testable import MotifCore

struct FFmpegExportTests {
    @Test func preflightUsesBundledEncodersAndRejectsOversizedH264() throws {
        let directory = try makeExportDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let locator = FFmpegLocator(repositoryURL: exportRepository, resourceURL: nil)
        let engine = FFmpegExportEngine(locator: locator)
        let output = directory.appending(path: "8K.mp4")

        let h264 = engine.preflight(request: exportRequest(.mp4H264, output, width: 7680, height: 4320))
        #expect(!h264.ok)
        #expect(h264.issues.contains { $0.code == "ENCODER_SIZE_LIMIT" && $0.blocking })
        #expect(h264.ffmpegPath == bundledExportTool("ffmpeg"))
        #expect(h264.ffprobePath == bundledExportTool("ffprobe"))
        #expect(h264.totalFrames == 12)

        let h265 = engine.preflight(request: exportRequest(.mp4H265, output, width: 7680, height: 4320))
        #expect(h265.ok)
        let proRes = engine.preflight(request: exportRequest(
            .movProRes4444, directory.appending(path: "8K.mov"), width: 7680, height: 4320, alpha: true
        ))
        #expect(proRes.ok)
        #expect(engine.preflight(request: exportRequest(.mp4H265, output, alpha: true)).issues.contains {
            $0.code == "ALPHA_UNSUPPORTED"
        })
    }

    @Test func preflightHandlesMissingToolsRangeAndExistingOutput() throws {
        let directory = try makeExportDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = FFmpegExportEngine(locator: FFmpegLocator(repositoryURL: directory, resourceURL: nil))
        let output = directory.appending(path: "clip.mp4")
        let request = exportRequest(.mp4H264, output)
        #expect(engine.preflight(request: request).issues.contains { $0.code == "FFMPEG_UNAVAILABLE" })
        #expect(engine.preflight(request: exportRequest(.pngSequence, directory.appending(path: "frames"), alpha: true)).ok)
        let html = directory.appending(path: "review.html")
        #expect(engine.preflight(request: exportRequest(.htmlReviewSingle, html)).ok)
        #expect(engine.preflight(request: exportRequest(.htmlReviewSingle, html, inTime: 1, outTime: 0)).issues.contains {
            $0.code == "INVALID_RANGE"
        })
        try Data("existing".utf8).write(to: html)
        #expect(engine.preflight(request: exportRequest(.htmlReviewSingle, html)).issues.contains { $0.code == "OUTPUT_EXISTS" })
        #expect(engine.preflight(request: exportRequest(.htmlReviewSingle, html, overwrite: true)).ok)

        let bundled = FFmpegLocator(repositoryURL: exportRepository, resourceURL: nil)
        let invalid = directory.appending(path: "missing-ffmpeg").path(percentEncoded: false)
        #expect(bundled.resolve(customFFmpegPath: invalid).ffmpegPath == nil)
        #expect(bundled.resolve(customFFmpegPath: "  ").ffmpegPath == bundledExportTool("ffmpeg"))
    }

    @Test func directoriesCannotBeReplacedByPassingOverwrite() throws {
        let directory = try makeExportDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let engine = FFmpegExportEngine()
        let other = directory.appending(path: "frame_000000.png")
        try Data("user file".utf8).write(to: other)
        let png = exportRequest(.pngSequence, directory, overwrite: true)
        #expect(!engine.preflight(request: png).ok)
        #expect(!engine.preflight(request: exportRequest(.htmlReviewDir, directory, overwrite: true)).ok)
        try FileManager.default.removeItem(at: other)
        #expect(engine.preflight(request: png).ok)
        try SequenceManifest(renderHash: "prior", width: 64, height: 64, fpsNum: 24, fpsDen: 1,
                             inTime: 0, outTime: 0.5, totalFrames: 12).save(to: directory)
        #expect(engine.preflight(request: png).ok)
        try FileManager.default.createSymbolicLink(at: other, withDestinationURL: directory.appending(path: "manifest.json"))
        #expect(!engine.preflight(request: png).ok)
    }

    @Test func manifestResumesValidFramesOnlyAndInvalidatesHashAndSettings() throws {
        let directory = try makeExportDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let expected = SequenceManifest(
            renderHash: "first", width: 64, height: 64, fpsNum: 24, fpsDen: 1, inTime: 0, outTime: 0.5,
            totalFrames: 12
        )
        #expect(try SequenceManifest.load(from: directory) == nil)
        let png = try AlphaUnpremultiplier.pngData(from: makeExportImage(width: 64, height: 64))
        try png.write(to: SequenceManifest.frameURL(in: directory, index: 0))
        try png.write(to: SequenceManifest.frameURL(in: directory, index: 3))
        try Data(png.prefix(64)).write(to: SequenceManifest.frameURL(in: directory, index: 2))
        var saved = expected
        saved.completedIndices = [3, 2, 1, 0, 0, 42, -1]
        try saved.save(to: directory)

        #expect(try SequenceManifest.load(from: directory)?.completedIndices == [0, 1, 2, 3])
        #expect(try expected.resuming(in: directory).completedIndices == [0, 3])
        let newSource = SequenceManifest(
            renderHash: "second", width: 64, height: 64, fpsNum: 24, fpsDen: 1, inTime: 0, outTime: 0.5,
            totalFrames: 12
        )
        #expect(try newSource.resuming(in: directory).completedIndices.isEmpty)
        let newSettings = SequenceManifest(
            renderHash: "first", width: 128, height: 64, fpsNum: 24, fpsDen: 1, inTime: 0, outTime: 0.5,
            totalFrames: 12
        )
        #expect(try newSettings.resuming(in: directory).completedIndices.isEmpty)
        try Data("{".utf8).write(to: directory.appending(path: "manifest.json"), options: .atomic)
        #expect(try expected.resuming(in: directory).completedIndices.isEmpty)
    }

    @Test func acceleratesStraightAlphaWithoutDarkeningSemitransparentPixels() throws {
        let png = try AlphaUnpremultiplier.pngData(from: makeExportImage(width: 2, height: 1))
        let source = try #require(CGImageSourceCreateWithData(png as CFData, nil))
        let decoded = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let colorSpace = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let info = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        var bytes = [UInt8](repeating: 0, count: 8)
        try bytes.withUnsafeMutableBytes { buffer in
            let context = try #require(CGContext(
                data: buffer.baseAddress, width: 2, height: 1, bitsPerComponent: 8, bytesPerRow: 8,
                space: colorSpace, bitmapInfo: info.rawValue
            ))
            context.draw(decoded, in: CGRect(x: 0, y: 0, width: 2, height: 1))
        }
        #expect(Array(bytes[0..<4]) == [0, 0, 0, 0])
        #expect(bytes[7] == 128)
        #expect(abs(Int(bytes[4]) - 96) <= 1)
        #expect(abs(Int(bytes[5]) - 32) <= 1)
        #expect(abs(Int(bytes[6]) - 16) <= 1)
    }

    @Test func realBundledEncodingAndOutputVerification() async throws {
        let directory = try makeExportDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let frames = directory.appending(path: "frames 100%")
        try FileManager.default.createDirectory(at: frames, withIntermediateDirectories: true)
        for index in 0..<12 {
            let image = try makeExportImage(width: 64, height: 64, red: UInt8(80 + index))
            let png = try AlphaUnpremultiplier.pngData(from: image)
            try png.write(to: SequenceManifest.frameURL(in: frames, index: index))
        }
        let manifest = SequenceManifest(
            renderHash: "synthetic-64x64", width: 64, height: 64, fpsNum: 24, fpsDen: 1, inTime: 0, outTime: 0.5,
            totalFrames: 12, completedIndices: Array(0..<12)
        )
        try manifest.save(to: frames)
        let audioURL = directory.appending(path: "tone.wav")
        try writeExportTone(to: audioURL)
        let events = Mutex<[ExportProgress]>([])
        let engine = FFmpegExportEngine(locator: FFmpegLocator(repositoryURL: exportRepository, resourceURL: nil))
        let mp4 = directory.appending(path: "H.264.mp4")
        let mp4Request = exportRequest(.mp4H264, mp4, audioURL: audioURL, audioOffset: -0.125)
        let mp4Output = try await engine.encodeSequence(framesDir: frames, request: mp4Request) { event in
            events.withLock { $0.append(event) }
        }
        let mp4Probe = try await engine.probeOutput(url: mp4Output.url, customFFprobePath: bundledExportTool("ffprobe"))
        #expect(mp4Output.verification == mp4Probe)
        #expect(mp4Output.url == mp4.standardizedFileURL)
        #expect(mp4Probe.valid)
        #expect(mp4Probe.codecName == "h264")
        #expect(mp4Probe.codecTag == "avc1")
        #expect(mp4Probe.width == 64 && mp4Probe.height == 64)
        #expect(mp4Probe.frameRate == "24/1")
        #expect(abs((mp4Probe.duration ?? 0) - 0.5) < 0.002)
        #expect(!mp4Probe.hasAlpha)
        #expect(mp4Probe.hasAudio && mp4Probe.audioCodec == "aac")
        #expect(mp4Probe.fileSizeBytes > 0)

        let mov = directory.appending(path: "ProRes 4444.mov")
        let movRequest = exportRequest(.movProRes4444, mov, alpha: true, audioURL: audioURL, audioOffset: 0.125)
        let movOutput = try await engine.encodeSequence(framesDir: frames, request: movRequest)
        let movProbe = try await engine.probeOutput(url: movOutput.url)
        #expect(movOutput.verification == movProbe)
        #expect(movOutput.url == mov.standardizedFileURL)
        #expect(movProbe.valid)
        #expect(movProbe.codecName == "prores")
        #expect(movProbe.codecTag == "ap4h")
        #expect(movProbe.width == 64 && movProbe.height == 64)
        #expect(movProbe.frameRate == "24/1")
        #expect(abs((movProbe.duration ?? 0) - 0.5) < 0.002)
        #expect(movProbe.hasAlpha)
        #expect(movProbe.hasAudio && movProbe.audioCodec == "pcm_s24le")

        let progress = events.withLock { $0 }
        #expect(progress.contains { $0.phase == "encoding" && $0.completedFrames == 12 })
        #expect(progress.last?.completedFrames == 12 && progress.last?.fraction == 1)
        #expect(progress.allSatisfy { $0.totalFrames == 12 && (0...1).contains($0.fraction) })

        try FileManager.default.removeItem(at: SequenceManifest.frameURL(in: frames, index: 6))
        let before = try Data(contentsOf: mp4)
        let overwrite = exportRequest(.mp4H264, mp4, overwrite: true)
        await #expect(throws: FFmpegExportError.self) {
            try await engine.encodeSequence(framesDir: frames, request: overwrite)
        }
        #expect(try Data(contentsOf: mp4) == before)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))
        #expect(leftovers.allSatisfy { !$0.hasPrefix(".motif-") })
    }
}

private let exportRepository = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

private func bundledExportTool(_ binary: String) -> String {
    exportRepository.appending(path: "dist/ffmpeg/bin").appending(path: binary).path(percentEncoded: false)
}

private func exportRequest(
    _ format: ExportFormat, _ output: URL, width: Int = 64, height: Int = 64,
    alpha: Bool = false, inTime: Double = 0, outTime: Double = 0.5,
    audioURL: URL? = nil, audioOffset: Double = 0, overwrite: Bool = false
) -> ExportRequest {
    ExportRequest(
        format: format, width: width, height: height, fps: .fps24, rangeMode: .inOut, inTime: inTime, outTime: outTime,
        outputURL: output, includeAlpha: alpha, concurrency: 1, keepFrames: true, existingFramesDir: nil,
        audioURL: audioURL, audioOffsetSeconds: audioOffset, overwrite: overwrite, customFFmpegPath: nil
    )
}

private func makeExportDirectory() throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appending(path: "MotifExportTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory
}

private func makeExportImage(width: Int, height: Int, red: UInt8 = 96) throws -> CGImage {
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    for pixel in 1..<(width * height) {
        let index = pixel * 4
        bytes[index] = red
        bytes[index + 1] = 32
        bytes[index + 2] = 16
        bytes[index + 3] = 128
    }
    let provider = try #require(CGDataProvider(data: Data(bytes) as CFData))
    let colorSpace = try #require(CGColorSpace(name: CGColorSpace.sRGB))
    return try #require(CGImage(
        width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
        space: colorSpace, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
        provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
    ))
}

private func writeExportTone(to url: URL) throws {
    let sampleRate = 48_000.0
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1))
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(sampleRate)))
    let samples = try #require(buffer.floatChannelData?[0])
    buffer.frameLength = buffer.frameCapacity
    for index in 0..<Int(buffer.frameLength) {
        samples[index] = Float(sin(Double(index) * 2 * .pi * 440 / sampleRate) * 0.25)
    }
    let file = try AVAudioFile(forWriting: url, settings: format.settings)
    try file.write(from: buffer)
}

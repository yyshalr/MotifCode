import Accelerate
import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers

public struct FFmpegLocator: Sendable {
    private let repositoryURL: URL?
    private let resourceURL: URL?

    public init(repositoryURL: URL? = nil, resourceURL: URL? = Bundle.main.resourceURL) {
        self.repositoryURL = repositoryURL
        self.resourceURL = resourceURL
    }

    public func resolve(customFFmpegPath: String? = nil) -> (ffmpegPath: String?, ffprobePath: String?) {
        if let path = customFFmpegPath?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty {
            let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
            return (Self.executablePath(url), Self.executablePath(url.deletingLastPathComponent().appending(path: "ffprobe")))
        }

        var candidates = [resourceURL?.appending(path: "ffmpeg/bin")]
        if let repositoryURL {
            candidates.append(repositoryURL.appending(path: "dist/ffmpeg/bin"))
        } else {
            candidates.append(Self.repositoryBin(startingAt: URL(fileURLWithPath: FileManager.default.currentDirectoryPath)))
            candidates.append(Self.repositoryBin(startingAt: URL(fileURLWithPath: #filePath).deletingLastPathComponent()))
        }
        for directory in candidates.compactMap({ $0 }) {
            let ffmpeg = Self.executablePath(directory.appending(path: "ffmpeg"))
            let ffprobe = Self.executablePath(directory.appending(path: "ffprobe"))
            if ffmpeg != nil { return (ffmpeg, ffprobe) }
        }
        return (nil, nil)
    }

    fileprivate static func executablePath(_ url: URL) -> String? {
        let resolved = url.resolvingSymlinksInPath()
        let path = url.path(percentEncoded: false)
        guard !path.contains("\0"),
              (try? resolved.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              FileManager.default.isExecutableFile(atPath: path) else { return nil }
        return path
    }

    private static func repositoryBin(startingAt start: URL) -> URL? {
        var directory = start.standardizedFileURL
        while true {
            let candidate = directory.appending(path: "dist/ffmpeg/bin")
            if executablePath(candidate.appending(path: "ffmpeg")) != nil { return candidate }
            let parent = directory.deletingLastPathComponent()
            if parent.path(percentEncoded: false) == directory.path(percentEncoded: false) { return nil }
            directory = parent
        }
    }
}

public struct SequenceManifest: Sendable, Codable, Equatable {
    public let renderHash: String
    public let width: Int
    public let height: Int
    public let fpsNum: Int
    public let fpsDen: Int
    public let inTime: Double
    public let outTime: Double
    public let totalFrames: Int
    public var completedIndices: [Int]

    public init(
        renderHash: String, width: Int, height: Int, fpsNum: Int, fpsDen: Int,
        inTime: Double, outTime: Double, totalFrames: Int, completedIndices: [Int] = []
    ) {
        self.renderHash = renderHash
        self.width = width
        self.height = height
        self.fpsNum = fpsNum
        self.fpsDen = fpsDen
        self.inTime = inTime
        self.outTime = outTime
        self.totalFrames = totalFrames
        self.completedIndices = completedIndices
    }

    /// Fingerprint the bytes served by the stage. A partial scan must never match a saved sequence.
    @concurrent public static func renderDigest(
        projectRoot: URL, files: [String: String], binaryAssets: [String: Data],
        entry: String, request: ExportRequest, framesDir: URL, resourceStamps: [String: String]? = nil
    ) async -> String {
        // Foundation can shorten /private/var back to /var, a symlink rejected by O_NOFOLLOW_ANY.
        // Resolve the two trusted directories once; never resolve an individual asset through a link.
        func canonicalDirectory(_ url: URL) -> URL? {
            guard let path = realpath(url.path, nil) else { return nil }
            defer { free(path) }
            return URL(fileURLWithPath: String(cString: path), isDirectory: true)
        }
        guard let root = canonicalDirectory(projectRoot), let output = canonicalDirectory(framesDir) else {
            return UUID().uuidString
        }
        var hash = SHA256()
        // Fixed-width fields prevent ambiguity between a path and the bytes that follow it.
        func field(_ text: String) {
            hash.update(data: Data(SHA256.hash(data: Data(text.utf8))))
        }
        field("motif-sequence-v3-css-viewport")
        field(entry)
        field("\(request.width)x\(request.height)|\(request.fps.num)/\(request.fps.den)|\(request.inTime)-\(request.outTime)|\(request.includeAlpha)")

        // Include every readable path, not just declared references: JS may compute file names.
        // Bound scan cost for workspaces containing large unrelated media or dependency trees.
        var remaining = 512 * 1024 * 1024
        var entries = 50_000
        var paths = Set<String>()
        func isInput(_ path: String) -> Bool {
            guard !path.contains("\\"), !path.split(separator: "/").contains(where: {
                $0.hasPrefix(".") || $0 == "__MACOSX"
            }) else { return false }
            if path.hasSuffix(".png") || path.hasSuffix("manifest.json") {
                let url = root.appending(path: path)
                let name = url.lastPathComponent
                if url.deletingLastPathComponent().path == output.path,
                   name == "manifest.json" || name.wholeMatch(of: #/frame_[0-9]{6,}\.png/#) != nil { return false }
            }
            return true
        }
        func collect(_ directory: URL, prefix: String) throws {
            let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey, .fileSizeKey]
            let children = try FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: Array(keys)
            )
            for child in children {
                try Task.checkCancellation()
                let path = prefix + child.lastPathComponent
                guard isInput(path) else { continue }
                entries -= 1
                guard entries >= 0 else { throw CocoaError(.fileReadTooLarge) }
                let info = try child.resourceValues(forKeys: keys)
                if info.isSymbolicLink == true { continue }
                if info.isDirectory == true {
                    try collect(child, prefix: path + "/")
                } else if info.isRegularFile == true, !paths.contains(path) {
                    guard let size = info.fileSize, size >= 0, size <= remaining else { throw CocoaError(.fileReadTooLarge) }
                    remaining -= size
                    paths.insert(path)
                }
            }
        }
        do {
            guard !files.keys.contains(where: { $0.hasPrefix("/") }),
                  !binaryAssets.keys.contains(where: { $0.hasPrefix("/") }) else { throw CocoaError(.fileReadInvalidFileName) }
            paths.formUnion(files.keys.filter(isInput))
            paths.formUnion(binaryAssets.keys.filter(isInput))
            if let resourceStamps {
                // A transaction already supplied the complete resource set, including
                // streamed media. Never enumerate unrelated files for this render.
                paths.formUnion(resourceStamps.keys.filter(isInput))
            } else {
                try collect(root, prefix: "")
            }
            for path in paths.sorted() {
                try Task.checkCancellation()
                field(path)
                if let bytes = binaryAssets[path] {
                    hash.update(data: Data(SHA256.hash(data: bytes)))
                } else if let text = files[path] {
                    field(text)
                } else if let stamp = resourceStamps?[path] {
                    field(stamp)
                } else {
                    hash.update(data: try diskDigest(root.appending(path: path)))
                }
            }
        } catch {
            field(UUID().uuidString)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func diskDigest(_ url: URL) throws -> Data {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw CocoaError(.fileReadUnknown) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var before = stat()
        guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFREG, before.st_nlink == 1,
              before.st_size <= 512 * 1024 * 1024 else { throw CocoaError(.fileReadUnknown) }
        var digest = SHA256()
        var left = before.st_size
        while left > 0 {
            try Task.checkCancellation()
            guard let chunk = try handle.read(upToCount: Int(min(left, 1024 * 1024))), !chunk.isEmpty else {
                throw CocoaError(.fileReadUnknown)
            }
            digest.update(data: chunk)
            left -= Int64(chunk.count)
        }
        var after = stat()
        guard fstat(fd, &after) == 0, before.st_size == after.st_size,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
              before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec else { throw CocoaError(.fileReadUnknown) }
        return Data(digest.finalize())
    }

    public static func frameURL(in directory: URL, index: Int) -> URL {
        directory.appending(path: String(format: "frame_%06lld.png", Int64(index)))
    }

    public static func load(from framesDir: URL) throws -> Self? {
        do {
            let data = try Data(contentsOf: framesDir.appending(path: "manifest.json"))
            return try JSONDecoder().decode(Self.self, from: data)
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        } catch is DecodingError {
            return nil
        }
    }

    // Replacement approval for a PNG sequence covers only an empty folder or
    // an existing sequence. Do not adopt an arbitrary folder as a render job.
    static func acceptsOutput(_ directory: URL) -> Bool {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        do {
            let children = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))
            guard !children.isEmpty else { return true }
            for child in children {
                let metadata = try child.resourceValues(forKeys: keys)
                guard metadata.isRegularFile == true, metadata.isSymbolicLink != true,
                      child.lastPathComponent == "manifest.json" || child.lastPathComponent.wholeMatch(of: #/frame_[0-9]{6,}\.png/#) != nil
                else { return false }
            }
            guard let previous = try load(from: directory) else { return false }
            return children.allSatisfy { child in
                if child.lastPathComponent == "manifest.json" { return true }
                guard let index = Int(child.deletingPathExtension().lastPathComponent.dropFirst(6)) else { return false }
                return index < previous.totalFrames && frameURL(in: directory, index: index).lastPathComponent == child.lastPathComponent
            }
        } catch { return false }
    }

    public func save(to framesDir: URL) throws {
        try FileManager.default.createDirectory(at: framesDir, withIntermediateDirectories: true)
        var manifest = self
        manifest.completedIndices = validIndices
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(manifest).write(to: framesDir.appending(path: "manifest.json"), options: .atomic)
    }

    public func resuming(in framesDir: URL) throws -> Self {
        var result = self
        result.completedIndices = []
        if let saved = try Self.load(from: framesDir), matches(saved) {
            result.completedIndices = saved.validIndices.filter {
                Self.isPNG(Self.frameURL(in: framesDir, index: $0), width: width, height: height)
            }
        }
        return result
    }

    private var validIndices: [Int] {
        Set(completedIndices.filter { $0 >= 0 && $0 < totalFrames }).sorted()
    }

    private func matches(_ other: Self) -> Bool {
        renderHash == other.renderHash && width == other.width && height == other.height
            && fpsNum == other.fpsNum && fpsDen == other.fpsDen && inTime == other.inTime
            && outTime == other.outTime && totalFrames == other.totalFrames
    }

    fileprivate static func isPNG(_ url: URL, width: Int, height: Int, alpha: Bool = false) -> Bool {
        guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              let image = CGImageSourceCreateWithURL(url as CFURL, nil),
              CGImageSourceGetType(image) as String? == UTType.png.identifier,
              CGImageSourceGetStatusAtIndex(image, 0) == .statusComplete,
              let properties = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any],
              properties[kCGImagePropertyPixelWidth] as? Int == width,
              properties[kCGImagePropertyPixelHeight] as? Int == height else { return false }
        return !alpha || properties[kCGImagePropertyHasAlpha] as? Bool == true
    }
}

public enum AlphaUnpremultiplier {
    public static func pngData(from image: CGImage) throws -> Data {
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              var format = vImage_CGImageFormat(
            bitsPerComponent: 8, bitsPerPixel: 32, colorSpace: colorSpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            renderingIntent: .defaultIntent
        ) else { throw FFmpegExportError("ALPHA_CONVERSION_FAILED", "Could not create an RGBA format.") }
        var buffer = vImage_Buffer()
        let flags = vImage_Flags(kvImageNoFlags)
        let status = vImageBuffer_InitWithCGImage(&buffer, &format, nil, image, flags)
        guard status == kvImageNoError else {
            throw FFmpegExportError("ALPHA_CONVERSION_FAILED", "vImage could not read the image (\(status)).")
        }
        defer { free(buffer.data) }
        var source = buffer
        let conversion = vImageUnpremultiplyData_RGBA8888(&source, &buffer, flags)
        guard conversion == kvImageNoError else {
            throw FFmpegExportError("ALPHA_CONVERSION_FAILED", "vImage could not unpremultiply the image (\(conversion)).")
        }

        format.bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue)
        guard let straightImage = vImageCreateCGImageFromBuffer(
            &buffer, &format, nil, nil, vImage_Flags(kvImageNoAllocate), nil
        )?.takeRetainedValue() else {
            throw FFmpegExportError("ALPHA_CONVERSION_FAILED", "Could not create the straight-alpha image.")
        }
        buffer.data = nil
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw FFmpegExportError("PNG_ENCODING_FAILED", "Could not create a PNG destination.")
        }
        CGImageDestinationAddImage(destination, straightImage, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw FFmpegExportError("PNG_ENCODING_FAILED", "ImageIO could not finish encoding the PNG.")
        }
        return data as Data
    }
}

public struct FFmpegExportError: Error, LocalizedError, Sendable, Codable, Equatable {
    public let code: String
    public let message: String
    public var errorDescription: String? { message }

    public init(_ code: String, _ message: String) {
        self.code = code
        self.message = message
    }
}

public struct FFmpegExportEngine: Sendable {
    private let locator: FFmpegLocator

    public init(locator: FFmpegLocator = FFmpegLocator()) {
        self.locator = locator
    }

    public func preflight(request: ExportRequest) -> ExportPreflightReport {
        prepare(request).report
    }

    public func encodeSequence(
        framesDir: URL, request: ExportRequest, onProgress: (@Sendable (ExportProgress) -> Void)? = nil
    ) async throws -> (url: URL, verification: FFprobeVerification) {
        try await runOffMain {
            try encode(framesDir: framesDir, request: request, onProgress: onProgress)
        }
    }

    public func probeOutput(url: URL, customFFprobePath: String? = nil) async throws -> FFprobeVerification {
        try await runOffMain {
            let custom = customFFprobePath?.trimmingCharacters(in: .whitespacesAndNewlines)
            let path: String?
            if let custom, !custom.isEmpty {
                path = FFmpegLocator.executablePath(URL(fileURLWithPath: (custom as NSString).expandingTildeInPath))
            } else {
                path = locator.resolve().ffprobePath
            }
            guard let path else { throw FFmpegExportError("FFPROBE_UNAVAILABLE", "No executable FFprobe was found.") }
            return try readProbe(path, url: url).verification(url: url)
        }
    }

    private func prepare(_ request: ExportRequest) -> (report: ExportPreflightReport, encoders: Set<String>) {
        let paths = locator.resolve(customFFmpegPath: request.customFFmpegPath)
        var issues: [ExportPreflightIssue] = []
        func block(_ code: String, _ message: String) {
            issues.append(ExportPreflightIssue(code: code, message: message, blocking: true))
        }

        let duration = request.outTime - request.inTime
        let rangeValid = request.inTime.isFinite && request.inTime >= 0 && duration.isFinite && duration > 0
        let rateValid = request.fps.num > 0 && request.fps.den > 0 && request.fps.value <= 240
        var total = 0
        if !rangeValid { block("INVALID_RANGE", "The out point must be after a nonnegative in point.") }
        if !rateValid { block("INVALID_FPS", "Frame rate must be positive and at most 240 frames per second.") }
        if rangeValid && rateValid {
            if duration * request.fps.value < Double(Int.max).nextDown {
                total = request.fps.frameCount(inTime: request.inTime, outTime: request.outTime)
            }
            if total <= 0 { block("INVALID_RANGE", "The range does not yield a supported frame count.") }
        }

        let dimensionsValid = ExportRequest.dimensionRange.contains(request.width) && ExportRequest.dimensionRange.contains(request.height)
        if !dimensionsValid {
            block("INVALID_DIMENSIONS", "Width and height must be between 16 and 16384 pixels.")
        }
        if request.includeAlpha && !request.format.supportsAlpha {
            block("ALPHA_UNSUPPORTED", "\(request.format.displayName) does not support alpha.")
        }

        var encoders = Set<String>()
        if let preset = VideoPreset(request.format) {
            if preset.container == "mp4" && (request.width % 2 != 0 || request.height % 2 != 0) {
                block("INVALID_DIMENSIONS", "MP4 with YUV 4:2:0 requires even width and height.")
            }
            if let path = paths.ffmpegPath {
                do {
                    let listing = try runTool(path, ["-hide_banner", "-encoders"])
                    encoders = Set(String(decoding: listing, as: UTF8.self).split(separator: "\n").compactMap {
                        let columns = $0.split(whereSeparator: \.isWhitespace)
                        guard columns.count > 2, columns[0].count == 6 else { return nil }
                        return String(columns[1])
                    })
                    if dimensionsValid && preset.encoder(width: request.width, height: request.height, available: encoders) == nil {
                        if !preset.fitsHardware(width: request.width, height: request.height) {
                            block("ENCODER_SIZE_LIMIT", "\(request.format.displayName) exceeds the hardware encoder's size limit.")
                        } else {
                            block("ENCODER_UNAVAILABLE", "FFmpeg has no encoder for \(request.format.displayName).")
                        }
                    }
                } catch {
                    block("FFMPEG_UNAVAILABLE", "Could not inspect FFmpeg: \(error.localizedDescription)")
                }
                if paths.ffprobePath == nil { block("FFPROBE_UNAVAILABLE", "Video verification requires FFprobe.") }
            } else {
                block("FFMPEG_UNAVAILABLE", "No executable FFmpeg was found.")
            }
            if request.audioURL != nil && !request.audioOffsetSeconds.isFinite {
                block("INVALID_AUDIO_OFFSET", "Audio offset must be finite.")
            }
        }

        if !request.outputURL.isFileURL || request.outputURL.path(percentEncoded: false).contains("\0") {
            block("INVALID_OUTPUT", "The output must be a local file URL.")
        } else {
            let existing = try? request.outputURL.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey])
            if existing?.isSymbolicLink == true {
                block("INVALID_OUTPUT", "The output target is a symbolic link.")
            } else if let existing {
                let expectsDirectory = request.format == .pngSequence || request.format == .htmlReviewDir
                if expectsDirectory ? existing.isDirectory != true : existing.isRegularFile != true {
                    block("INVALID_OUTPUT", "The existing output target has the wrong type.")
                } else if !request.overwrite || request.format == .htmlReviewDir ||
                          request.format == .pngSequence && !SequenceManifest.acceptsOutput(request.outputURL) {
                    block("OUTPUT_EXISTS", "The output target already exists.")
                }
            }
        }

        let report = ExportPreflightReport(
            ok: issues.isEmpty, ffmpegPath: paths.ffmpegPath, ffprobePath: paths.ffprobePath,
            totalFrames: total, estimatedDuration: total > 0 ? Double(total) / request.fps.value : 0, issues: issues
        )
        return (report, encoders)
    }

    private func encode(
        framesDir: URL, request: ExportRequest, onProgress: (@Sendable (ExportProgress) -> Void)?
    ) throws -> (url: URL, verification: FFprobeVerification) {
        let (report, encoders) = prepare(request)
        try Task.checkCancellation()
        if let issue = report.issues.first(where: \.blocking) {
            throw FFmpegExportError(issue.code, issue.message)
        }
        guard let preset = VideoPreset(request.format),
              let ffmpeg = report.ffmpegPath, let ffprobe = report.ffprobePath,
              let videoEncoder = preset.encoder(width: request.width, height: request.height, available: encoders) else {
            throw FFmpegExportError("INVALID_FORMAT", "Sequence encoding requires a supported video format.")
        }
        let total = report.totalFrames
        let manifestURL = framesDir.appending(path: "manifest.json")
        if FileManager.default.fileExists(atPath: manifestURL.path(percentEncoded: false)) {
            guard let manifest = try SequenceManifest.load(from: framesDir),
                  manifest.width == request.width, manifest.height == request.height,
                  manifest.fpsNum == request.fps.num, manifest.fpsDen == request.fps.den,
                  manifest.inTime == request.inTime, manifest.outTime == request.outTime,
                  manifest.totalFrames == total,
                  Set(manifest.completedIndices.filter { $0 >= 0 && $0 < total }).count == total else {
                throw FFmpegExportError("INVALID_SEQUENCE", "The sequence manifest is incomplete or does not match the request.")
            }
        }
        for index in 0..<total {
            try Task.checkCancellation()
            let frameURL = SequenceManifest.frameURL(in: framesDir, index: index)
            guard SequenceManifest.isPNG(frameURL, width: request.width, height: request.height, alpha: request.includeAlpha) else {
                throw FFmpegExportError("INVALID_SEQUENCE", "Frame \(index) is missing or has the wrong image properties.")
            }
        }

        let output = request.outputURL.standardizedFileURL
        let directory = output.deletingLastPathComponent()
        let temporary = directory.appending(path: ".motif-\(UUID().uuidString).\(preset.container)")
        let outputPath = output.path(percentEncoded: false)
        let temporaryPath = temporary.path(percentEncoded: false)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporary) }

        let duration = report.estimatedDuration
        let rate = "\(request.fps.num)/\(request.fps.den)"
        let pattern = framesDir.standardizedFileURL.path(percentEncoded: false)
            .replacingOccurrences(of: "%", with: "%%") + "/frame_%06d.png"
        var args = [
            "-hide_banner", "-loglevel", "error", "-nostdin", "-n", "-xerror", "-nostats", "-progress", "pipe:1",
            "-protocol_whitelist", "file", "-framerate", rate, "-pattern_type", "sequence", "-start_number", "0",
            "-start_number_range", "1", "-t", timestamp(duration), "-colorspace", "rgb", "-color_primaries", "bt709",
            "-color_trc", "iec61966-2-1", "-i", pattern,
        ]

        let audio = try soundtrack(request, duration: duration, ffprobe: ffprobe)
        if let audio { args += ["-protocol_whitelist", "file", "-i", audio.url.path(percentEncoded: false)] }
        args += ["-map", "0:v:0", "-c:v", videoEncoder]
        args += preset.videoArguments(encoder: videoEncoder, alpha: request.includeAlpha)
        var audioEncoderIndex: Int?
        if let audio {
            args += ["-map", "1:a:0", "-af", audio.filter, "-c:a"]
            audioEncoderIndex = args.count
            let encoder = preset.container == "mp4" ? (encoders.contains("aac_at") ? "aac_at" : "aac") : "pcm_s24le"
            guard encoders.contains(encoder) else {
                throw FFmpegExportError("ENCODER_UNAVAILABLE", "FFmpeg does not have the \(encoder) audio encoder.")
            }
            args.append(encoder)
            if preset.container == "mp4" { args += ["-b:a", "320k"] }
        }
        args += ["-frames:v", String(total), "-t", timestamp(duration), "-f", preset.container, temporaryPath]

        do {
            try runEncode(ffmpeg, args: args, total: total, onProgress: onProgress)
        } catch let error as FFmpegExportError where error.code == "PROCESS_FAILED" {
            guard let audioEncoderIndex, args[audioEncoderIndex] == "aac_at", encoders.contains("aac"),
                  error.message.contains("aac_at") || error.message.contains("AudioToolbox") else { throw error }
            try? FileManager.default.removeItem(at: temporary)
            args[audioEncoderIndex] = "aac"
            try runEncode(ffmpeg, args: args, total: total, onProgress: onProgress)
        }

        onProgress?(ExportProgress(phase: "verifying", completedFrames: total, totalFrames: total, fps: 0, etaSeconds: nil, fraction: 1))
        let probe = try readProbe(ffprobe, url: temporary)
        let verification = probe.verification(url: temporary)
        let expectedAudio = audio.map { _ in preset.container == "mp4" ? "aac" : "pcm_s24le" }
        let timeTolerance = max(0.002, 0.5 / request.fps.value)
        guard verification.valid, verification.codecName == preset.codec, verification.codecTag == preset.tag,
              verification.width == request.width, verification.height == request.height,
              verification.hasAlpha == request.includeAlpha, verification.audioCodec == expectedAudio,
              verification.hasAudio == (audio != nil),
              let actualDuration = verification.duration, abs(actualDuration - duration) <= timeTolerance,
              let actualFPS = parseRate(verification.frameRate), abs(actualFPS - request.fps.value) < 0.000001,
              probe.video?.nbFrames.flatMap(Int.init).map({ $0 == total }) != false else {
            throw FFmpegExportError("ENCODE_VERIFICATION_FAILED", "The encoded media does not match the requested specification.")
        }

        try Task.checkCancellation()
        let published = request.overwrite
            ? rename(temporaryPath, outputPath)
            : renamex_np(temporaryPath, outputPath, UInt32(RENAME_EXCL))
        if published != 0 {
            let failure = errno
            if failure == EEXIST {
                throw FFmpegExportError("OUTPUT_EXISTS", "The output target already exists.")
            }
            throw FFmpegExportError("OUTPUT_WRITE_FAILED", String(cString: strerror(failure)))
        }
        return (output, verification)
    }

    private func soundtrack(
        _ request: ExportRequest, duration: Double, ffprobe: String
    ) throws -> (url: URL, filter: String)? {
        let start = request.inTime
        let end = min(request.outTime, start + duration)
        let offset = request.audioOffsetSeconds
        guard let url = request.audioURL, offset < end else { return nil }
        let probe = try readProbe(ffprobe, url: url)
        guard let audio = probe.audio, let rate = audio.sampleRate.flatMap(Double.init), rate.isFinite, rate > 0 else {
            throw FFmpegExportError("INVALID_AUDIO", "The selected file contains no usable audio stream.")
        }
        let trimStart = max(0, start - offset)
        if let audioDuration = probe.audioDuration, trimStart >= audioDuration { return nil }
        let trimEnd = end - offset
        let delay = max(0, offset - start)
        func samples(_ seconds: Double) throws -> Int64 {
            let value = (seconds * rate).rounded()
            guard value >= 0, value < Double(Int64.max) else {
                throw FFmpegExportError("INVALID_AUDIO_OFFSET", "Audio timing exceeds the supported sample range.")
            }
            return Int64(value)
        }
        let sampleStart = try samples(trimStart)
        let sampleEnd = try samples(trimEnd)
        guard sampleEnd > sampleStart else { return nil }
        var filter = "atrim=start_sample=\(sampleStart):end_sample=\(sampleEnd),asetpts=PTS-STARTPTS"
        if delay > 0 { filter += ",adelay=\(try samples(delay))S:all=1" }
        return (url, filter)
    }
}

private struct VideoPreset {
    let container: String
    let codec: String
    let tag: String
    let hardware: String
    let software: String
    let profile: String?
    let sizeLimit: (Int, Int)?

    init?(_ format: ExportFormat) {
        switch format {
        case .mp4H264:
            self.init(mp4: "h264", tag: "avc1", software: "libx264", maxWidth: 4096, maxHeight: 2304)
        case .mp4H265:
            self.init(mp4: "hevc", tag: "hvc1", software: "libx265", maxWidth: 8192, maxHeight: 4320)
        case .movProRes422:
            self.init(prores: "2", tag: "apcn")
        case .movProRes422HQ:
            self.init(prores: "3", tag: "apch")
        case .movProRes4444:
            self.init(prores: "4", tag: "ap4h")
        case .movProRes4444XQ:
            self.init(prores: "5", tag: "ap4x")
        case .htmlReviewSingle, .htmlReviewDir, .pngSequence:
            return nil
        }
    }

    private init(mp4 codec: String, tag: String, software: String, maxWidth: Int, maxHeight: Int) {
        container = "mp4"
        self.codec = codec
        self.tag = tag
        hardware = codec + "_videotoolbox"
        self.software = software
        profile = nil
        sizeLimit = (maxWidth, maxHeight)
    }

    private init(prores profile: String, tag: String) {
        container = "mov"
        codec = "prores"
        self.tag = tag
        hardware = "prores_videotoolbox"
        software = "prores_ks"
        self.profile = profile
        sizeLimit = nil
    }

    func fitsHardware(width: Int, height: Int) -> Bool {
        guard let (maxWidth, maxHeight) = sizeLimit else { return true }
        return width <= maxWidth && height <= maxHeight
    }

    func encoder(width: Int, height: Int, available: Set<String>) -> String? {
        if available.contains(hardware) && fitsHardware(width: width, height: height) { return hardware }
        return available.contains(software) ? software : nil
    }

    func videoArguments(encoder: String, alpha: Bool) -> [String] {
        var args = ["-tag:v", tag]
        let pixelFormat: String
        let usingHardware = encoder == hardware
        if let profile {
            args += ["-profile:v", profile]
            let samples444 = profile == "4" || profile == "5"
            if usingHardware {
                pixelFormat = alpha ? "bgra" : (samples444 ? "p410le" : "p210le")
            } else {
                pixelFormat = alpha ? "yuva444p10le" : (samples444 ? "yuv444p10le" : "yuv422p10le")
                if samples444 { args += ["-alpha_bits", alpha ? "16" : "0"] }
            }
        } else {
            pixelFormat = "yuv420p"
            args += (usingHardware ? ["-q:v", "75"] : ["-crf", "18"]) + ["-movflags", "+faststart"]
            if codec == "h264" { args += ["-profile:v", "high"] }
        }
        let range = pixelFormat == "bgra" ? "out_range=full" : "out_range=limited:out_color_matrix=bt709"
        let filter = "scale=in_range=full:\(range):in_primaries=bt709:out_primaries=bt709:"
            + "in_transfer=iec61966-2-1:out_transfer=bt709,format=\(pixelFormat)"
        return args + ["-vf", filter, "-pix_fmt", pixelFormat, "-colorspace", "bt709", "-color_primaries", "bt709",
                       "-color_trc", "bt709", "-color_range", "tv"]
    }
}

private struct RawProbe: Decodable {
    struct Stream: Decodable {
        struct Disposition: Decodable {
            let attachedPic: Int?
        }

        let codecType: String?
        let codecName: String?
        let codecTagString: String?
        let width: Int?
        let height: Int?
        let pixFmt: String?
        let duration: String?
        let avgFrameRate: String?
        let rFrameRate: String?
        let nbFrames: String?
        let sampleRate: String?
        let disposition: Disposition?
    }

    struct Format: Decodable {
        let duration: String?
        let size: String?
    }

    let streams: [Stream]?
    let format: Format?

    var video: Stream? { streams?.first { $0.codecType == "video" && $0.disposition?.attachedPic != 1 } }
    var audio: Stream? { streams?.first { $0.codecType == "audio" } }
    var audioDuration: Double? { finiteDuration(audio?.duration) ?? finiteDuration(format?.duration) }

    func verification(url: URL) -> FFprobeVerification {
        let video = self.video
        let audio = self.audio
        let pixelFormat = video?.pixFmt
        let hasAlpha = ["yuva", "gbrap", "rgba", "bgra", "argb", "abgr", "ayuv", "vuya", "ya8", "ya16"]
            .contains { pixelFormat?.hasPrefix($0) == true }
        let duration = finiteDuration(video?.duration) ?? finiteDuration(format?.duration)
        let size = format?.size.flatMap(Int64.init)
            ?? (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        var errors: [String] = []
        if video == nil {
            errors.append("No video stream found.")
        } else if video?.codecName == nil || (video?.width ?? 0) <= 0 || (video?.height ?? 0) <= 0 {
            errors.append("The video codec or dimensions could not be verified.")
        }
        if size <= 0 { errors.append("The output file is empty.") }
        let rate = parseRate(video?.avgFrameRate) == nil ? video?.rFrameRate : video?.avgFrameRate
        return FFprobeVerification(
            valid: errors.isEmpty, codecName: video?.codecName, codecTag: video?.codecTagString,
            width: video?.width, height: video?.height, pixelFormat: pixelFormat, hasAlpha: hasAlpha,
            duration: duration, frameRate: rate, hasAudio: audio != nil, audioCodec: audio?.codecName,
            fileSizeBytes: size, errors: errors
        )
    }
}

private func finiteDuration(_ value: String?) -> Double? {
    guard let duration = value.flatMap(Double.init), duration.isFinite, duration >= 0 else { return nil }
    return duration
}

private func parseRate(_ value: String?) -> Double? {
    guard let parts = value?.split(separator: "/"), parts.count == 2,
          let num = Double(parts[0]), let den = Double(parts[1]), num > 0, den > 0 else { return nil }
    let value = num / den
    return value.isFinite ? value : nil
}

private func readProbe(_ executable: String, url: URL) throws -> RawProbe {
    guard url.isFileURL, !url.path(percentEncoded: false).contains("\0") else {
        throw FFmpegExportError("INVALID_INPUT", "FFprobe expects a local file.")
    }
    let output = try runTool(executable, [
        "-v", "quiet", "-print_format", "json", "-show_format", "-show_streams",
        "-protocol_whitelist", "file", url.standardizedFileURL.path(percentEncoded: false),
    ])
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    return try decoder.decode(RawProbe.self, from: output)
}

private func timestamp(_ seconds: Double) -> String {
    String(format: "%.12f", locale: Locale(identifier: "en_US_POSIX"), seconds)
}

private func runOffMain<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
    let worker = Task.detached { try operation() }
    return try await withTaskCancellationHandler {
        try await worker.value
    } onCancel: {
        worker.cancel()
    }
}

private func runEncode(
    _ executable: String, args: [String], total: Int, onProgress: (@Sendable (ExportProgress) -> Void)?
) throws {
    var completed = 0
    var fps = 0.0
    _ = try runTool(executable, args) { line in
        let pair = line.split(separator: "=", maxSplits: 1)
        guard pair.count == 2 else { return }
        let value = pair[1].trimmingCharacters(in: .whitespaces)
        switch pair[0] {
        case "frame":
            completed = min(total, max(0, Int(value) ?? 0))
        case "fps":
            let rate = Double(value) ?? 0
            fps = rate.isFinite ? max(0, rate) : 0
        case "progress":
            onProgress?(ExportProgress(
                phase: "encoding", completedFrames: completed, totalFrames: total, fps: fps,
                etaSeconds: fps > 0 ? Double(total - completed) / fps : nil,
                fraction: Double(completed) / Double(total)
            ))
        default:
            break
        }
    }
}

private func runTool(_ executable: String, _ args: [String], onLine: ((String) -> Void)? = nil) throws -> Data {
    try Task.checkCancellation()
    let process = Process()
    let output = Pipe()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = args
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = output
    process.standardError = output
    try process.run()
    defer {
        if process.isRunning {
            process.terminate()
            process.waitUntilExit()
        }
    }

    let handle = output.fileHandleForReading
    var captured = Data()
    var pending = Data()
    while true {
        try Task.checkCancellation()
        // FileHandle.availableData alone can block indefinitely when a tool
        // produces no output. Check cancellation while waiting for its pipe.
        var fd = pollfd(fd: handle.fileDescriptor, events: Int16(POLLIN), revents: 0)
        let ready = Darwin.poll(&fd, 1, 100)
        if ready == 0 || (ready < 0 && errno == EINTR) { continue }
        guard ready > 0, fd.revents & Int16(POLLNVAL) == 0 else { throw CocoaError(.fileReadUnknown) }
        let chunk = handle.availableData
        if chunk.isEmpty { break }
        captured.append(chunk)
        if let onLine {
            if captured.count > 32_768 { captured.removeFirst(captured.count - 32_768) }
            pending.append(chunk)
            while let newline = pending.firstIndex(of: 10) {
                onLine(String(decoding: pending[..<newline], as: UTF8.self))
                pending.removeSubrange(...newline)
            }
        }
    }
    process.waitUntilExit()
    try Task.checkCancellation()
    guard process.terminationStatus == 0 else {
        let details = String(decoding: captured, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let message = details.isEmpty ? "The process exited with status \(process.terminationStatus)." : details
        throw FFmpegExportError("PROCESS_FAILED", message)
    }
    return captured
}

import Darwin
import Foundation
import MotifCore

/// Only requests observed on an accepted page select resources for packaging.
/// The workspace snapshot still owns all paths and bytes.
public struct DocumentRequests: Sendable {
    var data = Set<String>()
    var modules = Set<String>()
}

struct ProjectWorkspace: Sendable {
    let root: URL
    let single: Bool
    let entry: String
    let entries: [String]
    let files: [String: String]
    let assets: [String]
    private(set) var media: [MediaPlacement] = []
    private(set) var three: ThreeProgram?
    let resourceStamps: [String: String]?
    let version: BridgeWorkspaceVersion?
    var revision: String? { version?.revision }

    static let entryExtensions: Set<String> = ["html", "htm", "svg", "js", "mjs"]
    private static let sourceExtensions = entryExtensions.union(["css"])

    init(_ opened: BridgeProjectOpenResult) {
        root = URL(fileURLWithPath: opened.root, isDirectory: true)
        entry = opened.entry
        single = opened.single
        entries = opened.entries
        files = opened.files
        assets = opened.assetFiles
        media = opened.media ?? []
        three = opened.three
        resourceStamps = opened.resourceStamps
        version = opened.version
    }

    /// Native playback only, when analysis cannot start. Never bind or save
    /// this provisional read-only selection as a transaction workspace.
    init(selection: URL, entry requested: String?) throws {
        resourceStamps = nil
        single = false
        version = nil
        let values = try selection.resourceValues(forKeys: [.isDirectoryKey])
        let isDirectory = values.isDirectory == true
        let directory = isDirectory ? selection : selection.deletingLastPathComponent()
        guard let canonicalPath = realpath(directory.path, nil) else { throw CocoaError(.fileReadNoSuchFile) }
        defer { free(canonicalPath) }
        root = URL(fileURLWithPath: String(cString: canonicalPath), isDirectory: true)

        let fm = FileManager.default
        guard let children = fm.enumerator(
            at: root, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .isDirectoryKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { throw CocoaError(.fileReadNoSuchFile) }

        var sources: [String: String] = [:]
        var candidates: [String] = []
        var assets: [String] = []
        let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        for case let file as URL in children {
            let keys = try? file.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey])
            if keys?.isSymbolicLink == true || file.lastPathComponent == "node_modules" || file.lastPathComponent == "__MACOSX" {
                children.skipDescendants()
                continue
            }
            guard keys?.isRegularFile == true, file.path.hasPrefix(prefix) else { continue }
            let relative = String(file.path.dropFirst(prefix.count))
            let ext = file.pathExtension.lowercased()
            if Self.sourceExtensions.contains(ext) {
                guard let (handle, size) = Self.openFile(relative, in: root) else { continue }
                defer { try? handle.close() }
                if Self.entryExtensions.contains(ext) { candidates.append(relative) }
                if size <= 8 * 1024 * 1024, let bytes = try? handle.readToEnd(),
                   let source = String(data: bytes, encoding: .utf8) {
                    sources[relative] = source.hasPrefix("\u{FEFF}") ? String(source.dropFirst()) : source
                }
            } else if let (handle, _) = Self.openFile(relative, in: root) {
                try? handle.close()
                assets.append(relative)
            }
        }

        candidates.sort()
        let selected = requested ?? (isDirectory ? nil : selection.lastPathComponent)
        if let selected {
            guard candidates.contains(selected) else {
                throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: selected])
            }
            entry = selected
        } else if let preferred = Self.preferredEntry(candidates, sources: sources) {
            entry = preferred
        } else {
            throw CocoaError(.fileReadNoSuchFile, userInfo: [NSLocalizedDescriptionKey: "未找到 HTML、SVG 或 JavaScript 入口"])
        }
        entries = candidates
        files = sources
        self.assets = assets.sorted()
    }

    // Ranking affects only the initial choice. Every native entry remains selectable,
    // including scripts whose source is too large or incomplete to analyze.
    private static func preferredEntry(_ entries: [String], sources: [String: String]) -> String? {
        for name in ["index.html", "index.htm"] where entries.contains(name) { return name }
        func rank(_ path: String) -> Int {
            let ext = (path as NSString).pathExtension.lowercased()
            if ["html", "htm"].contains(ext) { return 3 }
            if ext == "svg" { return 2 }
            guard let source = sources[path],
                  source.range(of: #"\bexport\s+(?:async\s+)?(?:function|const|let|var)\s+frameSVG\b"#,
                               options: .regularExpression) != nil else { return 0 }
            var score = 4
            if source.range(of: #"\bexport\s+(?:const|let|var)\s+duration\b"#, options: .regularExpression) != nil { score += 2 }
            if source.range(of: #"\bexport\s+(?:const|let|var)\s+(?:cuts|shots|timeline)\b"#, options: .regularExpression) != nil { score += 1 }
            return score
        }
        return entries.map { ($0, rank($0)) }.max { $0.1 < $1.1 }?.0
    }

    static func isResourcePath(_ relative: String) -> Bool {
        !relative.isEmpty && !relative.contains("\\") && !relative.utf8.contains(0) &&
            relative.split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
                !$0.isEmpty && !$0.hasPrefix(".") && $0 != "__MACOSX" && $0 != "node_modules"
            }
    }

    // Retain a single revision for the entire WebKit render and FFmpeg encode.
    // On APFS, copy-on-write clones avoid copying large media into RAM. The
    // fallback streams from the same opened fd with the same identity checks.
    @concurrent static func freezeResources(_ snapshot: BridgeWorkspaceSnapshot, render: Bool, audio: String?) async throws -> URL {
        let storage = FileManager.default
        let media = Set(snapshot.media?.map(\.file) ?? [])
        let folder = storage.temporaryDirectory.appendingPathComponent("motif-export-\(UUID())", isDirectory: true)
        try storage.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            let source = URL(fileURLWithPath: snapshot.root, isDirectory: true)
            var paths = render ? Set(snapshot.resourceStamps.keys) : []
            paths.formUnion(media)
            if let audio { paths.insert(audio) }
            for path in paths {
                try Task.checkCancellation()
                guard isResourcePath(path) else { throw CocoaError(.fileReadInvalidFileName) }
                let target = folder.appendingPathComponent(path)
                try storage.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                if let bytes = snapshot.pendingAssets[path] {
                    // The stage reads unsaved bytes from the immutable in-memory overlay.
                    if path == audio || media.contains(path) { try bytes.write(to: target, options: .withoutOverwriting) }
                    continue
                }
                guard let stamp = snapshot.resourceStamps[path], let (input, size) = openFile(path, in: source)
                else { throw CocoaError(.fileReadNoSuchFile) }
                defer { try? input.close() }
                let fd = input.fileDescriptor
                guard matches(stamp, descriptor: fd) else { throw CocoaError(.fileReadCorruptFile) }
                if fclonefileat(fd, AT_FDCWD, target.path, UInt32(CLONE_NOOWNERCOPY)) != 0 {
                    let file = Darwin.open(target.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
                    guard file >= 0 else { throw CocoaError(.fileWriteUnknown) }
                    let output = FileHandle(fileDescriptor: file, closeOnDealloc: true)
                    var left = size
                    while left > 0 {
                        try Task.checkCancellation()
                        guard let chunk = try input.read(upToCount: Int(min(left, 1024 * 1024))), !chunk.isEmpty
                        else { throw CocoaError(.fileReadCorruptFile) }
                        try output.write(contentsOf: chunk)
                        left -= Int64(chunk.count)
                    }
                    try output.close()
                }
                guard matches(stamp, descriptor: fd) else { throw CocoaError(.fileReadCorruptFile) }
            }
            return folder
        } catch {
            try? storage.removeItem(at: folder)
            throw error
        }
    }

    static func matches(_ stamp: String, descriptor: Int32) -> Bool {
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_nlink == 1 else { return false }
        let nanoseconds = Int64(info.st_ctimespec.tv_sec) * 1_000_000_000 + Int64(info.st_ctimespec.tv_nsec)
        return stamp == "\(info.st_dev)/\(info.st_ino)/\(nanoseconds)/\(info.st_size)"
    }

    static func openFile(_ relative: String, in root: URL) -> (FileHandle, Int64)? {
        guard isResourcePath(relative) else { return nil }
        let parts = relative.split(separator: "/")
        var directory = Darwin.open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { return nil }
        defer { _ = Darwin.close(directory) }
        // Traverse relative to open descriptors. A checked directory cannot be exchanged for a link between checks.
        for part in parts.dropLast() {
            let child = openat(directory, String(part), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard child >= 0 else { return nil }
            _ = Darwin.close(directory)
            directory = child
        }
        guard let name = parts.last else { return nil }
        let file = openat(directory, String(name), O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { return nil }
        var info = stat()
        guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
            _ = Darwin.close(file)
            return nil
        }
        return (FileHandle(fileDescriptor: file, closeOnDealloc: true), info.st_size)
    }
}

protocol DraftChange: Sendable {
    var snapshot: BridgeWorkspaceSnapshot? { get }
    var model: BridgeModelSummary? { get }
    var sourceGraph: BridgeSourceGraphSummary? { get }
    var error: BridgeProjectIssue? { get }
}
extension BridgeEditResult: DraftChange {}
extension BridgeUndoRedoResult: DraftChange {}

struct AudioSelection: Equatable {
    var path: String?
    var offset: MediaTick
    var start: MediaTick
    var end: MediaTick
    var muted: Bool
}

/// Read-only projection of a bridge revision plus editor input awaiting validation.
/// Only the bridge publishes accepted source, resource and history state.
struct ProjectDraft {
    var root: URL?
    var single = false
    var entry = ""
    var entries: [String] = []
    var files: [String: String] = [:]
    var textQueue: [(file: String, base: String, text: String)] = []
    var assetFiles: [String] = []
    var media: [MediaPlacement] = []
    var three: ThreeProgram?
    var pendingAssets: [String: Data] = [:]
    private(set) var version: BridgeWorkspaceVersion?
    var revision: String? { version?.revision }
    var resourceStamps: [String: String]?
    var rejectedInput: String?
    var dirty = false
    var metadataPending = false
    var savedAudio: AudioSelection?
    var priorAudio: [String: AudioSelection] = [:]
    var nextAudio: [String: AudioSelection] = [:]
    var dirtyFiles: Set<String> = []
    var canUndo = false
    var canRedo = false
    var needsReload = false
    var measuredDuration: Double?
    var validatedRequests = DocumentRequests()

    init() {}

    init(_ workspace: ProjectWorkspace) {
        root = workspace.root
        single = workspace.single
        entry = workspace.entry
        entries = workspace.entries
        files = workspace.files
        assetFiles = workspace.assets
        media = workspace.media
        three = workspace.three
        resourceStamps = workspace.resourceStamps
        version = workspace.version
    }

    // The token binds a full-file replacement to the exact accepted input.
    // Reopening or undoing to identical bytes must invalidate an older read.
    func sourceVersion(for file: String) -> String? {
        guard let version, files[file] != nil, !textQueue.contains(where: { $0.file == file }) else { return nil }
        return "\(version.documentId):\(version.epoch):\(version.revision):\(file)"
    }

    func pendingText(for file: String) -> String? {
        textQueue.first(where: { $0.file == file })?.text
    }

    mutating func dropInput(for file: String) {
        textQueue.removeAll { $0.file == file }
        if rejectedInput == file { rejectedInput = nil }
    }

    mutating func stageText(_ text: String, for file: String, basedOn displayed: String) {
        // Typing another character must not rebase rejected or in-flight text
        // onto a different publication. Only acceptText can advance this base.
        let base = textQueue.first(where: { $0.file == file })?.base ?? displayed
        // Coalesce per tab, in the order of the most recent input. If A is
        // validating while B and then A are typed, commit A1 → B → A2.
        textQueue.removeAll { $0.file == file }
        textQueue.append((file, base, text))
    }

    mutating func acceptText(_ text: String, for file: String, snapshot: BridgeWorkspaceSnapshot) {
        guard adopt(snapshot) else { return }
        rejectedInput = nil
        if let index = textQueue.firstIndex(where: { $0.file == file }) {
            if textQueue[index].text.utf8.elementsEqual(text.utf8) { textQueue.remove(at: index) }
            else { textQueue[index].base = text }
        }
    }

    @discardableResult
    mutating func adopt(_ snapshot: BridgeWorkspaceSnapshot) -> Bool {
        if let version {
            guard version.documentId == snapshot.documentId,
                  snapshot.epoch > version.epoch || snapshot.version == version else { return false }
        }
        // Saving identical source retires the old receipt, but the live page
        // is still running those exact bytes and only needs a fresh binding.
        if version?.revision != snapshot.revision || version?.documentId != snapshot.documentId ||
            entry != snapshot.entry || resourceStamps != snapshot.resourceStamps {
            needsReload = true
            measuredDuration = nil
            validatedRequests = DocumentRequests()
        }
        entry = snapshot.entry
        entries = snapshot.entries
        files = snapshot.files
        assetFiles = snapshot.assetFiles
        media = snapshot.media ?? []
        three = snapshot.three
        pendingAssets = snapshot.pendingAssets
        resourceStamps = snapshot.resourceStamps
        version = snapshot.version
        dirty = snapshot.dirty
        dirtyFiles = Set(snapshot.dirtyFiles)
        canUndo = snapshot.historyState.canUndo
        canRedo = snapshot.historyState.canRedo
        return true
    }
}

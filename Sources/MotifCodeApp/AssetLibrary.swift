import AppKit
import CryptoKit
import UniformTypeIdentifiers
import MotifCore

extension MotifLayer {
    var spatialContainer: Bool {
        if let kind = three?.kind { return ["Scene", "Group", "Object3D"].contains(kind) }
        return false
    }
}

extension WorkbenchStore {
    func spatialParent(for layer: MotifLayer?) -> MotifLayer? {
        guard var item = layer else { return nil }
        if item.three == nil { return item.children.first { $0.three?.kind == "Scene" } }
        var seen = Set<String>()
        while !item.spatialContainer {
            guard seen.insert(item.id).inserted, let parent = item.parentId,
                  let group = findLayer(id: parent, in: layers) else { return nil }
            item = group
        }
        return item
    }

    func placedObject(_ id: String, parent: String?) -> MotifLayer? {
        if let parent, let container = findLayer(id: parent, in: layers), container.three != nil {
            let matches = container.children.filter { $0.three?.label == id && $0.mapping.status == .exact }
            return matches.count == 1 ? matches.first : nil
        }
        return findLayer(id: id, in: layers)
    }

    func nextAssetID() -> String {
        let taken = allLayerIds().union(placements.map(\.label))
        var i = 1
        while taken.contains("item-\(i)") || files.values.contains(where: { $0.contains("\"item-\(i)\"") }) { i += 1 }
        return "item-\(i)"
    }

    func assetIntent(_ method: String, _ input: [String: MotifJSONValue],
                     client: SourceBridgeClient) async throws -> [String: MotifJSONValue] {
        var intent = input
        if method == "asset.add" { return intent }
        let stale = SourceBridgeError.remote(code: "STALE_MAPPING", message: "画面或素材实例已变化，请重新定位")
        guard frameSource === client else { throw stale }
        let generation = frameGeneration
        guard case .string(let id) = input["layerId"] else { throw SourceBridgeError.invalidResponse }
        if method == "asset.configure" {
            guard let layer = findLayer(id: id, in: layers),
                  input["permanentId"] == nil || input["permanentId"] == .string(layer.permanentId) else { throw stale }
            intent["layerId"] = .string(layer.id)
            intent["permanentId"] = .string(layer.permanentId)
            return intent
        }
        guard method == "asset.place" else { throw SourceBridgeError.invalidResponse }
        func detail() async throws -> AssetDetail {
            let result = try await client.assetDetail(input)
            guard generation == frameGeneration, frameSource === client else { throw stale }
            return result
        }
        let parent: String?
        if case .string(let value) = input["parentId"] { parent = value } else { parent = nil }
        if let parent, let layer = findLayer(id: parent, in: layers), layer.three != nil {
            intent["parentId"] = .string(layer.id)
            intent["permanentId"] = .string(layer.permanentId)
            if input["primitive"] == nil {
                let detail = try await detail()
                intent["expectedAsset"] = .string(detail.file)
            }
            return intent
        }
        guard input["primitive"] == nil, input["z"] == nil, input["depth"] == nil else {
            throw SourceBridgeError.remote(code: "CONTAINER", message: "请选择当前三维场景或容器")
        }
        guard let target = insertionTarget(parentId: parent) else {
            throw SourceBridgeError.remote(code: "CONTAINER", message: "当前父层未就绪、已锁定或坐标不可逆")
        }
        intent["parentId"] = target.parent.map { .string($0.id) }
        intent["permanentId"] = target.parent.map { .string($0.permanentId) }
        let detail = try await detail()
        intent["expectedAsset"] = .string(detail.file)
        if let svg = detail.svg {
            let document = try SVGImportEngine.parse(svg) { $0 }
            // Asset placement uses the selected container's own coordinates.
            // The separate canvas import command takes stage-space geometry.
            func value(_ name: String, default fallback: Double) -> Double {
                if case .number(let number) = input[name] { return number }
                return fallback
            }
            let width = value("width", default: stageViewBox.w)
            let height = value("height", default: stageViewBox.h)
            let markup = SVGImportEngine.generateSourceMarkup(
                document: document, groupId: id, label: (detail.file as NSString).lastPathComponent,
                existingIds: allLayerIds(), namespaceIDs: true, fitToCanvas: (width: width, height: height),
                canvasToParent: .translation(dx: value("x", default: 0), dy: value("y", default: 0)))
            intent["markup"] = .string(markup.markup)
            intent["defsMarkup"] = markup.defsMarkup.map(MotifJSONValue.string)
        }
        return intent
    }

    @discardableResult
    func changeAsset(_ method: String, _ input: [String: MotifJSONValue],
                     expectedVersion: BridgeWorkspaceVersion? = nil,
                     reviewed: String? = nil) async -> BridgeEditResult {
        do {
            guard let version = draft.version, expectedVersion == nil || expectedVersion == version,
                  await pauseForInteraction(), version == draft.version,
                  let client = method == "asset.add" ? bridge : frameSource else {
                throw SourceBridgeError.remote(code: "STALE_MAPPING", message: "请等当前工程画面就绪")
            }
            if motion.observedLocks != granularLocksOverrides { await refreshRuntimeLayers() }
            let intent = try await assetIntent(method, input, client: client)
            guard version == draft.version else { throw SourceBridgeError.invalidResponse }
            let result = try await editorActions.perform(self, on: client) {
                try await client.changeAsset(method, intent, reviewed: reviewed)
            }
            handleLayerBridgeResult(result, successMessage: method == "asset.add" ? "已加入工程素材库" :
                method == "asset.configure" ? "已更新素材实例" : "已摆放素材")
            return result
        } catch {
            statusMessage = error.localizedDescription
            return BridgeEditResult(applied: false, reason: error.localizedDescription)
        }
    }
}

struct LibraryAsset: Identifiable, Equatable, Sendable {
    let item: AssetCatalog.Item
    let favorite: String?
    let drag = UUID()
    var id: String { favorite ?? item.id }
    var title: String {
        guard let definition = item.definition else { return item.name }
        return definition + "(" + (item.parameters ?? []).joined(separator: ", ") + ")"
    }
}

// Personal files are explicitly captured copies. Reading the list does not
// deserialize scripts, scan other projects or open any project file.
struct PersonalLibrary: Sendable {
    var directory = URL.applicationSupportDirectory.appending(path: "MotifCode/Library", directoryHint: .isDirectory)

    func records() -> [LibraryAsset] {
        let keys = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return keys.sorted().compactMap { key in
            guard valid(key), let data = try? read(key + "/item.json"),
                  let item = try? JSONDecoder().decode(AssetCatalog.Item.self, from: data) else { return nil }
            return LibraryAsset(item: item, favorite: key)
        }
    }

    private func valid(_ key: String) -> Bool { key.count == 64 && key.allSatisfy(\.isHexDigit) }

    private func read(_ name: String) throws -> Data {
        guard let (handle, _) = ProjectWorkspace.openFile(name, in: directory) else { throw CocoaError(.fileNoSuchFile) }
        defer { try? handle.close() }
        guard let bytes = try handle.readToEnd() else { throw CocoaError(.fileReadCorruptFile) }
        return bytes
    }

    private func digest(_ record: Data, _ content: Data) -> String {
        var hash = SHA256()
        hash.update(data: record)
        hash.update(data: content)
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    func transfer(_ key: String) throws -> AssetTransfer {
        guard valid(key) else { throw CocoaError(.fileReadInvalidFileName) }
        let bytes = try read(key + "/files.json")
        guard try digest(read(key + "/item.json"), bytes) == key else { throw CocoaError(.fileReadCorruptFile) }
        return try JSONDecoder().decode(AssetTransfer.self, from: bytes)
    }

    @concurrent func capture(_ item: AssetCatalog.Item, transfer: AssetTransfer) async throws -> String {
        guard item.path == transfer.entry, !item.missing else { throw CocoaError(.fileReadCorruptFile) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let information = try encoder.encode(item.portable)
        let bytes = try encoder.encode(transfer)
        let key = digest(information, bytes)
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let target = directory.appending(path: key)
        if manager.fileExists(atPath: target.path) {
            _ = try self.transfer(key)
            return key
        }
        let temp = directory.appending(path: ".import-" + UUID().uuidString)
        try manager.createDirectory(at: temp, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: temp) }
        try information.write(to: temp.appending(path: "item.json"))
        try bytes.write(to: temp.appending(path: "files.json"))
        try manager.moveItem(at: temp, to: target)
        return key
    }

    func remove(_ key: String) throws {
        guard valid(key) else { throw CocoaError(.fileReadInvalidFileName) }
        let record = directory.appending(path: key)
        for part in ["item.json", "files.json"] {
            let path = record.appending(path: part)
            guard try path.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                throw CocoaError(.fileReadCorruptFile)
            }
        }
        _ = try transfer(key)
        try FileManager.default.trashItem(at: record, resultingItemURL: nil)
    }
}

@MainActor @Observable
final class AssetLibrary {
    struct Configuration {
        let layerId: String
        let permanentId: String
        let arguments: [String]

        var target: [String: MotifJSONValue] {
            ["layerId": .string(layerId), "permanentId": .string(permanentId)]
        }
    }

    struct Placement: Identifiable {
        let id = UUID()
        let asset: LibraryAsset
        let version: BridgeWorkspaceVersion
        let start: Double
        let parentId: String?
        var configure: Configuration?
    }

    private(set) var records: [LibraryAsset] = []
    private(set) var favorites: [LibraryAsset] = []
    private(set) var version: BridgeWorkspaceVersion?
    var hidden = Set<String>()
    var selection: String?
    var personal = PersonalLibrary()
    var placement: Placement?
    var error: String?
    var personalTab = false

    func reset(_ state: MotifJSONValue? = nil) {
        version = nil
        records = []
        selection = nil
        placement = nil
        error = nil
        hidden.removeAll()
        if case .array(let ids) = state {
            for case .string(let id) in ids { hidden.insert(id) }
        }
    }

    func update(_ store: WorkbenchStore) async {
        favorites = personal.records()
        guard let client = store.bridge, let current = store.draft.version else { return }
        do {
            let catalog = try await client.assetCatalog()
            guard store.bridge === client, current == store.draft.version else { return }
            records = catalog.items.map { LibraryAsset(item: $0, favorite: nil) }
            version = current
            error = nil
        } catch {
            guard current == store.draft.version, !Task.isCancelled else { return }
            self.error = error.localizedDescription
        }
    }

    func source(_ asset: LibraryAsset) throws -> [String: MotifJSONValue] {
        var input: [String: MotifJSONValue]
        if let key = asset.favorite { input = ["bundle": try personal.transfer(key).payload] }
        else { input = ["assetPath": .string(asset.item.path)] }
        input["definition"] = asset.item.definition.map(MotifJSONValue.string)
        return input
    }

    func save(_ asset: LibraryAsset, from store: WorkbenchStore) async throws {
        guard asset.favorite == nil, let client = store.bridge, let current = version,
              current == store.draft.version else { throw SourceBridgeError.invalidResponse }
        let transfer = try await client.extractAsset(asset.item.path)
        guard current == store.draft.version else { throw SourceBridgeError.invalidResponse }
        let key = try await personal.capture(asset.item, transfer: transfer)
        favorites = personal.records()
        if current == store.draft.version {
            store.statusMessage = "已收藏 \(asset.title)"
            personalTab = true
            selection = key
        }
    }

    func removeFavorite(_ key: String) throws {
        try personal.remove(key)
        favorites = personal.records()
        if selection == key { selection = nil }
    }

    func drop(_ key: UUID, in store: WorkbenchStore, at seconds: Double, on layer: MotifLayer?) {
        guard let version, version == store.draft.version,
              let asset = (records + favorites).first(where: { $0.drag == key }), !asset.item.missing else { return }
        let spatial = ["model", "image"].contains(asset.item.kind) ? store.spatialParent(for: layer) : nil
        let parent = spatial?.permanentId ?? layer.flatMap { ["g", "svg", "a"].contains($0.tag) && !$0.isHTML ? $0.permanentId : nil }
        var time = min(max(0, seconds), store.duration)
        if store.timelineSnapEnabled {
            let fps = store.fps.value
            time = (time * fps).rounded() / fps
        }
        placement = Placement(asset: asset, version: version, start: time, parentId: parent)
    }

    func configure(_ use: AssetCatalog.Use, of asset: LibraryAsset, in store: WorkbenchStore) async {
        guard let version, records.contains(asset), asset.item.uses.contains(use),
              let args = use.args, !args.isEmpty,
              let fields = try? args.map({ String(decoding: try JSONEncoder().encode($0), as: UTF8.self) }),
              let layer = await visit(use, in: store),
              version == store.draft.version, store.frameSource != nil,
              let owner = store.placement(for: layer), owner.contains(store.currentTime),
              owner.consumer.file == use.file, owner.consumer.start <= use.start, owner.consumer.end >= use.end else {
            error = "无法确认当前生成器调用，请重新定位素材实例"
            return
        }
        error = nil
        placement = Placement(asset: asset, version: version, start: store.currentTime, parentId: nil,
                              configure: Configuration(layerId: layer.id, permanentId: layer.permanentId, arguments: fields))
    }

    @discardableResult
    func visit(_ use: AssetCatalog.Use, in store: WorkbenchStore) async -> MotifLayer? {
        guard let version, version == store.draft.version else { return nil }
        if let t = use.time {
            guard await store.pauseForInteraction(), version == store.draft.version else { return nil }
            await store.seek(to: t)
        }
        guard version == store.draft.version else { return nil }
        if let source = use.threeSource {
            var pending = store.layers, found: [MotifLayer] = []
            while let layer = pending.popLast() {
                if layer.three?.source == source { found.append(layer) }
                pending += layer.children
            }
            if found.count == 1, let layer = found.first {
                store.selectLayer(layer.id, jumpToSource: false)
                store.revealInTimeline(layer)
                return layer
            }
        }
        if let key = use.layerId, let layer = store.findLayer(id: key, in: store.layers) {
            store.selectLayer(layer.id, jumpToSource: true)
            store.revealInTimeline(layer)
            return layer
        } else if store.files[use.file] != nil {
            store.openFileTab(use.file)
            store.showSourceDrawer = true
        }
        return nil
    }

    func importPanel(_ store: WorkbenchStore) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.message = "选择一个素材及其相对引用的依赖项"
        panel.allowedContentTypes = [.image, .audio, .movie, .html, .javaScript, .svg] +
            ["mjs","css","gltf","glb"].compactMap { UTType(filenameExtension: $0) }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            let result = await store.changeAsset("asset.add", ["sourcePath": .string(url.path)])
            if result.applied, let path = result.assetPath {
                personalTab = false
                selection = path + "\0"
                hidden.remove(path + "\0")
            } else { error = result.reason }
        }
    }
}

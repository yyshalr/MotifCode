import Foundation
import Testing
@testable import MotifCore

@Suite struct MotifStoreTests {
    @Test func roundTripKeepsCacheSeparateAndLeavesSourceIntact() throws {
        let root = try temporaryProject()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "scene.js")
        let text = "export const frameSVG = () => '<svg/>';"
        try text.write(to: source, atomically: true, encoding: .utf8)

        var store = MotifStore(projectRoot: root)
        #expect(try store.load() == MotifStoreSnapshot())
        #expect(!FileManager.default.fileExists(atPath: store.metadataURL.path))

        var registry = PermanentIdentityRegistry()
        let id = registry.register(key: "shape", initialRepresentation: "<path/>")
        var data = MotifStoreSnapshot(
            project: ["name": .string("Scene")],
            layers: ["S01": .object(["overrides": .array([])])],
            history: [.object(["label": .string("Move path")])],
            state: ["enabled": .bool(true)]
        )
        try data.setIdentityRegistry(registry)
        try store.savePersistent(data)
        try store.saveCache("deps", data: .object(["nodes": .array([.string("scene.js")])]))
        #expect(try FileManager.default.contentsOfDirectory(atPath: store.metadataURL.path).sorted() == [
            "cache", "history.json", "identities.json", "layers.json", "project.json", "state.json"
        ])
        #expect(try FileManager.default.contentsOfDirectory(atPath: store.cacheURL.path) == ["deps.json"])

        var reopened = MotifStore(projectRoot: root)
        let loaded = try reopened.load()
        #expect(loaded == data)
        #expect(reopened.cache["deps"] == .object(["nodes": .array([.string("scene.js")])]))
        var restored = loaded.identityRegistry()
        #expect(restored.register(key: "shape", initialRepresentation: "edited") == id)
        try reopened.clearCache()
        #expect(!FileManager.default.fileExists(atPath: store.cacheURL.path))
        #expect(try reopened.load() == data)
        #expect(reopened.cache.isEmpty)
        try FileManager.default.removeItem(at: store.metadataURL)
        #expect(try reopened.load() == MotifStoreSnapshot())
        #expect(!FileManager.default.fileExists(atPath: store.metadataURL.path))
        #expect(try String(contentsOf: source, encoding: .utf8) == text)
    }

    @Test func firstVisitAfterSaveDoesNotDependOnSeekOrderOrSampledLabels() throws {
        var snapshot = MotifStoreSnapshot()
        let initial = PermanentIdentityRegistry()
        try snapshot.setIdentityRegistry(initial)
        var later = LayerEngine(identityRegistry: initial)
        var reopened = LayerEngine(identityRegistry: snapshot.identityRegistry())
        var unrelated = LayerEngine()
        func id(_ engine: inout LayerEngine, _ key: String, _ label: String) -> String {
            let origin = OriginEntry(index: 42, file: "scene.js", start: 0, end: 10,
                                     line: 1, column: 1, tag: "text", stableKey: key)
            return engine.buildLayerTree(inputs: [.init(tag: "text", label: label, originIndex: 42)],
                                         originTable: [origin])[0].permanentId
        }
        let a = id(&later, "first-call", "0.25")
        let b = id(&later, "second-call", "0.25")
        #expect(a != b)
        #expect(id(&reopened, "second-call", "0.75") == b)
        #expect(id(&reopened, "first-call", "0.75") == a)
        #expect(id(&unrelated, "first-call", "0.25") != a)
        let clone = later.identityRegistry.clone(from: a, newRepresentation: "text")
        #expect(clone != reopened.identityRegistry.clone(from: a, newRepresentation: "text"))
    }

    @Test func existingLegacyEnvelopesAndUnsupportedVersions() throws {
        let root = try temporaryProject()
        defer { try? FileManager.default.removeItem(at: root) }
        var store = MotifStore(projectRoot: root)
        try FileManager.default.createDirectory(at: store.metadataURL, withIntermediateDirectories: false)
        let id = String(repeating: "a", count: 64)
        let legacy = """
        {"schemaVersion":1,"identities":{"\(id)":{"permanentId":"\(id)","seed":"old-seed","role":"instance","shot":"S01","keys":["[\\"explicit\\",\\"old\\"]"],"label":"Legacy shape"}}}
        """
        try legacy.write(to: store.metadataURL.appending(path: "identities.json"), atomically: true, encoding: .utf8)
        let future = store.metadataURL.appending(path: "project.json")
        try #"{"schemaVersion":2,"project":{"name":"Future"}}"#.write(to: future, atomically: true, encoding: .utf8)
        let loaded = try store.load()
        #expect(loaded.project.isEmpty)
        var engine = LayerEngine(identityRegistry: loaded.identityRegistry())
        #expect(engine.buildLayerTree(navigationHint: "S01", inputs: [.init(domId: "old", tag: "path", label: "Old")])[0].permanentId == id)
        #expect(throws: MotifStoreError.self) { try store.savePersistent(loaded) }
        #expect(try String(contentsOf: future, encoding: .utf8).contains("Future"))
    }

    @Test func metadataCannotRedirectWritesIntoProjectSource() throws {
        let root = try temporaryProject()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appending(path: "source", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
        var store = MotifStore(projectRoot: root)
        try FileManager.default.createSymbolicLink(at: store.metadataURL, withDestinationURL: source)
        #expect(try store.load() == MotifStoreSnapshot())
        #expect(throws: MotifStoreError.self) { try store.savePersistent(.init()) }
        #expect(throws: MotifStoreError.self) { try store.saveCache("deps", data: .null) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: source.path).isEmpty)
    }

    private func temporaryProject() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: "motif-store-\(UUID())", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }
}

import Testing
import MotifCore

@Suite struct CompilerAndResourceTests {
    let version = BridgeWorkspaceVersion(documentId: "project", revision: "a", epoch: 1)

    @Test func playPauseRetainsLoadedResources() {
        var manager = ResourceManager()
        #expect(!manager.shouldRunEditComputation)
        manager.activate(version)
        manager.observe(["hero": ["person.svg"]], version: version)
        for _ in 0..<3 {
            manager.setPlaying(true)
            #expect(manager.sceneReady && !manager.shouldRunEditComputation)
            manager.observe([:], version: version)
            manager.setPlaying(false)
            #expect(manager.shouldRunEditComputation)
            #expect(manager.instances(using: ["person.svg"]) == ["hero"])
        }
        manager.setEditEnabled(false)
        #expect(!manager.shouldRunEditComputation)
        manager.setSceneReady(false)
        manager.setEditEnabled(true)
        #expect(!manager.shouldRunEditComputation)
        manager.setSceneReady(true)
        #expect(manager.reloadCount == 0)
    }

    @Test func concurrentDependenciesAndLateObservations() {
        var manager = ResourceManager()
        manager.activate(version)
        manager.observe(["A": ["actor", "red"], "B": ["actor"], "C": ["sky"]], version: version)
        #expect(manager.instances(using: ["actor"]) == ["A", "B"])
        #expect(manager.instances(using: ["red"]) == ["A"])
        let next = BridgeWorkspaceVersion(documentId: "project", revision: "a", epoch: 3)
        manager.activate(next)
        manager.observe(["B": ["actor"]], version: next)
        manager.observe(["C": ["actor"]], version: version)
        #expect(manager.instances(using: ["actor"]) == ["B"])
        #expect(manager.reloadCount == 1)
    }
}

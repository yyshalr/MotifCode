/// Reuse is tied to an actual document publication and the live instance set.
/// The WKWebView owns decoded resources. This index controls edit computations,
/// and never claims that a suspended dependency has been evicted by WebKit.
public struct ResourceManager: Sendable {
    public private(set) var version: BridgeWorkspaceVersion?
    public private(set) var dependencies: [String: Set<String>] = [:]
    public private(set) var isPlaying = false
    public private(set) var editEnabled = true
    public private(set) var sceneReady = false
    public private(set) var reloadCount = 0

    public init() {}

    public var shouldRunEditComputation: Bool { editEnabled && !isPlaying && sceneReady }

    public mutating func activate(_ publication: BridgeWorkspaceVersion) {
        if publication != version {
            if version != nil { reloadCount += 1 }
            dependencies.removeAll()
            version = publication
        }
        sceneReady = true
    }

    public mutating func observe(_ live: [String: Set<String>], version: BridgeWorkspaceVersion) {
        guard version == self.version, shouldRunEditComputation else { return }
        dependencies = live
    }

    public func instances(using files: Set<String>) -> Set<String> {
        Set(dependencies.compactMap { $0.value.isDisjoint(with: files) ? nil : $0.key })
    }

    public mutating func setPlaying(_ playing: Bool) { isPlaying = playing }
    public mutating func setEditEnabled(_ enabled: Bool) { editEnabled = enabled }
    public mutating func setSceneReady(_ ready: Bool) { sceneReady = ready && version != nil }
}

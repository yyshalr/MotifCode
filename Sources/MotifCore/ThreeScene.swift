import Foundation

/// The adapter supplies temporary observation sites. They are excluded
/// from workspace text, asset transfer, save journals and export.
public struct ThreeProgram: Sendable, Codable, Equatable {
    public struct Site: Sendable, Codable, Equatable {
        public let file, kind, name: String
        public let start, end, line, column: Int
        public let independent: Bool
        public var location: SourceLocation {
            .init(file: file, start: start, end: end, line: line, column: column, label: name)
        }
    }
    public let sites: [String: Site]
    public let files: [String: String]
}

public struct ThreePresentation: Sendable, Codable, Equatable {
    public let serial: Int
    public let canvas: String
    public let reason, camera, scene, renderer, consumption: String?
    public let viewport, scissor: [Double]?
    public let width, height: Double?
    public let objects: [ThreeObject]?
}

public struct ThreeObject: Sendable, Codable, Equatable {
    public struct Effect: Sendable, Codable, Equatable {
        public let source, name: String
        public let clip: String?
        public let mode, blend, interp: Int
        public let endingStart, endingEnd: Int?
        public let time, duration, weight, speed: Double
        public let times, values: [Double]
    }
    public struct Mixer: Sendable, Codable, Equatable {
        public let tracks: [Effect]
        public let source: String?
        public let site, method: String
        public let time, input, scale: Double
    }
    public let token, kind, label: String
    public let camera, visible: Bool
    public let source, parent, material, materialKind, materialSource, texture, geometry: String?
    public let textureSize: [Double]?
    public let vertices: Int?
    public let order: String
    public let matrix, world, quaternion: [Double]
    public let projection: [Double]?
    public let values: [String: Double]
    public let mixers: [Mixer]
    public internal(set) var sceneSource, consumption, renderer, symbol, warning: String?
    public internal(set) var serial: Int?
    public var baseSource: String? { source.map { String($0.prefix(while: { $0 != "#" })) } }
}

extension LayerEngine {
    /// A canvas is the actual paint consumer. A Three object only receives a
    /// permanent key after a unique lexical construction and presentation.
    static func integrate(_ passes: [ThreePresentation], program: ThreeProgram, layers: inout [MotifLayer],
                          parents: inout [Int?], children: inout [Int?: [Int]], registry: inout PermanentIdentityRegistry) {
        var visited = Set<String>()
        for i in layers.indices where layers[i].tag.lowercased() == "canvas" {
            guard let pass = passes.first(where: { $0.canvas == layers[i].runtimeToken }) else { continue }
            layers[i].cameraWarning = pass.reason
            guard let objects = pass.objects, let top = pass.scene, let renderer = pass.renderer,
                  let consumer = pass.consumption, let location = program.sites[consumer],
                  let origin = objects.first(where: { $0.token == top })?.source,
                  let root = program.sites[origin], root.independent,
                  program.sites[renderer]?.independent == true else {
                layers[i].cameraWarning = pass.reason ?? "缺少实际场景与渲染器的来源"
                continue
            }
            let groups = Set(objects.compactMap(\.parent))
            let counts = Dictionary(grouping: objects.compactMap(\.source), by: { $0 }).mapValues(\.count)
            // The observer traverses parents before children. Append to the
            // same flat list used by DOM groups before locks and visibility.
            var indices: [String: Int] = [:]
            for var item in objects {
                guard visited.insert(item.token).inserted,
                      let index = item.parent == nil ? i : item.parent.flatMap({ indices[$0] }) else { continue }
                let parent = layers[index]
                let source = item.baseSource.flatMap { program.sites[$0] }
                let stable = source?.independent == true && item.source.flatMap { counts[$0] } == 1
                item.sceneSource = origin
                item.warning = pass.reason
                item.consumption = consumer
                item.renderer = renderer
                item.serial = pass.serial
                item.symbol = source?.name
                let symbol = source?.name ?? item.kind
                let title = item.label.isEmpty ? symbol : item.label == symbol ? symbol : "\(item.label) · \(symbol)"
                let key = ["three", renderer, origin, item.source ?? ""].joined(separator: "/")
                let permanent = stable ? registry.register(key: key, initialRepresentation: symbol) : item.token
                let mapping = SourceMapping(status: stable ? .exact : .unmapped, precision: stable ? .exact : .unmapped,
                    sourceKind: "three", locatable: source != nil, callsite: location.location,
                    definition: source?.location, reason: stable ? pass.reason : "仅能确认本次渲染的对象")
                let address = layerHierarchyAddress(prefix: parent.hierarchyAddress,
                    ordinal: (children[index]?.count ?? 0) + 1, dynamicParent: false)
                var layer = MotifLayer(id: "object-" + permanent, permanentId: permanent,
                    hierarchyAddress: address, label: title, kind: groups.contains(item.token) ? .group : .standalone,
                    stability: stable ? .semantic : .structural, parentId: parent.id, colorHue: parent.colorHue,
                    visible: item.visible, locked: false, mapping: mapping)
                layer.tag = item.kind
                layer.three = item
                layer.cameraWarning = pass.reason
                layer.runtimeToken = item.token
                indices[item.token] = layers.count
                children[index, default: []].append(layers.count)
                layers.append(layer)
                parents.append(index)
            }
        }
    }
}

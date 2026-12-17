import Foundation

public struct SourceLocation: Sendable, Codable, Hashable {
    public var file: String
    public var start: Int
    public var end: Int
    public var line: Int?
    public var column: Int?
    public var label: String?

    public init(
        file: String,
        start: Int,
        end: Int,
        line: Int? = nil,
        column: Int? = nil,
        label: String? = nil
    ) {
        self.file = file
        self.start = start
        self.end = end
        self.line = line
        self.column = column
        self.label = label
    }
}

public enum MappingPrecision: String, Sendable, Codable, Hashable {
    case exact
    case indirect
    case unmapped
}

public enum MappingStatus: String, Sendable, Codable, Hashable {
    case exact
    case callsiteOnly
    case definitionOnly
    case dynamicParent
    case unmapped
}

public enum FallbackTier: Int, Sendable, Codable, Hashable {
    case tagOrExpression = 1
    case callsite
    case definitionOrGenerator
    case shotFunction
    case verifiedFile
}

public struct SourceMapping: Sendable, Codable, Equatable {
    public var status: MappingStatus
    public var precision: MappingPrecision
    public var sourceKind: String?
    public var fallbackTier: FallbackTier?
    public var fallbackLabel: String?
    public var locatable: Bool
    public var callsite: SourceLocation?
    public var definition: SourceLocation?
    public var reason: String?

    public init(
        status: MappingStatus,
        precision: MappingPrecision,
        sourceKind: String? = nil,
        fallbackTier: FallbackTier? = nil,
        fallbackLabel: String? = nil,
        locatable: Bool = false,
        callsite: SourceLocation? = nil,
        definition: SourceLocation? = nil,
        reason: String? = nil
    ) {
        self.status = status
        self.precision = precision
        self.sourceKind = sourceKind
        self.fallbackTier = fallbackTier
        self.fallbackLabel = fallbackLabel
        self.locatable = locatable
        self.callsite = callsite
        self.definition = definition
        self.reason = reason
    }
}

public enum LayerKind: String, Sendable, Codable, Hashable {
    case standalone
    case group
    case dynamic
    case unverified
}

public enum LayerSemanticRole: String, Sendable, Codable, Hashable {
    case independent
    case definitionInstance
    case compositeGroup
    case dynamicCollection
    case groupChild

    public var displayName: String {
        switch self {
        case .independent: "独立对象"
        case .definitionInstance: "公共定义实例"
        case .compositeGroup: "组合对象"
        case .dynamicCollection: "动态生成集合"
        case .groupChild: "编组子图层"
        }
    }
}

public enum LayerBlendMode: String, CaseIterable, Sendable, Codable, Hashable {
    case passThrough, normal, multiply, screen, overlay, darken, lighten
    case colorDodge, colorBurn, hardLight, softLight, difference, exclusion
    case hue, saturation, color, luminosity

    public var cssValue: String {
        switch self {
        case .passThrough: "normal"
        case .colorDodge: "color-dodge"
        case .colorBurn: "color-burn"
        case .hardLight: "hard-light"
        case .softLight: "soft-light"
        default: rawValue
        }
    }

    public var displayName: String {
        switch self {
        case .passThrough: "穿透"
        case .normal: "正常"
        case .multiply: "正片叠底"
        case .screen: "滤色"
        case .overlay: "叠加"
        case .darken: "变暗"
        case .lighten: "变亮"
        case .colorDodge: "颜色减淡"
        case .colorBurn: "颜色加深"
        case .hardLight: "强光"
        case .softLight: "柔光"
        case .difference: "差值"
        case .exclusion: "排除"
        case .hue: "色相"
        case .saturation: "饱和度"
        case .color: "颜色"
        case .luminosity: "明度"
        }
    }

    public var requiresIsolation: Bool { self != .passThrough }

    public static func parse(_ raw: String?) -> LayerBlendMode {
        raw.flatMap(recognized) ?? .normal
    }

    public static func recognized(_ raw: String) -> LayerBlendMode? {
        let key = raw.lowercased().filter { !$0.isWhitespace && !"-_()".contains($0) }
        return allCases.first { $0.rawValue.lowercased() == key }
    }
}

public enum LayerLabelColor: String, CaseIterable, Sendable, Codable, Hashable {
    case none, red, orange, yellow, green, seafoam, blue, indigo, magenta, fuchsia, violet, gray

    // PhotoCraft layer-panel swatches, covered by the MIT notice in LayerTreeOperations.swift.
    public var hexColor: String? {
        switch self {
        case .none: nil
        case .red: "#FC5D5B"
        case .orange: "#F79744"
        case .yellow: "#DCD64B"
        case .green: "#85DC6A"
        case .seafoam: "#1C8488"
        case .blue: "#78ADF6"
        case .indigo: "#544BE7"
        case .magenta: "#CC1A7E"
        case .fuchsia: "#B014C0"
        case .violet: "#9176D5"
        case .gray: "#9C9C9C"
        }
    }
}

public struct LayerLocks: Sendable, Codable, Hashable {
    public var position: Bool
    public var content: Bool
    public var all: Bool

    public init(position: Bool = false, content: Bool = false, all: Bool = false) {
        self.position = position
        self.content = content
        self.all = all
    }

    public var any: Bool { position || content || all }

    public func union(_ other: LayerLocks) -> LayerLocks {
        LayerLocks(position: position || other.position, content: content || other.content, all: all || other.all)
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            position: try values.decodeIfPresent(Bool.self, forKey: .position) ?? false,
            content: try values.decodeIfPresent(Bool.self, forKey: .content) ?? false,
            all: try values.decodeIfPresent(Bool.self, forKey: .all) ?? false
        )
    }
}

public struct LayerCompositing: Sendable, Codable, Equatable {
    public var opacity: Double {
        didSet { opacity = Self.clamp(opacity) }
    }
    public var blendMode: LayerBlendMode
    public var maskRef: String?
    public var clipPathRef: String?
    public var sourceBacked: Bool

    public init(
        opacity: Double = 1, blendMode: LayerBlendMode = .normal, maskRef: String? = nil,
        clipPathRef: String? = nil, sourceBacked: Bool = true
    ) {
        self.opacity = Self.clamp(opacity)
        self.blendMode = blendMode
        self.maskRef = maskRef
        self.clipPathRef = clipPathRef
        self.sourceBacked = sourceBacked
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            opacity: try values.decodeIfPresent(Double.self, forKey: .opacity) ?? 1,
            blendMode: try values.decodeIfPresent(LayerBlendMode.self, forKey: .blendMode) ?? .normal,
            maskRef: try values.decodeIfPresent(String.self, forKey: .maskRef),
            clipPathRef: try values.decodeIfPresent(String.self, forKey: .clipPathRef),
            sourceBacked: try values.decodeIfPresent(Bool.self, forKey: .sourceBacked) ?? true
        )
    }

    private static func clamp(_ opacity: Double) -> Double {
        opacity.isNaN ? 1 : min(max(opacity, 0), 1)
    }
}

public enum IdentityStability: String, Sendable, Codable, Hashable {
    case explicit
    case semantic
    case structural
}

public struct StageViewBox: Sendable, Codable, Equatable {
    public let x: Double
    public let y: Double
    public let w: Double
    public let h: Double

    public init(x: Double, y: Double, w: Double, h: Double) {
        self.x = x
        self.y = y
        self.w = w
        self.h = h
    }

    public func insertionRect(x: Double? = nil, y: Double? = nil, width: Double? = nil, height: Double? = nil) -> LayerRect {
        let width = width ?? w * 0.24, height = height ?? h * 0.24
        let left = x ?? self.x + (w - width) / 2, top = y ?? self.y + (h - height) / 2
        return LayerRect(x: left, y: top, width: width, height: height, pivotX: left + width / 2, pivotY: top + height / 2)
    }
}

public struct LayerRect: Sendable, Codable, Hashable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double
    public var pivotX: Double
    public var pivotY: Double

    public init(x: Double, y: Double, width: Double, height: Double, pivotX: Double, pivotY: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.pivotX = pivotX
        self.pivotY = pivotY
    }
}

public struct MotifLayer: Sendable, Codable, Equatable, Identifiable {
    public var isHTML: Bool { namespaceURI == "http://www.w3.org/1999/xhtml" }
    public var id: String
    public var permanentId: String
    public var hierarchyAddress: String
    public var domId: String?
    public var label: String
    public var kind: LayerKind
    public var stability: IdentityStability
    /// Structural handles can address a live node, but cannot identify a future node.
    public var persistentIdentity: String? { stability == .structural ? nil : permanentId }
    public var parentId: String?
    public var children: [MotifLayer]
    public var dynamicCount: Int?
    public var rect: LayerRect?
    public var colorHue: Double
    public var tag: String
    public var selfVisible: Bool
    public var visible: Bool
    public var selfLocked: Bool
    public var locked: Bool
    public var solo: Bool
    public var mapping: SourceMapping
    public var semanticRole: LayerSemanticRole
    public var compositing: LayerCompositing
    public var locks: LayerLocks
    public var inheritedLocks: LayerLocks?
    public var labelColor: LayerLabelColor
    public var elementPath: [Int]?
    public var svgWorldMatrix: [Double]?
    public var svgParentMatrix: [Double]?
    public var svgAttrs: [String: String]?
    public var renderedVisible: Bool?
    /// Bound to the WebKit Node object. Never a persistent or address-based identifier.
    public var namespaceURI: String?
    public var runtimeToken: String?
    public var bindingOrigin: BridgeRuntimeOrigin?
    public var computedStyles: [String: String]
    public var matchedStyles: [String: String]
    public var runtimeAnimations: [RuntimeAnimation]
    public var runtimeSMIL: [RuntimeSMIL]?
    public var three: ThreeObject?
    public var cameraWarning: String?

    public init(
        id: String, permanentId: String, hierarchyAddress: String, domId: String? = nil,
        label: String, kind: LayerKind, stability: IdentityStability, parentId: String? = nil,
        children: [MotifLayer] = [], dynamicCount: Int? = nil, rect: LayerRect? = nil, colorHue: Double = 0,
        visible: Bool = true, locked: Bool = false, solo: Bool = false, mapping: SourceMapping
    ) {
        self.init(
            id: id, permanentId: permanentId, hierarchyAddress: hierarchyAddress, domId: domId,
            label: label, kind: kind, stability: stability, parentId: parentId, children: children,
            dynamicCount: dynamicCount, rect: rect, colorHue: colorHue, visible: visible, locked: locked,
            solo: solo, mapping: mapping, semanticRole: .independent
        )
    }

    public init(
        id: String,
        permanentId: String,
        hierarchyAddress: String,
        domId: String? = nil,
        label: String,
        kind: LayerKind,
        stability: IdentityStability,
        parentId: String? = nil,
        children: [MotifLayer] = [],
        dynamicCount: Int? = nil,
        rect: LayerRect? = nil,
        colorHue: Double = 0,
        visible: Bool = true,
        locked: Bool = false,
        solo: Bool = false,
        mapping: SourceMapping,
        semanticRole: LayerSemanticRole = .independent,
        compositing: LayerCompositing = LayerCompositing(),
        locks: LayerLocks = LayerLocks(),
        labelColor: LayerLabelColor = .none,
        tag: String = "g",
        selfVisible: Bool? = nil,
        selfLocked: Bool? = nil,
        elementPath: [Int]? = nil,
        svgWorldMatrix: [Double]? = nil,
        svgParentMatrix: [Double]? = nil,
        svgAttrs: [String: String]? = nil,
        renderedVisible: Bool? = nil,
        namespaceURI: String? = nil,
        runtimeToken: String? = nil,
        bindingOrigin: BridgeRuntimeOrigin? = nil,
        computedStyles: [String: String] = [:],
        matchedStyles: [String: String] = [:],
        runtimeAnimations: [RuntimeAnimation] = [],
        runtimeSMIL: [RuntimeSMIL]? = nil
    ) {
        self.id = id
        self.permanentId = permanentId
        self.hierarchyAddress = hierarchyAddress
        self.domId = domId
        self.label = label
        self.kind = kind
        self.stability = stability
        self.parentId = parentId
        self.children = children
        self.dynamicCount = dynamicCount
        self.rect = rect
        self.colorHue = colorHue
        self.tag = tag
        self.selfVisible = selfVisible ?? visible
        self.visible = visible
        self.selfLocked = selfLocked ?? locked
        self.locked = locked
        self.solo = solo
        self.mapping = mapping
        self.semanticRole = semanticRole
        self.compositing = compositing
        self.locks = locks
        self.labelColor = labelColor
        self.elementPath = elementPath
        self.svgWorldMatrix = svgWorldMatrix
        self.svgParentMatrix = svgParentMatrix
        self.svgAttrs = svgAttrs
        self.renderedVisible = renderedVisible
        self.namespaceURI = namespaceURI
        self.runtimeToken = runtimeToken
        self.bindingOrigin = bindingOrigin
        self.computedStyles = computedStyles
        self.matchedStyles = matchedStyles
        self.runtimeAnimations = runtimeAnimations
        self.runtimeSMIL = runtimeSMIL
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try values.decode(String.self, forKey: .id),
            permanentId: try values.decode(String.self, forKey: .permanentId),
            hierarchyAddress: try values.decode(String.self, forKey: .hierarchyAddress),
            domId: try values.decodeIfPresent(String.self, forKey: .domId),
            label: try values.decode(String.self, forKey: .label),
            kind: try values.decode(LayerKind.self, forKey: .kind),
            stability: try values.decode(IdentityStability.self, forKey: .stability),
            parentId: try values.decodeIfPresent(String.self, forKey: .parentId),
            children: try values.decode([MotifLayer].self, forKey: .children),
            dynamicCount: try values.decodeIfPresent(Int.self, forKey: .dynamicCount),
            rect: try values.decodeIfPresent(LayerRect.self, forKey: .rect),
            colorHue: try values.decode(Double.self, forKey: .colorHue),
            visible: try values.decodeIfPresent(Bool.self, forKey: .visible) ?? true,
            locked: try values.decodeIfPresent(Bool.self, forKey: .locked) ?? false,
            solo: try values.decode(Bool.self, forKey: .solo),
            mapping: try values.decode(SourceMapping.self, forKey: .mapping),
            semanticRole: try values.decodeIfPresent(LayerSemanticRole.self, forKey: .semanticRole) ?? .independent,
            compositing: try values.decodeIfPresent(LayerCompositing.self, forKey: .compositing) ?? LayerCompositing(),
            locks: try values.decodeIfPresent(LayerLocks.self, forKey: .locks) ?? LayerLocks(),
            labelColor: try values.decodeIfPresent(LayerLabelColor.self, forKey: .labelColor) ?? .none,
            tag: try values.decodeIfPresent(String.self, forKey: .tag) ?? "g",
            selfVisible: try values.decodeIfPresent(Bool.self, forKey: .selfVisible),
            selfLocked: try values.decodeIfPresent(Bool.self, forKey: .selfLocked),
            elementPath: try values.decodeIfPresent([Int].self, forKey: .elementPath),
            svgWorldMatrix: try values.decodeIfPresent([Double].self, forKey: .svgWorldMatrix),
            svgParentMatrix: try values.decodeIfPresent([Double].self, forKey: .svgParentMatrix),
            svgAttrs: try values.decodeIfPresent([String: String].self, forKey: .svgAttrs),
            renderedVisible: try values.decodeIfPresent(Bool.self, forKey: .renderedVisible),
            namespaceURI: try values.decodeIfPresent(String.self, forKey: .namespaceURI),
            runtimeToken: try values.decodeIfPresent(String.self, forKey: .runtimeToken),
            bindingOrigin: try values.decodeIfPresent(BridgeRuntimeOrigin.self, forKey: .bindingOrigin),
            computedStyles: try values.decodeIfPresent([String: String].self, forKey: .computedStyles) ?? [:],
            matchedStyles: try values.decodeIfPresent([String: String].self, forKey: .matchedStyles) ?? [:],
            runtimeAnimations: try values.decodeIfPresent([RuntimeAnimation].self, forKey: .runtimeAnimations) ?? [],
            runtimeSMIL: try values.decodeIfPresent([RuntimeSMIL].self, forKey: .runtimeSMIL)
        )
    }
}

public struct LayerVisibilityRenderPlan: Sendable, Codable, Equatable {
    public var effectiveVisibleById: [String: Bool]
    public var hiddenTokens: [String] = []
    public var soloTokens: [String] = []
}

public enum EditScopeKind: String, Sendable, Codable, Hashable {
    case instance
    case generator
    case definition
    case unmapped
}

public enum EditScopeChoice: String, Sendable, Codable, Hashable {
    case local
    case generator
    case global
}

public struct EditScopeInfo: Sendable, Codable, Equatable {
    public var scopeKind: EditScopeKind
    public var canLocal: Bool
    public var canGenerator: Bool
    public var canGlobal: Bool
    public var requiresChoice: Bool
    public var affectedObjects: [String]
    public var generatorObjects: [String]?
    public var affectedIntervals: [BridgeValidationPlan.Window]
    public var definitionFile: String?
    public var callsiteFile: String?
    public var reason: String?

    public init(
        scopeKind: EditScopeKind,
        canLocal: Bool = false,
        canGenerator: Bool = false,
        canGlobal: Bool = false,
        requiresChoice: Bool = false,
        affectedObjects: [String] = [],
        generatorObjects: [String]? = nil,
        affectedIntervals: [BridgeValidationPlan.Window] = [],
        definitionFile: String? = nil,
        callsiteFile: String? = nil,
        reason: String? = nil
    ) {
        self.scopeKind = scopeKind
        self.canLocal = canLocal
        self.canGenerator = canGenerator
        self.canGlobal = canGlobal
        self.requiresChoice = requiresChoice
        self.affectedObjects = affectedObjects
        self.generatorObjects = generatorObjects
        self.affectedIntervals = affectedIntervals
        self.definitionFile = definitionFile
        self.callsiteFile = callsiteFile
        self.reason = reason
    }

    private enum LegacyKey: String, CodingKey { case summary }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let legacy = try decoder.container(keyedBy: LegacyKey.self)
        self.init(
            scopeKind: try values.decode(EditScopeKind.self, forKey: .scopeKind),
            canLocal: try values.decode(Bool.self, forKey: .canLocal),
            canGenerator: try values.decode(Bool.self, forKey: .canGenerator),
            canGlobal: try values.decode(Bool.self, forKey: .canGlobal),
            requiresChoice: try values.decode(Bool.self, forKey: .requiresChoice),
            affectedObjects: try values.decode([String].self, forKey: .affectedObjects),
            generatorObjects: try values.decodeIfPresent([String].self, forKey: .generatorObjects),
            affectedIntervals: try values.decodeIfPresent([BridgeValidationPlan.Window].self, forKey: .affectedIntervals) ?? [],
            definitionFile: try values.decodeIfPresent(String.self, forKey: .definitionFile),
            callsiteFile: try values.decodeIfPresent(String.self, forKey: .callsiteFile),
            reason: try values.decodeIfPresent(String.self, forKey: .reason)
                ?? legacy.decodeIfPresent(String.self, forKey: .summary)
        )
    }
}

public struct TransformDelta: Sendable, Codable, Equatable {
    public var dx: Double
    public var dy: Double
    public var scaleX: Double
    public var scaleY: Double
    /// Rotation in degrees, matching the source transform protocol.
    public var rotation: Double
    public var pivotX: Double?
    public var pivotY: Double?

    public init(
        dx: Double = 0,
        dy: Double = 0,
        scaleX: Double = 1,
        scaleY: Double = 1,
        rotation: Double = 0,
        pivotX: Double? = nil,
        pivotY: Double? = nil
    ) {
        self.dx = dx
        self.dy = dy
        self.scaleX = scaleX
        self.scaleY = scaleY
        self.rotation = rotation
        self.pivotX = pivotX
        self.pivotY = pivotY
    }
}

public enum SVGPathCommand: String, Sendable, Codable, Hashable {
    case move = "M"
    case line = "L"
    case cubic = "C"
    case quadratic = "Q"
    case close = "Z"
}

public struct SVGPathAnchor: Sendable, Codable, Equatable, Identifiable {
    public var index: Int
    public var command: SVGPathCommand
    public var x: Double
    public var y: Double
    public var c1x: Double?
    public var c1y: Double?
    public var c2x: Double?
    public var c2y: Double?
    public var qx: Double?
    public var qy: Double?

    public init(
        index: Int,
        command: SVGPathCommand,
        x: Double,
        y: Double,
        c1x: Double? = nil,
        c1y: Double? = nil,
        c2x: Double? = nil,
        c2y: Double? = nil,
        qx: Double? = nil,
        qy: Double? = nil
    ) {
        self.index = index
        self.command = command
        self.x = x
        self.y = y
        self.c1x = c1x
        self.c1y = c1y
        self.c2x = c2x
        self.c2y = c2y
        self.qx = qx
        self.qy = qy
    }

    public var id: Int { index }
}

public struct EditableLiteralProperty: Sendable, Codable, Equatable, Identifiable {
    public var id: String
    public var objectId: String?
    public var name: String
    public var kind: String
    public var value: String
    public var raw: String
    public var unit: String
    public var min: Double?
    public var max: Double?
    public var step: Double?
    public var file: String
    public var start: Int
    public var end: Int
    public var editable: Bool
    public var confirmShared: Bool

    public init(
        id: String,
        objectId: String? = nil,
        name: String,
        kind: String,
        value: String,
        raw: String,
        unit: String = "",
        min: Double? = nil,
        max: Double? = nil,
        step: Double? = nil,
        file: String,
        start: Int,
        end: Int,
        editable: Bool = true,
        confirmShared: Bool = false
    ) {
        self.id = id
        self.objectId = objectId
        self.name = name
        self.kind = kind
        self.value = value
        self.raw = raw
        self.unit = unit
        self.min = min
        self.max = max
        self.step = step
        self.file = file
        self.start = start
        self.end = end
        self.editable = editable
        self.confirmShared = confirmShared
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let value = try values.decode(String.self, forKey: .value)
        self.init(
            id: try values.decode(String.self, forKey: .id),
            objectId: try values.decodeIfPresent(String.self, forKey: .objectId),
            name: try values.decode(String.self, forKey: .name),
            kind: try values.decode(String.self, forKey: .kind),
            value: value,
            raw: try values.decodeIfPresent(String.self, forKey: .raw) ?? value,
            unit: try values.decode(String.self, forKey: .unit),
            min: try values.decodeIfPresent(Double.self, forKey: .min),
            max: try values.decodeIfPresent(Double.self, forKey: .max),
            step: try values.decodeIfPresent(Double.self, forKey: .step),
            file: try values.decode(String.self, forKey: .file),
            start: try values.decode(Int.self, forKey: .start),
            end: try values.decode(Int.self, forKey: .end),
            editable: try values.decode(Bool.self, forKey: .editable),
            confirmShared: try values.decode(Bool.self, forKey: .confirmShared)
        )
    }
}

/// A time choice is orthogonal to the instance / generator / shared source choice.
/// A missing or invalid local target cannot become a whole-instance request.
public struct EditTimeTarget: Sendable, Codable, Equatable {
    public enum Kind: String, Codable, Sendable { case instance, window, cue }
    public let kind: Kind
    public let start: Double?
    public let end: Double?
    public let id: String?

    public static let instance = Self(kind: .instance, start: nil, end: nil, id: nil)
    public static func window(_ start: Double, _ end: Double) -> Self {
        Self(kind: .window, start: start, end: end, id: nil)
    }
    public static func cue(_ id: String? = nil) -> Self {
        Self(kind: .cue, start: nil, end: nil, id: id)
    }
}

public struct AuthorCue: Sendable, Codable, Equatable, Identifiable {
    public var id: String
    public var label: String
    public var start: Double
    public var end: Double
    public var colorHex: String

    public init(
        id: String,
        label: String,
        start: Double,
        end: Double,
        colorHex: String
    ) {
        self.id = id
        self.label = label
        self.start = start
        self.end = end
        self.colorHex = colorHex
    }
}

public enum MarkerKind: String, Sendable, Codable, Hashable {
    case beat
    case lyric
    case section
}

public struct TimelineMarker: Sendable, Codable, Equatable, Identifiable {
    public var id: String
    public var time: Double
    public var endTime: Double?
    public var label: String
    public var kind: MarkerKind

    public init(id: String, time: Double, endTime: Double? = nil, label: String, kind: MarkerKind) {
        self.id = id
        self.time = time
        self.endTime = endTime
        self.label = label
        self.kind = kind
    }
}

public struct CurveKeyframe: Sendable, Codable, Equatable, Identifiable {
    public var id: String
    public var time: Double
    public var value: Double
    public var easing: CubicBezier

    public init(id: String, time: Double, value: Double, easing: CubicBezier = .linear) {
        self.id = id
        self.time = time
        self.value = value
        self.easing = easing
    }
}

public struct CubicBezier: Sendable, Codable, Equatable {
    public var p1x: Double
    public var p1y: Double
    public var p2x: Double
    public var p2y: Double

    public init(p1x: Double, p1y: Double, p2x: Double, p2y: Double) {
        self.p1x = p1x
        self.p1y = p1y
        self.p2x = p2x
        self.p2y = p2y
    }

    public static let linear = Self(p1x: 0, p1y: 0, p2x: 1, p2y: 1)
    public static let ease = Self(p1x: 0.25, p1y: 0.1, p2x: 0.25, p2y: 1)
    public static let easeIn = Self(p1x: 0.42, p1y: 0, p2x: 1, p2y: 1)
    public static let easeOut = Self(p1x: 0, p1y: 0, p2x: 0.58, p2y: 1)
    public static let easeInOut = Self(p1x: 0.42, p1y: 0, p2x: 0.58, p2y: 1)
}

public struct CurveTrack: Sendable, Codable, Equatable, Identifiable {
    public var id: String
    public var objectId: String
    public var property: String
    public var colorHex: String
    public var keyframes: [CurveKeyframe]

    public init(
        id: String,
        objectId: String,
        property: String,
        colorHex: String,
        keyframes: [CurveKeyframe]
    ) {
        self.id = id
        self.objectId = objectId
        self.property = property
        self.colorHex = colorHex
        self.keyframes = keyframes
    }
}

public struct FileDiffItem: Sendable, Codable, Equatable, Identifiable {
    public var id: String
    public var file: String
    public var unifiedDiff: String

    public init(id: String, file: String, unifiedDiff: String) {
        self.id = id
        self.file = file
        self.unifiedDiff = unifiedDiff
    }
}

public struct OriginEntry: Sendable, Codable, Equatable, Identifiable {
    public var index: Int
    public var file: String
    public var start: Int
    public var end: Int
    public var line: Int
    public var column: Int
    public var tag: String?
    public var idAttr: String?
    public var fnStart: Int?
    public var fnEnd: Int?
    public var fnName: String?
    public var fnLine: Int?
    public var inLoop: Bool?
    public var stableKey: String?
    public var generatorKey: String?

    public init(
        index: Int,
        file: String,
        start: Int,
        end: Int,
        line: Int,
        column: Int,
        tag: String? = nil,
        idAttr: String? = nil,
        fnStart: Int? = nil,
        fnEnd: Int? = nil,
        fnName: String? = nil,
        fnLine: Int? = nil,
        inLoop: Bool? = nil,
        stableKey: String? = nil,
        generatorKey: String? = nil
    ) {
        self.index = index
        self.file = file
        self.start = start
        self.end = end
        self.line = line
        self.column = column
        self.tag = tag
        self.idAttr = idAttr
        self.fnStart = fnStart
        self.fnEnd = fnEnd
        self.fnName = fnName
        self.fnLine = fnLine
        self.inLoop = inLoop
        self.stableKey = stableKey
        self.generatorKey = generatorKey
    }

    public var id: Int { index }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        // The original tracer stores the DOM origin index as the array position.
        let index = try values.decodeIfPresent(Int.self, forKey: .index) ?? decoder.codingPath.last?.intValue
        guard let index else {
            throw DecodingError.keyNotFound(
                CodingKeys.index, .init(codingPath: decoder.codingPath, debugDescription: "Missing origin index")
            )
        }
        self.init(
            index: index,
            file: try values.decode(String.self, forKey: .file),
            start: try values.decode(Int.self, forKey: .start),
            end: try values.decode(Int.self, forKey: .end),
            line: try values.decode(Int.self, forKey: .line),
            column: try values.decode(Int.self, forKey: .column),
            tag: try values.decodeIfPresent(String.self, forKey: .tag),
            idAttr: try values.decodeIfPresent(String.self, forKey: .idAttr),
            fnStart: try values.decodeIfPresent(Int.self, forKey: .fnStart),
            fnEnd: try values.decodeIfPresent(Int.self, forKey: .fnEnd),
            fnName: try values.decodeIfPresent(String.self, forKey: .fnName),
            fnLine: try values.decodeIfPresent(Int.self, forKey: .fnLine),
            inLoop: try values.decodeIfPresent(Bool.self, forKey: .inLoop),
            stableKey: try values.decodeIfPresent(String.self, forKey: .stableKey),
            generatorKey: try values.decodeIfPresent(String.self, forKey: .generatorKey)
        )
    }
}

public struct RuntimeDOMLayerInput: Sendable, Codable, Equatable {
    public var domId: String?
    public var tag: String
    public var label: String
    public var parentDomId: String?
    public var motifId: String?
    public var dataLayer: String?
    public var dataGroup: String?
    public var dataCharacter: String?
    public var dataCamera: String?
    public var originIndex: Int?
    public var textContent: String?
    public var patternIds: [String]
    public var rect: LayerRect?
    public var dynamicCount: Int?
    public var children: [RuntimeDOMLayerInput]
    public var opacity: Double?
    public var blendMode: String?
    public var maskRef: String?
    public var clipPathRef: String?
    public var isCameraWrapper: Bool
    public var elementPath: [Int]?
    public var svgWorldMatrix: [Double]?
    public var svgParentMatrix: [Double]?
    public var svgAttrs: [String: String]?
    public var dataMotionId: String?
    public var dataTrack: String?
    public var renderedVisible: Bool?
    /// Bound to the WebKit Node object. Never a persistent or address-based identifier.
    public var namespaceURI: String?
    public var runtimeToken: String?
    public var bindingOrigin: BridgeRuntimeOrigin?
    public var computedStyles: [String: String]
    public var matchedStyles: [String: String]
    public var runtimeAnimations: [RuntimeAnimation]
    public var runtimeSMIL: [RuntimeSMIL]?

    public init(
        domId: String? = nil, tag: String, label: String, parentDomId: String? = nil, motifId: String? = nil,
        dataLayer: String? = nil, dataGroup: String? = nil, dataCharacter: String? = nil, dataCamera: String? = nil,
        originIndex: Int? = nil, textContent: String? = nil, patternIds: [String] = [], rect: LayerRect? = nil,
        dynamicCount: Int? = nil, children: [RuntimeDOMLayerInput] = []
    ) {
        self.init(
            domId: domId, tag: tag, label: label, parentDomId: parentDomId, motifId: motifId, dataLayer: dataLayer,
            dataGroup: dataGroup, dataCharacter: dataCharacter, dataCamera: dataCamera, originIndex: originIndex,
            textContent: textContent, patternIds: patternIds, rect: rect, dynamicCount: dynamicCount,
            children: children, isCameraWrapper: false
        )
    }

    public init(
        domId: String? = nil,
        tag: String,
        label: String,
        parentDomId: String? = nil,
        motifId: String? = nil,
        dataLayer: String? = nil,
        dataGroup: String? = nil,
        dataCharacter: String? = nil,
        dataCamera: String? = nil,
        originIndex: Int? = nil,
        textContent: String? = nil,
        patternIds: [String] = [],
        rect: LayerRect? = nil,
        dynamicCount: Int? = nil,
        children: [RuntimeDOMLayerInput] = [],
        opacity: Double? = nil,
        blendMode: String? = nil,
        maskRef: String? = nil,
        clipPathRef: String? = nil,
        isCameraWrapper: Bool = false,
        elementPath: [Int]? = nil,
        svgWorldMatrix: [Double]? = nil,
        svgParentMatrix: [Double]? = nil,
        svgAttrs: [String: String]? = nil,
        dataMotionId: String? = nil,
        dataTrack: String? = nil,
        renderedVisible: Bool? = nil,
        namespaceURI: String? = nil,
        runtimeToken: String? = nil,
        bindingOrigin: BridgeRuntimeOrigin? = nil,
        computedStyles: [String: String] = [:],
        matchedStyles: [String: String] = [:],
        runtimeAnimations: [RuntimeAnimation] = [],
        runtimeSMIL: [RuntimeSMIL]? = nil
    ) {
        self.domId = domId
        self.tag = tag
        self.label = label
        self.parentDomId = parentDomId
        self.motifId = motifId
        self.dataLayer = dataLayer
        self.dataGroup = dataGroup
        self.dataCharacter = dataCharacter
        self.dataCamera = dataCamera
        self.originIndex = originIndex
        self.textContent = textContent
        self.patternIds = patternIds
        self.rect = rect
        self.dynamicCount = dynamicCount
        self.children = children
        self.opacity = opacity
        self.blendMode = blendMode
        self.maskRef = maskRef
        self.clipPathRef = clipPathRef
        self.isCameraWrapper = isCameraWrapper
        self.elementPath = elementPath
        self.svgWorldMatrix = svgWorldMatrix
        self.svgParentMatrix = svgParentMatrix
        self.svgAttrs = svgAttrs
        self.dataMotionId = dataMotionId
        self.dataTrack = dataTrack
        self.renderedVisible = renderedVisible
        self.namespaceURI = namespaceURI
        self.runtimeToken = runtimeToken
        self.bindingOrigin = bindingOrigin
        self.computedStyles = computedStyles
        self.matchedStyles = matchedStyles
        self.runtimeAnimations = runtimeAnimations
        self.runtimeSMIL = runtimeSMIL
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            domId: try values.decodeIfPresent(String.self, forKey: .domId),
            tag: try values.decode(String.self, forKey: .tag),
            label: try values.decode(String.self, forKey: .label),
            parentDomId: try values.decodeIfPresent(String.self, forKey: .parentDomId),
            motifId: try values.decodeIfPresent(String.self, forKey: .motifId),
            dataLayer: try values.decodeIfPresent(String.self, forKey: .dataLayer),
            dataGroup: try values.decodeIfPresent(String.self, forKey: .dataGroup),
            dataCharacter: try values.decodeIfPresent(String.self, forKey: .dataCharacter),
            dataCamera: try values.decodeIfPresent(String.self, forKey: .dataCamera),
            originIndex: try values.decodeIfPresent(Int.self, forKey: .originIndex),
            textContent: try values.decodeIfPresent(String.self, forKey: .textContent),
            patternIds: try values.decode([String].self, forKey: .patternIds),
            rect: try values.decodeIfPresent(LayerRect.self, forKey: .rect),
            dynamicCount: try values.decodeIfPresent(Int.self, forKey: .dynamicCount),
            children: try values.decode([RuntimeDOMLayerInput].self, forKey: .children),
            opacity: try values.decodeIfPresent(Double.self, forKey: .opacity),
            blendMode: try values.decodeIfPresent(String.self, forKey: .blendMode),
            maskRef: try values.decodeIfPresent(String.self, forKey: .maskRef),
            clipPathRef: try values.decodeIfPresent(String.self, forKey: .clipPathRef),
            isCameraWrapper: try values.decodeIfPresent(Bool.self, forKey: .isCameraWrapper) ?? false,
            elementPath: try values.decodeIfPresent([Int].self, forKey: .elementPath),
            svgWorldMatrix: try values.decodeIfPresent([Double].self, forKey: .svgWorldMatrix),
            svgParentMatrix: try values.decodeIfPresent([Double].self, forKey: .svgParentMatrix),
            svgAttrs: try values.decodeIfPresent([String: String].self, forKey: .svgAttrs),
            dataMotionId: try values.decodeIfPresent(String.self, forKey: .dataMotionId),
            dataTrack: try values.decodeIfPresent(String.self, forKey: .dataTrack),
            renderedVisible: try values.decodeIfPresent(Bool.self, forKey: .renderedVisible),
            namespaceURI: try values.decodeIfPresent(String.self, forKey: .namespaceURI),
            runtimeToken: try values.decodeIfPresent(String.self, forKey: .runtimeToken),
            bindingOrigin: try values.decodeIfPresent(BridgeRuntimeOrigin.self, forKey: .bindingOrigin),
            computedStyles: try values.decodeIfPresent([String: String].self, forKey: .computedStyles) ?? [:],
            matchedStyles: try values.decodeIfPresent([String: String].self, forKey: .matchedStyles) ?? [:],
            runtimeAnimations: try values.decodeIfPresent([RuntimeAnimation].self, forKey: .runtimeAnimations) ?? [],
            runtimeSMIL: try values.decodeIfPresent([RuntimeSMIL].self, forKey: .runtimeSMIL)
        )
    }
}

public enum ExportFormat: String, Sendable, Codable, Hashable {
    case htmlReviewSingle
    case htmlReviewDir
    case pngSequence
    case mp4H264
    case mp4H265
    case movProRes422
    case movProRes422HQ
    case movProRes4444
    case movProRes4444XQ

    public var displayName: String {
        switch self {
        case .htmlReviewSingle: "HTML Review (Single File)"
        case .htmlReviewDir: "HTML Review (Directory)"
        case .pngSequence: "PNG Sequence"
        case .mp4H264: "MP4 · H.264 / AVC"
        case .mp4H265: "MP4 · H.265 / HEVC"
        case .movProRes422: "MOV · Apple ProRes 422"
        case .movProRes422HQ: "MOV · Apple ProRes 422 HQ"
        case .movProRes4444: "MOV · Apple ProRes 4444"
        case .movProRes4444XQ: "MOV · Apple ProRes 4444 XQ"
        }
    }

    public var fileExtension: String {
        switch self {
        case .htmlReviewSingle: "html"
        case .htmlReviewDir, .pngSequence: ""
        case .mp4H264, .mp4H265: "mp4"
        default: "mov"
        }
    }

    public var supportsAlpha: Bool {
        self == .pngSequence || self == .movProRes4444 || self == .movProRes4444XQ
    }

    public var isVideo: Bool { !isHTML && self != .pngSequence }
    public var isHTML: Bool { self == .htmlReviewSingle || self == .htmlReviewDir }
}

public struct RationalFPS: Sendable, Codable, Hashable {
    public var num: Int
    public var den: Int

    public init(num: Int, den: Int = 1) {
        self.num = num
        self.den = den
    }

    public static let fps23_976 = Self(num: 24_000, den: 1_001)
    public static let fps24 = Self(num: 24)
    public static let fps25 = Self(num: 25)
    public static let fps29_97 = Self(num: 30_000, den: 1_001)
    public static let fps30 = Self(num: 30)
    public static let fps50 = Self(num: 50)
    public static let fps59_94 = Self(num: 60_000, den: 1_001)
    public static let fps60 = Self(num: 60)
    public static let fps120 = Self(num: 120)

    public var value: Double { Double(num) / Double(den) }

    public var label: String {
        switch (num, den) {
        case (24_000, 1_001): "23.976"
        case (30_000, 1_001): "29.97"
        case (60_000, 1_001): "59.94"
        case (_, 1): String(num)
        default: "\(num)/\(den)"
        }
    }

    public func frameTime(index: Int, inTime: Double = 0) -> Double {
        inTime + Double(index) * Double(den) / Double(num)
    }

    public func frameCount(inTime: Double, outTime: Double) -> Int {
        guard num > 0, den > 0, outTime > inTime else { return 0 }
        let count = ((outTime - inTime) * Double(num) / Double(den)).rounded()
        guard let frames = Int(exactly: count) else { return 0 }
        return max(1, frames)
    }
}

public enum ExportRangeMode: String, Sendable, Codable, Hashable {
    case full
    case inOut
}

public struct ExportRequest: Sendable, Codable, Equatable {
    public static let dimensionRange = 16...16_384
    public var format: ExportFormat
    public var width: Int
    public var height: Int
    public var fps: RationalFPS
    public var rangeMode: ExportRangeMode
    public var inTime: Double
    public var outTime: Double
    public var outputURL: URL
    public var includeAlpha: Bool
    public var concurrency: Int
    public var keepFrames: Bool
    public var existingFramesDir: URL?
    public var audioURL: URL?
    public var audioOffsetSeconds: Double
    public var overwrite: Bool
    public var customFFmpegPath: String?

    public init(
        format: ExportFormat,
        width: Int,
        height: Int,
        fps: RationalFPS,
        rangeMode: ExportRangeMode = .full,
        inTime: Double = 0,
        outTime: Double,
        outputURL: URL,
        includeAlpha: Bool = false,
        concurrency: Int = 1,
        keepFrames: Bool = false,
        existingFramesDir: URL? = nil,
        audioURL: URL? = nil,
        audioOffsetSeconds: Double = 0,
        overwrite: Bool = false,
        customFFmpegPath: String? = nil
    ) {
        self.format = format
        self.width = width
        self.height = height
        self.fps = fps
        self.rangeMode = rangeMode
        self.inTime = inTime
        self.outTime = outTime
        self.outputURL = outputURL
        self.includeAlpha = includeAlpha
        self.concurrency = concurrency
        self.keepFrames = keepFrames
        self.existingFramesDir = existingFramesDir
        self.audioURL = audioURL
        self.audioOffsetSeconds = audioOffsetSeconds
        self.overwrite = overwrite
        self.customFFmpegPath = customFFmpegPath
    }
}

public struct ExportPreflightIssue: Sendable, Codable, Equatable {
    public var code: String
    public var message: String
    public var blocking: Bool

    public init(code: String, message: String, blocking: Bool) {
        self.code = code
        self.message = message
        self.blocking = blocking
    }
}

public struct ExportPreflightReport: Sendable, Codable, Equatable {
    public var ok: Bool
    public var ffmpegPath: String?
    public var ffprobePath: String?
    public var totalFrames: Int
    public var estimatedDuration: Double
    public var issues: [ExportPreflightIssue]

    public init(
        ok: Bool,
        ffmpegPath: String? = nil,
        ffprobePath: String? = nil,
        totalFrames: Int,
        estimatedDuration: Double,
        issues: [ExportPreflightIssue] = []
    ) {
        self.ok = ok
        self.ffmpegPath = ffmpegPath
        self.ffprobePath = ffprobePath
        self.totalFrames = totalFrames
        self.estimatedDuration = estimatedDuration
        self.issues = issues
    }
}

public struct ExportProgress: Sendable, Codable, Equatable {
    public var phase: String
    public var completedFrames: Int
    public var totalFrames: Int
    public var fps: Double
    public var etaSeconds: Double?
    public var fraction: Double

    public init(
        phase: String,
        completedFrames: Int,
        totalFrames: Int,
        fps: Double = 0,
        etaSeconds: Double? = nil,
        fraction: Double
    ) {
        self.phase = phase
        self.completedFrames = completedFrames
        self.totalFrames = totalFrames
        self.fps = fps
        self.etaSeconds = etaSeconds
        self.fraction = fraction
    }
}

public struct FFprobeVerification: Sendable, Codable, Equatable {
    public var valid: Bool
    public var codecName: String?
    public var codecTag: String?
    public var width: Int?
    public var height: Int?
    public var pixelFormat: String?
    public var hasAlpha: Bool
    public var duration: Double?
    public var frameRate: String?
    public var hasAudio: Bool
    public var audioCodec: String?
    public var fileSizeBytes: Int64
    public var errors: [String]

    public init(
        valid: Bool,
        codecName: String? = nil,
        codecTag: String? = nil,
        width: Int? = nil,
        height: Int? = nil,
        pixelFormat: String? = nil,
        hasAlpha: Bool = false,
        duration: Double? = nil,
        frameRate: String? = nil,
        hasAudio: Bool = false,
        audioCodec: String? = nil,
        fileSizeBytes: Int64 = 0,
        errors: [String] = []
    ) {
        self.valid = valid
        self.codecName = codecName
        self.codecTag = codecTag
        self.width = width
        self.height = height
        self.pixelFormat = pixelFormat
        self.hasAlpha = hasAlpha
        self.duration = duration
        self.frameRate = frameRate
        self.hasAudio = hasAudio
        self.audioCodec = audioCodec
        self.fileSizeBytes = fileSizeBytes
        self.errors = errors
    }
}

public struct ExportJobResult: Sendable, Codable, Equatable {
    public var status: String
    public var outputURL: URL
    public var totalFrames: Int
    public var renderDurationMs: Double
    public var encodeDurationMs: Double
    public var verification: FFprobeVerification?
    public var framesDirectory: URL?
    public var revision: String?
    public var warnings: [String]?

    public init(
        status: String,
        outputURL: URL,
        totalFrames: Int,
        renderDurationMs: Double,
        encodeDurationMs: Double,
        verification: FFprobeVerification? = nil,
        framesDirectory: URL? = nil,
        revision: String? = nil,
        warnings: [String]? = nil
    ) {
        self.status = status
        self.outputURL = outputURL
        self.totalFrames = totalFrames
        self.renderDurationMs = renderDurationMs
        self.encodeDurationMs = encodeDurationMs
        self.verification = verification
        self.framesDirectory = framesDirectory
        self.revision = revision
        self.warnings = warnings
    }
}

public enum DrawingToolKind: String, Sendable, Codable, CaseIterable, Hashable {
    case select, directSelect, pen, pencil, rectangle, ellipse, line, polygon, star, text

    public var displayName: String { metadata.name }
    public var sfSymbol: String { metadata.symbol }
    public var shortcutKey: String { metadata.key }

    private var metadata: (name: String, symbol: String, key: String) {
        switch self {
        case .select: ("Selection", "cursorarrow", "V")
        case .directSelect: ("Direct Selection", "cursorarrow.rays", "A")
        case .pen: ("Pen", "pencil.tip", "P")
        case .pencil: ("Pencil", "pencil", "N")
        case .rectangle: ("Rectangle", "rectangle", "M")
        case .ellipse: ("Ellipse", "ellipse", "L")
        case .line: ("Line", "line.diagonal", "\\")
        case .polygon: ("Polygon", "hexagon", "Y")
        case .star: ("Star", "star", "S")
        case .text: ("Text", "textformat", "T")
        }
    }
}

public enum VectorAnchorKind: String, Sendable, Codable, Hashable {
    case corner, smooth, symmetric
}

public enum VectorBooleanOp: String, Sendable, Codable, CaseIterable, Hashable {
    case unite, subtract, intersect, exclude

    public var displayName: String { rawValue.capitalized }
}

public struct VectorAppearance: Sendable, Codable, Equatable {
    public var fill: String?
    public var stroke: String?
    public var strokeWidth: Double?
    public var fillOpacity: Double?
    public var strokeOpacity: Double?
    public var strokeLineCap: String?
    public var strokeLineJoin: String?
    public var strokeDashArray: String?
    public var fillRule: String?
    public var opacity: Double?

    public init(
        fill: String? = nil, stroke: String? = nil, strokeWidth: Double? = nil, fillOpacity: Double? = nil,
        strokeOpacity: Double? = nil, strokeLineCap: String? = nil, strokeLineJoin: String? = nil,
        strokeDashArray: String? = nil, fillRule: String? = nil, opacity: Double? = nil
    ) {
        self.fill = fill
        self.stroke = stroke
        self.strokeWidth = strokeWidth
        self.fillOpacity = fillOpacity
        self.strokeOpacity = strokeOpacity
        self.strokeLineCap = strokeLineCap
        self.strokeLineJoin = strokeLineJoin
        self.strokeDashArray = strokeDashArray
        self.fillRule = fillRule
        self.opacity = opacity
    }

    public static let defaultShape = Self(fill: "#7966E9", stroke: "#4E3DC8", strokeWidth: 2, opacity: 1)
    public static let defaultStroke = Self(
        fill: "none", stroke: "#4E3DC8", strokeWidth: 3, strokeLineCap: "round", strokeLineJoin: "round"
    )
}

public struct VectorPoint2D: Sendable, Codable, Equatable, Hashable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }

    public static func + (lhs: Self, rhs: Self) -> Self { Self(x: lhs.x + rhs.x, y: lhs.y + rhs.y) }
    public static func - (lhs: Self, rhs: Self) -> Self { Self(x: lhs.x - rhs.x, y: lhs.y - rhs.y) }
    public static func * (lhs: Self, rhs: Double) -> Self { Self(x: lhs.x * rhs, y: lhs.y * rhs) }
    public static func * (lhs: Double, rhs: Self) -> Self { rhs * lhs }

    public func distance(to other: Self) -> Double { (self - other).length }
    public var length: Double { hypot(x, y) }
    public var cgPoint: CGPoint { CGPoint(x: x, y: y) }
}

public struct VectorNodeAnchor: Sendable, Codable, Equatable, Identifiable {
    public var id: String
    public var point: VectorPoint2D
    // Handles use absolute coordinates in the same space as point.
    public var handleIn: VectorPoint2D?
    public var handleOut: VectorPoint2D?
    public var kind: VectorAnchorKind

    public init(
        id: String = UUID().uuidString, point: VectorPoint2D, handleIn: VectorPoint2D? = nil,
        handleOut: VectorPoint2D? = nil, kind: VectorAnchorKind = .corner
    ) {
        self.id = id
        self.point = point
        self.handleIn = handleIn
        self.handleOut = handleOut
        self.kind = kind
    }
}

public struct VectorSubpath: Sendable, Codable, Equatable {
    public var anchors: [VectorNodeAnchor]
    public var closed: Bool

    public init(anchors: [VectorNodeAnchor] = [], closed: Bool = false) {
        self.anchors = anchors
        self.closed = closed
    }
}

public struct VectorPath: Sendable, Codable, Equatable {
    public var subpaths: [VectorSubpath]

    public init(subpaths: [VectorSubpath] = []) {
        self.subpaths = subpaths
    }
}

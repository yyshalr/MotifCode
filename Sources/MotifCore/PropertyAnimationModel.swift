import CryptoKit
import Foundation

public enum PropertyGenerationKind: String, Sendable, Codable, Equatable, CaseIterable {
    case staticLiteral, realKeyframes, mathExpression, customFunction, generatorOrLoop, sharedDefinition, mixedOrOpaque

    public var displayName: String {
        switch self {
        case .staticLiteral: "Static Literal"
        case .realKeyframes: "Keyframes"
        case .mathExpression: "Math Expression"
        case .customFunction: "Custom Function"
        case .generatorOrLoop: "Generator or Loop"
        case .sharedDefinition: "Shared Definition"
        case .mixedOrOpaque: "Mixed or Opaque"
        }
    }
}

public enum AnimationSourceMechanism: String, Sendable, Codable, Equatable, CaseIterable {
    case svgSMIL, cssKeyframes, waapi, jsKeyframes, threeKeyframes, procedural

    public var displayName: String {
        switch self {
        case .svgSMIL: "SVG SMIL"
        case .cssKeyframes: "CSS Keyframes"
        case .waapi: "Web Animations API"
        case .jsKeyframes: "JavaScript Keyframes"
        case .threeKeyframes: "Three.js"
        case .procedural: "Procedural"
        }
    }

    public var isRealKeyframeMechanism: Bool { self != .procedural }
}

public struct PropertyParamBinding: Sendable, Codable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var rawExpression: String
    public var evaluatedValue: String?
    public var editableLiteral: Bool
    public var sourceLocation: SourceLocation?

    public init(id: String, name: String, rawExpression: String, evaluatedValue: String? = nil,
                editableLiteral: Bool = false, sourceLocation: SourceLocation? = nil) {
        self.id = id
        self.name = name
        self.rawExpression = rawExpression
        self.evaluatedValue = evaluatedValue
        self.editableLiteral = editableLiteral
        self.sourceLocation = sourceLocation
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let name = try c.decode(String.self, forKey: .name)
        self.init(
            id: try c.decodeIfPresent(String.self, forKey: .id) ?? name,
            name: name,
            rawExpression: try c.decode(String.self, forKey: .rawExpression),
            evaluatedValue: try c.decodeIfPresent(String.self, forKey: .evaluatedValue),
            editableLiteral: try c.decodeIfPresent(Bool.self, forKey: .editableLiteral) ?? false,
            sourceLocation: try c.decodeIfPresent(SourceLocation.self, forKey: .sourceLocation)
        )
    }
}

public struct EditCapabilities: Sendable, Codable, Equatable {
    public var runtime = false
    public var modify = false
    public var createTrack = false
    public var editTrack = false
    public var persist = false
    public var confirmShared = false
    public struct RelativeTransform: Sendable, Codable, Equatable {
        public let translate: Bool
        public let scale: Bool
        public let rotate: Bool
        public let shared: Bool
    }
    public var relative: RelativeTransform?
    public var additiveTransform = false
    public var firstValue: String?
    public var generatorObjects: [String]?
    public init() {}
}

extension MotifLayer {
    public var runtimeOperable: Bool {
        runtimeToken != nil && !locked && visible
    }

    public var effectiveLocks: LayerLocks {
        locks.union(inheritedLocks ?? LayerLocks()).union(LayerLocks(all: locked))
    }

    public func isLocked(for key: String) -> Bool {
        let mask = effectiveLocks
        if mask.all { return true }
        switch key.split(separator: ".").first {
        case "transform", "translate", "rotate", "scale", "position", "rotation", "lookAt", "transform-origin", "left", "top", "right", "bottom", "x", "y", "cx", "cy", "x1", "y1", "x2", "y2":
            return mask.position
        default:
            return mask.content
        }
    }

    public var hasLockedDescendant: Bool {
        children.contains { $0.effectiveLocks.any || $0.hasLockedDescendant }
    }

    public func canOperate(_ key: String) -> Bool {
        runtimeOperable && !isLocked(for: key)
    }

    public func applyingLocks(to properties: [LayerPropertyDescriptor]) -> [LayerPropertyDescriptor] {
        guard effectiveLocks.any else { return properties }
        return properties.map { property in
            guard isLocked(for: property.propertyKey) else { return property }
            var copy = property
            copy.capabilities = EditCapabilities()
            copy.canDirectWrite = false
            copy.canExpressionWrite = false
            copy.reason = "此属性已由图层或父级锁定"
            return copy
        }
    }
}

/// Read-only evaluation of an expression, deliberately distinct from tracks
/// and stops. Values are sampled on a uniform grid in document seconds.
public struct ExpressionCalculation: Sendable, Codable, Equatable {
    public let time: Double
    public let value: Double
    public let start: Double
    public let end: Double
    public let samples: [Double]
}

public struct LayerPropertyDescriptor: Sendable, Codable, Equatable, Identifiable {
    public var id: String
    public var objectPermanentId: String
    public var instanceId: String
    public var propertyKey: String
    public var displayName: String
    public var category: String
    public var mechanism: PropertyGenerationKind
    public var animationMechanism: AnimationSourceMechanism?
    public var valueType: String
    public var currentValue: String
    public var expressionText: String?
    public var confirmedParams: [PropertyParamBinding]
    public var calculation: ExpressionCalculation?
    public var sourceLocation: SourceLocation?
    public var definitionLocation: SourceLocation?
    public var scopeKind: EditScopeKind
    public var affectedInstances: [String]
    public var affectedCount: Int?
    public var keyframeTrackId: String?
    public var capabilities = EditCapabilities()
    public var canDirectWrite: Bool
    public var canExpressionWrite: Bool
    public var reason: String?

    public init(
        id: String? = nil, objectPermanentId: String, instanceId: String, propertyKey: String,
        displayName: String? = nil, category: String = "", mechanism: PropertyGenerationKind = .mixedOrOpaque,
        animationMechanism: AnimationSourceMechanism? = nil, valueType: String = "", currentValue: String = "",
        expressionText: String? = nil, confirmedParams: [PropertyParamBinding] = [], sourceLocation: SourceLocation? = nil,
        definitionLocation: SourceLocation? = nil, scopeKind: EditScopeKind = .unmapped, affectedInstances: [String] = [],
        affectedCount: Int? = nil,
        keyframeTrackId: String? = nil, canDirectWrite: Bool = false, canExpressionWrite: Bool = false, reason: String? = nil
    ) {
        self.id = id ?? AnimationTrack.stableId(objectPermanentId: objectPermanentId, instanceId: instanceId, propertyKey: propertyKey)
        self.objectPermanentId = objectPermanentId
        self.instanceId = instanceId
        self.propertyKey = propertyKey
        self.displayName = displayName ?? propertyKey
        self.category = category
        self.mechanism = mechanism
        self.animationMechanism = animationMechanism
        self.valueType = valueType
        self.currentValue = currentValue
        self.expressionText = expressionText
        self.confirmedParams = confirmedParams
        self.sourceLocation = sourceLocation
        self.definitionLocation = definitionLocation
        self.scopeKind = scopeKind
        self.affectedInstances = affectedInstances
        self.affectedCount = affectedCount
        self.keyframeTrackId = keyframeTrackId
        self.canDirectWrite = canDirectWrite
        self.canExpressionWrite = canExpressionWrite
        self.reason = reason
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try c.decodeIfPresent(String.self, forKey: .id),
            objectPermanentId: try c.decode(String.self, forKey: .objectPermanentId),
            instanceId: try c.decode(String.self, forKey: .instanceId),
            propertyKey: try c.decode(String.self, forKey: .propertyKey),
            displayName: try c.decodeIfPresent(String.self, forKey: .displayName),
            category: try c.decodeIfPresent(String.self, forKey: .category) ?? "",
            mechanism: try c.decodeIfPresent(PropertyGenerationKind.self, forKey: .mechanism) ?? .mixedOrOpaque,
            animationMechanism: try c.decodeIfPresent(AnimationSourceMechanism.self, forKey: .animationMechanism),
            valueType: try c.decodeIfPresent(String.self, forKey: .valueType) ?? "",
            currentValue: try c.decodeIfPresent(String.self, forKey: .currentValue) ?? "",
            expressionText: try c.decodeIfPresent(String.self, forKey: .expressionText),
            confirmedParams: try c.decodeIfPresent([PropertyParamBinding].self, forKey: .confirmedParams) ?? [],
            sourceLocation: try c.decodeIfPresent(SourceLocation.self, forKey: .sourceLocation),
            definitionLocation: try c.decodeIfPresent(SourceLocation.self, forKey: .definitionLocation),
            scopeKind: try c.decodeIfPresent(EditScopeKind.self, forKey: .scopeKind) ?? .unmapped,
            affectedInstances: try c.decodeIfPresent([String].self, forKey: .affectedInstances) ?? [],
            affectedCount: try c.decodeIfPresent(Int.self, forKey: .affectedCount),
            keyframeTrackId: try c.decodeIfPresent(String.self, forKey: .keyframeTrackId),
            canDirectWrite: try c.decodeIfPresent(Bool.self, forKey: .canDirectWrite) ?? false,
            canExpressionWrite: try c.decodeIfPresent(Bool.self, forKey: .canExpressionWrite) ?? false,
            reason: try c.decodeIfPresent(String.self, forKey: .reason)
        )
        capabilities = try c.decodeIfPresent(EditCapabilities.self, forKey: .capabilities) ?? EditCapabilities()
        calculation = try c.decodeIfPresent(ExpressionCalculation.self, forKey: .calculation)
    }

    /// Build the text from the original ranges every time. Changing one
    /// number cannot shift the next range, including after a non-BMP comment.
    public func expression(replacing values: [String: String]) -> String? {
        guard canExpressionWrite, let sourceLocation, let text = expressionText,
              sourceLocation.end - sourceLocation.start == text.utf16.count else { return nil }
        var result = text, remaining = values, upper = text.utf16.count
        for p in confirmedParams.sorted(by: { ($0.sourceLocation?.start ?? 0) > ($1.sourceLocation?.start ?? 0) }) {
            guard let value = remaining.removeValue(forKey: p.id) else { continue }
            guard p.editableLiteral, let loc = p.sourceLocation, loc.file == sourceLocation.file,
                  let number = Double(value), number.isFinite,
                  value.wholeMatch(of: /[+-]?(?:(?:0|[1-9][0-9]*)(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?/) != nil else { return nil }
            let start = loc.start - sourceLocation.start, end = loc.end - sourceLocation.start
            guard start >= 0, end > start, end <= upper,
                  let range = Range(NSRange(location: start, length: end - start), in: result),
                  result[range].utf8.elementsEqual(p.rawExpression.utf8) else { return nil }
            let signed = value.first == "-" || value.first == "+"
            let needsGrouping = signed && (result[..<range.lowerBound].last == value.first ||
                result[range.upperBound...].drop(while: \.isWhitespace).hasPrefix("**"))
            result.replaceSubrange(range, with: needsGrouping ? "(\(value))" : value)
            upper = start
        }
        return remaining.isEmpty ? result : nil
    }
}

public struct AnimationTrack: Sendable, Codable, Equatable, Identifiable {
    public private(set) var id: String
    public private(set) var objectPermanentId: String
    public private(set) var instanceId: String
    public var layerId: String
    public var layerLabel: String
    public private(set) var propertyKey: String
    public var displayName: String
    public var mechanism: AnimationSourceMechanism
    public var isRealKeyframeTrack: Bool
    public var valueType: String
    public var spatial: Bool
    public var colorHex: String
    public var editable: Bool
    public var shared: Bool
    public var keyframes: [AnimationKeyframe]
    public var durationTicks: MediaTick
    public var sourceLocation: SourceLocation?
    public var pathTopologyStatus: String?
    public var proceduralSamples: [ProceduralCurveSample]?
    /// WebKit sample for a single replacing effect. Never materialized as an authored stop.
    public struct PlayheadSample: Sendable, Codable, Equatable {
        public let time: Double
        public let sourceTime: Double
        public let value: String

        public init(time: Double, sourceTime: Double, value: String) {
            self.time = time
            self.sourceTime = sourceTime
            self.value = value
        }
    }
    public var playheadSample: PlayheadSample?
    /// Phase of this particular effect, also available when its value is additive.
    public struct Phase: Sendable, Codable, Equatable {
        public let time: Double
        public let sourceTime: Double
        public let rate, period: Double?

        public init(time: Double, sourceTime: Double, rate: Double? = nil, period: Double? = nil) {
            self.time = time
            self.sourceTime = sourceTime
            self.rate = rate
            self.period = period
        }
    }
    public var phase: Phase?

    public func sourceSeconds(at seconds: Double) -> Double {
        guard let phase else { return seconds }
        if phase.time == seconds { return phase.sourceTime }
        guard let rate = phase.rate else { return seconds }
        let source = phase.sourceTime + (seconds - phase.time) * rate
        guard let period = phase.period, period > 0 else { return source }
        let value = source.truncatingRemainder(dividingBy: period)
        return value < 0 ? value + period : value
    }

    /// Invert only the displayed iteration. Dragging through the loop seam
    /// may place a stop on its endpoint, never silently wrap it to zero.
    public func timelineSeconds(forSource seconds: Double) -> Double {
        guard let phase, let rate = phase.rate, rate != 0 else { return seconds }
        return phase.time + (seconds - phase.sourceTime) / rate
    }

    public func unwrappedSeconds(at seconds: Double) -> Double {
        guard let phase, let rate = phase.rate else { return seconds }
        return phase.sourceTime + (seconds - phase.time) * rate
    }

    public init(
        objectPermanentId: String, instanceId: String, layerId: String, layerLabel: String? = nil, propertyKey: String,
        displayName: String? = nil, mechanism: AnimationSourceMechanism, isRealKeyframeTrack: Bool? = nil,
        valueType: String = "", spatial: Bool = false, colorHex: String = "#FFFFFF", editable: Bool = false, shared: Bool = false,
        keyframes: [AnimationKeyframe] = [], durationTicks: MediaTick? = nil, sourceLocation: SourceLocation? = nil,
        pathTopologyStatus: String? = nil, proceduralSamples: [ProceduralCurveSample]? = nil
    ) {
        id = Self.stableId(objectPermanentId: objectPermanentId, instanceId: instanceId, propertyKey: propertyKey)
        self.objectPermanentId = objectPermanentId
        self.instanceId = instanceId
        self.layerId = layerId
        self.layerLabel = layerLabel ?? layerId
        self.propertyKey = propertyKey
        self.displayName = displayName ?? propertyKey
        self.mechanism = mechanism
        self.isRealKeyframeTrack = mechanism.isRealKeyframeMechanism && (isRealKeyframeTrack ?? true)
        self.valueType = valueType
        self.spatial = spatial
        self.colorHex = colorHex
        self.editable = editable && self.isRealKeyframeTrack
        self.shared = shared
        self.keyframes = keyframes
        self.durationTicks = durationTicks ?? max(.zero, keyframes.map(\.time).max() ?? .zero)
        self.sourceLocation = sourceLocation
        self.pathTopologyStatus = pathTopologyStatus
        self.proceduralSamples = proceduralSamples
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            objectPermanentId: try c.decode(String.self, forKey: .objectPermanentId),
            instanceId: try c.decode(String.self, forKey: .instanceId),
            layerId: try c.decode(String.self, forKey: .layerId),
            layerLabel: try c.decodeIfPresent(String.self, forKey: .layerLabel),
            propertyKey: try c.decode(String.self, forKey: .propertyKey),
            displayName: try c.decodeIfPresent(String.self, forKey: .displayName),
            mechanism: try c.decode(AnimationSourceMechanism.self, forKey: .mechanism),
            isRealKeyframeTrack: try c.decodeIfPresent(Bool.self, forKey: .isRealKeyframeTrack),
            valueType: try c.decodeIfPresent(String.self, forKey: .valueType) ?? "",
            spatial: try c.decodeIfPresent(Bool.self, forKey: .spatial) ?? false,
            colorHex: try c.decodeIfPresent(String.self, forKey: .colorHex) ?? "#FFFFFF",
            editable: try c.decodeIfPresent(Bool.self, forKey: .editable) ?? false,
            shared: try c.decodeIfPresent(Bool.self, forKey: .shared) ?? false,
            keyframes: try c.decodeIfPresent([AnimationKeyframe].self, forKey: .keyframes) ?? [],
            durationTicks: try c.decodeIfPresent(MediaTick.self, forKey: .durationTicks),
            sourceLocation: try c.decodeIfPresent(SourceLocation.self, forKey: .sourceLocation),
            pathTopologyStatus: try c.decodeIfPresent(String.self, forKey: .pathTopologyStatus),
            proceduralSamples: try c.decodeIfPresent([ProceduralCurveSample].self, forKey: .proceduralSamples)
        )
        playheadSample = try c.decodeIfPresent(PlayheadSample.self, forKey: .playheadSample)
        phase = try c.decodeIfPresent(Phase.self, forKey: .phase)
        if let sourceID = try c.decodeIfPresent(String.self, forKey: .id),
           sourceID.utf8.count == 64, sourceID.allSatisfy(\.isHexDigit) {
            id = sourceID
        }
    }

    public static func stableId(objectPermanentId: String, instanceId: String, propertyKey: String) -> String {
        let identity = "\(objectPermanentId):\(instanceId):\(propertyKey)"
        return SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    public func rebindAfterLayerMutation(newLayerId: String, newLayerLabel: String) -> Self {
        var result = self
        result.layerId = newLayerId
        result.layerLabel = newLayerLabel
        return result
    }

    public func duplicateForInstance(newPermanentId: String, newInstanceId: String, newLayerId: String,
                                     newLayerLabel: String) -> Self {
        var copy = rebindAfterLayerMutation(newLayerId: newLayerId, newLayerLabel: newLayerLabel)
        copy.objectPermanentId = newPermanentId
        copy.instanceId = newInstanceId
        copy.id = Self.stableId(objectPermanentId: newPermanentId, instanceId: newInstanceId, propertyKey: propertyKey)
        // The duplicate needs fresh source ranges from inspection of its own source.
        copy.sourceLocation = nil
        copy.keyframes = keyframes.map { key in
            var duplicate = key
            duplicate.id = UUID().uuidString
            duplicate.sourceRef = nil
            return duplicate
        }
        return copy
    }
}

public struct AudioTrackState: Sendable, Codable, Equatable {
    public var urlPath: String?
    public var fileName: String?
    public var durationTicks: MediaTick
    public var offsetTicks: MediaTick
    public var inTick: MediaTick
    public var outTick: MediaTick
    public var muted: Bool
    public var waveformPeaks: [Float]

    public init(urlPath: String? = nil, fileName: String? = nil, durationTicks: MediaTick = .zero,
                offsetTicks: MediaTick = .zero, inTick: MediaTick = .zero, outTick: MediaTick? = nil,
                muted: Bool = false, waveformPeaks: [Float] = []) {
        self.urlPath = urlPath
        self.fileName = fileName
        self.durationTicks = durationTicks
        self.offsetTicks = offsetTicks
        self.inTick = inTick
        self.outTick = outTick ?? durationTicks
        self.muted = muted
        self.waveformPeaks = waveformPeaks
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            urlPath: try c.decodeIfPresent(String.self, forKey: .urlPath),
            fileName: try c.decodeIfPresent(String.self, forKey: .fileName),
            durationTicks: try c.decodeIfPresent(MediaTick.self, forKey: .durationTicks) ?? .zero,
            offsetTicks: try c.decodeIfPresent(MediaTick.self, forKey: .offsetTicks) ?? .zero,
            inTick: try c.decodeIfPresent(MediaTick.self, forKey: .inTick) ?? .zero,
            outTick: try c.decodeIfPresent(MediaTick.self, forKey: .outTick),
            muted: try c.decodeIfPresent(Bool.self, forKey: .muted) ?? false,
            waveformPeaks: try c.decodeIfPresent([Float].self, forKey: .waveformPeaks) ?? []
        )
    }

    /// Offset places source tick zero on the timeline. In and out are source ticks.
    public func audioTime(forTimelineTick timelineTick: MediaTick) -> Double? {
        guard !muted else { return nil }
        let sourceTick = timelineTick - offsetTicks
        guard sourceTick >= max(.zero, inTick), sourceTick < min(outTick, durationTicks) else { return nil }
        return sourceTick.seconds
    }
}

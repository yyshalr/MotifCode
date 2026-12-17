import Foundation

// Timing and spatial evaluation adapted from EffectCraft 92b60146 (MIT OR Apache-2.0).
public enum KeyframeInterp: String, Sendable, Codable, Equatable, CaseIterable {
    case linear, bezier, hold
}

public struct TemporalEase: Sendable, Codable, Equatable {
    public var speed: Double
    public var influence: Double

    public init(speed: Double, influence: Double) {
        self.speed = speed
        self.influence = influence
    }

    public static let easy = TemporalEase(speed: 0, influence: 1.0 / 3.0)
    public static let linearSideInfluence = 1.0 / 6.0
}

public struct AnimatedColor: Sendable, Codable, Equatable {
    public var r: Double
    public var g: Double
    public var b: Double
    public var a: Double

    public init(r: Double, g: Double, b: Double, a: Double = 1) {
        self.r = r
        self.g = g
        self.b = b
        self.a = a
    }

    public init?(hexOrCSS: String) {
        let input = hexOrCSS.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if input == "transparent" {
            self.init(r: 0, g: 0, b: 0, a: 0)
            return
        }
        if input.hasPrefix("#") {
            let hex = input.dropFirst()
            guard [3, 4, 6, 8].contains(hex.count),
                  hex.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
            let expanded = hex.count <= 4 ? hex.map { "\($0)\($0)" }.joined() : String(hex)
            let digits = Array(expanded)
            let channels = stride(from: 0, to: digits.count, by: 2).compactMap { i in
                UInt8(String(digits[i...i + 1]), radix: 16).map { Double($0) / 255 }
            }
            guard channels.count == 3 || channels.count == 4 else { return nil }
            self.init(r: channels[0], g: channels[1], b: channels[2], a: channels.count == 4 ? channels[3] : 1)
            return
        }
        guard let open = input.firstIndex(of: "("), input.last == ")",
              ["rgb", "rgba"].contains(String(input[..<open])) else { return nil }
        let body = input[input.index(after: open)..<input.index(before: input.endIndex)]
        let tokens: [Substring]
        if body.contains(",") {
            tokens = body.split(separator: ",", omittingEmptySubsequences: false)
        } else {
            let groups = body.split(separator: "/", omittingEmptySubsequences: false)
            guard groups.count <= 2, groups[0].split(whereSeparator: \.isWhitespace).count == 3 else { return nil }
            if groups.count == 2, groups[1].split(whereSeparator: \.isWhitespace).count != 1 { return nil }
            tokens = groups.flatMap { $0.split(whereSeparator: \.isWhitespace) }
        }
        guard tokens.count == 3 || tokens.count == 4 else { return nil }
        let channels = tokens.enumerated().compactMap { i, token -> Double? in
            let part = token.trimmingCharacters(in: .whitespacesAndNewlines)
            let percent = part.hasSuffix("%")
            guard let value = Double(percent ? String(part.dropLast()) : part), value.isFinite else { return nil }
            return Self.unit(value / (percent ? 100 : i == 3 ? 1 : 255))
        }
        guard channels.count == tokens.count else { return nil }
        self.init(r: channels[0], g: channels[1], b: channels[2], a: channels.count == 4 ? channels[3] : 1)
    }

    public func toHexString(includeAlpha: Bool = false) -> String {
        let channels = includeAlpha ? [r, g, b, a] : [r, g, b]
        return "#" + channels.map { String(format: "%02X", Int((Self.unit($0) * 255).rounded())) }.joined()
    }

    public func toCSSRGBA() -> String {
        "rgba(\(Self.unit(r) * 255), \(Self.unit(g) * 255), \(Self.unit(b) * 255), \(Self.unit(a)))"
    }

    public func lerp(to other: Self, t: Double) -> Self {
        Self(r: r + (other.r - r) * t, g: g + (other.g - g) * t,
             b: b + (other.b - b) * t, a: a + (other.a - a) * t)
    }

    private static func unit(_ value: Double) -> Double {
        value.isNaN ? 0 : min(1, max(0, value))
    }
}

public struct AnimatedGradientStop: Sendable, Codable, Equatable {
    public var position: Double
    public var color: AnimatedColor

    public init(position: Double, color: AnimatedColor) {
        self.position = position
        self.color = color
    }
}

public enum AnimatedValue: Sendable, Codable, Equatable {
    case scalar(Double)
    case vec2(Double, Double)
    case color(AnimatedColor)
    case path(VectorPath)
    case gradient([AnimatedGradientStop])
    case discrete(String)

    public var dims: Int {
        switch self {
        case .scalar: 1
        case .vec2: 2
        case .color: 4
        default: 0
        }
    }

    public var components: [Double] {
        switch self {
        case .scalar(let value): [value]
        case .vec2(let x, let y): [x, y]
        case .color(let color): [color.r, color.g, color.b, color.a]
        default: []
        }
    }

    public func withComponents(_ values: [Double]) -> Self {
        func component(_ i: Int) -> Double { values.indices.contains(i) ? values[i] : 0 }
        switch self {
        case .scalar: return .scalar(component(0))
        case .vec2: return .vec2(component(0), component(1))
        case .color: return .color(AnimatedColor(r: component(0), g: component(1), b: component(2), a: component(3)))
        default: return self
        }
    }

    public var interpolates: Bool {
        if case .discrete(let text) = self { return Self.transformList(text) != nil }
        return true
    }

    // Keep function order and rotation centres. A pair of unrelated transform
    // lists has no unambiguous per-parameter interpolation and stays discrete.
    private static func transformList(_ text: String) -> [(name: String, values: [Double])]? {
        guard text.contains("("), SVGImportEngine.parseTransform(text) != nil else { return nil }
        var result: [(String, [Double])] = []
        for function in text.matches(of: #/([A-Za-z]+)\s*\(([^()]*)\)/#) {
            let args = function.2.split { $0 == "," || $0.isWhitespace }
            let values = args.compactMap { Double($0) }
            guard values.count == args.count, values.allSatisfy(\.isFinite) else { return nil }
            result.append((String(function.1), values))
        }
        return result.isEmpty ? nil : result
    }

    public func lerp(to other: Self, t: Double) -> Self {
        if t.isNaN || t == 0 { return self }
        if t == 1 { return other }
        switch (self, other) {
        case (.scalar, .scalar), (.vec2, .vec2), (.color, .color):
            return withComponents(zip(components, other.components).map { $0 + ($1 - $0) * t })
        case (.discrete(let a), .discrete(let b)):
            guard let from = Self.transformList(a), let to = Self.transformList(b),
                  from.count == to.count else { return self }
            var result: [String] = []
            for (start, end) in zip(from, to) {
                guard start.name == end.name, start.values.count == end.values.count else { return self }
                let args = zip(start.values, end.values).map { x, y in
                    let value = ((x + (y - x) * t) * 1e8).rounded() / 1e8
                    let text = String(value == 0 ? 0 : value)
                    return text.hasSuffix(".0") ? String(text.dropLast(2)) : text
                }
                result.append("\(start.name)(\(args.joined(separator: " ")))")
            }
            return .discrete(result.joined(separator: " "))
        case (.path(let a), .path(let b)):
            switch PathMorphEngine.interpolate(from: a, to: b, t: t) {
            case .interpolated(let path, _), .stepped(let path, _): return .path(path)
            }
        case (.gradient(let a), .gradient(let b)) where a.count == b.count:
            return .gradient(zip(a, b).map { first, second in
                AnimatedGradientStop(position: first.position + (second.position - first.position) * t,
                                     color: first.color.lerp(to: second.color, t: t))
            })
        default:
            return t < 1 ? self : other
        }
    }

    public var displayString: String {
        switch self {
        case .scalar(let value): value.formatted(.number.grouping(.never))
        case .vec2(let x, let y): "\(Self.scalar(x).displayString), \(Self.scalar(y).displayString)"
        case .color(let color): color.toHexString(includeAlpha: color.a != 1)
        case .path(let path): path.toSVGPathData()
        case .gradient(let stops): "\(stops.count) gradient stops"
        case .discrete(let value): value
        }
    }

    private enum CodingKeys: String, CodingKey { case type, value }
    private enum Kind: String, Codable { case scalar, vec2, color, path, gradient, discrete }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Kind.self, forKey: .type) {
        case .scalar: self = .scalar(try container.decode(Double.self, forKey: .value))
        case .vec2:
            let values = try container.decode([Double].self, forKey: .value)
            guard values.count == 2 else {
                throw DecodingError.dataCorruptedError(forKey: .value, in: container, debugDescription: "Expected two vector components.")
            }
            self = .vec2(values[0], values[1])
        case .color: self = .color(try container.decode(AnimatedColor.self, forKey: .value))
        case .path: self = .path(try container.decode(VectorPath.self, forKey: .value))
        case .gradient: self = .gradient(try container.decode([AnimatedGradientStop].self, forKey: .value))
        case .discrete: self = .discrete(try container.decode(String.self, forKey: .value))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        let kind: Kind
        switch self {
        case .scalar(let value):
            kind = .scalar
            try container.encode(value, forKey: .value)
        case .vec2(let x, let y):
            kind = .vec2
            try container.encode([x, y], forKey: .value)
        case .color(let color):
            kind = .color
            try container.encode(color, forKey: .value)
        case .path(let path):
            kind = .path
            try container.encode(path, forKey: .value)
        case .gradient(let stops):
            kind = .gradient
            try container.encode(stops, forKey: .value)
        case .discrete(let value):
            kind = .discrete
            try container.encode(value, forKey: .value)
        }
        try container.encode(kind, forKey: .type)
    }
}

public struct KeyframeSourceRef: Sendable, Codable, Equatable {
    public var file: String?
    public var start: Int?
    public var end: Int?
    public var cssSelector: String?
    public var smilIndex: Int?
    public var jsKeyIndex: Int?

    public init(file: String? = nil, start: Int? = nil, end: Int? = nil, cssSelector: String? = nil,
                smilIndex: Int? = nil, jsKeyIndex: Int? = nil) {
        self.file = file
        self.start = start
        self.end = end
        self.cssSelector = cssSelector
        self.smilIndex = smilIndex
        self.jsKeyIndex = jsKeyIndex
    }
}

public struct AnimationKeyframe: Sendable, Codable, Equatable, Identifiable {
    public var id: String
    public var time: MediaTick
    public var value: AnimatedValue
    public var inInterp: KeyframeInterp
    public var outInterp: KeyframeInterp
    public var inEase: [TemporalEase]
    public var outEase: [TemporalEase]
    public var continuous: Bool
    public var autoBezier: Bool
    public var spatialIn: [Double]
    public var spatialOut: [Double]
    public var spatialAuto: Bool
    public var spatialContinuous: Bool
    public var roving: Bool
    public var muted: Bool
    public var label: String?
    public var sourceRef: KeyframeSourceRef?

    public init(
        id: String = UUID().uuidString, time: MediaTick, value: AnimatedValue,
        inInterp: KeyframeInterp = .linear, outInterp: KeyframeInterp = .linear,
        inEase: [TemporalEase] = [], outEase: [TemporalEase] = [], continuous: Bool = false, autoBezier: Bool = false,
        spatialIn: [Double] = [], spatialOut: [Double] = [], spatialAuto: Bool? = nil,
        spatialContinuous: Bool = false, roving: Bool = false, muted: Bool = false,
        label: String? = nil, sourceRef: KeyframeSourceRef? = nil
    ) {
        self.id = id
        self.time = time
        self.value = value
        self.inInterp = inInterp
        self.outInterp = outInterp
        self.inEase = inEase
        self.outEase = outEase
        self.continuous = continuous
        self.autoBezier = autoBezier
        self.spatialIn = spatialIn
        self.spatialOut = spatialOut
        self.spatialAuto = spatialAuto ?? (spatialIn.isEmpty && spatialOut.isEmpty)
        self.spatialContinuous = spatialContinuous
        self.roving = roving
        self.muted = muted
        self.label = label
        self.sourceRef = sourceRef
    }

    public init(id: String = UUID().uuidString, seconds: Double, value: AnimatedValue) {
        self.init(id: id, time: .fromSeconds(seconds), value: value)
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try c.decode(String.self, forKey: .id),
            time: try c.decode(MediaTick.self, forKey: .time),
            value: try c.decode(AnimatedValue.self, forKey: .value),
            inInterp: try c.decodeIfPresent(KeyframeInterp.self, forKey: .inInterp) ?? .linear,
            outInterp: try c.decodeIfPresent(KeyframeInterp.self, forKey: .outInterp) ?? .linear,
            inEase: try c.decodeIfPresent([TemporalEase].self, forKey: .inEase) ?? [],
            outEase: try c.decodeIfPresent([TemporalEase].self, forKey: .outEase) ?? [],
            continuous: try c.decodeIfPresent(Bool.self, forKey: .continuous) ?? false,
            autoBezier: try c.decodeIfPresent(Bool.self, forKey: .autoBezier) ?? false,
            spatialIn: try c.decodeIfPresent([Double].self, forKey: .spatialIn) ?? [],
            spatialOut: try c.decodeIfPresent([Double].self, forKey: .spatialOut) ?? [],
            spatialAuto: try c.decodeIfPresent(Bool.self, forKey: .spatialAuto),
            spatialContinuous: try c.decodeIfPresent(Bool.self, forKey: .spatialContinuous) ?? false,
            roving: try c.decodeIfPresent(Bool.self, forKey: .roving) ?? false,
            muted: try c.decodeIfPresent(Bool.self, forKey: .muted) ?? false,
            label: try c.decodeIfPresent(String.self, forKey: .label),
            sourceRef: try c.decodeIfPresent(KeyframeSourceRef.self, forKey: .sourceRef)
        )
    }

    public func hold() -> Self {
        var result = self
        result.inInterp = .hold
        result.outInterp = .hold
        return result
    }

    public func eased() -> Self {
        var result = self
        KeyframeEvaluator.easyEase(&result)
        return result
    }
}

public struct SpeedCurveSample: Sendable, Codable, Equatable {
    public var time: Double
    public var tick: MediaTick
    public var value: Double
    public var speed: Double
    public var velocity: Double

    public init(time: Double, tick: MediaTick, value: Double, speed: Double, velocity: Double) {
        self.time = time
        self.tick = tick
        self.value = value
        self.speed = speed
        self.velocity = velocity
    }
}

public struct ProceduralCurveSample: Sendable, Codable, Equatable {
    public let time: Double
    public let value: Double
    public var isRealKeyframe: Bool { false }

    public init(time: Double, value: Double) {
        self.time = time
        self.value = value
    }

    private enum CodingKeys: String, CodingKey { case time, value, isRealKeyframe }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(time: try c.decode(Double.self, forKey: .time), value: try c.decode(Double.self, forKey: .value))
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(time, forKey: .time)
        try c.encode(value, forKey: .value)
        try c.encode(isRealKeyframe, forKey: .isRealKeyframe)
    }
}

public enum KeyframeEvaluator {
    public static func bez(_ p0: Double, _ p1: Double, _ p2: Double, _ p3: Double, _ u: Double) -> Double {
        let v = 1 - u
        return v * v * v * p0 + 3 * v * v * u * p1 + 3 * v * u * u * p2 + u * u * u * p3
    }

    private static func derivative(_ p0: Double, _ p1: Double, _ p2: Double, _ p3: Double, _ u: Double) -> Double {
        let v = 1 - u
        return 3 * v * v * (p1 - p0) + 6 * v * u * (p2 - p1) + 3 * u * u * (p3 - p2)
    }

    public static func solveU(_ x0: Double, _ x1: Double, _ x2: Double, _ x3: Double, _ x: Double) -> Double {
        if x.isNaN || x <= x0 { return 0 }
        if x >= x3 { return 1 }
        let progress = (x - x0) / (x3 - x0)
        if x1 == x3 && x2 == x0 {
            return 0.5 + cbrt((progress - 0.5) * 0.25)
        }
        var u = progress
        for _ in 0..<8 {
            let slope = derivative(x0, x1, x2, x3, u)
            if abs(slope) < 1e-12 { break }
            let step = (bez(x0, x1, x2, x3, u) - x) / slope
            if abs(step) < 1e-12 { return u }
            if !(0...1).contains(u - step) { break }
            u -= step
        }
        var low = 0.0
        var high = 1.0
        for _ in 0..<60 {
            let mid = (low + high) * 0.5
            if bez(x0, x1, x2, x3, mid) < x { low = mid } else { high = mid }
        }
        return (low + high) * 0.5
    }

    public static func easeProgress(outSpeed: Double, outInfluence: Double, inSpeed: Double,
                                    inInfluence: Double, x: Double) -> Double {
        temporalValue(from: 0, to: 1, duration: 1, fraction: x,
                      out: TemporalEase(speed: outSpeed, influence: outInfluence),
                      in: TemporalEase(speed: inSpeed, influence: inInfluence))
    }

    private static func temporalValue(from a: Double, to b: Double, duration: Double, fraction: Double,
                                      out: TemporalEase, in incoming: TemporalEase) -> Double {
        let i0 = out.influence.isFinite ? min(1, max(0, out.influence)) : 0
        let i1 = incoming.influence.isFinite ? min(1, max(0, incoming.influence)) : 0
        let d0 = out.speed.isFinite ? out.speed * i0 * duration : 0
        let d1 = incoming.speed.isFinite ? incoming.speed * i1 * duration : 0
        let u = solveU(0, i0, 1 - i1, 1, fraction)
        return bez(a, a + d0, b - d1, b, u)
    }

    public static func effectiveEase(keys: [AnimationKeyframe], index: Int, dimension: Int,
                                     spatial: Bool, outgoing: Bool) -> TemporalEase {
        let defaultEase = linearEase(speed: 0)
        guard keys.indices.contains(index) else { return defaultEase }
        let key = keys[index]
        if key.autoBezier, index > 0, index < keys.count - 1 {
            let prev = keys[index - 1], next = keys[index + 1]
            let duration = secondsBetween(prev.time, next.time)
            if duration > 0 {
                let delta = spatial && key.value.dims == 2
                    ? position(of: prev.value).distance(to: position(of: next.value))
                    : component(next.value, dimension) - component(prev.value, dimension)
                return linearEase(speed: delta / duration)
            }
        }
        let eases = outgoing ? key.outEase : key.inEase
        return eases.indices.contains(dimension) ? eases[dimension] : (eases.first ?? defaultEase)
    }

    public static func sideEase(keys: [AnimationKeyframe], index: Int, dimension: Int,
                                spatial: Bool, outgoing: Bool) -> TemporalEase? {
        guard keys.indices.contains(index) else { return nil }
        let segment = outgoing ? index : index - 1
        guard segment >= 0, segment < keys.count - 1 else { return nil }
        let a = keys[segment], b = keys[segment + 1]
        let interp = outgoing ? a.outInterp : b.inInterp
        guard a.outInterp != .hold, interp != .hold,
              a.value.interpolates, valuesMatch(a.value, b.value) else { return nil }
        let duration = secondsBetween(a.time, b.time)
        guard duration > 0 else { return nil }
        let alongPath = spatial && a.value.dims == 2
        if interp == .bezier {
            return effectiveEase(keys: keys, index: index, dimension: alongPath ? 0 : dimension,
                                 spatial: alongPath, outgoing: outgoing)
        }
        let delta = alongPath ? spatialSegmentLength(keys: keys, index: segment)
            : a.value.dims == 0 ? 1 : component(b.value, dimension) - component(a.value, dimension)
        return linearEase(speed: delta / duration)
    }

    public static func spatialSegmentLength(keys: [AnimationKeyframe], index: Int) -> Double {
        spatialSegment(keys, index)?.length ?? 0
    }

    @discardableResult
    public static func retimeRoving(_ keys: inout [AnimationKeyframe], spatial: Bool = false) -> Bool {
        keys.sort { $0.time < $1.time }
        guard !keys.isEmpty else { return false }
        keys[0].roving = false
        keys[keys.count - 1].roving = false
        var changed = false
        var first = 0
        for last in keys.indices.dropFirst() where !keys[last].roving {
            defer { first = last }
            guard last > first + 1 else { continue }
            let start = Int128(keys[first].time.rawValue)
            let end = Int128(keys[last].time.rawValue)
            let span = end - start
            guard span >= Int128(last - first) else { continue }
            var distances = [0.0]
            var total = 0.0
            for i in first..<last {
                let distance = if spatial, let segment = spatialSegment(keys, i) {
                    segment.length
                } else {
                    magnitude(zip(keys[i].value.components, keys[i + 1].value.components).map { $1 - $0 })
                }
                total += distance
                distances.append(total)
            }
            for i in first + 1..<last {
                let fraction = total > 1e-9 && total.isFinite
                    ? distances[i - first] / total : Double(i - first) / Double(last - first)
                let proposed = start + Int128((Double(span) * fraction).rounded())
                let lo = Int128(keys[i - 1].time.rawValue) + 1
                let hi = end - Int128(last - i)
                let tick = MediaTick(Int64(min(hi, max(lo, proposed))))
                changed = changed || keys[i].time != tick
                keys[i].time = tick
                keys[i].inInterp = .linear
                keys[i].outInterp = .linear
            }
        }
        return changed
    }

    public static func timeReverse(_ keys: inout [AnimationKeyframe], arcSpeed: Bool = false) {
        keys.sort { $0.time < $1.time }
        guard let first = keys.first, let last = keys.last else { return }
        let sum = Int128(first.time.rawValue) + Int128(last.time.rawValue)
        keys = keys.reversed().map { original in
            var key = original
            key.time = MediaTick(Int64(sum - Int128(key.time.rawValue)))
            let signed = key.value.dims > 0 && !(arcSpeed && key.value.dims == 2)
            func mirrored(_ eases: [TemporalEase]) -> [TemporalEase] {
                eases.map { TemporalEase(speed: signed && $0.speed != 0 ? -$0.speed : $0.speed, influence: $0.influence) }
            }
            key.inInterp = original.outInterp
            key.outInterp = original.inInterp
            key.inEase = mirrored(original.outEase)
            key.outEase = mirrored(original.inEase)
            key.spatialIn = original.spatialOut
            key.spatialOut = original.spatialIn
            return key
        }
    }

    public static func easyEase(_ key: inout AnimationKeyframe, easeIn: Bool = true, easeOut: Bool = true) {
        let eases = Array(repeating: TemporalEase.easy, count: max(1, key.value.dims))
        if easeIn {
            key.inInterp = .bezier
            key.inEase = eases
        }
        if easeOut {
            key.outInterp = .bezier
            key.outEase = eases
        }
        if easeIn || easeOut { key.autoBezier = false }
    }

    @discardableResult
    public static func setKey(_ keys: inout [AnimationKeyframe], _ key: AnimationKeyframe) -> Int {
        keys.sort { $0.time < $1.time }
        if let index = keyAt(keys: keys, at: key.time) {
            keys[index].value = key.value
            if let ref = key.sourceRef { keys[index].sourceRef = ref }
            return index
        }
        let index = keys.firstIndex { $0.time > key.time } ?? keys.endIndex
        keys.insert(key, at: index)
        return index
    }

    public static func keyAt(keys: [AnimationKeyframe], at time: MediaTick) -> Int? {
        keys.lastIndex { $0.time == time }
    }

    public static func evaluate(keys: [AnimationKeyframe], at time: MediaTick, spatial: Bool = false) -> AnimatedValue? {
        evaluateActive(activeKeys(keys), at: time, spatial: spatial)
    }

    public static func evaluatePathMorph(keys: [AnimationKeyframe], at time: MediaTick) -> PathMorphResult? {
        evaluatePathActive(activeKeys(keys), at: time)
    }

    public static func velocity(keys: [AnimationKeyframe], at time: MediaTick, spatial: Bool = false) -> [Double] {
        velocityActive(activeKeys(keys), at: time, spatial: spatial)
    }

    public static func speed(keys: [AnimationKeyframe], at time: MediaTick, spatial: Bool = false) -> Double {
        magnitude(velocity(keys: keys, at: time, spatial: spatial))
    }

    public static func moveKeyframes(_ keys: [AnimationKeyframe], ids: Set<String>, deltaTicks: MediaTick) -> [AnimationKeyframe] {
        keys.map { key in
            var result = key
            if ids.contains(key.id) { result.time = key.time + deltaTicks }
            return result
        }.sorted { $0.time < $1.time }
    }

    public static func copyKeyframes(
        _ keys: [AnimationKeyframe], ids: Set<String>, toStartTick: MediaTick,
        newIdProvider: (AnimationKeyframe) -> String = { _ in UUID().uuidString }
    ) -> [AnimationKeyframe] {
        let selected = keys.filter { ids.contains($0.id) }.sorted { $0.time < $1.time }
        guard let first = selected.first else { return keys.sorted { $0.time < $1.time } }
        let delta = Int128(toStartTick.rawValue) - Int128(first.time.rawValue)
        var used = Set(keys.map(\.id))
        let copies = selected.map { key in
            var copy = key
            let proposed = newIdProvider(key)
            copy.id = proposed.isEmpty || used.contains(proposed) ? UUID().uuidString : proposed
            used.insert(copy.id)
            copy.time = MediaTick(Int64(clamping: Int128(key.time.rawValue) + delta))
            copy.sourceRef = nil
            return copy
        }
        return (keys + copies).sorted { $0.time < $1.time }
    }

    public static func deleteKeyframes(_ keys: [AnimationKeyframe], ids: Set<String>) -> [AnimationKeyframe] {
        keys.filter { !ids.contains($0.id) }.sorted { $0.time < $1.time }
    }

    public static func setInterpolation(
        _ keys: [AnimationKeyframe], ids: Set<String>, inInterp: KeyframeInterp? = nil,
        outInterp: KeyframeInterp? = nil, easyEase: Bool = false
    ) -> [AnimationKeyframe] {
        keys.map { key in
            guard ids.contains(key.id) else { return key }
            var result = key
            if let inInterp { result.inInterp = inInterp }
            if let outInterp { result.outInterp = outInterp }
            if easyEase {
                let both = inInterp == nil && outInterp == nil
                self.easyEase(&result, easeIn: both || inInterp == .bezier, easeOut: both || outInterp == .bezier)
            }
            return result
        }.sorted { $0.time < $1.time }
    }

    public static func setEase(
        _ keys: [AnimationKeyframe], id: String, inEase: [TemporalEase]? = nil, outEase: [TemporalEase]? = nil
    ) -> [AnimationKeyframe] {
        keys.map { key in
            guard key.id == id, inEase != nil || outEase != nil else { return key }
            var result = key
            result.autoBezier = false
            func linkingSpeed(_ edited: [TemporalEase], to other: [TemporalEase]) -> [TemporalEase] {
                edited.enumerated().map { i, ease in
                    let previous = other.indices.contains(i) ? other[i] : other.first
                    return TemporalEase(speed: ease.speed, influence: previous?.influence ?? TemporalEase.linearSideInfluence)
                }
            }
            if let inEase {
                result.inEase = inEase
                if key.continuous, outEase == nil, !inEase.isEmpty {
                    result.outEase = linkingSpeed(inEase, to: key.outEase)
                }
            }
            if let outEase {
                result.outEase = outEase
                if key.continuous, inEase == nil, !outEase.isEmpty {
                    result.inEase = linkingSpeed(outEase, to: key.inEase)
                }
            }
            return result
        }.sorted { $0.time < $1.time }
    }

    public static func sampleValueAndSpeed(
        keys: [AnimationKeyframe], range: MediaTimeRange, count: Int = 61, dimension: Int = 0, spatial: Bool = false
    ) -> [SpeedCurveSample] {
        let active = activeKeys(keys)
        guard let first = active.first, (0..<first.value.dims).contains(dimension) else { return [] }
        return sampleTicks(range, count: count).compactMap { tick in
            guard let value = evaluateActive(active, at: tick, spatial: spatial)?.components,
                  value.indices.contains(dimension) else { return nil }
            let velocity = velocityActive(active, at: tick, spatial: spatial)
            return SpeedCurveSample(time: tick.seconds, tick: tick, value: value[dimension], speed: magnitude(velocity),
                                    velocity: velocity.indices.contains(dimension) ? velocity[dimension] : 0)
        }
    }

    public static func sampleProcedural(range: MediaTimeRange, count: Int = 61,
                                        evaluator: (Double) -> Double) -> [ProceduralCurveSample] {
        sampleTicks(range, count: count).map {
            ProceduralCurveSample(time: $0.seconds, value: evaluator($0.seconds))
        }
    }

    private static func sampleTicks(_ range: MediaTimeRange, count: Int) -> [MediaTick] {
        guard count > 0, range.duration >= .zero else { return [] }
        guard count > 1 else { return [range.start] }
        let start = Int128(range.start.rawValue)
        let span = Int128(range.end.rawValue) - start
        let denominator = Int128(count - 1)
        return (0..<count).map {
            MediaTick(Int64(start + (span * Int128($0) + denominator / 2) / denominator))
        }
    }

    private static func activeKeys(_ keys: [AnimationKeyframe]) -> [AnimationKeyframe] {
        let sorted = keys.filter { !$0.muted }.sorted { $0.time < $1.time }
        var active: [AnimationKeyframe] = []
        for key in sorted {
            if active.last?.time == key.time { active[active.count - 1] = key } else { active.append(key) }
        }
        return active
    }

    private static func segmentIndex(_ keys: [AnimationKeyframe], at time: MediaTick) -> Int {
        var low = 0
        var high = keys.count
        while low < high {
            let mid = low + (high - low) / 2
            if keys[mid].time < time { low = mid + 1 } else { high = mid }
        }
        return min(keys.count - 2, max(0, low - 1))
    }

    private static func evaluateActive(_ keys: [AnimationKeyframe], at time: MediaTick, spatial: Bool) -> AnimatedValue? {
        guard let first = keys.first, let last = keys.last else { return nil }
        if time <= first.time { return first.value }
        if time >= last.time { return last.value }
        let i = segmentIndex(keys, at: time)
        let a = keys[i], b = keys[i + 1]
        if time == b.time { return b.value }
        if a.outInterp == .hold || !valuesMatch(a.value, b.value) { return a.value }
        if case .path = a.value, let result = evaluatePathActive(keys, at: time) {
            switch result {
            case .interpolated(let path, _), .stepped(let path, _): return .path(path)
            }
        }
        let duration = secondsBetween(a.time, b.time)
        let fraction = secondsBetween(a.time, time) / duration
        let linear = a.outInterp == .linear && b.inInterp != .bezier
        if spatial, let segment = spatialSegment(keys, i) {
            if linear || segment.length <= 1e-12 || !segment.length.isFinite {
                return segment.value(at: fraction)
            }
            let progress = easedValue(keys, i, 0, from: 0, to: segment.length, duration: duration,
                                      fraction: fraction, spatial: true) / segment.length
            return segment.value(at: progress)
        }
        if linear { return a.value.lerp(to: b.value, t: fraction) }
        if a.value.dims == 0 {
            let progress = easedValue(keys, i, 0, from: 0, to: 1, duration: duration, fraction: fraction, spatial: false)
            return a.value.lerp(to: b.value, t: progress)
        }
        let values = zip(a.value.components, b.value.components).enumerated().map { dimension, pair in
            easedValue(keys, i, dimension, from: pair.0, to: pair.1, duration: duration, fraction: fraction, spatial: false)
        }
        return a.value.withComponents(values)
    }

    private static func evaluatePathActive(_ keys: [AnimationKeyframe], at time: MediaTick) -> PathMorphResult? {
        guard let first = keys.first, let last = keys.last else { return nil }
        if keys.count == 1 || time < first.time || time > last.time {
            guard case .path(let path) = time > last.time ? last.value : first.value else { return nil }
            return .interpolated(path, compatibility: .exact)
        }
        let i = segmentIndex(keys, at: time)
        let a = keys[i], b = keys[i + 1]
        guard case .path(let from) = a.value, case .path(let to) = b.value else {
            guard case .path(let path) = time == b.time ? b.value : a.value else { return nil }
            return .stepped(path, reason: "The next or previous key has a different value type.")
        }
        if time <= a.time { return PathMorphEngine.interpolate(from: from, to: to, t: 0) }
        if time >= b.time { return PathMorphEngine.interpolate(from: from, to: to, t: 1) }
        if a.outInterp == .hold { return .stepped(from, reason: "Hold interpolation.") }
        let duration = secondsBetween(a.time, b.time)
        let fraction = secondsBetween(a.time, time) / duration
        let progress = a.outInterp == .linear && b.inInterp != .bezier ? fraction
            : easedValue(keys, i, 0, from: 0, to: 1, duration: duration, fraction: fraction, spatial: false)
        let result = PathMorphEngine.interpolate(from: from, to: to, t: progress)
        // Easing can overshoot. A topology change still waits for the next actual key time.
        if case .stepped(_, let reason) = result { return .stepped(from, reason: reason) }
        return result
    }

    private static func easedValue(_ keys: [AnimationKeyframe], _ index: Int, _ dimension: Int,
                                   from: Double, to: Double, duration: Double, fraction: Double, spatial: Bool) -> Double {
        let linear = linearEase(speed: (to - from) / duration)
        let out = keys[index].outInterp == .bezier
            ? effectiveEase(keys: keys, index: index, dimension: dimension, spatial: spatial, outgoing: true) : linear
        let incoming = keys[index + 1].inInterp == .bezier
            ? effectiveEase(keys: keys, index: index + 1, dimension: dimension, spatial: spatial, outgoing: false) : linear
        return temporalValue(from: from, to: to, duration: duration, fraction: fraction, out: out, in: incoming)
    }

    private static func velocityActive(_ keys: [AnimationKeyframe], at time: MediaTick, spatial: Bool) -> [Double] {
        let step = MediaTick(MediaTick.ticksPerSecond / 1_000)
        let before = time - step, after = time + step
        guard let a = evaluateActive(keys, at: before, spatial: spatial),
              let b = evaluateActive(keys, at: after, spatial: spatial) else { return [] }
        let duration = secondsBetween(before, after)
        return zip(a.components, b.components).map { ($1 - $0) / duration }
    }

    private static func secondsBetween(_ a: MediaTick, _ b: MediaTick) -> Double {
        Double(Int128(b.rawValue) - Int128(a.rawValue)) / Double(MediaTick.ticksPerSecond)
    }

    private static func linearEase(speed: Double) -> TemporalEase {
        TemporalEase(speed: speed, influence: TemporalEase.linearSideInfluence)
    }

    private static func component(_ value: AnimatedValue, _ dimension: Int) -> Double {
        let components = value.components
        return components.indices.contains(dimension) ? components[dimension] : 0
    }

    private static func magnitude(_ components: [Double]) -> Double {
        components.reduce(0, hypot)
    }

    private static func valuesMatch(_ a: AnimatedValue, _ b: AnimatedValue) -> Bool {
        switch (a, b) {
        case (.scalar, .scalar), (.vec2, .vec2), (.color, .color), (.path, .path): true
        case (.gradient(let first), .gradient(let second)): first.count == second.count
        case (.discrete(let first), .discrete(let second)): first.contains("(") && second.contains("(")
        default: false
        }
    }

    private static func position(of value: AnimatedValue) -> VectorPoint2D {
        if case .vec2(let x, let y) = value { return VectorPoint2D(x: x, y: y) }
        return VectorPoint2D(x: 0, y: 0)
    }

    private static func tangent(_ keys: [AnimationKeyframe], _ i: Int, outgoing: Bool) -> VectorPoint2D {
        let key = keys[i]
        let zero = VectorPoint2D(x: 0, y: 0)
        if key.spatialAuto {
            let p = position(of: key.value)
            let prev = position(of: keys[max(0, i - 1)].value)
            let next = position(of: keys[min(keys.count - 1, i + 1)].value)
            if outgoing ? i < keys.count - 1 && next == p : i > 0 && prev == p { return zero }
            return (next - prev) * (outgoing ? 1.0 / 6.0 : -1.0 / 6.0)
        }
        let values = outgoing ? key.spatialOut : key.spatialIn
        return VectorPoint2D(x: values.first ?? 0, y: values.count > 1 ? values[1] : 0)
    }

    private static func spatialSegment(_ keys: [AnimationKeyframe], _ index: Int) -> SpatialSegment? {
        guard index >= 0, index < keys.count - 1,
              case .vec2 = keys[index].value, case .vec2 = keys[index + 1].value else { return nil }
        let p0 = position(of: keys[index].value), p3 = position(of: keys[index + 1].value)
        let p1 = p0 + tangent(keys, index, outgoing: true)
        let p2 = p3 + tangent(keys, index + 1, outgoing: false)
        let delta = p3 - p0
        let distance = delta.length
        func onChord(_ point: VectorPoint2D) -> Bool {
            guard distance > 0 else { return point == p0 }
            let axis = delta * (1 / distance)
            let offset = point - p0
            let projection = offset.x * axis.x + offset.y * axis.y
            return projection >= 0 && projection <= distance && (offset - axis * projection).length <= distance * 1e-9
        }
        let isLine = onChord(p1) && onChord(p2)
        return SpatialSegment(curve: VectorCubic(p0: p0, p1: p1, p2: p2, p3: p3, isLine: isLine))
    }

    private struct SpatialSegment {
        private static let divisions = 96
        private static let quadrature = [
            (0.0, 0.568_888_888_888_888_9),
            (-0.538_469_310_105_683_1, 0.478_628_670_499_366_5),
            (0.538_469_310_105_683_1, 0.478_628_670_499_366_5),
            (-0.906_179_845_938_664, 0.236_926_885_056_189_1),
            (0.906_179_845_938_664, 0.236_926_885_056_189_1),
        ]

        let curve: VectorCubic
        let table: [Double]
        var length: Double { table.last ?? curve.p0.distance(to: curve.p3) }

        init(curve: VectorCubic) {
            self.curve = curve
            if curve.isLine {
                table = []
            } else {
                var cumulative = [0.0]
                for i in 0..<Self.divisions {
                    let a = Double(i) / Double(Self.divisions)
                    let b = Double(i + 1) / Double(Self.divisions)
                    cumulative.append(cumulative[i] + Self.arc(curve, from: a, to: b))
                }
                table = cumulative
            }
        }

        func value(at fraction: Double) -> AnimatedValue {
            if curve.isLine {
                let p = curve.p0 + (curve.p3 - curve.p0) * fraction
                return .vec2(p.x, p.y)
            }
            let total = length
            guard total > 0, total.isFinite, fraction.isFinite else { return .vec2(curve.p0.x, curve.p0.y) }
            let target = min(1, max(0, fraction)) * total
            var low = 1, high = Self.divisions
            while low < high {
                let mid = (low + high) / 2
                if table[mid] < target { low = mid + 1 } else { high = mid }
            }
            let previous = table[low - 1], next = table[low]
            let u0 = Double(low - 1) / Double(Self.divisions)
            let u1 = Double(low) / Double(Self.divisions)
            var u = next > previous ? u0 + (target - previous) / (next - previous) * (u1 - u0) : u0
            for _ in 0..<4 {
                let speed = Self.tangentLength(curve, u)
                if speed <= 1e-12 { break }
                let error = previous + Self.arc(curve, from: u0, to: u) - target
                u = min(u1, max(u0, u - error / speed))
                if abs(error) <= 1e-12 * max(1, total) { break }
            }
            let p = curve.point(at: u)
            return .vec2(p.x, p.y)
        }

        private static func tangentLength(_ c: VectorCubic, _ u: Double) -> Double {
            hypot(derivative(c.p0.x, c.p1.x, c.p2.x, c.p3.x, u),
                  derivative(c.p0.y, c.p1.y, c.p2.y, c.p3.y, u))
        }

        private static func arc(_ curve: VectorCubic, from a: Double, to b: Double) -> Double {
            let midpoint = (a + b) * 0.5, radius = (b - a) * 0.5
            return quadrature.reduce(0) { sum, node in
                sum + node.1 * tangentLength(curve, midpoint + radius * node.0)
            } * radius
        }
    }
}

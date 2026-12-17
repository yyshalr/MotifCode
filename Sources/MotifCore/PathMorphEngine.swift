import Foundation

public typealias LayerBounds = LayerRect

public enum PathWinding: String, Sendable, Codable, Equatable {
    case cw, ccw, open
}

public struct SubpathTopology: Sendable, Codable, Equatable {
    public let index: Int
    public let closed: Bool
    public let anchorCount: Int
    public let signedArea: Double
    public let winding: PathWinding
    public let isHole: Bool
    public let centroid: VectorPoint2D
    public let bounds: LayerBounds
}

public struct PathTopologySummary: Sendable, Codable, Equatable {
    public let subpaths: [SubpathTopology]
    public let totalAnchors: Int
    public let openCount: Int
    public let closedCount: Int
    public let holeCount: Int
}

public struct SubpathNormalizationStep: Sendable, Codable, Equatable {
    public let fromSubpathIndex: Int
    public let toSubpathIndex: Int
    public let reversedTo: Bool
    public let cyclicShiftTo: Int
    public let subdivisionsInsertedOnFrom: Int
    public let subdivisionsInsertedOnTo: Int
}

public struct PathMorphNormalizationPlan: Sendable, Codable, Equatable {
    public let steps: [SubpathNormalizationStep]
    public let normalizedFrom: VectorPath
    public let normalizedTo: VectorPath
    public let notes: [String]
}

public enum PathMorphCompatibility: Sendable, Equatable {
    case exact
    case compatibleWithNormalization(PathMorphNormalizationPlan)
    case incompatible(reason: String)
}

public enum PathMorphEditScope: String, Sendable, Codable, Equatable {
    case singleKeyframeShape, sharedDefinition, allKeyframesTopology
}

public enum PathMorphResult: Sendable, Equatable {
    case interpolated(VectorPath, compatibility: PathMorphCompatibility)
    case stepped(VectorPath, reason: String)

    public var path: VectorPath {
        switch self {
        case .interpolated(let p, _): p
        case .stepped(let p, _): p
        }
    }
}

public enum PathMorphEngine {
    public static func analyzeTopology(_ path: VectorPath) -> PathTopologySummary {
        topology(of: path).summary
    }

    private typealias Topology = (summary: PathTopologySummary, parents: [Int?], windings: [PathWinding?])

    private static func topology(of path: VectorPath) -> Topology {
        let bounds = path.subpaths.map { subpath in
            VectorPathEngine.boundingBox(of: VectorPath(subpaths: [subpath]))
                ?? LayerBounds(x: 0, y: 0, width: 0, height: 0, pivotX: 0, pivotY: 0)
        }
        let measurements = path.subpaths.indices.map { measure(path.subpaths[$0], bounds: bounds[$0]) }
        var rings: [Int: [VectorPoint2D]] = [:]
        func ring(_ index: Int) -> [VectorPoint2D] {
            if let cached = rings[index] { return cached }
            let size = bounds[index]
            let tolerance = max(size.width, size.height) * 1e-4
            let points = VectorPathEngine.flatten(VectorPath(subpaths: [path.subpaths[index]]), tolerance: tolerance)
                .first ?? []
            rings[index] = points
            return points
        }

        var parents = [Int?](repeating: nil, count: path.subpaths.count)
        let subpaths = path.subpaths.indices.map { index in
            let subpath = path.subpaths[index]
            let measurement = measurements[index]
            var enclosing: [Int] = []
            if subpath.closed && measurement.winding != nil {
                for other in path.subpaths.indices where other != index && measurements[other].winding != nil
                    && encloses(bounds[other], bounds[index]) {
                    if contains(ring(other), ring(index), innerBounds: bounds[index]) { enclosing.append(other) }
                }
            }
            parents[index] = enclosing.min {
                max(bounds[$0].width, bounds[$0].height) < max(bounds[$1].width, bounds[$1].height)
            }
            return SubpathTopology(
                index: index, closed: subpath.closed, anchorCount: subpath.anchors.count,
                signedArea: measurement.area, winding: subpath.closed ? measurement.winding ?? .ccw : .open,
                isHole: !enclosing.count.isMultiple(of: 2), centroid: measurement.centroid, bounds: bounds[index]
            )
        }
        let closedCount = subpaths.count { $0.closed }
        let summary = PathTopologySummary(
            subpaths: subpaths, totalAnchors: subpaths.reduce(0) { $0 + $1.anchorCount },
            openCount: subpaths.count - closedCount, closedCount: closedCount,
            holeCount: subpaths.count { $0.isHole }
        )
        return (summary, parents, measurements.map(\.winding))
    }

    public static func analyzeCompatibility(from: VectorPath, to: VectorPath) -> PathMorphCompatibility {
        guard from.subpaths.count == to.subpaths.count else {
            return .incompatible(reason: "The paths contain different numbers of subpaths.")
        }
        let fromClosed = from.subpaths.count { $0.closed }
        guard fromClosed == to.subpaths.count(where: { $0.closed }) else {
            return .incompatible(reason: "The paths contain different numbers of open and closed subpaths.")
        }
        for subpath in from.subpaths + to.subpaths {
            guard !subpath.anchors.isEmpty else { return .incompatible(reason: "A subpath has no anchors.") }
            let valid = subpath.anchors.allSatisfy { anchor in
                [anchor.point, anchor.handleIn, anchor.handleOut].allSatisfy { point in
                    point.map { $0.x.isFinite && $0.y.isFinite } ?? true
                }
            }
            guard valid else { return .incompatible(reason: "A subpath has nonfinite coordinates.") }
        }

        let source = topology(of: from)
        let target = topology(of: to)
        guard source.summary.holeCount == target.summary.holeCount else {
            return .incompatible(reason: "The paths contain different numbers of holes.")
        }
        guard let matches = matchSubpaths(source, target) else {
            return .incompatible(reason: "The paths have different contour nesting.")
        }
        var normalizedFrom = from
        var targetByOriginalIndex = to
        var normalizedTarget: [VectorSubpath] = []
        var fromIDs = Set(from.subpaths.flatMap { $0.anchors.map(\.id) })
        var toIDs = Set(to.subpaths.flatMap { $0.anchors.map(\.id) })
        var steps: [SubpathNormalizationStep] = []
        var notes: [String] = []

        for a in source.summary.subpaths {
            let i = a.index
            let j = matches[i]
            let b = target.summary.subpaths[j]
            let reverse = source.windings[i] != nil && target.windings[j] != nil && a.winding != b.winding
            if reverse {
                targetByOriginalIndex = VectorPathEngine.reverseSubpath(in: targetByOriginalIndex, subpath: j)
            }
            let count = max(a.anchorCount, b.anchorCount)
            guard subdivide(&normalizedFrom, subpath: i, toCount: count, usedIDs: &fromIDs),
                  subdivide(&targetByOriginalIndex, subpath: j, toCount: count, usedIDs: &toIDs) else {
                return .incompatible(reason: "A subpath has no segment to subdivide.")
            }

            let left = normalizedFrom.subpaths[i]
            var right = targetByOriginalIndex.subpaths[j]
            let shift = a.closed ? bestShift(from: left.anchors, to: right.anchors) : 0
            if shift != 0 { right.anchors = Array(right.anchors[shift...] + right.anchors[..<shift]) }
            normalizedTarget.append(right)
            steps.append(SubpathNormalizationStep(
                fromSubpathIndex: i, toSubpathIndex: j, reversedTo: reverse, cyclicShiftTo: shift,
                subdivisionsInsertedOnFrom: count - a.anchorCount, subdivisionsInsertedOnTo: count - b.anchorCount
            ))
            if i != j { notes.append("Matched source subpath \(i) with destination subpath \(j).") }
            if reverse { notes.append("Aligned the winding of destination subpath \(j).") }
            if shift != 0 { notes.append("Shifted destination subpath \(j) by \(shift) anchors.") }
            if a.anchorCount != b.anchorCount { notes.append("Subdivided subpath pair \(i), \(j) to \(count) anchors.") }
        }

        guard !notes.isEmpty else { return .exact }
        return .compatibleWithNormalization(PathMorphNormalizationPlan(
            steps: steps, normalizedFrom: normalizedFrom, normalizedTo: VectorPath(subpaths: normalizedTarget), notes: notes
        ))
    }

    public static func normalizePair(from: VectorPath, to: VectorPath) -> PathMorphNormalizationPlan? {
        switch analyzeCompatibility(from: from, to: to) {
        case .exact:
            let steps = from.subpaths.indices.map { index in
                SubpathNormalizationStep(
                    fromSubpathIndex: index, toSubpathIndex: index, reversedTo: false, cyclicShiftTo: 0,
                    subdivisionsInsertedOnFrom: 0, subdivisionsInsertedOnTo: 0
                )
            }
            return PathMorphNormalizationPlan(steps: steps, normalizedFrom: from, normalizedTo: to, notes: [])
        case .compatibleWithNormalization(let plan):
            return plan
        case .incompatible:
            return nil
        }
    }

    public static func interpolate(from: VectorPath, to: VectorPath, t: Double) -> PathMorphResult {
        interpolate(from: from, to: to, t: t, compatibility: analyzeCompatibility(from: from, to: to))
    }

    public static func interpolateSVGPathData(
        fromD: String, toD: String, t: Double
    ) -> (d: String, compatibility: PathMorphCompatibility, steppedReason: String?) {
        let endpoint = t >= 1 ? toD : fromD
        guard let from = try? VectorPathEngine.parse(fromD), let to = try? VectorPathEngine.parse(toD) else {
            let reason = "A keyframe contains invalid SVG path data."
            return (endpoint, .incompatible(reason: reason), reason)
        }
        let compatibility = analyzeCompatibility(from: from, to: to)
        switch interpolate(from: from, to: to, t: t, compatibility: compatibility) {
        case .stepped(_, let reason):
            return (endpoint, compatibility, reason)
        case .interpolated(let path, _):
            return (t <= 0 || t >= 1 ? endpoint : path.sourcePathData, compatibility, nil)
        }
    }

    private static func interpolate(
        from: VectorPath, to: VectorPath, t: Double, compatibility: PathMorphCompatibility
    ) -> PathMorphResult {
        let left: VectorPath, right: VectorPath
        switch compatibility {
        case .incompatible(let reason):
            return .stepped(t >= 1 ? to : from, reason: reason)
        case .exact:
            left = from
            right = to
        case .compatibleWithNormalization(let plan):
            left = plan.normalizedFrom
            right = plan.normalizedTo
        }
        if t.isNaN { return .stepped(from, reason: "Morph progress must be a number.") }
        if t <= 0 { return .interpolated(from, compatibility: compatibility) }
        if t >= 1 { return .interpolated(to, compatibility: compatibility) }

        let subpaths = zip(left.subpaths, right.subpaths).map { a, b in
            var anchors = zip(a.anchors, b.anchors).map { first, second in
                VectorNodeAnchor(
                    id: first.id,
                    point: mix(first.point, second.point, t),
                    handleIn: mixHandle(first.handleIn, second.handleIn, first.point, second.point, t),
                    handleOut: mixHandle(first.handleOut, second.handleOut, first.point, second.point, t),
                    kind: first.kind == second.kind ? first.kind : .corner
                )
            }
            for i in 0..<a.segmentCount {
                let first = a.segment(at: i)
                let second = b.segment(at: i)
                // A straight segment's equivalent cubic has controls at thirds of its chord.
                if first.isLine != second.isLine {
                    anchors[i].handleOut = mix(first.p1, second.p1, t)
                    anchors[(i + 1) % anchors.count].handleIn = mix(first.p2, second.p2, t)
                }
            }
            return VectorSubpath(anchors: anchors, closed: a.closed)
        }
        return .interpolated(VectorPath(subpaths: subpaths), compatibility: compatibility)
    }

    private static func mixHandle(
        _ a: VectorPoint2D?, _ b: VectorPoint2D?, _ pointA: VectorPoint2D, _ pointB: VectorPoint2D, _ t: Double
    ) -> VectorPoint2D? {
        if a == nil && b == nil { return nil }
        return mix(a ?? pointA, b ?? pointB, t)
    }

    private static func mix(_ a: VectorPoint2D, _ b: VectorPoint2D, _ t: Double) -> VectorPoint2D {
        a == b ? a : a * (1 - t) + b * t
    }

    private static func matchSubpaths(_ source: Topology, _ target: Topology) -> [Int]? {
        // Intern each nesting structure so nearest-centroid matching only compares equivalent sibling subtrees.
        var signatures: [[Int]: Int] = [:]
        func tree(_ topology: Topology) -> (children: [Int?: [Int]], signatures: [Int]) {
            let children = Dictionary(grouping: topology.parents.indices) { topology.parents[$0] }
            var ids = [Int](repeating: 0, count: topology.parents.count)
            func signature(_ index: Int) -> Int {
                var key = children[index, default: []].map(signature).sorted()
                let subpath = topology.summary.subpaths[index]
                key.append(subpath.closed ? (subpath.isHole ? -2 : -3) : -1)
                let id = signatures[key] ?? signatures.count
                signatures[key] = id
                ids[index] = id
                return id
            }
            for root in children[nil, default: []] { _ = signature(root) }
            return (children, ids)
        }

        let left = tree(source)
        let right = tree(target)
        var pairs: [(Int?, Int?)] = [(nil, nil)]
        var matches = [Int](repeating: 0, count: source.parents.count)
        while let (leftParent, rightParent) = pairs.popLast() {
            let siblings = left.children[leftParent, default: []]
            var available = right.children[rightParent, default: []]
            guard siblings.count == available.count else { return nil }
            for i in siblings {
                let centroid = source.summary.subpaths[i].centroid
                let candidates = available.indices.filter { left.signatures[i] == right.signatures[available[$0]] }
                guard let best = candidates.min(by: {
                    centroid.distance(to: target.summary.subpaths[available[$0]].centroid)
                        < centroid.distance(to: target.summary.subpaths[available[$1]].centroid)
                }) else { return nil }
                let j = available.remove(at: best)
                matches[i] = j
                pairs.append((i, j))
            }
        }
        return matches
    }

    private static func bestShift(from: [VectorNodeAnchor], to: [VectorNodeAnchor]) -> Int {
        // Independent translations add the same constant to the squared error of every shift.
        func centered(_ anchors: [VectorNodeAnchor], factor: Double) -> [VectorPoint2D] {
            let origin = anchors[0].point * factor
            return anchors.map { $0.point * factor - origin }
        }
        func extent(_ points: [VectorPoint2D]) -> Double {
            points.reduce(0) { max($0, abs($1.x), abs($1.y)) }
        }
        var left = centered(from, factor: 1)
        var right = centered(to, factor: 1)
        var scale = max(extent(left), extent(right))
        if !scale.isFinite {
            left = centered(from, factor: 0.5)
            right = centered(to, factor: 0.5)
            scale = max(extent(left), extent(right))
        }
        guard scale > 0 else { return 0 }
        let count = left.count
        var bestScore = Double.infinity
        var bestShift = 0
        for shift in 0..<count {
            var score = 0.0
            for i in 0..<count {
                let a = left[i]
                let b = right[(i + shift) % count]
                let dx = a.x / scale - b.x / scale
                let dy = a.y / scale - b.y / scale
                score += dx * dx + dy * dy
            }
            if score < bestScore {
                bestScore = score
                bestShift = shift
            }
        }
        return bestShift
    }

    private static func subdivide(
        _ path: inout VectorPath, subpath: Int, toCount: Int, usedIDs: inout Set<String>
    ) -> Bool {
        var ordinal = 0
        while path.subpaths[subpath].anchors.count < toCount {
            let source = path.subpaths[subpath]
            guard source.segmentCount > 0 else { return false }
            var longest = 0
            var length = -Double.infinity
            for i in 0..<source.segmentCount {
                let candidate = arcLength(source.segment(at: i))
                if candidate > length {
                    length = candidate
                    longest = i
                }
            }
            var id: String
            repeat {
                id = "morph-\(subpath)-\(ordinal)"
                ordinal += 1
            } while !usedIDs.insert(id).inserted
            path = VectorPathEngine.insertAnchor(in: path, subpath: subpath, segmentIndex: longest, t: 0.5)
            path.subpaths[subpath].anchors[longest + 1].id = id
        }
        return true
    }

    private static func arcLength(_ curve: VectorCubic, depth: Int = 0) -> Double {
        let chord = curve.p0.distance(to: curve.p3)
        if curve.isLine { return chord }
        let controls = curve.p0.distance(to: curve.p1) + curve.p1.distance(to: curve.p2) + curve.p2.distance(to: curve.p3)
        if depth == 12 || !controls.isFinite || controls - chord <= 1e-5 * controls {
            return chord / 2 + controls / 2
        }
        let (left, right) = curve.split(at: 0.5)
        return arcLength(left, depth: depth + 1) + arcLength(right, depth: depth + 1)
    }

    // Five-point Gauss–Legendre quadrature integrates the cubic area and centroid polynomials exactly.
    private static let integrationSamples: [(t: Double, weight: Double)] = [
        (0.046910077030668, 0.118463442528095),
        (0.230765344947158, 0.239314335249683),
        (0.5, 0.284444444444444),
        (0.769234655052842, 0.239314335249683),
        (0.953089922969332, 0.118463442528095)
    ]

    private static func measure(
        _ subpath: VectorSubpath, bounds: LayerBounds
    ) -> (area: Double, winding: PathWinding?, centroid: VectorPoint2D) {
        let origin = VectorPoint2D(x: bounds.pivotX, y: bounds.pivotY)
        let scale = max(bounds.width, bounds.height)
        guard scale.isFinite && scale > 0 else { return (0, nil, subpath.anchors.first?.point ?? origin) }
        var weightSum = 0.0
        var moment = VectorPoint2D(x: 0, y: 0)
        func local(_ point: VectorPoint2D) -> VectorPoint2D {
            VectorPoint2D(x: (point.x - origin.x) / scale, y: (point.y - origin.y) / scale)
        }

        for i in 0..<subpath.segmentCount {
            let segment = subpath.segment(at: i)
            let p0 = local(segment.p0), p1 = local(segment.p1), p2 = local(segment.p2), p3 = local(segment.p3)
            for (t, weight) in integrationSamples {
                let u = 1 - t
                let p = p0 * (u * u * u) + p1 * (3 * u * u * t) + p2 * (3 * u * t * t) + p3 * (t * t * t)
                let tangent = (p1 - p0) * (3 * u * u) + (p2 - p1) * (6 * u * t) + (p3 - p2) * (3 * t * t)
                if subpath.closed {
                    weightSum += cross(p, tangent) * weight
                    let term = VectorPoint2D(x: p.x * p.x * tangent.y, y: -p.y * p.y * tangent.x)
                    moment = moment + term * weight
                } else {
                    let length = tangent.length * weight
                    weightSum += length
                    moment = moment + p * length
                }
            }
        }

        guard weightSum.isFinite, weightSum != 0 else { return (0, nil, origin) }
        let centroid = origin + VectorPoint2D(x: moment.x / weightSum, y: moment.y / weightSum) * scale
        if subpath.closed {
            let signedArea = (weightSum / 2) * scale * scale
            return (signedArea, weightSum < 0 ? .cw : .ccw, centroid)
        }
        return (0, nil, centroid)
    }

    private static func encloses(_ outer: LayerBounds, _ inner: LayerBounds) -> Bool {
        outer.x < inner.x && outer.y < inner.y
            && outer.x + outer.width > inner.x + inner.width
            && outer.y + outer.height > inner.y + inner.height
    }

    private static func contains(_ outer: [VectorPoint2D], _ inner: [VectorPoint2D], innerBounds: LayerBounds) -> Bool {
        guard let point = inner.first else { return false }
        var inside = false
        for (a, b) in zip(outer, outer.dropFirst()) where (a.y > point.y) != (b.y > point.y) {
            let x = a.x + (b.x - a.x) * ((point.y - a.y) / (b.y - a.y))
            if point.x < x { inside.toggle() }
        }
        guard inside else { return false }
        let maxX = innerBounds.x + innerBounds.width
        let maxY = innerBounds.y + innerBounds.height
        for (a, b) in zip(outer, outer.dropFirst())
            where max(a.x, b.x) >= innerBounds.x && min(a.x, b.x) <= maxX
                && max(a.y, b.y) >= innerBounds.y && min(a.y, b.y) <= maxY {
            for (c, d) in zip(inner, inner.dropFirst()) where intersects(a, b, c, d) { return false }
        }
        return true
    }

    private static func intersects(
        _ a: VectorPoint2D, _ b: VectorPoint2D, _ c: VectorPoint2D, _ d: VectorPoint2D
    ) -> Bool {
        guard min(a.x, b.x) <= max(c.x, d.x), min(c.x, d.x) <= max(a.x, b.x),
              min(a.y, b.y) <= max(c.y, d.y), min(c.y, d.y) <= max(a.y, b.y) else { return false }
        let abC = cross(b - a, c - a), abD = cross(b - a, d - a)
        let cdA = cross(d - c, a - c), cdB = cross(d - c, b - c)
        return min(abC, abD) <= 0 && max(abC, abD) >= 0 && min(cdA, cdB) <= 0 && max(cdA, cdB) >= 0
    }

    private static func cross(_ a: VectorPoint2D, _ b: VectorPoint2D) -> Double {
        a.x * b.y - a.y * b.x
    }
}

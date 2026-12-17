import Foundation

// VectorCraft v0.25.3 (26330f3f), MIT OR Apache-2.0:
// crates/engine/src/cmd/pathops.rs and crates/doc/src/compound_shape.rs.

public enum VectorBooleanEngine {
    private typealias Point = VectorPoint2D
    private static let epsilon = 32 * Double.ulpOfOne

    public static func perform(
        _ op: VectorBooleanOp, lhs: VectorPath, rhs: VectorPath, flattenTolerance: Double = 0.5
    ) -> VectorPath {
        perform(op, paths: [lhs, rhs], flattenTolerance: flattenTolerance)
    }

    /// Each operand uses SVG nonzero winding. Open contours are implicitly closed for filling.
    public static func perform(
        _ op: VectorBooleanOp, paths: [VectorPath], flattenTolerance: Double = 0.5
    ) -> VectorPath {
        var rings: [(operand: Int, points: [Point])] = []
        for (operand, path) in paths.enumerated() {
            for ring in VectorPathEngine.flatten(path, tolerance: flattenTolerance)
            where ring.count >= 3 && ring.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) {
                rings.append((operand, ring))
            }
        }
        guard let normalization = Normalization(rings: rings) else { return VectorPath(subpaths: []) }
        let segments = rings.flatMap { operand, points in
            let points = points.map(normalization.project)
            return points.indices.compactMap { index in
                Segment(points[index], points[(index + 1) % points.count], operand: operand)
            }
        }
        let arrangement = arrange(segments)
        let boundary = boundaryEdges(of: arrangement, op: op, operandCount: paths.count)
        let contours = trace(boundary, vertices: arrangement.vertices)
        var nextID = 0
        let subpaths = contours.map { contour in
            let anchors = contour.map { point in
                defer { nextID += 1 }
                return VectorNodeAnchor(id: "boolean-\(nextID)", point: normalization.unproject(point))
            }
            return VectorSubpath(anchors: anchors, closed: true)
        }
        return VectorPath(subpaths: subpaths)
    }

    public static func signedArea(of ring: [VectorPoint2D]) -> Double {
        guard let origin = ring.first, ring.count >= 3 else { return 0 }
        var twiceArea = 0.0
        for index in 1..<(ring.count - 1) {
            twiceArea += cross(ring[index] - origin, ring[index + 1] - origin)
        }
        return twiceArea / 2
    }

    /// Area of the nonzero-filled region, using the default curve flattening tolerance.
    public static func totalArea(of path: VectorPath) -> Double {
        let filled = perform(.unite, paths: [path])
        return filled.subpaths.reduce(0) { area, subpath in
            area + signedArea(of: subpath.anchors.map(\.point))
        }
    }

    private struct Normalization {
        let origin: Point
        let scale: Double

        init?(rings: [(operand: Int, points: [Point])]) {
            guard let first = rings.first?.points.first else { return nil }
            var minX = first.x, minY = first.y, maxX = first.x, maxY = first.y
            for point in rings.lazy.flatMap(\.points) {
                minX = min(minX, point.x)
                minY = min(minY, point.y)
                maxX = max(maxX, point.x)
                maxY = max(maxY, point.y)
            }
            scale = max(maxX - minX, maxY - minY)
            guard scale > 0, scale.isFinite else { return nil }
            origin = Point(x: minX, y: minY)
        }

        func project(_ point: Point) -> Point {
            Point(x: (point.x - origin.x) / scale, y: (point.y - origin.y) / scale)
        }

        func unproject(_ point: Point) -> Point { origin + point * scale }
    }

    private struct Cut {
        let t: Double
        let point: Point
    }

    private struct Segment {
        let start: Point
        let end: Point
        let direction: Point
        let length: Double
        let operand: Int

        init?(_ start: Point, _ end: Point, operand: Int) {
            direction = end - start
            length = direction.length
            guard length > epsilon else { return nil }
            self.start = start
            self.end = end
            self.operand = operand
        }

        var minX: Double { min(start.x, end.x) }
        var maxX: Double { max(start.x, end.x) }
        var minY: Double { min(start.y, end.y) }
        var maxY: Double { max(start.y, end.y) }

        func parameter(of point: Point) -> Double {
            dot(point - start, direction) / (length * length)
        }

        func containsParameter(_ t: Double) -> Bool {
            let slack = epsilon / length
            return t >= -slack && t <= 1 + slack
        }

        func endpoint(at t: Double) -> Point? {
            let slack = epsilon / length
            if t <= slack { return start }
            if t >= 1 - slack { return end }
            return nil
        }
    }

    private struct Edge: Hashable {
        let start: Int
        let end: Int
    }

    private struct WeightedEdge {
        let edge: Edge
        var winding: [Int: Int]
    }

    private struct Arrangement {
        let vertices: [Point]
        let edges: [WeightedEdge]
    }

    private struct VertexIndex {
        private struct Cell: Hashable {
            let x: Int
            let y: Int
        }

        private var cells: [Cell: [Int]] = [:]
        private(set) var points: [Point] = []

        mutating func index(for point: Point) -> Int {
            let cell = Cell(x: Int(floor(point.x / epsilon)), y: Int(floor(point.y / epsilon)))
            for x in (cell.x - 1)...(cell.x + 1) {
                for y in (cell.y - 1)...(cell.y + 1) {
                    if let index = cells[Cell(x: x, y: y)]?.first(where: {
                        points[$0].distance(to: point) <= epsilon
                    }) {
                        return index
                    }
                }
            }
            let index = points.count
            points.append(point)
            cells[cell, default: []].append(index)
            return index
        }
    }

    private static func arrange(_ segments: [Segment]) -> Arrangement {
        var cuts = segments.map { [Cut(t: 0, point: $0.start), Cut(t: 1, point: $0.end)] }
        let order = segments.indices.sorted { segments[$0].minX < segments[$1].minX }
        for (position, index) in order.enumerated() {
            let a = segments[index]
            for other in order.dropFirst(position + 1) {
                let b = segments[other]
                if b.minX > a.maxX + epsilon { break }
                if b.minY > a.maxY + epsilon || a.minY > b.maxY + epsilon { continue }
                for (cutA, cutB) in intersections(a, b) {
                    cuts[index].append(cutA)
                    cuts[other].append(cutB)
                }
            }
        }

        var vertices = VertexIndex()
        var edges: [WeightedEdge] = []
        var edgeIndices: [Edge: Int] = [:]
        for (index, segment) in segments.enumerated() {
            let ordered = cuts[index].sorted { $0.t < $1.t }
            var previous = vertices.index(for: ordered[0].point)
            for cut in ordered.dropFirst() {
                let next = vertices.index(for: cut.point)
                guard previous != next else { continue }
                let edge = Edge(start: min(previous, next), end: max(previous, next))
                let direction = previous == edge.start ? 1 : -1
                if let existing = edgeIndices[edge] {
                    edges[existing].winding[segment.operand, default: 0] += direction
                } else {
                    edgeIndices[edge] = edges.count
                    edges.append(WeightedEdge(edge: edge, winding: [segment.operand: direction]))
                }
                previous = next
            }
        }
        return Arrangement(vertices: vertices.points, edges: edges.filter { $0.winding.values.contains { $0 != 0 } })
    }

    private static func intersections(_ a: Segment, _ b: Segment) -> [(Cut, Cut)] {
        let between = b.start - a.start
        let determinant = cross(a.direction, b.direction)
        if abs(determinant) <= epsilon * max(a.length, b.length),
           abs(cross(a.direction, between)) <= epsilon * a.length,
           abs(cross(a.direction, b.end - a.start)) <= epsilon * a.length,
           abs(cross(b.direction, a.end - b.start)) <= epsilon * b.length,
           abs(cross(b.direction, between)) <= epsilon * b.length {
            return [a.start, a.end, b.start, b.end].compactMap { point in
                let t = a.parameter(of: point), u = b.parameter(of: point)
                guard a.containsParameter(t), b.containsParameter(u) else { return nil }
                return (Cut(t: t, point: point), Cut(t: u, point: point))
            }
        }
        guard determinant != 0 else { return [] }
        let t = cross(between, b.direction) / determinant
        let u = cross(between, a.direction) / determinant
        guard a.containsParameter(t), b.containsParameter(u) else { return [] }
        let point = a.endpoint(at: t) ?? b.endpoint(at: u) ?? a.start + a.direction * t
        return [(Cut(t: t, point: point), Cut(t: u, point: point))]
    }

    private static func boundaryEdges(of arrangement: Arrangement, op: VectorBooleanOp, operandCount: Int) -> [Edge] {
        let vertices = arrangement.vertices
        return arrangement.edges.enumerated().compactMap { index, weighted in
            let edge = weighted.edge
            let start = vertices[edge.start]
            let direction = vertices[edge.end] - start
            let midpoint = start + direction * 0.5
            var winding = [Int](repeating: 0, count: operandCount)
            // Cast along the left normal from the midpoint. The edge itself is the only
            // crossing between the two infinitesimal probes, so no offset distance is needed.
            for (otherIndex, other) in arrangement.edges.enumerated() where otherIndex != index {
                let a = vertices[other.edge.start] - midpoint
                let b = vertices[other.edge.end] - midpoint
                let xA = dot(direction, a), xB = dot(direction, b)
                guard (xA > 0) != (xB > 0) else { continue }
                let t = xA / (xA - xB)
                guard cross(direction, a + (b - a) * t) > 0 else { continue }
                let sign = xA > 0 ? 1 : -1
                for (operand, contribution) in other.winding {
                    winding[operand] += sign * contribution
                }
            }
            let insideLeft = inside(winding, op: op)
            for (operand, contribution) in weighted.winding {
                winding[operand] -= contribution
            }
            guard insideLeft != inside(winding, op: op) else { return nil }
            return insideLeft ? edge : Edge(start: edge.end, end: edge.start)
        }
    }

    private static func inside(_ winding: [Int], op: VectorBooleanOp) -> Bool {
        switch op {
        case .unite: winding.contains { $0 != 0 }
        case .subtract: winding[0] != 0 && winding.dropFirst().allSatisfy { $0 == 0 }
        case .intersect: winding.allSatisfy { $0 != 0 }
        case .exclude: !winding.count { $0 != 0 }.isMultiple(of: 2)
        }
    }

    private static func trace(_ edges: [Edge], vertices: [Point]) -> [[Point]] {
        var outgoing: [Int: [Int]] = [:]
        for (index, edge) in edges.enumerated() {
            outgoing[edge.start, default: []].append(index)
        }
        let next = edges.map { edge in
            let pivot = vertices[edge.end]
            let reverse = vertices[edge.start] - pivot
            // The clockwise successor from the reverse edge keeps the filled face on the left.
            return outgoing[edge.end]?.min { lhs, rhs in
                let a = vertices[edges[lhs].end] - pivot
                let b = vertices[edges[rhs].end] - pivot
                return clockwise(from: reverse, to: a) < clockwise(from: reverse, to: b)
            }
        }
        var visited: Set<Int> = []
        var rings: [[Point]] = []
        for start in edges.indices where !visited.contains(start) {
            var cycle: [Int] = []
            var current = start
            repeat {
                guard visited.insert(current).inserted else { break }
                cycle.append(edges[current].start)
                guard let successor = next[current] else { break }
                if successor == start {
                    rings += simpleRings(cycle, vertices: vertices)
                    break
                }
                current = successor
            } while true
        }
        return rings
    }

    private static func simpleRings(_ cycle: [Int], vertices: [Point]) -> [[Point]] {
        guard let first = cycle.first else { return [] }
        var positions: [Int: Int] = [:]
        var stack: [Int] = []
        var rings: [[Point]] = []
        for vertex in cycle + [first] {
            if let index = positions[vertex] {
                let ring = simplify(stack[index...].map { vertices[$0] })
                if abs(signedArea(of: ring)) > epsilon * epsilon {
                    rings.append(ring)
                }
                for removed in stack[(index + 1)...] {
                    positions.removeValue(forKey: removed)
                }
                stack.removeLast(stack.count - index - 1)
            } else {
                positions[vertex] = stack.count
                stack.append(vertex)
            }
        }
        return rings
    }

    private static func simplify(_ ring: [Point]) -> [Point] {
        guard ring.count >= 3 else { return ring }
        return ring.indices.compactMap { index in
            let previous = ring[(index + ring.count - 1) % ring.count]
            let point = ring[index]
            let next = ring[(index + 1) % ring.count]
            let incoming = point - previous, outgoing = next - point
            let collinear = abs(cross(incoming, outgoing)) <= epsilon * max(incoming.length, outgoing.length)
            return collinear && dot(incoming, outgoing) > 0 ? nil : point
        }
    }

    private static func clockwise(from a: Point, to b: Point) -> Double {
        let angle = atan2(-cross(a, b), dot(a, b))
        return angle < 0 ? angle + 2 * .pi : angle
    }

    private static func dot(_ a: Point, _ b: Point) -> Double { a.x * b.x + a.y * b.y }
    private static func cross(_ a: Point, _ b: Point) -> Double { a.x * b.y - a.y * b.x }
}

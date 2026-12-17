import CoreGraphics
import Foundation

// Interaction and live-shape reference: VectorCraft 26330f3f (MIT OR Apache-2.0),
// crates/tools/src/{pen,direct,shape}.rs and crates/doc/src/node/live_shape.rs.
public enum VectorPathEngine {
    private static let kappa = 4 * (sqrt(2.0) - 1) / 3

    public static func parse(_ source: String) throws -> VectorPath {
        var scanner = SVGPathScanner(source)
        var builder = VectorPathBuilder()
        var repeated: Character?
        var previousCubic: VectorPoint2D?
        var previousQuadratic: VectorPoint2D?

        while let next = scanner.next {
            let explicit = next.isASCII && next.isLetter
            guard let command = explicit ? scanner.take() : repeated else { throw scanner.error }
            let kind = Character(command.uppercased())
            guard builder.current != nil || kind == "M" else { throw scanner.error }
            let relative = command != kind
            let start = builder.current ?? .zeroPoint
            let origin = relative ? start : .zeroPoint

            let firstComma = !explicit
            var cubic: VectorPoint2D?
            var quadratic: VectorPoint2D?
            switch kind {
            case "M":
                builder.move(to: try scanner.point(allowComma: firstComma) + origin)
            case "L":
                builder.segment(to: try scanner.point(allowComma: firstComma) + origin)
            case "H":
                builder.segment(to: VectorPoint2D(x: try scanner.number(allowComma: firstComma) + origin.x, y: start.y))
            case "V":
                builder.segment(to: VectorPoint2D(x: start.x, y: try scanner.number(allowComma: firstComma) + origin.y))
            case "C", "S":
                let first = kind == "C"
                    ? try scanner.point(allowComma: firstComma) + origin
                    : start + (start - (previousCubic ?? start))
                let second = try scanner.point(allowComma: kind == "C" || firstComma) + origin
                let end = try scanner.point(allowComma: true) + origin
                builder.segment(to: end, first: first, second: second)
                cubic = second
            case "Q", "T":
                let control = kind == "Q"
                    ? try scanner.point(allowComma: firstComma) + origin
                    : start + (start - (previousQuadratic ?? start))
                let end = try scanner.point(allowComma: kind == "Q" || firstComma) + origin
                builder.quadratic(to: end, control: control)
                quadratic = control
            case "A":
                let rx = try scanner.number(allowComma: firstComma)
                let ry = try scanner.number(allowComma: true)
                let rotation = try scanner.number(allowComma: true)
                let large = try scanner.flag()
                let sweep = try scanner.flag()
                let end = try scanner.point(allowComma: true) + origin
                guard end.isFinitePoint,
                      let pieces = arc(from: start, to: end, rx: abs(rx), ry: abs(ry),
                                       rotation: rotation, large: large, sweep: sweep) else { throw scanner.error }
                for piece in pieces {
                    if piece.isLine {
                        builder.segment(to: piece.p3)
                    } else {
                        builder.segment(to: piece.p3, first: piece.p1, second: piece.p2)
                    }
                }
            case "Z":
                builder.close()
            default:
                throw scanner.error
            }
            guard builder.lastSegmentIsFinite else { throw scanner.error }
            previousCubic = cubic
            previousQuadratic = quadratic
            switch kind {
            case "M": repeated = relative ? "l" : "L"
            case "Z": repeated = nil
            default: repeated = command
            }
        }
        return builder.path
    }

    public static func fromLegacyAnchors(_ anchors: [SVGPathAnchor]) -> VectorPath {
        var builder = VectorPathBuilder()
        for anchor in anchors {
            let point = VectorPoint2D(x: anchor.x, y: anchor.y)
            switch anchor.command {
            case .move:
                builder.move(to: point)
            case .line:
                builder.segment(to: point)
            case .cubic:
                builder.segment(to: point, first: optionalPoint(anchor.c1x, anchor.c1y),
                                second: optionalPoint(anchor.c2x, anchor.c2y))
            case .quadratic:
                builder.quadratic(to: point, control: optionalPoint(anchor.qx, anchor.qy) ?? point)
            case .close:
                builder.close()
            }
        }
        return builder.path
    }

    public static func toLegacyAnchors(_ path: VectorPath) -> [SVGPathAnchor] {
        var result: [SVGPathAnchor] = []
        for subpath in path.subpaths {
            guard let first = subpath.anchors.first else { continue }
            result.append(SVGPathAnchor(index: result.count, command: .move, x: first.point.x, y: first.point.y))
            for index in 0..<subpath.segmentCount {
                let segment = subpath.segment(at: index)
                if segment.isLine && subpath.closed && index == subpath.segmentCount - 1 { break }
                result.append(SVGPathAnchor(
                    index: result.count, command: segment.isLine ? .line : .cubic,
                    x: segment.p3.x, y: segment.p3.y,
                    c1x: segment.isLine ? nil : segment.p1.x, c1y: segment.isLine ? nil : segment.p1.y,
                    c2x: segment.isLine ? nil : segment.p2.x, c2y: segment.isLine ? nil : segment.p2.y
                ))
            }
            if subpath.closed {
                result.append(SVGPathAnchor(index: result.count, command: .close, x: first.point.x, y: first.point.y))
            }
        }
        return result
    }

    public static func fromSVGElement(tag: String, attrs: [String: String]) -> VectorPath? {
        func length(_ name: String, default fallback: Double = 0) -> Double? {
            guard let raw = attrs[name] else { return fallback }
            return SVGImportEngine.absoluteLength(raw)
        }

        switch tag.lowercased() {
        case "path":
            return attrs["d"].flatMap { try? parse($0) }
        case "rect":
            guard let x = length("x"), let y = length("y"),
                  let width = length("width"), let height = length("height"),
                  let rx = length("rx", default: length("ry") ?? 0),
                  let ry = length("ry", default: rx) else { return nil }
            return rectangle(x: x, y: y, width: width, height: height, rx: rx, ry: ry)
        case "circle":
            guard let cx = length("cx"), let cy = length("cy"), let radius = length("r") else { return nil }
            return makeEllipse(cx: cx, cy: cy, rx: radius, ry: radius)
        case "ellipse":
            guard let cx = length("cx"), let cy = length("cy"), let rx = length("rx"), let ry = length("ry") else {
                return nil
            }
            return makeEllipse(cx: cx, cy: cy, rx: rx, ry: ry)
        case "line":
            guard let x1 = length("x1"), let y1 = length("y1"), let x2 = length("x2"), let y2 = length("y2") else {
                return nil
            }
            return makeLine(from: VectorPoint2D(x: x1, y: y1), to: VectorPoint2D(x: x2, y: y2))
        case "polygon", "polyline":
            var scanner = SVGPathScanner(attrs["points"] ?? "")
            var points: [VectorPoint2D] = []
            while scanner.next != nil {
                guard let point = try? scanner.point(allowComma: !points.isEmpty) else { return nil }
                points.append(point)
            }
            return polyline(points, closed: tag.lowercased() == "polygon")
        default:
            return nil
        }
    }

    public static func projectPointToStage(_ localPoint: VectorPoint2D, worldMatrix: AffineMatrix2D?) -> VectorPoint2D {
        guard let worldMatrix else { return localPoint }
        let projected = worldMatrix.apply(point: localPoint.cgPoint)
        return VectorPoint2D(x: projected.x, y: projected.y)
    }

    public static func unprojectStageDeltaToLocal(
        _ stageDelta: VectorPoint2D, worldMatrix: AffineMatrix2D?
    ) -> VectorPoint2D {
        guard let inverse = worldMatrix?.inverted() else { return stageDelta }
        let delta = inverse.apply(vector: CGVector(dx: stageDelta.x, dy: stageDelta.y))
        return VectorPoint2D(x: delta.dx, y: delta.dy)
    }

    public static func unprojectStagePointToLocal(
        _ stagePoint: VectorPoint2D, worldMatrix: AffineMatrix2D?
    ) -> VectorPoint2D {
        projectPointToStage(stagePoint, worldMatrix: worldMatrix?.inverted())
    }

    public static func makeRectangle(
        x: Double, y: Double, width: Double, height: Double, cornerRadius: Double = 0
    ) -> VectorPath {
        let radius = min(cornerRadius, min(width, height) / 2)
        return rectangle(x: x, y: y, width: width, height: height, rx: radius, ry: radius)
    }

    private static func rectangle(
        x: Double, y: Double, width: Double, height: Double, rx: Double, ry: Double
    ) -> VectorPath {
        let right = x + width, bottom = y + height
        guard width > 0, height > 0, [x, y, right, bottom, rx, ry].allSatisfy(\.isFinite) else {
            return VectorPath(subpaths: [])
        }
        let rx = min(max(0, rx), width / 2)
        let ry = min(max(0, ry), height / 2)
        func point(_ x: Double, _ y: Double) -> VectorPoint2D { VectorPoint2D(x: x, y: y) }
        guard rx > 0, ry > 0 else {
            return polyline([point(x, y), point(right, y), point(right, bottom), point(x, bottom)], closed: true)
        }
        let kx = kappa * rx, ky = kappa * ry
        var builder = VectorPathBuilder()
        func line(_ end: VectorPoint2D) {
            if builder.current != end { builder.segment(to: end) }
        }
        builder.move(to: point(x + rx, y))
        line(point(right - rx, y))
        builder.segment(to: point(right, y + ry), first: point(right - rx + kx, y), second: point(right, y + ry - ky))
        line(point(right, bottom - ry))
        builder.segment(to: point(right - rx, bottom), first: point(right, bottom - ry + ky), second: point(right - rx + kx, bottom))
        line(point(x + rx, bottom))
        builder.segment(to: point(x, bottom - ry), first: point(x + rx - kx, bottom), second: point(x, bottom - ry + ky))
        line(point(x, y + ry))
        builder.segment(to: point(x + rx, y), first: point(x, y + ry - ky), second: point(x + rx - kx, y))
        builder.close()
        return builder.path
    }

    public static func makeEllipse(cx: Double, cy: Double, rx: Double, ry: Double) -> VectorPath {
        guard rx > 0, ry > 0, [cx + rx, cx - rx, cy + ry, cy - ry].allSatisfy(\.isFinite) else {
            return VectorPath(subpaths: [])
        }
        let points = [
            VectorPoint2D(x: cx + rx, y: cy), VectorPoint2D(x: cx, y: cy + ry),
            VectorPoint2D(x: cx - rx, y: cy), VectorPoint2D(x: cx, y: cy - ry)
        ]
        let tangents = [
            VectorPoint2D(x: 0, y: ry * kappa), VectorPoint2D(x: -rx * kappa, y: 0),
            VectorPoint2D(x: 0, y: -ry * kappa), VectorPoint2D(x: rx * kappa, y: 0)
        ]
        let anchors = zip(points, tangents).enumerated().map { index, pair in
            let (point, tangent) = pair
            return VectorNodeAnchor(id: String(index), point: point,
                                    handleIn: point - tangent, handleOut: point + tangent, kind: .symmetric)
        }
        return VectorPath(subpaths: [VectorSubpath(anchors: anchors, closed: true)])
    }

    public static func makeLine(from: VectorPoint2D, to: VectorPoint2D) -> VectorPath {
        polyline([from, to], closed: false)
    }

    public static func makePolygon(
        cx: Double, cy: Double, radius: Double, sides: Int, rotationDeg: Double = -90
    ) -> VectorPath {
        radialShape(cx: cx, cy: cy, radii: [radius], count: max(3, sides), rotationDeg: rotationDeg)
    }

    public static func makeStar(
        cx: Double, cy: Double, outerRadius: Double, innerRadius: Double, points: Int, rotationDeg: Double = -90
    ) -> VectorPath {
        let (count, overflow) = max(3, points).multipliedReportingOverflow(by: 2)
        guard !overflow else { return VectorPath(subpaths: []) }
        return radialShape(cx: cx, cy: cy, radii: [outerRadius, innerRadius], count: count, rotationDeg: rotationDeg)
    }

    public static func straightStarRatio(points: Int) -> Double? {
        guard points >= 5 else { return nil }
        let halfStep = Double.pi / Double(points)
        return cos(2 * halfStep) / cos(halfStep)
    }

    private static func radialShape(
        cx: Double, cy: Double, radii: [Double], count: Int, rotationDeg: Double
    ) -> VectorPath {
        guard radii.allSatisfy({ $0.isFinite && $0 >= 0 }), rotationDeg.isFinite, cx.isFinite, cy.isFinite else {
            return VectorPath(subpaths: [])
        }
        let rotation = rotationDeg.truncatingRemainder(dividingBy: 360) * .pi / 180
        let step = 2 * Double.pi / Double(count)
        let points = (0..<count).map { index in
            let angle = rotation + Double(index) * step
            let radius = radii[index % radii.count]
            return VectorPoint2D(x: cx + radius * cos(angle), y: cy + radius * sin(angle))
        }
        return polyline(points, closed: true)
    }

    public static func makeFreehandPath(
        points: [VectorPoint2D], tolerance: Double = 2.0, smooth: Bool = true
    ) -> VectorPath {
        var samples: [VectorPoint2D] = []
        for point in points where point.isFinitePoint && samples.last != point { samples.append(point) }
        guard samples.count > 1 else { return polyline(samples, closed: false) }
        let tolerance = tolerance.isFinite ? max(0, tolerance) : 2
        var kept = Array(repeating: false, count: samples.count)
        kept[0] = true
        kept[samples.count - 1] = true
        var pending = [(0, samples.count - 1)]
        while let (start, end) = pending.popLast() {
            var distance = tolerance
            var split: Int?
            for index in (start + 1)..<end {
                let candidate = distanceToSegment(samples[index], from: samples[start], to: samples[end])
                if candidate > distance {
                    distance = candidate
                    split = index
                }
            }
            if let split {
                kept[split] = true
                pending.append((start, split))
                pending.append((split, end))
            }
        }
        let simplified = samples.indices.filter { kept[$0] }.map { samples[$0] }
        guard smooth, simplified.count > 2 else { return polyline(simplified, closed: false) }
        let last = simplified.count - 1
        let anchors = simplified.enumerated().map { index, point in
            let tangent = (simplified[min(index + 1, last)] - simplified[max(index - 1, 0)]) * (1.0 / 6)
            return VectorNodeAnchor(id: String(index), point: point,
                                    handleIn: index > 0 ? point - tangent : nil,
                                    handleOut: index < last ? point + tangent : nil,
                                    kind: index > 0 && index < last ? .symmetric : .smooth)
        }
        return VectorPath(subpaths: [VectorSubpath(anchors: anchors, closed: false)])
    }

    public static func transformed(_ path: VectorPath, by matrix: AffineMatrix2D) -> VectorPath {
        func project(_ point: VectorPoint2D) -> VectorPoint2D {
            projectPointToStage(point, worldMatrix: matrix)
        }
        return VectorPath(subpaths: path.subpaths.map { subpath in
            VectorSubpath(anchors: subpath.anchors.map { anchor in
                VectorNodeAnchor(id: anchor.id, point: project(anchor.point),
                                 handleIn: anchor.handleIn.map(project), handleOut: anchor.handleOut.map(project),
                                 kind: anchor.kind)
            }, closed: subpath.closed)
        })
    }

    public static func boundingBox(of path: VectorPath) -> LayerRect? {
        guard let first = path.subpaths.lazy.compactMap({ $0.anchors.first?.point }).first else { return nil }
        var low = first, high = first
        func include(_ point: VectorPoint2D) {
            low = VectorPoint2D(x: min(low.x, point.x), y: min(low.y, point.y))
            high = VectorPoint2D(x: max(high.x, point.x), y: max(high.y, point.y))
        }
        for subpath in path.subpaths {
            for anchor in subpath.anchors { include(anchor.point) }
            for index in 0..<subpath.segmentCount {
                let curve = subpath.segment(at: index)
                if curve.isLine { continue }
                for axis in [\VectorPoint2D.x, \VectorPoint2D.y] {
                    let coordinates = [curve.p0, curve.p1, curve.p2, curve.p3].map { $0[keyPath: axis] }
                    for t in extrema(coordinates[0], coordinates[1], coordinates[2], coordinates[3]) where t > 0 && t < 1 {
                        include(curve.point(at: t))
                    }
                }
            }
        }
        let size = high - low
        return LayerRect(x: low.x, y: low.y, width: size.x, height: size.y,
                         pivotX: low.x + size.x / 2, pivotY: low.y + size.y / 2)
    }

    public static func flatten(_ path: VectorPath, tolerance: Double = 0.5) -> [[VectorPoint2D]] {
        let tolerance = tolerance.isFinite && tolerance > 0 ? tolerance : 0.5
        return path.subpaths.compactMap { subpath in
            guard let start = subpath.anchors.first?.point else { return nil }
            var points = [start]
            func flattenCurve(_ curve: VectorCubic, depth: Int) {
                // The maximum depth limits work when tolerances are below coordinate precision.
                if curve.isLine || depth == 20 ||
                    max(distanceToSegment(curve.p1, from: curve.p0, to: curve.p3),
                        distanceToSegment(curve.p2, from: curve.p0, to: curve.p3)) <= tolerance {
                    points.append(curve.p3)
                } else {
                    let (left, right) = curve.split(at: 0.5)
                    flattenCurve(left, depth: depth + 1)
                    flattenCurve(right, depth: depth + 1)
                }
            }
            for index in 0..<subpath.segmentCount {
                flattenCurve(subpath.segment(at: index), depth: 0)
            }
            return points
        }
    }

    private static func distanceToSegment(_ point: VectorPoint2D, from: VectorPoint2D, to: VectorPoint2D) -> Double {
        let edge = to - from
        let length = edge.length
        guard length > 0 else { return point.distance(to: from) }
        let unit = edge * (1 / length)
        let difference = point - from
        let projection = min(length, max(0, difference.x * unit.x + difference.y * unit.y))
        return (difference - unit * projection).length
    }

    private static func extrema(_ p0: Double, _ p1: Double, _ p2: Double, _ p3: Double) -> [Double] {
        let d0 = p1 - p0, d1 = p2 - p1, d2 = p3 - p2
        let scale = max(abs(d0), abs(d1), abs(d2))
        guard scale > 0, scale.isFinite else { return [] }
        let c = d0 / scale, middle = d1 / scale, end = d2 / scale
        let a = c - 2 * middle + end, b = 2 * (middle - c)
        if a == 0 { return b == 0 ? [] : [-c / b] }
        let discriminant = b * b - 4 * a * c
        guard discriminant >= 0 else { return [] }
        let q = -0.5 * (b + copysign(sqrt(discriminant), b))
        return q == 0 ? [-b / (2 * a)] : [q / a, c / q]
    }

    private static func polyline(_ points: [VectorPoint2D], closed: Bool) -> VectorPath {
        guard !points.isEmpty, points.allSatisfy(\.isFinitePoint) else { return VectorPath(subpaths: []) }
        var builder = VectorPathBuilder()
        builder.move(to: points[0])
        for point in points.dropFirst() { builder.segment(to: point) }
        if closed { builder.close() }
        return builder.path
    }

    private static func optionalPoint(_ x: Double?, _ y: Double?) -> VectorPoint2D? {
        guard let x, let y else { return nil }
        return VectorPoint2D(x: x, y: y)
    }

    // SVG endpoint parameterization, with each cubic spanning at most a quarter turn.
    private static func arc(
        from start: VectorPoint2D, to end: VectorPoint2D, rx: Double, ry: Double,
        rotation: Double, large: Bool, sweep: Bool
    ) -> [VectorCubic]? {
        if start == end { return [] }
        func line() -> [VectorCubic] {
            [VectorCubic(from: VectorNodeAnchor(id: "0", point: start), to: VectorNodeAnchor(id: "1", point: end))]
        }
        guard rx > 0, ry > 0 else { return line() }
        let angle = rotation.truncatingRemainder(dividingBy: 360) * .pi / 180
        let cosine = cos(angle), sine = sin(angle)
        let delta = start * 0.5 - end * 0.5
        var unit = VectorPoint2D(x: (cosine * delta.x + sine * delta.y) / rx,
                                 y: (-sine * delta.x + cosine * delta.y) / ry)
        let requiredScale = unit.length
        guard requiredScale.isFinite else { return nil }
        guard requiredScale > 0 else { return line() }
        let scale = max(1, requiredScale)
        let radiusX = rx * scale, radiusY = ry * scale
        guard radiusX.isFinite, radiusY.isFinite else { return nil }
        unit = unit * (1 / scale)
        let chord = min(1, requiredScale)
        let centerFactor = sqrt(max(0, (1 - chord) * (1 + chord))) * (large == sweep ? -1.0 : 1.0)
        let center = VectorPoint2D(x: (unit.y / chord) * centerFactor, y: (-unit.x / chord) * centerFactor)
        let begin = atan2(unit.y - center.y, unit.x - center.x)
        let shortTurn = 2 * asin(chord)
        let turn = (large ? 2 * Double.pi - shortTurn : shortTurn) * (sweep ? 1 : -1)
        let quarterTurns = abs(turn) / (.pi / 2)
        let count = max(1, Int(ceil(quarterTurns - 8 * Double.ulpOfOne)))
        let step = turn / Double(count)

        func ellipseVector(_ x: Double, _ y: Double) -> VectorPoint2D {
            VectorPoint2D(x: cosine * (radiusX * x) - sine * (radiusY * y),
                          y: sine * (radiusX * x) + cosine * (radiusY * y))
        }
        let factor = 4.0 / 3 * tan(step / 4)
        var current = start
        var result: [VectorCubic] = []
        for index in 0..<count {
            let startAngle = begin + Double(index) * step
            let endAngle = startAngle + step
            let halfway = Double(index + 1) * step / 2
            let chordFactor = 2 * sin(halfway)
            let next = index == count - 1
                ? end
                : start + ellipseVector(-sin(begin + halfway) * chordFactor, cos(begin + halfway) * chordFactor)
            let outgoing = current + ellipseVector(-sin(startAngle) * factor, cos(startAngle) * factor)
            let incoming = next - ellipseVector(-sin(endAngle) * factor, cos(endAngle) * factor)
            guard next.isFinitePoint, outgoing.isFinitePoint, incoming.isFinitePoint else { return nil }
            result.append(VectorCubic(p0: current, p1: outgoing, p2: incoming, p3: next, isLine: false))
            current = next
        }
        return result
    }
}

extension VectorPath {
    /// A closing command or a cubic ending at the first point adds no editable anchor.
    public var anchorCount: Int { subpaths.reduce(0) { $0 + $1.anchors.count } }

    /// Keep each editable coordinate round-trippable. A scaled parent can turn
    /// rounding an untouched point to two decimals into a visible displacement.
    public var sourcePathData: String {
        serialize { value in
            if value == 0 { return "0" }
            let text = String(value)
            return text.hasSuffix(".0") ? String(text.dropLast(2)) : text
        }
    }

    public func toSVGPathData(precision: Int = 2) -> String {
        let digits = min(340, max(0, precision))
        let locale = Locale(identifier: "en_US_POSIX")
        func format(_ value: Double) -> String {
            var result = String(format: "%.*f", locale: locale, digits, value)
            if digits > 0, result.contains(".") {
                while result.last == "0" { result.removeLast() }
                if result.last == "." { result.removeLast() }
            }
            return result == "-0" ? "0" : result
        }

        return serialize(format)
    }

    private func serialize(_ format: (Double) -> String) -> String {
        VectorPathEngine.toLegacyAnchors(self).map { anchor in
            switch anchor.command {
            case .close:
                return "Z"
            case .cubic:
                let coordinates = [anchor.c1x ?? anchor.x, anchor.c1y ?? anchor.y,
                                   anchor.c2x ?? anchor.x, anchor.c2y ?? anchor.y, anchor.x, anchor.y]
                return "C" + coordinates.map(format).joined(separator: " ")
            default:
                return anchor.command.rawValue + format(anchor.x) + " " + format(anchor.y)
            }
        }.joined(separator: " ")
    }
}

struct VectorCubic {
    let p0: VectorPoint2D
    let p1: VectorPoint2D
    let p2: VectorPoint2D
    let p3: VectorPoint2D
    let isLine: Bool

    init(p0: VectorPoint2D, p1: VectorPoint2D, p2: VectorPoint2D, p3: VectorPoint2D, isLine: Bool) {
        self.p0 = p0
        self.p1 = p1
        self.p2 = p2
        self.p3 = p3
        self.isLine = isLine
    }

    init(from: VectorNodeAnchor, to: VectorNodeAnchor) {
        let isLine = from.handleOut == nil && to.handleIn == nil
        self.init(
            p0: from.point,
            p1: from.handleOut ?? (isLine ? Self.mix(from.point, to.point, 1.0 / 3) : from.point),
            p2: to.handleIn ?? (isLine ? Self.mix(from.point, to.point, 2.0 / 3) : to.point),
            p3: to.point, isLine: isLine
        )
    }

    private static func mix(_ a: VectorPoint2D, _ b: VectorPoint2D, _ t: Double) -> VectorPoint2D {
        a * (1 - t) + b * t
    }

    func split(at t: Double) -> (VectorCubic, VectorCubic) {
        let a = Self.mix(p0, p1, t), b = Self.mix(p1, p2, t), c = Self.mix(p2, p3, t)
        let d = Self.mix(a, b, t), e = Self.mix(b, c, t)
        let cut = Self.mix(d, e, t)
        return (VectorCubic(p0: p0, p1: a, p2: d, p3: cut, isLine: isLine),
                VectorCubic(p0: cut, p1: e, p2: c, p3: p3, isLine: isLine))
    }

    func point(at t: Double) -> VectorPoint2D {
        split(at: t).0.p3
    }
}

extension VectorSubpath {
    var segmentCount: Int { closed ? anchors.count : max(0, anchors.count - 1) }

    func segment(at index: Int) -> VectorCubic {
        VectorCubic(from: anchors[index], to: anchors[(index + 1) % anchors.count])
    }
}

private extension VectorPoint2D {
    static var zeroPoint: Self { Self(x: 0, y: 0) }
    var isFinitePoint: Bool { x.isFinite && y.isFinite }
}

private struct VectorPathBuilder {
    private var subpaths: [VectorSubpath] = []
    private var nextAnchor = 0

    var current: VectorPoint2D? {
        guard let last = subpaths.last else { return nil }
        return (last.closed ? last.anchors.first : last.anchors.last)?.point
    }

    var path: VectorPath { VectorPath(subpaths: subpaths) }

    var lastSegmentIsFinite: Bool {
        guard let last = subpaths.last else { return true }
        return last.anchors.suffix(2).allSatisfy { anchor in
            anchor.point.isFinitePoint && (anchor.handleIn?.isFinitePoint ?? true)
                && (anchor.handleOut?.isFinitePoint ?? true)
        }
    }

    mutating func move(to point: VectorPoint2D) {
        let anchor = newAnchor(point: point)
        subpaths.append(VectorSubpath(anchors: [anchor], closed: false))
    }

    mutating func segment(to point: VectorPoint2D, first: VectorPoint2D? = nil, second: VectorPoint2D? = nil) {
        guard let current else { return }
        if subpaths.last?.closed == true { move(to: current) }
        let subpath = subpaths.count - 1
        let previous = subpaths[subpath].anchors.count - 1
        subpaths[subpath].anchors[previous].handleOut = first
        Self.inferKind(&subpaths[subpath].anchors[previous])
        let end = newAnchor(point: point, incoming: second)
        subpaths[subpath].anchors.append(end)
    }

    mutating func quadratic(to point: VectorPoint2D, control: VectorPoint2D) {
        guard let start = current else { return }
        segment(to: point, first: start * (1.0 / 3) + control * (2.0 / 3),
                second: point * (1.0 / 3) + control * (2.0 / 3))
    }

    mutating func close() {
        guard let last = subpaths.indices.last, !subpaths[last].closed else { return }
        if subpaths[last].anchors.count > 1,
           subpaths[last].anchors.first?.point == subpaths[last].anchors.last?.point {
            let end = subpaths[last].anchors.removeLast()
            subpaths[last].anchors[0].handleIn = end.handleIn
            Self.inferKind(&subpaths[last].anchors[0])
        }
        subpaths[last].closed = true
    }

    private mutating func newAnchor(point: VectorPoint2D, incoming: VectorPoint2D? = nil) -> VectorNodeAnchor {
        defer { nextAnchor += 1 }
        return VectorNodeAnchor(id: String(nextAnchor), point: point, handleIn: incoming)
    }

    private static func inferKind(_ anchor: inout VectorNodeAnchor) {
        guard let incoming = anchor.handleIn, let outgoing = anchor.handleOut else { return }
        let a = incoming - anchor.point, b = outgoing - anchor.point
        let ra = a.length, rb = b.length
        guard ra > 0, rb > 0, (a * (1 / ra) + b * (1 / rb)).length <= 1e-9 else { return }
        anchor.kind = abs(ra - rb) <= max(ra, rb) * 1e-9 ? .symmetric : .smooth
    }
}

private struct SVGPathScanner {
    private let source: String
    private var cursor: String.Index

    init(_ source: String) {
        self.source = source
        cursor = source.startIndex
    }

    var error: SVGPathParser.PathError { .invalidPath(offset: source[..<cursor].utf16.count) }

    var next: Character? {
        mutating get {
            skipSpaces()
            return cursor == source.endIndex ? nil : source[cursor]
        }
    }

    mutating func take() -> Character {
        let character = source[cursor]
        source.formIndex(after: &cursor)
        return character
    }

    mutating func point(allowComma: Bool) throws -> VectorPoint2D {
        let x = try number(allowComma: allowComma)
        return VectorPoint2D(x: x, y: try number(allowComma: true))
    }

    mutating func number(allowComma: Bool) throws -> Double {
        separator(allowComma: allowComma)
        let number = /[+-]?(?:[0-9]+\.?[0-9]*|\.[0-9]+)(?:[eE][+-]?[0-9]+)?/
        guard let match = source[cursor...].prefixMatch(of: number),
              let value = Double(match.output), value.isFinite else { throw error }
        cursor = match.range.upperBound
        return value
    }

    mutating func flag() throws -> Bool {
        separator(allowComma: true)
        guard cursor < source.endIndex, source[cursor] == "0" || source[cursor] == "1" else { throw error }
        return take() == "1"
    }

    private mutating func separator(allowComma: Bool) {
        skipSpaces()
        if allowComma, cursor < source.endIndex, source[cursor] == "," {
            source.formIndex(after: &cursor)
            skipSpaces()
        }
    }

    private mutating func skipSpaces() {
        while cursor < source.endIndex, " \t\n\r\r\n\u{000C}".contains(source[cursor]) {
            source.formIndex(after: &cursor)
        }
    }
}

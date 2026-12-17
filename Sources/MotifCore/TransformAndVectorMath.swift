import CoreGraphics
import Foundation

public struct AffineMatrix2D: Sendable, Codable, Equatable {
    public var a: Double
    public var b: Double
    public var c: Double
    public var d: Double
    public var tx: Double
    public var ty: Double

    public init(a: Double, b: Double, c: Double, d: Double, tx: Double, ty: Double) {
        self.a = a
        self.b = b
        self.c = c
        self.d = d
        self.tx = tx
        self.ty = ty
    }

    public static let identity = Self(a: 1, b: 0, c: 0, d: 1, tx: 0, ty: 0)

    public static func translation(dx: Double, dy: Double) -> Self {
        Self(a: 1, b: 0, c: 0, d: 1, tx: dx, ty: dy)
    }

    public static func scale(sx: Double, sy: Double) -> Self {
        Self(a: sx, b: 0, c: 0, d: sy, tx: 0, ty: 0)
    }

    public static func rotation(_ radians: Double) -> Self {
        let cosine = cos(radians), sine = sin(radians)
        return Self(a: cosine, b: sine, c: -sine, d: cosine, tx: 0, ty: 0)
    }

    // Column-vector composition applies the right-hand matrix first.
    public func multiplied(by rhs: Self) -> Self {
        Self(
            a: a * rhs.a + c * rhs.b, b: b * rhs.a + d * rhs.b,
            c: a * rhs.c + c * rhs.d, d: b * rhs.c + d * rhs.d,
            tx: a * rhs.tx + c * rhs.ty + tx, ty: b * rhs.tx + d * rhs.ty + ty
        )
    }

    public func inverted() -> Self? {
        let determinant = a * d - b * c
        guard determinant.isFinite, determinant != 0 else { return nil }
        let ia = d / determinant, ib = -b / determinant, ic = -c / determinant, id = a / determinant
        let ix = -(ia * tx + ic * ty), iy = -(ib * tx + id * ty)
        guard [ia, ib, ic, id, ix, iy].allSatisfy(\.isFinite) else { return nil }
        return Self(a: ia, b: ib, c: ic, d: id, tx: ix, ty: iy)
    }

    public func apply(point: CGPoint) -> CGPoint {
        CGPoint(x: a * point.x + c * point.y + tx, y: b * point.x + d * point.y + ty)
    }

    public func apply(vector: CGVector) -> CGVector {
        CGVector(dx: a * vector.dx + c * vector.dy, dy: b * vector.dx + d * vector.dy)
    }

    public func decompose() -> (tx: Double, ty: Double, sx: Double, sy: Double, rotationRad: Double) {
        let sx = hypot(a, b)
        guard sx > 0 else { return (tx, ty, 0, hypot(c, d), atan2(-c, d)) }
        let sy = (a / sx) * d - (b / sx) * c
        return (tx, ty, sx, sy, atan2(b, a))
    }

    public static func pivotTransform(delta: TransformDelta) -> Self {
        let x = delta.pivotX ?? 0, y = delta.pivotY ?? 0
        return translation(dx: x + delta.dx, dy: y + delta.dy)
            .multiplied(by: rotation(delta.rotation * .pi / 180))
            .multiplied(by: scale(sx: delta.scaleX, sy: delta.scaleY))
            .multiplied(by: translation(dx: -x, dy: -y))
    }
}

public struct SVGPathParser: Sendable {
    public enum ControlHandle: String, Sendable, Codable, Hashable {
        case c1
        case c2
        case q1
    }

    public enum PathError: Error, Sendable, Codable, Equatable {
        case invalidPath(offset: Int)
        case unknownAnchor
        case unknownHandle
        case invalidCoordinate
    }

    public private(set) var anchors: [SVGPathAnchor]

    public init(_ source: String) throws {
        anchors = try Self.parse(source)
    }

    public static func parse(_ source: String) throws -> [SVGPathAnchor] {
        let number = /[+-]?(?:[0-9]+\.?[0-9]*|\.[0-9]+)(?:[eE][+-]?[0-9]+)?/
        let lengths: [Character: Int] = ["M": 2, "L": 2, "H": 1, "V": 1, "C": 6, "S": 4, "Q": 4, "T": 2, "Z": 0]
        var cursor = source.startIndex
        var repeated: Character?
        var result: [SVGPathAnchor] = []
        var current = CGPoint.zero
        var subpath: CGPoint?

        func skipWhitespace() {
            while cursor < source.endIndex && " \t\n\r\r\n\u{000C}".contains(source[cursor]) {
                source.formIndex(after: &cursor)
            }
        }

        func invalid() -> PathError {
            .invalidPath(offset: source[..<cursor].utf16.count)
        }

        while true {
            skipWhitespace()
            guard cursor < source.endIndex else { break }

            let explicit = source[cursor].isASCII && source[cursor].isLetter
            let token = explicit ? source[cursor] : repeated
            guard let token else { throw invalid() }
            let type = Character(token.uppercased())
            guard let length = lengths[type], subpath != nil || type == "M" else { throw invalid() }
            if explicit { source.formIndex(after: &cursor) }
            var values: [Double] = []
            for index in 0..<length {
                skipWhitespace()
                if (index > 0 || !explicit) && cursor < source.endIndex && source[cursor] == "," {
                    source.formIndex(after: &cursor)
                    skipWhitespace()
                }
                guard let match = source[cursor...].prefixMatch(of: number),
                      let value = Double(match.output), value.isFinite else { throw invalid() }
                values.append(value)
                cursor = match.range.upperBound
            }

            let relative = token != type
            let offset = relative ? current : .zero
            func point(_ index: Int) -> CGPoint {
                CGPoint(x: offset.x + values[index], y: offset.y + values[index + 1])
            }
            func reflection(_ x: Double?, _ y: Double?) -> CGPoint {
                guard let x, let y else { return current }
                return CGPoint(x: current.x + (current.x - x), y: current.y + (current.y - y))
            }
            let last = result.last
            var anchor = SVGPathAnchor(index: result.count, command: .line, x: current.x, y: current.y)
            let end: CGPoint
            switch type {
            case "M":
                end = point(0)
                subpath = end
                anchor.command = .move
            case "L":
                end = point(0)
            case "H":
                end = CGPoint(x: offset.x + values[0], y: current.y)
            case "V":
                end = CGPoint(x: current.x, y: offset.y + values[0])
            case "C", "S":
                let first = type == "C" ? point(0) : reflection(last?.c2x, last?.c2y)
                let second = point(length - 4)
                anchor.command = .cubic
                anchor.c1x = first.x
                anchor.c1y = first.y
                anchor.c2x = second.x
                anchor.c2y = second.y
                end = point(length - 2)
            case "Q", "T":
                let handle = type == "Q" ? point(0) : reflection(last?.qx, last?.qy)
                anchor.command = .quadratic
                anchor.qx = handle.x
                anchor.qy = handle.y
                end = point(length - 2)
            default:
                guard let subpath else { throw invalid() }
                anchor.command = .close
                end = subpath
            }
            anchor.x = end.x
            anchor.y = end.y
            guard coordinates(anchor).compactMap({ $0 }).allSatisfy(\.isFinite) else { throw invalid() }
            result.append(anchor)
            current = end
            switch type {
            case "M": repeated = relative ? "l" : "L"
            case "Z": repeated = nil
            default: repeated = token
            }
        }
        return result
    }

    public mutating func moveAnchor(index: Int, dx: Double, dy: Double) throws {
        guard let position = anchors.firstIndex(where: { $0.index == index }),
              let start = anchors[...position].lastIndex(where: { $0.command == .move }) else {
            throw PathError.unknownAnchor
        }
        let target = anchors[position].command == .close ? start : position
        var updated = anchors
        var previousMoved = false
        let movingSubpathStart = target == start
        for index in start..<updated.endIndex {
            if index > start && updated[index].command == .move { break }
            let moved = index == target || (movingSubpathStart && updated[index].command == .close)
            if moved {
                updated[index].x += dx
                updated[index].y += dy
                guard updated[index].x.isFinite, updated[index].y.isFinite else { throw PathError.invalidCoordinate }
                try Self.offset(&updated[index], handle: .c2, dx: dx, dy: dy)
            }
            if previousMoved {
                try Self.offset(&updated[index], handle: .c1, dx: dx, dy: dy)
            }
            if moved || previousMoved {
                try Self.offset(&updated[index], handle: .q1, dx: dx, dy: dy)
            }
            previousMoved = moved
        }
        anchors = updated
    }

    public mutating func moveControlHandle(index: Int, handle: ControlHandle, dx: Double, dy: Double) throws {
        guard let position = anchors.firstIndex(where: { $0.index == index }) else {
            throw PathError.unknownAnchor
        }
        try Self.offset(&anchors[position], handle: handle, dx: dx, dy: dy, required: true)
    }

    public static func serialize(_ anchors: [SVGPathAnchor]) throws -> String {
        if let first = anchors.first, first.command != .move { throw PathError.unknownAnchor }
        return try anchors.map { anchor in
            if anchor.command == .close { return "Z" }
            let values = try coordinates(anchor).map { value -> String in
                guard let value, value.isFinite else { throw PathError.invalidCoordinate }
                if value == 0 { return "0" }
                let text = String(value)
                return text.hasSuffix(".0") ? String(text.dropLast(2)) : text.replacingOccurrences(of: ".0e", with: "e")
            }
            return anchor.command.rawValue + values.joined(separator: " ")
        }.joined(separator: " ")
    }

    private static func coordinates(_ anchor: SVGPathAnchor) -> [Double?] {
        switch anchor.command {
        case .cubic: [anchor.c1x, anchor.c1y, anchor.c2x, anchor.c2y, anchor.x, anchor.y]
        case .quadratic: [anchor.qx, anchor.qy, anchor.x, anchor.y]
        default: [anchor.x, anchor.y]
        }
    }

    private static func offset(
        _ anchor: inout SVGPathAnchor, handle: ControlHandle, dx: Double, dy: Double, required: Bool = false
    ) throws {
        let keys: (WritableKeyPath<SVGPathAnchor, Double?>, WritableKeyPath<SVGPathAnchor, Double?>)
        switch handle {
        case .c1: keys = (\.c1x, \.c1y)
        case .c2: keys = (\.c2x, \.c2y)
        case .q1: keys = (\.qx, \.qy)
        }
        guard let x = anchor[keyPath: keys.0], let y = anchor[keyPath: keys.1] else {
            if required { throw PathError.unknownHandle }
            return
        }
        guard (x + dx).isFinite, (y + dy).isFinite else { throw PathError.invalidCoordinate }
        anchor[keyPath: keys.0] = x + dx
        anchor[keyPath: keys.1] = y + dy
    }
}

public struct VectorSessionCoordinator: Sendable {
    private struct Context: Equatable, Sendable {
        let project: URL
        let objectId: String
        let definitionFile: String
    }

    private var context: Context?
    public private(set) var authorizedChoice: EditScopeChoice?

    public init() {}

    public var needsAuthorization: Bool { context != nil && authorizedChoice == nil }

    public mutating func enter(project: URL, objectId: String, definitionFile: String?) {
        guard let definitionFile else {
            exit()
            return
        }
        let next = Context(project: project.standardizedFileURL, objectId: objectId, definitionFile: definitionFile)
        if context != next {
            authorizedChoice = nil
            context = next
        }
    }

    public mutating func authorize(_ choice: EditScopeChoice) {
        if context != nil { authorizedChoice = choice }
    }

    public mutating func externalDiskEdit() {
        authorizedChoice = nil
    }

    public mutating func exit() {
        context = nil
        authorizedChoice = nil
    }
}

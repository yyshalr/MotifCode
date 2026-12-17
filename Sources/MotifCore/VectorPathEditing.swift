import Foundation

// VectorCraft v0.25.3 (26330f3f, MIT OR Apache-2.0), crates/tools/src/{pen,direct}.rs.

public struct PenToolSession: Sendable {
    public let dragThreshold = 3.0
    public let closeTolerance = 10.0
    public private(set) var draft = VectorSubpath()
    public private(set) var hoverPoint: VectorPoint2D?

    private struct Press: Sendable {
        var anchor: VectorNodeAnchor
        let origin: VectorPoint2D
        let closing: Bool
        var dragged = false
        var altKey: Bool
        var shiftKey = false
    }

    private var press: Press?

    public init() {}

    public var isClosingOnFirstAnchor: Bool {
        press?.closing ?? hoverPoint.map(canClose(at:)) ?? false
    }

    public mutating func pointerDown(at point: VectorPoint2D, altKey: Bool = false) {
        guard press == nil, !draft.closed else { return }
        let closing = canClose(at: point)
        let anchor = closing ? draft.anchors[0] : VectorNodeAnchor(point: point)
        press = Press(anchor: anchor, origin: point, closing: closing, altKey: altKey)
        hoverPoint = nil
    }

    public mutating func pointerDrag(to point: VectorPoint2D, altKey: Bool = false, shiftKey: Bool = false) {
        guard var press else { return }
        press.altKey = altKey
        press.shiftKey = shiftKey
        press.dragged = press.dragged || point.distance(to: press.origin) > dragThreshold
        if press.dragged {
            let anchorPoint = press.anchor.point
            var delta = point - anchorPoint
            if shiftKey {
                let step = Double.pi / 4
                let angle = (atan2(delta.y, delta.x) / step).rounded() * step
                delta = VectorPoint2D(x: cos(angle), y: sin(angle)) * delta.length
            }
            if press.closing {
                if altKey {
                    press.anchor.kind = .corner
                } else if press.anchor.kind == .symmetric {
                    // Shaping the closing segment keeps the original outgoing handle length.
                    press.anchor.kind = .smooth
                }
                VectorPathEngine.updateHandle(&press.anchor, outgoing: false, to: anchorPoint - delta)
            } else {
                press.anchor.handleOut = anchorPoint + delta
                press.anchor.kind = altKey ? .corner : .symmetric
                if !altKey { press.anchor.handleIn = anchorPoint - delta }
            }
        }
        self.press = press
    }

    public mutating func pointerUp(at point: VectorPoint2D) {
        guard let press else { return }
        pointerDrag(to: point, altKey: press.altKey, shiftKey: press.shiftKey)
        commitPress()
    }

    public mutating func pointerMove(to point: VectorPoint2D) {
        guard press == nil, !draft.closed else { return }
        hoverPoint = point
    }

    public mutating func finishOpen() -> VectorPath? {
        commitPress()
        guard !draft.closed, draft.anchors.count >= 2 else { return nil }
        let result = VectorPath(subpaths: [draft])
        cancel()
        return result
    }

    public mutating func closeAndFinish() -> VectorPath? {
        commitPress()
        guard draft.anchors.count >= 2 else { return nil }
        if !draft.closed {
            draft.closed = true
            draft.anchors[0].handleIn = nil
            draft.anchors[0].kind = .corner
        }
        let result = VectorPath(subpaths: [draft])
        cancel()
        return result
    }

    public mutating func cancel() {
        draft = VectorSubpath()
        press = nil
        hoverPoint = nil
    }

    public func currentPreviewPath() -> VectorPath {
        var preview = draft
        if let press {
            Self.apply(press, to: &preview)
        } else if let hoverPoint, !draft.closed, let last = draft.anchors.last, last.point != hoverPoint {
            if canClose(at: hoverPoint) {
                preview.closed = true
                preview.anchors[0].handleIn = nil
                preview.anchors[0].kind = .corner
            } else {
                preview.anchors.append(VectorNodeAnchor(id: "pen-preview", point: hoverPoint))
            }
        }
        return VectorPath(subpaths: preview.anchors.isEmpty ? [] : [preview])
    }

    private func canClose(at point: VectorPoint2D) -> Bool {
        !draft.closed && draft.anchors.count >= 2 && draft.anchors[0].point.distance(to: point) <= closeTolerance
    }

    private mutating func commitPress() {
        guard let press else { return }
        Self.apply(press, to: &draft)
        self.press = nil
    }

    private static func apply(_ press: Press, to subpath: inout VectorSubpath) {
        if press.closing {
            subpath.closed = true
            subpath.anchors[0] = press.anchor
            if !press.dragged {
                subpath.anchors[0].handleIn = nil
                subpath.anchors[0].kind = .corner
            }
        } else {
            subpath.anchors.append(press.anchor)
        }
    }
}

extension VectorPathEngine {
    public static func moveAnchor(
        in path: VectorPath, subpath: Int, anchor: Int, dx: Double, dy: Double
    ) -> VectorPath {
        guard path.hasAnchor(subpath, anchor), dx.isFinite, dy.isFinite else { return path }
        var result = path
        let delta = VectorPoint2D(x: dx, y: dy)
        var node = result.subpaths[subpath].anchors[anchor]
        node.point = node.point + delta
        node.handleIn = node.handleIn.map { $0 + delta }
        node.handleOut = node.handleOut.map { $0 + delta }
        result.subpaths[subpath].anchors[anchor] = node
        return result
    }

    public static func moveHandle(
        in path: VectorPath, subpath: Int, anchor: Int, isOutgoing: Bool, to point: VectorPoint2D,
        breakSymmetry: Bool = false
    ) -> VectorPath {
        guard path.hasAnchor(subpath, anchor), point.x.isFinite, point.y.isFinite else { return path }
        var result = path
        if breakSymmetry { result.subpaths[subpath].anchors[anchor].kind = .corner }
        updateHandle(&result.subpaths[subpath].anchors[anchor], outgoing: isOutgoing, to: point)
        return result
    }

    fileprivate static func updateHandle(_ anchor: inout VectorNodeAnchor, outgoing: Bool, to point: VectorPoint2D) {
        let handle = outgoing ? \VectorNodeAnchor.handleOut : \.handleIn
        let opposite = outgoing ? \VectorNodeAnchor.handleIn : \.handleOut
        anchor[keyPath: handle] = point
        let delta = point - anchor.point
        switch anchor.kind {
        case .corner:
            break
        case .symmetric:
            anchor[keyPath: opposite] = anchor.point - delta
        case .smooth:
            if let other = anchor[keyPath: opposite], delta.length > 0 {
                anchor[keyPath: opposite] = anchor.point - delta * (other.distance(to: anchor.point) / delta.length)
            }
        }
    }

    public static func setAnchorKind(
        in path: VectorPath, subpath: Int, anchor: Int, kind: VectorAnchorKind
    ) -> VectorPath {
        guard path.hasAnchor(subpath, anchor) else { return path }
        let source = path.subpaths[subpath]
        var node = source.anchors[anchor]
        guard node.kind != kind else { return path }
        if kind != .corner {
            let count = source.anchors.count
            let previous = anchor > 0 || source.closed ? source.anchors[(anchor + count - 1) % count].point : node.point
            let next = anchor + 1 < count || source.closed ? source.anchors[(anchor + 1) % count].point : node.point
            let incoming = node.handleIn.map { node.point - $0 }
            let outgoing = node.handleOut.map { $0 - node.point }
            let candidates = node.kind == .corner
                ? [next - previous, outgoing, incoming, next - node.point, node.point - previous]
                : [outgoing, incoming, next - previous, next - node.point, node.point - previous]
            if let tangent = candidates.compactMap({ $0 }).first(where: { $0.length > 0 }) {
                let direction = tangent * (1 / tangent.length)
                let before = incoming?.length ?? node.point.distance(to: previous) / 3
                let after = outgoing?.length ?? node.point.distance(to: next) / 3
                let symmetricLength = (before + after) / 2
                node.handleIn = node.point - direction * (kind == .symmetric ? symmetricLength : before)
                node.handleOut = node.point + direction * (kind == .symmetric ? symmetricLength : after)
            }
        }
        node.kind = kind
        var result = path
        result.subpaths[subpath].anchors[anchor] = node
        return result
    }

    public static func insertAnchor(in path: VectorPath, subpath: Int, segmentIndex: Int, t: Double) -> VectorPath {
        guard path.subpaths.indices.contains(subpath), (0...1).contains(t) else { return path }
        var result = path
        var edited = result.subpaths[subpath]
        guard (0..<edited.segmentCount).contains(segmentIndex) else { return path }
        let curve = edited.segment(at: segmentIndex)
        let end = (segmentIndex + 1) % edited.anchors.count
        let (left, right) = curve.split(at: t)
        var middle = VectorNodeAnchor(point: left.p3)
        if !curve.isLine {
            edited.anchors[segmentIndex].handleOut = left.p1
            edited.anchors[end].handleIn = right.p2
            for index in Set([segmentIndex, end]) where edited.anchors[index].kind == .symmetric {
                let node = edited.anchors[index]
                if let incoming = node.handleIn, let outgoing = node.handleOut,
                   abs(incoming.distance(to: node.point) - outgoing.distance(to: node.point)) > 1e-9 {
                    edited.anchors[index].kind = .smooth
                }
            }
            middle.handleIn = left.p2
            middle.handleOut = right.p1
            middle.kind = .smooth
        }
        edited.anchors.insert(middle, at: segmentIndex + 1)
        result.subpaths[subpath] = edited
        return result
    }

    public static func deleteAnchor(in path: VectorPath, subpath: Int, anchor: Int) -> VectorPath {
        guard path.hasAnchor(subpath, anchor) else { return path }
        var result = path
        result.subpaths[subpath].anchors.remove(at: anchor)
        if result.subpaths[subpath].anchors.isEmpty { result.subpaths.remove(at: subpath) }
        return result
    }

    public static func setClosed(in path: VectorPath, subpath: Int, closed: Bool) -> VectorPath {
        guard path.subpaths.indices.contains(subpath) else { return path }
        var result = path
        result.subpaths[subpath].closed = closed
        return result
    }

    public static func splitPath(in path: VectorPath, subpath: Int, atAnchor anchor: Int) -> VectorPath {
        guard path.hasAnchor(subpath, anchor) else { return path }
        let source = path.subpaths[subpath]
        guard source.closed || (anchor > 0 && anchor < source.anchors.count - 1) else { return path }
        let node = source.anchors[anchor]
        var opening = node
        opening.handleIn = nil
        var ending = node
        ending.handleOut = nil

        let pieces: [VectorSubpath]
        if source.closed {
            ending.id = UUID().uuidString
            let anchors = [opening] + source.anchors.dropFirst(anchor + 1) + source.anchors.prefix(anchor) + [ending]
            pieces = [VectorSubpath(anchors: anchors)]
        } else {
            opening.id = UUID().uuidString
            pieces = [
                VectorSubpath(anchors: Array(source.anchors.prefix(anchor)) + [ending]),
                VectorSubpath(anchors: [opening] + source.anchors.dropFirst(anchor + 1))
            ]
        }
        var result = path
        result.subpaths.replaceSubrange(subpath...subpath, with: pieces)
        return result
    }

    public static func splitPath(in path: VectorPath, subpath: Int, segmentIndex: Int, t: Double) -> VectorPath {
        guard path.subpaths.indices.contains(subpath), (0...1).contains(t) else { return path }
        let source = path.subpaths[subpath]
        guard (0..<source.segmentCount).contains(segmentIndex) else { return path }
        if t == 0 { return splitPath(in: path, subpath: subpath, atAnchor: segmentIndex) }
        if t == 1 {
            return splitPath(in: path, subpath: subpath, atAnchor: (segmentIndex + 1) % source.anchors.count)
        }
        let inserted = insertAnchor(in: path, subpath: subpath, segmentIndex: segmentIndex, t: t)
        return splitPath(in: inserted, subpath: subpath, atAnchor: segmentIndex + 1)
    }

    public static func joinSubpaths(
        in path: VectorPath, firstSubpath: Int, firstAtEnd: Bool, secondSubpath: Int, secondAtEnd: Bool,
        mergeTolerance: Double = 1e-6
    ) -> VectorPath {
        guard path.hasAnchor(firstSubpath, 0), path.hasAnchor(secondSubpath, 0),
              !path.subpaths[firstSubpath].closed, !path.subpaths[secondSubpath].closed else { return path }
        let tolerance = mergeTolerance.isFinite ? max(0, mergeTolerance) : 0
        var result = path
        if firstSubpath == secondSubpath {
            var loop = path.subpaths[firstSubpath]
            guard loop.anchors.count >= 2 else { return path }
            let last = loop.anchors.count - 1
            if loop.anchors[last].point.distance(to: loop.anchors[0].point) <= tolerance {
                loop.anchors[0] = mergedAnchor(ending: loop.anchors[last], beginning: loop.anchors[0], keepEnd: false)
                loop.anchors.removeLast()
            } else {
                loop.anchors[last].handleOut = nil
                loop.anchors[0].handleIn = nil
            }
            loop.closed = true
            result.subpaths[firstSubpath] = loop
        } else {
            var first = path.subpaths[firstSubpath]
            var second = path.subpaths[secondSubpath]
            if !firstAtEnd { first = reversed(first) }
            if secondAtEnd { second = reversed(second) }
            let last = first.anchors.count - 1
            if first.anchors[last].point.distance(to: second.anchors[0].point) <= tolerance {
                first.anchors[last] = mergedAnchor(ending: first.anchors[last], beginning: second.anchors[0], keepEnd: true)
                first.anchors.append(contentsOf: second.anchors.dropFirst())
            } else {
                first.anchors[last].handleOut = nil
                second.anchors[0].handleIn = nil
                first.anchors.append(contentsOf: second.anchors)
            }
            result.subpaths[firstSubpath] = first
            result.subpaths.remove(at: secondSubpath)
        }
        return result
    }

    private static func mergedAnchor(
        ending: VectorNodeAnchor, beginning: VectorNodeAnchor, keepEnd: Bool
    ) -> VectorNodeAnchor {
        var merged = keepEnd ? ending : beginning
        merged.handleIn = ending.handleIn.map { $0 + (merged.point - ending.point) }
        merged.handleOut = beginning.handleOut.map { $0 + (merged.point - beginning.point) }
        merged.kind = ending.kind == beginning.kind ? ending.kind : .corner
        if let incoming = merged.handleIn, let outgoing = merged.handleOut, merged.kind != .corner {
            let a = incoming - merged.point
            let b = outgoing - merged.point
            let cross = a.x * b.y - a.y * b.x
            let dot = a.x * b.x + a.y * b.y
            if abs(cross) > a.length * b.length * 1e-10 || dot > 0 {
                merged.kind = .corner
            } else if merged.kind == .symmetric, abs(a.length - b.length) > 1e-9 {
                merged.kind = .smooth
            }
        }
        return merged
    }

    public static func reverseSubpath(in path: VectorPath, subpath: Int) -> VectorPath {
        guard path.subpaths.indices.contains(subpath) else { return path }
        var result = path
        result.subpaths[subpath] = reversed(result.subpaths[subpath])
        return result
    }

    private static func reversed(_ subpath: VectorSubpath) -> VectorSubpath {
        VectorSubpath(anchors: subpath.anchors.reversed().map { node in
            VectorNodeAnchor(id: node.id, point: node.point, handleIn: node.handleOut, handleOut: node.handleIn, kind: node.kind)
        }, closed: subpath.closed)
    }
}

private extension VectorPath {
    func hasAnchor(_ subpath: Int, _ anchor: Int) -> Bool {
        subpaths.indices.contains(subpath) && subpaths[subpath].anchors.indices.contains(anchor)
    }
}

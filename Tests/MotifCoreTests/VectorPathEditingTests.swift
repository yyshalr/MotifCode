import MotifCore
import Testing

@Suite("Stage 2 vector path editing")
struct VectorPathEditingTests {
    private func p(_ x: Double, _ y: Double) -> VectorPoint2D { VectorPoint2D(x: x, y: y) }

    @Test func penPlacesCornersAndFinishesAnOpenPath() throws {
        var pen = PenToolSession()
        pen.pointerDown(at: p(0, 0))
        pen.pointerUp(at: p(1, 1))
        pen.pointerMove(to: p(15, 5))
        #expect(pen.currentPreviewPath().subpaths.first?.anchors.map(\.point) == [p(0, 0), p(15, 5)])
        pen.pointerDown(at: p(20, 0))
        pen.pointerUp(at: p(20, 0))
        let subpath = try #require(pen.finishOpen()?.subpaths.first)
        #expect(!subpath.closed)
        #expect(subpath.anchors.map(\.point) == [p(0, 0), p(20, 0)])
        #expect(subpath.anchors.allSatisfy { $0.kind == .corner && $0.handleIn == nil && $0.handleOut == nil })
        #expect(pen.currentPreviewPath().subpaths.isEmpty)
    }

    @Test func penDragsSymmetricHandlesAndShiftSnapsAltBreaks() throws {
        var pen = PenToolSession()
        pen.pointerDown(at: p(0, 0))
        pen.pointerDrag(to: p(6, 8))
        pen.pointerUp(at: p(6, 8))
        var draft = try #require(pen.currentPreviewPath().subpaths.first)
        #expect(draft.anchors[0].handleIn == p(-6, -8))
        #expect(draft.anchors[0].handleOut == p(6, 8))
        #expect(draft.anchors[0].kind == .symmetric)

        pen.pointerDown(at: p(20, 0), altKey: true)
        pen.pointerDrag(to: p(26, 8), altKey: true, shiftKey: true)
        pen.pointerUp(at: p(26, 8))
        draft = try #require(pen.currentPreviewPath().subpaths.first)
        let out = try #require(draft.anchors[1].handleOut)
        #expect(abs(out.x - 20 - out.y) < 1e-10)
        #expect(abs(out.distance(to: p(20, 0)) - 10) < 1e-10)
        #expect(draft.anchors[1].handleIn == nil)
        #expect(draft.anchors[1].kind == .corner)
    }

    @Test func penClickAndClosingDragUseFirstAnchor() throws {
        for closingDrag in [false, true] {
            var pen = PenToolSession()
            for point in [p(0, 0), p(30, 0), p(30, 30)] {
                pen.pointerDown(at: point)
                pen.pointerUp(at: point)
            }
            pen.pointerMove(to: p(2, 1))
            #expect(pen.isClosingOnFirstAnchor)
            pen.pointerDown(at: p(2, 1))
            if closingDrag { pen.pointerDrag(to: p(0, 8)) }
            pen.pointerUp(at: closingDrag ? p(0, 8) : p(2, 1))
            #expect(pen.currentPreviewPath().subpaths.first?.closed == true)
            let closed = try #require(pen.closeAndFinish()?.subpaths.first)
            #expect(closed.closed)
            #expect(closed.anchors.count == 3)
            #expect(closed.anchors[0].point == p(0, 0))
            #expect(closed.anchors[0].handleIn == (closingDrag ? p(0, -8) : nil))
            #expect(pen.finishOpen() == nil)
            pen.pointerDown(at: p(10, 10))
            pen.cancel()
            #expect(pen.currentPreviewPath().subpaths.isEmpty)
        }
    }

    @Test func closingDragAlignsTheFirstOutgoingHandleWithoutChangingItsLength() throws {
        for alt in [false, true] {
            var pen = PenToolSession()
            pen.pointerDown(at: p(0, 0))
            pen.pointerDrag(to: p(8, 0))
            pen.pointerUp(at: p(8, 0))
            pen.pointerDown(at: p(30, 0))
            pen.pointerUp(at: p(30, 0))
            pen.pointerDown(at: p(0, 0), altKey: alt)
            pen.pointerDrag(to: p(0, 16), altKey: alt)
            pen.pointerUp(at: p(0, 16))
            let anchor = try #require(pen.closeAndFinish()?.subpaths.first?.anchors.first)
            #expect(anchor.handleIn == p(0, -16))
            #expect(anchor.handleOut == (alt ? p(8, 0) : p(0, 8)))
            #expect(anchor.kind == (alt ? .corner : .smooth))
        }
    }

    @Test func subdividingCurvePreservesPointsAndClosedSeam() throws {
        let start = VectorNodeAnchor(id: "start", point: p(0, 0), handleOut: p(5, 12))
        let end = VectorNodeAnchor(id: "end", point: p(20, 2), handleIn: p(12, -8))
        let path = VectorPath(subpaths: [.init(anchors: [start, end])])
        let splitAt = 0.37
        let subdivided = VectorPathEngine.insertAnchor(in: path, subpath: 0, segmentIndex: 0, t: splitAt)
        let anchors = subdivided.subpaths[0].anchors
        try #require(anchors.count == 3)
        #expect(anchors.first?.id == "start" && anchors.last?.id == "end")
        for step in 0...100 {
            let t = Double(step) / 100
            let original = cubic(from: start, to: end, t: t)
            let actual = t <= splitAt
                ? cubic(from: anchors[0], to: anchors[1], t: t / splitAt)
                : cubic(from: anchors[1], to: anchors[2], t: (t - splitAt) / (1 - splitAt))
            #expect(actual.distance(to: original) < 1e-6)
        }

        let ring = VectorPath(subpaths: [.init(anchors: [
            .init(point: p(0, 0), handleIn: p(-2, 6)),
            .init(point: p(10, 0), handleOut: p(12, 6))
        ], closed: true)])
        let cut = VectorPathEngine.splitPath(in: ring, subpath: 0, segmentIndex: 1, t: 0.5)
        let cutSubpath = try #require(cut.subpaths.first)
        #expect(!cutSubpath.closed)
        #expect(cutSubpath.anchors.count == 4)
        #expect(cutSubpath.anchors.first?.point == p(5, 4.5))
        #expect(cutSubpath.anchors.last?.point == cutSubpath.anchors.first?.point)
        #expect(cutSubpath.anchors.first?.id != cutSubpath.anchors.last?.id)
    }

    @Test func movingAndChangingAnchorsRespectsHandleKinds() throws {
        let anchor = VectorNodeAnchor(point: p(10, 0), handleIn: p(6, 0), handleOut: p(16, 0), kind: .smooth)
        let path = VectorPath(subpaths: [.init(anchors: [.init(point: p(0, 0)), anchor, .init(point: p(20, 0))])])
        var edited = VectorPathEngine.moveAnchor(in: path, subpath: 0, anchor: 1, dx: 2, dy: 3)
        #expect(edited.subpaths[0].anchors[1].point == p(12, 3))
        #expect(edited.subpaths[0].anchors[1].handleIn == p(8, 3))
        #expect(edited.subpaths[0].anchors[1].handleOut == p(18, 3))
        edited = VectorPathEngine.moveHandle(in: edited, subpath: 0, anchor: 1, isOutgoing: true, to: p(12, 12))
        #expect(edited.subpaths[0].anchors[1].handleIn == p(12, -1))
        edited = VectorPathEngine.setAnchorKind(in: edited, subpath: 0, anchor: 1, kind: .symmetric)
        edited = VectorPathEngine.moveHandle(in: edited, subpath: 0, anchor: 1, isOutgoing: false, to: p(9, 3))
        #expect(edited.subpaths[0].anchors[1].handleOut == p(15, 3))
        edited = VectorPathEngine.moveHandle(
            in: edited, subpath: 0, anchor: 1, isOutgoing: false, to: p(12, 12), breakSymmetry: true
        )
        #expect(edited.subpaths[0].anchors[1].kind == .corner)
        #expect(edited.subpaths[0].anchors[1].handleOut == p(15, 3))
        edited = VectorPathEngine.setAnchorKind(in: edited, subpath: 0, anchor: 1, kind: .smooth)
        let smoothed = edited.subpaths[0].anchors[1]
        #expect(smoothed.handleIn?.y == 3 && smoothed.handleOut?.y == 3)
        #expect(try #require(smoothed.handleIn?.x) < 12 && (try #require(smoothed.handleOut?.x)) > 12)
        #expect(VectorPathEngine.deleteAnchor(in: edited, subpath: 0, anchor: 1).subpaths[0].anchors.count == 2)
        #expect(VectorPathEngine.deleteAnchor(in: edited, subpath: 0, anchor: 99) == edited)
    }

    @Test func splittingReversingAndJoiningPreservesTopology() {
        let path = VectorPath(subpaths: [.init(anchors: [
            .init(point: p(0, 0), handleOut: p(2, 3)),
            .init(point: p(10, 0), handleIn: p(8, 3), handleOut: p(12, -3)),
            .init(point: p(20, 0), handleIn: p(18, -3))
        ])])
        let pieces = VectorPathEngine.splitPath(in: path, subpath: 0, atAnchor: 1)
        #expect(pieces.subpaths.map { $0.anchors.map(\.point) } == [[p(0, 0), p(10, 0)], [p(10, 0), p(20, 0)]])
        let reversed = VectorPathEngine.reverseSubpath(in: pieces, subpath: 1)
        #expect(reversed.subpaths[1].anchors.first?.handleOut == p(18, -3))
        let joined = VectorPathEngine.joinSubpaths(
            in: reversed, firstSubpath: 0, firstAtEnd: true, secondSubpath: 1, secondAtEnd: true
        )
        #expect(joined.subpaths[0].anchors == path.subpaths[0].anchors)
        let closed = VectorPathEngine.joinSubpaths(
            in: joined, firstSubpath: 0, firstAtEnd: true, secondSubpath: 0, secondAtEnd: false
        )
        #expect(closed.subpaths[0].closed)
        #expect(VectorPathEngine.setClosed(in: closed, subpath: 0, closed: false) == path)

        let separate = VectorPath(subpaths: [
            .init(anchors: [.init(point: p(0, 0)), .init(point: p(4, 0), handleOut: p(5, 1))]),
            .init(anchors: [.init(point: p(10, 0), handleIn: p(9, 1)), .init(point: p(15, 0))])
        ])
        let connected = VectorPathEngine.joinSubpaths(
            in: separate, firstSubpath: 0, firstAtEnd: true, secondSubpath: 1, secondAtEnd: false
        )
        #expect(connected.subpaths[0].anchors.count == 4)
        #expect(connected.subpaths[0].anchors[1].handleOut == nil)
        #expect(connected.subpaths[0].anchors[2].handleIn == nil)
    }

    private func cubic(from: VectorNodeAnchor, to: VectorNodeAnchor, t: Double) -> VectorPoint2D {
        let u = 1 - t
        return from.point * (u * u * u) + (from.handleOut ?? from.point) * (3 * u * u * t)
            + (to.handleIn ?? to.point) * (3 * u * t * t) + to.point * (t * t * t)
    }
}

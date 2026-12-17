import Foundation
import Testing
import MotifCore

@Suite struct VectorBooleanEngineTests {
    @Test func overlappingRectanglesHaveExactAreaIdentities() {
        let a = rectangle(0, 0, 10, 10)
        let b = rectangle(5, 0, 10, 10)
        let result = results(a, b)
        expectAreas(result, [150, 50, 50, 100])
        expectIdentities(result, a, b)
        #expect(result[0].subpaths.first?.anchors.count == 4)
        #expect(result[3].subpaths.count == 2)
    }

    @Test func subtractCreatesClockwiseHoleAndSupportsNestedResults() {
        let outer = rectangle(0, 0, 20, 20)
        let inner = rectangle(4, 4, 12, 12)
        let donut = VectorBooleanEngine.perform(.subtract, lhs: outer, rhs: inner)
        #expect(donut.subpaths.count == 2)
        let signedAreas = donut.subpaths.map {
            VectorBooleanEngine.signedArea(of: $0.anchors.map(\.point))
        }.sorted()
        #expect(signedAreas.count == 2)
        if signedAreas.count == 2 {
            expectNear(signedAreas[0], -144)
            expectNear(signedAreas[1], 400)
        }
        expectNear(VectorBooleanEngine.totalArea(of: donut), 256)
        expectClean(donut)
        let island = rectangle(7, 7, 6, 6)
        let fill = VectorBooleanEngine.perform(.unite, lhs: donut, rhs: island)
        #expect(fill.subpaths.count == 3)
        expectNear(VectorBooleanEngine.totalArea(of: fill), 292)
        #expect(VectorBooleanEngine.perform(.intersect, lhs: donut, rhs: inner).subpaths.isEmpty)
    }

    @Test func circlesFlattenToCleanRingsAndPreserveAreaIdentities() {
        let a = VectorPathEngine.makeEllipse(cx: 0, cy: 0, rx: 10, ry: 10)
        let b = VectorPathEngine.makeEllipse(cx: 8, cy: 0, rx: 10, ry: 10)
        expectIdentities(results(a, b), a, b)
        let lens = VectorBooleanEngine.perform(.intersect, lhs: a, rhs: b, flattenTolerance: 0.01)
        #expect(lens.subpaths.count == 1)
        expectClean(lens)
        let exactLensArea = 200 * acos(0.4) - 4 * sqrt(336)
        expectNear(VectorBooleanEngine.totalArea(of: lens), exactLensArea, accuracy: 0.5)
    }

    @Test func concaveOpenAndDisjointShapes() {
        let a = polygon([(0, 0), (8, 0), (8, 3), (3, 3), (3, 8), (0, 8)], closed: false)
        let b = rectangle(2, 2, 4, 4)
        let result = results(a, b)
        expectAreas(result, [48, 32, 7, 41])
        expectIdentities(result, a, b)

        let disjoint = rectangle(12, 0, 4, 4)
        expectAreas(results(a, disjoint), [55, 39, 0, 55])
        #expect(VectorBooleanEngine.perform(.unite, lhs: a, rhs: disjoint).subpaths.count == 2)
    }

    @Test func sharedEdgesAndKissingCornersDoNotProduceSelfCrossingRings() {
        let a = rectangle(0, 0, 10, 10)
        let edgeNeighbor = rectangle(10, 2, 5, 6)
        let cornerNeighbor = rectangle(10, 10, 5, 6)
        for op in [VectorBooleanOp.unite, .exclude] {
            let edge = VectorBooleanEngine.perform(op, lhs: a, rhs: edgeNeighbor)
            expectNear(VectorBooleanEngine.totalArea(of: edge), 130)
            #expect(edge.subpaths.count == 1)
            expectClean(edge)
            let corner = VectorBooleanEngine.perform(op, lhs: a, rhs: cornerNeighbor)
            expectNear(VectorBooleanEngine.totalArea(of: corner), 130)
            #expect(corner.subpaths.count == 2)
            expectClean(corner)
        }
        let identicalReversed = polygon([(0, 0), (0, 10), (10, 10), (10, 0)])
        expectAreas(results(a, identicalReversed), [100, 0, 100, 0])
    }

    @Test func touchingHoleIsSeparateFromOuterBoundary() {
        let outer = rectangle(0, 0, 20, 20)
        let inner = polygon([(0, 10), (5, 5), (10, 10), (5, 15)])
        let result = VectorBooleanEngine.perform(.subtract, lhs: outer, rhs: inner)
        #expect(result.subpaths.count == 2)
        expectNear(VectorBooleanEngine.totalArea(of: result), 350)
        expectClean(result)
    }

    @Test func splitsCollinearOverlapsAfterRotation() {
        let transform = AffineMatrix2D.translation(dx: 311, dy: -245)
            .multiplied(by: .rotation(.pi / 7))
            .multiplied(by: .scale(sx: 2, sy: 3))
        let a = VectorPathEngine.transformed(rectangle(0, 0, 10, 10), by: transform)
        let b = VectorPathEngine.transformed(rectangle(4, 0, 10, 10), by: transform)
        let result = results(a, b)
        expectAreas(result, [840, 240, 360, 480])
        #expect(result[0].subpaths.first?.anchors.count == 4)
    }

    @Test func supportsMultipleOperandsAndNonzeroWinding() {
        let a = rectangle(0, 0, 10, 10)
        let b = rectangle(2, 0, 6, 10)
        let c = rectangle(4, 0, 6, 10)
        let paths = [a, b, c]
        let all = [VectorBooleanOp.unite, .subtract, .intersect, .exclude]
        expectAreas(all.map { VectorBooleanEngine.perform($0, paths: paths) }, [100, 20, 40, 60])
        expectAreas(all.map { VectorBooleanEngine.perform($0, paths: []) }, [0, 0, 0, 0])

        let sameDirection = VectorPath(subpaths: a.subpaths + a.subpaths)
        expectNear(VectorBooleanEngine.totalArea(of: sameDirection), 100)
        let reverse = polygon([(0, 0), (0, 10), (10, 10), (10, 0)])
        let canceling = VectorPath(subpaths: a.subpaths + reverse.subpaths)
        expectNear(VectorBooleanEngine.totalArea(of: canceling), 0)
    }

    @Test func handlesSelfIntersectionsAndDropsDegenerateRings() {
        let bowTie = polygon([(0, 0), (10, 10), (0, 10), (10, 0)])
        let degenerate = polygon([(0, 0), (10, 0), (20, 0)], closed: false)
        let result = VectorBooleanEngine.perform(.unite, lhs: bowTie, rhs: degenerate)
        expectNear(VectorBooleanEngine.totalArea(of: result), 50)
        #expect(result.subpaths.count == 2)
        expectClean(result)
        #expect(VectorBooleanEngine.perform(.intersect, lhs: bowTie, rhs: degenerate).subpaths.isEmpty)
    }

    @Test func preservesAThinRegionAtLargeTranslations() {
        let a = rectangle(1e8, -1e8, 10, 10)
        let b = rectangle(1e8 + 9.999, -1e8, 10, 10)
        let result = results(a, b)
        expectNear(VectorBooleanEngine.totalArea(of: result[2]), 0.01, accuracy: 1e-6)
        expectIdentities(result, a, b)
    }

    private func rectangle(_ x: Double, _ y: Double, _ width: Double, _ height: Double) -> VectorPath {
        VectorPathEngine.makeRectangle(x: x, y: y, width: width, height: height, cornerRadius: 0)
    }

    private func polygon(_ points: [(Double, Double)], closed: Bool = true) -> VectorPath {
        VectorPath(subpaths: [VectorSubpath(anchors: points.enumerated().map { index, point in
            VectorNodeAnchor(id: "a\(index)", point: VectorPoint2D(x: point.0, y: point.1))
        }, closed: closed)])
    }

    private func results(_ a: VectorPath, _ b: VectorPath) -> [VectorPath] {
        [VectorBooleanOp.unite, .subtract, .intersect, .exclude].map {
            VectorBooleanEngine.perform($0, lhs: a, rhs: b)
        }
    }

    private func expectIdentities(_ paths: [VectorPath], _ a: VectorPath, _ b: VectorPath) {
        let areas = paths.map { VectorBooleanEngine.totalArea(of: $0) }
        let aArea = VectorBooleanEngine.totalArea(of: a)
        let bArea = VectorBooleanEngine.totalArea(of: b)
        expectNear(areas[0] + areas[2], aArea + bArea)
        expectNear(areas[1] + areas[2], aArea)
        expectNear(areas[3], areas[0] - areas[2])
        paths.forEach(expectClean)
    }

    private func expectAreas(_ paths: [VectorPath], _ expected: [Double]) {
        for (path, area) in zip(paths, expected) {
            expectNear(VectorBooleanEngine.totalArea(of: path), area)
            expectClean(path)
        }
    }

    private func expectNear(_ actual: Double, _ expected: Double, accuracy: Double = 1e-6) {
        #expect(abs(actual - expected) <= accuracy)
    }

    private func expectClean(_ path: VectorPath) {
        for subpath in path.subpaths {
            #expect(subpath.closed)
            #expect(subpath.anchors.count >= 3)
            #expect(Set(subpath.anchors.map(\.point)).count == subpath.anchors.count)
        }
        let svg = path.toSVGPathData()
        #expect(svg.filter { $0 == "Z" }.count == path.subpaths.count)
        #expect(!svg.contains("C"))
    }
}

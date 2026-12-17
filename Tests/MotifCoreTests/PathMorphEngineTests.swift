import Foundation
import MotifCore
import Testing

@Suite("Stage 3 path morphing")
struct PathMorphEngineTests {
    @Test func exactCubicMorphInterpolatesAbsoluteHandlesAndRetainsEndpoints() throws {
        let from = try VectorPathEngine.parse("M0 0 C10 30 20 40 30 10")
        let to = try VectorPathEngine.parse("M4 6 C14 20 28 46 42 16")
        let middle = try interpolated(PathMorphEngine.interpolate(from: from, to: to, t: 0.5))
        let anchors = middle.subpaths[0].anchors
        #expect(anchors[0].point == point(2, 3))
        #expect(anchors[0].handleOut == point(12, 25))
        #expect(anchors[1].handleIn == point(24, 43))
        #expect(anchors[1].point == point(36, 13))
        #expect(PathMorphEngine.analyzeCompatibility(from: from, to: to) == .exact)
        #expect(PathMorphEngine.interpolate(from: from, to: to, t: -1) == .interpolated(from, compatibility: .exact))
        #expect(PathMorphEngine.interpolate(from: from, to: to, t: 2) == .interpolated(to, compatibility: .exact))
    }

    @Test func straightToCubicUsesEquivalentControlPointsOnTheStraightSide() throws {
        let from = try VectorPathEngine.parse("M0 0 L30 0")
        let to = try VectorPathEngine.parse("M0 0 C12 30 18 24 30 0")
        let mid = try interpolated(PathMorphEngine.interpolate(from: from, to: to, t: 0.5))
        #expect(mid.subpaths[0].anchors[0].handleOut == point(11, 15))
        #expect(mid.subpaths[0].anchors[1].handleIn == point(19, 12))
    }

    @Test func windingReversalAlignsCubicSegmentsWithoutCollapsingTheRing() throws {
        let from = try VectorPathEngine.parse("M0 0 C2 -2 8 -2 10 0 L10 10 L0 10 Z")
        let to = VectorPathEngine.reverseSubpath(in: from, subpath: 0)
        let plan = try normalization(PathMorphEngine.analyzeCompatibility(from: from, to: to))
        #expect(plan.steps[0].reversedTo)
        #expect(plan.normalizedTo == from)
        let mid = try interpolated(PathMorphEngine.interpolate(from: from, to: to, t: 0.5))
        #expect(mid == from)
        let fromArea = PathMorphEngine.analyzeTopology(from).subpaths[0]
        let toArea = PathMorphEngine.analyzeTopology(to).subpaths[0]
        #expect(fromArea.signedArea > 100)
        #expect(abs(fromArea.signedArea + toArea.signedArea) < 1e-9)
        #expect(fromArea.winding != toArea.winding)
    }

    @Test func cyclicAlignmentStartsAtTheNearestCorrespondingAnchor() throws {
        let from = try VectorPathEngine.parse("M0 0 L20 0 L17 12 L2 14 Z")
        let to = try VectorPathEngine.parse("M18 13 L3 15 L1 1 L21 1 Z")
        let plan = try normalization(PathMorphEngine.analyzeCompatibility(from: from, to: to))
        #expect(!plan.steps[0].reversedTo)
        #expect(plan.steps[0].cyclicShiftTo == 2)
        let mid = try interpolated(PathMorphEngine.interpolate(from: from, to: to, t: 0.5))
        #expect(mid.subpaths[0].anchors.map(\.point) == [point(0.5, 0.5), point(20.5, 0.5), point(17.5, 12.5), point(2.5, 14.5)])
    }

    @Test func tinyContourDistancesRemainDistinguishableDuringCyclicAlignment() throws {
        let from = try VectorPathEngine.parse("M0 0 L2e-200 0 L1e-200 1e-200 Z")
        let to = try VectorPathEngine.parse("M1e-200 1e-200 L0 0 L2e-200 0 Z")
        let plan = try normalization(PathMorphEngine.analyzeCompatibility(from: from, to: to))
        #expect(plan.steps[0].cyclicShiftTo == 1)
        let middle = try interpolated(PathMorphEngine.interpolate(from: from, to: to, t: 0.5))
        #expect(middle == from)

        let reversed = try VectorPathEngine.parse("M0 0 L1e-200 1e-200 L2e-200 0 Z")
        let reversedPlan = try normalization(PathMorphEngine.analyzeCompatibility(from: from, to: reversed))
        #expect(reversedPlan.steps[0].reversedTo)
        #expect(try interpolated(PathMorphEngine.interpolate(from: from, to: reversed, t: 0.5)) == from)
    }

    @Test func longestCurvedSegmentSplitsWithoutChangingItsLocus() throws {
        let from = try VectorPathEngine.parse("M0 0 C-10 120 34 -120 30 10 L150 10")
        let to = try VectorPathEngine.parse("M0 0 L15 12 L30 10 L150 10")
        let plan = try normalization(PathMorphEngine.analyzeCompatibility(from: from, to: to))
        let original = from.subpaths[0].anchors
        let normalized = plan.normalizedFrom.subpaths[0].anchors
        #expect(plan.steps[0].subdivisionsInsertedOnFrom == 1)
        #expect(plan.steps[0].subdivisionsInsertedOnTo == 0)
        try #require(normalized.count == 4)
        #expect(normalized[2].id == original[1].id)
        #expect(normalized[3] == original[2])
        for step in 0...100 {
            let t = Double(step) / 100
            let whole = cubic(from: original[0], to: original[1], at: t)
            let split = t <= 0.5
                ? cubic(from: normalized[0], to: normalized[1], at: 2 * t)
                : cubic(from: normalized[1], to: normalized[2], at: 2 * t - 1)
            #expect(whole.distance(to: split) < 1e-9)
        }
        #expect(PathMorphEngine.analyzeCompatibility(from: from, to: to) == .compatibleWithNormalization(plan))
    }

    @Test func subdivisionEqualizesClosedRingsAndPreservesRectangleArea() throws {
        let rectangle = try VectorPathEngine.parse("M0 0 H10 V10 H0 Z")
        let star = try VectorPathEngine.parse("M0 0 L5 1 L10 0 L9 5 L10 10 L5 9 L0 10 L1 5 Z")
        for reverse in [false, true] {
            let from = reverse ? star : rectangle
            let to = reverse ? rectangle : star
            let plan = try normalization(PathMorphEngine.analyzeCompatibility(from: from, to: to))
            #expect(plan.steps[0].subdivisionsInsertedOnFrom == (reverse ? 0 : 4))
            #expect(plan.steps[0].subdivisionsInsertedOnTo == (reverse ? 4 : 0))
            let splitRectangle = reverse ? plan.normalizedTo : plan.normalizedFrom
            let stats = PathMorphEngine.analyzeTopology(splitRectangle).subpaths[0]
            #expect(stats.anchorCount == 8 && stats.closed)
            #expect(abs(stats.signedArea - 100) < 1e-8)
        }
    }

    @Test func compoundMorphPairsTheHoleWithTheHoleAfterSubpathReordering() throws {
        let outer = VectorPathEngine.makeEllipse(cx: 0, cy: 0, rx: 20, ry: 20)
        let inner = VectorPathEngine.makeEllipse(cx: 0, cy: 0, rx: 7, ry: 7)
        let from = VectorPath(subpaths: outer.subpaths + inner.subpaths)
        let rounded = try VectorPathEngine.parse(
            "M-16 -20 H16 Q20 -20 20 -16 V16 Q20 20 16 20 H-16 Q-20 20 -20 16 V-16 Q-20 -20 -16 -20 Z"
        )
        let to = VectorPath(subpaths: inner.subpaths + rounded.subpaths)
        let summary = PathMorphEngine.analyzeTopology(from)
        #expect(summary.holeCount == 1)
        #expect(summary.subpaths.map(\.isHole) == [false, true])
        let plan = try normalization(PathMorphEngine.analyzeCompatibility(from: from, to: to))
        #expect(plan.steps.map(\.toSubpathIndex) == [1, 0])
        #expect(plan.steps[0].subdivisionsInsertedOnFrom == 4)
        let mid = try interpolated(PathMorphEngine.interpolate(from: from, to: to, t: 0.5))
        #expect(PathMorphEngine.analyzeTopology(mid).subpaths.map(\.isHole) == [false, true])
    }

    @Test func holesStayWithTheirMatchedParentEvenWhenAnotherHoleIsCloser() throws {
        let left = "M-50 -50 H50 V50 H-50Z"
        let right = "M60 -50 H160 V50 H60Z"
        let from = try VectorPathEngine.parse("\(left) M43 -2 H47 V2 H43Z \(right) M63 -2 H67 V2 H63Z")
        let to = try VectorPathEngine.parse("M64 -2 H68 V2 H64Z \(left) M-42 -2 H-38 V2 H-42Z \(right)")
        let plan = try normalization(PathMorphEngine.analyzeCompatibility(from: from, to: to))
        #expect(plan.steps.map(\.toSubpathIndex) == [1, 2, 3, 0])
        let middle = try interpolated(PathMorphEngine.interpolate(from: from, to: to, t: 0.5))
        #expect(PathMorphEngine.analyzeTopology(middle).subpaths.map(\.isHole) == [false, true, false, true])
    }

    @Test func matchesCompatibleSubtreesAndStepsWhenNestingCannotPair() throws {
        let left = "M-50 -50 H50 V50 H-50Z"
        let right = "M60 -50 H160 V50 H60Z"
        let leftHole = "M-42 -2 H-38 V2 H-42Z"
        let rightHole = "M64 -2 H68 V2 H64Z"
        let source = try VectorPathEngine.parse("\(left) \(leftHole) \(right)")
        let moved = try VectorPathEngine.parse("\(left) \(right) \(rightHole)")
        let plan = try normalization(PathMorphEngine.analyzeCompatibility(from: source, to: moved))
        #expect(plan.steps.map(\.toSubpathIndex) == [1, 2, 0])

        let twoParents = try VectorPathEngine.parse("\(left) \(leftHole) \(right) \(rightHole)")
        let oneParent = try VectorPathEngine.parse("\(left) \(leftHole) M42 -2 H46 V2 H42Z \(right)")
        let compatibility = PathMorphEngine.analyzeCompatibility(from: twoParents, to: oneParent)
        guard case .incompatible(let reason) = compatibility else {
            Issue.record("Expected a change in containment topology to be incompatible")
            return
        }
        #expect(PathMorphEngine.interpolate(from: twoParents, to: oneParent, t: 0.5) == .stepped(twoParents, reason: reason))
    }

    @Test func topologyDistinguishesNestedIslandAndOverlapAcrossConcavity() throws {
        let nested = try VectorPathEngine.parse("M0 0 H40 V50 H0Z M5 5 H35 V45 H5Z M10 10 H30 V30 H10Z M100 100 L120 110")
        let summary = PathMorphEngine.analyzeTopology(nested)
        #expect(summary.totalAnchors == 14 && summary.openCount == 1 && summary.closedCount == 3 && summary.holeCount == 1)
        #expect(summary.subpaths.map(\.isHole) == [false, true, false, false])
        let outer = summary.subpaths[0]
        #expect(abs(outer.signedArea - 2000) < 1e-8)
        #expect(outer.centroid.distance(to: point(20, 25)) < 1e-8)
        #expect(outer.bounds.width == 40 && outer.bounds.height == 50)
        #expect(summary.subpaths[3].winding == .open)

        let crossing = try VectorPathEngine.parse("M0 0 H20 V20 H14 V6 H6 V20 H0Z M2 10 H18 V15 H2Z")
        #expect(PathMorphEngine.analyzeTopology(crossing).holeCount == 0)
    }

    @Test func openStrokeDirectionAndEndpointsArePreserved() throws {
        let from = try VectorPathEngine.parse("M0 0 L10 8 L20 0")
        let to = try VectorPathEngine.parse("M20 2 L10 12 L0 2")
        #expect(PathMorphEngine.analyzeCompatibility(from: from, to: to) == .exact)
        let mid = try interpolated(PathMorphEngine.interpolate(from: from, to: to, t: 0.25))
        #expect(!mid.subpaths[0].closed)
        #expect(mid.subpaths[0].anchors.map(\.point) == [point(5, 0.5), point(10, 9), point(15, 0.5)])
    }

    @Test func incompatiblePairsStepAtTheDestinationBoundary() throws {
        let from = try VectorPathEngine.parse("M0 0 H10 V10 H0Z")
        let options = try [
            VectorPathEngine.parse("M0 0 H10 V10 H0Z M20 0 H30 V10 H20Z"),
            VectorPathEngine.parse("M0 0 H10 V10 H0"),
            VectorPath(subpaths: [.init(closed: true)])
        ]
        let original = from
        for to in options {
            guard case .incompatible(let reason) = PathMorphEngine.analyzeCompatibility(from: from, to: to) else {
                Issue.record("Expected an incompatible result")
                continue
            }
            #expect(!reason.isEmpty)
            #expect(PathMorphEngine.interpolate(from: from, to: to, t: 0.999) == .stepped(from, reason: reason))
            #expect(PathMorphEngine.interpolate(from: from, to: to, t: 1) == .stepped(to, reason: reason))
        }
        #expect(from == original)
    }

    @Test func animatedParentCTMProjectsLocalMorphDeterministically() throws {
        let from = try VectorPathEngine.parse("M2 4 C10 7 15 11 20 12")
        let to = try VectorPathEngine.parse("M8 14 C13 9 23 7 27 18")
        var seen: [Double: PathMorphResult] = [:]
        for t in [0.87, 0.11, 0.51, 0, 0.24, 1, 0.87, 0.51, 0.24, 0.11] {
            let angle = t * 1.7
            let sx = 1 + 0.6 * t, sy = 1 - 0.2 * t, tx = 11 * t, ty = -37 * t
            let matrix = AffineMatrix2D.translation(dx: tx, dy: ty)
                .multiplied(by: .rotation(angle)).multiplied(by: .scale(sx: sx, sy: sy))
            let result = PathMorphEngine.interpolate(from: from, to: to, t: t)
            if let prior = seen[t] { #expect(result == prior) }
            seen[t] = result

            let local = try interpolated(result)
            let world = VectorPathEngine.transformed(local, by: matrix)
            let x = (2 + 6 * t) * sx, y = (4 + 10 * t) * sy
            let expected = point(cos(angle) * x - sin(angle) * y + tx, sin(angle) * x + cos(angle) * y + ty)
            #expect(world.subpaths[0].anchors[0].point.distance(to: expected) < 1e-9)
        }
    }

    @Test func svgMorphPreservesTinyCoordinatesAndReturnsTheSourceWhenParsingFails() throws {
        let from = "M0 0 L1e-30 1e-30"
        let to = "M0 0 L3e-30 5e-30"
        let result = PathMorphEngine.interpolateSVGPathData(fromD: from, toD: to, t: 0.5)
        #expect(result.compatibility == .exact)
        #expect(result.steppedReason == nil)
        let parsed = try VectorPathEngine.parse(result.d)
        let end = parsed.subpaths[0].anchors[1].point
        #expect(abs(end.x - 2e-30) < 1e-45)
        #expect(abs(end.y - 3e-30) < 1e-45)
        #expect(PathMorphEngine.interpolateSVGPathData(fromD: from, toD: to, t: 0).d == from)
        let invalid = PathMorphEngine.interpolateSVGPathData(fromD: from, toD: "not a path", t: 0.5)
        #expect(invalid.d == from)
        #expect(invalid.steppedReason?.isEmpty == false)
    }

    private func point(_ x: Double, _ y: Double) -> VectorPoint2D { .init(x: x, y: y) }

    private func normalization(_ compatibility: PathMorphCompatibility) throws -> PathMorphNormalizationPlan {
        let plan: PathMorphNormalizationPlan? = if case .compatibleWithNormalization(let plan) = compatibility {
            plan
        } else {
            nil
        }
        return try #require(plan)
    }

    private func interpolated(_ result: PathMorphResult) throws -> VectorPath {
        let path: VectorPath? = if case .interpolated(let path, _) = result { path } else { nil }
        return try #require(path)
    }

    private func cubic(from: VectorNodeAnchor, to: VectorNodeAnchor, at t: Double) -> VectorPoint2D {
        let u = 1 - t
        return from.point * (u * u * u) + (from.handleOut ?? from.point) * (3 * u * u * t)
            + (to.handleIn ?? to.point) * (3 * u * t * t) + to.point * (t * t * t)
    }
}

import Foundation
import Testing
import MotifCore

@Suite struct VectorPathEngineTests {
    @Test func normalizesAllPathCommandsAndReflectsOnlyMatchingCurves() throws {
        let path = try VectorPathEngine.parse(
            "M10 10 12 13 l3 2 L16 17 h4 H24 v3 V25 C25 27 26 28 28 29 s3 4 5 6 "
            + "q2 4 6 6 t4 2 Q46 46 47 47 T49 51 S51 52 54 55 z m2-1 a10 10 0 0120 0 A10 10 0 0 1 12 9 Z"
        )
        #expect(path.subpaths.count == 2)
        #expect(path.subpaths.allSatisfy { $0.closed })
        let anchors = path.subpaths[0].anchors
        #expect(Array(anchors.prefix(8).map(\.point)) == [
            p(10, 10), p(12, 13), p(15, 15), p(16, 17), p(20, 17), p(24, 17), p(24, 20), p(24, 25)
        ])
        #expect(anchors[8].handleIn == p(26, 28) && anchors[8].handleOut == p(30, 30))
        let quadraticReflection = try #require(anchors[10].handleOut)
        #expect(quadraticReflection.distance(to: p(39 + 8.0 / 3, 41 + 4.0 / 3)) < 1e-10)
        #expect(anchors[13].handleOut == anchors[13].point)
        #expect(path.subpaths[1].anchors.count == 4)
        #expect(path.subpaths[1].anchors.first?.point == p(12, 9))
        #expect(path.subpaths[1].anchors[2].point == p(32, 9))
        #expect(path.subpaths[1].anchors.first?.handleIn != nil)
    }

    @Test func rotatedArcsAndArcDegeneracies() throws {
        let path = try VectorPathEngine.parse("M0 0 A12 5 45 0 1 10 10")
        let arc = try #require(path.subpaths.first)
        #expect(arc.anchors.last?.point == p(10, 10))
        #expect(arc.anchors.first?.handleOut != nil)
        let halfChord = sqrt(50.0)
        let sagitta = 5 * (1 - sqrt(1 - pow(halfChord / 12, 2))) / sqrt(2.0)
        let midpoint = p(5 + sagitta, 5 - sagitta)
        #expect(VectorPathEngine.flatten(path, tolerance: 0.01).first?.contains {
            $0.distance(to: midpoint) < 1e-10
        } == true)

        let circle = try VectorPathEngine.parse("M10 0 A10 10 0 0 1 0 10 A10 10 0 0 1 -10 0 A10 10 0 0 1 0 -10 A10 10 0 0 1 10 0Z")
        let bounds = try #require(VectorPathEngine.boundingBox(of: circle))
        #expect(abs(bounds.width - 20) < 1e-10 && abs(bounds.height - 20) < 1e-10)
        for point in VectorPathEngine.flatten(circle, tolerance: 0.001).flatMap({ $0 }) {
            #expect(abs(point.length - 10) < 0.0028)
        }
        let degenerate = try VectorPathEngine.parse("M1 2 A2 3 20 0 1 1 2 A0 3 0 0 1 4 5")
        #expect(degenerate.toSVGPathData() == "M1 2 L4 5")
        let grown = try VectorPathEngine.parse("M0 0 A1 1 0 0 1 10 0")
        let grownBounds = try #require(VectorPathEngine.boundingBox(of: grown))
        #expect(abs(grownBounds.height - 5) < 1e-10)

        let clockwise = try VectorPathEngine.parse("M10 0 A10 10 0 0 1 0 10")
        let counterclockwise = try VectorPathEngine.parse("M10 0 A10 10 0 0 0 0 10")
        let long = try VectorPathEngine.parse("M10 0 A10 10 0 1 0 0 10")
        #expect(clockwise.subpaths.first?.anchors.first?.handleOut?.y ?? 0 > 0)
        #expect(counterclockwise.subpaths.first?.anchors.first?.handleOut?.x ?? 10 < 10)
        #expect(long.subpaths.first?.anchors.count == 4)
        #expect((VectorPathEngine.boundingBox(of: long)?.width ?? 0) > 19.999)
    }

    @Test(arguments: ["L1 1", "M,1 2", "M1 2,", "M1,,2", "M0 0 A1 1 0 2 0 5 5",
                      "M0 0 a10 10 0 0120", "M0 0 L1e500 8", "M0 0 Z 2 3"])
    func rejectsInvalidPathSyntax(_ source: String) {
        #expect(throws: SVGPathParser.PathError.self) { try VectorPathEngine.parse(source) }
    }

    @Test func serializesCubicsCleanlyAndBridgesLegacyAnchors() throws {
        let path = try VectorPathEngine.parse("M-0.001 0 Q3 6 6 0 C8 -2 -1 5 -0.001 0Z M10 10 L20 20")
        let canonical = path.toSVGPathData()
        #expect(canonical == "M0 0 C2 4 4 4 6 0 C8 -2 -1 5 0 0 Z M10 10 L20 20")
        #expect(try VectorPathEngine.parse(canonical).toSVGPathData() == canonical)
        let legacy = VectorPathEngine.toLegacyAnchors(path)
        #expect(legacy.map(\.command) == [.move, .cubic, .cubic, .close, .move, .line])
        #expect(VectorPathEngine.fromLegacyAnchors(legacy).toSVGPathData() == canonical)
        let quadratic = try SVGPathParser.parse("M0 0 Q3 6 6 0")
        #expect(VectorPathEngine.fromLegacyAnchors(quadratic).toSVGPathData() == "M0 0 C2 4 4 4 6 0")
        #expect(try VectorPathEngine.parse("M.1-.2 8e1 3z l1 2").toSVGPathData()
            == "M0.1 -0.2 L80 3 Z M0.1 -0.2 L1.1 1.8")
    }

    @Test func producesParametricShapesAndConvertsBasicSVGElements() throws {
        let rect = VectorPathEngine.makeRectangle(x: 1, y: 2, width: 10, height: 6)
        #expect(rect.toSVGPathData() == "M1 2 L11 2 L11 8 L1 8 Z")
        let rounded = VectorPathEngine.makeRectangle(x: 1, y: 2, width: 10, height: 6, cornerRadius: 20)
        #expect(rounded.subpaths.first?.anchors.first?.point == p(4, 2))
        #expect(VectorPathEngine.boundingBox(of: rounded) == VectorPathEngine.boundingBox(of: rect))
        #expect(rounded.toSVGPathData().filter({ $0 == "C" }).count == 4)

        let ellipse = VectorPathEngine.makeEllipse(cx: 5, cy: 7, rx: 8, ry: 3)
        let first = try #require(ellipse.subpaths.first?.anchors.first)
        let outgoing = try #require(first.handleOut)
        #expect(first.point == p(13, 7))
        #expect(abs(outgoing.y - (7 + 4 * (sqrt(2.0) - 1))) < 1e-10)
        let bounds = try #require(VectorPathEngine.boundingBox(of: ellipse))
        #expect(bounds.x == -3 && bounds.y == 4 && bounds.width == 16 && bounds.height == 6)

        let line = VectorPathEngine.makeLine(from: p(1, 2), to: p(3, 4))
        #expect(line.toSVGPathData() == "M1 2 L3 4")
        let polygon = VectorPathEngine.makePolygon(cx: 0, cy: 0, radius: 7, sides: 2, rotationDeg: 90)
        #expect(polygon.subpaths.first?.anchors.count == 3)
        #expect(polygon.subpaths.first?.anchors.first?.point.distance(to: p(0, 7)) ?? 1 < 1e-10)
        let star = VectorPathEngine.makeStar(cx: 0, cy: 0, outerRadius: 8, innerRadius: 3, points: 5)
        #expect(star.subpaths.first?.anchors.count == 10)
        #expect(abs((star.subpaths.first?.anchors[1].point.length ?? 0) - 3) < 1e-10)
        #expect(VectorPathEngine.straightStarRatio(points: 4) == nil)
        #expect(abs((VectorPathEngine.straightStarRatio(points: 5) ?? 0) - 0.38196601125) < 1e-10)

        let svgRect = try #require(VectorPathEngine.fromSVGElement(
            tag: "rect", attrs: ["width": "20px", "height": "16", "rx": "5", "ry": "3"]))
        #expect(svgRect.subpaths.first?.anchors[2].point == p(20, 3))
        #expect(VectorPathEngine.fromSVGElement(tag: "circle", attrs: ["r": "5"])?.subpaths.first?.closed == true)
        #expect(VectorPathEngine.fromSVGElement(tag: "ellipse", attrs: ["rx": "5", "ry": "3"])?.subpaths.first?.closed == true)
        #expect(VectorPathEngine.fromSVGElement(tag: "line", attrs: ["x2": "10"])?.toSVGPathData() == "M0 0 L10 0")
        #expect(VectorPathEngine.fromSVGElement(tag: "line", attrs: ["x2": "1in", "y2": "12pt"])?.toSVGPathData()
            == "M0 0 L96 16")
        #expect(VectorPathEngine.fromSVGElement(tag: "polygon", attrs: ["points": "0,0 10,0 5,10"])?.toSVGPathData()
            == "M0 0 L10 0 L5 10 Z")
        #expect(VectorPathEngine.fromSVGElement(tag: "polyline", attrs: ["points": "0,0 10,0 5,10"])?.toSVGPathData()
            == "M0 0 L10 0 L5 10")
        #expect(VectorPathEngine.fromSVGElement(tag: "polygon", attrs: ["points": "0,0 10 5,"]) == nil)
    }

    @Test func freehandSimplifiesAndFitsCubicsAndFlattenRespectsCurvature() throws {
        let samples = [p(0, 0), p(3, 0.2), p(5, 0), p(5, 6), p(5, 6)]
        let smooth = VectorPathEngine.makeFreehandPath(points: samples, tolerance: 0.5)
        let polyline = VectorPathEngine.makeFreehandPath(points: samples, tolerance: 0.5, smooth: false)
        let anchors = try #require(smooth.subpaths.first?.anchors)
        #expect(anchors.map(\.point) == polyline.subpaths.first?.anchors.map(\.point))
        #expect(anchors.map(\.point) == [p(0, 0), p(5, 0), p(5, 6)])
        #expect(anchors[1].handleIn != nil && anchors[1].handleOut != nil)
        #expect(!polyline.toSVGPathData().contains("C"))
        #expect(VectorPathEngine.makeFreehandPath(points: []).subpaths.isEmpty)
        #expect(VectorPathEngine.makeFreehandPath(points: [p(1, 2)]).toSVGPathData() == "M1 2")

        let cubic = try VectorPathEngine.parse("M0 0 C0 12 12 12 12 0")
        let bounds = try #require(VectorPathEngine.boundingBox(of: cubic))
        #expect(bounds.height == 9)
        let coarse = try #require(VectorPathEngine.flatten(cubic, tolerance: 1).first)
        let fine = try #require(VectorPathEngine.flatten(cubic, tolerance: 0.01).first)
        #expect(fine.count > coarse.count && fine.first == p(0, 0) && fine.last == p(12, 0))
        let backtracking = try VectorPathEngine.parse("M0 0 C20 0 -20 0 1 0")
        let backtrackBounds = try #require(VectorPathEngine.boundingBox(of: backtracking))
        #expect(backtrackBounds.x < -5 && backtrackBounds.width > 10)
        #expect(VectorPathEngine.flatten(backtracking, tolerance: 0.01).first?.count ?? 0 > 2)
    }

    @Test func projectsAnchorsAndInvertsStageDeltasThroughParentCTM() throws {
        let matrix = AffineMatrix2D.translation(dx: 15, dy: -8)
            .multiplied(by: .rotation(.pi / 2))
            .multiplied(by: .scale(sx: 2, sy: 3))
        let local = p(4, 5)
        let stage = VectorPathEngine.projectPointToStage(local, worldMatrix: matrix)
        #expect(stage.distance(to: p(0, 0)) < 1e-10)
        #expect(VectorPathEngine.unprojectStagePointToLocal(stage, worldMatrix: matrix).distance(to: local) < 1e-10)
        #expect(VectorPathEngine.unprojectStageDeltaToLocal(p(-6, 6), worldMatrix: matrix).distance(to: p(3, 2)) < 1e-10)
        #expect(VectorPathEngine.unprojectStageDeltaToLocal(local, worldMatrix: .scale(sx: 0, sy: 1)) == local)
        #expect(VectorPathEngine.projectPointToStage(local, worldMatrix: nil) == local)

        let localPath = try VectorPathEngine.parse("M4 5 C4 6 5 7 6 8")
        let transformed = VectorPathEngine.transformed(localPath, by: matrix)
        let anchors = try #require(transformed.subpaths.first?.anchors)
        #expect(anchors[0].point.distance(to: stage) < 1e-10)
        #expect((anchors[0].handleOut?.distance(to: p(-3, 0)) ?? 1) < 1e-10)
        #expect((anchors[1].handleIn?.distance(to: p(-6, 2)) ?? 1) < 1e-10)
    }

    private func p(_ x: Double, _ y: Double) -> VectorPoint2D {
        VectorPoint2D(x: x, y: y)
    }
}

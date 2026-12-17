import Foundation
import Testing
import MotifCore

@Suite struct TransformAndVectorTests {
    @Test func matrixCompositionInverseAndDecomposition() throws {
        let matrix = AffineMatrix2D.translation(dx: 6, dy: -4)
            .multiplied(by: .rotation(.pi / 3))
            .multiplied(by: .scale(sx: 2, sy: -3))
        let local = CGPoint(x: 7, y: -2)
        let inverse = try #require(matrix.inverted())
        let result = inverse.apply(point: matrix.apply(point: local))
        #expect(abs(result.x - local.x) < 1e-10)
        #expect(abs(result.y - local.y) < 1e-10)
        #expect(AffineMatrix2D.translation(dx: 6, dy: -4).apply(vector: CGVector(dx: 1, dy: 2)) == CGVector(dx: 1, dy: 2))
        let parts = matrix.decompose()
        #expect(parts.tx == 6 && parts.ty == -4)
        #expect(abs(parts.sx - 2) < 1e-10)
        #expect(abs(parts.sy + 3) < 1e-10)
        #expect(abs(parts.rotationRad - .pi / 3) < 1e-10)
        #expect(AffineMatrix2D.scale(sx: 0, sy: 1).inverted() == nil)
    }

    @Test func rootProjectionSeparatesClientOffsetsFromGestureDeltas() throws {
        let viewport = StageViewBox(x: 0, y: 0, w: 500, h: 280)
        let size = CGSize(width: 250, height: 140)
        let root = AffineMatrix2D(a: 0, b: 2, c: -3, d: 0, tx: 160, ty: 10)
        let canvas = try #require(StageProjection(viewport: viewport, rootToViewport: root).canvas(size: size))
        let box = LayerRect(x: 10, y: 20, width: 40, height: 8, pivotX: 30, pivotY: 24)
        #expect(canvas.bounds(box) == CGRect(x: 38, y: 15, width: 12, height: 40))
        let center = canvas.toStage.apply(point: CGPoint(x: 44, y: 35))
        #expect(center.x == 30 && abs(center.y - 24) <= center.y.ulp)
        #expect(canvas.delta(CGSize(width: 3, height: 5)) == CGVector(dx: 5, dy: -2))
        let collapsed = StageProjection(viewport: viewport, rootToViewport: .scale(sx: 0, sy: 1))
        #expect(collapsed.canvas(size: size) == nil)
        #expect(StageProjection(viewport: viewport, rootToViewport: nil).canvas(size: size) == nil)
    }

    @Test func scaleAndRotationKeepThePivotStationary() {
        let pivot = CGPoint(x: 873.125, y: -420.5)
        let delta = TransformDelta(scaleX: 1.8, scaleY: 0.6, rotation: 63, pivotX: pivot.x, pivotY: pivot.y)
        let result = AffineMatrix2D.pivotTransform(delta: delta).apply(point: pivot)
        #expect(hypot(result.x - pivot.x, result.y - pivot.y) < 1e-6)
        let translated = AffineMatrix2D.pivotTransform(delta: TransformDelta(dx: 19, dy: -2, rotation: 90))
        let point = translated.apply(point: CGPoint(x: 2, y: 0))
        #expect(abs(point.x - 19) < 1e-6 && abs(point.y) < 1e-6)
    }

    @Test func normalizesAndEditsSVGPath() throws {
        var path = try SVGPathParser("m10 10 2 3 h4 v-2 c1 2 3 4 5 6 s7 8 9 10 q1 2 3 4 t5 6 z M1e-2-.5 L3 4")
        #expect(path.anchors.map(\.command) == [.move, .line, .line, .line, .cubic, .cubic, .quadratic, .quadratic, .close, .move, .line])
        #expect(path.anchors[5].c1x == 23)
        #expect(path.anchors[5].c1y == 19)
        #expect(path.anchors[7].qx == 35)
        #expect(path.anchors[7].qy == 33)
        try path.moveAnchor(index: 4, dx: 3, dy: -2)
        #expect(path.anchors[4].x == 24 && path.anchors[4].y == 15)
        #expect(path.anchors[4].c2x == 22 && path.anchors[4].c2y == 13)
        #expect(path.anchors[5].c1x == 26 && path.anchors[5].c1y == 17)
        try path.moveControlHandle(index: 4, handle: .c1, dx: 2, dy: 0)
        try path.moveControlHandle(index: 7, handle: .q1, dx: -2, dy: 1)
        try path.moveAnchor(index: 8, dx: -1, dy: 1)
        #expect(path.anchors[0].x == 9 && path.anchors[8].x == 9)
        let text = try SVGPathParser.serialize(path.anchors)
        #expect(text.hasSuffix("M0.01 -0.5 L3 4"))
        #expect(try SVGPathParser.parse(text) == path.anchors)
        let authored = try SVGPathParser.parse("M0.1234567890123456 0.0000000000000001 L3 4")
        #expect(try SVGPathParser.parse(SVGPathParser.serialize(authored)) == authored)
    }

    @Test(arguments: ["L0 0", "M,1 2", "M1 2,", "M1,,2", "M0 0 C1 2", "M0 0 Z 1 2", "M0 0 L1e500 8"])
    func rejectsMalformedSVGPaths(_ source: String) {
        #expect(throws: SVGPathParser.PathError.self) { try SVGPathParser.parse(source) }
    }

    @Test func authorizationExpiresWithSessionContext() {
        var coordinator = VectorSessionCoordinator()
        let project = URL(fileURLWithPath: "/tmp/project")
        coordinator.enter(project: project, objectId: "one", definitionFile: "shared.js")
        #expect(coordinator.needsAuthorization)
        coordinator.authorize(.global)
        coordinator.enter(project: project, objectId: "one", definitionFile: "shared.js")
        #expect(coordinator.authorizedChoice == .global)
        #expect(!coordinator.needsAuthorization)
        coordinator.enter(project: project, objectId: "two", definitionFile: "shared.js")
        #expect(coordinator.authorizedChoice == nil)
        coordinator.authorize(.local)
        coordinator.enter(project: project, objectId: "two", definitionFile: "other.js")
        #expect(coordinator.needsAuthorization)
        coordinator.authorize(.generator)
        coordinator.externalDiskEdit()
        #expect(coordinator.needsAuthorization)
        coordinator.authorize(.global)
        coordinator.enter(project: project.appending(path: "other"), objectId: "two", definitionFile: "other.js")
        #expect(coordinator.needsAuthorization)
        coordinator.authorize(.global)
        coordinator.exit()
        #expect(coordinator.authorizedChoice == nil)
        #expect(!coordinator.needsAuthorization)
        coordinator.enter(project: project, objectId: "two", definitionFile: "other.js")
        #expect(coordinator.needsAuthorization)
        coordinator.authorize(.global)
        coordinator.enter(project: project, objectId: "unmapped", definitionFile: nil)
        #expect(coordinator.authorizedChoice == nil)
        #expect(!coordinator.needsAuthorization)
    }
}

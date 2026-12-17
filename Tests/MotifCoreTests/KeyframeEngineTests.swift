import Foundation
import MotifCore
import Testing

@Suite struct KeyframeEngineTests {
    private func key(_ id: String, _ seconds: Double, _ value: Double) -> AnimationKeyframe {
        AnimationKeyframe(id: id, seconds: seconds, value: .scalar(value))
    }

    @Test func linearHoldMutedAndExactKeys() {
        let a = key("a", 0, 5)
        let b = key("b", 2, 9)
        var muted = key("muted", 1, 99)
        muted.muted = true
        #expect(KeyframeEvaluator.evaluate(keys: [b, muted, a], at: .fromSeconds(1)) == .scalar(7))
        #expect(KeyframeEvaluator.evaluate(keys: [a.hold(), b], at: .fromSeconds(1.99)) == .scalar(5))
        #expect(KeyframeEvaluator.evaluate(keys: [a.hold(), b], at: b.time) == b.value)
        #expect(KeyframeEvaluator.evaluate(keys: [a, b.hold()], at: .fromSeconds(1)) == .scalar(7))
        #expect(KeyframeEvaluator.evaluate(keys: [muted], at: .zero) == nil)
    }

    @Test func matchingSVGTransformListsInterpolateWithoutBakingTheOriginalMotion() {
        let a = AnimationKeyframe(seconds: 1, value: .discrete("translate(0 10) rotate(-5) scale(1) matrix(1,0,0,1,0,0)"))
        let b = AnimationKeyframe(seconds: 3, value: .discrete("translate(10,0) rotate(15) scale(2) matrix(1 0 0 1 4 8)"))
        let halfway = MediaTick.fromSeconds(2)
        let expected = AnimatedValue.discrete("translate(5 5) rotate(5) scale(1.5) matrix(1 0 0 1 2 4)")
        #expect(KeyframeEvaluator.evaluate(keys: [a, b], at: halfway) == expected)
        #expect(KeyframeEvaluator.evaluate(keys: [a.hold(), b], at: halfway) == a.value)
        #expect(a.value.lerp(to: .discrete("scale(2)"), t: 0.5) == a.value)
        #expect(AnimatedValue.discrete("rotate(0 5 5)").lerp(to: .discrete("rotate(20 5 5)"), t: 0.5)
            == .discrete("rotate(10 5 5)"))
        #expect(!AnimatedValue.discrete("url(#a)").interpolates)
    }

    @Test func effectCraftMixedBezierReference() throws {
        var a = key("a", 0, 3.5)
        a.outInterp = .bezier
        a.outEase = [TemporalEase(speed: 0, influence: 0.5)]
        let keys = [a, key("b", 2, 0.5)]
        let quarter = try #require(KeyframeEvaluator.evaluate(keys: keys, at: .fromSeconds(0.5))?.components.first)
        let half = try #require(KeyframeEvaluator.evaluate(keys: keys, at: .fromSeconds(1))?.components.first)
        #expect(abs(quarter - 3.290) < 0.0005)
        #expect(abs(half - 2.657) < 0.0005)
        #expect(KeyframeEvaluator.sideEase(keys: keys, index: 1, dimension: 0, spatial: false, outgoing: false)
            == TemporalEase(speed: -1.5, influence: 1.0 / 6.0))
        #expect(abs(KeyframeEvaluator.solveU(0, 1, 0, 1, 0.5000000001) - 0.5002924018) < 1e-8)
    }

    @Test func bezierCanMoveBetweenEqualEndpointValues() throws {
        var a = key("a", 0, 10).eased()
        var b = key("b", 2, 10).eased()
        a.outEase = [TemporalEase(speed: 4, influence: 1.0 / 3.0)]
        b.inEase = [TemporalEase(speed: -4, influence: 1.0 / 3.0)]
        let midpoint = try #require(KeyframeEvaluator.evaluate(keys: [a, b], at: .fromSeconds(1))?.components.first)
        #expect(abs(midpoint - 12) < 1e-10)
    }

    @Test func autoBezierAndContinuousEditing() throws {
        var middle = key("m", 1, 2).eased()
        middle.autoBezier = true
        middle.continuous = true
        let keys = [key("a", 0, 0), middle, key("b", 3, 9)]
        let ease = TemporalEase(speed: 3, influence: 1.0 / 6.0)
        #expect(KeyframeEvaluator.effectiveEase(keys: keys, index: 1, dimension: 0, spatial: false, outgoing: true) == ease)
        #expect(KeyframeEvaluator.effectiveEase(keys: keys, index: 1, dimension: 0, spatial: false, outgoing: false) == ease)
        let custom = TemporalEase(speed: -1, influence: 0.6)
        let edited = KeyframeEvaluator.setEase(keys, id: "m", outEase: [custom])
        #expect(edited[1].outEase == [custom])
        #expect(edited[1].inEase == [TemporalEase(speed: -1, influence: TemporalEase.easy.influence)])
        #expect(!edited[1].autoBezier)
        #expect(edited[1].continuous)
    }

    @Test func spatialArcLengthAndRoving() throws {
        var a = AnimationKeyframe(id: "a", time: .zero, value: .vec2(0, 0), spatialOut: [0, 10])
        let b = AnimationKeyframe(id: "b", time: .fromSeconds(2), value: .vec2(10, 0), spatialIn: [0, 10])
        let keys = [a, b]
        #expect(abs(KeyframeEvaluator.spatialSegmentLength(keys: keys, index: 0) - 20) < 1e-8)
        let quarter = try #require(KeyframeEvaluator.evaluate(keys: keys, at: .fromSeconds(0.5), spatial: true))
        #expect(abs(quarter.components[0] - 1.058925) < 1e-5)
        #expect(abs(quarter.components[1] - 4.83524) < 1e-5)
        #expect(abs(KeyframeEvaluator.speed(keys: keys, at: .fromSeconds(0.5), spatial: true) - 10) < 1e-4)

        a.spatialOut = []
        var rover = AnimationKeyframe(id: "m", time: .fromSeconds(1.5), value: .vec2(3, 0), roving: true).eased()
        let last = AnimationKeyframe(id: "c", time: .fromSeconds(2), value: .vec2(12, 0))
        var run = [a, rover, last]
        #expect(KeyframeEvaluator.retimeRoving(&run, spatial: true))
        #expect(run[1].time == .fromSeconds(0.5))
        #expect(run[1].id == rover.id && run[1].inInterp == .linear && run[1].outInterp == .linear)
        #expect(!KeyframeEvaluator.retimeRoving(&run, spatial: true))
        rover.value = a.value
        run = [a, rover, last]
        #expect(KeyframeEvaluator.retimeRoving(&run, spatial: true))
        #expect(run[1].time == MediaTick(1))
    }

    @Test func timeReverseMirrorsTheCurveAndKeepsIdentities() throws {
        var a = key("a", 1, 5)
        a.outInterp = .bezier
        a.outEase = [TemporalEase(speed: 1, influence: 0.6)]
        let b = key("b", 3, 1)
        let original = [a, b]
        var reversed = original
        KeyframeEvaluator.timeReverse(&reversed)
        #expect(reversed.map(\.id) == ["b", "a"])
        #expect(reversed[1].inEase == [TemporalEase(speed: -1, influence: 0.6)])
        for i in 0...20 {
            let t = MediaTick.fromSeconds(1 + Double(i) / 10)
            let forward = try #require(KeyframeEvaluator.evaluate(keys: original, at: t)?.components.first)
            let backward = try #require(KeyframeEvaluator.evaluate(keys: reversed, at: a.time + b.time - t)?.components.first)
            #expect(abs(forward - backward) < 1e-10)
        }
        KeyframeEvaluator.timeReverse(&reversed)
        #expect(reversed == original)

        let extreme = [
            AnimationKeyframe(id: "min", time: MediaTick(Int64.min), value: .scalar(1)),
            AnimationKeyframe(id: "zero", time: .zero, value: .scalar(2)),
            AnimationKeyframe(id: "max", time: MediaTick(Int64.max), value: .scalar(3)),
        ]
        reversed = extreme
        KeyframeEvaluator.timeReverse(&reversed)
        #expect(reversed.map(\.time) == [MediaTick(Int64.min), MediaTick(-1), MediaTick(Int64.max)])
        KeyframeEvaluator.timeReverse(&reversed)
        #expect(reversed == extreme)
    }

    @Test func colorGradientAndDiscreteValues() throws {
        let red = try #require(AnimatedColor(hexOrCSS: "#FF000080"))
        let blue = try #require(AnimatedColor(hexOrCSS: "rgba(0, 0, 255, 0.5)"))
        #expect(red.toHexString(includeAlpha: true) == "#FF000080")
        #expect(AnimatedColor(hexOrCSS: blue.toCSSRGBA()) == blue)
        #expect(AnimatedColor(hexOrCSS: "rgba(0, 0, 255, NaN)") == nil)
        #expect(red.lerp(to: blue, t: 0.5).toHexString() == "#800080")
        let start = AnimatedValue.gradient([AnimatedGradientStop(position: 0, color: red)])
        let end = AnimatedValue.gradient([AnimatedGradientStop(position: 1, color: blue)])
        #expect(start.lerp(to: end, t: 0.5) == .gradient([
            AnimatedGradientStop(position: 0.5, color: red.lerp(to: blue, t: 0.5)),
        ]))
        #expect(start.lerp(to: .gradient([]), t: 0.5) == start)
        #expect(AnimatedValue.discrete("a").lerp(to: .discrete("b"), t: 0.99) == .discrete("a"))
        let values: [AnimatedValue] = [.scalar(1), .vec2(2, 3), .color(red), start, .discrete("a"), .path(.init())]
        for value in values {
            #expect(try JSONDecoder().decode(AnimatedValue.self, from: JSONEncoder().encode(value)) == value)
        }
    }

    @Test func batchEditsPreserveKeysAndStableOrdering() throws {
        let original = [key("b", 2, 2), key("a", 0, 0), key("c", 4, 4)]
        let moved = KeyframeEvaluator.moveKeyframes(original, ids: ["b"], deltaTicks: .fromSeconds(-3))
        #expect(moved.map(\.id) == ["b", "a", "c"])
        #expect(moved.first?.time == .fromSeconds(-1))
        let copied = KeyframeEvaluator.copyKeyframes(original, ids: ["a", "c"], toStartTick: .fromSeconds(5)) {
            "copy-\($0.id)"
        }
        #expect(copied.map(\.id) == ["a", "b", "c", "copy-a", "copy-c"])
        #expect(copied.last?.time == .fromSeconds(9))
        let deleted = KeyframeEvaluator.deleteKeyframes(copied, ids: ["a", "copy-a"])
        #expect(deleted.map(\.id) == ["b", "c", "copy-c"])
        var edited = KeyframeEvaluator.setInterpolation(deleted, ids: ["c"], inInterp: .linear, outInterp: .bezier, easyEase: true)
        #expect(edited[1].outEase == [.easy])
        #expect(edited[1].inEase.isEmpty)
        let ease = TemporalEase(speed: 3, influence: 0.25)
        edited = KeyframeEvaluator.setEase(edited, id: "c", outEase: [ease])
        #expect(edited[1].outEase == [ease])
        #expect(KeyframeEvaluator.setKey(&edited, key("replacement", 4, 40)) == 1)
        #expect(KeyframeEvaluator.keyAt(keys: edited, at: .fromSeconds(4)) == 1)
        #expect(edited[1].id == "c" && edited[1].value == .scalar(40) && edited[1].outEase == [ease])
        #expect(original.map(\.id) == ["b", "a", "c"])
    }

    @Test func curveSamplingAndRepeatedRandomSeeks() throws {
        let keys = [key("a", 0, 0), key("b", 2, -8)]
        let range = MediaTimeRange(start: .zero, duration: .fromSeconds(2))
        let samples = KeyframeEvaluator.sampleValueAndSpeed(keys: keys, range: range, count: 5, dimension: 0)
        #expect(samples.map(\.value) == [0, -2, -4, -6, -8])
        #expect(abs(samples[2].speed - 4) < 1e-9)
        #expect(abs(samples[2].velocity + 4) < 1e-9)
        #expect(samples.last?.tick == range.end)
        let procedural = KeyframeEvaluator.sampleProcedural(range: range, count: 3) { $0 * $0 }
        #expect(procedural.map(\.value) == [0, 1, 4])
        #expect(procedural.allSatisfy { !$0.isRealKeyframe })
        let eased = keys.map { $0.eased() }
        let baseline = (0...20).map {
            KeyframeEvaluator.evaluate(keys: eased, at: .fromSeconds(Double($0) / 10))
        }
        for i in [17, 5, 0, 3, 20, 17, 1, 12, 5, 19, 4] {
            #expect(KeyframeEvaluator.evaluate(keys: eased, at: .fromSeconds(Double(i) / 10)) == baseline[i])
        }
    }

    @Test func pathEvaluationPreservesCompatibilityAndStepsAtTheActualBoundary() throws {
        let a = try VectorPathEngine.parse("M0 0 L4 0")
        let b = try VectorPathEngine.parse("M1 0 L5 0")
        var start = AnimationKeyframe(time: .zero, value: .path(a)).eased()
        start.outEase = [TemporalEase(speed: 10, influence: 0.5)]
        let end = AnimationKeyframe(time: .fromSeconds(1), value: .path(b))
        let middle = try #require(KeyframeEvaluator.evaluatePathMorph(keys: [start, end], at: .fromSeconds(0.25)))
        guard case .interpolated = middle else { Issue.record("Expected a compatible path morph"); return }
        let incompatible = try VectorPathEngine.parse("M0 0 L4 0 Z")
        var changed = end
        changed.value = .path(incompatible)
        let keys = [start, changed]
        guard case .stepped(let stepped, _) = KeyframeEvaluator.evaluatePathMorph(keys: keys, at: .fromSeconds(0.5)) else {
            Issue.record("Expected an incompatible path to step"); return
        }
        #expect(stepped == a)
        #expect(KeyframeEvaluator.evaluate(keys: keys, at: changed.time) == changed.value)
    }
}

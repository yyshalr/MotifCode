import AVFoundation
import Foundation
import Testing
import MotifCore

@Suite struct TimelineAndCurveTests {
    @Test func rationalFrameClockAndTimelineSnapping() {
        let fps = RationalFPS.fps23_976
        #expect(fps.num == 24_000 && fps.den == 1_001 && fps.label == "23.976")
        #expect(fps.frameTime(index: 24_000, inTime: 1.5) == 1_002.5)
        #expect(fps.frameCount(inTime: 1.5, outTime: 1_002.5) == 24_000)
        #expect(RationalFPS.fps24.frameTime(index: 12, inTime: 0) == 0.5)
        #expect(RationalFPS.fps60.frameTime(index: 30, inTime: 0) == 0.5)
        #expect(RationalFPS(num: 1, den: 0).frameCount(inTime: 0, outTime: 1) == 0)
        let timeline = TimelineEngine(cues: [
            AuthorCue(id: "A", label: "A", start: 0, end: 1.01, colorHex: "#FFFFFF"),
            AuthorCue(id: "B", label: "B", start: 1.01, end: 2, colorHex: "#FFFFFF"),
        ], markers: [
            TimelineMarker(id: "mark", time: 1.53, endTime: 1.8, label: "Lyric", kind: .lyric),
        ], fps: .fps24, duration: 2)
        #expect(timeline.cues(at: 1.01).first?.id == "B")
        #expect(timeline.cues(at: 2).isEmpty)
        #expect(timeline.snap(time: 1.011, tolerance: 0.02) == 1.01)
        #expect(timeline.snap(time: 1.531, tolerance: 0.02) == 1.53)
        #expect(timeline.snap(time: 1.801, tolerance: 0.02) == 1.8)
        #expect(timeline.snap(time: 0.51, tolerance: 0.02) == 0.5)
        #expect(timeline.snap(time: 0.51, tolerance: 0.005) == 0.51)
        #expect(timeline.clampRange(inTime: -1, outTime: 4) == 0...2)
        #expect(timeline.clampRange(inTime: 1.5, outTime: 0.5) == 1.5...1.5)
        #expect(timeline.frameIndex(at: 0.5) == 12)
        #expect(timeline.time(atFrame: 12) == 0.5)
    }

    @Test func evaluatesBezierAndAnalyticVelocity() throws {
        #expect(CurveEngine.evaluate(bezier: .linear, x: 0.3) == 0.3)
        #expect(abs(CurveEngine.evaluate(bezier: .ease, x: 0.5) - 0.802403387584857) < 1e-10)
        #expect(CurveEngine.evaluate(bezier: .easeInOut, x: 0.5) == 0.5)
        #expect(CurveEngine.velocity(bezier: .linear, x: 0, duration: 2, deltaValue: 8) == 4)
        let step = 1e-5
        let gradient = (CurveEngine.evaluate(bezier: .ease, x: 0.37 + step)
            - CurveEngine.evaluate(bezier: .ease, x: 0.37 - step)) / (2 * step)
        let velocity = try #require(CurveEngine.velocity(bezier: .ease, x: 0.37, duration: 2, deltaValue: -8))
        #expect(abs(velocity - (-4 * gradient)) < 1e-7)
        let vertical = CubicBezier(p1x: 0, p1y: 1, p2x: 1, p2y: 1)
        #expect(CurveEngine.velocity(bezier: vertical, x: 0, duration: 1, deltaValue: 1) == nil)
        let flat = CubicBezier(p1x: 1, p1y: 0, p2x: 0, p2y: 1)
        #expect(CurveEngine.evaluate(bezier: flat, x: 0.5) == 0.5)
    }

    @Test func samplesTrackInTimeAndUsesOutgoingEasing() {
        let track = CurveTrack(id: "x", objectId: "object", property: "x", colorHex: "#FF00FF", keyframes: [
            CurveKeyframe(id: "c", time: 4, value: 30, easing: .ease),
            CurveKeyframe(id: "a", time: 0, value: 0, easing: .linear),
            CurveKeyframe(id: "b", time: 2, value: 10, easing: .easeInOut),
        ])
        let points = CurveEngine.sample(track: track, count: 5)
        #expect(points.map(\.time) == [0, 1, 2, 3, 4])
        #expect(points.map(\.value) == [0, 5, 10, 20, 30])
        #expect(points[2].velocity == 0)
        #expect(points.last?.velocity == 0)
    }

    @Test func syntheticStereoWAVUsesPeakPerChannelAndExactDuration() throws {
        let tmp = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let url = tmp.appending(path: "wave.wav")
        let rate = 8_000.0
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 803))
        let channels = try #require(buffer.floatChannelData)
        buffer.frameLength = 803
        for index in 0..<803 {
            channels[0][index] = index < 401 ? -0.25 : 0
            channels[1][index] = index < 201 ? 0 : index < 601 ? 0.5 : -0.125
        }
        do {
            var settings = format.settings
            settings[AVLinearPCMIsNonInterleaved] = false
            let file = try AVAudioFile(forWriting: url, settings: settings)
            try file.write(from: buffer)
        }
        let waveform = try AudioWaveformLoader.load(url: url, bins: 4)
        #expect(waveform.duration == 803 / rate)
        #expect(waveform.peaks == [0.5, 1, 1, 0.25])
        #expect(throws: AudioWaveformLoader.WaveformError.self) {
            try AudioWaveformLoader.load(url: url, bins: 0)
        }
    }
}

extension TimelineAndCurveTests {
    @Test func groupDragExcludesOwnersWithoutErasingCoincidentEdges() throws {
        let engine = TimelineEngine(fps: .fps24, duration: 8)
        let selected: [String: MediaTimeRange] = [
            "a": .init(start: .fromSeconds(1.1), duration: .fromSeconds(2)),
            "b": .init(start: .fromSeconds(4.1), duration: .fromSeconds(3))
        ]
        let own = TimelineAnchor(owner: "a", time: .fromSeconds(1.1))
        let same = TimelineAnchor(owner: "c", time: .fromSeconds(1.1))
        let tolerance = MediaTick.fromSeconds(0.005)
        let raw = MediaTick.fromSeconds(0.003)
        let without = try #require(engine.drag(.move, intervals: selected, delta: raw, tolerance: tolerance, anchors: [own]))
        #expect(without.delta == raw)
        let snapped = try #require(engine.drag(.move, intervals: selected, delta: raw, tolerance: tolerance, anchors: [own,same]))
        #expect(snapped.delta == .zero)
        #expect(snapped.anchor == same)
        let end = try #require(engine.drag(.move, intervals: selected, delta: .fromSeconds(5)))
        #expect(end.delta == .fromSeconds(0.9))
        let start = try #require(engine.drag(.move, intervals: selected, delta: .fromSeconds(-5)))
        #expect(start.delta == .fromSeconds(-1.1))
        let crop = try #require(engine.drag(.trimStart, intervals: selected, delta: .fromSeconds(3)))
        #expect(crop.delta == .fromSeconds(2) - MediaTick(1))
        let shortest = try #require(engine.drag(.trimEnd, intervals: selected, delta: .fromSeconds(-3)))
        #expect(shortest.delta == -.fromSeconds(2) + MediaTick(1))
    }

    @Test func snapToleranceUsesViewportDistanceAndEmptySpansUseTheOccupiedUnion() {
        let engine = TimelineEngine(fps: .init(num: 30000, den: 1001), duration: 10)
        let t = MediaTick.fromSeconds(1.12345)
        let mark = TimelineAnchor(owner: "effect", time: t + .fromSeconds(0.002))
        #expect(engine.snap(t, pixelRadius: 4, width: 1000, anchors: [mark]) == mark.time)
        #expect(engine.snap(t, pixelRadius: 4, width: 24000, anchors: [mark]) == t)
        let intervals = [(1.0,4.0),(2,5),(6,7),(7,8),(9,10)].map {
            MediaTimeRange(start: .fromSeconds($0.0), duration: .fromSeconds($0.1 - $0.0))
        }
        let gaps = TimelineEngine.gaps(in: Array(intervals.reversed()))
        #expect(gaps.map(\.start.seconds) == [5,8])
        #expect(gaps.map(\.duration.seconds) == [1,1])
    }
}

extension TimelineAndCurveTests {
    private func clip(_ start: Int, _ end: Int, rate: Double = 1, offset: Double = 0) throws -> SourcePlacement {
        let text = #"""
            {"id":"flag","originIndex":0,"label":"flag","type":"guard","start":\#(start),"end":\#(end),
             "source":{"file":"scene.js","start":0,"end":20},"consumer":{"file":"scene.js","start":6,"end":18},
             "clock":{"kind":"affine","parentRate":1,"parentOffset":0,"origin":2,"offset":\#(offset),"rate":\#(rate)}}
            """#
        return try JSONDecoder().decode(SourcePlacement.self, from: Data(text.utf8))
    }

    @Test func inverseStretchFindsTheExactSideOfASubframePulse() throws {
        let before = try clip(2, 10, rate: 0.75)
        let after = try clip(4, 10, offset: -2)
        let instant = try #require(before.samePhase(as: after, at: 6))
        #expect(before.clock.localTime(instant) == after.clock.localTime(6))
        #expect(before.clock.localTime(instant) == 2)
        let previous = try #require(before.samePhase(as: after, at: 6.0.nextDown))
        #expect(previous < instant)
    }

    @Test func dragReadoutUsesTheResultingSourceRateAcrossConsecutiveStretches() throws {
        let slow = try clip(2, 14, rate: 0.5)
        #expect(slow.sourceRate(stretchedTo: 6) == 1)
        #expect(slow.sourceRate(stretchedTo: 24) == 0.25)
        #expect(slow.sourceRate(stretchedTo: 0) == nil)
        let reversed = try clip(4, 10, rate: -2)
        #expect(reversed.sourceRate(stretchedTo: 12) == -1)
        let still = try clip(4, 10, rate: 0)
        #expect(still.sourceRate(stretchedTo: 3) == 0)
    }

    @Test func restoredTrimNeverBorrowsThePoseAcrossAnExcludedEdge() throws {
        let before = try clip(3, 7)
        let restored = try clip(2, 8)
        #expect(before.samePhase(as: restored, at: 3.0.nextDown) == nil)
        #expect(before.samePhase(as: restored, at: 3) == 3)
        #expect(before.samePhase(as: restored, at: 7.0.nextDown) == 7.0.nextDown)
        #expect(before.samePhase(as: restored, at: 7) == nil)
    }

    @Test func shiftFullSpanIntoViewAndMoveTailBackWithoutStretching() throws {
        let engine = TimelineEngine(fps: .fps24, duration: 15)
        let full = ["a": MediaTimeRange(start: .zero, duration: .fromSeconds(15))]
        let forward = try #require(engine.drag(.move, intervals: full, delta: .fromSeconds(2)))
        #expect(forward.delta == .fromSeconds(2))
        let later = ["a": MediaTimeRange(start: forward.delta, duration: .fromSeconds(15))]
        let back = try #require(engine.drag(.move, intervals: later, delta: .fromSeconds(-10)))
        #expect(back.delta == .fromSeconds(-2))
        let group = later.merging(["b": .init(start: .fromSeconds(10), duration: .fromSeconds(4))]) { a,_ in a }
        let moved = try #require(engine.drag(.move, intervals: group, delta: .fromSeconds(3)))
        #expect(moved.delta == .fromSeconds(1))
        let trim = try #require(engine.drag(.trimEnd, intervals: later, delta: .fromSeconds(-5)))
        #expect(trim.delta == .fromSeconds(-5))
    }
}

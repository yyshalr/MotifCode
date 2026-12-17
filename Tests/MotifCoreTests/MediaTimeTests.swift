import Foundation
import Testing
import MotifCore

@Suite struct MediaTimeTests {
    @Test func broadcastFrameRatesHaveExactTickDurations() {
        let rates: [RationalFPS] = [.fps23_976, .fps24, .fps25, .fps29_97, .fps30,
                                    .fps50, .fps59_94, .fps60, .fps120]
        for rate in rates {
            #expect(rate.frameDurationTick.rawValue * Int64(rate.num) == MediaTick.ticksPerSecond * Int64(rate.den))
            for frame: Int64 in [-1_000_001, -2, -1, 0, 1, 2, 1_000_001] {
                let tick = rate.tick(ofFrame: frame)
                #expect(tick == rate.frameDurationTick.mulRatio(num: frame, den: 1))
                #expect(rate.frameIndex(at: tick) == frame)
                #expect(rate.frameIndex(at: tick - MediaTick(1)) == frame - 1)
            }
        }
    }

    @Test func audioSampleRatesRoundTripWithoutDrift() {
        for rate: Int64 in [44_100, 48_000, 96_000] {
            #expect(MediaTick.ticksPerSecond % rate == 0)
            #expect(MediaTick.fromUnits(rate, perSecond: rate).seconds == 1)
            for samples: Int64 in [-300_001, -1, 0, 1, 172_800 * rate + 1] {
                let tick = MediaTick.fromUnits(samples, perSecond: rate)
                #expect(tick.toUnitsFloor(perSecond: rate) == samples)
                #expect((tick - MediaTick(1)).toUnitsFloor(perSecond: rate) == samples - 1)
            }
        }
    }

    @Test func signedRationalConversionsAndNumericCodable() throws {
        let tick = MediaTick.fromRational(pts: 45_000, num: 1, den: 90_000)
        #expect(tick.seconds == 0.5)
        #expect(tick.toRationalFloor(num: 1, den: 90_000) == 45_000)
        #expect((-tick - MediaTick(1)).toRationalFloor(num: 1, den: 90_000) == -45_001)
        #expect(MediaTick(3).mulRatio(num: -1, den: 2) == MediaTick(-2))
        #expect(MediaTick(3).mulRatio(num: 1, den: -2) == MediaTick(-2))
        #expect(MediaTick.fromRational(pts: 1, num: -1, den: 7) == MediaTick(-36_288_000_000))
        let encoded = try JSONEncoder().encode(MediaTick(-42))
        #expect(String(decoding: encoded, as: UTF8.self) == "-42")
        #expect(try JSONDecoder().decode(MediaTick.self, from: encoded) == MediaTick(-42))
    }

    @Test func int64TicksSurviveJSONDecodingByJavaScript() throws {
        for raw in [Int64.max, 9_007_199_254_740_993, -9_007_199_254_740_993, Int64.min] {
            let encoded = try JSONEncoder().encode(MediaTick(raw))
            #expect(String(decoding: encoded, as: UTF8.self) == "\"\(raw)\"")
            #expect(try JSONDecoder().decode(MediaTick.self, from: encoded).rawValue == raw)
        }
    }

    @Test func extremesSaturateWithoutIntegerOrFloatingPointTraps() {
        let highest = MediaTick(Int64.max)
        let lowest = MediaTick(Int64.min)
        #expect(MediaTick.fromSeconds(.nan) == .zero)
        #expect(MediaTick.fromSeconds(.infinity) == .max)
        #expect(MediaTick.fromSeconds(-.greatestFiniteMagnitude) == .min)
        #expect(highest + MediaTick(7) == highest)
        #expect(lowest - MediaTick(7) == lowest)
        #expect(-lowest == highest)
        #expect(MediaTick.fromUnits(Int64.max, perSecond: 1) == highest)
        #expect(MediaTick.fromRational(pts: Int64.max, num: Int64.max, den: -1) == lowest)
        #expect(MediaTick.fromRational(pts: Int64.min, num: Int64.max, den: -1) == highest)
        #expect(MediaTick.fromRational(pts: 0, num: Int64.min, den: 0) == .zero)
        #expect(highest.toUnitsFloor(perSecond: Int64.max) == Int64.max)
        #expect(lowest.toRationalFloor(num: 0, den: Int64.max) == Int64.min)
        #expect(lowest.mulRatio(num: -1, den: 1) == highest)
        #expect(RationalFPS(num: 1, den: Int.max).tick(ofFrame: Int64.min) == lowest)
        #expect(RationalFPS(num: Int.max, den: Int.max).tick(ofFrame: 1) == .fromSeconds(1))
        #expect(RationalFPS(num: 1, den: 0).frameDurationTick == .zero)
    }

    @Test func fractionalFrameBoundariesAndNearestSnap() {
        let rate = RationalFPS(num: 2_469, den: 200)
        #expect(rate.tick(ofFrame: 1) == MediaTick(20_576_427_704))
        #expect(rate.tick(ofFrame: -1) == MediaTick(-20_576_427_703))
        for frame: Int64 in [-1_000_001, -2, -1, 0, 1, 2, 1_000_001] {
            let start = rate.tick(ofFrame: frame)
            let next = rate.tick(ofFrame: frame + 1)
            #expect(rate.frameIndex(at: start) == frame)
            #expect(rate.frameIndex(at: next - MediaTick(1)) == frame)
            #expect(rate.snap(next - MediaTick(1)) == start)
            #expect(rate.snapNearest(next - MediaTick(1)) == next)
        }
        let halfFrame = RationalFPS.fps30.frameDurationTick.mulRatio(num: 1, den: 2)
        #expect(RationalFPS.fps30.snapNearest(halfFrame) == .zero)
        #expect(RationalFPS.fps30.snapNearest(-halfFrame) == RationalFPS.fps30.tick(ofFrame: -1))
    }

    @Test func dropFrameTimecodeSkipsLabelsButKeepsEveryTenthMinute() {
        let rate = RationalFPS.fps29_97
        #expect(rate.isNTSC && rate.supportsDropFrame && rate.timecodeBase == 30)
        #expect(RationalFPS.fps23_976.isNTSC && !RationalFPS.fps23_976.supportsDropFrame)
        #expect(RationalFPS(num: 60_000, den: 2_002).supportsDropFrame)
        #expect(rate.formatTimecode(at: rate.tick(ofFrame: 1_799), dropFrame: true) == "00;00;59;29")
        #expect(rate.formatTimecode(at: rate.tick(ofFrame: 1_800), dropFrame: true) == "00;01;00;02")
        #expect(rate.formatTimecode(at: rate.tick(ofFrame: 17_982), dropFrame: true) == "00;10;00;00")
        #expect(rate.formatTimecode(at: rate.tick(ofFrame: 107_892), dropFrame: true) == "01;00;00;00")
        #expect(rate.formatTimecode(at: rate.tick(ofFrame: -1_800), dropFrame: true) == "-00;01;00;02")
        #expect(rate.formatTimecode(at: rate.tick(ofFrame: 1_800)) == "00:01:00:00")
        #expect(RationalFPS.fps59_94.formatTimecode(at: RationalFPS.fps59_94.tick(ofFrame: 3_600), dropFrame: true) == "00;01;00;04")
        #expect(RationalFPS.fps24.formatTimecode(at: .fromSeconds(1), dropFrame: true) == "00:00:01:00")
        let highRate = RationalFPS(num: 120_000, den: 1_001)
        #expect(highRate.formatTimecode(at: highRate.tick(ofFrame: 7_200), dropFrame: true) == "00;01;00;008")
    }

    @Test func timeRangeIsHalfOpenAndClampsToAnIncludedTick() {
        let range = MediaTimeRange(start: MediaTick(-4), duration: MediaTick(7))
        #expect(range.contains(MediaTick(-4)))
        #expect(range.end == MediaTick(3))
        #expect(!range.contains(range.end))
        #expect(range.clamped(MediaTick(10)) == MediaTick(2))
        #expect(range.clamped(MediaTick(-10)) == range.start)
        #expect(MediaTick(9).clamped(to: MediaTick(-2)...MediaTick(5)) == MediaTick(5))
        let empty = MediaTimeRange(start: MediaTick(1), duration: .zero)
        #expect(!empty.contains(empty.start))
        #expect(empty.clamped(MediaTick(2)) == empty.start)
    }

    @Test func timelineSnappingAndZoomUseExactTickTargets() {
        let timeline = TimelineEngine(cues: [
            AuthorCue(id: "a", label: "A", start: 0, end: 1.01, colorHex: "#FFFFFF"),
        ], markers: [
            TimelineMarker(id: "m", time: 1.53, endTime: 1.8, label: "Cue", kind: .beat),
        ], fps: .fps24, duration: 4)
        let pivot = MediaTick.fromSeconds(1.25)
        let key = pivot + MediaTick(9)
        #expect(timeline.snap(tick: pivot + MediaTick(8), toleranceTicks: MediaTick(10), keyframeTicks: [key]) == key)
        #expect(timeline.snap(tick: .fromSeconds(1.011), toleranceTicks: .fromSeconds(0.005)) == .fromSeconds(1.01))
        #expect(timeline.snap(tick: .fromSeconds(1.531), toleranceTicks: .fromSeconds(0.005)) == .fromSeconds(1.53))
        #expect(timeline.snap(tick: .fromSeconds(1.801), toleranceTicks: .fromSeconds(0.005)) == .fromSeconds(1.8))
        #expect(timeline.snap(tick: .min, toleranceTicks: .zero) == .zero)
        let px = timeline.xPosition(for: pivot, zoom: 2, scrollOffset: 100, viewportWidth: 240)
        #expect(px == 50)
        #expect(timeline.tick(atNormalizedX: px / 240, zoom: 2, scrollOffset: 100, viewportWidth: 240) == pivot)
        #expect(timeline.tick(atNormalizedX: 1, zoom: 0, scrollOffset: 100, viewportWidth: 240) == .zero)
    }
}

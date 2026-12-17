import Foundation

/// One source consumer can expose multiple disjoint placements. Never extend
/// an observed node's lifetime to the next observation.
public struct SourcePlacement: Sendable, Codable, Equatable, Identifiable {
    public struct Clock: Sendable, Codable, Equatable {
        public let kind: String
        public let parentRate: Double
        public let parentOffset: Double
        public let parentFPS: Double?
        public let origin: Double?
        public let rate: Double?
        public let offset: Double?
        public let period: Double?

        public func parentTime(_ global: Double) -> Double {
            let seconds = global * parentRate + parentOffset
            guard let fps = parentFPS, fps > 0 else { return seconds }
            return floor(seconds * fps) / fps
        }

        public func localTime(_ global: Double) -> Double? {
            guard kind == "affine" || kind == "remainder", let origin, let rate, let offset else { return nil }
            let parent = parentTime(global)
            let value = (parent - origin) * rate + offset
            guard value.isFinite else { return nil }
            guard let period else { return value }
            // JavaScript % keeps the sign of the dividend.
            return period > 0 ? value.truncatingRemainder(dividingBy: period) : nil
        }
    }

    public let id: String
    public let originIndex: Int
    public let label: String
    public let type: String
    public private(set) var threeSource: String? = nil
    public let source: SourceLocation
    public let consumer: SourceLocation
    public let start: Double
    public let end: Double
    public let clock: Clock
    public let reason: String?

    public func contains(_ time: Double) -> Bool { start <= time && time < end }
    public var interval: MediaTimeRange {
        let left = MediaTick.fromSeconds(start)
        return .init(start: left, duration: MediaTick.fromSeconds(end) - left)
    }
}

public extension SourcePlacement {
    /// The rate shown in the inspector is relative to the parent clock.
    /// Stretch scales that rate, including a reverse or frozen source.
    func sourceRate(stretchedTo seconds: Double) -> Double? {
        guard seconds > 0, seconds.isFinite, clock.kind != "static", let rate = clock.rate else { return nil }
        let result = rate * ((end - start) / seconds)
        return result.isFinite ? result : nil
    }

    /// Invert the *unwrapped* branch, never the nearest repetition. A held
    /// source is comparable only when it retains the very same held phase.
    func samePhase(as proposed: Self, at global: Double) -> Double? {
        let c = proposed.clock
        if clock.kind == "static" { return contains(global) ? global : (start + end) / 2 }
        guard let r = clock.rate, let z = clock.origin, let b = clock.offset,
              let nextRate = c.rate, let nextOrigin = c.origin, let nextOffset = c.offset,
              c.period == clock.period, clock.parentRate != 0 else {
            return contains(global) && c == clock ? global : nil
        }
        if c == clock {
            if contains(global) { return global }
            // A plain trim leaves the continuous clock unchanged. An
            // exposed instant, even start.nextDown, has no old picture.
            // Inverting and rounding it to the edge can cross a real stop.
            if r != 0 && clock.parentFPS == nil { return nil }
        }
        let phase = (c.parentTime(global) - nextOrigin) * nextRate + nextOffset
        if r == 0 { return phase == b ? (start + end) / 2 : nil }
        var parent = (phase - b) / r + z
        if let fps = clock.parentFPS {
            let frame = (parent * fps).rounded()
            guard abs(parent * fps - frame) <= 16 * max(1, abs(frame)) * Double.ulpOfOne else { return nil }
            parent = (frame + 0.5) / fps
        }
        let t = (parent - clock.parentOffset) / clock.parentRate
        guard t.isFinite else { return nil }
        if clock.parentFPS == nil {
            // Division during inversion can put the reference just across
            // an authored discontinuity. Prefer a nearby representable
            // instant only if the forward clock yields the *exact* phase.
            let actual = (clock.parentTime(t) - z) * r + b
            if actual != phase {
                let increasing = clock.parentRate.sign == r.sign
                let forward = (phase > actual) == increasing
                var candidate = t
                for _ in 0..<4 {
                    candidate = forward ? candidate.nextUp : candidate.nextDown
                    guard candidate.isFinite else { break }
                    let value = (clock.parentTime(candidate) - z) * r + b
                    if value == phase && contains(candidate) { return candidate }
                    if (value > phase) == (actual < phase) { break }
                }
            }
        }
        if contains(t) { return t }
        if t < start, start - t <= 4 * max(global.ulp, start.ulp) { return start }
        if t >= end, t - end <= 4 * max(global.ulp, end.ulp) { return end.nextDown }
        return nil
    }
}

/// Target ownership is attached to the point, not to the timestamp. Equal
/// points from another item remain eligible when a selection is dragged.
public struct TimelineAnchor: Sendable, Hashable {
    public let owner: String?
    public let time: MediaTick

    public init(owner: String? = nil, time: MediaTick) {
        self.owner = owner
        self.time = time
    }
}

public extension TimelineEngine {
    enum DragEdge: String, Sendable { case move, trimStart, trimEnd }

    struct DragResult: Sendable, Equatable {
        public let delta: MediaTick
        public let anchor: TimelineAnchor?
    }

    static func gaps(in intervals: [MediaTimeRange]) -> [MediaTimeRange] {
        var result = [MediaTimeRange]()
        var limit: MediaTick?
        for span in intervals.sorted(by: { $0.start < $1.start }) where span.duration > .zero {
            if let limit, span.start > limit {
                result.append(.init(start: limit, duration: span.start - limit))
            }
            limit = max(limit ?? span.end, span.end)
        }
        return result
    }

    func tolerance(pixels: Double, width: Double) -> MediaTick {
        guard width.isFinite, width > 0, pixels.isFinite, pixels > 0 else { return .zero }
        return .fromSeconds(pixels * duration / width)
    }

    func snap(_ tick: MediaTick, pixelRadius: Double, width: Double, anchors: [TimelineAnchor],
              excluding: Set<String> = []) -> MediaTick {
        let point = tick.clamped(to: .zero ... .fromSeconds(duration))
        return resolve(edges: [.zero], delta: point, limits: .zero ... .fromSeconds(duration),
                       tolerance: tolerance(pixels: pixelRadius, width: width), anchors: anchors, excluding: excluding).delta
    }

    // Intersect legal deltas before snapping. A block moves as a unit. Trims
    // preserve any positive subframe interval down to one editable tick.
    func drag(_ edge: DragEdge, intervals: [String: MediaTimeRange], delta: MediaTick,
              tolerance: MediaTick = .zero, anchors: [TimelineAnchor] = []) -> DragResult? {
        guard !intervals.isEmpty else { return nil }
        let end = MediaTick.fromSeconds(duration)
        var lower = -end, upper = end
        var points = [MediaTick]()
        for interval in intervals.values {
            guard interval.duration > .zero, interval.start >= .zero, interval.start < end else { return nil }
            lower = max(lower, edge == .trimEnd ? MediaTick(1) - interval.duration : -interval.start)
            // A full-length object must be movable without truncating its
            // source. Keep a hidden tail beyond the end of the composition.
            switch edge {
            case .move:
                upper = min(upper, interval.end >= end ? end - interval.start - MediaTick(1) : end - interval.end)
            case .trimStart:
                upper = min(upper, min(interval.duration, end - interval.start) - MediaTick(1))
            case .trimEnd:
                upper = min(upper, max(.zero, end - interval.end))
            }
            if edge != .trimEnd { points.append(interval.start) }
            if edge != .trimStart { points.append(interval.end) }
        }
        guard lower <= upper else { return nil }
        return resolve(edges: points.sorted(), delta: delta.clamped(to: lower...upper), limits: lower...upper,
                       tolerance: tolerance, anchors: anchors, excluding: Set(intervals.keys))
    }

    func resolve(edges: [MediaTick], delta: MediaTick, limits: ClosedRange<MediaTick>, tolerance: MediaTick,
                 anchors: [TimelineAnchor], excluding: Set<String>) -> DragResult {
        var best = DragResult(delta: delta, anchor: nil)
        guard tolerance > .zero else { return best }
        var targets = anchors.filter { $0.owner.map { !excluding.contains($0) } ?? true }
        for cue in cues {
            targets.append(.init(time: .fromSeconds(cue.start)))
            targets.append(.init(time: .fromSeconds(cue.end)))
        }
        for marker in markers {
            targets.append(.init(time: .fromSeconds(marker.time)))
            if let end = marker.endTime { targets.append(.init(time: .fromSeconds(end))) }
        }
        let stop = MediaTick.fromSeconds(duration)
        var distance = Int64.max
        func consider(_ anchor: TimelineAnchor, _ edge: MediaTick) {
            guard anchor.time >= .zero, anchor.time <= stop else { return }
            let next = anchor.time - edge
            guard limits.contains(next) else { return }
            let d = (next - delta).rawValue.magnitude
            guard d <= tolerance.rawValue && d < distance else { return }
            distance = Int64(d)
            best = DragResult(delta: next, anchor: anchor)
        }
        // A stable tie prefers explicit targets, then the earlier moving
        // edge. Only the two edges bracketing each target can be nearest.
        for target in targets {
            var lo = 0, hi = edges.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if edges[mid] + delta < target.time { lo = mid + 1 } else { hi = mid }
            }
            if lo > 0 { consider(target, edges[lo - 1]) }
            if lo < edges.count { consider(target, edges[lo]) }
        }
        for edge in edges { consider(.init(time: fps.snapNearest(edge + delta)), edge) }
        return best
    }
}

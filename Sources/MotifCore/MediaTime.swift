// Media clock and timecode reference: EffectCraft 92b60146 (MIT OR Apache-2.0), crates/time.
public struct MediaTick: Sendable, Codable, Equatable, Hashable, Comparable {
    public static let ticksPerSecond: Int64 = 254_016_000_000
    public static let zero = Self(0)
    public static let max = Self(Int64.max / 4)
    public static let min = Self(Int64.min / 4)

    public var rawValue: Int64

    public init(_ rawValue: Int64) {
        self.rawValue = rawValue
    }

    public init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer()
        if let text = try? value.decode(String.self), let exact = Int64(text) { rawValue = exact }
        else { rawValue = try value.decode(Int64.self) }
    }

    public func encode(to encoder: any Encoder) throws {
        var value = encoder.singleValueContainer()
        if rawValue.magnitude <= 9_007_199_254_740_991 { try value.encode(rawValue) }
        else { try value.encode(String(rawValue)) }
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public static func fromSeconds(_ seconds: Double) -> Self {
        let ticks = (seconds * Double(ticksPerSecond)).rounded()
        if ticks.isNaN { return .zero }
        if ticks >= Double(max.rawValue) { return .max }
        if ticks <= Double(min.rawValue) { return .min }
        return Self(Int64(ticks))
    }

    public var seconds: Double { Double(rawValue) / Double(Self.ticksPerSecond) }

    public static func fromUnits(_ units: Int64, perSecond: Int64) -> Self {
        Self(Int64(clamping: Int128(units) * Int128(ticksPerSecond) / nonzero(perSecond)))
    }

    public func toUnitsFloor(perSecond: Int64) -> Int64 {
        Int64(clamping: floorQuotient(Int128(rawValue) * Int128(perSecond), Int128(Self.ticksPerSecond)))
    }

    public static func fromRational(pts: Int64, num: Int64, den: Int64) -> Self {
        scaledToTicks(Int128(pts) * Int128(num), denominator: nonzero(den))
    }

    public func toRationalFloor(num: Int64, den: Int64) -> Int64 {
        Int64(clamping: floorQuotient(Int128(rawValue) * Int128(den), nonzero(num) * Int128(Self.ticksPerSecond)))
    }

    public func mulRatio(num: Int64, den: Int64) -> Self {
        Self(Int64(clamping: floorQuotient(Int128(rawValue) * Int128(num), nonzero(den))))
    }

    public func clamped(to range: ClosedRange<Self>) -> Self {
        Swift.min(range.upperBound, Swift.max(range.lowerBound, self))
    }

    public static func + (lhs: Self, rhs: Self) -> Self {
        Self(Int64(clamping: Int128(lhs.rawValue) + Int128(rhs.rawValue)))
    }

    public static func - (lhs: Self, rhs: Self) -> Self {
        Self(Int64(clamping: Int128(lhs.rawValue) - Int128(rhs.rawValue)))
    }

    public static prefix func - (tick: Self) -> Self {
        Self(Int64(clamping: -Int128(tick.rawValue)))
    }

    fileprivate static func scaledToTicks(_ numerator: Int128, denominator: Int128, roundUp: Bool = false) -> Self {
        let (product, overflow) = numerator.multipliedReportingOverflow(by: Int128(ticksPerSecond))
        // An Int128 overflow still exceeds Int64 after division by any Int64 denominator.
        if overflow {
            return Self((numerator < 0) == (denominator < 0) ? Int64.max : Int64.min)
        }
        let ticks = floorQuotient(product, denominator)
        let correction: Int128 = roundUp && product % denominator != 0 ? 1 : 0
        return Self(Int64(clamping: ticks + correction))
    }
}

private func nonzero(_ denominator: Int64) -> Int128 {
    denominator == 0 ? 1 : Int128(denominator)
}

private func floorQuotient(_ numerator: Int128, _ denominator: Int128) -> Int128 {
    let quotient = numerator / denominator
    if numerator % denominator != 0 && (numerator < 0) != (denominator < 0) {
        return quotient - 1
    }
    return quotient
}

public struct MediaTimeRange: Sendable, Codable, Equatable, Hashable {
    public var start: MediaTick
    public var duration: MediaTick

    public init(start: MediaTick, duration: MediaTick) {
        self.start = start
        self.duration = duration
    }

    public var end: MediaTick { start + duration }

    public func contains(_ tick: MediaTick) -> Bool {
        tick >= start && tick < end
    }

    public func clamped(_ tick: MediaTick) -> MediaTick {
        let end = end
        guard end > start else { return start }
        return tick.clamped(to: start...(end - MediaTick(1)))
    }
}

public extension RationalFPS {
    var frameDurationTick: MediaTick {
        guard num > 0, den > 0 else { return .zero }
        return MediaTick.scaledToTicks(Int128(den), denominator: Int128(num))
    }

    func frameIndex(at tick: MediaTick) -> Int64 {
        guard num > 0, den > 0 else { return 0 }
        let numerator = Int128(tick.rawValue) * Int128(num)
        let denominator = Int128(MediaTick.ticksPerSecond) * Int128(den)
        return Int64(clamping: floorQuotient(numerator, denominator))
    }

    func tick(ofFrame frame: Int64) -> MediaTick {
        guard num > 0, den > 0 else { return .zero }
        // A floored fractional boundary would still belong to the previous frame.
        return MediaTick.scaledToTicks(Int128(frame) * Int128(den), denominator: Int128(num), roundUp: true)
    }

    func snap(_ tick: MediaTick) -> MediaTick {
        guard num > 0, den > 0 else { return tick }
        return self.tick(ofFrame: frameIndex(at: tick))
    }

    func snapNearest(_ tick: MediaTick) -> MediaTick {
        guard num > 0, den > 0 else { return tick }
        let frame = frameIndex(at: tick)
        let previous = self.tick(ofFrame: frame)
        let next = self.tick(ofFrame: Int64(clamping: Int128(frame) + 1))
        let position = Int128(tick.rawValue)
        return abs(position - Int128(previous.rawValue)) <= abs(Int128(next.rawValue) - position) ? previous : next
    }

    var timecodeBase: Int64 {
        guard num > 0, den > 0 else { return 1 }
        return Int64((Int128(num) + Int128(den) - 1) / Int128(den))
    }

    var isNTSC: Bool {
        num > 0 && den > 0 && (Int128(num) * 1_001) % (Int128(den) * 1_000) == 0
    }

    var supportsDropFrame: Bool {
        isNTSC && [30, 60, 120].contains(timecodeBase)
    }

    func formatTimecode(at tick: MediaTick, dropFrame: Bool = false) -> String {
        let frame = frameIndex(at: tick)
        let base = Int128(timecodeBase)
        let dropFrame = dropFrame && supportsDropFrame
        var labels = abs(Int128(frame))
        if dropFrame {
            let dropped = base / 15
            let perMinute = base * 60 - dropped
            let perTenMinutes = perMinute * 10 + dropped
            let remaining = labels % perTenMinutes
            labels += dropped * (9 * (labels / perTenMinutes) + Swift.max(0, (remaining - dropped) / perMinute))
        }
        let seconds = labels / base
        func padded(_ number: Int128, width: Int = 2) -> String {
            let digits = String(number)
            return String(repeating: "0", count: Swift.max(0, width - digits.count)) + digits
        }
        let fields = [padded(seconds / 3_600), padded(seconds / 60 % 60), padded(seconds % 60),
                      padded(labels % base, width: base >= 100 ? 3 : 2)]
        return (frame < 0 ? "-" : "") + fields.joined(separator: dropFrame ? ";" : ":")
    }
}

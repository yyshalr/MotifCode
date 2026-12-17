import AVFoundation
import Foundation

public struct TimelineEngine: Sendable {
    public let cues: [AuthorCue]
    public let markers: [TimelineMarker]
    public let fps: RationalFPS
    public let duration: Double

    public init(cues: [AuthorCue] = [], markers: [TimelineMarker] = [], fps: RationalFPS, duration: Double) {
        self.cues = cues
        self.markers = markers
        self.fps = fps
        self.duration = duration.isFinite ? max(0, duration) : 0
    }

    public func cues(at time: Double) -> [AuthorCue] {
        cues.filter { $0.start <= time && time < $0.end }
    }

    public func frameIndex(at time: Double) -> Int {
        guard time.isFinite, fps.num > 0, fps.den > 0 else { return 0 }
        let index = Int(clamping: fps.frameIndex(at: .fromSeconds(time)))
        // Preserve author seconds on opposite sides of the same rounded tick.
        if index > .min && self.time(atFrame: index) > time { return index - 1 }
        return index < .max && self.time(atFrame: index + 1) <= time ? index + 1 : index
    }

    public func time(atFrame index: Int) -> Double {
        fps.frameTime(index: index)
    }

    public func clampRange(inTime: Double, outTime: Double) -> ClosedRange<Double> {
        let start = clamped(inTime)
        return start...max(start, clamped(outTime))
    }

    public func snap(time: Double, tolerance: Double) -> Double {
        let time = clamped(time)
        var nearest = time
        var bestDistance = Double.infinity
        let targets = cues.flatMap { [$0.start, $0.end] }
            + markers.flatMap { [$0.time, $0.endTime].compactMap { $0 } }
            + [fps.snapNearest(.fromSeconds(time)).seconds]
        for target in targets where target >= 0 && target <= duration {
            let distance = abs(target - time)
            if distance <= tolerance && distance < bestDistance {
                nearest = target
                bestDistance = distance
            }
        }
        return nearest
    }

    public func snap(tick: MediaTick, toleranceTicks: MediaTick, keyframeTicks: [MediaTick] = []) -> MediaTick {
        let range = MediaTick.zero...MediaTick.fromSeconds(duration)
        return resolve(edges: [.zero], delta: tick.clamped(to: range), limits: range, tolerance: toleranceTicks,
                       anchors: keyframeTicks.map { TimelineAnchor(time: $0) }, excluding: []).delta
    }

    /// Maps a viewport fraction to a timeline tick. Scroll offset is in viewport points.
    public func tick(atNormalizedX x: Double, zoom: Double, scrollOffset: Double, viewportWidth: Double) -> MediaTick {
        let width = viewportWidth * zoom
        guard width.isFinite, viewportWidth > 0, zoom > 0, width > 0,
              x.isFinite, scrollOffset.isFinite else { return .zero }
        let end = MediaTick.fromSeconds(duration)
        let fraction = (x * viewportWidth + scrollOffset) / width
        if fraction >= 1 { return end }
        let ticks = (max(0, fraction) * Double(end.rawValue)).rounded()
        return MediaTick(min(end.rawValue, Int64(ticks)))
    }

    /// Returns the horizontal position in viewport points, which may be offscreen.
    public func xPosition(for tick: MediaTick, zoom: Double, scrollOffset: Double, viewportWidth: Double) -> Double {
        let width = viewportWidth * zoom
        let end = MediaTick.fromSeconds(duration)
        guard width.isFinite, viewportWidth > 0, zoom > 0, width > 0,
              end > .zero, scrollOffset.isFinite else { return 0 }
        let position = tick.clamped(to: .zero...end)
        return (Double(position.rawValue) / Double(end.rawValue)) * width - scrollOffset
    }

    private func clamped(_ time: Double) -> Double {
        time.isNaN ? 0 : min(duration, max(0, time))
    }
}

public struct CurveSample: Sendable, Codable, Equatable {
    public let time: Double
    public let value: Double
    public let velocity: Double?
}

public enum CurveEngine {
    public static func evaluate(bezier: CubicBezier, x: Double) -> Double {
        let x = min(1, max(0, x))
        if bezier.p1x == bezier.p1y && bezier.p2x == bezier.p2y { return x }
        return position(parameter(bezier, x), bezier.p1y, bezier.p2y)
    }

    public static func velocity(bezier: CubicBezier, x: Double, duration: Double, deltaValue: Double) -> Double? {
        guard duration.isFinite, duration > 0, x.isFinite, deltaValue.isFinite else { return nil }
        if deltaValue == 0 { return 0 }
        let t = parameter(bezier, min(1, max(0, x)))
        let x1 = bezier.p1x, x2 = bezier.p2x, y1 = bezier.p1y, y2 = bezier.p2y
        var dx = derivative(t, x1, x2), dy = derivative(t, y1, y2)
        if abs(dx) < 1e-12 && abs(dy) < 1e-12 {
            dx = secondDerivative(t, x1, x2)
            dy = secondDerivative(t, y1, y2)
            if abs(dx) < 1e-12 && abs(dy) < 1e-12 {
                dx = 6 * (1 - 3 * x2 + 3 * x1)
                dy = 6 * (1 - 3 * y2 + 3 * y1)
            }
        }
        guard abs(dx) >= 1e-12 else { return nil }
        let result = dy / dx * deltaValue / duration
        return result.isFinite ? result : nil
    }

    public static func sample(track: CurveTrack, count: Int = 61) -> [CurveSample] {
        let keys = track.keyframes.sorted { $0.time < $1.time }
        guard count > 0, let first = keys.first, let last = keys.last,
              keys.allSatisfy({ $0.time.isFinite && $0.value.isFinite }) else { return [] }
        guard keys.count > 1 else { return [CurveSample(time: first.time, value: first.value, velocity: nil)] }
        guard zip(keys, keys.dropFirst()).allSatisfy({ $0.time < $1.time }) else { return [] }

        var segment = 0
        return (0..<count).map { index in
            let time = index == count - 1 && count > 1
                ? last.time
                : first.time + (last.time - first.time) * Double(index) / Double(max(1, count - 1))
            while segment + 2 < keys.count && time >= keys[segment + 1].time { segment += 1 }
            let start = keys[segment], end = keys[segment + 1]
            let duration = end.time - start.time
            let delta = end.value - start.value
            let x = (time - start.time) / duration
            return CurveSample(
                time: time,
                value: start.value + evaluate(bezier: start.easing, x: x) * delta,
                velocity: velocity(bezier: start.easing, x: x, duration: duration, deltaValue: delta)
            )
        }
    }

    private static func parameter(_ bezier: CubicBezier, _ x: Double) -> Double {
        guard x > 0, x < 1 else { return x }
        let a = bezier.p1x, b = bezier.p2x
        var t = x
        for _ in 0..<8 {
            let error = position(t, a, b) - x
            if error == 0 { return t }
            let slope = derivative(t, a, b)
            guard abs(slope) > 1e-10 else { break }
            let step = error / slope
            if abs(step) < 1e-13 { return t }
            t -= step
            guard t > 0, t < 1 else { break }
        }

        var low = 0.0, high = 1.0
        for _ in 0..<52 {
            t = (low + high) / 2
            let at = position(t, a, b)
            if at == x { break }
            if at < x { low = t } else { high = t }
        }
        return t
    }

    private static func position(_ t: Double, _ a: Double, _ b: Double) -> Double {
        let s = 1 - t
        return 3 * s * s * t * a + 3 * s * t * t * b + t * t * t
    }

    private static func derivative(_ t: Double, _ a: Double, _ b: Double) -> Double {
        let s = 1 - t
        return 3 * s * s * a + 6 * s * t * (b - a) + 3 * t * t * (1 - b)
    }

    private static func secondDerivative(_ t: Double, _ a: Double, _ b: Double) -> Double {
        6 * ((1 - t) * (b - 2 * a) + t * (1 - 2 * b + a))
    }
}

public struct AudioWaveform: Sendable, Codable, Equatable {
    public let peaks: [Float]
    public let duration: Double
}

public enum AudioWaveformLoader {
    public enum WaveformError: Error, Sendable, Codable, Equatable {
        case invalidBinCount
        case unsupportedPCMFormat
    }

    public static func load(url: URL, bins: Int) throws -> AudioWaveform {
        guard bins > 0 else { throw WaveformError.invalidBinCount }
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = file.processingFormat
        let frameCount = file.length
        guard format.sampleRate > 0, format.channelCount > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_384),
              let channels = buffer.floatChannelData else { throw WaveformError.unsupportedPCMFormat }

        var peaks = [Float](repeating: 0, count: bins)
        var frame: AVAudioFramePosition = 0
        while frame < frameCount {
            try file.read(into: buffer, frameCount: AVAudioFrameCount(min(frameCount - frame, Int64(buffer.frameCapacity))))
            if buffer.frameLength == 0 { break }
            for index in 0..<Int(buffer.frameLength) {
                // Split at integral sample boundaries without rounding through Double timestamps.
                let product = (frame + Int64(index)).multipliedFullWidth(by: Int64(bins))
                let quotient = frameCount.dividingFullWidth(product).quotient
                let bin = Int(quotient)
                for channel in 0..<Int(format.channelCount) {
                    let sample = abs(channels[channel][index])
                    if sample.isFinite { peaks[bin] = max(peaks[bin], sample) }
                }
            }
            frame += AVAudioFramePosition(buffer.frameLength)
        }
        if let maximum = peaks.max(), maximum > 0 {
            for index in peaks.indices { peaks[index] /= maximum }
        }
        return AudioWaveform(peaks: peaks, duration: Double(frameCount) / format.sampleRate)
    }

    /// Computes a visually truthful RMS + peak loudness envelope for timeline rendering so
    /// mastered/loud tracks (e.g. pop/anime FLAC/MP3) retain real intro/verse/chorus dynamics
    /// instead of saturating every bin near 1.0.
    public static func loadDisplayEnvelope(url: URL, bins: Int) throws -> AudioWaveform {
        guard bins > 0 else { throw WaveformError.invalidBinCount }
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = file.processingFormat
        let frameCount = file.length
        guard format.sampleRate > 0, format.channelCount > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_384),
              let channels = buffer.floatChannelData else { throw WaveformError.unsupportedPCMFormat }

        var peaks = [Float](repeating: 0, count: bins)
        var sumSq = [Double](repeating: 0, count: bins)
        var counts = [Int](repeating: 0, count: bins)
        var frame: AVAudioFramePosition = 0
        let chCount = Int(format.channelCount)
        while frame < frameCount {
            try file.read(into: buffer, frameCount: AVAudioFrameCount(min(frameCount - frame, Int64(buffer.frameCapacity))))
            if buffer.frameLength == 0 { break }
            for index in 0..<Int(buffer.frameLength) {
                let product = (frame + Int64(index)).multipliedFullWidth(by: Int64(bins))
                let bin = min(bins - 1, max(0, Int(frameCount.dividingFullWidth(product).quotient)))
                var maxAbs: Float = 0
                var sq: Double = 0
                for channel in 0..<chCount {
                    let s = channels[channel][index]
                    if s.isFinite {
                        let a = abs(s)
                        if a > maxAbs { maxAbs = a }
                        sq += Double(s) * Double(s)
                    }
                }
                if maxAbs > peaks[bin] { peaks[bin] = maxAbs }
                sumSq[bin] += sq / Double(chCount)
                counts[bin] += 1
            }
            frame += AVAudioFramePosition(buffer.frameLength)
        }

        var raw = [Double](repeating: 0, count: bins)
        for i in 0..<bins {
            let rms = counts[i] > 0 ? sqrt(sumSq[i] / Double(counts[i])) : 0
            raw[i] = 0.82 * rms + 0.18 * Double(peaks[i])
        }
        let maxVal = raw.max() ?? 0
        guard maxVal > 1e-6 else {
            return AudioWaveform(peaks: [Float](repeating: 0, count: bins), duration: Double(frameCount) / format.sampleRate)
        }
        let nonZero = raw.filter { $0 > 1e-4 }.sorted()
        let floorVal = nonZero.count > 16 ? nonZero[nonZero.count / 12] * 0.55 : 0.0
        let span = max(1e-5, maxVal - floorVal)
        let shaped: [Float] = raw.map { val in
            if val <= 1e-4 { return 0 }
            let norm = max(0, min(1, (val - floorVal) / span))
            return Float(pow(norm, 1.35))
        }
        return AudioWaveform(peaks: shaped, duration: Double(frameCount) / format.sampleRate)
    }
}

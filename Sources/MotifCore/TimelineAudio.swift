import AVFoundation
import Foundation

/// A projection of a consumed media URL and its source clock. Recreated by
/// the compiler for the exact revision used by playback and export.
public struct MediaPlacement: Codable, Equatable, Sendable {
    public let file, kind: String
    public let start, end, offset, rate, volume: Double

    public init(file: String, kind: String, start: Double, end: Double, offset: Double, rate: Double, volume: Double) {
        self.file = file
        self.kind = kind
        self.start = start
        self.end = end
        self.offset = offset
        self.rate = rate
        self.volume = volume
    }

    public func sourceTime(at time: Double) -> Double? {
        guard start <= time, time < end else { return nil }
        return offset + (time - start) * rate
    }
}

public enum TimelineAudio {
    // Write a stereo PCM stem for the requested interval. Bound memory by
    // block size, even for long assets. Do not route samples to an output node.
    @concurrent public static func mix(_ clips: [MediaPlacement], in root: URL, start: Double, end: Double,
                                       output: URL) async throws -> Bool {
        let sampleRate = 48_000.0
        let frames = ((end - start) * sampleRate).rounded(.up)
        guard frames > 0 && frames < Double(Int.max) else { throw CocoaError(.fileReadCorruptFile) }
        let block = 4096
        var inputs: [(MediaPlacement, AVAudioFile, AVAudioPCMBuffer)] = []
        for clip in clips where clip.volume > 0 && clip.rate != 0 && clip.start < end && clip.end > start {
            try Task.checkCancellation()
            guard !clip.file.hasPrefix("/"), !clip.file.contains("\\"),
                  clip.file.split(separator: "/").allSatisfy({ !$0.hasPrefix(".") }),
                  [clip.start,clip.end,clip.offset,clip.rate,clip.volume].allSatisfy(\.isFinite) else {
                throw CocoaError(.fileReadInvalidFileName)
            }
            let url = root.appendingPathComponent(clip.file)
            if clip.kind == "video", try await AVURLAsset(url: url).loadTracks(withMediaType: .audio).isEmpty { continue }
            let input = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
            let rate = input.processingFormat.sampleRate
            let size = (Double(block) * abs(clip.rate) * rate / sampleRate).rounded(.up) + 3
            guard rate.isFinite && rate > 0 && size < 4_000_000, (1...2).contains(input.processingFormat.channelCount),
                  let buffer = AVAudioPCMBuffer(pcmFormat: input.processingFormat, frameCapacity: AVAudioFrameCount(size)) else {
                throw CocoaError(.fileReadUnsupportedScheme)
            }
            inputs.append((clip,input,buffer))
        }
        guard !inputs.isEmpty else { return false }
        let outputFile = try AVAudioFile(forWriting: output, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 24, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false
        ], commonFormat: .pcmFormatFloat32, interleaved: false)
        guard let mix = AVAudioPCMBuffer(pcmFormat: outputFile.processingFormat, frameCapacity: AVAudioFrameCount(block)),
              let channels = mix.floatChannelData else { throw CocoaError(.fileWriteUnknown) }

        for first in stride(from: 0, to: Int(frames), by: block) {
            try Task.checkCancellation()
            let length = min(block, Int(frames) - first)
            let t = start + Double(first) / sampleRate
            mix.frameLength = AVAudioFrameCount(length)
            for c in 0...1 { channels[c].update(repeating: 0, count: length) }
            for (clip, file, buffer) in inputs where t < clip.end && t + Double(length) / sampleRate > clip.start {
                let rate = file.processingFormat.sampleRate
                let base = (clip.offset + (t - clip.start) * clip.rate) * rate
                let step = clip.rate * rate / sampleRate
                let last = base + Double(length - 1) * step
                let lower = floor(max(0, min(base,last)))
                let upper = min(Double(file.length), floor(max(base,last)) + 2)
                guard upper > lower, upper - lower <= Double(buffer.frameCapacity) else { continue }
                if file.framePosition != Int64(lower) { file.framePosition = Int64(lower) }
                try file.read(into: buffer, frameCount: AVAudioFrameCount(upper - lower))
                guard let source = buffer.floatChannelData else { throw CocoaError(.fileReadCorruptFile) }
                for i in 0..<length {
                    let time = start + Double(first + i) / sampleRate
                    guard clip.start <= time && time < clip.end else { continue }
                    let frame = base + Double(i) * step - lower
                    guard frame >= 0 && frame < Double(buffer.frameLength) else { continue }
                    let n = Int(frame), next = min(n + 1, Int(buffer.frameLength) - 1)
                    let blend = Float(frame - Double(n))
                    for c in 0...1 {
                        let samples = source[min(c,Int(file.processingFormat.channelCount) - 1)]
                        let value = samples[n] + blend * (samples[next] - samples[n])
                        channels[c][i] += value * Float(clip.volume)
                    }
                }
            }
            try outputFile.write(from: mix)
        }
        return true
    }
}

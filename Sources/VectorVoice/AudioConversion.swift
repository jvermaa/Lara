import AVFoundation
import Foundation
import VectorCore

/// Everything the recogniser consumes is 16 kHz mono Float32. These helpers get audio there.
public enum AudioConversion {
    public static let targetSampleRate: Double = 16_000

    public static var targetFormat: AVAudioFormat {
        AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: targetSampleRate, channels: 1, interleaved: false)!
    }

    /// Read any file Core Audio understands (aiff, wav, caf, m4a) as 16 kHz mono samples.
    public static func readFile(_ url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(file.length)) else {
            throw VectorError.other("cannot allocate buffer for \(url.lastPathComponent)")
        }
        try file.read(into: buffer)
        let resampler = try StreamingResampler(inputFormat: format)
        var out = try resampler.append(buffer)
        out += try resampler.finish()
        return out
    }

    /// Resample mono samples from any rate to 16 kHz.
    public static func resample(_ samples: [Float], from sampleRate: Double) throws -> [Float] {
        if sampleRate == targetSampleRate { return samples }
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1,
                                         interleaved: false),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(max(samples.count, 1)))
        else { throw VectorError.other("bad sample rate \(sampleRate)") }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { src in
            buffer.floatChannelData![0].update(from: src.baseAddress!, count: samples.count)
        }
        let resampler = try StreamingResampler(inputFormat: format)
        var out = try resampler.append(buffer)
        out += try resampler.finish()
        return out
    }
}

/// Converts a stream of buffers in any PCM format (e.g. the mic's 48 kHz stereo) to 16 kHz mono,
/// one buffer at a time. Used inside the AVAudioEngine tap, so it keeps converter state between calls.
public final class StreamingResampler {
    public let inputFormat: AVAudioFormat
    private let converter: AVAudioConverter
    private let outFormat = AudioConversion.targetFormat

    public init(inputFormat: AVAudioFormat) throws {
        self.inputFormat = inputFormat
        guard let c = AVAudioConverter(from: inputFormat, to: AudioConversion.targetFormat) else {
            throw VectorError.other("no converter from \(inputFormat)")
        }
        c.downmix = true                      // average channels instead of taking channel 0
        c.sampleRateConverterQuality = AVAudioQuality.high.rawValue
        converter = c
    }

    /// Convert one input buffer; returns the 16 kHz mono samples produced so far.
    public func append(_ buffer: AVAudioPCMBuffer) throws -> [Float] {
        try run(input: buffer, endOfStream: false)
    }

    /// Flush the converter's tail (call once at the end of a recording).
    public func finish() throws -> [Float] {
        let out = try run(input: nil, endOfStream: true)
        converter.reset()
        return out
    }

    private func run(input: AVAudioPCMBuffer?, endOfStream: Bool) throws -> [Float] {
        let ratio = outFormat.sampleRate / inputFormat.sampleRate
        let inFrames = Double(input?.frameLength ?? 0)
        let capacity = AVAudioFrameCount(inFrames * ratio + 1024)
        var result: [Float] = []
        var fed = false
        while true {
            guard let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: capacity) else { break }
            var err: NSError?
            let status = converter.convert(to: out, error: &err) { _, inStatus in
                if !fed, let input {
                    fed = true
                    inStatus.pointee = .haveData
                    return input
                }
                inStatus.pointee = endOfStream ? .endOfStream : .noDataNow
                return nil
            }
            if let err { throw err }
            if out.frameLength > 0, let ch = out.floatChannelData {
                result.append(contentsOf: UnsafeBufferPointer(start: ch[0], count: Int(out.frameLength)))
            }
            // Keep pulling only while the converter is filling whole output buffers.
            if status != .haveData || out.frameLength < capacity { break }
        }
        return result
    }
}

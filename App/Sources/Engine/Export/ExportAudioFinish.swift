import AVFoundation
import EditorCore
import Foundation

/// What an export does to its finished sound: a gain (to reach a loudness target) and the true-peak limiter.
struct AudioFinish {
    /// dB.
    var gain: Double
    /// dBTP.
    var ceiling: Double = LoudnessTarget.truePeakCeiling
}

/// Puts the export's sound through `AudioFinish` between the reader and the writer. The limiter hands its sound
/// back `latency` frames late; the first `latency` frames out are dropped and the end is flushed, so the file's
/// sound stays exactly where it was. Works on interleaved linear PCM: 32-bit float, or 16-, 24- or 32-bit
/// integers (the WAV and ProRes exports read 24-bit); the sample buffers going out have the reader's format.
/// One export's sound, in order, from one queue.
final class ExportAudioFinisher {
    private enum Failure: Error { case unreadable, incomplete }

    let finish: AudioFinish
    private var limiter: TruePeakLimiter?
    private var format: CMAudioFormatDescription?
    private var asbd = AudioStreamBasicDescription()
    private var start: CMTime?
    private var received: Int64 = 0
    private var emitted: Int64 = 0
    private var toDrop = 0
    private var flushed = false
    private var samples: [Float] = []
    private var bytes: [UInt8] = []

    init(_ finish: AudioFinish) { self.finish = finish }

    /// The next sample buffer for the writer: from `output` while the reader reads, then the limiter's last
    /// frames once. nil at the end (or when reading stopped).
    func next(from output: AVAssetReaderOutput, reader: AVAssetReader) throws -> CMSampleBuffer? {
        guard !flushed else { return nil }
        if reader.status == .reading {
            while let buffer = output.copyNextSampleBuffer() {
                if let out = try process(buffer) { return out }
            }
        }
        // This output is done (the reader as a whole may still be reading the picture).
        guard reader.status != .failed, reader.status != .cancelled else { return nil }
        flushed = true
        let tail = try flush()
        guard received == emitted else { throw Failure.incomplete }
        return tail
    }

    private func process(_ buffer: CMSampleBuffer) throws -> CMSampleBuffer? {
        let frames = CMSampleBufferGetNumSamples(buffer)
        if frames == 0 { return nil }
        guard let description = CMSampleBufferGetFormatDescription(buffer),
              let stream = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
              stream.mFormatID == kAudioFormatLinearPCM, (1...8).contains(stream.mChannelsPerFrame),
              stream.mSampleRate > 0, CMTimeScale(exactly: stream.mSampleRate) != nil,
              stream.mFormatFlags & (kAudioFormatFlagIsNonInterleaved | kAudioFormatFlagIsBigEndian) == 0,
              [16, 24, 32].contains(stream.mBitsPerChannel),
              stream.mBytesPerFrame == stream.mChannelsPerFrame * (stream.mBitsPerChannel / 8)
        else { throw Failure.unreadable }
        if limiter == nil {
            asbd = stream
            format = description
            let pts = CMSampleBufferGetPresentationTimeStamp(buffer)
            start = pts.isNumeric ? pts : .zero
            let l = TruePeakLimiter(sampleRate: stream.mSampleRate, channels: Int(stream.mChannelsPerFrame),
                                    ceiling: finish.ceiling)
            limiter = l
            toDrop = l.latency
        }
        // Never mix dry samples with delayed ones or reinterpret a new format
        // using the first buffer's frame size.
        guard let limiter, stream.mSampleRate == asbd.mSampleRate, stream.mFormatFlags == asbd.mFormatFlags,
              stream.mChannelsPerFrame == asbd.mChannelsPerFrame, stream.mBitsPerChannel == asbd.mBitsPerChannel,
              readFloats(buffer, frames: frames) else { throw Failure.unreadable }
        let channels = Int(asbd.mChannelsPerFrame)
        received += Int64(frames)
        samples.withUnsafeMutableBufferPointer {
            limiter.process(interleaved: $0.baseAddress!, frames: frames, gain: Float(Mixer.gain(decibels: finish.gain)))
        }
        // The frames that come out first are the limiter's start, before any sound: left out.
        let drop = min(toDrop, frames)
        toDrop -= drop
        return try makeBuffer(from: drop * channels, frames: frames - drop)
    }

    private func flush() throws -> CMSampleBuffer? {
        guard let limiter else { return nil }
        let channels = Int(asbd.mChannelsPerFrame)
        samples = [Float](repeating: 0, count: limiter.latency * channels)
        samples.withUnsafeMutableBufferPointer { limiter.flush(into: $0.baseAddress!) }
        let drop = min(toDrop, limiter.latency)
        toDrop -= drop
        return try makeBuffer(from: drop * channels, frames: limiter.latency - drop)
    }

    // MARK: Samples in and out

    private var bytesPerSample: Int { Int(asbd.mBitsPerChannel) / 8 }
    private var isFloat: Bool { asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0 }

    private func readFloats(_ buffer: CMSampleBuffer, frames: Int) -> Bool {
        guard let block = CMSampleBufferGetDataBuffer(buffer) else { return false }
        let length = CMBlockBufferGetDataLength(block)
        let size = bytesPerSample
        guard frames > 0, frames <= Int.max / Int(asbd.mBytesPerFrame),
              length == frames * Int(asbd.mBytesPerFrame), !isFloat || size == 4 else { return false }
        if bytes.count != length { bytes = [UInt8](repeating: 0, count: length) }
        let status = bytes.withUnsafeMutableBytes {
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!)
        }
        guard status == kCMBlockBufferNoErr else { return false }
        let count = length / size
        if samples.count != count { samples = [Float](repeating: 0, count: count) }
        bytes.withUnsafeBytes { raw in
            for i in 0..<count {
                let o = i * size
                if isFloat {
                    samples[i] = raw.loadUnaligned(fromByteOffset: o, as: Float.self)
                } else if size == 2 {
                    samples[i] = Float(raw.loadUnaligned(fromByteOffset: o, as: Int16.self)) / 32_768
                } else if size == 3 {
                    // Little-endian, the sign in the top byte.
                    let v = Int32(raw[o]) | Int32(raw[o + 1]) << 8 | Int32(Int8(bitPattern: raw[o + 2])) << 16
                    samples[i] = Float(v) / 8_388_608
                } else {
                    samples[i] = Float(Double(raw.loadUnaligned(fromByteOffset: o, as: Int32.self)) / 2_147_483_648)
                }
            }
        }
        return true
    }

    /// A sample buffer in the reader's format from `samples[offset...]`, `frames` long, right after the last one.
    private func makeBuffer(from offset: Int, frames: Int) throws -> CMSampleBuffer? {
        guard frames > 0 else { return nil } // still filling the limiter's delay
        guard let format, let start else { throw Failure.incomplete }
        let channels = Int(asbd.mChannelsPerFrame), size = bytesPerSample
        let length = frames * channels * size
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: length,
                                                 blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
                                                 offsetToData: 0, dataLength: length,
                                                 flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block)
                == kCMBlockBufferNoErr, let block else { throw Failure.incomplete }
        var data: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: nil,
                                          dataPointerOut: &data) == kCMBlockBufferNoErr, let data else { throw Failure.incomplete }
        let raw = UnsafeMutableRawPointer(data)
        let float = isFloat
        for i in 0..<(frames * channels) {
            guard samples[offset + i].isFinite else { throw Failure.unreadable }
            let v = min(max(samples[offset + i], -1), 1)
            let o = i * size
            if float {
                raw.storeBytes(of: samples[offset + i], toByteOffset: o, as: Float.self)
            } else if size == 2 {
                raw.storeBytes(of: Int16(clamping: Int((v * 32_767).rounded())), toByteOffset: o, as: Int16.self)
            } else if size == 3 {
                let n = Int32(clamping: Int((v * 8_388_607).rounded()))
                raw.storeBytes(of: UInt8(truncatingIfNeeded: n), toByteOffset: o, as: UInt8.self)
                raw.storeBytes(of: UInt8(truncatingIfNeeded: n >> 8), toByteOffset: o + 1, as: UInt8.self)
                raw.storeBytes(of: UInt8(truncatingIfNeeded: n >> 16), toByteOffset: o + 2, as: UInt8.self)
            } else {
                raw.storeBytes(of: Int32(clamping: Int64((Double(v) * 2_147_483_647).rounded())), toByteOffset: o,
                               as: Int32.self)
            }
        }
        let rate = CMTimeScale(asbd.mSampleRate.rounded())
        let pts = CMTimeAdd(start, CMTime(value: emitted, timescale: rate))
        var sample: CMSampleBuffer?
        guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: kCFAllocatorDefault, dataBuffer: block,
                                                                   formatDescription: format, sampleCount: frames,
                                                                   presentationTimeStamp: pts, packetDescriptions: nil,
                                                                   sampleBufferOut: &sample) == noErr,
              let sample, CMSampleBufferGetNumSamples(sample) == frames else { throw Failure.incomplete }
        emitted += Int64(frames)
        return sample
    }
}

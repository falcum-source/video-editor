import AVFoundation
import XCTest
@testable import Editor

final class ExportAudioFinishTests: XCTestCase {
    private func stereo(_ url: URL, frames: AVAudioFrameCount) throws {
        try autoreleasepool {
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
            let file = try AVAudioFile(forWriting: url, settings: format.settings,
                                       commonFormat: .pcmFormatFloat32, interleaved: false)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
            buffer.frameLength = frames
            let channels = try XCTUnwrap(buffer.floatChannelData)
            for i in 0..<Int(frames) {
                channels[0][i] = 0.2
                channels[1][i] = -0.2
            }
            try file.write(from: buffer)
        }
    }

    func testLimiterKeepsShortAndMultiPacketAudioThroughItsLastFrame() async throws {
        for frames: AVAudioFrameCount in [97, 4817] {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
            defer { try? FileManager.default.removeItem(at: url) }
            try stereo(url, frames: frames)
            let asset = AVURLAsset(url: url)
            let tracks = try await asset.loadTracks(withMediaType: .audio)
            for pcm in [ExportFormats.pcmFloat, ExportFormats.pcm24] {
                let reader = try AVAssetReader(asset: asset)
                let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: pcm)
                guard reader.canAdd(output) else { return XCTFail("Could not read the generated stereo file") }
                reader.add(output)
                guard reader.startReading() else { return XCTFail(String(describing: reader.error)) }
                let finisher = ExportAudioFinisher(AudioFinish(gain: -6))
                var heard = 0
                while let buffer = try finisher.next(from: output, reader: reader) {
                    let at = CMSampleBufferGetPresentationTimeStamp(buffer)
                    XCTAssertEqual(CMTimeCompare(at, CMTime(value: Int64(heard), timescale: 48_000)), 0)
                    heard += CMSampleBufferGetNumSamples(buffer)
                    if pcm[AVLinearPCMIsFloatKey] as? Bool == true {
                        var samples: [Float] = []
                        XCTAssertTrue(SampleBufferPCM.floats(buffer, into: &samples))
                        XCTAssertEqual(try XCTUnwrap(samples.first), 0.1, accuracy: 0.005)
                        XCTAssertEqual(try XCTUnwrap(samples.last), -0.1, accuracy: 0.005)
                    }
                }
                XCTAssertEqual(reader.status, .completed)
                XCTAssertEqual(heard, Int(frames))
                XCTAssertNil(try finisher.next(from: output, reader: reader))
            }
        }
    }

    func testCompressedPacketCannotBypassRequestedGain() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        try SampleMedia.makeTone(at: url, seconds: 0.25)
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: try XCTUnwrap(tracks.first), outputSettings: nil)
        guard reader.canAdd(output) else { return XCTFail("Could not read compressed audio") }
        reader.add(output)
        guard reader.startReading() else { return XCTFail(String(describing: reader.error)) }
        defer { reader.cancelReading() }
        let finish = ExportAudioFinisher(AudioFinish(gain: -6))
        XCTAssertThrowsError(try finish.next(from: output, reader: reader))
    }
}

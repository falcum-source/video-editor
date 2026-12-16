import AVFoundation
import EditorCore
import XCTest
@testable import Editor

final class SplitStereoTests: XCTestCase {
    func testOnlyOneVerifiedStereoTrackCanSplit() {
        var item = MediaItem(name: "Interview", kind: .audio, fileName: "interview.mov",
                             duration: Time(seconds: 4), hasAudio: true)
        item.audioStreams = [MediaAudioStream(index: 0, trackID: 7, channels: 1),
                             MediaAudioStream(index: 1, trackID: 9, channels: 2)]
        XCTAssertEqual(SplitStereo.stream(item, streams: [1], trackIDs: [7, 9]), 1)
        XCTAssertNil(SplitStereo.stream(item, streams: [0], trackIDs: [7, 9]))
        XCTAssertNil(SplitStereo.stream(item, streams: [0, 1], trackIDs: [7, 9]))
        XCTAssertNil(SplitStereo.stream(item, streams: [1], trackIDs: [9, 7]))
        XCTAssertNil(SplitStereo.stream(item, streams: [1], trackIDs: [7]))
        item.audioStreams = [MediaAudioStream(index: 0, trackID: 0, channels: 2)]
        XCTAssertNil(SplitStereo.stream(item, streams: [0], trackIDs: [0]))
    }

    private func signal(left: Float, right: Float, pitch: Double = 120) -> [Float] {
        var samples: [Float] = []
        for i in 0..<12000 {
            let angle = Double(i) * pitch * 2 * Double.pi / 48000
            let value = Float(0.2 * sin(angle) + 0.1 * sin(2 * angle))
            samples.append(left * value)
            samples.append(right * value)
        }
        return samples
    }

    func testSamePitchSidesSeparateButCenterAndUndecodedGapsAbstain() throws {
        let id = UUID()
        var window = SplitStereo(frames: 48000)
        let left = signal(left: 1, right: 0.05)
        try window.place([0, 0] + left, at: -1)
        try window.place(signal(left: 1, right: 1), at: 12000)
        try window.place(signal(left: 0, right: 1) + [0, 0], at: 36000)
        XCTAssertThrowsError(try window.place([1], at: 24000))
        XCTAssertNil(window.reading(12000..<24000, mediaID: id))
        XCTAssertNil(window.reading(35999..<48000, mediaID: id))
        let a = try XCTUnwrap(window.reading(0..<12000, mediaID: id))
        let b = try XCTUnwrap(window.reading(36000..<48000, mediaID: id))
        XCTAssertEqual(a.microphone, SpeakerMicrophone(mediaID: id, stream: 0))
        XCTAssertEqual(b.microphone, SpeakerMicrophone(mediaID: id, stream: 1))
        let labels = SpeakerReading.labels([a, b, a, b, a, b].map { ($0, nil) }, reserved: [])
        XCTAssertEqual(labels, [0, 1, 0, 1, 0, 1])

        try window.place(signal(left: 1, right: 0, pitch: 210), at: 24000)
        let high = try XCTUnwrap(window.reading(24000..<36000, mediaID: id))
        let solo = SpeakerReading.labels([a, high, a, high, a, high, a, high].map { ($0, nil) }, reserved: [])
        XCTAssertTrue(solo.allSatisfy { $0 == nil })
    }

    func testFileReaderVerifiesSourceBeforeResamplingAndPreservesSides() async throws {
        for channels in [1, 2] {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
            defer { try? FileManager.default.removeItem(at: url) }
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44100,
                                                    channels: AVAudioChannelCount(channels)))
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44100))
            buffer.frameLength = 44100
            let data = try XCTUnwrap(buffer.floatChannelData)
            for i in 0..<44100 {
                let value = Float(0.25 * sin(Double(i) * 120 * 2 * Double.pi / 44100))
                data[0][i] = i < 22050 ? value : 0
                if channels == 2 { data[1][i] = i < 22050 ? 0 : value }
            }
            do {
                let file = try AVAudioFile(forWriting: url, settings: format.settings)
                try file.write(from: buffer)
            }
            let asset = AVURLAsset(url: url)
            let tracks = try await asset.loadTracks(withMediaType: .audio)
            let track = try XCTUnwrap(tracks.first)
            if channels == 1 {
                do {
                    try await SplitStereo.verify(track, expectedID: Int(track.trackID))
                    XCTFail("A mono source must not be upmixed for detection")
                } catch SpeakerMicrophones.Failure.changed { }
                continue
            }
            try await SplitStereo.verify(track, expectedID: Int(track.trackID))
            let window = try SplitStereo.read(asset: asset, track: track,
                                              range: TimeRange(start: .zero, duration: Time(seconds: 1)))
            let id = UUID()
            XCTAssertEqual(window.reading(4800..<16800, mediaID: id)?.microphone?.stream, 0)
            XCTAssertEqual(window.reading(28800..<40800, mediaID: id)?.microphone?.stream, 1)
        }
    }
}

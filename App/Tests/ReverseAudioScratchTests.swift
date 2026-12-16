import Foundation
import XCTest
@testable import Editor

final class ReverseAudioScratchTests: XCTestCase {
    private func staging(frames: Int64, channels: Int = 1,
                         _ write: (inout ReverseAudioScratch) throws -> Void) throws -> Data {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: nil))
        let file = try FileHandle(forWritingTo: url)
        defer { try? file.close() }
        var scratch = try ReverseAudioScratch(output: file, total: frames, channels: channels)
        try write(&scratch)
        try scratch.finish()
        XCTAssertEqual(scratch.written, frames)
        return try Data(contentsOf: url)
    }

    private func samples(_ values: [Float]) -> Data {
        values.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    func testMicPrerollOverlapMidClipGapAndTrimmedTailKeepBothChannelsAligned() throws {
        let result = try staging(frames: 6, channels: 2) {
            try $0.append(samples([8, 8]), at: .min)
            try $0.append(samples([9, 9, 1, -1, 2, -2]), at: -1)
            try $0.append(samples([7, 7, 3, -3]), at: 1)
            try $0.append(samples([5, -5, 6, -6, 8, 8]), at: 4)
            try $0.append(samples([0, 0]), at: .max)
        }
        XCTAssertEqual(result, samples([1, -1, 2, -2, 3, -3, 0, 0, 5, -5, 6, -6]))
    }

    func testLateAndShortMicHasSilenceOnBothSidesAcrossSeveralWrites() throws {
        let start = 2 * ReverseAudioScratch.chunk + 47
        let result = try staging(frames: start * 2 + 1) { try $0.append(samples([1]), at: start) }
        var expected = Data(count: Int(start) * 4)
        expected.append(samples([1]))
        expected.append(Data(count: Int(start) * 4))
        XCTAssertEqual(result, expected)
    }

    func testUndecodedOrPartialFramesCannotTurnIntoSilentCopies() {
        XCTAssertThrowsError(try staging(frames: 2) { _ in })
        XCTAssertThrowsError(try staging(frames: 2) { try $0.append(Data(), at: 1) })
        XCTAssertThrowsError(try staging(frames: 2, channels: 2) { try $0.append(samples([1]), at: 0) })
        XCTAssertThrowsError(try staging(frames: .max) { _ in })
    }
}

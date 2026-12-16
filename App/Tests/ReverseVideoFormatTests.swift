import AVFoundation
import EditorCore
import VideoToolbox
import XCTest
@testable import Editor

final class ReverseVideoFormatTests: XCTestCase {
    func testHDRRequiresMain10AndPreservesTransferThroughCache() throws {
        for transfer in [TransferFunction.hlg, .pq] {
            let source = MediaColorInfo(transfer: transfer, primaries: .rec2020, bitDepth: 10)
            let format = ReverseVideoFormat(color: source)
            XCTAssertEqual(format.pixelFormat, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
            XCTAssertNil(format.settings(width: 3840, height: 2160, fps: 60, format: nil, hevc: false))
            let settings = try XCTUnwrap(format.settings(width: 3840, height: 2160, fps: 60, format: nil, hevc: true))
            XCTAssertEqual(settings[AVVideoCodecKey] as? AVVideoCodecType, .hevc)
            let compression = try XCTUnwrap(settings[AVVideoCompressionPropertiesKey] as? [String: Any])
            XCTAssertEqual(compression[AVVideoProfileLevelKey] as? String, kVTProfileLevel_HEVC_Main10_AutoLevel as String)
            XCTAssertEqual(compression[AVVideoAllowFrameReorderingKey] as? Bool, false)
            let tags = try XCTUnwrap(settings[AVVideoColorPropertiesKey] as? [String: Any])
            XCTAssertEqual(tags[AVVideoColorPrimariesKey] as? String, AVVideoColorPrimaries_ITU_R_2020)
            let expected = transfer == .hlg ? AVVideoTransferFunction_ITU_R_2100_HLG : AVVideoTransferFunction_SMPTE_ST_2084_PQ
            XCTAssertEqual(tags[AVVideoTransferFunctionKey] as? String, expected)
            XCTAssertTrue(format.accepts(source))
            XCTAssertTrue(format.accepts(.init(transfer: transfer, primaries: .rec2020)))
            XCTAssertFalse(format.accepts(.init(transfer: transfer, primaries: .rec2020, bitDepth: 8)))
            XCTAssertFalse(format.accepts(.init(transfer: transfer, primaries: .p3, bitDepth: 10)))
            XCTAssertFalse(format.accepts(.init(transfer: transfer == .hlg ? .pq : .hlg, primaries: .rec2020)))
            XCTAssertFalse(format.accepts(.sdr))
        }
    }

    func testSDRCanStillUseH264() throws {
        let format = ReverseVideoFormat(color: .sdr)
        XCTAssertEqual(format.pixelFormat, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        let settings = try XCTUnwrap(format.settings(width: 1920, height: 1080, fps: 30, format: nil, hevc: false))
        XCTAssertEqual(settings[AVVideoCodecKey] as? AVVideoCodecType, .h264)
        XCTAssertNil(settings[AVVideoColorPropertiesKey])
        XCTAssertTrue(format.accepts(.sdr))
        XCTAssertFalse(format.accepts(.init(transfer: .hlg, primaries: .rec2020)))
    }
}

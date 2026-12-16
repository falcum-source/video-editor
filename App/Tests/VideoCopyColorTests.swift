import EditorCore
import XCTest
@testable import Editor

final class VideoCopyColorTests: XCTestCase {
    func testProjectRendersCannotBorrowTheOtherHDRTransferOrWideSDR() {
        let pq = MediaColorInfo(transfer: .pq, primaries: .rec2020, bitDepth: 10)
        let hlg = MediaColorInfo(transfer: .hlg, primaries: .rec2020, bitDepth: 10)
        let p3 = MediaColorInfo(transfer: .pq, primaries: .p3, bitDepth: 10)
        XCTAssertTrue(ProjectDynamicRange.hlg.acceptsRender(hlg))
        XCTAssertTrue(ProjectDynamicRange.pq.acceptsRender(pq))
        XCTAssertTrue(ProjectDynamicRange.sdr.acceptsRender(.sdr))
        XCTAssertFalse(ProjectDynamicRange.pq.acceptsRender(hlg))
        XCTAssertFalse(ProjectDynamicRange.hlg.acceptsRender(.sdr))
        XCTAssertFalse(ProjectDynamicRange.hlg.acceptsRender(pq))
        XCTAssertFalse(ProjectDynamicRange.pq.acceptsRender(p3))
        XCTAssertFalse(ProjectDynamicRange.pq.acceptsRender(nil))
        XCTAssertFalse(ProjectDynamicRange.sdr.acceptsRender(pq))
        XCTAssertFalse(ProjectDynamicRange.sdr.acceptsRender(.init(primaries: .p3)))
    }

    func testSourceCopiesKeepHDRAndMayOmitOnlyUnspecifiedDepth() {
        for transfer in [TransferFunction.hlg, .pq] {
            let input = MediaColorInfo(transfer: transfer, primaries: .p3, dolbyVision: true, bitDepth: 10)
            XCTAssertTrue(input.acceptsVideoCopy(.init(transfer: transfer, primaries: .p3)))
            XCTAssertTrue(input.acceptsVideoCopy(.init(transfer: transfer, primaries: .p3, bitDepth: 10)))
            XCTAssertFalse(input.acceptsVideoCopy(.init(transfer: transfer, primaries: .p3, bitDepth: 8)))
            XCTAssertFalse(input.acceptsVideoCopy(.init(transfer: transfer, primaries: .rec2020, bitDepth: 10)))
            XCTAssertFalse(input.acceptsVideoCopy(.sdr))
            XCTAssertFalse(input.acceptsVideoCopy(nil))
        }
        XCTAssertTrue(MediaColorInfo(primaries: .p3).acceptsVideoCopy(.sdr))
    }
}

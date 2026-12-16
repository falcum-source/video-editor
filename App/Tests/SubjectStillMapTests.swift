import EditorCore
import Foundation
import XCTest
@testable import Editor

final class SubjectStillMapTests: XCTestCase {
    func testTapSelectsExactLocalInstanceIgnoringPaddingAndBackground() throws {
        let bytes: [UInt8] = [0, 7, 7, 0, 255, 255,
                              0, 7, 2, 2, 255, 255,
                              7, 7, 0, 2, 255, 255]
        let map = try XCTUnwrap(bytes.withUnsafeBufferPointer {
            SubjectStillMap($0, width: 4, height: 3, stride: 6, instances: IndexSet([7, 2, 255]))
        })
        XCTAssertEqual(map.choices.map(\.id), [7, 2])
        XCTAssertEqual(map.label(x: 0.55, y: 0.05), 7)
        XCTAssertEqual(map.label(x: 0.55, y: 0.45), 2)
        XCTAssertEqual(map.label(x: 0.05, y: 0.95), 7)
        XCTAssertEqual(map.label(x: 0.99, y: 0.99), 2)
        XCTAssertNil(map.label(x: 0.99, y: 0.05))
        XCTAssertNil(map.label(x: 1, y: 1))
        XCTAssertNil(map.label(x: .nan, y: 0.2))
        XCTAssertNil(map.label(x: -0.1, y: 0.8))
    }

    func testRejectsMalformedMapsAndNoSelectableInstances() {
        let bytes: [UInt8] = [1, 0, 2, 0]
        bytes.withUnsafeBufferPointer {
            XCTAssertNil(SubjectStillMap($0, width: 2, height: 2, stride: 3, instances: IndexSet(integer: 1)))
            XCTAssertNil(SubjectStillMap($0, width: 2, height: 2, stride: 1, instances: IndexSet(integer: 1)))
            XCTAssertNil(SubjectStillMap($0, width: 2, height: 2, stride: 2, instances: IndexSet(integer: 3)))
            XCTAssertNil(SubjectStillMap($0, width: .max, height: 1, stride: .max, instances: IndexSet(integer: 1)))
        }
    }

    func testNoUnreviewedPrivacyEffectsOrOversizedSources() {
        var item = MediaItem(name: "Video", kind: .video, fileName: "original.mov", duration: Time(seconds: 2),
                             width: 2160, height: 3840)
        var clip = Clip(mediaID: item.id, start: .zero, duration: item.duration)
        func reason() -> String? { SubjectStillPolicy.restriction(clip, item: item, at: .zero) }
        XCTAssertNil(reason())
        XCTAssertNotNil(SubjectStillPolicy.restriction(clip, item: item, at: clip.end))
        clip.masks = [Mask(shape: .ellipse)]
        clip.masks[0].mode = .blur
        XCTAssertNotNil(reason())
        clip.masks.removeAll()
        clip.effects = [Effect(kind: .crop)]
        XCTAssertNotNil(reason())
        clip.effects[0].enabled = false
        XCTAssertNil(reason())
        item.color = MediaColorInfo(transfer: .hlg)
        XCTAssertNotNil(reason())
        item.color = nil
        item.width = 3840
        XCTAssertNotNil(reason())
        XCTAssertFalse(SubjectStillPolicy.fits(width: .max, height: .max))
    }
}

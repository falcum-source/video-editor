import EditorCore
import XCTest
#if canImport(UIKit)
import UIKit
#endif
@testable import Editor

final class TimelineDiamondIndexTests: XCTestCase {
    func testPinchMatchesFullScanAcrossReversedTrackingKeysAndTrimEdges() {
        let rate = Project(name: "Zoom").settings.frameRate
        let frame = rate.frame
        var clip = Clip(mediaID: UUID(), start: Time(seconds: 3600), duration: frame.scaled(by: 300),
                        sourceStart: frame.scaled(by: 5), speed: 2)
        clip.reversed = true
        var mask = Mask(shape: .ellipse)
        mask.feather.keyframes = (0...610).map { Keyframe(time: frame.scaled(by: Double($0)), value: 20) }
        clip.masks = [mask]
        clip.keyframes.opacity = mask.feather.keyframes
        let index = TimelineDiamondIndex(clip)
        let all = KeyframeTrack.positions(in: clip).sorted()
        XCTAssertEqual(all.count, 601)
        for points in [0.125, 4, 72.3, 480, 2048] as [CGFloat] {
            let scale = TimelineScale(rate: rate, duration: clip.end, pointsPerSecond: points)
            let left = scale.x(all[20])
            let width = scale.x(all[500]) - left
            let expected = all.filter { (0...width).contains(scale.x($0) - left) }
            let slice = index.visible(scale: scale, left: left, width: width, selected: true)
            XCTAssertEqual(Array(slice), expected)
            XCTAssertEqual(slice.first, all[20])
            XCTAssertEqual(slice.last, all[500])
            XCTAssertTrue(index.visible(scale: scale, left: left, width: width, selected: false).isEmpty)
        }
    }

    #if canImport(UIKit)
    @MainActor
    func testSelectionAndReuseWithTheSameClipIDAfterTrim() throws {
        let parent = UIView()
        let view = TimelineClip(frame: CGRect(x: 0, y: 0, width: 120, height: 44))
        let scale = TimelineScale(rate: .fps30, duration: Time(seconds: 5), pointsPerSecond: 50)
        var clip = Clip(mediaID: UUID(), start: .zero, duration: Time(seconds: 2))
        clip.keyframes.opacity = [Keyframe(time: Time(seconds: 1), value: 1)]
        parent.addSubview(view)
        view.showKeyframes(clip, scale: scale, left: 0, selected: false)
        XCTAssertTrue(view.accessibilityTraits.contains(.button))
        view.isSelected = true
        let diamonds = try XCTUnwrap(view.layer.sublayers?.compactMap { $0 as? CAShapeLayer }.first)
        XCTAssertEqual(diamonds.path?.boundingBox.midX, 50)
        view.isSelected = false
        XCTAssertNil(diamonds.path)
        view.showKeyframes(clip, scale: scale, left: 10, selected: false)
        view.isSelected = true
        XCTAssertEqual(diamonds.path?.boundingBox.midX, 40)
        view.removeFromSuperview()
        clip.sourceStart = Time(seconds: 0.5)
        parent.addSubview(view)
        view.showKeyframes(clip, scale: scale, left: 0, selected: true)
        XCTAssertEqual(diamonds.path?.boundingBox.midX, 25)
    }
    #endif
}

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

    func testClipMountWaitsForSelectionAndCoalescesTrackedChannelsBeforeRetime() {
        let scale = TimelineScale(rate: .fps30, duration: Time(seconds: 10))
        var clip = Clip(mediaID: UUID(), start: Time(seconds: 1), duration: Time(seconds: 6),
                        sourceStart: Time(seconds: 0.75), linkID: UUID())
        clip.reversed = true
        clip.speedRamp = [SpeedKey(time: .zero, speed: 0.45), SpeedKey(time: clip.duration, speed: 1.55)]
        let keys = (0..<1000).map { Keyframe(time: Time(seconds: Double($0) / 120), value: 0.3) }
        let audio = TimelineDiamondIndex(clip)
        XCTAssertFalse(audio.pending)
        clip.keyframes.x = keys
        clip.keyframes.y = keys
        var mask = Mask(shape: .ellipse)
        for p in [MaskParameter.centerX, .centerY, .width, .height] { mask[p].keyframes = keys }
        clip.masks = [mask]
        let video = TimelineDiamondIndex(clip)
        let expected = keys.compactMap { KeyframeTrack.position($0, in: clip) }.sorted()
        for x in 0..<120 {
            XCTAssertTrue(video.visible(scale: scale, left: CGFloat(x), width: 60, selected: false).isEmpty)
        }
        XCTAssertTrue(video.pending)
        XCTAssertTrue(audio.visible(scale: scale, left: 0, width: 720, selected: true).isEmpty)
        XCTAssertEqual(Array(video.visible(scale: scale, left: 0, width: 720, selected: true)), expected)
        XCTAssertFalse(video.pending)
        XCTAssertTrue(video.visible(scale: scale, left: 0, width: 720, selected: false).isEmpty)
        let slice = video.visible(scale: scale, left: 100, width: 40, selected: true)
        XCTAssertEqual(Array(slice), expected.filter { (100...140).contains(scale.x($0)) })
        XCTAssertFalse(video.pending)
    }

    #if canImport(UIKit)
    @MainActor
    func testLinkedSelectionKeepsBothTraitsAndOnlyItsOwnKeys() throws {
        let parent = UIView()
        let scale = TimelineScale(rate: .fps30, duration: Time(seconds: 4), pointsPerSecond: 50)
        let link = UUID()
        var cells: [TimelineClip] = []
        for i in 1...2 {
            let cell = TimelineClip(frame: CGRect(x: 0, y: 0, width: 120, height: 44))
            var clip = Clip(mediaID: UUID(), start: .zero, duration: scale.duration, linkID: link)
            clip.keyframes[i == 1 ? .x : .volume] = [Keyframe(time: Time(seconds: Double(i)), value: 0.3)]
            parent.addSubview(cell)
            cell.showKeyframes(clip, scale: scale, left: 0, selected: false)
            XCTAssertTrue(cell.accessibilityTraits.contains(.button))
            XCTAssertFalse(cell.accessibilityTraits.contains(.selected))
            cells.append(cell)
        }
        for cell in cells { cell.isSelected = true }
        for (i, cell) in cells.enumerated() {
            XCTAssertTrue(cell.accessibilityTraits.contains(.selected))
            let layer = try XCTUnwrap(cell.layer.sublayers?.compactMap { $0 as? CAShapeLayer }.first)
            XCTAssertEqual(layer.path?.boundingBox.midX, CGFloat(i + 1) * 50)
        }
        cells[0].isSelected = false
        XCTAssertTrue(cells[1].accessibilityTraits.contains(.selected))
    }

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

import EditorCore
import XCTest
@testable import Editor

final class RedactionWindowsTests: XCTestCase {
    private let tick = Time(flicks: 1)

    private func stack(reversed: Bool = false) -> [Mask] {
        let shift = reversed ? tick : .zero
        return (0..<20).map { i in
            var mask = Mask(shape: .ellipse)
            mask.mode = i.isMultiple(of: 2) ? .blur : .pixelate
            let start = Time(seconds: Double(i)) + shift
            let duration = Time(seconds: i.isMultiple(of: 2) ? 1 : 0.35)
            mask.centerX.keyframes = [Keyframe(time: start, value: 0.25, easing: .hold)]
            if start > .zero { mask.opacity.keyframes.append(Keyframe(time: .zero, value: 0, easing: .hold)) }
            mask.opacity.keyframes.append(Keyframe(time: start, value: 1, easing: .hold))
            mask.opacity.keyframes.append(Keyframe(time: start + duration, value: 0, easing: .hold))
            return mask
        }
    }

    func testForwardAndReverseBoundariesAndAdjacentWordsInAnyStackOrder() {
        for reversed in [true, false] {
            let masks = Array(stack(reversed: reversed).reversed())
            let plan = RedactionWindows(masks)
            for mask in masks {
                for key in mask.opacity.keyframes {
                    for time in [key.time - tick, key.time, key.time + tick] {
                        let expected = masks.filter { $0.needsRedaction(at: time) }
                        XCTAssertEqual(plan.candidates(in: masks, at: time), expected)
                    }
                }
            }
        }
    }

    func testEditsOrUnknownVisibilityAlwaysKeepTheOriginalOrderedStack() {
        let masks = stack()
        let prepared = RedactionWindows(masks)
        let time = Time(seconds: 1.75)
        XCTAssertTrue(prepared.candidates(in: masks, at: time).isEmpty)
        let changes: [(inout Mask) -> Void] = [
            { $0.mode = .cut },
            { $0.inverted = true },
            { $0.opacity.keyframes = [] },
            { $0.opacity.keyframes[0].easing = .linear },
            { $0.opacity.keyframes[1].temporal = KeyframeTemporal() },
            { $0.opacity.keyframes[1].time = .zero },
            { $0.opacity.keyframes[2].value = 0.1 },
            { $0.opacity.keyframes[2].time = Time(seconds: 2.1) },
            { $0.centerX.keyframes = [] }
        ]
        for change in changes {
            var changed = masks
            change(&changed[1])
            XCTAssertEqual(prepared.candidates(in: changed, at: time), changed)
            XCTAssertEqual(RedactionWindows(changed).candidates(in: changed, at: time), changed)
        }
    }

    func testRetimeAndFreezeUseExactlyTheExistingSourceClock() {
        var clip = Clip(mediaID: UUID(), start: Time(seconds: 2), duration: Time(seconds: 10),
                        sourceStart: Time(seconds: 1))
        clip.effects = [Effect(kind: .mirror)]
        clip.speedRamp = [SpeedKey(time: .zero, speed: 0.5), SpeedKey(time: clip.duration, speed: 1.2)]
        for reversed in [false, true] {
            clip.reversed = reversed
            clip.masks = stack(reversed: reversed)
            let plan = RedactionWindows(clip.masks)
            for frozen in [true, false] {
                clip.freeze = frozen
                for i in 0..<1200 {
                    let time = clip.start + FrameRate(120).time(ofFrame: Int64(i))
                    let source = clip.sourceTime(at: time)
                    let candidates = plan.candidates(in: clip.masks, at: source)
                    let expected = clip.masks.filter { $0.needsRedaction(at: source) }
                    XCTAssertEqual(candidates, expected)
                    XCTAssertEqual(candidates.filter(\.hasTrackedRedaction), expected)
                    XCTAssertEqual(Mask.cutting(candidates), Mask.cutting(clip.masks))
                }
            }
        }
    }
}

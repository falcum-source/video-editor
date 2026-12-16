@testable import EditorCore
import XCTest

/// The fields for the owner's reference caption style (docs/captions-reference-style.md).
final class CaptionReferenceStyleTests: XCTestCase {
    func testOldTitlesAndStylesReadWithTheNewFieldsOff() throws {
        let title = #"{"text":"Hi","fontName":"HelveticaNeue-Bold","size":0.08,"color":{"red":1,"green":1,"blue":1,"alpha":1},"alignment":"center","background":{"red":0,"green":0,"blue":0,"alpha":0}}"#
        let t = try JSONDecoder().decode(TitleContent.self, from: Data(title.utf8))
        XCTAssertNil(t.extrude); XCTAssertNil(t.glow)
        XCTAssertEqual([t.extrudeOffsetX, t.extrudeOffsetY, t.glowRadius], [0.05, 0.05, 0.25])
        let style = try JSONDecoder().decode(CaptionStyle.self, from: Data(#"{"maxLines":1,"speakerStyles":[{"speaker":1}]}"#.utf8))
        XCTAssertFalse(style.followSpeaker)
        let s = try XCTUnwrap(style.speakerStyles.first)
        XCTAssertNil(s.outline); XCTAssertNil(s.glow); XCTAssertNil(s.followPath)
    }

    func testTheNewTitleFieldsAreKeptInRangeAndWrittenBack() throws {
        var t = TitleContent(text: "OH")
        t.extrude = RGBA(2, 0.1, 0.1, 1); t.extrudeOffsetX = 3; t.extrudeOffsetY = .nan
        t.glow = RGBA(0.1, 0.8, 0.9, 1); t.glowRadius = -1
        let c = t.clamped()
        XCTAssertEqual(c.extrude, RGBA(1, 0.1, 0.1, 1))
        XCTAssertEqual([c.extrudeOffsetX, c.extrudeOffsetY, c.glowRadius], [1, 0.05, 0])
        XCTAssertEqual(try JSONDecoder().decode(TitleContent.self, from: JSONEncoder().encode(c)), c)
    }

    func testSnapStartsLargerAndBlurredAndSettles() {
        var t = TitleContent(text: "HERE WE GO")
        t.animation = TitleAnimation(inStyle: .snap, inDuration: Time(seconds: 0.04))
        let clip = Time(seconds: 2)
        let first = t.layout(at: .zero, clipDuration: clip)
        XCTAssertEqual(first.scale, 1.05, accuracy: 1e-12)
        XCTAssertEqual(first.blur, 1); XCTAssertEqual(first.opacity, 1)
        let settled = t.layout(at: Time(seconds: 0.04), clipDuration: clip)
        XCTAssertEqual(settled.scale, 1); XCTAssertEqual(settled.blur, 0)
        XCTAssertTrue(settled.isAtRest)
        XCTAssertEqual(TextAnimationStyle.snap.title, "Snap")
        XCTAssertFalse(TextAnimationStyle.snap.isPerWord)
    }

    func testWordSnapBuildsTheLineWordByWord() {
        var t = TitleContent(text: "OH HERE WE")
        t.words = [TitleWord(text: "OH", start: .zero, duration: Time(seconds: 0.3)),
                   TitleWord(text: "HERE", start: Time(seconds: 0.5), duration: Time(seconds: 0.2)),
                   TitleWord(text: "WE", start: Time(seconds: 0.7), duration: Time(seconds: 0.2))]
        t.animation = TitleAnimation(inStyle: .wordSnap, inDuration: Time(seconds: 0.04))
        let clip = Time(seconds: 2)
        let early = t.layout(at: Time(seconds: 0.1), clipDuration: clip)
        XCTAssertEqual(early.words.map(\.opacity), [1, 0, 0])   // only "OH" so far
        let second = t.layout(at: Time(seconds: 0.5), clipDuration: clip)
        XCTAssertEqual(second.words[1].scale, 1.05, accuracy: 1e-12)
        XCTAssertEqual(second.words[1].blur, 1)
        XCTAssertEqual(second.words[2].opacity, 0)
        let later = t.layout(at: Time(seconds: 0.6), clipDuration: clip)
        XCTAssertEqual(later.words[1].scale, 1); XCTAssertEqual(later.words[1].blur, 0)
        XCTAssertEqual(TextAnimationStyle.wordSnap.title, "Word snap")
        XCTAssertTrue(TextAnimationStyle.wordSnap.isPerWord)
    }

    func testASpeakersOutlineGlowAndPathGoIntoTheirCaptions() throws {
        var title = CaptionStyle.defaultTitle
        title.extrude = RGBA(0, 0, 0, 1)
        let red = RGBA(0.88, 0.06, 0.12, 1), cyan = RGBA(0.1, 0.78, 0.9, 1)
        let path = TrackedPath([TrackSample(time: Time(seconds: 1), box: PictureBox(centerX: 0.2, centerY: -0.1, width: 0.1, height: 0.2)),
                                TrackSample(time: .zero, box: PictureBox(centerX: 0, centerY: 0, width: 0.1, height: 0.2))])
        let style = CaptionStyle(title: title, speakerStyles: [
            CaptionSpeakerStyle(speaker: 0, outline: red),
            CaptionSpeakerStyle(speaker: 1, outline: cyan, glow: cyan, followPath: path),
        ], followSpeaker: true)
        let first = style.look(for: 0).title
        XCTAssertEqual(first.outline, red); XCTAssertNil(first.glow)
        XCTAssertEqual(first.extrude, CaptionSpeakerStyle.extrusion(of: red))
        XCTAssertEqual(style.look(for: 1).title.glow, cyan)
        let back = try JSONDecoder().decode(CaptionStyle.self, from: JSONEncoder().encode(style))
        XCTAssertEqual(back, style)
        XCTAssertTrue(back.followSpeaker)
        XCTAssertEqual(back.speakerStyles[1].followPath?.samples.map(\.time), [.zero, Time(seconds: 1)])
    }
}

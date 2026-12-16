import XCTest
@testable import EditorCore

/// Switching clips off, naming them and labelling them (ClipAppearance.swift).
final class ClipAppearanceTests: XCTestCase {
    func testDisablingActsOnTheLinkGroupAndKeepsTheLength() throws {
        var (p, video, _, image, v1, _) = makeProject()
        let picture = try p.insert(media: video, inTrack: v1, at: s(2))
        let still = try p.append(media: image, toTrack: v1)
        let before = p.duration
        try p.setClipEnabled(picture.id, to: false)
        XCTAssertTrue(p.linkedClips(of: picture.id).allSatisfy { !$0.isEnabled })
        XCTAssertTrue(p.clip(still.id)!.isEnabled)
        XCTAssertEqual(p.duration, before)
        XCTAssertEqual(p.problems(), [])
        // Not drawn: the render plan has no layer for it; not heard: the played project mutes it.
        let layers = RenderPlan.videoSegments(p).flatMap(\.layers).map(\.clip.id)
        XCTAssertFalse(layers.contains(picture.id))
        XCTAssertTrue(layers.contains(still.id))
        XCTAssertTrue(p.flattenedForPlayback().linkedClips(of: picture.id).allSatisfy(\.muted))
        XCTAssertFalse(p.clip(picture.id)!.muted)
        try p.setClipEnabled(picture.id, to: true)
        XCTAssertTrue(p.linkedClips(of: picture.id).allSatisfy(\.isEnabled))
    }

    func testDisabledClipsDoNotFeedSpeechTransitionsOrNestedAudio() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let first = try p.insert(media: video, inTrack: v1, at: .zero)
        let second = try p.insert(media: video, inTrack: v1, at: first.end)
        try p.setTransition(second.id, Transition())
        let track = try XCTUnwrap(p.locate(first.id)).track
        XCTAssertEqual(p.playedTransitions(trackIndex: track).count, 1)
        XCTAssertEqual(p.transcribedClips().count, 2)
        try p.setClipEnabled(first.id, to: false)
        XCTAssertTrue(p.playedTransitions(trackIndex: track).isEmpty)
        XCTAssertEqual(p.transcribedClips().count, 1)
        try p.setClipEnabled(first.id, to: true)
        let compound = try p.nest(clipIDs: [first.id, second.id])
        let count = p.tracks.count
        XCTAssertGreaterThan(p.flattenedForPlayback().tracks.count, count)
        try p.setClipEnabled(compound, to: false)
        XCTAssertEqual(p.flattenedForPlayback().tracks.count, count)
        try p.setClipEnabled(compound, to: true)
        XCTAssertGreaterThan(p.flattenedForPlayback().tracks.count, count)
    }

    func testNameAndLabel() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let clip = try p.append(media: video, toTrack: v1)
        try p.renameClip(clip.id, to: "  Intro  ")
        XCTAssertEqual(p.clip(clip.id)?.name, "Intro")
        try p.renameClip(clip.id, to: "   ")
        XCTAssertNil(p.clip(clip.id)?.name)
        try p.renameClip(clip.id, to: String(repeating: "x", count: 300))
        XCTAssertEqual(p.clip(clip.id)?.name?.count, Clip.longestName)
        try p.setClipLabel(clip.id, to: .teal)
        XCTAssertEqual(p.clip(clip.id)?.label, .teal)
        try p.setClipLabel(clip.id, to: nil)
        XCTAssertNil(p.clip(clip.id)?.label)
    }

    func testOlderProjectsOpenSwitchedOnAndAnUnknownLabelIsDropped() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let clip = try p.append(media: video, toTrack: v1)
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(p.clip(clip.id)!)) as! [String: Any]
        json.removeValue(forKey: "enabled")
        json["label"] = "mauve"
        let data = try JSONSerialization.data(withJSONObject: json)
        let back = try JSONDecoder().decode(Clip.self, from: data)
        XCTAssertTrue(back.isEnabled)
        XCTAssertNil(back.label)
        XCTAssertNil(back.name)
    }

    func testADisabledClipChangesTheRenderUnitsAndDropsItsTransitions() throws {
        var (p, video, _, image, v1, _) = makeProject()
        let a = try p.append(media: image, toTrack: v1)
        let b = try p.insert(media: video, inTrack: v1, at: a.end, linkSound: false)
        try p.setTransition(b.id, Transition(kind: .crossDissolve, duration: s(1)))
        let on = RenderPlan.videoSegments(p)
        XCTAssertTrue(on.contains { $0.layers.contains { $0.transition != nil } })
        try p.setClipEnabled(a.id, to: false)
        let off = RenderPlan.videoSegments(p)
        XCTAssertNotEqual(on, off)
        XCTAssertTrue(off.allSatisfy { $0.layers.allSatisfy { $0.transition == nil && $0.clip.id != a.id } })
        XCTAssertEqual(off.last?.range.end, p.duration)
    }
}

import XCTest
@testable import EditorCore

final class LookTests: XCTestCase {
    func testOldFilesStillOpen() throws {
        var (p, video, _, _, v1, _) = makeProject()
        try p.append(media: video, toTrack: v1)
        var json = try JSONSerialization.jsonObject(with: ProjectFile.encode(p)) as! [String: Any]
        json["markers"] = nil
        var tracks = json["tracks"] as! [[String: Any]]
        var clips = tracks[0]["clips"] as! [[String: Any]]
        for key in ["fadeIn", "fadeOut", "color", "transitionIn", "title"] { clips[0][key] = nil }
        tracks[0]["clips"] = clips
        json["tracks"] = tracks
        let old = try ProjectFile.decode(JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(old, p)
        XCTAssertEqual(old.tracks[0].clips[0].color, .identity)
        XCTAssertEqual(old.markers, [])
    }

    func testNewPartsSurviveSaving() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let a = try p.append(media: video, toTrack: v1)
        let b = try p.append(media: video, toTrack: v1)
        try p.adjust(a.id) { $0.fadeIn = s(1); $0.color.saturation = 0 }
        try p.setTransition(b.id, Transition(kind: .wipeLeft, duration: s(2)))
        try p.insertTitle(TitleContent(text: "Hello\nworld"), inTrack: p.addTrack(.video), at: s(1))
        p.addMarker(at: s(3), name: "Drop", color: .red)
        XCTAssertEqual(try ProjectFile.decode(ProjectFile.encode(p)), p)
        XCTAssertEqual(p.problems(), [])
    }

    func testFadesStayInsideTheClip() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let clip = try p.append(media: video, toTrack: v1)
        try p.adjust(clip.id) { $0.fadeIn = s(8); $0.fadeOut = s(8) }
        XCTAssertEqual(p.clip(clip.id)!.fadeIn, s(8))
        XCTAssertEqual(p.clip(clip.id)!.fadeOut, s(2))
        try p.trimEnd(clip.id, to: s(5))
        XCTAssertEqual(p.clip(clip.id)!.fadeIn, s(5))
        XCTAssertEqual(p.clip(clip.id)!.fadeOut, .zero)
        try p.adjust(clip.id) { $0.fadeIn = s(1); $0.fadeOut = s(1) }
        let halves = try p.split(clip.id, at: s(2))
        XCTAssertEqual(p.clip(halves.left)!.fadeIn, s(1))
        XCTAssertEqual(p.clip(halves.left)!.fadeOut, .zero)
        XCTAssertEqual(p.clip(halves.right)!.fadeIn, .zero)
        XCTAssertEqual(p.clip(halves.right)!.fadeOut, s(1))
    }

    func testColourIsKeptInRange() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let clip = try p.append(media: video, toTrack: v1)
        try p.adjust(clip.id) { $0.color = ColorAdjustment(exposure: 9, contrast: -1, saturation: .nan, temperature: 2) }
        XCTAssertEqual(p.clip(clip.id)!.color, ColorAdjustment(exposure: 3, contrast: 0, saturation: 1, temperature: 1))
    }

    func testTransitionsNeedTouchingClips() throws {
        var (p, video, _, image, v1, _) = makeProject()
        let a = try p.append(media: video, toTrack: v1)
        XCTAssertThrowsError(try p.setTransition(a.id, Transition()))
        let b = try p.append(media: image, toTrack: v1)
        try p.setTransition(b.id, Transition(duration: s(30)))
        // Never longer than either clip.
        XCTAssertEqual(p.clip(b.id)!.transitionIn?.duration, Project.stillDuration)
        try p.setTransition(b.id, Transition(kind: .dipToBlack, duration: s(1)))
        let played = p.playedTransitions(trackIndex: 0)
        XCTAssertEqual(played.count, 1)
        XCTAssertEqual(played[0].window, TimeRange(start: s(9.5), duration: s(1)))
        XCTAssertEqual(played[0].progress(at: s(10)), 0.5)
        // Splitting the incoming clip keeps the transition on the left piece only.
        let halves = try p.split(b.id, at: s(12))
        XCTAssertNotNil(p.clip(halves.left)!.transitionIn)
        XCTAssertNil(p.clip(halves.right)!.transitionIn)
        // Moving the clip away stops the transition from playing, and putting it back brings it back.
        try p.move(halves.left, toTrack: v1, start: s(10.5), mode: .overwrite)
        XCTAssertEqual(p.playedTransitions(trackIndex: 0).count, 0)
        XCTAssertEqual(p.problems(), [])
    }

    func testRenderPlanShowsBothClipsDuringATransition() throws {
        var (p, video, _, image, v1, _) = makeProject()
        let a = try p.append(media: video, toTrack: v1)
        let b = try p.append(media: image, toTrack: v1)
        try p.setTransition(b.id, Transition(kind: .crossDissolve, duration: s(2)))
        let plan = RenderPlan.videoSegments(p)
        XCTAssertEqual(plan.map(\.range), [TimeRange(start: .zero, end: s(9)), TimeRange(start: s(9), end: s(11)),
                                           TimeRange(start: s(11), end: s(15))])
        XCTAssertEqual(plan[1].layers.map(\.clip.id), [a.id, b.id])
        XCTAssertEqual(plan[1].layers.map { $0.transition?.role }, [.outgoing, .incoming])
        XCTAssertEqual(plan[0].layers.map(\.clip.id), [a.id])
        XCTAssertNil(plan[2].layers[0].transition)
        // The outgoing clip's source runs past its end inside the window: the compositor holds the last frame.
        XCTAssertEqual(plan[1].layers[0].clip.sourceTime(at: s(11)), s(11))
    }

    func testTransitionsNeverOverlap() throws {
        var (p, video, _, image, v1, _) = makeProject()
        try p.append(media: video, toTrack: v1)
        let short = try p.append(media: image, toTrack: v1)
        try p.trimEnd(short.id, to: s(11))
        let last = try p.append(media: video, toTrack: v1)
        try p.setTransition(short.id, Transition(duration: s(1)))
        try p.setTransition(last.id, Transition(duration: s(1)))
        let played = p.playedTransitions(trackIndex: 0)
        XCTAssertEqual(played.map(\.window), [TimeRange(start: s(9.5), duration: s(1)), TimeRange(start: s(10.5), duration: s(1))])
        try p.setTransition(last.id, Transition(duration: s(3)))  // kept to the short clip's length, then to what is free
        XCTAssertEqual(p.playedTransitions(trackIndex: 0).last?.window, TimeRange(start: s(10.5), duration: s(1)))
    }

    func testTitles() throws {
        var (p, _, _, _, v1, a1) = makeProject()
        XCTAssertThrowsError(try p.insertTitle(TitleContent(), inTrack: a1, at: .zero))
        let clip = try p.insertTitle(TitleContent(text: "Opening night\nsecond line", size: 3), inTrack: v1, at: s(2))
        XCTAssertEqual(clip.duration, Project.stillDuration)
        XCTAssertEqual(clip.title?.size, 1)
        XCTAssertEqual(p.mediaItem(clip.mediaID)?.name, "Opening night")
        XCTAssertEqual(p.mediaItem(clip.mediaID)?.kind, .title)
        try p.trimEnd(clip.id, to: s(30))  // a title can be any length
        XCTAssertEqual(p.clip(clip.id)!.end, s(30))
        try p.setTitle(clip.id, TitleContent(text: ""))
        XCTAssertEqual(p.mediaItem(clip.mediaID)?.name, "Title")
        XCTAssertThrowsError(try p.detachAudio(clip.id))
        let again = try p.insert(media: clip.mediaID, inTrack: v1, at: s(40))
        XCTAssertEqual(again.title?.text, "")
        XCTAssertEqual(p.problems(), [])
    }

    func testMarkers() {
        var p = Project(name: "M")
        let late = p.addMarker(at: s(5), name: "late")
        let early = p.addMarker(at: s(1.01), name: "early")
        XCTAssertEqual(p.markers.map(\.id), [early.id, late.id])
        XCTAssertEqual(early.time, FrameRate.fps30.snap(s(1.01)))
        XCTAssertEqual(p.marker(after: s(1.5))?.id, late.id)
        XCTAssertEqual(p.marker(before: s(1.5))?.id, early.id)
        XCTAssertNil(p.marker(after: s(5)))
        p.updateMarker(late.id) { $0.time = s(-3) }
        XCTAssertEqual(p.markers.map(\.id), [late.id, early.id])
        p.removeMarker(late.id)
        XCTAssertEqual(p.markers.count, 1)
    }
}

import XCTest
@testable import EditorCore

final class GraphicTests: XCTestCase {
    func testAGraphicIsATitleClipWithShapes() throws {
        var (p, _, _, _, v1, _) = makeProject()
        let clip = try p.insertGraphic(.shape(.star), inTrack: v1, at: s(1))
        XCTAssertEqual(p.mediaItem(clip.mediaID)?.kind, .title)
        XCTAssertEqual(p.mediaItem(clip.mediaID)?.name, "Star")
        XCTAssertEqual(clip.title?.text, "")
        XCTAssertTrue(p.isGraphic(clip))
        XCTAssertEqual(clip.duration, Project.stillDuration)
        XCTAssertEqual(p.problems(), [])
        // Cut in two, both halves keep the shapes.
        let halves = try p.split(clip.id, at: s(3))
        XCTAssertNotNil(p.clip(halves.right)?.graphic)
        // Placed again, the media brings its shapes.
        let again = try p.insert(media: clip.mediaID, inTrack: v1, at: s(20))
        XCTAssertEqual(again.graphic, clip.graphic)
        // Not on a sound track, nor on a clip that isn't a title.
        XCTAssertThrowsError(try p.insertGraphic(.shape(.ellipse), inTrack: p.tracks[1].id, at: .zero))
        let video = try p.insert(media: p.media[0].id, inTrack: v1, at: s(40), linkSound: false)
        XCTAssertThrowsError(try p.setGraphic(video.id, .shape(.line))) { XCTAssertEqual($0 as? GraphicError, .notAGraphic) }
        try p.setGraphic(again.id, nil)
        XCTAssertFalse(p.isGraphic(p.clip(again.id)!))
        XCTAssertEqual(p.problems(), [])
        var broken = p
        broken.tracks[0].clips[0].graphic?.shapes[0].parameters["width"] = Animatable(value: 99)
        XCTAssertFalse(broken.problems().isEmpty)
    }

    func testShapeNumbersAreClampedAndKeyframed() throws {
        var (p, _, _, _, v1, _) = makeProject()
        let clip = try p.insertGraphic(.shape(.roundedRectangle), inTrack: v1, at: s(2))
        let shape = clip.graphic!.shapes[0].id
        try p.setShapeParameter(.cornerRadius, of: shape, in: clip.id, to: 3, at: nil)
        XCTAssertEqual(p.clip(clip.id)?.graphic?.shapes[0].value(.cornerRadius), 0.5)
        XCTAssertThrowsError(try p.setShapeParameter(.x, of: shape, in: clip.id, to: .nan, at: nil))
        XCTAssertThrowsError(try p.setShapeParameter(.x, of: UUID(), in: clip.id, to: 0, at: nil)) {
            XCTAssertEqual($0 as? GraphicError, .noSuchShape)
        }
        // Animate the width from 0.2 at 2 s to 0.6 at 4 s (timeline): keyframes on the clip's own clock.
        try p.setShapeKeyframing(true, parameter: .width, of: shape, in: clip.id, at: s(2))
        try p.setShapeParameter(.width, of: shape, in: clip.id, to: 0.6, at: s(4))
        let g = p.clip(clip.id)!.graphic!.shapes[0]
        XCTAssertEqual(g.parameters["width"]?.keyframes.map(\.time), [.zero, s(2)])
        XCTAssertEqual(g.value(.width, at: s(1)), 0.4, accuracy: 1e-9)
        XCTAssertThrowsError(try p.setShapeParameter(.width, of: shape, in: clip.id, to: 0.5, at: nil))
        try p.setShapeKeyframeEasing(.hold, .width, of: shape, in: clip.id, at: s(2))
        XCTAssertEqual(p.clip(clip.id)!.graphic!.shapes[0].value(.width, at: s(1)), 0.2, accuracy: 1e-9)
        try p.setShapeKeyframeEasing(.linear, .width, of: shape, in: clip.id, at: s(2))
        try p.removeShapeKeyframe(.width, of: shape, in: clip.id, at: s(4))
        try p.removeShapeKeyframe(.width, of: shape, in: clip.id, at: s(2))
        XCTAssertEqual(p.clip(clip.id)!.graphic!.shapes[0].value(.width), 0.2, accuracy: 1e-9)
        XCTAssertEqual(p.problems(), [])
        p.tracks[0].locked = true
        XCTAssertThrowsError(try p.setShapeParameter(.x, of: shape, in: clip.id, to: 0, at: nil)) {
            XCTAssertEqual($0 as? EditError, .trackLocked)
        }
    }

    func testShapeGeometry() {
        let star = GraphicShape(kind: .star, width: 0.2, height: 0.2, sides: 5, innerRatio: 0.5)
        let points = star.outline(width: 100, height: 100)
        XCTAssertEqual(points.count, 10)
        XCTAssertEqual(points[0].x, 0, accuracy: 1e-9)
        XCTAssertEqual(points[0].y, -50, accuracy: 1e-9)   // the first point straight up
        XCTAssertEqual(hypot(points[1].x, points[1].y), 25, accuracy: 1e-9)
        XCTAssertEqual(GraphicShape(kind: .polygon, sides: 1).clamped().outline(width: 10, height: 10).count, 3)
        let arrow = GraphicShape(kind: .arrow, width: 0.5, arrowHead: 0.25).outline(width: 200, height: 0)
        XCTAssertEqual(arrow.first, GraphicPoint(x: -100, y: 0))
        XCTAssertEqual(arrow[2], GraphicPoint(x: 50, y: -30))
        XCTAssertEqual(GraphicShape(kind: .ellipse).outline(width: 1, height: 1), [])

        let bar = GraphicShape(kind: .rectangle, x: 0.25, y: -0.5, width: 0.5, height: 0.1, revealFollowsClip: true)
        let state = bar.state(at: .zero, clipProgress: 0.3, frameWidth: 1920, frameHeight: 1080)
        XCTAssertEqual(state.centerX, 1440)
        XCTAssertEqual(state.centerY, 0)
        XCTAssertEqual(state.width, 960)
        XCTAssertEqual(state.height, 108, accuracy: 1e-9)
        XCTAssertEqual(state.reveal, 0.3)
        XCTAssertEqual(GraphicShape(kind: .line, height: 0.5).state(at: .zero, clipProgress: 0, frameWidth: 10, frameHeight: 10).height, 0)
        let rounded = GraphicShape(kind: .roundedRectangle, width: 0.1, height: 0.5, cornerRadius: 0.25)
        XCTAssertEqual(rounded.state(at: .zero, clipProgress: 0, frameWidth: 1000, frameHeight: 100).cornerRadius, 12.5)
    }

    func testCounterText() {
        let down = GraphicCounter(mode: .countdown, format: .seconds)
        XCTAssertEqual(down.text(atClipTime: .zero, clipDuration: s(10)), "10")
        XCTAssertEqual(down.text(atClipTime: s(0.5), clipDuration: s(10)), "10")
        XCTAssertEqual(down.text(atClipTime: s(1), clipDuration: s(10)), "9")
        XCTAssertEqual(down.text(atClipTime: s(9.99), clipDuration: s(10)), "1")
        XCTAssertEqual(down.text(atClipTime: s(10), clipDuration: s(10)), "0")
        XCTAssertEqual(GraphicCounter(mode: .countdown, format: .minutesSeconds, from: s(65)).text(atClipTime: .zero, clipDuration: s(1)), "1:05")
        let up = GraphicCounter(mode: .countUp, format: .hoursMinutesSeconds, from: s(3599), prefix: "T+")
        XCTAssertEqual(up.text(atClipTime: s(1), clipDuration: s(5)), "T+1:00:00")
        let content = GraphicContent(counter: down)
        XCTAssertEqual(content.words(TitleContent(text: "x"), atClipTime: s(2), clipDuration: s(5)).text, "3")
        XCTAssertEqual(GraphicContent().words(TitleContent(text: "x"), atClipTime: s(2), clipDuration: s(5)).text, "x")
    }

    func testOlderClipsAndUnknownShapesDecode() throws {
        var (p, _, _, _, v1, _) = makeProject()
        var content = GraphicContent.shape(.ellipse)
        content.shapes[0].gradient = GraphicGradient(colors: [.white, .black], angle: 90)
        content.shapes[0].shadow = GraphicShadow()
        let clip = try p.insertGraphic(content, inTrack: v1, at: .zero)
        XCTAssertEqual(try ProjectFile.decode(ProjectFile.encode(p)), p)
        // A clip saved before graphics has none.
        var json = try JSONSerialization.jsonObject(with: ProjectFile.encode(p)) as! [String: Any]
        var tracks = json["tracks"] as! [[String: Any]]
        var clips = tracks[0]["clips"] as! [[String: Any]]
        clips[0]["graphic"] = nil
        tracks[0]["clips"] = clips
        json["tracks"] = tracks
        XCTAssertNil(try ProjectFile.decode(JSONSerialization.data(withJSONObject: json)).clip(clip.id)?.graphic)
        // A shape kind from a newer app opens as a rectangle.
        let shape = try JSONDecoder().decode(GraphicShape.self, from: Data(#"{"kind":"heart","fill":{"red":1,"green":0,"blue":0,"alpha":1}}"#.utf8))
        XCTAssertEqual(shape.kind, .rectangle)
        XCTAssertEqual(shape.value(.width), GraphicParameter.width.defaultValue)
        // A picture saved before moving pictures has no animation.
        XCTAssertNil(p.media[2].animation)
        let item = try JSONDecoder().decode(MediaItem.self, from: JSONEncoder().encode(p.media[2]))
        XCTAssertEqual(item, p.media[2])
    }

    // MARK: Templates

    func testTemplatesAreLinkedClipsOnTracksOfTheirOwn() throws {
        var (p, video, _, _, v1, _) = makeProject()
        _ = try p.insert(media: video, inTrack: v1, at: .zero)
        let ids = try p.addTemplate(.lowerThird, at: s(1.01))
        XCTAssertEqual(ids.count, 3)
        let clips = ids.map { p.clip($0)! }
        XCTAssertTrue(clips.allSatisfy { $0.start == s(1) && $0.duration == s(5) })
        XCTAssertEqual(Set(clips.map(\.linkID)).count, 1)
        XCTAssertNotNil(clips[0].linkID)
        XCTAssertNotNil(clips[0].graphic)
        XCTAssertEqual(clips[1].title?.text, "Your Name")
        // Lowest part lowest, none on V1.
        let order = ids.map { p.locate($0)!.track }
        XCTAssertEqual(order, order.sorted())
        XCTAssertEqual(Set(order).count, 3)
        XCTAssertFalse(order.contains(0))
        XCTAssertEqual(p.videoTracks.count, 4)
        XCTAssertEqual(p.problems(), [])
        // A second one at the same place takes new tracks; one later reuses the free ones.
        _ = try p.addTemplate(.killFeed, options: TemplateOptions(text: "A", detail: "B"), at: s(2))
        XCTAssertEqual(p.videoTracks.count, 7)
        _ = try p.addTemplate(.subscribeButton, at: s(30))
        XCTAssertEqual(p.videoTracks.count, 7)
        XCTAssertEqual(p.problems(), [])
        // Moving one moves the rest.
        try p.move(ids[1], toTrack: p.tracks[p.locate(ids[1])!.track].id, start: s(10))
        XCTAssertTrue(ids.allSatisfy { p.clip($0)!.start == s(10) })
        XCTAssertEqual(p.problems(), [])
    }

    func testEveryTemplateAndNesting() throws {
        for template in GraphicTemplate.allCases {
            var (p, video, _, _, v1, _) = makeProject()
            _ = try p.insert(media: video, inTrack: v1, at: .zero)
            let ids = try p.addTemplate(template, at: s(0.5))
            XCTAssertFalse(ids.isEmpty, template.rawValue)
            let clip = p.clip(ids[0])!
            if template.defaultDuration == nil {
                // To the end of the timeline (10 s), at least five seconds.
                XCTAssertEqual(clip.end, s(10), template.rawValue)
            }
            XCTAssertEqual(p.problems(), [], template.rawValue)
            var q = makeProject().0
            let nested = try q.addTemplate(template, at: .zero, duration: s(3), nest: true)
            XCTAssertEqual(nested.count, 1)
            XCTAssertTrue(q.isCompoundClip(q.clip(nested[0])!), template.rawValue)
            XCTAssertEqual(q.clip(nested[0])?.duration, s(3))
            XCTAssertEqual(q.problems(), [], template.rawValue)
        }
        let bar = GraphicTemplate.progressBar.parts(TemplateOptions())[0].graphic!
        XCTAssertTrue(bar.shapes[1].revealFollowsClip)
        let ring = GraphicTemplate.countdown.parts(TemplateOptions(), aspect: 9.0 / 16)[0].graphic!.shapes[0]
        // A circle in pixels on a tall frame too.
        XCTAssertEqual(ring.value(.width) * 1080, ring.value(.height) * 1920, accuracy: 1e-6)
        // Without words, a lower third has only its bar.
        XCTAssertEqual(GraphicTemplate.lowerThird.parts(TemplateOptions()).count, 1)
    }

    // MARK: Moving pictures

    func testMovingPictureFrames() throws {
        let a = StillAnimation(frameDurations: [s(0.1), s(0.2), .zero], loopCount: 0)
        XCTAssertEqual(a.frameDurations[2], StillAnimation.standIn)
        XCTAssertEqual(a.loopLength, s(0.4))
        XCTAssertEqual(a.frameIndex(at: s(-1)), 0)
        XCTAssertEqual(a.frameIndex(at: s(0.05)), 0)
        XCTAssertEqual(a.frameIndex(at: s(0.1)), 1)
        XCTAssertEqual(a.frameIndex(at: s(0.35)), 2)
        XCTAssertEqual(a.frameIndex(at: s(0.45)), 0)   // looped
        let twice = StillAnimation(frameDurations: [s(0.1), s(0.1)], loopCount: 2)
        XCTAssertEqual(twice.frameIndex(at: s(0.15)), 1)
        XCTAssertEqual(twice.frameIndex(at: s(0.25)), 0)
        XCTAssertEqual(twice.frameIndex(at: s(5)), 1)   // stays on the last frame
        XCTAssertFalse(StillAnimation(frameDurations: [s(1)]).isAnimated)

        var (p, _, _, image, v1, _) = makeProject()
        p.media[2].animation = a
        let clip = try p.insert(media: image, inTrack: v1, at: s(1))
        XCTAssertEqual(p.animationFrame(of: clip, at: s(1.15)), 1)
        // Cut in two, the second half goes on where it was.
        let halves = try p.split(clip.id, at: s(2))
        XCTAssertEqual(p.animationFrame(of: p.clip(halves.right)!, at: s(2.05)), p.animationFrame(of: clip, at: s(2.05)))
        XCTAssertEqual(try ProjectFile.decode(ProjectFile.encode(p)), p)
        XCTAssertEqual(p.problems(), [])
    }
}

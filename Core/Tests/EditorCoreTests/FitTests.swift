import XCTest
@testable import EditorCore

final class FitTests: XCTestCase {
    func testOldFilesOpenWithFitAndAChosenSize() throws {
        var (p, video, _, _, v1, _) = makeProject()
        try p.append(media: video, toTrack: v1)
        var json = try JSONSerialization.jsonObject(with: ProjectFile.encode(p)) as! [String: Any]
        var settings = json["settings"] as! [String: Any]
        settings["sizeChosen"] = nil
        settings["defaultFit"] = nil
        json["settings"] = settings
        var tracks = json["tracks"] as! [[String: Any]]
        var clips = tracks[0]["clips"] as! [[String: Any]]
        var transform = clips[0]["transform"] as! [String: Any]
        transform["fit"] = nil
        clips[0]["transform"] = transform
        tracks[0]["clips"] = clips
        json["tracks"] = tracks
        let old = try ProjectFile.decode(JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(old.tracks[0].clips[0].transform.fit, .fit)
        XCTAssertEqual(old.settings.defaultFit, .fit)
        // An old project's size was the one it was made with: a first video doesn't change it.
        XCTAssertTrue(old.settings.sizeChosen)
    }

    func testFitSurvivesSavingAndKeyframes() throws {
        var (p, video, _, _, v1, _) = makeProject()
        p.settings.defaultFit = .stretch
        let clip = try p.append(media: video, toTrack: v1)
        try p.adjust(clip.id) { $0.transform.fit = .original }
        try p.setKeyframe(.scale, of: clip.id, at: s(1), value: 2)
        XCTAssertEqual(try ProjectFile.decode(ProjectFile.encode(p)), p)
        XCTAssertEqual(p.clip(clip.id)!.transform(at: s(1)).fit, .original)
        XCTAssertEqual(p.problems(), [])
    }

    func testInsertUsesTheDefaultFit() throws {
        var (p, video, _, image, v1, _) = makeProject()
        XCTAssertEqual(try p.append(media: video, toTrack: v1).transform.fit, .fit)
        p.settings.defaultFit = .fill
        XCTAssertEqual(try p.append(media: image, toTrack: v1).transform.fit, .fill)
        XCTAssertEqual(try p.insert(media: video, inTrack: p.addTrack(.video), at: .zero).transform.fit, .fill)
    }

    func testSizeChosenFollowsTheSize() {
        XCTAssertFalse(ProjectSettings().sizeChosen)
        XCTAssertFalse(ProjectSettings(width: 1920, height: 1080, frameRate: .fps24).sizeChosen)
        XCTAssertTrue(ProjectSettings(width: 1080, height: 1920).sizeChosen)
        XCTAssertTrue(ProjectSettings(width: 3840, height: 2160).sizeChosen)
        XCTAssertTrue(ProjectSettings(sizeChosen: true).sizeChosen)
    }

    func testNearestStandardRate() {
        XCTAssertEqual(FrameRate.nearestStandard(to: 60), .fps60)
        XCTAssertEqual(FrameRate.nearestStandard(to: 59.94), .ntsc60)
        XCTAssertEqual(FrameRate.nearestStandard(to: 59.96), .ntsc60)
        XCTAssertEqual(FrameRate.nearestStandard(to: 29.97), .ntsc30)
        XCTAssertEqual(FrameRate.nearestStandard(to: 23.976), .ntsc24)
        XCTAssertEqual(FrameRate.nearestStandard(to: 25), .fps25)
        XCTAssertEqual(FrameRate.nearestStandard(to: 48), .fps50)
        XCTAssertEqual(FrameRate.nearestStandard(to: 120), .fps60)
        XCTAssertEqual(FrameRate.nearestStandard(to: 240), .fps60)
        XCTAssertEqual(FrameRate.nearestStandard(to: 10), .ntsc24)
        XCTAssertEqual(FrameRate.nearestStandard(to: .nan), .fps30)
        XCTAssertEqual(FrameRate.nearestStandard(to: 0), .fps30)
    }

    func testFirstVideoSetsRateAndSize() throws {
        var p = Project(name: "New")
        p.addMarker(at: s(1.01), name: "Here")
        let phone = MediaItem(name: "rec", kind: .video, fileName: "rec.mov", duration: s(4), width: 887, height: 1921,
                              frameRate: FrameRate(59_950, 1000), hasAudio: true)
        p.media = [phone]
        XCTAssertTrue(p.matchFirstVideo(phone))
        XCTAssertEqual(p.settings.frameRate, .ntsc60)
        XCTAssertEqual(p.settings.width, 886)
        XCTAssertEqual(p.settings.height, 1920)
        XCTAssertTrue(p.settings.sizeChosen)
        XCTAssertEqual(p.markers[0].time, FrameRate.ntsc60.snap(FrameRate.fps30.snap(s(1.01))))
        let clip = try p.append(media: phone.id, toTrack: p.tracks[0].id)
        XCTAssertEqual(clip.duration, FrameRate.ntsc60.floor(s(4)))
        XCTAssertEqual(p.problems(), [])
        // Only the first: with a clip on the timeline nothing changes.
        let other = MediaItem(name: "b", kind: .video, fileName: "b.mov", duration: s(2), width: 1280, height: 720,
                              frameRate: .fps25)
        p.media.append(other)
        XCTAssertFalse(p.matchFirstVideo(other))
        XCTAssertEqual(p.settings.frameRate, .ntsc60)
    }

    func testNotInsideAnEmptyNestedSequence() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let clip = try p.insert(media: video, inTrack: v1, at: .zero)
        let nested = try p.nest(clipIDs: [clip.id])
        var view = try XCTUnwrap(p.focused(on: try XCTUnwrap(p.clip(nested)).mediaID))
        for t in view.tracks.indices { view.tracks[t].clips = [] }
        let other = MediaItem(name: "b", kind: .video, fileName: "b.mov", duration: s(2), width: 1280, height: 720,
                              frameRate: .fps25)
        XCTAssertFalse(view.matchFirstVideo(other), "the main timeline has clips on the project's frames")
    }

    func testA59_98RecordingIs60() {
        XCTAssertEqual(FrameRate.nearestStandard(to: 59.98), .fps60)
    }

    func testAChosenSizeIsKept() {
        var p = Project(name: "Portrait", settings: ProjectSettings(width: 1080, height: 1920, frameRate: .fps24))
        let item = MediaItem(name: "a", kind: .video, fileName: "a.mov", duration: s(2), width: 3840, height: 2160,
                             frameRate: .fps50)
        XCTAssertTrue(p.matchFirstVideo(item))
        XCTAssertEqual(p.settings.frameRate, .fps50)
        XCTAssertEqual(p.settings.width, 1080)
        XCTAssertEqual(p.settings.height, 1920)
        // Marked unchosen but not the default size (set field by field): kept too.
        var q = Project(name: "Odd")
        q.settings.width = 1280; q.settings.height = 720
        XCTAssertFalse(q.settings.sizeChosen)
        q.matchFirstVideo(item)
        XCTAssertEqual(q.settings.width, 1280)
    }

    func testOnlyVideosChangeTheProject() {
        var (p, _, _, _, _, _) = makeProject()
        let settings = p.settings
        for item in p.media where item.kind != .video { XCTAssertFalse(p.matchFirstVideo(item)) }
        // A video without a known rate or size changes nothing it doesn't know.
        XCTAssertFalse(p.matchFirstVideo(MediaItem(name: "x", kind: .video, fileName: "x.mov", duration: s(1))))
        XCTAssertEqual(p.settings, settings)
    }
}

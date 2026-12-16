@testable import EditorCore
import XCTest

final class ChangeSettingsTests: XCTestCase {
    func testSizeOnlyLeavesTheTimelineAlone() throws {
        var (p, video, _, _, v1, _) = makeProject()
        try p.insert(media: video, inTrack: v1, at: s(1))
        let tracks = p.tracks
        try p.changeSettings(size: (1080, 1920))
        XCTAssertEqual(p.settings.width, 1080)
        XCTAssertEqual(p.settings.height, 1920)
        XCTAssertTrue(p.settings.sizeChosen)
        XCTAssertEqual(p.settings.frameRate, .fps30)
        XCTAssertEqual(p.tracks, tracks)
        XCTAssertThrowsError(try p.changeSettings(size: (0, 1080))) { XCTAssertEqual($0 as? EditError, .outOfRange) }
        XCTAssertThrowsError(try p.changeSettings(size: (1920, -2)))
        XCTAssertEqual(p.settings.width, 1080)
    }

    func testNothingChangesForTheSameSettings() throws {
        var (p, video, _, _, v1, _) = makeProject()
        try p.insert(media: video, inTrack: v1, at: s(1))
        let before = p
        try p.changeSettings(size: (1920, 1080), rate: .fps30)
        XCTAssertEqual(p, before)
        try p.changeSettings()
        XCTAssertEqual(p, before)
    }

    func test30To60KeepsEveryTime() throws {
        var (p, video, audio, _, v1, a1) = makeProject()
        try p.insert(media: video, inTrack: v1, at: s(0))
        try p.insert(media: audio, inTrack: a1, at: s(2))
        p.addMarker(at: s(1.5))
        let before = p
        try p.changeSettings(rate: .fps60)
        XCTAssertEqual(p.settings.frameRate, .fps60)
        // Every 30 fps frame is a 60 fps frame too.
        XCTAssertEqual(p.tracks, before.tracks)
        XCTAssertEqual(p.markers, before.markers)
        XCTAssertEqual(p.problems(), [])
    }

    func testMarksMoveToTheNewFramesToo() throws {
        var (p, video, _, _, v1, _) = makeProject()
        try p.changeSettings(rate: .fps60)
        try p.insert(media: video, inTrack: v1, at: .zero)
        p.setInPoint(FrameRate.fps60.frame)
        p.setOutPoint(s(2) + FrameRate.fps60.frame)
        try p.setSourceOut(video, s(1) + FrameRate.fps60.frame)
        try p.changeSettings(rate: .ntsc30)
        let rate = FrameRate.ntsc30
        for t in [p.inPoint, p.outPoint, p.sourceMarks.first?.outPoint].compactMap({ $0 }) { XCTAssertEqual(t, rate.snap(t)) }
        XCTAssertNotNil(p.outPoint)
        _ = try p.extract()
        XCTAssertEqual(p.problems(), [])
    }

    func testNestedSequencesMoveToTheNewFramesToo() throws {
        var (p, video, _, _, v1, _) = makeProject()
        try p.changeSettings(rate: .fps60)
        let clip = try p.insert(media: video, inTrack: v1, at: s(1))
        // A clip inside starts on a 60 fps frame that isn't one at 30000/1001.
        _ = try p.trimStart(clip.id, to: s(1) + FrameRate.fps60.frame)
        try p.nest(clipIDs: [clip.id])
        try p.changeSettings(size: (1280, 720), rate: .ntsc30)
        XCTAssertEqual(p.problems(), [])
        let inside = try XCTUnwrap(p.nested.first).tracks.flatMap(\.clips)
        XCTAssertFalse(inside.isEmpty)
        for c in inside { XCTAssertEqual(c.start, FrameRate.ntsc30.snap(c.start)) }
        let item = try XCTUnwrap(p.mediaItem(p.nested[0].id))
        XCTAssertEqual([item.width, item.height], [1280, 720])
        XCTAssertEqual(item.frameRate, .ntsc30)
    }

    func testACompoundClipAtTheEndOfItsSequenceStaysOnTheNewFrames() throws {
        var (p, video, _, _, v1, _) = makeProject()
        try p.changeSettings(rate: .fps60)
        let f = FrameRate.fps60.frame
        let clip = try p.insert(media: video, inTrack: v1, at: .zero)
        // The nested sequence is one 60 fps frame longer than a whole number of 30 fps frames…
        _ = try p.trimEnd(clip.id, to: s(2) + f)
        _ = try p.nest(clipIDs: [clip.id])
        let compound = try XCTUnwrap(p.tracks[0].clips.first)
        // …and the compound clip shows only that last frame.
        _ = try p.trimStart(compound.id, to: compound.end - f)
        try p.changeSettings(rate: .fps30)
        let after = try XCTUnwrap(p.tracks[0].clips.first)
        XCTAssertEqual(after.sourceStart, FrameRate.fps30.snap(after.sourceStart))
        XCTAssertEqual(p.problems(), [])
        _ = try p.unnest(after.id)
        XCTAssertEqual(p.problems(), [])
    }

    func test60To30SnapsToTheNewFrames() throws {
        var (p, video, _, _, v1, _) = makeProject()
        p.settings.frameRate = .fps60
        let first = try p.insert(media: video, inTrack: v1, at: .zero)
        // One 60 fps frame shorter than a whole 30 fps frame, then a one-frame clip right after it.
        _ = try p.trimEnd(first.id, to: FrameRate.fps60.time(ofFrame: 61))
        let second = try p.insert(media: video, inTrack: v1, at: FrameRate.fps60.time(ofFrame: 61))
        _ = try p.trimEnd(second.id, to: FrameRate.fps60.time(ofFrame: 62))
        try p.adjust(first.id) { $0.fadeIn = FrameRate.fps60.time(ofFrame: 3) }
        try p.setTransition(second.id, Transition(kind: .crossDissolve, duration: FrameRate.fps60.frame))
        p.addMarker(at: FrameRate.fps60.time(ofFrame: 7))
        try p.changeSettings(rate: .fps30)
        XCTAssertEqual(p.problems(), [])
        let clips = p.tracks[0].clips
        XCTAssertEqual(clips.count, 2)
        let rate = FrameRate.fps30
        for clip in clips {
            XCTAssertEqual(rate.snap(clip.start), clip.start)
            XCTAssertGreaterThanOrEqual(clip.duration, rate.frame)
            XCTAssertEqual(rate.floor(clip.fadeIn), clip.fadeIn)
        }
        XCTAssertLessThanOrEqual(clips[0].end, clips[1].start)
        XCTAssertGreaterThanOrEqual(clips[1].transitionIn?.duration ?? .zero, rate.frame)
        XCTAssertEqual(p.markers[0].time, rate.snap(FrameRate.fps60.time(ofFrame: 7)))
    }

    func testNTSCAndTheEndOfTheMedia() throws {
        var (p, video, _, _, v1, _) = makeProject()
        // The whole 10 s file, at 30 fps.
        try p.insert(media: video, inTrack: v1, at: s(0.5))
        try p.changeSettings(rate: .ntsc30)
        XCTAssertEqual(p.problems(), [])
        let clip = p.tracks[0].clips[0]
        XCTAssertLessThanOrEqual(clip.sourceStart + clip.sourceDuration, s(10) + Time(flicks: 128))
        try p.changeSettings(rate: .ntsc24)
        XCTAssertEqual(p.problems(), [])
        try p.changeSettings(rate: .fps60)
        XCTAssertEqual(p.problems(), [])
    }

    func testFastClipAtTheEndOfItsMedia() throws {
        var (p, video, _, _, v1, _) = makeProject()
        p.settings.frameRate = .fps60
        let clip = try p.insert(media: video, inTrack: v1, at: .zero)
        _ = try p.setSpeed(clip.id, 20)
        try p.changeSettings(rate: .fps24)
        XCTAssertEqual(p.problems(), [])
    }

    func testOneUndoStep() throws {
        var (p, video, _, _, v1, _) = makeProject()
        p.settings.frameRate = .fps60
        try p.insert(media: video, inTrack: v1, at: FrameRate.fps60.time(ofFrame: 1))
        var h = History(p)
        try h.perform("Project settings") { try $0.changeSettings(size: (3840, 2160), rate: .ntsc30) }
        XCTAssertEqual(h.project.settings.width, 3840)
        XCTAssertEqual(h.project.problems(), [])
        h.undo()
        XCTAssertEqual(h.project, p)
    }

    /// Random timelines made at one rate, then moved to another: always sound.
    func testRandomTimelinesStaySound() throws {
        let rates: [FrameRate] = [.fps24, .fps25, .fps30, .fps50, .fps60, .ntsc24, .ntsc30, .ntsc60]
        for seed in 1...60 {
            var dice = RandomEditTests.Dice(state: UInt64(seed))
            var (p, video, audio, image, _, _) = makeProject()
            p.settings.frameRate = rates.randomElement(using: &dice)!
            p.addTrack(.video)
            p.addTrack(.audio)
            for _ in 0..<40 {
                let time = Time(seconds: Double.random(in: 0...60, using: &dice))
                let clip = p.tracks.flatMap(\.clips).randomElement(using: &dice)
                do {
                    switch Int.random(in: 0..<7, using: &dice) {
                    case 0, 1:
                        let track = p.tracks.randomElement(using: &dice)!
                        try p.insert(media: [video, audio, image].randomElement(using: &dice)!, inTrack: track.id,
                                     at: time, mode: [.nearestFree, .ripple, .overwrite].randomElement(using: &dice)!)
                    case 2: if let clip { _ = try p.split(clip.id, at: time) }
                    case 3: if let clip { _ = try p.trimEnd(clip.id, to: time) }
                    case 4: if let clip { _ = try p.setSpeed(clip.id, Double.random(in: 0.1...20, using: &dice)) }
                    case 5:
                        if let clip {
                            try p.setTransition(clip.id, Transition(kind: .crossDissolve,
                                                                    duration: Time(seconds: Double.random(in: 0...3, using: &dice))))
                            try p.adjust(clip.id) { $0.fadeOut = Time(seconds: Double.random(in: 0...3, using: &dice)) }
                        }
                    default: p.addMarker(at: time)
                    }
                } catch {}
            }
            XCTAssertEqual(p.problems(), [], "seed \(seed) before")
            for _ in 0..<3 {
                let rate = rates.randomElement(using: &dice)!
                let clips = p.tracks.map(\.clips.count)
                try p.changeSettings(rate: rate)
                XCTAssertEqual(p.problems(), [], "seed \(seed) to \(rate)")
                XCTAssertEqual(p.tracks.map(\.clips.count), clips, "seed \(seed): no clip lost")
            }
        }
    }
}

final class ProjectSummaryTests: XCTestCase {
    func testMadeFromTheProject() throws {
        var (p, video, audio, _, v1, a1) = makeProject()
        p.name = "Holiday"
        try p.insert(media: video, inTrack: v1, at: .zero, linkSound: false)
        try p.insert(media: audio, inTrack: a1, at: s(1))
        let created = Date(timeIntervalSince1970: 1_700_000_000.25)
        let summary = ProjectSummary(project: p, created: created, modified: created.addingTimeInterval(60))
        XCTAssertEqual(summary.id, p.id)
        XCTAssertEqual(summary.name, "Holiday")
        XCTAssertEqual(summary.duration, p.duration)
        XCTAssertEqual(summary.settings, p.settings)
        XCTAssertEqual(summary.clipCount, 2)
        XCTAssertEqual(summary.projectFormat, Project.currentFormat)
        XCTAssertNil(summary.thumbnailURL)
    }

    func testEncodeAndDecode() throws {
        var (p, video, _, _, v1, _) = makeProject()
        p.settings.frameRate = .ntsc30
        try p.insert(media: video, inTrack: v1, at: .zero)
        var summary = ProjectSummary(project: p, created: Date(timeIntervalSince1970: 1_700_000_000.123),
                                     modified: Date(timeIntervalSince1970: 1_700_000_100.456))
        let data = try SummaryFile.encode(summary)
        let back = try SummaryFile.decode(data)
        XCTAssertEqual(back, summary)
        // The picture's place is never written: it is the device's, and changes between launches.
        summary.thumbnailURL = URL(fileURLWithPath: "/tmp/thumbnail.jpg")
        summary.thumbnailDate = Date()
        XCTAssertFalse(String(decoding: try SummaryFile.encode(summary), as: UTF8.self).contains("thumbnail"))
        XCTAssertNil(try SummaryFile.decode(SummaryFile.encode(summary)).thumbnailURL)
        // Fractions of a second survive: the list is sorted by them.
        XCTAssertEqual(back.modified.timeIntervalSince1970, 1_700_000_100.456, accuracy: 0.0001)
    }

    func testOlderAndNewerFiles() throws {
        // Without the fields added later.
        let old = """
        {"created":1700000000,"duration":0,"format":1,"id":"\(UUID().uuidString)","modified":1700000001,"name":"Old",
         "settings":{"frameRate":{"denominator":1,"numerator":30},"height":1080,"width":1920}}
        """
        let summary = try SummaryFile.decode(Data(old.utf8))
        XCTAssertEqual(summary.name, "Old")
        XCTAssertEqual(summary.clipCount, 0)
        XCTAssertEqual(summary.projectFormat, 1)
        let newer = old.replacingOccurrences(of: "\"format\":1", with: "\"format\":99")
        XCTAssertThrowsError(try SummaryFile.decode(Data(newer.utf8))) {
            XCTAssertEqual($0 as? SummaryFile.Failure, .newerFormat(99))
        }
        XCTAssertThrowsError(try SummaryFile.decode(Data("{}".utf8)))
    }
}

final class LumetriToneTests: XCTestCase {
    func testSectionsSwitchOffWithoutLosingTheirSettings() throws {
        var grade = ColorGrade(lift: ColorWheel(red: 0.3), tone: ColorTone(shadows: 0.5), vignette: GradeVignette(amount: -0.5))
        let plain = try JSONSerialization.jsonObject(with: try JSONEncoder().encode(grade)) as! [String: Any]
        XCTAssertNil(plain["off"])
        XCTAssertEqual(grade.active, grade)
        grade.off = [.vignette, .wheels, .vignette]
        let c = grade.clamped()
        XCTAssertEqual(c.off, [.wheels, .vignette])
        XCTAssertFalse(c.isOn(.wheels)); XCTAssertTrue(c.isOn(.tone))
        XCTAssertEqual(c.active, ColorGrade(tone: ColorTone(shadows: 0.5)))
        XCTAssertEqual(c.lift.red, 0.3)
        // Old files have no list; a section name from a newer version is dropped, the order is fixed.
        let json = #"{"curves":{},"lift":{"red":0,"green":0,"blue":0,"luma":0},"gamma":{"red":0,"green":0,"blue":0,"luma":0},"gain":{"red":0,"green":0,"blue":0,"luma":0},"off":["vignette","future","tone"]}"#
        let decoded = try JSONDecoder().decode(ColorGrade.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.off, [.tone, .vignette])
        XCTAssertFalse(decoded.isIdentity)
        let color = ColorAdjustment(grade: ColorGrade(tone: ColorTone(shadows: 1), off: [.tone]))
        XCTAssertEqual(color.applyGrade(SIMD3(repeating: 0.2)), SIMD3(repeating: 0.2))
    }

    func testWrittenOnlyWhenSetAndKeptInRange() throws {
        var grade = ColorGrade()
        let plain = try JSONSerialization.jsonObject(with: try JSONEncoder().encode(grade)) as! [String: Any]
        XCTAssertNil(plain["tone"]); XCTAssertNil(plain["creative"]); XCTAssertNil(plain["vignette"])
        grade.tone = ColorTone(highlights: 4, shadows: -0.5, whites: .nan, blacks: -2)
        grade.creative = CreativeLook(vibrance: 2, fadedFilm: -1, shadowTintHue: -30, shadowTintAmount: 3)
        grade.vignette = GradeVignette(amount: -3, midpoint: 2, roundness: 0.5, feather: -1)
        XCTAssertFalse(grade.isIdentity)
        let c = grade.clamped()
        XCTAssertEqual(c.tone, ColorTone(highlights: 1, shadows: -0.5, whites: 0, blacks: -1))
        XCTAssertEqual([c.creative.vibrance, c.creative.fadedFilm, c.creative.shadowTintHue, c.creative.shadowTintAmount], [1, 0, 330, 1])
        XCTAssertEqual(c.vignette, GradeVignette(amount: -1, midpoint: 1, roundness: 0.5, feather: 0))
        let back = try JSONDecoder().decode(ColorGrade.self, from: try JSONEncoder().encode(c))
        XCTAssertEqual(back, c)
        // A tint's hue alone changes nothing.
        XCTAssertTrue(CreativeLook(shadowTintHue: 200, tintBalance: 0.5).isIdentity)
    }

    func testToneCreativeAndVignette() {
        let grey = SIMD3<Double>(repeating: 0.2), light = SIMD3<Double>(repeating: 0.9)
        // Shadows lift the dark grey more than the light one; the colour stays grey.
        let lifted = ColorTone(shadows: 1).apply(grey)
        XCTAssertGreaterThan(lifted.x, 0.2)
        XCTAssertEqual(lifted.x, lifted.z)
        XCTAssertGreaterThan(lifted.x - 0.2, ColorTone(shadows: 1).apply(light).x - 0.9)
        XCTAssertEqual(ColorTone().apply(grey), grey)
        // Vibrance grows a dull colour more than a vivid one.
        let dull = SIMD3<Double>(0.5, 0.45, 0.4), vivid = SIMD3<Double>(0.9, 0.1, 0.1)
        let v = CreativeLook(vibrance: 1)
        XCTAssertGreaterThan(hsvOf(v.apply(dull)).s / hsvOf(dull).s, hsvOf(v.apply(vivid)).s / hsvOf(vivid).s)
        // Faded film lifts black.
        XCTAssertEqual(CreativeLook(fadedFilm: 1).apply(SIMD3(repeating: 0)).x, 0.12, accuracy: 1e-12)
        // A blue shadow tint makes a dark grey bluer.
        let tinted = CreativeLook(shadowTintHue: 240, shadowTintAmount: 1).apply(grey)
        XCTAssertGreaterThan(tinted.z, tinted.x)
        // The vignette: nothing in the middle, all of it in the corners.
        let vig = GradeVignette(amount: -1)
        XCTAssertEqual(vig.strength(x: 0, y: 0, aspect: 16.0 / 9), 0)
        XCTAssertEqual(vig.strength(x: 0.5, y: 0.5, aspect: 16.0 / 9), 1)
        XCTAssertEqual(vig.apply(light, x: 0.5, y: 0.5, aspect: 16.0 / 9), SIMD3(repeating: 0))
    }
}

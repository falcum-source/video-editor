import XCTest
@testable import EditorCore

/// Clips of the 10 s video on V1 (start, length, media start, in seconds), each linked to its sound on A1 when
/// `linked`.
func strip(_ specs: [(Double, Double, Double)], linked: Bool = true, rate: FrameRate = .fps30)
    -> (Project, ids: [UUID], sounds: [UUID]) {
    var (p, video, _, _, _, _) = makeProject()
    p.settings.frameRate = rate
    var ids: [UUID] = [], sounds: [UUID] = []
    for (start, length, source) in specs {
        let link: UUID? = linked ? UUID() : nil
        let clip = Clip(mediaID: video, start: rate.snap(s(start)), duration: rate.snap(s(length)),
                        sourceStart: s(source), linkID: link)
        p.tracks[0].clips.append(clip)
        ids.append(clip.id)
        if linked {
            var sound = clip
            sound.id = UUID()
            p.tracks[1].clips.append(sound)
            sounds.append(sound.id)
        }
    }
    return (p, ids, sounds)
}

final class TrimToolTests: XCTestCase {
    func range(_ p: Project, _ id: UUID) -> (Double, Double, Double) {
        let c = p.clip(id)!
        return ((c.start.seconds * 1000).rounded() / 1000, (c.end.seconds * 1000).rounded() / 1000,
                (c.sourceStart.seconds * 1000).rounded() / 1000)
    }

    func assertSound(_ p: Project, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(p.problems(), [], file: file, line: line)
    }

    // MARK: Roll

    func testRollMovesTheCutOnBothTracks() throws {
        var (p, ids, sounds) = strip([(0, 6, 2), (6, 6, 1)])
        let (left, right) = try p.roll(ids[0], to: s(7))
        XCTAssertEqual(left.end, s(7))
        XCTAssertEqual(right.start, s(7))
        XCTAssertTrue(range(p, ids[0]) == (0, 7, 2))
        XCTAssertTrue(range(p, ids[1]) == (7, 12, 2))
        // The sound clips rolled the same way.
        XCTAssertTrue(range(p, sounds[0]) == (0, 7, 2))
        XCTAssertTrue(range(p, sounds[1]) == (7, 12, 2))
        assertSound(p)
    }

    func testRollStopsAtTheMediaAndThenRefuses() throws {
        var (p, ids, _) = strip([(0, 6, 2), (6, 6, 1)])
        // The left clip has 8 s of media from its start: the cut can't go past 8.
        try p.roll(ids[0], to: s(9.5))
        XCTAssertTrue(range(p, ids[0]) == (0, 8, 2))
        XCTAssertThrowsError(try p.roll(ids[0], to: s(9))) { XCTAssertEqual($0 as? EditError, .noRoom) }
        // The right clip started 1 s into its media, now 3 s: the cut can go back to 5.
        try p.roll(ids[0], to: s(1))
        XCTAssertTrue(range(p, ids[0]) == (0, 5, 2))
        XCTAssertTrue(range(p, ids[1]) == (5, 12, 0))
        XCTAssertThrowsError(try p.roll(ids[0], to: s(4))) { XCTAssertEqual($0 as? EditError, .noRoom) }
        assertSound(p)
    }

    func testRollKeepsAFrame() throws {
        var (p, ids, _) = strip([(0, 2, 0), (2, 2, 0)], linked: false)
        try p.roll(ids[0], to: s(10))
        XCTAssertEqual(p.clip(ids[1])!.duration, p.settings.frameRate.frame)
        XCTAssertEqual(p.clip(ids[0])!.end, s(4) - p.settings.frameRate.frame)
        assertSound(p)
    }

    func testRollNeedsTouchingClipsAndUnlockedTracks() throws {
        var (p, ids, _) = strip([(0, 4, 0), (5, 4, 0)])
        XCTAssertThrowsError(try p.roll(ids[0], to: s(4.5))) { XCTAssertEqual($0 as? EditError, .noEditPoint) }
        XCTAssertThrowsError(try p.roll(ids[1], to: s(8))) { XCTAssertEqual($0 as? EditError, .noEditPoint) }
        var (q, qids, _) = strip([(0, 4, 0), (4, 4, 2)])
        q.tracks[1].locked = true
        let before = q
        XCTAssertThrowsError(try q.roll(qids[0], to: s(3))) { XCTAssertEqual($0 as? EditError, .trackLocked) }
        XCTAssertEqual(q, before)
    }

    func testRollOnNtscStaysOnFrames() throws {
        var (p, ids, _) = strip([(0, 3, 1), (3, 3, 2)], rate: .ntsc30)
        try p.roll(ids[0], to: s(3.7))
        let rate = p.settings.frameRate
        XCTAssertEqual(p.clip(ids[0])!.end, rate.snap(s(3.7)))
        XCTAssertEqual(p.clip(ids[1])!.start, rate.snap(s(3.7)))
        assertSound(p)
    }

    // MARK: Slip

    func testSlipMovesTheMediaUnderTheClip() throws {
        var (p, ids, sounds) = strip([(1, 6, 2)])
        let clip = try p.slip(ids[0], by: s(1.5))
        XCTAssertEqual(clip.range, TimeRange(start: s(1), duration: s(6)))
        XCTAssertEqual(clip.sourceStart, s(3.5))
        XCTAssertEqual(p.clip(sounds[0])!.sourceStart, s(3.5))
        // Only 0.5 s of media is left after it: as far as that, then no more.
        try p.slip(ids[0], by: s(3))
        XCTAssertEqual(p.clip(ids[0])!.sourceStart, s(4))
        XCTAssertThrowsError(try p.slip(ids[0], by: s(1))) { XCTAssertEqual($0 as? EditError, .noRoom) }
        try p.slip(ids[0], toSourceStart: s(-3))
        XCTAssertEqual(p.clip(ids[0])!.sourceStart, .zero)
        XCTAssertThrowsError(try p.slip(ids[0], by: s(-1))) { XCTAssertEqual($0 as? EditError, .noRoom) }
        assertSound(p)
    }

    func testSlipWithSpeedMovesMediaTimesSpeed() throws {
        var (p, ids, _) = strip([(0, 2, 1)], linked: false)
        _ = try p.setSpeed(ids[0], 2)   // 1 s long, plays 1…3
        try p.slip(ids[0], by: s(1))
        XCTAssertEqual(p.clip(ids[0])!.sourceStart, s(3))
        assertSound(p)
    }

    func testSlipRefusesAPicture() throws {
        var (p, _, _, image, v1, _) = makeProject()
        let still = try p.insert(media: image, inTrack: v1, at: .zero)
        XCTAssertThrowsError(try p.slip(still.id, by: s(1))) { XCTAssertEqual($0 as? EditError, .noRoom) }
    }

    // MARK: Slide

    func testSlideTrimsTheNeighbours() throws {
        var (p, ids, sounds) = strip([(0, 4, 0), (4, 4, 0), (8, 4, 2)])
        let clip = try p.slide(ids[1], by: s(2))
        XCTAssertEqual(clip.range, TimeRange(start: s(6), duration: s(4)))
        XCTAssertEqual(clip.sourceStart, .zero)
        XCTAssertTrue(range(p, ids[0]) == (0, 6, 0))
        XCTAssertTrue(range(p, ids[2]) == (10, 12, 4))
        XCTAssertTrue(range(p, sounds[1]) == (6, 10, 0))
        XCTAssertTrue(range(p, sounds[2]) == (10, 12, 4))
        // Back: the right clip can only go 4 s earlier in its media, to 6 − 4 = 2.
        try p.slide(ids[1], toStart: s(0.5))
        XCTAssertTrue(range(p, ids[0]) == (0, 2, 0))
        XCTAssertTrue(range(p, ids[1]) == (2, 6, 0))
        XCTAssertTrue(range(p, ids[2]) == (6, 12, 0))
        XCTAssertThrowsError(try p.slide(ids[1], by: s(-1))) { XCTAssertEqual($0 as? EditError, .noRoom) }
        assertSound(p)
    }

    func testSlideIntoAGap() throws {
        var (p, ids, _) = strip([(0, 2, 0), (5, 2, 0)], linked: false)
        try p.slide(ids[1], by: s(-10))   // up to the clip before it
        XCTAssertTrue(range(p, ids[1]) == (2, 4, 0))
        XCTAssertTrue(range(p, ids[0]) == (0, 2, 0))
        // Now it touches the clip before: sliding later makes that one longer.
        try p.slide(ids[1], by: s(1))
        XCTAssertTrue(range(p, ids[0]) == (0, 3, 0))
        XCTAssertTrue(range(p, ids[1]) == (3, 5, 0))
        assertSound(p)
    }

    func testSlideRefusesLockedNeighbour() throws {
        var (p, ids, _) = strip([(0, 4, 0), (4, 4, 0)])
        p.tracks[1].locked = true
        XCTAssertThrowsError(try p.slide(ids[1], by: s(1))) { XCTAssertEqual($0 as? EditError, .trackLocked) }
    }

    // MARK: Ripple trims

    func testRippleTrimStartKeepsTheClipsPlace() throws {
        var (p, ids, sounds) = strip([(0, 4, 2), (4, 4, 0)])
        var clip = try p.rippleTrimStart(ids[0], to: s(1))
        XCTAssertTrue(range(p, ids[0]) == (0, 3, 3))
        XCTAssertTrue(range(p, ids[1]) == (3, 7, 0))
        XCTAssertTrue(range(p, sounds[1]) == (3, 7, 0))
        // Dragged before its start: it gains the media before it, up to the start of the file.
        clip = try p.rippleTrimStart(ids[0], to: s(-5))
        XCTAssertEqual(clip.sourceStart, .zero)
        XCTAssertTrue(range(p, ids[0]) == (0, 6, 0))
        XCTAssertTrue(range(p, ids[1]) == (6, 10, 0))
        XCTAssertThrowsError(try p.rippleTrimStart(ids[0], to: s(-1))) { XCTAssertEqual($0 as? EditError, .noRoom) }
        assertSound(p)
    }

    func testRippleTrimEndRefusesWhenOutOfMedia() throws {
        var (p, ids, sounds) = strip([(0, 4, 6), (4, 4, 0)])
        try p.rippleTrimEnd(ids[0], to: s(3))
        XCTAssertTrue(range(p, ids[1]) == (3, 7, 0))
        XCTAssertTrue(range(p, sounds[1]) == (3, 7, 0))
        try p.rippleTrimEnd(ids[0], to: s(9))   // 4 s of media from 6
        XCTAssertTrue(range(p, ids[0]) == (0, 4, 6))
        XCTAssertTrue(range(p, ids[1]) == (4, 8, 0))
        XCTAssertThrowsError(try p.rippleTrimEnd(ids[0], to: s(5))) { XCTAssertEqual($0 as? EditError, .noRoom) }
        assertSound(p)
    }

    func testRippleDeleteExists() throws {
        var (p, ids, sounds) = strip([(0, 4, 0), (4, 4, 0)])
        try p.remove(ids[0], ripple: true)
        XCTAssertTrue(range(p, ids[1]) == (0, 4, 0))
        XCTAssertTrue(range(p, sounds[1]) == (0, 4, 0))
        assertSound(p)
    }

    // MARK: Edit points

    func testEditPoints() {
        let (p, _, _) = strip([(1, 2, 0), (5, 2, 0)])
        XCTAssertEqual(p.editPoints(), [.zero, s(1), s(3), s(5), s(7)])
        XCTAssertEqual(p.editPoint(.next, from: s(3)), s(5))
        XCTAssertEqual(p.editPoint(.previous, from: s(3)), s(1))
        XCTAssertEqual(p.editPoint(.previous, from: .zero), nil)
        XCTAssertEqual(p.editPoint(.next, from: s(7)), nil)
    }

    // MARK: Shuttle

    func testShuttleRates() {
        var r = 0.0
        var seen: [Double] = []
        for _ in 0..<5 { r = Shuttle.rate(after: r, pressing: .forward); seen.append(r) }
        XCTAssertEqual(seen, [1, 2, 4, 8, 8])
        r = Shuttle.rate(after: r, pressing: .backward)
        XCTAssertEqual(r, -1)
        r = Shuttle.rate(after: r, pressing: .backward)
        XCTAssertEqual(r, -2)
        XCTAssertEqual(Shuttle.rate(after: r, pressing: .forward), 1)
        XCTAssertEqual(Shuttle.rate(after: r, pressing: .stop), 0)
        XCTAssertEqual(Shuttle.rate(after: .nan, pressing: .backward), -1)
    }
}

/// The pro edits, for the random-edit test.
enum ProEdits {
    static func random<G: RandomNumberGenerator>(_ p: inout Project, clip: Clip?, time: Time, dice: inout G) throws {
        switch Int.random(in: 0..<9, using: &dice) {
        case 0: if let clip { try p.roll(clip.id, to: time) }
        case 1: if let clip { try p.slip(clip.id, by: Time(seconds: Double.random(in: -6...6, using: &dice))) }
        case 2: if let clip { try p.slide(clip.id, by: Time(seconds: Double.random(in: -6...6, using: &dice))) }
        case 3: if let clip { try p.rippleTrimStart(clip.id, to: time) }
        case 4: if let clip { try p.rippleTrimEnd(clip.id, to: time) }
        case 5:
            if Bool.random(using: &dice) { p.setInPoint(time) } else { p.setOutPoint(time) }
            if Int.random(in: 0..<4, using: &dice) == 0 { p.clearInOut() }
        case 6:
            let tracks: [UUID]? = Bool.random(using: &dice) ? nil : [p.tracks.randomElement(using: &dice)!.id]
            if Bool.random(using: &dice) { try p.lift(tracks: tracks) } else { try p.extract(tracks: tracks) }
        case 7:
            let item = p.media.randomElement(using: &dice)!
            if Bool.random(using: &dice) {
                try p.setSourceIn(item.id, Time(seconds: Double.random(in: -1...12, using: &dice)))
            } else {
                try p.setSourceOut(item.id, Time(seconds: Double.random(in: -1...12, using: &dice)))
            }
        default:
            let item = p.media.randomElement(using: &dice)!
            let video = Bool.random(using: &dice) ? p.tracks.randomElement(using: &dice)?.id : nil
            let audio = Bool.random(using: &dice) ? p.tracks.randomElement(using: &dice)?.id : nil
            try p.sourceEdit(media: item.id, mode: Bool.random(using: &dice) ? .insert : .overwrite, at: time,
                             videoTrack: video, audioTrack: audio, fitToFill: Int.random(in: 0..<4, using: &dice) == 0)
        }
    }
}

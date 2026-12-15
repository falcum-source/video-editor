import XCTest
@testable import EditorCore

/// A video's picture and sound as two linked clips (Links.swift).
final class LinkTests: XCTestCase {
    /// The clip and its linked clips, as (track index, range).
    func layout(_ p: Project, _ id: UUID) -> [(Int, TimeRange)] {
        p.linkedClips(of: id).map { (p.locate($0.id)!.track, $0.range) }
    }

    func assertInStep(_ p: Project, _ id: UUID, count: Int, file: StaticString = #filePath, line: UInt = #line) {
        let group = p.linkedClips(of: id)
        XCTAssertEqual(group.count, count, file: file, line: line)
        XCTAssertTrue(group.allSatisfy { $0.range == group[0].range && $0.sourceStart == group[0].sourceStart && $0.speed == group[0].speed },
                      file: file, line: line)
        XCTAssertEqual(p.problems(), [], file: file, line: line)
    }

    func testInsertPutsTheSoundOnAnAudioTrack() throws {
        var (p, video, _, image, v1, _) = makeProject()
        let picture = try p.insert(media: video, inTrack: v1, at: s(2))
        let group = p.linkedClips(of: picture.id)
        XCTAssertEqual(group.count, 2)
        let sound = group[1]
        XCTAssertEqual(p.locate(sound.id)!.track, 1)
        XCTAssertEqual(sound.range, TimeRange(start: s(2), duration: s(10)))
        XCTAssertNotNil(picture.linkID)
        XCTAssertEqual(sound.linkID, picture.linkID)
        XCTAssertEqual(p.linkedSound(of: picture)?.id, sound.id)
        XCTAssertFalse(p.playsOwnSound(picture))
        XCTAssertTrue(p.playsOwnSound(sound))
        XCTAssertEqual(p.linkedClips(of: sound.id).map(\.id), [sound.id, picture.id])
        XCTAssertEqual(p.problems(), [])
        // A picture has no sound to link; nor has a clip placed with linkSound false.
        let still = try p.append(media: image, toTrack: v1)
        XCTAssertNil(still.linkID)
        let alone = try p.append(media: video, toTrack: v1, linkSound: false)
        XCTAssertNil(alone.linkID)
        XCTAssertTrue(p.playsOwnSound(alone))
        XCTAssertEqual(p.tracks[1].clips.count, 1)
        XCTAssertEqual(p.linkedClips(of: UUID()), [])
        XCTAssertEqual(p.problems(), [])
    }

    func testSilentVideoGetsNoSoundClip() throws {
        var (p, _, _, _, v1, _) = makeProject()
        let silent = MediaItem(name: "silent", kind: .video, fileName: "s.mov", duration: s(4), hasAudio: false)
        p.media.append(silent)
        let clip = try p.insert(media: silent.id, inTrack: v1, at: .zero)
        XCTAssertNil(clip.linkID)
        XCTAssertTrue(p.tracks[1].clips.isEmpty)
    }

    func testBusyOrLockedAudioTrackGetsANewOne() throws {
        var (p, video, audio, _, v1, a1) = makeProject()
        try p.insert(media: audio, inTrack: a1, at: s(5))           // A1 5–65
        let picture = try p.insert(media: video, inTrack: v1, at: .zero)
        XCTAssertEqual(p.tracks.map(\.name), ["V1", "A1", "A2"])
        XCTAssertEqual(layout(p, picture.id).map(\.0), [0, 2])
        // A1 and A2 locked: the next one goes on a new A3.
        p.tracks[1].locked = true
        p.tracks[2].locked = true
        let next = try p.insert(media: video, inTrack: v1, at: s(100))
        XCTAssertEqual(p.tracks.map(\.name), ["V1", "A1", "A2", "A3"])
        XCTAssertEqual(layout(p, next.id).map(\.0), [0, 3])
        XCTAssertEqual(p.problems(), [])
    }

    func testTheSoundFollowsWherePictureGoes() throws {
        var (p, video, _, image, v1, _) = makeProject()
        try p.insert(media: image, inTrack: v1, at: .zero)            // V1 0–5
        let picture = try p.insert(media: video, inTrack: v1, at: s(1))
        XCTAssertEqual(picture.start, s(5))
        XCTAssertEqual(layout(p, picture.id).map(\.1), [picture.range, picture.range])
        assertInStep(p, picture.id, count: 2)
    }

    func testRippleInsertPushesBothTracks() throws {
        var (p, video, _, image, v1, _) = makeProject()
        let first = try p.insert(media: video, inTrack: v1, at: .zero)        // V1 + A1 0–10
        let firstLink = first.linkID
        let middle = try p.insert(media: video, inTrack: v1, at: s(4), mode: .ripple)
        XCTAssertEqual(middle.range, TimeRange(start: s(4), duration: s(10)))
        assertInStep(p, middle.id, count: 2)
        // The first pair was cut at 4 on both tracks; its second halves moved to 14 and are linked to each other.
        XCTAssertEqual(p.tracks[0].clips.map(\.start), [.zero, s(4), s(14)])
        XCTAssertEqual(p.tracks[1].clips.map(\.start), [.zero, s(4), s(14)])
        let right = p.tracks[0].clips[2]
        XCTAssertNotNil(right.linkID)
        XCTAssertNotEqual(right.linkID, firstLink)
        assertInStep(p, right.id, count: 2)
        assertInStep(p, first.id, count: 2)
        XCTAssertEqual(p.linkedSound(of: right)?.sourceStart, s(4))

        // A picture rippled in on V1 pushes the linked sounds on A1 along too.
        var q = p
        let still = try q.insert(media: image, inTrack: v1, at: s(24), mode: .ripple)
        XCTAssertEqual(still.start, s(24))
        XCTAssertEqual(q.tracks[1].clips.last!.start, s(14))         // before the point: stays
        try q.remove(still.id)
        let later = try q.insert(media: image, inTrack: v1, at: s(2), mode: .ripple)
        XCTAssertEqual(later.duration, s(5))
        XCTAssertEqual(q.tracks[1].clips.map(\.start), [.zero, s(2 + 5), s(4 + 5), s(14 + 5)])
        XCTAssertEqual(q.problems(), [])
    }

    func testOverwrite() throws {
        var (p, video, _, image, v1, _) = makeProject()
        let old = try p.insert(media: video, inTrack: v1, at: .zero)            // 0–10 on V1 and A1
        // A video over it: both tracks are cut the same way, and what is left stays linked.
        let new = try p.insert(media: video, inTrack: v1, at: s(2), mode: .overwrite)
        XCTAssertEqual(p.tracks[0].clips.map(\.range), [TimeRange(start: .zero, duration: s(2)), new.range])
        XCTAssertEqual(p.tracks[1].clips.map(\.range), [TimeRange(start: .zero, duration: s(2)), new.range])
        assertInStep(p, old.id, count: 2)
        assertInStep(p, new.id, count: 2)
        // A picture over the new video's picture only: that pair comes apart, its sound plays on, the video is silent.
        let still = try p.insert(media: image, inTrack: v1, at: s(4), mode: .overwrite)
        XCTAssertEqual(still.range, TimeRange(start: s(4), duration: s(5)))
        XCTAssertNil(p.clip(new.id)!.linkID)
        XCTAssertTrue(p.clip(new.id)!.muted)
        XCTAssertEqual(p.tracks[1].clips.map(\.range), [TimeRange(start: .zero, duration: s(2)), new.range])
        XCTAssertTrue(p.tracks[1].clips.allSatisfy { $0.linkID == nil || $0.linkID == old.linkID })
        XCTAssertEqual(p.problems(), [])
    }

    func testMove() throws {
        var (p, video, audio, _, v1, a1) = makeProject()
        let picture = try p.insert(media: video, inTrack: v1, at: .zero)
        let sound = p.linkedSound(of: picture)!
        // Along the timeline: both move.
        try p.move(picture.id, toTrack: v1, start: s(20))
        XCTAssertEqual(layout(p, picture.id).map(\.1.start), [s(20), s(20)])
        // To another video track: only the picture changes track.
        let v2 = p.addTrack(.video)
        try p.move(picture.id, toTrack: v2, start: s(30))
        XCTAssertEqual(layout(p, picture.id).map(\.0), [1, 2])
        XCTAssertEqual(p.clip(sound.id)!.start, s(30))
        // The sound dragged: the picture follows.
        try p.move(sound.id, toTrack: a1, start: s(1))
        XCTAssertEqual(p.clip(picture.id)!.start, s(1))
        // Nearest place free on both tracks: A1 has a song at 15–75, V2 is free; the pair can't go to 20.
        try p.insert(media: audio, inTrack: a1, at: s(15))
        try p.move(picture.id, toTrack: v2, start: s(20))
        XCTAssertEqual(p.clip(picture.id)!.start, s(5))
        assertInStep(p, picture.id, count: 2)
        // With ripple, both tracks make room.
        try p.move(picture.id, toTrack: v2, start: s(15), mode: .ripple)
        XCTAssertEqual(p.clip(picture.id)!.start, s(15))
        XCTAssertEqual(p.tracks[2].clips.last!.start, s(25))
        assertInStep(p, picture.id, count: 2)
    }

    func testMoveOntoAPartnersTrackIsRefused() throws {
        var (p, _, audio, _, _, a1) = makeProject()
        let a2 = p.addTrack(.audio)
        let one = try p.insert(media: audio, inTrack: a1, at: .zero)
        let two = try p.insert(media: audio, inTrack: a2, at: .zero)
        try p.link([one.id, two.id])
        let before = p
        XCTAssertThrowsError(try p.move(one.id, toTrack: a2, start: s(100))) {
            XCTAssertEqual($0 as? EditError, .linkedClipInTheWay)
        }
        XCTAssertEqual(p, before)
    }

    func testTrims() throws {
        var (p, video, audio, _, v1, a1) = makeProject()
        let picture = try p.insert(media: video, inTrack: v1, at: s(2))       // 2–12
        try p.trimStart(picture.id, to: s(4))
        assertInStep(p, picture.id, count: 2)
        XCTAssertEqual(p.linkedSound(of: p.clip(picture.id)!)!.sourceStart, s(2))
        // The right edge stops at a clip on the sound's track.
        try p.insert(media: audio, inTrack: a1, at: s(10))                     // A1 12–72 (nearest free)
        let sound = p.linkedSound(of: p.clip(picture.id)!)!
        try p.trimEnd(sound.id, to: s(8))
        XCTAssertEqual(p.clip(picture.id)!.end, s(8))
        try p.trimEnd(picture.id, to: s(20))
        XCTAssertEqual(p.clip(picture.id)!.end, s(12))
        assertInStep(p, picture.id, count: 2)
        // A ripple trim moves both tracks along.
        try p.trimEnd(picture.id, to: s(9), ripple: true)
        XCTAssertEqual(p.tracks[1].clips.last!.start, s(9))
        assertInStep(p, picture.id, count: 2)
        // The left edge stops at the start of the media for both.
        try p.trimStart(picture.id, to: .zero)
        XCTAssertEqual(p.clip(picture.id)!.start, s(2))
        assertInStep(p, picture.id, count: 2)
    }

    func testSplitAndSplitAll() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let picture = try p.insert(media: video, inTrack: v1, at: .zero)
        let halves = try p.split(picture.id, at: s(4))
        assertInStep(p, halves.left, count: 2)
        assertInStep(p, halves.right, count: 2)
        XCTAssertNotEqual(p.clip(halves.left)!.linkID, p.clip(halves.right)!.linkID)
        XCTAssertEqual(p.tracks[1].clips.map(\.start), [.zero, s(4)])
        p.splitAll(at: s(7))
        XCTAssertEqual(p.tracks[0].clips.map(\.start), [.zero, s(4), s(7)])
        XCTAssertEqual(p.tracks[1].clips.map(\.start), [.zero, s(4), s(7)])
        assertInStep(p, p.tracks[0].clips[2].id, count: 2)
        // A clip linked to one on a locked track isn't cut.
        p.tracks[1].locked = true
        XCTAssertThrowsError(try p.split(halves.left, at: s(2))) { XCTAssertEqual($0 as? EditError, .trackLocked) }
        p.splitAll(at: s(2))
        XCTAssertEqual(p.tracks[0].clips.count, 3)
        XCTAssertEqual(p.problems(), [])
    }

    func testRemoveAndRippleDelete() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let a = try p.append(media: video, toTrack: v1)       // 0–10
        let b = try p.append(media: video, toTrack: v1)       // 10–20
        try p.trimEnd(a.id, to: s(4), ripple: true)           // a 0–4, b 4–14 on both tracks
        XCTAssertEqual(p.tracks[1].clips.map(\.start), [.zero, s(4)])
        try p.remove(a.id, ripple: true)
        XCTAssertEqual(p.tracks[0].clips.map(\.id), [b.id])
        XCTAssertEqual(layout(p, b.id).map(\.1.start), [.zero, .zero])
        assertInStep(p, b.id, count: 2)
        try p.remove(p.linkedSound(of: p.clip(b.id)!)!.id)
        XCTAssertTrue(p.isEmpty)
    }

    func testRippleBlockedOnAPartnersTrack() throws {
        var (p, video, _, image, v1, _) = makeProject()
        let v2 = p.addTrack(.video)
        let a = try p.insert(media: image, inTrack: v1, at: .zero)            // V1 0–5, a picture
        let b = try p.insert(media: video, inTrack: v1, at: s(5))             // V1 5–15, sound on A1
        try p.insert(media: video, inTrack: v2, at: .zero)                    // V2 0–10, sound on A2 (A1 is taken)
        // Closing the gap after `a` would move b's sound on A1 into... nothing: A1 is free before it.
        var q = p
        try q.remove(a.id, ripple: true)
        assertInStep(q, b.id, count: 2)
        XCTAssertEqual(q.clip(b.id)!.start, .zero)
        // Put something on A1 before b's sound: now the ripple can't be done, and nothing changes.
        let a1 = p.tracks[2].id
        let blocker = MediaItem(name: "fx", kind: .audio, fileName: "fx.wav", duration: s(1), hasAudio: true)
        p.media.append(blocker)
        try p.insert(media: blocker.id, inTrack: a1, at: s(1))
        let before = p
        XCTAssertThrowsError(try p.remove(a.id, ripple: true)) { XCTAssertEqual($0 as? EditError, .linkedClipInTheWay) }
        XCTAssertEqual(p, before)
        // A locked partner track stops it too.
        p.tracks[2].locked = true
        XCTAssertThrowsError(try p.remove(b.id)) { XCTAssertEqual($0 as? EditError, .trackLocked) }
        XCTAssertThrowsError(try p.trimEnd(b.id, to: s(6))) { XCTAssertEqual($0 as? EditError, .trackLocked) }
        XCTAssertThrowsError(try p.move(b.id, toTrack: v1, start: s(30))) { XCTAssertEqual($0 as? EditError, .trackLocked) }
        XCTAssertEqual(p, before.with { $0.tracks[2].locked = true })
    }

    func testSpeedAndDuplicate() throws {
        var (p, video, audio, _, v1, a1) = makeProject()
        let picture = try p.insert(media: video, inTrack: v1, at: .zero)
        let song = try p.insert(media: audio, inTrack: a1, at: s(10))         // right after the sound
        try p.setSpeed(picture.id, 0.5)
        XCTAssertEqual(p.clip(picture.id)!.duration, s(20))
        assertInStep(p, picture.id, count: 2)
        XCTAssertEqual(p.clip(song.id)!.start, s(20))
        let copy = try p.duplicate(picture.id)
        XCTAssertEqual(copy.start, s(20))
        assertInStep(p, copy.id, count: 2)
        XCTAssertNotEqual(copy.linkID, picture.linkID)
        XCTAssertEqual(p.clip(song.id)!.start, s(40))
        XCTAssertEqual(p.problems(), [])
    }

    func testUnlinkAndLink() throws {
        var (p, video, audio, _, v1, a1) = makeProject()
        let picture = try p.insert(media: video, inTrack: v1, at: .zero)
        let sound = p.linkedSound(of: picture)!
        try p.adjust(picture.id) { $0.linkID = nil; $0.opacity = 0.5 }      // links don't change this way
        XCTAssertEqual(p.clip(picture.id)!.linkID, sound.linkID)
        // An audio effect goes on the sound clip.
        XCTAssertThrowsError(try p.addAudioEffect(.equalizer, to: picture.id)) { XCTAssertEqual($0 as? EditError, .noSound) }
        try p.addAudioEffect(.equalizer, to: sound.id)

        try p.unlink(sound.id)
        XCTAssertNil(p.clip(picture.id)!.linkID)
        XCTAssertNil(p.clip(sound.id)!.linkID)
        XCTAssertTrue(p.clip(picture.id)!.muted)            // the sound isn't heard twice
        XCTAssertFalse(p.clip(sound.id)!.muted)
        XCTAssertEqual(p.linkedClips(of: picture.id).map(\.id), [picture.id])
        try p.unlink(picture.id)                            // not linked: nothing happens
        // Apart, they move on their own; back together, they can be linked again.
        try p.move(sound.id, toTrack: a1, start: s(1))
        XCTAssertThrowsError(try p.link([picture.id, sound.id])) { XCTAssertEqual($0 as? EditError, .notLinkable) }
        try p.move(sound.id, toTrack: a1, start: .zero)
        let link = try p.link([picture.id, sound.id])
        XCTAssertEqual(p.clip(picture.id)!.linkID, link)
        XCTAssertFalse(p.playsOwnSound(p.clip(picture.id)!))
        // A third clip joins the group; two on one track or the same media out of sync can't.
        let a2 = p.addTrack(.audio)
        let song = try p.insert(media: audio, inTrack: a2, at: .zero)
        try p.trimEnd(song.id, to: s(10))
        try p.link([song.id, picture.id])
        XCTAssertEqual(p.linkedClips(of: picture.id).count, 3)
        let a3 = p.addTrack(.audio)
        let late = try p.insert(media: video, inTrack: a3, at: .zero)        // a video's sound alone, on A3
        try p.trimStart(late.id, to: s(1))
        try p.move(late.id, toTrack: a3, start: .zero)                       // 0–9, but from 1 s into the file
        try p.trimEnd(picture.id, to: s(9))                                  // the group 0–9 too
        XCTAssertEqual(p.clip(late.id)!.range, p.clip(song.id)!.range)
        XCTAssertThrowsError(try p.link([late.id, picture.id])) { XCTAssertEqual($0 as? EditError, .notLinkable) }
        XCTAssertThrowsError(try p.link([late.id])) { XCTAssertEqual($0 as? EditError, .notLinkable) }
        XCTAssertThrowsError(try p.link([late.id, UUID()])) { XCTAssertEqual($0 as? EditError, .noSuchClip) }
        XCTAssertEqual(p.problems(), [])
    }

    func testDetachAudioOfALinkedVideoUnlinks() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let picture = try p.insert(media: video, inTrack: v1, at: .zero)
        let sound = p.linkedSound(of: picture)!
        let detached = try p.detachAudio(picture.id)
        XCTAssertEqual(detached.id, sound.id)
        XCTAssertEqual(p.tracks.flatMap(\.clips).count, 2)
        XCTAssertNil(p.clip(picture.id)!.linkID)
        XCTAssertTrue(p.clip(picture.id)!.muted)
        XCTAssertThrowsError(try p.detachAudio(picture.id)) { XCTAssertEqual($0 as? EditError, .noSound) }
    }

    func testRemovingTheSoundTrackKeepsThePictureSilent() throws {
        var (p, video, _, _, v1, a1) = makeProject()
        let picture = try p.insert(media: video, inTrack: v1, at: .zero)
        p.addTrack(.audio)
        try p.removeTrack(a1)
        XCTAssertNil(p.clip(picture.id)!.linkID)
        XCTAssertTrue(p.clip(picture.id)!.muted)
        XCTAssertEqual(p.problems(), [])
    }

    func testSnapIgnoresLinkedClips() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let picture = try p.insert(media: video, inTrack: v1, at: s(2))
        XCTAssertEqual(p.snapPoints(ignoring: picture.id), [.zero])
        XCTAssertEqual(p.snapPoints(), [.zero, s(2), s(12)])
    }

    func testSavedLinksAndOldFiles() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let picture = try p.insert(media: video, inTrack: v1, at: .zero)
        try p.append(media: video, toTrack: v1, linkSound: false)
        let back = try ProjectFile.decode(ProjectFile.encode(p))
        XCTAssertEqual(back, p)
        XCTAssertEqual(back.linkedClips(of: picture.id).count, 2)
        // A clip saved before links: none, and it plays its own sound.
        let old = """
        {"id":"\(UUID().uuidString)","mediaID":"\(video.uuidString)","start":0,"duration":705600000,"sourceStart":0,
         "speed":1,"volume":1,"muted":false,"opacity":1,"transform":{"x":0,"y":0,"scale":1,"rotation":0}}
        """
        let clip = try JSONDecoder().decode(Clip.self, from: Data(old.utf8))
        XCTAssertNil(clip.linkID)
        // An unlinked clip is saved without the field.
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(clip), as: UTF8.self).contains("linkID"))
    }
}

extension Project {
    func with(_ change: (inout Project) -> Void) -> Project {
        var copy = self
        change(&copy)
        return copy
    }
}

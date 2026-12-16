import XCTest
@testable import EditorCore

/// Copy, cut, paste, paste insert, duplicate (Clipboard.swift), groups (Groups.swift) and paste attributes
/// (Attributes.swift).
final class ClipboardTests: XCTestCase {
    /// V1: the video 0–10 (its sound linked on A1), V2: a title 2–5.
    func sample() throws -> (Project, picture: Clip, sound: Clip, title: Clip) {
        var (p, video, _, _, v1, _) = makeProject()
        let picture = try p.insert(media: video, inTrack: v1, at: .zero)
        let v2 = p.addTrack(.video)
        let title = try p.insertTitle(TitleContent(text: "Hello"), inTrack: v2, at: s(2), duration: s(3))
        let sound = try XCTUnwrap(p.linkedSound(of: picture))
        return (p, picture, sound, title)
    }

    // MARK: Copy and paste

    func testCopyKeepsTheLayoutAndPasteMakesNewClips() throws {
        var (p, picture, sound, title) = try sample()
        _ = try p.addEffect(.vignette, to: picture.id)
        try p.setKeyframe(.opacity, of: picture.id, at: s(1), value: 0.5)
        // Asking for the picture brings its sound along.
        let board = try p.copy(clips: [picture.id, title.id])
        XCTAssertEqual(board.clipCount, 3)
        XCTAssertEqual(board.primary, picture.id)
        XCTAssertEqual(board.lanes.map(\.kind), [.video, .video, .audio])
        XCTAssertEqual(board.lanes.map(\.offset), [0, 1, 0])
        XCTAssertEqual(board.duration, s(10))
        XCTAssertEqual(board.lanes[1].clips[0].start, s(2))
        XCTAssertEqual(Set(board.media.map(\.id)), Set([picture.mediaID, title.mediaID]))

        let before = p
        let pasted = try p.paste(board, at: s(20))
        XCTAssertEqual(pasted.count, 3)
        XCTAssertEqual(p.problems(), [])
        XCTAssertTrue(Set(pasted).isDisjoint(with: [picture.id, sound.id, title.id]))
        let newPicture = try XCTUnwrap(p.tracks[0].clips.last)
        XCTAssertEqual(newPicture.range, TimeRange(start: s(20), duration: s(10)))
        XCTAssertEqual(p.tracks[1].clips.last?.range, TimeRange(start: s(22), duration: s(3)))
        XCTAssertEqual(p.tracks[1].clips.last?.title?.text, "Hello")
        // Linked to its own new sound clip, not to the old one; effects and keyframes came along with new ids.
        let newSound = try XCTUnwrap(p.linkedSound(of: newPicture))
        XCTAssertEqual(newSound.range, newPicture.range)
        XCTAssertNotEqual(newPicture.linkID, picture.linkID)
        XCTAssertEqual(newPicture.effects.map(\.kind), [.vignette])
        XCTAssertNotEqual(newPicture.effects[0].id, p.clip(picture.id)!.effects[0].id)
        XCTAssertEqual(newPicture.keyframes.opacity, p.clip(picture.id)!.keyframes.opacity)
        // The media was there already: nothing added.
        XCTAssertEqual(p.media.count, before.media.count)
        XCTAssertEqual(p.tracks.count, before.tracks.count)
    }

    func testTheLastFramePastedAtASlowerRateStaysInsideItsMedia() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let clip = try p.insert(media: video, inTrack: v1, at: .zero, linkSound: false)
        // Its media's last frame at 30 fps: shorter than a frame at 24.
        try p.trimStart(clip.id, to: s(10) - FrameRate.fps30.frame)
        let board = try p.copy(clips: [clip.id])
        var q = p
        try q.changeSettings(rate: .fps24)
        let pasted = try q.paste(board, at: s(20))
        let copy = try XCTUnwrap(q.clip(pasted[0]))
        XCTAssertEqual(copy.duration, FrameRate.fps24.frame)
        XCTAssertEqual(copy.sourceStart + copy.sourceDuration, s(10))
        XCTAssertEqual(q.problems(), [])
    }

    func testPasteOverwritesWhatIsThere() throws {
        var (p, picture, sound, _) = try sample()
        let board = try p.copy(clips: [sound.id])   // the picture comes along
        try p.paste(board, at: s(4))
        XCTAssertEqual(p.problems(), [])
        // The original is cut back to 0–4 on both tracks and still linked; the copy covers 4–14.
        XCTAssertEqual(p.clip(picture.id)?.range, TimeRange(start: .zero, duration: s(4)))
        XCTAssertEqual(p.linkedClips(of: picture.id).map(\.range), [TimeRange(start: .zero, duration: s(4))] + [TimeRange(start: .zero, duration: s(4))])
        XCTAssertEqual(p.tracks[0].clips.map(\.range), [TimeRange(start: .zero, duration: s(4)), TimeRange(start: s(4), duration: s(10))])
        XCTAssertEqual(p.audioTracks[0].clips.count, 2)
    }

    func testPasteInsertMovesLaterClipsAlong() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let a = try p.insert(media: video, inTrack: v1, at: .zero)
        let b = try p.insert(media: video, inTrack: v1, at: s(10))
        let board = try p.copy(clips: [a.id])
        try p.paste(board, at: s(10), mode: .ripple)
        XCTAssertEqual(p.problems(), [])
        XCTAssertEqual(p.clip(b.id)?.start, s(20))
        XCTAssertEqual(p.linkedClips(of: b.id).map(\.start), [s(20), s(20)])
        XCTAssertEqual(p.tracks[0].clips.map(\.start), [.zero, s(10), s(20)])
        // Inside a clip: it is cut there and its second half moves along.
        try p.paste(board, at: s(5), mode: .ripple)
        XCTAssertEqual(p.problems(), [])
        XCTAssertEqual(p.tracks[0].clips.map(\.start), [.zero, s(5), s(15), s(20), s(30)])
    }

    func testNearestFreePasteFindsRoom() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let a = try p.insert(media: video, inTrack: v1, at: .zero)
        try p.insert(media: video, inTrack: v1, at: s(12))
        let board = try p.copy(clips: [a.id])
        try p.paste(board, at: s(1), mode: .nearestFree)
        XCTAssertEqual(p.problems(), [])
        XCTAssertEqual(p.tracks[0].clips.map(\.start), [.zero, s(12), s(22)])
    }

    func testTransitionsOnlyBetweenCopiedClips() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let a = try p.insert(media: video, inTrack: v1, at: .zero, linkSound: false)
        let b = try p.insert(media: video, inTrack: v1, at: s(10), linkSound: false)
        let c = try p.insert(media: video, inTrack: v1, at: s(20), linkSound: false)
        try p.setTransition(b.id, Transition())
        try p.setTransition(c.id, Transition())
        let board = try p.copy(clips: [b.id, c.id])
        XCTAssertNil(board.lanes[0].clips[0].transitionIn)      // from a, which isn't copied
        XCTAssertNotNil(board.lanes[0].clips[1].transitionIn)   // from b, which is
        _ = a
        try p.paste(board, at: s(40))
        XCTAssertEqual(p.problems(), [])
        XCTAssertNil(p.tracks[0].clips[3].transitionIn)
        XCTAssertNotNil(p.tracks[0].clips[4].transitionIn)
    }

    func testTracksAreAddedAndTargetsFollowed() throws {
        var (p, video, _, image, v1, _) = makeProject()
        let v2 = p.addTrack(.video), v3 = p.addTrack(.video)
        _ = v2
        let low = try p.insert(media: image, inTrack: v1, at: .zero)
        let high = try p.insert(media: image, inTrack: v3, at: s(1))
        let board = try p.copy(clips: [low.id, high.id])
        XCTAssertEqual(board.lanes.map(\.offset), [0, 2])
        // Onto V2: the clips go on V2 and V4, a new track.
        try p.paste(board, at: s(30), videoTrack: v2)
        XCTAssertEqual(p.problems(), [])
        XCTAssertEqual(p.videoTracks.count, 4)
        XCTAssertEqual(p.videoTracks[1].clips.last?.start, s(30))
        XCTAssertEqual(p.videoTracks[3].clips.last?.start, s(31))
        // A track of the wrong kind or a locked one is refused, changing nothing.
        let before = p
        XCTAssertThrowsError(try p.paste(board, at: s(50), videoTrack: p.audioTracks[0].id)) {
            XCTAssertEqual($0 as? EditError, .wrongTrackKind)
        }
        p.tracks[0].locked = true
        XCTAssertThrowsError(try p.paste(board, at: s(50))) { XCTAssertEqual($0 as? EditError, .trackLocked) }
        p.tracks[0].locked = false
        XCTAssertEqual(p, before)
        XCTAssertThrowsError(try p.paste(ClipClipboard(sourceProject: p.id, frameRate: .fps30, lanes: []), at: .zero)) {
            XCTAssertEqual($0 as? EditError, .nothingToPaste)
        }
        _ = video
    }

    func testCutIsCopyThenRemove() throws {
        var (p, picture, sound, title) = try sample()
        let board = try p.copy(clips: [picture.id])
        try p.remove(clips: [picture.id])
        XCTAssertNil(p.clip(picture.id))
        XCTAssertNil(p.clip(sound.id))
        XCTAssertNotNil(p.clip(title.id))
        try p.paste(board, at: s(2))
        XCTAssertEqual(p.problems(), [])
        XCTAssertEqual(p.tracks[0].clips.map(\.start), [s(2)])
    }

    func testPasteIntoAnotherProject() throws {
        var (a, picture, _, title) = try sample()
        // A compound clip too: its nested sequence (and its media) must come along.
        let audio = try XCTUnwrap(a.media.first { $0.kind == .audio }).id
        let song = try a.insert(media: audio, inTrack: a.audioTracks[0].id, at: s(40))
        let compound = try a.nest(clipIDs: [song.id])
        let board = try a.copy(clips: [picture.id, title.id, compound])
        XCTAssertEqual(board.nested.count, 1)
        XCTAssertEqual(Set(board.mediaWithFiles.map(\.fileName)), ["clip.mov", "song.m4a"])

        // Through the system clipboard's bytes.
        let data = try board.encoded()
        let read = try ClipClipboard.decode(data)
        XCTAssertEqual(read, board)

        var b = Project(name: "Other")
        let ids = try b.paste(read, at: .zero)
        XCTAssertEqual(b.problems(), [])
        XCTAssertEqual(ids.count, board.clipCount)
        XCTAssertEqual(Set(b.media.map(\.id)), Set(board.media.map(\.id)))
        XCTAssertEqual(b.nested.map(\.id), board.nested.map(\.id))
        XCTAssertEqual(b.videoTracks.count, 2)
        // Pasting again reuses what came in the first time.
        try b.paste(read, at: s(60))
        XCTAssertEqual(b.problems(), [])
        XCTAssertEqual(b.media.count, board.media.count)
        XCTAssertEqual(b.nested.count, 1)
    }

    func testANewerClipboardIsRefused() throws {
        var board = ClipClipboard(sourceProject: UUID(), frameRate: .fps30, lanes: [])
        board.format = ClipClipboard.currentFormat + 1
        XCTAssertThrowsError(try ClipClipboard.decode(try board.encoded())) {
            XCTAssertEqual($0 as? ClipClipboard.Failure, .newerFormat(ClipClipboard.currentFormat + 1))
        }
    }

    func testPasteAtAnotherFrameRate() throws {
        for rate in [FrameRate.ntsc30, .fps24, .fps25, .fps60] {
            var (a, video, _, image, v1, _) = makeProject()
            a.settings.frameRate = .fps30
            let x = try a.insert(media: video, inTrack: v1, at: s(1.0 / 3))
            try a.trimEnd(x.id, to: s(1.0 / 3) + FrameRate.fps30.frame.scaled(by: 7))
            let y = try a.insert(media: image, inTrack: v1, at: a.clip(x.id)!.end)
            try a.trimEnd(y.id, to: a.clip(y.id)!.start + FrameRate.fps30.frame)
            try a.setTransition(y.id, Transition())
            let board = try a.copy(clips: [x.id, y.id])
            var b = Project(name: "B", settings: ProjectSettings(frameRate: rate))
            try b.paste(board, at: s(0.51))
            XCTAssertEqual(b.problems(), [], "\(rate)")
            XCTAssertEqual(b.linkProblems(), [], "\(rate)")
        }
    }

    func testALastFrameShorterThanAFrameHereStaysInsideItsMedia() throws {
        var (a, video, _, _, v1, _) = makeProject()
        try a.changeSettings(rate: .fps60)
        let x = try a.insert(media: video, inTrack: v1, at: .zero)
        let end = a.clip(x.id)!.end
        // The media's last 60 fps frame: half a frame at 30.
        try a.trimStart(x.id, to: end - FrameRate.fps60.frame)
        let board = try a.copy(clips: [x.id])
        var b = Project(name: "B", settings: ProjectSettings(frameRate: .fps30))
        b.media = a.media
        let pasted = try b.paste(board, at: s(1))
        XCTAssertEqual(b.problems(), [])
        let clip = try XCTUnwrap(b.clip(pasted[0]))
        XCTAssertEqual(clip.duration, FrameRate.fps30.frame)
        XCTAssertEqual(clip.sourceStart + clip.sourceDuration, b.mediaItem(video)!.duration)
    }

    func testCompoundClipOfTheSequenceBeingEditedIsRefused() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let clip = try p.insert(media: video, inTrack: v1, at: .zero)
        let compound = try p.nest(clipIDs: [clip.id])
        let board = try p.copy(clips: [compound])
        let seq = p.tracks[0].clips[0].mediaID
        var view = try XCTUnwrap(p.focused(on: seq))
        XCTAssertThrowsError(try view.paste(board, at: .zero)) { XCTAssertEqual($0 as? NestError, .wouldContainItself) }
    }

    // MARK: Duplicate

    func testDuplicateClips() throws {
        var (p, picture, _, title) = try sample()
        // As an Option-drag: copies at 30, the title one track up (a new track isn't made: refused).
        let copies = try p.duplicate(clips: [picture.id, title.id], to: s(30))
        XCTAssertEqual(copies.count, 3)
        XCTAssertEqual(p.problems(), [])
        XCTAssertEqual(p.tracks[0].clips.last?.start, s(30))
        XCTAssertEqual(p.tracks[1].clips.last?.start, s(32))
        XCTAssertThrowsError(try p.duplicate(clips: [title.id], to: s(50), videoTracks: 1)) {
            XCTAssertEqual($0 as? EditError, .noSuchTrack)
        }
        // Right after the clips, later ones moving along (the Duplicate action).
        let end = try XCTUnwrap(p.end(ofClips: [picture.id]))
        XCTAssertEqual(end, s(10))
        try p.duplicate(clips: [picture.id], to: end, mode: .ripple)
        XCTAssertEqual(p.problems(), [])
        XCTAssertEqual(p.tracks[0].clips.map(\.start), [.zero, s(10), s(40)])
    }

    // MARK: Groups

    func testGroupSelectsMovesAndDeletesTogether() throws {
        var (p, picture, sound, title) = try sample()
        // A clip and its own linked sound are one thing: no group of that.
        XCTAssertThrowsError(try p.group([picture.id, sound.id])) { XCTAssertEqual($0 as? EditError, .notGroupable) }
        let group = try p.group([title.id, sound.id])
        XCTAssertEqual(p.group(of: picture.id), group)
        XCTAssertTrue(p.isGrouped(title.id))
        XCTAssertEqual(Set(p.selectionClosure([title.id])), Set([picture.id, sound.id, title.id]))
        XCTAssertEqual(p.groupedClips(of: title.id).first?.id, title.id)
        XCTAssertEqual(p.problems(), [])

        // A drag of the title moves the whole group by the same time; the plain move only the title.
        try p.moveGrouped(title.id, toTrack: p.tracks[1].id, start: s(7))
        XCTAssertEqual(p.clip(picture.id)?.start, s(5))
        XCTAssertEqual(p.clip(sound.id)?.start, s(5))
        XCTAssertEqual(p.clip(title.id)?.start, s(7))
        try p.move(title.id, toTrack: p.tracks[1].id, start: s(8))
        XCTAssertEqual(p.clip(picture.id)?.start, s(5))
        XCTAssertEqual(p.problems(), [])

        // Survives saving and undo.
        let data = try ProjectFile.encode(p)
        XCTAssertEqual(try ProjectFile.decode(data).clip(title.id)?.groupID, group)
        var h = History(p)
        try h.perform("Ungroup") { try $0.ungroup([picture.id]) }
        XCTAssertFalse(h.project.isGrouped(title.id))
        h.undo()
        XCTAssertTrue(h.project.isGrouped(title.id))

        // Deleting one deletes all.
        try p.remove(clips: [title.id])
        XCTAssertTrue(p.tracks.allSatisfy(\.clips.isEmpty))
    }

    func testGroupingGroupsMergesThem() throws {
        var (p, video, audio, image, v1, a1) = makeProject()
        let a = try p.insert(media: image, inTrack: v1, at: .zero)
        let b = try p.insert(media: image, inTrack: v1, at: s(10))
        let c = try p.insert(media: audio, inTrack: a1, at: s(20))
        let d = try p.insert(media: image, inTrack: v1, at: s(30))
        try p.group([a.id, b.id])
        try p.group([c.id, d.id])
        let all = try p.group([a.id, c.id])
        XCTAssertEqual(Set([a, b, c, d].map { p.clip($0.id)?.groupID }), [all])
        try p.ungroup([d.id])
        XCTAssertTrue([a, b, c, d].allSatisfy { p.clip($0.id)?.groupID == nil })
        // Locked tracks refuse.
        try p.group([a.id, b.id])
        p.tracks[0].locked = true
        XCTAssertThrowsError(try p.ungroup([a.id])) { XCTAssertEqual($0 as? EditError, .trackLocked) }
        XCTAssertThrowsError(try p.group([a.id, c.id])) { XCTAssertEqual($0 as? EditError, .trackLocked) }
        _ = video
    }

    func testGroupEdgesTrimTogether() throws {
        var (p, video, _, image, v1, _) = makeProject()
        let v2 = p.addTrack(.video)
        let a = try p.insert(media: image, inTrack: v1, at: s(2))   // 2–7
        let b = try p.insert(media: image, inTrack: v2, at: s(2))   // 2–7
        let c = try p.insert(media: image, inTrack: v2, at: s(8))   // 8–13
        try p.group([a.id, b.id, c.id])
        // The left edge: a and b both start where the group starts.
        try p.trimGroupStart(a.id, to: s(1))
        XCTAssertEqual(p.clip(a.id)?.start, s(1))
        XCTAssertEqual(p.clip(b.id)?.start, s(1))
        XCTAssertEqual(p.clip(c.id)?.start, s(8))
        // The right edge is c's alone.
        try p.trimGroupEnd(c.id, to: s(15))
        XCTAssertEqual(p.clip(c.id)?.end, s(15))
        // An inner edge (b's end) trims b alone.
        try p.trimGroupEnd(b.id, to: s(6))
        XCTAssertEqual(p.clip(b.id)?.end, s(6))
        XCTAssertEqual(p.clip(a.id)?.end, s(7))
        // Stopped by the first that can't go further: a clip before b on V2.
        try p.insertTitle(TitleContent(text: "Before"), inTrack: v2, at: .zero, duration: s(0.5))
        try p.trimGroupStart(a.id, to: .zero)
        XCTAssertEqual(p.clip(a.id)?.start, s(0.5))
        XCTAssertEqual(p.clip(b.id)?.start, s(0.5))
        XCTAssertEqual(p.problems(), [])
        _ = video
    }

    func testMoveSeveralClips() throws {
        var (p, video, _, image, v1, _) = makeProject()
        let v2 = p.addTrack(.video)
        let a = try p.insert(media: image, inTrack: v1, at: .zero)       // V1 0–5
        let b = try p.insert(media: video, inTrack: v2, at: s(5))        // V2 5–15, sound on A1
        let wall = try p.insert(media: image, inTrack: v1, at: s(12))    // V1 12–17
        // Up one video track: there is none above V2.
        XCTAssertThrowsError(try p.move(clips: [a.id, b.id], by: .zero, videoTracks: 1)) {
            XCTAssertEqual($0 as? EditError, .noSuchTrack)
        }
        // 10 later on the same tracks would put a over the wall on V1: the nearest delta where both fit is 7 (a
        // ends where the wall starts), nearer than 17 (a after the wall).
        try p.move(clips: [a.id, b.id], by: s(10))
        XCTAssertEqual(p.clip(a.id)?.start, s(7))
        XCTAssertEqual(p.clip(b.id)?.start, s(12))
        XCTAssertEqual(p.linkedClips(of: b.id).map(\.start), [s(12), s(12)])
        XCTAssertEqual(p.problems(), [])
        // Overwrite: over the wall, which is cut.
        try p.move(clips: [a.id, b.id], by: s(3), mode: .overwrite)
        XCTAssertEqual(p.clip(a.id)?.range, TimeRange(start: s(10), duration: s(5)))
        XCTAssertEqual(p.clip(wall.id)?.range, TimeRange(start: s(15), duration: s(2)))
        XCTAssertEqual(p.problems(), [])
        // Never before the start.
        try p.move(clips: [a.id, b.id], by: s(-100))
        XCTAssertEqual(p.clip(a.id)?.start, .zero)
        XCTAssertEqual(p.problems(), [])
    }

    func testRippleRemoveOfSeveralClips() throws {
        var (p, _, _, image, v1, _) = makeProject()
        let v2 = p.addTrack(.video)
        let a = try p.insert(media: image, inTrack: v1, at: .zero)     // V1 0–5
        let b = try p.insert(media: image, inTrack: v1, at: s(5))      // V1 5–10
        let c = try p.insert(media: image, inTrack: v1, at: s(10))     // V1 10–15
        let d = try p.insert(media: image, inTrack: v2, at: s(2))      // V2 2–7, stays: blocks 0–5 on V2
        let e = try p.insert(media: image, inTrack: v2, at: s(20))     // V2 20–25
        try p.remove(clips: [a.id, c.id], ripple: true)
        // 10–15 closed (V1 only: V2 has nothing there); 0–5 left as a gap... V1 alone? V1 only had a removed.
        XCTAssertEqual(p.problems(), [])
        XCTAssertNil(p.clip(a.id))
        XCTAssertEqual(p.clip(b.id)?.start, .zero)
        XCTAssertEqual(p.clip(d.id)?.start, s(2))
        XCTAssertEqual(p.clip(e.id)?.start, s(20))
        // Across tracks: a stretch with a clip staying on one of the tracks is left alone.
        let f = try p.insert(media: image, inTrack: v2, at: s(8))     // V2 8–13
        try p.remove(clips: [b.id, f.id], ripple: true)
        XCTAssertEqual(p.problems(), [])
        XCTAssertEqual(p.clip(d.id)?.start, s(2))       // 0–5 on V1 had d's track busy (2–7 on V2)
        XCTAssertEqual(p.clip(e.id)?.start, s(15))      // 8–13 closed on both tracks
    }

    func testNestingUngroups() throws {
        var (p, _, _, image, v1, _) = makeProject()
        let a = try p.insert(media: image, inTrack: v1, at: .zero)
        let b = try p.insert(media: image, inTrack: v1, at: s(5))
        let c = try p.insert(media: image, inTrack: v1, at: s(10))
        try p.group([a.id, b.id, c.id])
        let compound = try p.nest(clipIDs: [a.id])
        // What went in is no longer grouped, inside or out; the rest stays a group.
        let seq = try XCTUnwrap(p.nested.first)
        XCTAssertTrue(seq.tracks.flatMap(\.clips).allSatisfy { $0.groupID == nil })
        XCTAssertNil(p.clip(compound)?.groupID)
        XCTAssertTrue(p.isGrouped(b.id))
        XCTAssertEqual(Set(p.selectionClosure([b.id])), [b.id, c.id])
        // A group cut down to one clip by nesting is no group.
        let whole = try p.nest(clipIDs: [b.id])
        XCTAssertNil(p.clip(c.id)?.groupID)
        XCTAssertFalse(p.isGrouped(whole))
        XCTAssertEqual(p.problems(), [])
    }

    func testPastedGroupIsAGroupOfItsOwn() throws {
        var (p, _, _, image, v1, _) = makeProject()
        let a = try p.insert(media: image, inTrack: v1, at: .zero)
        let b = try p.insert(media: image, inTrack: v1, at: s(5))
        let group = try p.group([a.id, b.id])
        // Copying one copies the group.
        let board = try p.copy(clips: [a.id])
        XCTAssertEqual(board.clipCount, 2)
        let ids = try p.paste(board, at: s(20))
        let pasted = ids.compactMap { p.clip($0)?.groupID }
        XCTAssertEqual(pasted.count, 2)
        XCTAssertEqual(Set(pasted).count, 1)
        XCTAssertNotEqual(pasted[0], group)
        // A plain duplicate is in no group.
        let copy = try p.duplicate(a.id)
        XCTAssertNil(copy.groupID)
    }

    func testOldClipsDecodeWithoutGroups() throws {
        let clip = Clip(mediaID: UUID(), start: .zero, duration: s(1))
        let data = try JSONEncoder().encode(clip)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("groupID"))
        XCTAssertNil(try JSONDecoder().decode(Clip.self, from: data).groupID)
    }

    // MARK: Paste attributes

    func testPasteAttributesMovesKeyframesWithTheClip() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let source = try p.insert(media: video, inTrack: v1, at: .zero)        // plays 0–10 of the file
        let target = try p.insert(media: video, inTrack: v1, at: s(20))
        try p.trimStart(target.id, to: s(22))                                   // plays 2–10 of the file
        try p.adjust(source.id) { $0.transform.x = 0.25; $0.transform.fit = .fill; $0.color.exposure = 1 }
        try p.setKeyframe(.scale, of: source.id, at: s(1), value: 2)
        let effect = try p.addEffect(.gaussianBlur, to: source.id)
        try p.setKeyframing(true, parameter: effect.kind.parameters[0].key, of: effect.id, in: source.id, at: s(1))
        _ = try p.addMask(.ellipse, to: source.id)
        let sound = try XCTUnwrap(p.linkedSound(of: p.clip(source.id)!))
        try p.adjust(sound.id) { $0.volume = 0.5 }
        _ = try p.addAudioEffect(.reverb, to: sound.id)
        try p.adjust(source.id) { $0.fadeIn = s(1) }
        XCTAssertEqual(p.attributesSet(on: source.id), [.motion, .effects, .color, .volume, .audioEffects, .masks, .fades])

        let board = try p.copy(clips: [source.id])
        try p.pasteAttributes([.motion, .effects, .masks, .volume, .audioEffects, .color], from: board, to: [target.id])
        XCTAssertEqual(p.problems(), [])
        let t = try XCTUnwrap(p.clip(target.id))
        XCTAssertEqual(t.transform.x, 0.25)
        XCTAssertEqual(t.transform.fit, .fit)          // the fit stays the clip's own
        XCTAssertEqual(t.color.exposure, 1)
        XCTAssertEqual(t.fadeIn, .zero)                // not asked for
        // One second into the clip, as on the source: the file's 3 s here.
        XCTAssertEqual(t.keyframes.scale.map(\.time), [s(3)])
        XCTAssertEqual(t.effects.count, 1)
        XCTAssertNotEqual(t.effects[0].id, effect.id)
        XCTAssertEqual(t.effects[0].parameters.values.flatMap(\.keyframes).map(\.time), [s(3)])
        XCTAssertEqual(t.masks.count, 1)
        // The sound's settings went on the target's linked sound clip, not on its picture.
        let targetSound = try XCTUnwrap(p.linkedSound(of: t))
        XCTAssertEqual(targetSound.volume, 0.5)
        XCTAssertEqual(targetSound.audioEffects.map(\.kind), [.reverb])
        XCTAssertTrue(t.audioEffects.isEmpty)

        // Remove attributes puts them back.
        try p.removeAttributes(.all, from: [target.id])
        XCTAssertEqual(p.attributesSet(on: target.id), [])
        XCTAssertEqual(p.problems(), [])
    }

    func testPasteSpeedChangesTheLengthOfTheGroup() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let source = try p.insert(media: video, inTrack: v1, at: .zero)
        let target = try p.insert(media: video, inTrack: v1, at: s(20))
        try p.setSpeed(source.id, 2)
        try p.setReversed(source.id, true)
        try p.pasteAttributes(.speed, from: p.clip(source.id)!, to: [target.id])
        XCTAssertEqual(p.problems(), [])
        let t = try XCTUnwrap(p.clip(target.id))
        XCTAssertEqual(t.speed, 2)
        XCTAssertTrue(t.reversed)
        XCTAssertEqual(t.duration, s(5))
        XCTAssertEqual(p.linkedClips(of: target.id).map(\.duration), [s(5), s(5)])
    }

    func testTitleStyleAndAttributeNames() throws {
        var (p, picture, _, title) = try sample()
        var look = TitleContent(text: "Other")
        look.size = 0.2
        look.uppercase = true
        let v2 = p.tracks[1].id
        let styled = try p.insertTitle(look, inTrack: v2, at: s(20))
        try p.pasteAttributes(.titleStyle, from: p.clip(styled.id)!, to: [title.id, picture.id])
        XCTAssertEqual(p.clip(title.id)?.title?.size, 0.2)
        XCTAssertEqual(p.clip(title.id)?.title?.text, "Hello")
        XCTAssertEqual(p.problems(), [])
        XCTAssertEqual(ClipAttributes(list: "motion, Effects colour"), [.motion, .effects, .color])
        XCTAssertEqual(ClipAttributes(list: "all"), .all)
        XCTAssertNil(ClipAttributes(list: "motion, nonsense"))
        XCTAssertNil(ClipAttributes(list: ""))
        XCTAssertEqual(ClipAttributes.named.count, 10)
        XCTAssertEqual(p.attributesApplicable(to: title.id).contains(.titleStyle), true)
        XCTAssertEqual(p.attributesApplicable(to: picture.id).contains(.volume), false)   // its sound clip has them
    }

    // MARK: Actions

    func testClipboardActionsAndShortcuts() {
        let map = ShortcutMap()
        XCTAssertEqual(map.action(for: KeyShortcut("c", .command)), "edit.copy")
        XCTAssertEqual(map.action(for: KeyShortcut("x", .command)), "edit.cut")
        XCTAssertEqual(map.action(for: KeyShortcut("v", .command)), "media.paste")
        XCTAssertEqual(map.action(for: KeyShortcut("V", .command)), "edit.pasteInsert")
        XCTAssertEqual(map.action(for: KeyShortcut("v", [.command, .option])), "edit.pasteAttributes")
        XCTAssertEqual(map.action(for: KeyShortcut("g", .command)), "edit.group")
        XCTAssertEqual(map.action(for: KeyShortcut("G", .command)), "edit.ungroup")
        XCTAssertEqual(map.action(for: KeyShortcut("D", .command)), "edit.duplicate")
        XCTAssertEqual(map.action(for: KeyShortcut("d", .command)), "transitions.default")   // as in Premiere
        XCTAssertEqual(map.action(for: KeyShortcut("a", .command)), "edit.selectAll")
        XCTAssertNotNil(ActionSpec.find("edit.paste"))
        XCTAssertNotNil(ActionSpec.find("edit.removeAttributes"))
    }
}

/// Random clipboard and group edits for the random-edit test (EditTests.swift, cases 52–55).
enum ClipboardEdits {
    static func random<R: RandomNumberGenerator>(_ p: inout Project, clip: Clip?, time: Time, dice: inout R) throws {
        let clips = p.tracks.flatMap(\.clips)
        func some() -> [UUID] {
            (0..<Int.random(in: 1...3, using: &dice)).compactMap { _ in clips.randomElement(using: &dice)?.id }
        }
        let mode = [PlaceMode.nearestFree, .ripple, .overwrite].randomElement(using: &dice)!
        switch Int.random(in: 0..<4, using: &dice) {
        case 0:
            // Copy and paste, sometimes onto other tracks, sometimes through the clipboard's bytes or at another rate.
            guard !clips.isEmpty else { return }
            var board = try p.copy(clips: some())
            if Bool.random(using: &dice) { board = try ClipClipboard.decode(board.encoded()) }
            if Int.random(in: 0..<4, using: &dice) == 0 { board.frameRate = [.fps24, .ntsc30, .fps60].randomElement(using: &dice)! }
            let video = Bool.random(using: &dice) ? p.videoTracks.randomElement(using: &dice)?.id : nil
            let audio = Bool.random(using: &dice) ? p.audioTracks.randomElement(using: &dice)?.id : nil
            if p.tracks.count < 12 { try p.paste(board, at: time, videoTrack: video, audioTrack: audio, mode: mode) }
        case 1:
            if Bool.random(using: &dice) { try p.group(some()) } else if let clip { try p.ungroup([clip.id]) }
        case 2:
            guard let clip else { return }
            switch Int.random(in: 0..<4, using: &dice) {
            case 0:
                let track = p.tracks.randomElement(using: &dice)!
                try p.moveGrouped(clip.id, toTrack: track.id, start: time, mode: mode)
            case 1:
                try p.move(clips: some(), by: time - s(30), videoTracks: Int.random(in: -1...1, using: &dice),
                           audioTracks: Int.random(in: -1...1, using: &dice), mode: mode)
            case 2: try p.trimGroupStart(clip.id, to: time)
            default: try p.trimGroupEnd(clip.id, to: time)
            }
        default:
            guard let clip else { return }
            switch Int.random(in: 0..<4, using: &dice) {
            case 0: try p.remove(clips: some(), ripple: Bool.random(using: &dice))
            case 1:
                try p.duplicate(clips: some(), to: time, videoTracks: Int.random(in: -1...1, using: &dice),
                                audioTracks: Int.random(in: -1...1, using: &dice), mode: mode)
            case 2:
                var picked = ClipAttributes()
                for (a, _) in ClipAttributes.named where Bool.random(using: &dice) { picked.insert(a) }
                try p.pasteAttributes(picked, from: clip, to: some())
            default:
                var picked = ClipAttributes()
                for (a, _) in ClipAttributes.named where Bool.random(using: &dice) { picked.insert(a) }
                try p.removeAttributes(picked, from: some())
            }
        }
    }
}

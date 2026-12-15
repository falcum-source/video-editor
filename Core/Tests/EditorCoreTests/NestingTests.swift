import XCTest
@testable import EditorCore

/// Random adjustment-layer, nesting and multicam edits for the random-edit test (EditTests.swift).
enum NestEdits {
    static func random<R: RandomNumberGenerator>(_ p: inout Project, clip: Clip?, time: Time, media: [UUID],
                                                 dice: inout R) throws {
        let sequences = p.media.filter { $0.kind == .sequence }
        switch Int.random(in: 0..<6, using: &dice) {
        case 0:
            let track = p.tracks.randomElement(using: &dice)!
            let mode = [PlaceMode.nearestFree, .ripple, .overwrite].randomElement(using: &dice)!
            try p.insertAdjustmentLayer(at: time, duration: Time(seconds: Double.random(in: -1...8, using: &dice)),
                                        track: track.id, mode: mode)
        case 1:
            let clips = p.tracks.flatMap(\.clips)
            let picked = (0..<Int.random(in: 1...3, using: &dice)).compactMap { _ in clips.randomElement(using: &dice)?.id }
            try p.nest(clipIDs: picked)
        case 2:
            let compound = p.tracks.flatMap(\.clips).filter(p.isCompoundClip).randomElement(using: &dice)
            if let id = compound?.id ?? clip?.id { try p.unnest(id) }
        case 3:
            if let item = sequences.randomElement(using: &dice) {
                let track = p.tracks.randomElement(using: &dice)!
                let mode = [PlaceMode.nearestFree, .ripple, .overwrite].randomElement(using: &dice)!
                try p.insert(media: item.id, inTrack: track.id, at: time, mode: mode,
                             linkSound: Bool.random(using: &dice))
            }
        case 4:
            if Bool.random(using: &dice) || sequences.isEmpty {
                let picked = media.filter { p.mediaItem($0)?.kind != .image }
                let points = picked.map { _ in Time(seconds: Double.random(in: 0...5, using: &dice)) }
                try p.createMulticam(media: picked, sync: .syncPoints(points))
            } else if let multi = p.tracks.flatMap(\.clips).first(where: { p.nestedSequence($0.mediaID)?.multicam != nil }) {
                try p.switchAngle(multi.id, to: Int.random(in: 0...2, using: &dice), at: time)
            }
        default:
            // An edit inside a nested sequence, written back.
            guard let seq = p.nested.randomElement(using: &dice), var view = p.focused(on: seq.id) else { return }
            let inner = view.tracks.flatMap(\.clips).randomElement(using: &dice)
            switch Int.random(in: 0..<5, using: &dice) {
            case 0: if let inner { _ = try view.split(inner.id, at: time) }
            case 1: if let inner { try view.remove(inner.id, ripple: Bool.random(using: &dice)) }
            case 2: if let inner { try view.trimEnd(inner.id, to: time) }
            case 3:
                if let item = sequences.randomElement(using: &dice), let track = view.tracks.randomElement(using: &dice) {
                    try view.insert(media: item.id, inTrack: track.id, at: time)
                }
            default:
                if let track = view.tracks.randomElement(using: &dice) {
                    try view.insert(media: media.randomElement(using: &dice)!, inTrack: track.id, at: time)
                }
            }
            p.absorb(view)
        }
    }
}

final class AdjustmentLayerTests: XCTestCase {
    func testAdjustmentLayerEditsLikeATitle() throws {
        var (p, video, _, _, v1, a1) = makeProject()
        try p.append(media: video, toTrack: v1)
        let v2 = p.addTrack(.video)
        let layer = try p.insertAdjustmentLayer(at: s(2), duration: s(4), track: v2)
        XCTAssertEqual(layer.range, TimeRange(start: s(2), duration: s(4)))
        XCTAssertTrue(p.isAdjustmentLayer(layer))
        XCTAssertThrowsError(try p.insertAdjustmentLayer(at: .zero, track: a1)) { XCTAssertEqual($0 as? EditError, .wrongTrackKind) }
        // Split, trim and move as any clip; no media length stops it.
        let halves = try p.split(layer.id, at: s(4))
        try p.trimEnd(halves.right, to: s(20))
        XCTAssertEqual(p.clip(halves.right)?.end, s(20))
        try p.trimStart(halves.left, to: s(0))
        try p.move(halves.right, toTrack: v2, start: s(30))
        try p.adjust(halves.left) { $0.color.exposure = 1; $0.opacity = 0.5 }
        XCTAssertEqual(p.problems(), [])
        let plan = RenderPlan.videoSegments(p)
        let at1 = plan.first { $0.range.contains(s(1)) }!
        XCTAssertEqual(at1.layers.map(\.isAdjustment), [false, true])
        XCTAssertFalse(p.unlinkedMedia.contains { $0.kind == .adjustment })
    }

    func testAdjustmentMediaPlacedAgainGetsAStillsLength() throws {
        var (p, _, _, _, v1, _) = makeProject()
        let layer = try p.insertAdjustmentLayer(at: .zero, track: v1)
        let again = try p.insert(media: layer.mediaID, inTrack: v1, at: s(10))
        XCTAssertEqual(again.duration, Project.stillDuration)
        XCTAssertEqual(p.problems(), [])
    }
}

final class NestingTests: XCTestCase {
    /// A video (with its linked sound) on V1 at 2 s, a picture on V2 at 4–9 s.
    func makeNestable() throws -> (Project, picture: Clip, sound: Clip, still: Clip) {
        var (p, video, _, image, v1, _) = makeProject()
        let picture = try p.insert(media: video, inTrack: v1, at: s(2))
        let v2 = p.addTrack(.video)
        var still = try p.insert(media: image, inTrack: v2, at: s(4))
        still = try p.trimEnd(still.id, to: s(9))
        let sound = p.linkedSound(of: picture)!
        return (p, picture, sound, still)
    }

    func testNestMakesACompoundClipWithLinkedSound() throws {
        var (p, picture, sound, still) = try makeNestable()
        let compoundID = try p.nest(clipIDs: [picture.id, still.id])
        XCTAssertEqual(p.problems(), [])
        let compound = try XCTUnwrap(p.clip(compoundID))
        XCTAssertEqual(compound.range, TimeRange(start: s(2), end: s(12)))
        XCTAssertNil(p.clip(picture.id))
        XCTAssertNil(p.clip(sound.id))
        let item = try XCTUnwrap(p.mediaItem(compound.mediaID))
        XCTAssertEqual(item.kind, .sequence)
        XCTAssertEqual(item.duration, s(10))
        XCTAssertTrue(item.hasAudio)
        let seq = try XCTUnwrap(p.nestedSequence(compound.mediaID))
        XCTAssertEqual(seq.tracks.map(\.kind), [.video, .video, .audio])
        XCTAssertEqual(seq.tracks[0].clips.first?.start, .zero)
        XCTAssertEqual(seq.tracks[1].clips.first?.start, s(2))
        // Its sound: a linked sound clip, so the picture's own isn't played.
        let soundClip = try XCTUnwrap(p.linkedSound(of: compound))
        XCTAssertEqual(soundClip.range, compound.range)
        XCTAssertFalse(p.playsOwnSound(compound))
    }

    func testNestUnnestRoundTrip() throws {
        var (p, picture, sound, still) = try makeNestable()
        let before = p.tracks.flatMap(\.clips).map { [$0.mediaID, $0.start, $0.duration, $0.sourceStart] as [AnyHashable] }
        let id = try p.nest(clipIDs: [still.id, picture.id])
        let placed = try p.unnest(id)
        XCTAssertEqual(placed.count, 3)
        XCTAssertEqual(p.problems(), [])
        let after = p.tracks.flatMap(\.clips).map { [$0.mediaID, $0.start, $0.duration, $0.sourceStart] as [AnyHashable] }
        XCTAssertEqual(Set(after), Set(before))
        XCTAssertFalse(placed.contains(picture.id) || placed.contains(sound.id), "new ids")
        // The picture and its sound are linked again, and the picture's own sound stays unplayed.
        let back = p.tracks.flatMap(\.clips).first { $0.mediaID == picture.mediaID && p.locate($0.id)?.track == 0 }!
        XCTAssertNotNil(p.linkedSound(of: back))
        // The sequence stays in the project, and can be placed again.
        XCTAssertEqual(p.nested.count, 1)
    }

    func testUnnestKeepsOnlyWhatTheCompoundShows() throws {
        var (p, picture, _, still) = try makeNestable()
        let id = try p.nest(clipIDs: [picture.id, still.id])
        try p.trimStart(id, to: s(5))      // shows the sequence from 3 s
        try p.trimEnd(id, to: s(8))        // … to 6 s
        try p.unnest(id)
        XCTAssertEqual(p.problems(), [])
        let videoClips = p.videoTracks.flatMap(\.clips)
        let back = try XCTUnwrap(videoClips.first { $0.mediaID == picture.mediaID })
        XCTAssertEqual(back.range, TimeRange(start: s(5), end: s(8)))
        XCTAssertEqual(back.sourceStart, s(3))
        let photo = try XCTUnwrap(videoClips.first { $0.mediaID == still.mediaID })
        XCTAssertEqual(photo.range, TimeRange(start: s(5), end: s(8)))
    }

    func testUnnestNeedsNormalSpeed() throws {
        var (p, picture, _, _) = try makeNestable()
        let id = try p.nest(clipIDs: [picture.id])
        try p.setSpeed(id, 2)
        XCTAssertThrowsError(try p.unnest(id)) { XCTAssertEqual($0 as? NestError, .notSimple) }
        XCTAssertThrowsError(try p.unnest(p.tracks[1].clips.first { !p.isCompoundClip($0) }?.id ?? UUID()))
    }

    func testCompoundSpeedAndTrimReachTheContent() throws {
        var (p, picture, _, _) = try makeNestable()
        let id = try p.nest(clipIDs: [picture.id])
        try p.trimStart(id, to: s(3))      // the sequence from 1 s
        try p.setSpeed(id, 2)
        let compound = p.clip(id)!
        XCTAssertEqual(compound.duration, s(4.5))
        let flat = p.flattenedForPlayback()
        let inner = flat.videoTracks.flatMap(\.clips).filter { $0.mediaID == picture.mediaID }
        XCTAssertEqual(inner.count, 1)
        XCTAssertEqual(inner[0].start, compound.start)
        XCTAssertEqual(inner[0].duration, s(4.5))
        XCTAssertEqual(inner[0].speed, 2)
        XCTAssertEqual(inner[0].sourceTime(at: compound.start + s(1)), s(3))
        // The sound compound's content plays the sound, the same way.
        let sounds = flat.audioTracks.flatMap(\.clips).filter { $0.mediaID == picture.mediaID && !p.isCompoundClip($0) }
        XCTAssertEqual(sounds.map(\.duration), [s(4.5)])
    }

    func testRenderPlanHoldsTheContentsLayers() throws {
        var (p, picture, _, still) = try makeNestable()
        let id = try p.nest(clipIDs: [picture.id, still.id])
        let plan = RenderPlan.videoSegments(p)
        // Inside the compound: cut where the picture on V2 starts (4 s on the timeline).
        let at3 = plan.first { $0.range.contains(s(3)) }!
        let at7 = plan.first { $0.range.contains(s(7)) }!
        XCTAssertEqual(at3.layers.map(\.clip.id), [id])
        XCTAssertEqual(at3.layers[0].nested?.count, 1)
        XCTAssertEqual(at7.layers[0].nested?.count, 2)
        XCTAssertEqual(at7.layers[0].nested?.map(\.clip.mediaID), [picture.mediaID, still.mediaID])
        XCTAssertEqual(at3.range.end, s(4))
        // The layers' clips are the playback's clips (same ids), so the compositor finds their tracks.
        let flatIDs = Set(p.flattenedForPlayback().tracks.flatMap(\.clips).map(\.id))
        for layer in at7.layers[0].nested! { XCTAssertTrue(flatIDs.contains(layer.clip.id)) }
        XCTAssertEqual(plan.first?.range.start, .zero)
        XCTAssertEqual(plan.last?.range.end, p.duration)
    }

    func testNestedTwiceAndPlayedTwice() throws {
        var (p, picture, _, still) = try makeNestable()
        let inner = try p.nest(clipIDs: [still.id])
        let outer = try p.nest(clipIDs: [inner, picture.id])
        XCTAssertEqual(p.problems(), [])
        let outerSeq = p.clip(outer)!.mediaID
        XCTAssertTrue(p.sequence(outerSeq, contains: p.nested[0].id))
        // Placed again further on: both copies are drawn, each with clips of their own ids.
        try p.insert(media: outerSeq, inTrack: p.tracks[0].id, at: s(30))
        XCTAssertEqual(p.problems(), [])
        let plan = RenderPlan.videoSegments(p)
        let a = plan.first { $0.range.contains(s(7)) }!, b = plan.first { $0.range.contains(s(35)) }!
        func deepest(_ l: RenderSegment.Layer) -> [UUID] { (l.nested ?? []).flatMap { [$0.clip.id] + deepest($0) } }
        let ia = a.layers.flatMap(deepest), ib = b.layers.flatMap(deepest)
        XCTAssertFalse(ia.isEmpty)
        XCTAssertTrue(Set(ia).isDisjoint(with: ib))
        let flat = p.flattenedForPlayback()
        XCTAssertTrue(Set(ia + ib).isSubset(of: Set(flat.tracks.flatMap(\.clips).map(\.id))))
    }

    func testASequenceCantHoldItself() throws {
        var (p, picture, _, still) = try makeNestable()
        let a = try p.nest(clipIDs: [still.id])
        let seqA = p.clip(a)!.mediaID
        var view = try XCTUnwrap(p.focused(on: seqA))
        XCTAssertThrowsError(try view.insert(media: seqA, inTrack: view.tracks[0].id, at: s(20))) {
            XCTAssertEqual($0 as? NestError, .wouldContainItself)
        }
        // B holds A: inside A, B can't go either.
        let b = try p.nest(clipIDs: [a, picture.id])
        let seqB = p.clip(b)!.mediaID
        view = try XCTUnwrap(p.focused(on: seqA))
        XCTAssertThrowsError(try view.insert(media: seqB, inTrack: view.tracks[0].id, at: s(20))) {
            XCTAssertEqual($0 as? NestError, .wouldContainItself)
        }
        XCTAssertThrowsError(try view.sourceEdit(media: seqB, mode: .overwrite, at: .zero, videoTrack: view.tracks[0].id,
                                                 audioTrack: nil))
        // A made-up cycle is caught by the checks.
        var broken = p
        let i = broken.nested.firstIndex { $0.id == seqA }!
        broken.nested[i].tracks[0].clips.append(Clip(mediaID: seqB, start: s(50), duration: s(1)))
        XCTAssertTrue(broken.problems().contains { $0.contains("holds itself") })
    }

    func testProblemsSeeInsideNestedSequences() throws {
        var (p, picture, _, _) = try makeNestable()
        let id = try p.nest(clipIDs: [picture.id])
        let seq = p.clip(id)!.mediaID
        var a = p
        a.media.removeAll { $0.id == seq }
        XCTAssertFalse(a.problems().isEmpty)
        var b = p
        let i = b.nested.firstIndex { $0.id == seq }!
        b.nested[i].tracks[0].clips[0].start = s(0.0001)   // off the frame grid inside
        XCTAssertTrue(b.problems().contains { $0.hasPrefix("in ") && $0.contains("grid") })
        var c = p
        c.media[c.media.firstIndex { $0.id == seq }!].duration = s(1)
        XCTAssertTrue(c.problems().contains { $0.contains("longer than its media") })
        var d = p
        d.nested[i].tracks[0].clips[0].id = id    // the compound's own id, inside
        XCTAssertTrue(d.problems().contains { $0.contains("two timelines") })
    }

    func testEditingInsideAndWritingBack() throws {
        var (p, picture, _, still) = try makeNestable()
        let id = try p.nest(clipIDs: [picture.id, still.id])
        let seq = p.clip(id)!.mediaID
        var view = try XCTUnwrap(p.focused(on: seq))
        XCTAssertEqual(view.duration, s(10))
        XCTAssertNil(view.focused(on: seq), "a view isn't focused again")
        let inner = view.tracks[1].clips[0]
        try view.trimEnd(inner.id, to: s(14))
        let main = p.tracks
        p.absorb(view)
        XCTAssertEqual(p.tracks, main)
        XCTAssertEqual(p.nestedSequence(seq)?.duration, s(14))
        XCTAssertEqual(p.mediaItem(seq)?.duration, s(14))
        XCTAssertEqual(p.problems(), [])
        // Shortened inside: the compound clip keeps its length (the media item stays as long as it plays).
        view = p.focused(on: seq)!
        try view.remove(view.tracks[1].clips[0].id)
        try view.trimEnd(view.tracks[0].clips[0].id, to: s(3))
        p.absorb(view)
        XCTAssertEqual(p.nestedSequence(seq)?.duration, s(3))
        XCTAssertEqual(p.mediaItem(seq)?.duration, s(10))
        XCTAssertEqual(p.problems(), [])
    }

    func testNestedSequencesSaveAndOldFilesOpen() throws {
        var (p, picture, _, _) = try makeNestable()
        try p.nest(clipIDs: [picture.id])
        let back = try ProjectFile.decode(ProjectFile.encode(p))
        XCTAssertEqual(back, p)
        // A file from before nesting has no "nested".
        var json = try JSONSerialization.jsonObject(with: ProjectFile.encode(makeProject().0)) as! [String: Any]
        json.removeValue(forKey: "nested")
        let old = try ProjectFile.decode(JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(old.nested, [])
    }

    func testNestRefusesNothingAndLockedTracks() throws {
        var (p, picture, _, _) = try makeNestable()
        XCTAssertThrowsError(try p.nest(clipIDs: [UUID()])) { XCTAssertEqual($0 as? NestError, .nothingToNest) }
        p.tracks[2].locked = true   // A1, the linked sound's track
        XCTAssertThrowsError(try p.nest(clipIDs: [picture.id])) { XCTAssertEqual($0 as? EditError, .trackLocked) }
    }
}

final class MulticamTests: XCTestCase {
    func testSyncByTimecodeAndSyncPoint() {
        XCTAssertEqual(MulticamSyncMath.starts(timecodes: [s(3600), s(3602.5), s(3599)]), [s(1), s(3.5), .zero])
        // The clap 4 s into the first file, 1 s into the second: the second started 3 s later.
        XCTAssertEqual(MulticamSyncMath.starts(syncPoints: [s(4), s(1)]), [.zero, s(3)])
    }

    /// A sound of bursts at 1000 values a second (one per sample), from `values`.
    func waveform(_ values: [Float]) -> Waveform {
        let q = values.map { Int8(max(-127, min(127, $0 * 127))) }
        return Waveform(sampleRate: 1000, sampleCount: q.count,
                        levels: [Waveform.Level(samplesPerPeak: 1, low: q.map { -$0 }, high: q)])
    }

    func testSyncBySound() {
        var dice = RandomEditTests.Dice(state: 7)
        var loud: [Float] = []
        while loud.count < 60_000 {
            let quiet = Int.random(in: 50...600, using: &dice), burst = Int.random(in: 20...300, using: &dice)
            loud += Array(repeating: 0.02, count: quiet)
            let level = Float.random(in: 0.3...1, using: &dice)
            loud += (0..<burst).map { _ in level * Float.random(in: 0.7...1, using: &dice) }
        }
        let reference = waveform(Array(loud.prefix(60_000)))
        // Started recording 12.34 s after the reference, and stopped earlier.
        let later = waveform(Array(loud[12_340..<50_000]))
        let found = MulticamSyncMath.offset(of: later, against: reference)
        XCTAssertEqual(found.seconds, 12.34, accuracy: 0.02)
        // The other way: the reference started later.
        XCTAssertEqual(MulticamSyncMath.offset(of: reference, against: later).seconds, -12.34, accuracy: 0.02)
        let starts = MulticamSyncMath.starts(audio: [later, reference])
        XCTAssertEqual(starts[0].seconds, 12.34, accuracy: 0.02)
        XCTAssertEqual(starts[1], .zero)
        XCTAssertEqual(MulticamSyncMath.offset(of: waveform([]), against: reference), .zero)
    }

    func testMulticamClipSwitchesAngles() throws {
        var (p, video, audio, _, v1, _) = makeProject()
        let second = MediaItem(name: "cam B", kind: .video, fileName: "b.mov", duration: s(12), width: 1920,
                               height: 1080, frameRate: .fps30, hasAudio: true)
        p.media.append(second)
        let seq = try p.createMulticam(media: [video, second.id, audio], sync: .syncPoints([s(2), s(4), s(2)]))
        let info = try XCTUnwrap(p.nestedSequence(seq)?.multicam)
        XCTAssertEqual(info.angles.count, 3)
        XCTAssertNil(info.angles[2].videoTrackID)
        XCTAssertEqual(p.nestedSequence(seq)?.tracks.map(\.kind), [.video, .video, .audio, .audio, .audio])
        XCTAssertEqual(p.nestedSequence(seq)?.tracks[0].clips[0].start, s(2))
        XCTAssertEqual(p.nestedSequence(seq)?.tracks[1].clips[0].start, .zero)
        XCTAssertEqual(p.problems(), [])

        let clip = try p.insert(media: seq, inTrack: v1, at: .zero)
        let b = try p.switchAngle(clip.id, to: 1, at: s(5))
        XCTAssertEqual(p.clip(b)?.start, s(5))
        XCTAssertEqual(p.clip(b)?.multicamAngle, 1)
        XCTAssertEqual(p.linkedClips(of: b).map(\.multicamAngle), [1, 1])
        XCTAssertEqual(p.clip(clip.id)?.multicamAngle, nil)
        XCTAssertThrowsError(try p.switchAngle(b, to: 9, at: s(6)))
        XCTAssertEqual(p.problems(), [])

        // Before the cut angle 1 (cam A) is drawn, after it cam B only.
        let plan = RenderPlan.videoSegments(p)
        let at3 = plan.first { $0.range.contains(s(3)) }!, at7 = plan.first { $0.range.contains(s(7)) }!
        XCTAssertEqual(at3.layers[0].nested?.map(\.clip.mediaID), [video])
        XCTAssertEqual(at7.layers[0].nested?.map(\.clip.mediaID), [second.id])
        // Sound from the first angle throughout, unless it follows the picture.
        func heard(_ q: Project) -> [UUID] {
            q.flattenedForPlayback().audioTracks.filter { !$0.muted }.flatMap(\.clips)
                .filter { !q.isCompoundClip($0) && $0.start >= s(5) }.map(\.mediaID)
        }
        XCTAssertEqual(heard(p), [video])
        try p.setMulticamAudio(seq, angle: 0, followsVideo: true)
        XCTAssertEqual(heard(p), [second.id])
        XCTAssertEqual(p.problems(), [])
    }
}

import XCTest
@testable import EditorCore

/// Random scene, replace and layout edits for the random-edit test (EditTests.swift, cases 60–63).
enum SceneEdits {
    static func random<R: RandomNumberGenerator>(_ p: inout Project, case n: Int, clip: Clip?, time: Time, media: [UUID],
                                                 dice: inout R) throws {
        switch n {
        case 60:
            guard let clip else { return }
            let alignment: ReplaceAlignment = [.sourceIn, .sameSourceTime,
                                               .match(sourceTime: Time(seconds: Double.random(in: -2...70, using: &dice)),
                                                      timelineTime: time)].randomElement(using: &dice)!
            try p.replaceClipMedia(clip.id, with: media.randomElement(using: &dice)!, alignment: alignment,
                                   linkedSound: Int.random(in: 0..<4, using: &dice) > 0)
        case 61:
            try p.replaceMediaEverywhere(media.randomElement(using: &dice)!, with: media.randomElement(using: &dice)!)
        case 62:
            guard let clip else { return }
            let options = LayoutOptions(gap: Double.random(in: -0.1...0.3, using: &dice),
                                        margin: Double.random(in: -0.1...0.4, using: &dice),
                                        roundness: Double.random(in: -0.5...1.5, using: &dice),
                                        fill: Bool.random(using: &dice),
                                        slideIn: Bool.random(using: &dice) ? Time(seconds: Double.random(in: -1...20, using: &dice)) : nil)
            let box = PictureBox(centerX: Double.random(in: -1...1, using: &dice), centerY: Double.random(in: -1...1, using: &dice),
                                 width: Double.random(in: -0.5...1.5, using: &dice), height: Double.random(in: -0.5...1.5, using: &dice))
            switch Int.random(in: 0..<5, using: &dice) {
            case 0:
                var ids = p.layoutCandidates(at: time)
                if ids.isEmpty { ids = [clip.id] }
                try p.applySplitLayout(SplitLayout.allCases.randomElement(using: &dice)!, to: ids, options: options)
            case 1:
                try p.applyPictureInPicture(clip.id, corner: LayoutCorner.allCases.randomElement(using: &dice)!,
                                            size: Double.random(in: -0.5...1.5, using: &dice), options: options)
            case 2:
                try p.applyFacecam(clip.id, face: Bool.random(using: &dice) ? box : nil,
                                   corner: LayoutCorner.allCases.randomElement(using: &dice)!,
                                   size: Double.random(in: 0...1, using: &dice),
                                   shape: LayoutShape.allCases.randomElement(using: &dice)!, options: options)
            case 3:
                if p.tracks.count < 10 {
                    try p.applyFacecamSplit(clip.id, face: box, game: Bool.random(using: &dice) ? box : nil,
                                            faceShare: Double.random(in: -1...2, using: &dice), options: options)
                }
            default:
                try p.resetLayout(clip.id)
            }
        default:
            guard let clip else { return }
            let cuts = (0..<Int.random(in: 0...6, using: &dice)).map { _ in Time(seconds: Double.random(in: -1...65, using: &dice)) }
            if Bool.random(using: &dice) {
                try p.splitAtSceneCuts(clip.id, cuts: cuts)
            } else {
                try p.addSceneMarkers(for: clip.id, cuts: cuts)
            }
        }
    }
}

// MARK: - Scene detection

final class SceneDetectionTests: XCTestCase {
    /// A shot's colours: a histogram of 32 bins with most of its weight around one bin, and a little noise.
    private func shotHistogram(_ centre: Int, noise: Float, frame: Int, seed: Int) -> [Float] {
        var h = [Float](repeating: 0.002, count: 32)
        for k in -3...3 {
            let b = (centre + k + 32) % 32
            h[b] += Float(4 - abs(k))
        }
        // Repeatable noise per frame.
        var x = UInt64(frame * 7919 + seed * 104729 + 1)
        for i in h.indices {
            x = x &* 6364136223846793005 &+ 1442695040888963407
            h[i] *= 1 + noise * (Float(x >> 40) / Float(1 << 24) - 0.5)
        }
        return h
    }

    private let rate = FrameRate.fps30
    private let media = UUID()

    /// A signal of `count` frames at 30 fps whose histogram for each frame comes from `histogram`.
    private func signal(count: Int, flashWindow: Time = Time(seconds: 0.3), _ histogram: (Int) -> [Float]) -> SceneSignal {
        var b = SceneSignalBuilder(mediaID: media, range: TimeRange(start: .zero, duration: rate.time(ofFrame: Int64(count))),
                                   flashWindow: flashWindow)
        for i in 0..<count { b.add(time: rate.time(ofFrame: Int64(i)), histogram: histogram(i)) }
        return b.finish()
    }

    private func shots(_ starts: [Int], _ centres: [Int], noise: Float = 0.15) -> (Int) -> [Float] {
        { i in
            let shot = (starts.lastIndex { $0 <= i }) ?? 0
            return self.shotHistogram(centres[shot], noise: noise, frame: i, seed: shot)
        }
    }

    func testFindsHardCutsBetweenShots() {
        let sig = signal(count: 300, shots([0, 60, 150, 220], [2, 12, 22, 7]))
        XCTAssertEqual(sig.count, 300)
        XCTAssertEqual(sig.difference[0], 0)
        let cuts = sig.cuts()
        XCTAssertEqual(cuts.map(\.time), [60, 150, 220].map { rate.time(ofFrame: $0) })
        XCTAssertTrue(cuts.allSatisfy { $0.strength > 0.5 })
        // The shots cover everything read, back to back.
        let shots = sig.shots()
        XCTAssertEqual(shots.count, 4)
        XCTAssertEqual(shots.first?.start, .zero)
        XCTAssertEqual(shots.last?.end, sig.range.end)
        for (a, b) in zip(shots, shots.dropFirst()) { XCTAssertEqual(a.end, b.start) }
        // Only part of it.
        let part = TimeRange(start: rate.time(ofFrame: 100), end: rate.time(ofFrame: 200))
        XCTAssertEqual(sig.cuts(in: part).map(\.time), [rate.time(ofFrame: 150)])
        XCTAssertEqual(sig.shots(in: part).count, 2)
    }

    func testFlashesAreNotCuts() {
        // A one-frame flash at 100 and a two-frame one at 200, then the same shot again.
        let base = shots([0, 250], [4, 20], noise: 0.1)
        let sig = signal(count: 300) { i in
            if i == 100 || i == 200 || i == 201 { return self.shotHistogram(28, noise: 0.05, frame: i, seed: 9) }
            return base(i)
        }
        XCTAssertEqual(sig.cuts().map(\.time), [rate.time(ofFrame: 250)])
        // Without flash suppression the flashes count (one per flash: the shortest shot is half a second).
        let all = sig.cuts(SceneDetectionSettings(suppressFlashes: false)).map(\.time)
        XCTAssertTrue(all.contains(rate.time(ofFrame: 250)))
        XCTAssertGreaterThanOrEqual(all.count, 3)
        // A flash longer than the window is a shot of its own.
        let long = signal(count: 300, flashWindow: Time(seconds: 0.03)) { i in
            if i == 200 || i == 201 { return self.shotHistogram(28, noise: 0.05, frame: i, seed: 9) }
            return base(i)
        }
        XCTAssertTrue(long.cuts(SceneDetectionSettings(minimumShot: .zero)).map(\.time).contains(rate.time(ofFrame: 200)))
    }

    func testMovingCameraIsNotACutButACutDuringItIs() {
        // Colours drift a bin every 3 frames (a pan), with a cut at 150 to something else.
        let sig = signal(count: 300) { i in
            i < 150 ? self.shotHistogram(i / 3, noise: 0.2, frame: i, seed: 1)
                : self.shotHistogram(i / 3 + 16, noise: 0.2, frame: i, seed: 2)
        }
        XCTAssertEqual(sig.cuts().map(\.time), [rate.time(ofFrame: 150)])
    }

    func testMinimumShotKeepsTheStrongerCut() {
        // Shots at 0, 100 (weak change: close colours), 105 (strong change).
        let sig = signal(count: 300, shots([0, 100, 105], [0, 5, 20], noise: 0.05))
        let close = sig.cuts(SceneDetectionSettings(sensitivity: 1, minimumShot: Time(seconds: 1)))
        XCTAssertEqual(close.map(\.time), [rate.time(ofFrame: 105)])
        let both = sig.cuts(SceneDetectionSettings(sensitivity: 1, minimumShot: .zero))
        XCTAssertEqual(both.map(\.time), [rate.time(ofFrame: 100), rate.time(ofFrame: 105)])
        // None closer than the minimum to the ends.
        let late = signal(count: 300, shots([0, 290], [0, 20], noise: 0.05))
        XCTAssertEqual(late.cuts(SceneDetectionSettings(minimumShot: Time(seconds: 0.5))), [])
        XCTAssertEqual(late.cuts(SceneDetectionSettings(minimumShot: Time(seconds: 0.2))).map(\.time), [rate.time(ofFrame: 290)])
    }

    func testSensitivity() {
        // A small change of colours (a cut between two similar shots).
        let sig = signal(count: 300, shots([0, 150], [10, 12], noise: 0.02))
        let d = Double(sig.difference[150])
        XCTAssertGreaterThan(d, 0.15)
        XCTAssertLessThan(d, 0.5)
        XCTAssertEqual(sig.cuts(SceneDetectionSettings(sensitivity: 0)), [])
        XCTAssertEqual(sig.cuts(SceneDetectionSettings(sensitivity: 1)).map(\.time), [rate.time(ofFrame: 150)])
        // Out of range numbers are kept in.
        XCTAssertEqual(SceneDetectionSettings(sensitivity: .nan, minimumShot: Time(seconds: -3)).clamped,
                       SceneDetectionSettings(sensitivity: 0.5, minimumShot: .zero))
    }

    func testBuilderAndDistance() throws {
        XCTAssertEqual(SceneSignal.distance([1, 0], [0, 1]), 1)
        XCTAssertEqual(SceneSignal.distance([0.5, 0.5], [0.5, 0.5]), 0)
        XCTAssertEqual(SceneSignal.distance([1], [0.5, 0.5]), 1)
        XCTAssertEqual(SceneSignal.normalized([2, 2, .nan, -1]), [0.5, 0.5, 0, 0])
        XCTAssertEqual(SceneSignal.normalized([0, 0]), [])
        var b = SceneSignalBuilder(mediaID: media, range: TimeRange(start: .zero, duration: s(1)))
        b.add(time: s(0.1), histogram: [1, 0])
        b.add(time: s(0.1), histogram: [0, 1])   // not later: ignored
        b.add(time: s(0.05), histogram: [0, 1])
        b.add(time: s(0.2), histogram: [0, 1])
        XCTAssertEqual(b.frameCount, 2)
        let sig = b.finish()
        XCTAssertEqual(sig.difference, [0, 1])
        XCTAssertTrue(sig.covers(TimeRange(start: s(0.2), end: s(0.9))))
        XCTAssertFalse(sig.covers(TimeRange(start: s(0.2), end: s(1.5))))
        // Saved and read back.
        let data = try JSONEncoder().encode(sig)
        XCTAssertEqual(try JSONDecoder().decode(SceneSignal.self, from: data), sig)
        // Too little to decide on.
        XCTAssertEqual(SceneSignalBuilder(mediaID: media, range: TimeRange(start: .zero, duration: s(1))).finish().cuts(), [])
    }

    // MARK: On the timeline

    func testSplitAtSceneCutsSplitsLinkedSoundToo() throws {
        var (p, video, _, _, v1, _) = makeProject()
        let clip = try p.insert(media: video, inTrack: v1, at: s(1))
        try p.trimStart(clip.id, to: s(2))           // plays the media from 1 s
        try p.addEffect(.glow, to: clip.id)
        let pieces = try p.splitAtSceneCuts(clip.id, cuts: [s(0.5), s(3), s(7.5), s(9.9999), s(20)])
        XCTAssertEqual(pieces.count, 3)
        XCTAssertEqual(pieces[0], clip.id)
        XCTAssertEqual(p.clip(pieces[1])?.start, s(4))      // media 3 s is timeline 4 s
        XCTAssertEqual(p.clip(pieces[2])?.start, s(8.5))
        XCTAssertEqual(p.clip(pieces[2])?.sourceStart, s(7.5))
        for id in pieces { XCTAssertEqual(p.linkedClips(of: id).count, 2) }
        XCTAssertEqual(p.problems(), [])

        // Twice as fast: media 5 s is a second after the start.
        var (q, video2, _, _, w1, _) = makeProject()
        let fast = try q.insert(media: video2, inTrack: w1, at: .zero)
        try q.setSpeed(fast.id, 2)
        XCTAssertEqual(q.sceneCutTimes(in: fast.id, cuts: [s(2), s(2.01), s(9.99)]), [s(1)])
        // Backwards: media 2 s comes 4 s in.
        try q.setReversed(fast.id, true)
        XCTAssertEqual(q.sceneCutTimes(in: fast.id, cuts: [s(2)]), [s(4)])
        XCTAssertThrowsError(try q.splitAtSceneCuts(fast.id, cuts: [s(30)])) { XCTAssertEqual($0 as? EditError, .outOfRange) }
    }

    func testSceneMarkers() throws {
        var (p, video, _, image, v1, _) = makeProject()
        let clip = try p.insert(media: video, inTrack: v1, at: .zero)
        p.addMarker(at: s(4))
        let added = try p.addSceneMarkers(for: clip.id, cuts: [s(2), s(4), s(6)])
        XCTAssertEqual(added.map(\.time), [s(2), s(6)])
        XCTAssertEqual(added.map(\.name), ["Scene 2", "Scene 4"])
        XCTAssertEqual(p.markers.count, 3)
        // A picture has no scenes.
        let still = try p.insert(media: image, inTrack: v1, at: s(20))
        XCTAssertEqual(try p.addSceneMarkers(for: still.id, cuts: [s(1)]), [])
    }
}

// MARK: - Replace with clip

final class ReplaceClipTests: XCTestCase {
    /// The usual project plus a second, longer video with sound and a silent one.
    private func project() -> (Project, video: UUID, other: UUID, silent: UUID, audio: UUID, image: UUID, v1: UUID) {
        var (p, video, audio, image, v1, _) = makeProject()
        let other = MediaItem(name: "take 2", kind: .video, fileName: "b.mov", duration: s(30), width: 1280, height: 720,
                              frameRate: .fps30, hasAudio: true)
        let silent = MediaItem(name: "screen", kind: .video, fileName: "c.mov", duration: s(4), width: 1920, height: 1080,
                               frameRate: .fps30)
        p.media += [other, silent]
        return (p, video, other.id, silent.id, audio, image, v1)
    }

    func testReplaceKeepsEverythingButTheMedia() throws {
        var (p, video, other, _, _, _, v1) = project()
        let clip = try p.insert(media: video, inTrack: v1, at: s(1))
        try p.trimStart(clip.id, to: s(2))                       // media from 1 s
        try p.trimEnd(clip.id, to: s(6))                         // 4 s long
        try p.adjust(clip.id) { $0.transform.scale = 1.5; $0.color.exposure = 0.5; $0.opacity = 0.8 }
        try p.addEffect(.glow, to: clip.id)
        try p.setKeyframe(.x, of: clip.id, at: s(3), value: 0.25)  // media 2 s
        try p.addMask(.ellipse, to: clip.id)
        let before = p.clip(clip.id)!
        try p.setSourceIn(other, s(10))
        let ids = try p.replaceClipMedia(clip.id, with: other)
        XCTAssertEqual(ids.count, 2)
        let after = p.clip(clip.id)!
        XCTAssertEqual(after.mediaID, other)
        XCTAssertEqual(after.range, before.range)
        XCTAssertEqual(after.sourceStart, s(10))
        XCTAssertEqual(after.transform, before.transform)
        XCTAssertEqual(after.color, before.color)
        XCTAssertEqual(after.opacity, 0.8)
        XCTAssertEqual(after.effects.map(\.id), before.effects.map(\.id))
        XCTAssertEqual(after.masks.map(\.id), before.masks.map(\.id))
        // The keyframe stays a second into the clip.
        XCTAssertEqual(after.keyframes.x.map(\.time), [s(11)])
        XCTAssertEqual(after.value(of: .x, at: s(3)), 0.25)
        // The sound clip plays the new media's sound, in sync.
        let sound = p.linkedClips(of: clip.id).first { $0.id != clip.id }!
        XCTAssertEqual(sound.mediaID, other)
        XCTAssertEqual(sound.sourceStart, s(10))
        XCTAssertEqual(p.problems(), [])
        XCTAssertFalse(p.playsOwnSound(after))
    }

    func testAlignments() throws {
        var (p, video, other, _, _, _, v1) = project()
        let clip = try p.insert(media: video, inTrack: v1, at: .zero)
        try p.trimStart(clip.id, to: s(2))
        try p.trimEnd(clip.id, to: s(6))
        try p.setSpeed(clip.id, 2)                               // 2 s on the timeline, media 2…6 s
        var same = p
        try same.replaceClipMedia(clip.id, with: other, alignment: .sameSourceTime)
        XCTAssertEqual(same.clip(clip.id)?.sourceStart, s(2))
        XCTAssertEqual(same.clip(clip.id)?.speed, 2)
        // Match frame: media 20 s shows at timeline 3 s (one second in, at double speed: media starts at 18 s).
        var match = p
        try match.replaceClipMedia(clip.id, with: other, alignment: .match(sourceTime: s(20), timelineTime: s(3)))
        let c = match.clip(clip.id)!
        XCTAssertEqual(c.sourceStart, s(18))
        XCTAssertEqual(c.sourceTime(at: s(3)), s(20))
        // Past the end of the new media: moved earlier to fit (it needs 4 s of media).
        var late = p
        try late.replaceClipMedia(clip.id, with: other, alignment: .match(sourceTime: s(29), timelineTime: s(2)))
        XCTAssertEqual(late.clip(clip.id)?.sourceStart, s(26))
        XCTAssertEqual(late.problems(), [])
    }

    func testTooShortMediaIsRefused() throws {
        var (p, video, _, silent, _, _, v1) = project()
        let clip = try p.insert(media: video, inTrack: v1, at: .zero)  // 10 s; the silent one is 4 s
        let before = p
        XCTAssertThrowsError(try p.replaceClipMedia(clip.id, with: silent)) { XCTAssertEqual($0 as? EditError, .noRoom) }
        XCTAssertEqual(p, before)
        XCTAssertFalse(p.canReplace(clip.id, with: UUID()))
    }

    func testSilentVideoTakesTheSoundAway() throws {
        var (p, video, _, silent, _, _, v1) = project()
        let clip = try p.insert(media: video, inTrack: v1, at: .zero)
        try p.trimEnd(clip.id, to: s(3))
        try p.replaceClipMedia(clip.id, with: silent)
        XCTAssertEqual(p.linkedClips(of: clip.id).count, 1)
        XCTAssertEqual(p.audioTracks.flatMap(\.clips).count, 0)
        XCTAssertEqual(p.clip(clip.id)?.linkID, nil)
        XCTAssertEqual(p.problems(), [])
    }

    func testPictureForVideo() throws {
        var (p, video, _, _, _, image, v1) = project()
        let clip = try p.insert(media: video, inTrack: v1, at: .zero)
        try p.trimEnd(clip.id, to: s(8))
        try p.slip(clip.id, toSourceStart: s(2))
        try p.setSpeed(clip.id, 2)                               // media 2…10 s in 4 s
        try p.setKeyframe(.opacity, of: clip.id, at: s(1), value: 0.5)   // media 4 s
        try p.replaceClipMedia(clip.id, with: image)
        let c = p.clip(clip.id)!
        XCTAssertEqual(c.speed, 1)
        XCTAssertEqual(c.sourceStart, .zero)
        XCTAssertEqual(c.duration, s(4))
        XCTAssertEqual(c.keyframes.opacity.map(\.time), [s(1)])  // a second into the clip, still
        XCTAssertEqual(p.audioTracks.flatMap(\.clips), [])
        XCTAssertEqual(p.problems(), [])
        // And back to a video: it plays from the in mark at normal speed.
        try p.replaceClipMedia(clip.id, with: video)
        XCTAssertEqual(p.clip(clip.id)?.sourceStart, .zero)
        XCTAssertEqual(p.clip(clip.id)?.keyframes.opacity.map(\.time), [s(1)])
        XCTAssertEqual(p.problems(), [])
    }

    func testSoundOnlyAndKeepingTheOldSound() throws {
        var (p, video, other, _, audio, _, v1) = project()
        let clip = try p.insert(media: video, inTrack: v1, at: .zero)
        let sound = p.linkedClips(of: clip.id).first { $0.id != clip.id }!
        // Music in place of the sound clip: the picture stays, silent and on its own.
        var music = p
        try music.replaceClipMedia(sound.id, with: audio)
        XCTAssertEqual(music.clip(sound.id)?.mediaID, audio)
        XCTAssertEqual(music.clip(clip.id)?.mediaID, video)
        XCTAssertEqual(music.clip(clip.id)?.muted, true)
        XCTAssertNil(music.clip(clip.id)?.linkID)
        XCTAssertEqual(music.problems(), [])
        // Music can't go on the picture's track.
        XCTAssertThrowsError(try music.replaceClipMedia(clip.id, with: audio)) { XCTAssertEqual($0 as? EditError, .wrongTrackKind) }
        // Only the picture: the old sound plays on, the new picture is silent.
        try p.replaceClipMedia(clip.id, with: other, linkedSound: false)
        XCTAssertEqual(p.clip(clip.id)?.mediaID, other)
        XCTAssertEqual(p.clip(clip.id)?.muted, true)
        XCTAssertEqual(p.clip(sound.id)?.mediaID, video)
        XCTAssertNil(p.clip(sound.id)?.linkID)
        XCTAssertEqual(p.problems(), [])
    }

    func testTitlesLockedTracksAndStabilisation() throws {
        var (p, video, other, _, _, _, v1) = project()
        let title = try p.insertTitle(TitleContent(text: "Hi"), inTrack: v1, at: s(20), duration: s(2))
        XCTAssertThrowsError(try p.replaceClipMedia(title.id, with: other)) { XCTAssertEqual($0 as? EditError, .wrongTrackKind) }
        let clip = try p.insert(media: video, inTrack: v1, at: .zero)
        XCTAssertThrowsError(try p.replaceClipMedia(clip.id, with: title.mediaID)) { XCTAssertEqual($0 as? EditError, .wrongTrackKind) }
        try p.setStabilization(Stabilization(analysisID: UUID(), clipID: clip.id, sourceRange: clip.sourceRange), of: clip.id)
        var replaced = p
        try replaced.replaceClipMedia(clip.id, with: other)
        XCTAssertNil(replaced.clip(clip.id)?.stabilization)
        // The same media again keeps it (a new start in it).
        try p.replaceClipMedia(clip.id, with: video, alignment: .sameSourceTime)
        XCTAssertNotNil(p.clip(clip.id)?.stabilization)
        p.tracks[0].locked = true
        XCTAssertThrowsError(try p.replaceClipMedia(clip.id, with: other)) { XCTAssertEqual($0 as? EditError, .trackLocked) }
    }

    func testReplaceEverywhere() throws {
        var (p, video, other, silent, _, _, v1) = project()
        let a = try p.insert(media: video, inTrack: v1, at: .zero)
        try p.trimEnd(a.id, to: s(3))
        let b = try p.insert(media: video, inTrack: v1, at: s(5))
        try p.trimStart(b.id, to: s(7))
        try p.trimEnd(b.id, to: s(9))
        let long = try p.insert(media: video, inTrack: v1, at: s(20))    // 10 s: longer than the silent media
        var everywhere = p
        let report = try everywhere.replaceMediaEverywhere(video, with: other)
        XCTAssertEqual(Set(report.replaced).count, 6)                      // three pictures and their sounds
        XCTAssertEqual(report.skipped, [])
        XCTAssertEqual(everywhere.clip(b.id)?.sourceStart, s(2))           // same media time
        XCTAssertFalse(everywhere.tracks.flatMap(\.clips).contains { $0.mediaID == video })
        XCTAssertEqual(everywhere.problems(), [])
        // Into a shorter one: the long clip stays.
        let short = try p.replaceMediaEverywhere(video, with: silent)
        XCTAssertEqual(Set(short.skipped), Set(p.linkedClips(of: long.id).map(\.id)))   // the picture and its sound
        XCTAssertEqual(p.clip(long.id)?.mediaID, video)
        XCTAssertEqual(p.clip(a.id)?.mediaID, silent)
        XCTAssertEqual(p.problems(), [])
    }

    func testReplaceEverywhereReachesNestedSequences() throws {
        var (p, video, other, _, _, _, v1) = project()
        let clip = try p.insert(media: video, inTrack: v1, at: .zero)
        let compound = try p.nest(clipIDs: [clip.id])
        let seq = p.clip(compound)!.mediaID
        let outside = try p.insert(media: video, inTrack: v1, at: s(30))
        try p.replaceMediaEverywhere(video, with: other)
        XCTAssertEqual(p.clip(outside.id)?.mediaID, other)
        let inside = p.nestedSequence(seq)!.tracks.flatMap(\.clips)
        XCTAssertFalse(inside.isEmpty)
        XCTAssertTrue(inside.allSatisfy { $0.mediaID == other })
        XCTAssertEqual(p.problems(), [])
    }

    func testASequencePutInAtTheSameSourceTimeStartsOnAFrame() throws {
        var (p, video, other, _, _, _, v1) = project()
        let clip = try p.insert(media: video, inTrack: v1, at: .zero)
        let nested = try p.nest(clipIDs: [clip.id])
        let seq = try XCTUnwrap(p.clip(nested)).mediaID
        let take = try p.insert(media: other, inTrack: v1, at: s(20))
        // Between two of the project's frames in its media (made at another rate).
        let t = p.tracks.firstIndex { $0.id == v1 }!, c = p.tracks[t].clips.firstIndex { $0.id == take.id }!
        p.tracks[t].clips[c].sourceStart = Time(flicks: s(1).flicks + 12_345)
        p.tracks[t].clips[c].duration = s(2)
        let ids = try p.replaceClipMedia(take.id, with: seq, alignment: .sameSourceTime, linkedSound: false)
        let compound = try XCTUnwrap(p.clip(ids[0]))
        XCTAssertEqual(compound.sourceStart, s(1), "on the frame before")
        try p.unnest(compound.id)
        XCTAssertEqual(p.problems(), [], "its content lands on frames")
    }
}

// MARK: - Layouts

final class LayoutTests: XCTestCase {
    private func project(width: Int = 1920, height: Int = 1080) -> (Project, video: UUID, v1: UUID, v2: UUID) {
        var (p, video, _, _, v1, _) = makeProject()
        p.settings = ProjectSettings(width: width, height: height, frameRate: .fps30)
        let v2 = p.addTrack(.video)
        return (p, video, v1, v2)
    }

    private func close(_ a: Double, _ b: Double, _ line: UInt = #line) {
        XCTAssertEqual(a, b, accuracy: 1e-6, line: line)
    }

    func testCells() {
        let halves = SplitLayout.sideBySide.cells(frameWidth: 1920, frameHeight: 1080, options: LayoutOptions(gap: 0))
        XCTAssertEqual(halves, [LayoutCell(x: 0, y: 0, width: 0.5, height: 1), LayoutCell(x: 0.5, y: 0, width: 0.5, height: 1)])
        // A gap of 1 % of 1080 px between them.
        let gapped = SplitLayout.sideBySide.cells(frameWidth: 1920, frameHeight: 1080)
        close((gapped[1].x - gapped[0].maxX) * 1920, 10.8)
        close(gapped[1].maxX, 1)
        // Margins all round.
        let grid = SplitLayout.grid.cells(frameWidth: 1000, frameHeight: 1000, options: LayoutOptions(gap: 0.1, margin: 0.05))
        XCTAssertEqual(grid.count, 4)
        close(grid[0].x, 0.05); close(grid[3].maxY, 0.95); close(grid[1].x - grid[0].maxX, 0.1)
        // One big and two small follows the frame's shape.
        let wide = SplitLayout.oneAndTwo.cells(frameWidth: 1920, frameHeight: 1080, options: LayoutOptions(gap: 0))
        XCTAssertEqual(wide[0], LayoutCell(x: 0, y: 0, width: 0.5, height: 1))
        let tall = SplitLayout.oneAndTwo.cells(frameWidth: 1080, frameHeight: 1920, options: LayoutOptions(gap: 0))
        XCTAssertEqual(tall[0], LayoutCell(x: 0, y: 0, width: 1, height: 0.5))
        XCTAssertEqual(tall[2], LayoutCell(x: 0.5, y: 0.5, width: 0.5, height: 0.5))
        for layout in SplitLayout.allCases {
            XCTAssertEqual(layout.cells(frameWidth: 1080, frameHeight: 1920).count, layout.cellCount)
        }
        XCTAssertEqual(SplitLayout.twoUp(for: ProjectSettings(width: 1080, height: 1920)), .stacked)
        XCTAssertEqual(SplitLayout.twoUp(for: ProjectSettings()), .sideBySide)
    }

    /// Where the shown part's corners land in the frame (frame shares from the top-left corner).
    private func shownCorners(_ p: Project, _ clip: Clip, _ box: PictureBox) -> (minX: Double, minY: Double, maxX: Double, maxY: Double) {
        let a = p.framePoint(of: clip, pictureX: box.centerX - box.width / 2, pictureY: box.centerY - box.height / 2, at: clip.start)
        let b = p.framePoint(of: clip, pictureX: box.centerX + box.width / 2, pictureY: box.centerY + box.height / 2, at: clip.start)
        return (a.x + 0.5, a.y + 0.5, b.x + 0.5, b.y + 0.5)
    }

    func testSideBySideFillsEachHalf() throws {
        var (p, video, v1, v2) = project()
        let low = try p.insert(media: video, inTrack: v1, at: .zero)
        let high = try p.insert(media: video, inTrack: v2, at: .zero)
        XCTAssertEqual(p.layoutCandidates(at: s(1)), [high.id, low.id])
        try p.applySplitLayout(.sideBySide, to: p.layoutCandidates(at: s(1)), options: LayoutOptions(gap: 0))
        let h = p.clip(high.id)!
        close(h.transform.scale, 1)
        close(h.transform.x, -0.25)
        XCTAssertEqual(h.masks.count, 1)
        close(h.masks[0].width.value, 0.5); close(h.masks[0].height.value, 1)
        let box = PictureBox(centerX: h.masks[0].centerX.value, centerY: h.masks[0].centerY.value,
                             width: h.masks[0].width.value, height: h.masks[0].height.value)
        let c = shownCorners(p, h, box)
        close(c.minX, 0); close(c.maxX, 0.5); close(c.minY, 0); close(c.maxY, 1)
        close(p.clip(low.id)!.transform.x, 0.25)
        XCTAssertEqual(p.problems(), [])
        // Again with another layout: still one layout mask, and a feathered mask of the user's stays.
        let user = try p.addMask(.ellipse, to: high.id)
        try p.applySplitLayout(.stacked, to: [high.id, low.id])
        XCTAssertEqual(p.clip(high.id)!.masks.count, 2)
        XCTAssertTrue(p.clip(high.id)!.masks.contains { $0.id == user.id })
        try p.resetLayout(high.id)
        XCTAssertEqual(p.clip(high.id)!.masks.map(\.id), [user.id])
        XCTAssertEqual(p.clip(high.id)!.transform, .identity)
    }

    func testVerticalProjectStacked() throws {
        var (p, video, v1, v2) = project(width: 1080, height: 1920)
        let low = try p.insert(media: video, inTrack: v1, at: .zero)
        let high = try p.insert(media: video, inTrack: v2, at: .zero)
        try p.applySplitLayout(.stacked, to: [high.id, low.id], options: LayoutOptions(gap: 0))
        for (id, top) in [(high.id, 0.0), (low.id, 0.5)] {
            let clip = p.clip(id)!
            let m = clip.masks[0]
            let c = shownCorners(p, clip, PictureBox(centerX: m.centerX.value, centerY: m.centerY.value,
                                                     width: m.width.value, height: m.height.value))
            close(c.minX, 0); close(c.maxX, 1); close(c.minY, top); close(c.maxY, top + 0.5)
        }
        // A 16:9 picture filling a 1080 × 960 cell: its sides are cut.
        close(p.clip(high.id)!.masks[0].height.value, 1)
        XCTAssertLessThan(p.clip(high.id)!.masks[0].width.value, 0.7)
        XCTAssertEqual(p.problems(), [])
    }

    func testFitInsideACellNeedsNoCrop() throws {
        var (p, video, v1, _) = project()
        let clip = try p.insert(media: video, inTrack: v1, at: .zero)
        try p.applySplitLayout(.sideBySide, to: [clip.id], options: LayoutOptions(gap: 0, fill: false))
        let c = p.clip(clip.id)!
        close(c.transform.scale, 0.5)
        XCTAssertEqual(c.masks, [])
    }

    func testPictureInPictureAndSlideIn() throws {
        var (p, video, v1, v2) = project()
        _ = try p.insert(media: video, inTrack: v1, at: .zero)
        let inset = try p.insert(media: video, inTrack: v2, at: .zero)
        try p.applyPictureInPicture(inset.id, corner: .bottomRight, size: 0.25,
                                    options: LayoutOptions(margin: 0.05, roundness: 0.2, slideIn: s(0.5)))
        let c = p.clip(inset.id)!
        close(c.transform.scale, 0.25)
        // 5 % of 1080 px from the bottom-right corner.
        close(c.transform.x, 0.5 - 54.0 / 1920 - 0.125)
        close(c.transform.y, 0.5 - 54.0 / 1080 - 0.125)
        XCTAssertEqual(c.masks.count, 1)
        close(c.masks[0].width.value, 1); close(c.masks[0].roundness.value, 0.2)
        // It slides in from the right over half a second.
        XCTAssertEqual(c.keyframes.x.map(\.time), [.zero, s(0.5)])
        XCTAssertGreaterThan(c.value(of: .x, at: .zero), 0.5)
        close(c.value(of: .x, at: s(0.5)), c.transform.x)
        XCTAssertEqual(c.keyframes.x[0].easing, .easeOut)
        XCTAssertEqual(p.problems(), [])
    }

    func testFacecam() throws {
        var (p, video, v1, v2) = project()
        _ = try p.insert(media: video, inTrack: v1, at: .zero)
        let cam = try p.insert(media: video, inTrack: v2, at: .zero)
        let face = PictureBox(centerX: 0.25, centerY: -0.2, width: 0.2, height: 0.3)
        try p.applyFacecam(cam.id, face: face, corner: .topLeft, size: 0.2, shape: .circle)
        let c = p.clip(cam.id)!
        XCTAssertEqual(c.masks.first?.shape, .ellipse)
        // The face's centre is the cell's centre, and the cell is square in pixels.
        let cell = p.pictureInPictureCell(for: c, corner: .topLeft, size: 0.2, region: face, shape: .circle)
        close(cell.width * 1920, cell.height * 1080)
        let centre = p.framePoint(of: c, pictureX: c.masks[0].centerX.value, pictureY: c.masks[0].centerY.value, at: .zero)
        close(centre.x + 0.5, cell.centerX); close(centre.y + 0.5, cell.centerY)
        XCTAssertEqual(p.problems(), [])
    }

    func testFacecamSplitForVerticalVideo() throws {
        var (p, video, v1, _) = project(width: 1080, height: 1920)
        let game = try p.insert(media: video, inTrack: v1, at: .zero)
        let face = PictureBox(centerX: 0.35, centerY: 0.3, width: 0.25, height: 0.3)
        let copyID = try p.applyFacecamSplit(game.id, face: face, faceShare: 0.4, options: LayoutOptions(gap: 0))
        let copy = p.clip(copyID)!
        XCTAssertTrue(copy.muted)
        XCTAssertNil(copy.linkID)
        XCTAssertEqual(copy.range, game.range)
        // On a video track above the game.
        let tracks = p.tracks.map(\.id)
        let copyTrack = p.tracks.firstIndex { $0.clips.contains { $0.id == copyID } }!
        XCTAssertGreaterThan(copyTrack, tracks.firstIndex(of: v1)!)
        // The face fills the top 40 %, the game the rest.
        let m = copy.masks[0]
        let top = shownCorners(p, copy, PictureBox(centerX: m.centerX.value, centerY: m.centerY.value, width: m.width.value, height: m.height.value))
        close(top.minY, 0); close(top.maxY, 0.4); close(top.minX, 0); close(top.maxX, 1)
        let g = p.clip(game.id)!, gm = g.masks[0]
        let bottom = shownCorners(p, g, PictureBox(centerX: gm.centerX.value, centerY: gm.centerY.value, width: gm.width.value, height: gm.height.value))
        close(bottom.minY, 0.4); close(bottom.maxY, 1)
        // The sound still plays once, from the game's linked sound clip.
        XCTAssertEqual(p.audioTracks.flatMap(\.clips).count, 1)
        XCTAssertEqual(p.problems(), [])
    }

    func testRefusals() throws {
        var (p, video, v1, _) = project()
        let clip = try p.insert(media: video, inTrack: v1, at: .zero)
        let sound = p.linkedClips(of: clip.id).first { $0.id != clip.id }!
        XCTAssertThrowsError(try p.applyPictureInPicture(sound.id, corner: .topLeft)) { XCTAssertEqual($0 as? EditError, .wrongTrackKind) }
        XCTAssertThrowsError(try p.applySplitLayout(.grid, to: [])) { XCTAssertEqual($0 as? EditError, .noSuchClip) }
        p.tracks[0].locked = true
        let before = p
        XCTAssertThrowsError(try p.applySplitLayout(.sideBySide, to: [clip.id])) { XCTAssertEqual($0 as? EditError, .trackLocked) }
        XCTAssertEqual(p, before)
    }
}

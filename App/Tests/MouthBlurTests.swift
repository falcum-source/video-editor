import EditorCore
import Foundation
import XCTest
@testable import Editor

final class MouthBlurTests: XCTestCase {
    private func fixture(rate: FrameRate = .fps30, speed: Double = 1.5, reversed: Bool = false,
                         ramp: Bool = false, aligned: Bool = false) throws -> (Project, TimelineWord) {
        var p = Project(name: "Live", settings: ProjectSettings(frameRate: rate))
        let length = Time(seconds: 12)
        let camera = MediaItem(name: "Camera", kind: .video, fileName: "camera.mov", duration: length,
                               width: 1920, height: 1080, frameRate: .fps30)
        let mic = MediaItem(name: "Mic", kind: .audio, fileName: "mic.m4a", duration: length, hasAudio: true)
        p.media = [camera, mic]
        let start = rate.time(ofFrame: 30), duration = rate.time(ofFrame: 60)
        var video = Clip(mediaID: camera.id, start: start, duration: duration,
                         sourceStart: Time(seconds: 2), speed: speed)
        video.reversed = reversed
        let audio = Clip(mediaID: mic.id, start: start, duration: duration, sourceStart: Time(seconds: 5))
        p.tracks = [Track(kind: .video, name: "V1", clips: [video]), Track(kind: .audio, name: "A1", clips: [audio])]
        try p.link([video.id, audio.id])
        if ramp {
            _ = try p.setSpeedRamp(video.id, [SpeedKey(time: .zero, speed: 0.75),
                                              SpeedKey(time: rate.time(ofFrame: 50), speed: 1.5)])
        }
        let sound = try XCTUnwrap(p.clip(audio.id))
        let a = sound.sourceTime(at: rate.time(ofFrame: 45) + (aligned ? .zero : Time(seconds: 0.005)))
        let b = sound.sourceTime(at: rate.time(ofFrame: 57))
        let phrase = TranscriptWord(text: "secret", start: min(a, b), duration: max(a, b) - min(a, b))
        let file = Transcript(mediaID: mic.id, locale: "en", words: [phrase])
        let word = try XCTUnwrap(sound.timelineWords(file, trackID: p.audioTracks[0].id).first)
        return (p, word)
    }

    private func mouth(frame: Int64) throws -> PictureBox {
        let face = CGRect(x: frame.isMultiple(of: 2) ? 0.1 : 0.55, y: 0.2, width: 0.3, height: 0.4)
        return try XCTUnwrap(MouthBlur.lips(face: face, points: [
            CGPoint(x: 0.3, y: 0.2), CGPoint(x: 0.7, y: 0.2), CGPoint(x: 0.5, y: 0.3)
        ]))
    }

    func testMovingLipsCoverTheDisplayedSourceFrameThroughReframeRampAndReverse() throws {
        let sourceRate = FrameRate.fps30
        for (rate, speed, reverse, ramp) in [(FrameRate.fps30, 1.5, false, false), (.fps30, 1.5, true, false),
                                            (.fps60, 0.5, false, false), (.ntsc30, 1.0, true, true)] {
            var (p, word) = try fixture(rate: rate, speed: speed, reversed: reverse, ramp: ramp, aligned: reverse)
            let target = try XCTUnwrap(MouthBlur(project: p, word: word))
            var observations = MouthBlur.Observations(target)
            let first = sourceRate.frameIndex(at: target.readRange.start)
            let last = sourceRate.frameIndex(at: target.readRange.end)
            for i in first...last {
                let frame = TimeRange(start: sourceRate.time(ofFrame: i), duration: sourceRate.frame)
                XCTAssertTrue(observations.record(frame: frame, mouths: [try mouth(frame: i)]))
            }
            let path = try XCTUnwrap(observations.path)
            try target.apply(path, to: &p)
            try p.autoReframe(target.clipID, subject: path, zoom: 0.4)
            let video = try XCTUnwrap(p.clip(target.clipID))
            let mask = try XCTUnwrap(video.masks.first)
            XCTAssertEqual(mask.mode, .blur)
            XCTAssertTrue(p.problems().isEmpty, "\(p.problems())")
            for i in 42...60 {
                let time = rate.time(ofFrame: Int64(i)), source = video.sourceTime(at: time)
                let shown = TimeRange(start: time, duration: rate.frame).overlaps(word.range)
                XCTAssertEqual(mask.value(.opacity, at: source), shown ? 1 : 0)
                guard shown else { continue }
                let frame = sourceRate.frameIndex(at: source - (reverse ? Time(flicks: 1) : .zero))
                let box = try mouth(frame: frame)
                XCTAssertEqual(mask.value(.centerX, at: source), box.centerX, accuracy: 0.0001)
                XCTAssertEqual(mask.value(.centerY, at: source), 0.2, accuracy: 0.0001)
                XCTAssertEqual(mask.coverage(x: 1920 * (box.centerX + 0.5), y: 1080 * (box.centerY + 0.5),
                                             pictureWidth: 1920, pictureHeight: 1080, at: source), 1)
            }
        }
    }

    func testMirroredPortraitAfterTreatmentProtectsBothCopies() throws {
        var (project, word) = try fixture(speed: 1, aligned: true)
        let target = try XCTUnwrap(MouthBlur(project: project, word: word))
        let path = TrackedPath((0..<12).map { i in
            let time = target.source.start + FrameRate.fps30.time(ofFrame: Int64(i))
            let face = PictureBox(centerX: -0.30 + Double(i) * 0.005, centerY: 0.1, width: 0.08, height: 0.04)
            return TrackSample(time: time, box: face)
        })
        try target.apply(path, to: &project)
        let at = try XCTUnwrap(project.locate(target.clipID))
        var video = project.tracks[at.track].clips[at.clip]
        XCTAssertFalse(video.movesTrackedRedaction)
        video.effects = [Effect(kind: .crop)]
        XCTAssertFalse(video.movesTrackedRedaction)
        video.effects.append(Effect(kind: .mirror))
        XCTAssertTrue(video.movesTrackedRedaction)
        let mask = try XCTUnwrap(video.masks.first)
        for sample in path.samples {
            func covered(_ x: Double) -> Bool {
                mask.coverage(x: 1080 * (0.5 + x), y: 1920 * 0.6, pictureWidth: 1080,
                              pictureHeight: 1920, at: sample.time) == 1
            }
            XCTAssertFalse(covered(-sample.box.centerX), "Post-effect mask misses the reflection")
            XCTAssertTrue(video.movesTrackedRedaction && covered(sample.box.centerX))
        }
        video.effects[1].enabled = false
        XCTAssertFalse(video.movesTrackedRedaction)
        video.effects[1] = Effect(kind: .kaleidoscope)
        video.masks[0].mode = .cut
        XCTAssertFalse(video.movesTrackedRedaction)
    }

    func testOnlyActiveTrackedFramesSuppressBlendingAcrossMovingLips() throws {
        for reverse in [false, true] {
            var (project, word) = try fixture(speed: 0.5, reversed: reverse, aligned: true)
            let target = try XCTUnwrap(MouthBlur(project: project, word: word))
            let rate = FrameRate.fps30
            let path = try TrackedPath((0..<6).map { i in
                TrackSample(time: target.source.start + rate.time(ofFrame: i), box: try mouth(frame: i))
            })
            try target.apply(path, to: &project)
            var video = try XCTUnwrap(project.clip(target.clipID))
            for quality in [SlowMotionQuality.opticalFlow, .frameBlending] {
                video.slowMotionQuality = quality
                var protected = 0
                for i in 42...60 {
                    let time = rate.time(ofFrame: Int64(i))
                    let mix = video.slowMotionMix(at: time, mediaFrame: rate.frame, mediaLength: Time(seconds: 12))
                    guard let mix, mix > 0.01 else { continue }
                    XCTAssertEqual(video.allowsInterpolation(at: time), !word.range.contains(time))
                    if !video.allowsInterpolation(at: time) { protected += 1 }
                }
                XCTAssertEqual(protected, 6)
            }
            video.masks[0].mode = .cut
            XCTAssertTrue(video.allowsInterpolation(at: word.start))
        }
    }

    func testLongHeldPrerollSampleCoversStartOfVariableRateWord() throws {
        let (project, word) = try fixture()
        let target = try XCTUnwrap(MouthBlur(project: project, word: word))
        var observations = MouthBlur.Observations(target)
        let late = target.source.start + Time(seconds: 0.04)
        let held = TimeRange(start: target.readRange.start - Time(seconds: 0.15), end: late)
        XCTAssertTrue(observations.record(frame: held, mouths: [try mouth(frame: 0)]))
        XCTAssertTrue(observations.record(frame: TimeRange(start: late, end: target.source.end),
                                          mouths: [try mouth(frame: 1)]))
        let path = try XCTUnwrap(observations.path)
        XCTAssertEqual(path.samples.map(\.time), [target.source.start, late])
    }

    func testConflictingPicturesCannotReplaceAnAlreadyObservedFace() throws {
        let (project, word) = try fixture()
        let target = try XCTUnwrap(MouthBlur(project: project, word: word))
        let start = target.source.start, step = target.nominalFrame
        let first = try mouth(frame: 0), other = try mouth(frame: 1)
        for next in [start, start - step, start + step.scaled(by: 0.5)] {
            var observations = MouthBlur.Observations(target)
            XCTAssertTrue(observations.record(frame: TimeRange(start: start, duration: step), mouths: [first]))
            XCTAssertFalse(observations.record(frame: TimeRange(start: next, end: target.source.end), mouths: [other]))
            XCTAssertNil(observations.path)
        }

        // Permit rounding at a real sample seam. A second box for the
        // final sample must still invalidate the entire completed path.
        var seam = MouthBlur.Observations(target)
        let second = TimeRange(start: start + step - Time(seconds: 0.0005), end: target.source.end)
        XCTAssertTrue(seam.record(frame: TimeRange(start: start, duration: step), mouths: [first]))
        XCTAssertTrue(seam.record(frame: second, mouths: [other]))
        XCTAssertNotNil(seam.path)
        XCTAssertFalse(seam.record(frame: second, mouths: [first]))
        XCTAssertNil(seam.path)
    }

    func testIncompleteOrAmbiguousObservationsCannotProduceAMask() throws {
        let (project, word) = try fixture()
        let target = try XCTUnwrap(MouthBlur(project: project, word: word))
        let start = target.source.start, step = target.nominalFrame
        let box = try mouth(frame: 0)
        for missing in [[PictureBox?](), [nil], [box, box], [box, nil]] {
            var observations = MouthBlur.Observations(target)
            XCTAssertTrue(observations.record(frame: TimeRange(start: start, duration: step), mouths: [box]))
            XCTAssertNil(observations.path)
            XCTAssertFalse(observations.record(frame: TimeRange(start: start + step, duration: step), mouths: missing))
            XCTAssertNil(observations.path)
        }
        var gap = MouthBlur.Observations(target)
        XCTAssertTrue(gap.record(frame: TimeRange(start: start, duration: step), mouths: [box]))
        XCTAssertFalse(gap.record(frame: TimeRange(start: start + step + step, end: target.source.end), mouths: [box]))
        XCTAssertNil(gap.path)
        XCTAssertNil(MouthBlur.lips(face: .zero, points: []))
    }

    func testLockedPictureRollsBackCensorAndMissingPictureCannotBeAnalysed() throws {
        var (p, word) = try fixture()
        let sound = try XCTUnwrap(p.clip(word.clipID))
        let spoken = TranscriptWord(text: word.text, start: sound.sourceTime(at: word.start), duration: word.range.duration)
        let files = [word.mediaID: Transcript(mediaID: word.mediaID, locale: "en", words: [spoken])]
        let cleanup = CaptionCleanup(profanity: .mask, extraProfanity: [word.text])
        let target = try XCTUnwrap(MouthBlur(project: p, word: word))
        let frame = target.nominalFrame
        var observations = MouthBlur.Observations(target)
        let box = try mouth(frame: 0)
        var cursor = target.source.start
        while cursor < target.source.end {
            XCTAssertTrue(observations.record(frame: TimeRange(start: cursor, duration: frame), mouths: [box]))
            cursor += frame
        }
        let path = try XCTUnwrap(observations.path)
        let index = try XCTUnwrap(p.locate(target.clipID)).track
        p.tracks[index].locked = true
        var history = History(p)
        XCTAssertThrowsError(try history.perform("Auto censor") { next in
            try next.autoCensor(files, choices: [word.id: .mute], cleanup: cleanup, pitch: 800, level: 0.3)
            XCTAssertEqual(next.clip(word.clipID)?.censors?.first?.sound, .mute)
            try target.apply(path, to: &next)
        }) { error in XCTAssertEqual(error as? EditError, .trackLocked) }
        XCTAssertEqual(history.project, p)
        XCTAssertFalse(history.canUndo)
        p.tracks[index].locked = false
        p.tracks[index].hidden = true
        XCTAssertNil(MouthBlur(project: p, word: word))
        p.tracks[index].hidden = false
        p.tracks[index].clips[0].isEnabled = false
        XCTAssertNil(MouthBlur(project: p, word: word))
        p.tracks[index].clips[0].isEnabled = true
        p.tracks[index].clips[0].freeze = true
        XCTAssertNil(MouthBlur(project: p, word: word))
    }

    func testReverseWarnsAndExplicitRescanKeepsIdentityAndCustomMasks() throws {
        let rate = FrameRate.fps30
        var p = Project(name: "Review", settings: ProjectSettings(frameRate: rate))
        let item = MediaItem(name: "Video", kind: .video, fileName: "scene.mov", duration: Time(seconds: 5),
                             width: 1920, height: 1080, frameRate: rate, hasAudio: true)
        p.media = [item]
        let id = try p.insert(media: item.id, inTrack: p.videoTracks[0].id, at: .zero).id
        let phrase = TranscriptWord(text: "secret", start: Time(seconds: 1.5), duration: Time(seconds: 1))
        let files = [item.id: Transcript(mediaID: item.id, locale: "en", words: [phrase])]
        let cleanup = CaptionCleanup(profanity: .mask, extraProfanity: ["secret"])
        let word = try XCTUnwrap(p.censorHits(files, cleanup: cleanup).first)
        let target = try XCTUnwrap(MouthBlur(project: p, word: word))
        let path = try TrackedPath((45..<75).map { frame in
            TrackSample(time: rate.time(ofFrame: frame), box: try mouth(frame: frame))
        })
        let pcm = WordCensor.encode([0.2, -0.2], reverse: true)
        var reverseAudio = p
        try reverseAudio.autoCensor(files, choices: [word.id: .reverse], cleanup: cleanup, pitch: 880, level: 0.5,
                                    replacements: [word.id: [0: pcm]])
        XCTAssertTrue(MouthBlur.reversalWarning(in: reverseAudio, clipID: id)?.contains("Mute or Bleep") == true)
        try p.autoCensor(files, choices: [word.id: .mute], cleanup: cleanup, pitch: 880, level: 0.5)
        XCTAssertNil(MouthBlur.reversalWarning(in: p, clipID: id))
        try target.apply(path, to: &p)
        let mask = try XCTUnwrap(p.clip(id)?.masks.first)
        try target.apply(path, to: &p)
        XCTAssertEqual(p.clip(id)?.masks, [mask])
        var history = History(p)
        let changes: [(String, (inout Project) throws -> Void)] = [
            ("Trim", { _ = try $0.trimStart(id, to: Time(seconds: 2)) }),
            ("Split", { _ = try $0.split(id, at: Time(seconds: 2)) }),
            ("Speed", { _ = try $0.setSpeed(id, 2) })
        ]
        for (label, change) in changes {
            try history.perform(label, change)
            var covered = 0
            for clip in history.project.videoTracks.flatMap(\.clips) {
                let blur = try XCTUnwrap(clip.masks.first)
                for i in 0..<150 {
                    let time = rate.time(ofFrame: Int64(i))
                    let source = clip.sourceTime(at: time)
                    guard clip.range.contains(time), phrase.range.contains(source) else { continue }
                    XCTAssertEqual(blur.value(.opacity, at: source), 1, label)
                    XCTAssertEqual(blur.value(.centerX, at: source), try mouth(frame: rate.frameIndex(at: source)).centerX, label)
                    covered += 1
                }
            }
            XCTAssertEqual(covered, label == "Split" ? 30 : 15)
            XCTAssertTrue(history.undo())
            XCTAssertEqual(history.project, p)
        }
        try history.perform("Reverse") { _ = try $0.setReversed(id, true) }
        let changed = history.project
        XCTAssertTrue(MouthBlur.reversalWarning(in: changed, clipID: word.clipID)?.contains("mouth blur") == true)
        let reversedWord = try XCTUnwrap(changed.censorHits(files, cleanup: cleanup).first)
        let reversed = try XCTUnwrap(MouthBlur(project: changed, word: reversedWord))
        try history.perform("Reapply") { try reversed.apply(path, to: &$0) }
        let video = try XCTUnwrap(history.project.clip(id))
        XCTAssertEqual(video.masks.map(\.id), [mask.id])
        let updated = try XCTUnwrap(video.masks.first)
        for i in 45..<75 {
            let source = rate.time(ofFrame: Int64(i + 1))
            XCTAssertEqual(updated.value(.opacity, at: source), 1)
            XCTAssertEqual(updated.value(.centerX, at: source), try mouth(frame: Int64(i)).centerX)
        }
        XCTAssertTrue(history.undo())
        XCTAssertEqual(history.project, changed)
        XCTAssertTrue(history.undo())
        XCTAssertEqual(history.project, p)

        var customized = changed
        try customized.updateMask(mask.id, in: id) { $0.amount = 1 }
        let kept = try XCTUnwrap(customized.clip(id)?.masks.first)
        XCTAssertNotEqual(kept, mask)
        try reversed.apply(path, to: &customized)
        XCTAssertEqual(customized.clip(id)?.masks.count, 2)
        XCTAssertEqual(customized.clip(id)?.masks.first, kept)
    }

    private func scan(_ url: URL, reversed: Bool) throws -> (Project, MouthBlur, TrackedPath, MouthMaskCache, MediaFileIdentity) {
        let revision = try XCTUnwrap(MediaFileIdentity.readOnWorker(url))
        var (p, word) = try fixture(speed: 1, reversed: reversed, aligned: true)
        let target = try XCTUnwrap(MouthBlur(project: p, word: word))
        let rate = FrameRate.fps30
        let path = try TrackedPath((rate.frameIndex(at: target.source.start)..<rate.frameIndex(at: target.source.end)).map {
            TrackSample(time: rate.time(ofFrame: $0), box: try mouth(frame: $0))
        })
        let id = try target.apply(path, to: &p)
        var cache = MouthMaskCache()
        cache.remember(id, target: target, path: path, clip: try XCTUnwrap(p.clip(target.clipID)), url: url, revision: revision)
        return (p, target, path, cache, revision)
    }

    func testVerifiedReverseTrimAndFreezeKeepEachDisplayedMouthCovered() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data([1]).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let rate = FrameRate.fps30
        for reversed in [false, true] {
            let (p, target, path, cache, revision) = try scan(url, reversed: reversed)
            let id = target.clipID
            let before = try XCTUnwrap(p.clip(id))
            var history = History(p)
            try history.perform("Reverse") { edit in
                _ = try edit.setReversed(id, !reversed)
                XCTAssertEqual(cache.align(from: before, to: id, in: &edit, url: url, revision: revision), 1)
            }
            let changed = history.project
            let video = try XCTUnwrap(changed.clip(id))
            XCTAssertEqual(before.masks.map(\.id), video.masks.map(\.id))
            let mask = try XCTUnwrap(video.masks.first)
            for sample in path.samples {
                let time = sample.time + (video.reversed ? rate.frame : .zero)
                XCTAssertEqual(mask.value(.opacity, at: time), 1)
                XCTAssertEqual(mask.value(.centerX, at: time), sample.box.centerX)
            }
            XCTAssertTrue(history.undo())
            XCTAssertEqual(history.project, p)
            XCTAssertTrue(history.redo())
            XCTAssertEqual(history.project, changed)

            var trimmed = p
            _ = try trimmed.trimStart(id, to: rate.time(ofFrame: 48))
            let short = try XCTUnwrap(trimmed.clip(id))
            _ = try trimmed.setReversed(id, !reversed)
            XCTAssertEqual(cache.align(from: short, to: id, in: &trimmed, url: url, revision: revision), 1)
            XCTAssertEqual(trimmed.clip(id)?.masks, [mask])
            let after = try XCTUnwrap(trimmed.clip(id))
            _ = try trimmed.setReversed(id, reversed)
            XCTAssertEqual(cache.align(from: after, to: id, in: &trimmed, url: url, revision: revision), 1)
            XCTAssertEqual(trimmed.clip(id)?.masks, before.masks)

            let backwards = reversed ? before : video
            var held = reversed ? p : changed
            let start = backwards.timelineTime(atSource: target.source.end)
            let still = try held.freezeFrame(at: start, duration: Time(seconds: 2), in: id)
            XCTAssertEqual(still.sourceStart, target.source.end - rate.frame)
            let expected = try XCTUnwrap(path.samples.last?.box.centerX)
            XCTAssertNotEqual(still.masks.first?.value(.centerX, at: still.sourceStart), expected)
            XCTAssertEqual(cache.align(from: backwards, to: still.id, in: &held, url: url, revision: revision), 1)
            let fixed = try XCTUnwrap(held.clip(still.id))
            XCTAssertEqual(fixed.masks.first?.id, still.masks.first?.id)
            for i in 0..<60 {
                let source = fixed.sourceTime(at: start + rate.time(ofFrame: Int64(i)))
                XCTAssertEqual(fixed.masks.first?.value(.centerX, at: source), expected)
                XCTAssertEqual(fixed.masks.first?.value(.opacity, at: source), 1)
            }
        }
    }

    func testNoAutomaticChangeToUnknownEditedRelinkedOrStaleMouthMasks() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let alias = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data([1]).write(to: url)
        defer { for file in [url, alias] { try? FileManager.default.removeItem(at: file) } }
        let (p, target, path, cache, revision) = try scan(url, reversed: false)
        let id = target.clipID
        let before = try XCTUnwrap(p.clip(id))
        let original = try XCTUnwrap(before.masks.first)
        func unchanged(_ cache: MouthMaskCache, _ source: Project, _ location: URL, _ expected: MediaFileIdentity) throws {
            var edited = source
            _ = try edited.setReversed(id, true)
            let snapshot = edited
            let old = try XCTUnwrap(source.clip(id))
            XCTAssertEqual(cache.align(from: old, to: id, in: &edited, url: location, revision: expected), 0)
            XCTAssertEqual(edited, snapshot)
        }
        try unchanged(MouthMaskCache(), p, url, revision)
        var custom = p
        try custom.updateMask(original.id, in: id) { $0.feather.value += 0.01 }
        try unchanged(cache, custom, url, revision)
        var copy = p
        let at = try XCTUnwrap(copy.locate(id))
        var duplicate = original
        duplicate.id = UUID()
        copy.tracks[at.track].clips[at.clip].masks.append(duplicate)
        let prior = try XCTUnwrap(copy.clip(id))
        _ = try copy.setReversed(id, true)
        XCTAssertEqual(cache.align(from: prior, to: id, in: &copy, url: url, revision: revision), 1)
        XCTAssertEqual(copy.clip(id)?.masks.last, duplicate)
        var evicted = cache
        for _ in 0..<128 {
            evicted.remember(UUID(), target: target, path: path, clip: before, url: url, revision: revision)
        }
        try unchanged(evicted, p, url, revision)
        try Data([1]).write(to: alias)
        try unchanged(cache, p, alias, revision)
        try Data([2]).write(to: url, options: .atomic)
        let current = try XCTUnwrap(MediaFileIdentity.readOnWorker(url))
        XCTAssertNotEqual(current, revision)
        try unchanged(cache, p, url, revision)
        try unchanged(cache, p, url, current)
        try FileManager.default.removeItem(at: url)
        try unchanged(cache, p, url, revision)
    }
}

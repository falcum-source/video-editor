import EditorCore
import Foundation

/// The sound determines which timeline pictures to cover. The linked
/// picture determines the source timestamps, even with a separate recorder.
struct MouthBlur: Sendable {
    let clipID: UUID
    let source: TimeRange
    let nominalFrame: Time
    let reversed: Bool

    init?(project: Project, word: TimelineWord) {
        let candidates = project.linkedClips(of: word.clipID).filter { clip in
            guard clip.isEnabled, let at = project.locate(clip.id) else { return false }
            let track = project.tracks[at.track]
            return track.kind == .video && !track.hidden && project.mediaItem(clip.mediaID)?.kind == .video
        }
        guard candidates.count == 1, let video = candidates.first, !video.freeze,
              video.start <= word.start, video.end >= word.end, word.start < word.end else { return nil }
        let rate = project.settings.frameRate
        let a = video.sourceTime(at: max(video.start, rate.floor(word.start)))
        let b = video.sourceTime(at: min(video.end, rate.ceil(word.end)))
        guard a != b else { return nil }
        clipID = video.id
        source = TimeRange(start: min(a, b), end: max(a, b))
        nominalFrame = (project.mediaItem(video.mediaID)?.frameRate ?? rate).frame
        reversed = video.reversed
    }

    // A trimmed or slowed clip can already be partway through a source
    // frame. Include the preceding sample and discard it if it ended earlier.
    var readRange: TimeRange {
        TimeRange(start: max(.zero, source.start - nominalFrame), end: source.end)
    }

    /// Vision reports the lips relative to the face's lower-left corner.
    static func lips(face: CGRect, points: [CGPoint]) -> PictureBox? {
        guard face.width > 0, face.height > 0, points.allSatisfy({ $0.x.isFinite && $0.y.isFinite }),
              let left = points.map(\.x).min(), let right = points.map(\.x).max(),
              let low = points.map(\.y).min(), let high = points.map(\.y).max(),
              right > left, high > low else { return nil }
        return PictureBox(lowerLeftX: Double(face.minX + left * face.width),
                          y: Double(face.minY + low * face.height),
                          width: Double((right - left) * face.width),
                          height: Double((high - low) * face.height))
    }

    struct Observations {
        let target: MouthBlur
        private var samples: [TrackSample] = []
        private var through: Time
        private var failed = false

        init(_ target: MouthBlur) {
            self.target = target
            through = target.source.start
        }

        /// Do not extrapolate from one good detection over a missing face,
        /// an undecodable stretch, a second person or a lost landmark.
        mutating func record(frame: TimeRange, mouths: [PictureBox?]) -> Bool {
            guard frame.overlaps(target.source) else { return true }
            guard !frame.isEmpty, frame.start <= through + Time(seconds: 0.001), mouths.count == 1,
                  let box = mouths[0], box.width > 0, box.height > 0,
                  box.centerX.isFinite, box.centerY.isFinite, box.width.isFinite, box.height.isFinite else {
                failed = true
                return false
            }
            let time = samples.isEmpty ? target.source.start : frame.start
            samples.append(TrackSample(time: time, box: box))
            through = max(through, frame.end)
            return true
        }

        var path: TrackedPath? {
            guard !failed, !samples.isEmpty, through + Time(seconds: 0.001) >= target.source.end else { return nil }
            return TrackedPath(samples)
        }
    }

    func apply(_ path: TrackedPath, to project: inout Project) throws {
        guard let at = project.locate(clipID), path.samples.first?.time == source.start,
              path.samples.allSatisfy({ sample in
                  let box = sample.box.grown(by: 1.6)
                  return source.contains(sample.time)
                      && MaskParameter.centerX.range.contains(box.centerX) && MaskParameter.centerY.range.contains(box.centerY)
                      && MaskParameter.width.range.contains(box.width) && MaskParameter.height.range.contains(box.height)
              }) else {
            throw EditError.outOfRange
        }
        guard !project.tracks[at.track].locked else { throw EditError.trackLocked }
        let masks = project.tracks[at.track].clips[at.clip].masks
        var mask = makeMask(path, reversed: reversed)
        if !masks.isEmpty {
            // There is no saved link from a word to a mask. Reuse a single
            // exact match only after the user has explicitly rescanned. Even a
            // small custom change to geometry, feather or timing is preserved.
            let opposite = makeMask(path, reversed: !reversed)
            let matches = masks.indices.filter { i in
                var old = masks[i]
                old.id = mask.id
                if old == mask { return true }
                old.id = opposite.id
                return old == opposite
            }
            if matches.count == 1, let index = matches.first {
                mask.id = masks[index].id
                project.tracks[at.track].clips[at.clip].masks[index] = mask
                return
            }
        }
        project.tracks[at.track].clips[at.clip].masks.append(mask)
    }

    private func makeMask(_ path: TrackedPath, reversed: Bool) -> Mask {
        var mask = Mask(shape: .ellipse)
        mask.mode = .blur
        mask.feather.value = 12
        // In reverse the source frame is shown at (start, end] instead of
        // [start, end). One flick switches which side owns an exact boundary.
        let shift = reversed ? Time(flicks: 1) : .zero
        let on = source.start + shift, off = source.end + shift
        if on > .zero { mask.opacity.keyframes.append(Keyframe(time: .zero, value: 0, easing: .hold)) }
        mask.opacity.keyframes.append(Keyframe(time: on, value: 1, easing: .hold))
        mask.opacity.keyframes.append(Keyframe(time: off, value: 0, easing: .hold))
        // Hold each box while that picture repeats in slow motion. A linear
        // move towards the next frame can expose the current mouth.
        for sample in path.samples {
            let time = sample.time + shift
            let box = sample.box.grown(by: 1.6)
            mask.centerX.keyframes.append(Keyframe(time: time, value: box.centerX, easing: .hold))
            mask.centerY.keyframes.append(Keyframe(time: time, value: box.centerY, easing: .hold))
            mask.width.keyframes.append(Keyframe(time: time, value: box.width, easing: .hold))
            mask.height.keyframes.append(Keyframe(time: time, value: box.height, easing: .hold))
        }
        return mask
    }

    /// Source frames on a boundary have different owners in reverse. The
    /// saved mask and any replacement PCM keep their old source-time data.
    static func reversalWarning(in project: Project, clipID: UUID) -> String? {
        let group = project.linkedClips(of: clipID)
        var audio = false, picture = false
        let videos = group.filter { $0.isEnabled && !$0.masks.isEmpty }
        for clip in group where clip.isEnabled && clip.censors != nil {
            let streams = project.audioStreams(of: clip)
            for edit in clip.censors ?? [] where streams.contains(edit.stream) {
                guard let interval = edit.interval(in: clip) else { continue }
                if edit.sound == .reverse { audio = true }
                let middle = interval.start + interval.duration.scaled(by: 0.5)
                if videos.contains(where: { video in
                    let source = video.sourceTime(at: middle)
                    return video.masks.contains { $0.mode == .blur && $0.value(.opacity, at: source) > 0 }
                }) { picture = true }
            }
        }
        var notes: [String] = []
        if picture { notes.append("Reversing can move mouth blur off the lips. Check the frames or reapply Auto censor with Blur mouth.") }
        if audio { notes.append("A reversed word can play forwards. Use Mute or Bleep to hide it.") }
        return notes.isEmpty ? nil : notes.joined(separator: " ")
    }
}

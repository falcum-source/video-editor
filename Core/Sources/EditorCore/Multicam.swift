import Foundation

// Multicam (as in Premiere): several recordings of the same moment, each an angle, lined up in a nested sequence
// (`createMulticam`), by start timecode, by a sync point in each (a clap, a marker) or by their sound. The
// sequence is placed like any nested sequence (`insert(media:)`); its compound clip shows one angle at a time
// (`Clip.multicamAngle`, nil meaning the first). Switching angle at a time (`switchAngle`) cuts the clip there and
// gives the part after the cut the new angle, so the cuts are plain cuts: trimmed, rolled and undone as any.
// The sound is that of one angle (`MulticamInfo.audioAngle`), or of the angle shown (`audioFollowsVideo`).

/// Which tracks of a nested sequence are its angles.
public struct MulticamInfo: Hashable, Codable, Sendable {
    public struct Angle: Hashable, Codable, Sendable {
        public var name: String
        /// nil for an angle with only sound (a separate recorder).
        public var videoTrackID: UUID?
        public var audioTrackID: UUID?

        public init(name: String, videoTrackID: UUID?, audioTrackID: UUID?) {
            self.name = name; self.videoTrackID = videoTrackID; self.audioTrackID = audioTrackID
        }
    }
    public var angles: [Angle]
    /// The angle whose sound is heard, unless `audioFollowsVideo`.
    public var audioAngle: Int
    /// The sound of the angle shown.
    public var audioFollowsVideo: Bool

    public init(angles: [Angle], audioAngle: Int = 0, audioFollowsVideo: Bool = false) {
        self.angles = angles; self.audioAngle = audioAngle; self.audioFollowsVideo = audioFollowsVideo
    }

    /// Whether a track of the sequence plays while `angle` is shown. A track that is no angle's always plays.
    func plays(_ track: Track, angle: Int) -> Bool {
        guard !angles.isEmpty else { return true }
        let shown = angles.indices.contains(angle) ? angle : 0
        if track.kind == .video {
            guard angles.contains(where: { $0.videoTrackID == track.id }) else { return true }
            return angles[shown].videoTrackID == track.id
        }
        guard angles.contains(where: { $0.audioTrackID == track.id }) else { return true }
        let heard = audioFollowsVideo ? shown : (angles.indices.contains(audioAngle) ? audioAngle : 0)
        return angles[heard].audioTrackID == track.id
    }
}

/// How the angles of a multicam sequence are lined up. Arrays have one entry per angle, in order.
public enum MulticamSync: Sendable {
    /// All start together.
    case start
    /// Each file's start timecode.
    case timecode([Time])
    /// The same moment (a clap, a marker) in each file, in the file's own time.
    case syncPoints([Time])
    /// Each file's sound: lined up where the sounds match best.
    case audio([Waveform])
    /// Where each file starts in the first file's time, as `AudioSync.offsets` finds it from the sound itself
    /// (finer than `.audio`, which only has the waveforms' peaks).
    case offsets([Time])
}

/// The sums behind multicam sync. Every function gives where each angle starts in the sequence, the earliest at 0.
public enum MulticamSyncMath {
    public static func starts(timecodes: [Time]) -> [Time] {
        let first = timecodes.min() ?? .zero
        return timecodes.map { $0 - first }
    }

    /// The same moment at `points[i]` into each file: the one with it latest starts first.
    public static func starts(syncPoints points: [Time]) -> [Time] {
        let latest = points.max() ?? .zero
        return points.map { latest - $0 }
    }

    /// Lined up by sound, against the first angle.
    public static func starts(audio waveforms: [Waveform], maxLag: Time? = nil) -> [Time] {
        guard let reference = waveforms.first else { return [] }
        let at = waveforms.enumerated().map { i, w in i == 0 ? .zero : offset(of: w, against: reference, maxLag: maxLag) }
        let first = at.min() ?? .zero
        return at.map { $0 - first }
    }

    /// Where `other` starts in `reference`'s time (negative when it started recording earlier), found by
    /// cross-correlating the two sounds' loudness: first coarsely over every lag (within `maxLag`, if given), then
    /// finely (100 per second) around the best one. Zero when either sound is empty.
    public static func offset(of other: Waveform, against reference: Waveform, maxLag: Time? = nil) -> Time {
        guard !other.isEmpty, !reference.isEmpty else { return .zero }
        let longest = max(other.duration.seconds, reference.duration.seconds)
        let coarse = min(20, max(0.5, 6000 / max(longest, 1)))
        let fine = 100.0
        let limit = maxLag?.seconds
        let refC = envelope(reference, rate: coarse), othC = envelope(other, rate: coarse)
        let lowC = -(othC.count - 1), highC = refC.count - 1
        let boundC = limit.map { Int(($0 * coarse).rounded(.up)) }
        let rangeC = max(lowC, -(boundC ?? Int.max / 2))...min(highC, boundC ?? Int.max / 2)
        guard let bestC = bestLag(refC, othC, lags: rangeC, minOverlap: max(2, Int(coarse))) else { return .zero }
        let refF = envelope(reference, rate: fine), othF = envelope(other, rate: fine)
        let centre = Int((Double(bestC) * fine / coarse).rounded())
        let spread = Int((2 * fine / coarse).rounded(.up)) + 1
        let rangeF = max(-(othF.count - 1), centre - spread)...min(refF.count - 1, max(centre - spread, centre + spread))
        let bestF = bestLag(refF, othF, lags: rangeF, minOverlap: Int(fine)) ?? centre
        return Time(seconds: Double(bestF) / fine)
    }

    /// A sound's loudness, `rate` values a second.
    static func envelope(_ w: Waveform, rate: Double) -> [Double] {
        let count = Int(w.duration.seconds * rate)
        guard count > 0 else { return [] }
        let p = w.peaks(in: TimeRange(start: .zero, duration: Time(seconds: Double(count) / rate)), count: count)
        return zip(p.low, p.high).map { Double(max(abs($0), abs($1))) }
    }

    /// The lag (other[n] against reference[n + lag]) where the two match best (Pearson correlation over their
    /// overlap, which must be at least `minOverlap` values). nil when no lag overlaps enough.
    static func bestLag(_ reference: [Double], _ other: [Double], lags: ClosedRange<Int>, minOverlap: Int) -> Int? {
        var best: (lag: Int, score: Double)?
        for lag in lags {
            let from = max(0, -lag), to = min(other.count, reference.count - lag)
            let n = to - from
            guard n >= minOverlap else { continue }
            var sx = 0.0, sy = 0.0, sxx = 0.0, syy = 0.0, sxy = 0.0
            for i in from..<to {
                let x = other[i], y = reference[i + lag]
                sx += x; sy += y; sxx += x * x; syy += y * y; sxy += x * y
            }
            let N = Double(n)
            let cov = sxy - sx * sy / N, vx = sxx - sx * sx / N, vy = syy - sy * sy / N
            guard vx > 1e-12, vy > 1e-12 else { continue }
            let score = cov / (vx * vy).squareRoot()
            if best == nil || score > best!.score + 1e-12 { best = (lag, score) }
        }
        return best?.lag
    }
}

extension Project {
    /// Lines up media files as the angles of a new multicam sequence (a nested sequence with `multicam` set):
    /// each video on a video track of its own ("Angle 1"…) with its sound linked on an audio track, a sound file on
    /// an audio track only. Starts are on frames. Gives the sequence's id, which is also its media item's id: put
    /// it on the timeline with `insert(media:)`, then `switchAngle`. Throws `noSuchMedia` for a file that isn't a
    /// video or sound, `outOfRange` when `sync` doesn't have one entry per file.
    @discardableResult
    public mutating func createMulticam(media ids: [UUID], sync: MulticamSync, name: String? = nil) throws -> UUID {
        guard !ids.isEmpty else { throw EditError.noSuchMedia }
        let items = try ids.map { id -> MediaItem in
            guard let item = mediaItem(id), item.kind == .video || item.kind == .audio, item.duration >= frame else {
                throw EditError.noSuchMedia
            }
            return item
        }
        var starts: [Time]
        switch sync {
        case .start: starts = ids.map { _ in .zero }
        case .timecode(let t): starts = MulticamSyncMath.starts(timecodes: t)
        case .syncPoints(let t): starts = MulticamSyncMath.starts(syncPoints: t)
        case .audio(let w): starts = MulticamSyncMath.starts(audio: w)
        case .offsets(let t): starts = MulticamSyncMath.starts(timecodes: t)
        }
        guard starts.count == ids.count else { throw EditError.outOfRange }
        let rate = settings.frameRate
        starts = starts.map { rate.snap($0) }
        let first = starts.min() ?? .zero
        starts = starts.map { $0 - first }

        var video: [Track] = [], audio: [Track] = [], angles: [MulticamInfo.Angle] = []
        for (i, item) in items.enumerated() {
            let name = "Angle \(i + 1)"
            let length = Time(flicks: frames(in: item.duration, speed: 1) * frame.flicks)
            var angle = MulticamInfo.Angle(name: name, videoTrackID: nil, audioTrackID: nil)
            let link: UUID? = item.kind == .video && item.hasAudio ? UUID() : nil
            if item.kind == .video {
                var clip = Clip(mediaID: item.id, start: starts[i], duration: length, linkID: link)
                clip.transform.fit = settings.defaultFit
                let track = Track(kind: .video, name: name, clips: [clip])
                angle.videoTrackID = track.id
                video.append(track)
            }
            if item.kind == .audio || item.hasAudio {
                var sound = Clip(mediaID: item.id, start: starts[i], duration: length, linkID: link)
                // One audio track per angle: a file with several sound tracks plays them all there.
                if item.audioStreamCount > 1 { sound.audioStream = Clip.allAudioStreams }
                let track = Track(kind: .audio, name: name, clips: [sound])
                angle.audioTrackID = track.id
                audio.append(track)
            }
            angles.append(angle)
        }
        let seq = NestedSequence(name: name ?? "Multicam \(nested.filter { $0.multicam != nil }.count + 1)",
                                 tracks: video + audio, multicam: MulticamInfo(angles: angles))
        nested.append(seq)
        media.append(MediaItem(id: seq.id, name: seq.name, kind: .sequence, fileName: "", duration: seq.duration))
        refreshNestedMedia()
        return seq.id
    }

    /// Shows another angle from a time on in a multicam clip (and its linked sound clip): the clip is cut there
    /// and the part after the cut gets the angle (at or before its start, the whole clip does). Gives the id of
    /// the clip that now shows it. Throws `notACompoundClip` for a clip that isn't multicam, `outOfRange` for an
    /// angle it doesn't have.
    @discardableResult
    public mutating func switchAngle(_ clipID: UUID, to angle: Int, at time: Time) throws -> UUID {
        let at = try located(clipID)
        let clip = tracks[at.track].clips[at.clip]
        guard let info = nestedSequence(clip.mediaID)?.multicam else { throw NestError.notACompoundClip }
        guard info.angles.indices.contains(angle) else { throw EditError.outOfRange }
        if (clip.multicamAngle ?? 0) == angle { return clipID }
        let cut = settings.frameRate.snap(time)
        return try transact { p in
            var target = clipID
            if cut > clip.start, cut < clip.end { target = try p.split(clipID, at: cut).right }
            for at in try p.unlockedGroup(target) where p.tracks[at.track].clips[at.clip].mediaID == clip.mediaID {
                p.tracks[at.track].clips[at.clip].multicamAngle = angle
            }
            return target
        }
    }

    /// Which angle's sound a multicam sequence plays, or that it follows the angle shown.
    public mutating func setMulticamAudio(_ sequenceID: UUID, angle: Int, followsVideo: Bool) throws {
        guard let i = nested.firstIndex(where: { $0.id == sequenceID }), let info = nested[i].multicam else {
            throw NestError.noSuchSequence
        }
        guard info.angles.indices.contains(angle) else { throw EditError.outOfRange }
        nested[i].multicam?.audioAngle = angle
        nested[i].multicam?.audioFollowsVideo = followsVideo
    }

    func multicamProblems() -> [String] {
        var out: [String] = []
        var timelines = [tracks]
        for seq in nested where seq.id != focusedSequence { timelines.append(seq.tracks) }
        for ts in timelines {
            for clip in ts.flatMap(\.clips) {
                guard let angle = clip.multicamAngle else { continue }
                guard let info = nestedSequence(clip.mediaID)?.multicam else {
                    out.append("an angle on a clip that isn't multicam")
                    continue
                }
                if !info.angles.indices.contains(angle) { out.append("a multicam clip showing an angle it hasn't") }
            }
        }
        for seq in nested {
            guard let info = seq.multicam, let ts = sequenceTracks(seq.id) else { continue }
            let ids = Set(ts.map(\.id))
            for a in info.angles {
                if let v = a.videoTrackID, !ids.contains(v) { out.append("a multicam angle without its track") }
                if let s = a.audioTrackID, !ids.contains(s) { out.append("a multicam angle without its track") }
            }
            if !info.angles.isEmpty, !info.angles.indices.contains(info.audioAngle) {
                out.append("multicam sound from an angle it hasn't")
            }
        }
        return out
    }
}

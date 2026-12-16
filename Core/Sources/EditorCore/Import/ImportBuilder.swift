import Foundation

/// What each reader finds, before it is made to follow the model's rules. The readers only translate; the builder
/// puts everything on frames, settles overlaps and turns the result into a `Project` with no problems.
struct ImportBuilder {
    struct MediaDraft {
        var key: String
        var id = UUID()
        var name: String
        var path = ""
        /// Known from the file; otherwise worked out from where its clips are.
        var kind: MediaKind?
        var duration: Time?
        var width = 0, height = 0
        var frameRate: FrameRate?
        var hasAudio: Bool?
        var audioStreams: [MediaAudioStream]?
        /// A nested sequence's: whether anything in it has a picture.
        var hasVideo: Bool?
        var reel: String?
        var sourceTimesAreTimecode = false
    }

    struct RawClip {
        /// The media's key; nil for a title.
        var media: String?
        var title: TitleContent?
        /// For warnings.
        var name: String
        var start: Time
        var duration: Time
        var sourceStart: Time = .zero
        var speed = 1.0
        /// Plays its part of the file backwards (the part itself as for a clip playing forwards).
        var reversed = false
        var volume = 1.0
        var opacity = 1.0
        var muted = false
        var audioStream: Int?
        var transform = ClipTransform.identity
        /// Opacity and volume over time, at source times (the others aren't read).
        var keyframes = ClipKeyframes()
        var transitionIn: Transition?
        var fadeIn = Time.zero
        var fadeOut = Time.zero
    }

    struct TrackDraft {
        var clips: [RawClip] = []
        var hidden = false
        var muted = false
        var locked = false
    }

    /// A nested sequence (a Premiere nested sequence, a Final Cut compound clip): its own tracks, used by compound
    /// clips through a media draft of kind `.sequence` under the same key.
    struct SequenceDraft {
        var key: String
        var name: String
        var video: [Int: TrackDraft] = [:]
        var audio: [Int: TrackDraft] = [:]
    }

    var name: String
    var settings: ProjectSettings
    /// In the order they were read (a sequence before the ones that use it).
    var sequences: [SequenceDraft] = []
    private(set) var media: [String: MediaDraft] = [:]
    private(set) var mediaOrder: [String] = []
    /// Keyed by layer: video lower keys are lower layers; audio lower keys come first (A1).
    var video: [Int: TrackDraft] = [:]
    var audio: [Int: TrackDraft] = [:]
    var markers: [Marker] = []
    private(set) var warnings: [String] = []
    /// Stereo files often come as the same clip on two audio tracks (one per channel): keep one, or it plays twice
    /// as loud.
    var mergeChannelCopies = false
    /// In Final Cut Pro 7 XML and EDLs a video clip's sound is its own clip on an audio track, so the video clip
    /// itself is silent.
    var videoClipsSilent = false

    init(name: String, settings: ProjectSettings) { self.name = name; self.settings = settings }

    mutating func warn(_ text: String) { if !warnings.contains(text) { warnings.append(text) } }

    /// Adds a media file, or gives the one already under that key.
    mutating func addMedia(_ draft: MediaDraft) {
        guard media[draft.key] == nil else { return }
        media[draft.key] = draft
        mediaOrder.append(draft.key)
    }
    func hasMedia(_ key: String) -> Bool { media[key] != nil }
    func media(for key: String) -> MediaDraft? { media[key] }
    mutating func updateMedia(_ key: String, _ change: (inout MediaDraft) -> Void) {
        guard var m = media[key] else { return }
        change(&m)
        media[key] = m
    }

    mutating func add(_ clip: RawClip, video key: Int) { video[key, default: TrackDraft()].clips.append(clip) }
    mutating func add(_ clip: RawClip, audio key: Int) { audio[key, default: TrackDraft()].clips.append(clip) }

    static let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "heic", "heif", "tif", "tiff", "gif", "bmp",
                                                "webp", "psd", "tga", "exr", "dpx"]
    static func looksLikeImage(_ path: String) -> Bool {
        imageExtensions.contains((path as NSString).pathExtension.lowercased())
    }

    func build() -> ImportedProject {
        var builder = self
        return builder.make()
    }

    private mutating func make() -> ImportedProject {
        let rate = settings.frameRate
        let frame = rate.frame
        var project = Project(name: name, settings: settings)
        project.tracks = []

        if mergeChannelCopies { mergeAudioCopies() }

        // What each file is.
        var onVideo = Set<String>(), onAudio = Set<String>()
        for videos in [video] + sequences.map(\.video) {
            for track in videos.values { for clip in track.clips { if let m = clip.media { onVideo.insert(m) } } }
        }
        for audios in [audio] + sequences.map(\.audio) {
            for track in audios.values { for clip in track.clips { if let m = clip.media { onAudio.insert(m) } } }
        }
        var items: [String: MediaItem] = [:]
        for key in mediaOrder where onVideo.contains(key) || onAudio.contains(key) {
            let d = media[key]!
            let kind = d.kind ?? (ImportBuilder.looksLikeImage(d.path.isEmpty ? d.name : d.path) ? .image
                                  : onVideo.contains(key) ? .video : .audio)
            var hasAudio = (d.hasAudio ?? false) || onAudio.contains(key)
            if kind == .image { hasAudio = false }
            if kind == .audio { hasAudio = true }
            items[key] = MediaItem(id: d.id, name: d.name, kind: kind, fileName: "", duration: d.duration ?? .zero,
                                   width: d.width, height: d.height, frameRate: d.frameRate, hasAudio: hasAudio)
            if hasAudio { items[key]?.audioStreams = d.audioStreams }
        }

        var tooShort = 0, overlaps = 0, wrongTrack = 0, beforeMedia = 0
        var pendingTransitions: [(UUID, Transition, String)] = []
        var titleItems: [MediaItem] = []

        func makeTrack(_ draft: TrackDraft, kind: TrackKind) -> Track {
            var clips: [Clip] = []
            for raw in draft.clips {
                var item: MediaItem
                if let key = raw.media {
                    guard let found = items[key] else { continue }
                    item = found
                } else {
                    guard let words = raw.title else { continue }
                    let first = words.text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
                    item = MediaItem(name: first.isEmpty ? "Title" : String(first.prefix(40)), kind: .title,
                                     fileName: "", duration: .zero)
                }
                guard Project.fits(item, on: kind) else { wrongTrack += 1; continue }
                var start = rate.snap(raw.start)
                let end = rate.snap(raw.start + raw.duration)
                var speed = raw.speed.isFinite && raw.speed != 0 ? abs(raw.speed) : 1
                speed = min(max(speed, Project.speedRange.lowerBound), Project.speedRange.upperBound)
                var source = raw.sourceStart
                if item.kind == .image || item.kind == .title { speed = 1; source = .zero }
                if start < .zero {
                    source += (Time.zero - start).scaled(by: speed)
                    start = .zero
                }
                if source < .zero {
                    // Starts before its file: the clip starts later instead.
                    let skip = rate.ceil(Time(flicks: Int64((Double(-source.flicks) / speed).rounded(.up))))
                    start += skip
                    source = max(.zero, source + skip.scaled(by: speed))
                    beforeMedia += 1
                }
                let duration = end - start
                guard duration >= frame else { tooShort += 1; continue }
                // A broken file can give a place, size or turn that is no number, which can't be saved: left out.
                let t = raw.transform
                let transform = [t.x, t.y, t.scale, t.rotation].allSatisfy(\.isFinite) ? t : .identity
                var clip = Clip(mediaID: item.id, start: start, duration: duration, sourceStart: source, speed: speed,
                                volume: raw.volume.isFinite ? min(max(raw.volume, 0), 4) : 1,
                                muted: raw.muted || (videoClipsSilent && kind == .video && (item.kind == .video || item.kind == .sequence)),
                                opacity: raw.opacity.isFinite ? min(max(raw.opacity, 0), 1) : 1,
                                transform: transform, fadeIn: raw.fadeIn, fadeOut: raw.fadeOut,
                                title: item.kind == .title ? raw.title?.clamped() : nil)
                // Inside what each can be: opacity 0…1, volume 0…4.
                if kind == .video {
                    clip.keyframes.opacity = raw.keyframes.opacity.map { k in var k = k; k.value = min(max(k.value, 0), 1); return k }
                }
                if item.kind == .video || item.kind == .audio {
                    clip.keyframes.volume = raw.keyframes.volume.map { k in var k = k; k.value = min(max(k.value, 0), 4); return k }
                }
                clip.audioStream = raw.audioStream
                clip.reversed = raw.reversed && (item.kind == .video || item.kind == .audio || item.kind == .sequence)
                if kind == .audio { clip.opacity = 1; clip.transform = .identity }
                if item.kind == .title { titleItems.append(item) }
                if let t = raw.transitionIn { pendingTransitions.append((clip.id, t, raw.name)) }
                clips.append(clip)
            }
            clips.sort { $0.start < $1.start }
            // Clips never overlap on a track: a later one is cut back to where the one before ends.
            var kept: [Clip] = []
            for var clip in clips {
                if let last = kept.last, clip.start < last.end {
                    overlaps += 1
                    let cut = last.end - clip.start
                    guard clip.duration - cut >= frame else { continue }
                    clip.sourceStart += cut.scaled(by: clip.speed)
                    clip.start = last.end
                    clip.duration -= cut
                    clip.fadeIn = .zero
                    pendingTransitions.removeAll { $0.0 == clip.id }
                }
                kept.append(clip)
            }
            for i in kept.indices { project.clampFades(&kept[i]) }
            return Track(kind: kind, name: "", clips: kept, muted: draft.muted, hidden: kind == .video && draft.hidden,
                         locked: draft.locked)
        }

        /// A timeline's tracks, made: tracks with nothing left on them are of no use, but a timeline always has one
        /// of each kind; named V1…, A1….
        func makeTracks(video: [Int: TrackDraft], audio: [Int: TrackDraft]) -> [Track] {
            var made: [Track] = []
            for key in video.keys.sorted() { made.append(makeTrack(video[key]!, kind: .video)) }
            for key in audio.keys.sorted() { made.append(makeTrack(audio[key]!, kind: .audio)) }
            made.removeAll { $0.clips.isEmpty }
            if !made.contains(where: { $0.kind == .video }) { made.insert(Track(kind: .video, name: ""), at: 0) }
            if !made.contains(where: { $0.kind == .audio }) { made.append(Track(kind: .audio, name: "")) }
            var counts: [TrackKind: Int] = [:]
            for i in made.indices {
                let kind = made[i].kind
                counts[kind, default: 0] += 1
                made[i].name = (kind == .video ? "V" : "A") + String(counts[kind]!)
            }
            return made
        }

        // Nested sequences first, each with the transitions inside it.
        var nestedTracks: [(draft: SequenceDraft, tracks: [Track], transitions: [(UUID, Transition, String)])] = []
        for draft in sequences where items[draft.key] != nil {
            let before = pendingTransitions.count
            let tracks = makeTracks(video: draft.video, audio: draft.audio)
            nestedTracks.append((draft, tracks, Array(pendingTransitions[before...])))
            pendingTransitions.removeSubrange(before...)
        }
        project.tracks = makeTracks(video: video, audio: audio)

        // Files must be at least as long as what the clips play of them, until the real file says otherwise.
        var need: [UUID: Time] = [:]
        for track in project.tracks + nestedTracks.flatMap(\.tracks) {
            for clip in track.clips { need[clip.mediaID] = max(need[clip.mediaID] ?? .zero, clip.sourceStart + clip.sourceDuration) }
        }
        var imported: [ImportedMedia] = []
        for key in mediaOrder {
            guard var item = items[key], let used = need[item.id] else { continue }
            if item.kind == .video || item.kind == .audio { item.duration = max(item.duration, used) }
            project.media.append(item)
            // A nested sequence's media is made from it (below), with no file to relink.
            if item.kind == .sequence { continue }
            let d = media[key]!
            imported.append(ImportedMedia(id: item.id, name: item.name, originalPath: d.path, kind: item.kind,
                                          duration: d.duration, width: d.width, height: d.height,
                                          frameRate: d.frameRate, hasAudio: item.hasAudio, reel: d.reel,
                                          sourceTimesAreTimecode: d.sourceTimesAreTimecode))
        }
        project.media += titleItems
        // Every sequence a compound clip uses (directly or inside another), as the compound clips need it.
        for (draft, tracks, _) in nestedTracks {
            guard let item = items[draft.key], need[item.id] != nil else { continue }
            project.nested.append(NestedSequence(id: item.id, name: draft.name, tracks: tracks))
        }
        // Sequences that only an unused one held: their media goes too.
        let kept = Set(project.nested.map(\.id))
        project.media.removeAll { $0.kind == .sequence && !kept.contains($0.id) }
        if !project.nested.isEmpty { project.refreshNestedMedia() }

        for (id, transition, name) in pendingTransitions {
            if (try? project.setTransition(id, transition)) == nil {
                warn("A transition into \(name) was left out: it isn't between two clips that touch.")
            }
        }
        for (draft, _, transitions) in nestedTracks where !transitions.isEmpty {
            guard let id = items[draft.key]?.id, var view = project.focused(on: id) else { continue }
            for (clip, transition, name) in transitions where (try? view.setTransition(clip, transition)) == nil {
                warn("A transition into \(name) was left out: it isn't between two clips that touch.")
            }
            project.absorb(view)
        }

        for marker in markers {
            project.addMarker(at: max(.zero, marker.time), name: marker.name, color: marker.color)
        }

        if overlaps > 0 { warn("\(overlaps) overlapping clip\(overlaps == 1 ? " was" : "s were") shortened so clips on a track don't overlap.") }
        if tooShort > 0 { warn("\(tooShort) clip\(tooShort == 1 ? " was" : "s were") shorter than a frame and left out.") }
        if wrongTrack > 0 { warn("\(wrongTrack) clip\(wrongTrack == 1 ? " was" : "s were") on a kind of track it can't be on and left out.") }
        if beforeMedia > 0 { warn("\(beforeMedia) clip\(beforeMedia == 1 ? " started" : "s started") before the start of its file and now starts later.") }
        return ImportedProject(format: .fcpxml, project: project, media: imported, warnings: warnings)
    }

    /// Drops audio clips that repeat one on an earlier audio track exactly (same file, place and part of the file).
    /// In the main timeline and in each nested sequence.
    private mutating func mergeAudioCopies() {
        // Explicitly routed tracks may deliberately repeat the same microphone
        // with separate gain or mute settings. Keep those strips independent.
        let routed = Set(media.keys.filter { (media[$0]?.audioStreams?.count ?? 0) > 1 })
        var merged = Self.mergeAudioCopies(&audio, routed: routed)
        for i in sequences.indices { merged += Self.mergeAudioCopies(&sequences[i].audio, routed: routed) }
        if merged > 0 {
            warn("\(merged) audio clip\(merged == 1 ? "" : "s") repeating another channel of the same file \(merged == 1 ? "was" : "were") merged into one (a video's sound is stereo in one clip here).")
        }
    }

    private static func mergeAudioCopies(_ audio: inout [Int: TrackDraft], routed: Set<String>) -> Int {
        struct Key: Hashable { var media: String; var start: Time; var duration: Time; var source: Time }
        var seen = Set<Key>()
        var merged = 0
        for key in audio.keys.sorted() {
            audio[key]!.clips.removeAll { clip in
                guard let m = clip.media, !routed.contains(m) else { return false }
                let k = Key(media: m, start: clip.start, duration: clip.duration, source: clip.sourceStart)
                if seen.insert(k).inserted { return false }
                merged += 1
                return true
            }
        }
        return merged
    }
}

/// Time read from interchange files, exactly. Absurd values (a broken or hostile file) are refused rather than
/// allowed to overflow.
enum ImportTime {
    /// About three years: far longer than any edit, far below where sums of flicks could overflow.
    static let limit = 1e8

    /// "1001/30000s", "5s", "3600s", "0s", "1.5s" (FCPXML).
    static func rational(_ text: String?) -> Time? {
        guard var s = text?.trimmingCharacters(in: .whitespaces), !s.isEmpty else { return nil }
        if s.hasSuffix("s") { s.removeLast() }
        let parts = s.split(separator: "/", omittingEmptySubsequences: false)
        if parts.count == 1 {
            if let n = Int64(parts[0]) { return seconds(n, 1) }
            guard let v = Double(parts[0]), v.isFinite, abs(v) < limit else { return nil }
            return Time(seconds: v)
        }
        guard parts.count == 2, let n = Int64(parts[0]), let d = Int64(parts[1]), d != 0 else { return nil }
        return seconds(n, d)
    }

    /// n/d seconds, exact whenever the result is a whole number of flicks; nil when absurdly long.
    static func seconds(_ n: Int64, _ d: Int64) -> Time? {
        guard d != 0, abs(Double(n) / Double(d)) < limit else { return nil }
        let (product, overflow) = n.multipliedReportingOverflow(by: Time.perSecond)
        if !overflow, product % d == 0 { return Time(flicks: product / d) }
        return Time(flicks: Int64((Double(n) * Double(Time.perSecond) / Double(d)).rounded()))
    }

    /// Frames at a rate; frame counts are kept within `limit` seconds.
    static func frames(_ count: Int64, _ rate: FrameRate) -> Time {
        let n = max(-limitFrames, min(limitFrames, count))
        return seconds(n * rate.denominator, rate.numerator) ?? .zero
    }
    static let limitFrames: Int64 = 1_000_000_000

    /// A whole number from text, refusing absurd values.
    static func integer(_ text: String?) -> Int64? {
        guard let v = text.flatMap({ Double($0.trimmingCharacters(in: .whitespacesAndNewlines)) }), v.isFinite,
              abs(v) <= Double(limitFrames) else { return nil }
        return Int64(v.rounded())
    }

    /// A speed this editor can play (`Project.speedRange`), from any number: backwards plays forwards.
    static func speed(_ value: Double) -> Double {
        guard value.isFinite, value != 0 else { return 1 }
        return min(max(abs(value), Project.speedRange.lowerBound), Project.speedRange.upperBound)
    }

    /// A frame rate a video could really have; nil otherwise.
    static func sensible(_ rate: FrameRate?) -> FrameRate? {
        guard let rate, (1...1000).contains(rate.framesPerSecond) else { return nil }
        return rate
    }
}

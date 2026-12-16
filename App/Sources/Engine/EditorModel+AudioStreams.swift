import AVFoundation
import EditorCore
import Foundation

// Files with several sound tracks (game, microphone, voice chat; AudioStreams.swift in Core). For the screens:
// `audioStreams(of:)` lists a file's streams, `audioStreamLayout` / `setAudioStreamLayout` is the project's choice of
// how such files are placed (each stream on its own track, or one clip of all of them), `place(_:streams:)` and
// `placeItem(_:streams:)` take a choice for one placing, and `setAudioStream`, `mergeAudioStreams` and
// `separateAudioStreams` change clips afterwards. Waveforms per stream: `waveforms.waveform(for:of:completion:)`.
extension EditorModel {
    /// A media item's sound tracks (empty for one without sound; one, unnamed, for items brought in before they
    /// were noted and not read yet).
    func audioStreams(of mediaID: UUID) -> [MediaAudioStream] {
        guard let item = project.mediaItem(mediaID) ?? rootProject.mediaItem(mediaID) else { return [] }
        if let streams = item.audioStreams { return streams }
        return item.audioStreamCount > 0 ? [MediaAudioStream(index: 0, duration: item.duration)] : []
    }

    /// How a file with several sound tracks is placed in this project.
    var audioStreamLayout: AudioStreamLayout { rootProject.settings.audioStreamLayout }

    /// Sets how files with several sound tracks are placed from now on (one undo step). Clips already placed stay.
    @discardableResult
    func setAudioStreamLayout(_ layout: AudioStreamLayout) -> Bool {
        editProject("Audio tracks") { $0.settings.audioStreamLayout = layout }
    }

    /// Which stream a clip plays (`Clip.allAudioStreams` for all mixed); the clip given or the selected one, a
    /// picture's sound clip when it has one. nil for a clip without sound.
    func audioStream(of clipID: UUID? = nil) -> Int? {
        guard let id = clipID ?? selection, let clip = soundClip(of: id) ?? project.clip(id), project.hasSound(clip) else {
            return nil
        }
        return clip.audioStream ?? 0
    }

    /// Plays another stream of its file in a sound clip (the one given or selected; a picture's sound clip):
    /// a stream index, or `Clip.allAudioStreams` for all of them mixed. One undo step ("Audio track").
    @discardableResult
    func setAudioStream(_ stream: Int, clipID: UUID? = nil) -> Bool {
        guard let id = clipID ?? selection, let clip = soundClip(of: id) ?? project.clip(id) else { return false }
        // The linked picture is silent. Count only sibling audio clips of this same recording.
        let timeline = project
        let siblings = timeline.linkedClips(of: clip.id).filter {
            $0.id != clip.id && $0.mediaID == clip.mediaID && timeline.playsOwnSound($0)
        }
        if stream == Clip.allAudioStreams, !siblings.isEmpty {
            message = "Choose Merge audio tracks to play them all once. The top sound clip’s settings will be kept."
            return false
        }
        if stream == (clip.audioStream ?? 0) { return true }
        if stream == Clip.allAudioStreams { return mergeAudioStreams(clipID: clip.id) }
        let occupied = siblings.filter { $0.playsAllAudioStreams || $0.audioStreamIndex == stream }
        guard occupied.count <= 1, !occupied.contains(where: { $0.playsAllAudioStreams }),
              occupied.isEmpty || !clip.playsAllAudioStreams else {
            message = "Several linked clips play the same sound. Merge audio tracks before changing this stream."
            return false
        }
        return proEdit("Audio track") { p in
            // Swap assignments, keeping each strip’s gain, effects and identity. Locked siblings fail atomically.
            if let other = occupied.first { try p.setAudioStream(other.id, to: clip.audioStream) }
            try p.setAudioStream(clip.id, to: stream)
            let sounds = [clip] + siblings
            try Self.routeCensors(sounds, to: sounds.map(\.id), in: &p)
        }
    }

    /// One sound clip playing every stream of the file, in place of a clip per stream (one undo step).
    @discardableResult
    func mergeAudioStreams(clipID: UUID? = nil) -> Bool {
        guard let id = clipID ?? selection else { return false }
        return changeStreamLayout(.merged, clips: [id])
    }

    /// A sound clip per stream of the file, each on an audio track of its own, linked (one undo step).
    @discardableResult
    func separateAudioStreams(clipID: UUID? = nil) -> Bool {
        guard let id = clipID ?? selection else { return false }
        return changeStreamLayout(.separate, clips: [id])
    }

    /// The tracks with sound, for a "listen to" picker before making captions (`generateCaptions(listenTo:)`).
    var captionAudioSources: [CaptionAudioSource] { CaptionInputs.audioSources(in: project) }

    /// Notes the sound tracks of media brought in before they were noted (no undo step): so captions can find a
    /// game recording's microphone track, and its clips can be split into streams. Playback doesn't change: their
    /// clips go on playing the first stream. Runs after opening and before captions.
    @MainActor
    func fillAudioStreams() async {
        await fillAudioStreams(for: rootProject.media)
    }

    /// The project can be relinked while the previous item in this snapshot is loading.
    /// A media ID is stable across a relink, but its stream metadata belongs to the file.
    @MainActor
    func fillAudioStreams(for snapshot: [MediaItem]) async {
        let missing = snapshot.filter { item in
            item.audioStreams == nil && item.hasFile && (item.kind == .video || item.kind == .audio)
        }
        guard !missing.isEmpty else { return }
        var found: [(id: UUID, fileName: String, streams: [MediaAudioStream])] = []
        for item in missing {
            if isGone { return }
            let expected = library.url(item)
            let asset: AVURLAsset
            let tracks: [AVAssetTrack]
            if let entry = library.entry(item.id), entry.asset.url.standardizedFileURL == expected.standardizedFileURL {
                asset = entry.asset
                tracks = entry.streams
            } else {
                asset = AVURLAsset(url: expected, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
                // Don't permanently record a failed or offline read as a silent file.
                guard let loaded = try? await asset.loadTracks(withMediaType: .audio) else { continue }
                tracks = loaded
            }
            guard !tracks.isEmpty || !item.hasAudio else { continue }
            let streams = await MediaLibrary.audioStreams(of: tracks)
            withExtendedLifetime(asset) { found.append((item.id, item.fileName, streams)) }
        }
        guard !isGone else { return }
        amendWithoutUndo { project in
            for entry in found {
                // Only where the item is still the same file (an undo can't bring back another one by this id).
                guard let m = project.media.firstIndex(where: { $0.id == entry.id && $0.fileName == entry.fileName }),
                      project.media[m].audioStreams == nil else { continue }
                project.media[m].audioStreams = entry.streams
            }
        }
    }

    /// The waveforms of the given clips' media, each of the streams those clips play (drawn as one where they play
    /// several): for analysis that reads waveforms by media (silences).
    @MainActor
    func streamWaveforms(for clips: [Clip]) async -> [UUID: Waveform] {
        var streams: [UUID: Set<Int>] = [:]
        let timeline = project
        for clip in clips where !clip.muted && timeline.playsOwnSound(clip) {
            guard let item = timeline.mediaItem(clip.mediaID) else { continue }
            streams[clip.mediaID, default: []].formUnion(clip.audioStreams(of: max(1, item.audioStreamCount)))
        }
        var out: [UUID: Waveform] = [:]
        for (id, wanted) in streams {
            guard let item = timeline.mediaItem(id), item.hasAudio || item.kind == .audio, !wanted.isEmpty else { continue }
            let list = wanted.sorted()
            let wave: Waveform? = await withCheckedContinuation { done in
                let ready: Waveform?
                if list.count > 1 {
                    ready = waveforms.waveform(for: item, streams: list) { done.resume(returning: $0) }
                } else {
                    ready = waveforms.waveform(for: item, stream: list.first ?? 0) { done.resume(returning: $0) }
                }
                // Either returned at once (and the completion is never called) or given to the completion later.
                if let ready { done.resume(returning: ready) }
            }
            if let wave { out[id] = wave }
        }
        return out
    }
}

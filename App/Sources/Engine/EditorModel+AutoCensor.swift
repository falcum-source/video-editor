import EditorCore
import Foundation

extension EditorModel {
    @MainActor
    func autoCensor(_ choices: [String: WordCensor.Sound], cleanup: CaptionCleanup,
                    pitch: Double, level: Double, blur: Bool) async -> Bool {
        let files = transcripts.all
        let original = project
        var masks: [(UUID, TimeRange, TrackedPath)] = []
        if blur {
            var processed: [UUID: Set<TimeRange>] = [:]
            for hit in original.censorHits(files, cleanup: cleanup) where choices[hit.id] != nil {
                let video = original.linkedClips(of: hit.clipID).first { clip in
                    guard let at = original.locate(clip.id) else { return false }
                    return original.tracks[at.track].kind == .video && original.mediaItem(clip.mediaID)?.kind == .video
                }
                guard let video, video.range.start <= hit.start, video.range.end >= hit.end, !video.freeze else {
                    message = "Mouth blur needs a linked video covering every word. Skip this word or turn blur off."
                    return false
                }
                let a = video.sourceTime(at: hit.start), b = video.sourceTime(at: hit.end)
                let span = TimeRange(start: min(a, b), end: max(a, b))
                guard processed[video.id, default: []].insert(span).inserted else { continue }
                if Task.isCancelled { return false }
                guard let result = await analyse(.faces, clipID: video.id, work: { reader, report in
                    try VisionAnalysis.mouth(reader, range: span, progress: report)
                }) else { return false }
                guard let path = result else {
                    message = "Couldn’t locate one clear mouth for “\(hit.text)”. Skip this word or turn blur off."
                    return false
                }
                masks.append((video.id, span, stabilized(path, in: video.id)))
            }
        }
        guard !Task.isCancelled, original == project, files == transcripts.all else { return false }
        return proEdit("Auto censor") { p in
            try p.autoCensor(files, choices: choices, cleanup: cleanup, pitch: pitch, level: level)
            for (id, span, path) in masks {
                let added = try p.addRedactionMasks(for: [path], to: id, padding: 0.6)
                guard let at = p.locate(id), let mask = added.first,
                      let i = p.tracks[at.track].clips[at.clip].masks.firstIndex(where: { $0.id == mask.id })
                else { throw EditError.noSuchMask }
                var keys: [Keyframe] = []
                if span.start > .zero { keys.append(Keyframe(time: .zero, value: 0, easing: .hold)) }
                keys.append(Keyframe(time: span.start, value: 1, easing: .hold))
                keys.append(Keyframe(time: span.end, value: 0, easing: .hold))
                p.tracks[at.track].clips[at.clip].masks[i].opacity.keyframes = keys
            }
        }
    }
}

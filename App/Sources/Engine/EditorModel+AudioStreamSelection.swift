import EditorCore
import Foundation

private struct RecordingGroup: Hashable {
    let source: UUID
    let link: UUID
    init(_ clip: Clip) {
        source = clip.mediaID
        link = clip.linkID ?? clip.id
    }
}

extension EditorModel {
    // One operation per recording occurrence, even when Select All includes the picture and every stream.
    var selectedMultistreamClips: [UUID] {
        let timeline = project
        let media = Set(timeline.media.filter { $0.audioStreamCount > 1 }.map(\.id))
        guard !media.isEmpty else { return [] }
        let ids = Set(selectedIDs)
        var seen = Set<RecordingGroup>()
        var representatives: [UUID] = []
        for track in timeline.tracks {
            for clip in track.clips where ids.contains(clip.id) && media.contains(clip.mediaID)
                && timeline.hasSound(clip) && seen.insert(RecordingGroup(clip)).inserted {
                representatives.append(clip.id)
            }
        }
        return representatives
    }

    @discardableResult
    func changeStreamLayout(_ layout: AudioStreamLayout, clips: [UUID]) -> Bool {
        guard !isDragging, !clips.isEmpty else { return false }
        let before = project
        let primary = selection
        let selected = selectedClipIDs
        var survivors: [RecordingGroup: UUID] = [:]
        let label = layout == .merged ? "Merge audio tracks" : "Separate audio tracks"
        var refusal: StreamLayoutSafety?
        let done = proEdit(label) { timeline in
            var handled = Set<RecordingGroup>()
            for id in clips {
                guard let clip = before.clip(id) else { throw EditError.noSuchClip }
                let group = RecordingGroup(clip)
                guard handled.insert(group).inserted else { continue }
                guard let count = before.mediaItem(clip.mediaID)?.audioStreamCount, count > 1 else {
                    throw EditError.noSound
                }
                let siblings = before.linkedClips(of: id).filter {
                    $0.mediaID == clip.mediaID && before.playsOwnSound($0)
                }
                let targets: [UUID]
                switch layout {
                case .merged:
                    let merged = try timeline.mergeAudioStreams(id)
                    survivors[group] = merged.id
                    targets = [merged.id]
                case .separate:
                    // Earlier picker versions could leave two linked clips playing the same stream.
                    // Reuse those strips before asking Core to add any missing ones.
                    guard siblings.count <= count else { throw EditError.notLinkable }
                    if siblings.count > 1 {
                        var used = Set<Int>()
                        let duplicates = siblings.filter {
                            $0.playsAllAudioStreams || !used.insert($0.audioStreamIndex).inserted
                        }
                        let available = (0..<count).filter { !used.contains($0) }
                        for (sibling, index) in zip(duplicates, available) {
                            try timeline.setAudioStream(sibling.id, to: index)
                        }
                    }
                    targets = try timeline.separateAudioStreams(id).map(\.id)
                }
                do {
                    try StreamLayoutSafety.check(siblings, targets: targets, from: before, in: &timeline)
                } catch let error as StreamLayoutSafety {
                    refusal = error
                    throw error
                }
                try Self.routeCensors(siblings, to: targets, in: &timeline)
            }
        }
        if let refusal { message = refusal.message }
        guard done, !survivors.isEmpty else { return done }

        // The selected stream can disappear on merge. Keep its picture selected if it was the primary
        // selection, otherwise substitute the surviving strip and retain unrelated selections.
        let after = project
        func replacement(_ id: UUID) -> UUID? {
            if after.clip(id) != nil { return id }
            guard let clip = before.clip(id) else { return nil }
            return survivors[RecordingGroup(clip)]
        }
        let restored = Set(selected.compactMap(replacement))
        if selectedClipIDs != restored { selectedClipIDs = restored }
        if let primary, let next = replacement(primary), selection != next { selection = next }
        return true
    }
}

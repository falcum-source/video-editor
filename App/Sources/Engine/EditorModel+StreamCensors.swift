import EditorCore
import Foundation

extension EditorModel {
    /// A word replacement belongs to a source stream, unlike gain and inserts which stay on
    /// the strip. Run inside the same history transaction as a swap, merge or separation.
    static func routeCensors(_ prior: [Clip], to ids: [UUID], in project: inout Project) throws {
        guard prior.contains(where: { $0.censors?.isEmpty == false }) else { return }
        let targets = ids.compactMap { project.clip($0) }
        guard !targets.isEmpty, targets.count == ids.count else { throw EditError.noSuchClip }

        func plays(_ clip: Clip, _ stream: Int) -> Bool {
            clip.playsAllAudioStreams || clip.audioStreamIndex == stream
        }
        var routed: [UUID: [WordCensor]] = [:]
        for strip in prior {
            for edit in strip.censors ?? [] {
                // Older splits copied every edit to every strip. Only the strip that played
                // this stream knows whether its replacement was updated or removed.
                if !plays(strip, edit.stream), prior.contains(where: { plays($0, edit.stream) }) { continue }
                let owners = targets.filter { plays($0, edit.stream) }
                // A temporarily unselected stream keeps its edits for the switch back.
                for owner in owners.isEmpty ? [strip] : owners {
                    routed[owner.id, default: []].append(edit)
                }
            }
        }

        for strip in targets {
            var edits: [WordCensor] = []
            let ordered = (routed[strip.id] ?? []).sorted {
                ($0.stream, $0.source.start) < ($1.stream, $1.source.start)
            }
            for edit in ordered {
                if let last = edits.last, last.stream == edit.stream, last.source.overlaps(edit.source) {
                    // Duplicate strips can carry different replacement sounds. Don't silently discard one.
                    guard last == edit else { throw EditError.noRoom }
                    continue
                }
                edits.append(edit)
            }
            let updated = edits.isEmpty ? nil : edits
            guard updated != strip.censors else { continue }
            guard let at = project.locate(strip.id) else { throw EditError.noSuchClip }
            guard !project.tracks[at.track].locked else { throw EditError.trackLocked }
            project.tracks[at.track].clips[at.clip].censors = updated
        }
    }
}

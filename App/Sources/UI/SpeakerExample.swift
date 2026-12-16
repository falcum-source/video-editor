import EditorCore
import Foundation

/// A temporary pointer into the open transcript. Pinning does not confirm a
/// prediction, change any labels, copy audio or persist a voice profile.
struct SpeakerExample: Equatable, Sendable {
    let documentID: UUID
    let voice: TranscriptDocument.Voice
    let run: ClosedRange<Int>

    init?(_ run: ClosedRange<Int>?, in document: TranscriptDocument, files: [UUID: Transcript],
          inferred: [UUID: Set<Int>]) {
        guard let run, document.position(of: run, in: .all) != nil,
              !document.includesOverlap(run) else { return nil }
        let first = document.words[run.lowerBound]
        guard let speaker = first.speaker, (0..<64).contains(speaker),
              let file = files[first.mediaID], file.mediaID == first.mediaID else { return nil }
        // Review runs already split at edits, speaker changes, reversals,
        // discontinuities and long gaps. Also reject one unusually long word.
        var start = Time.zero, end = Time.zero
        for i in run {
            let word = document.words[i]
            guard word.mediaID == first.mediaID, word.speaker == speaker,
                  inferred[word.mediaID]?.contains(word.index) != true,
                  file.words.indices.contains(word.index) else { return nil }
            let saved = file.words[word.index]
            guard saved.duration > .zero, saved.speaker == speaker, saved.speakerCleared != true, saved.text == word.text else { return nil }
            start = i == run.lowerBound ? saved.start : min(start, saved.start)
            end = max(end, saved.end)
        }
        guard end > start, end - start <= Time(seconds: 8) else { return nil }
        documentID = document.id
        voice = .init(mediaID: first.mediaID, speaker: speaker)
        self.run = run
    }

    func canCompare(_ selection: ClosedRange<Int>?, in document: TranscriptDocument) -> Bool {
        guard document.id == documentID else { return false }
        guard let selection else { return true }
        guard document.words.indices.contains(selection.lowerBound),
              document.words.indices.contains(selection.upperBound) else { return false }
        return document.words[selection].allSatisfy { $0.mediaID == voice.mediaID }
    }
}

extension SpeakerExample {
    /// Rank passages within each labelled voice. Proximity and repeated
    /// wording help the listener compare articulation, never identify anyone.
    static func choices(for selection: ClosedRange<Int>, in document: TranscriptDocument,
                        files: [UUID: Transcript], inferred: [UUID: Set<Int>], root: Project) -> [Self] {
        guard document.position(of: selection, in: .all) != nil else { return [] }
        let target = document.words[selection.lowerBound]
        let id = target.mediaID
        guard let file = files[id], file.words.indices.contains(target.index),
              let item = root.mediaItem(id), !item.fileName.isEmpty else { return [] }
        let excluded = Set(document.words[selection].map(\.index))
        let aliases = Set(root.media.lazy.filter { $0.fileName == item.fileName }.map(\.id))
        let protected = root.everyClip.filter { aliases.contains($0.mediaID) }.flatMap { ($0.censors ?? []).map(\.source) }
        let punctuation = CharacterSet.punctuationCharacters.union(.whitespacesAndNewlines)
        func phrase(_ range: ClosedRange<Int>) -> String {
            document.words[range].map { $0.text.trimmingCharacters(in: punctuation).lowercased() }
                .joined(separator: " ")
        }
        let key = phrase(selection)
        let start = file.words[target.index].start
        var options: [Self] = []
        for speaker in (document.usedByFile[id] ?? []).sorted() {
            let voice = TranscriptDocument.Voice(mediaID: id, speaker: speaker)
            var best: Self?, exact = false, distance = Double.infinity
            for run in document.runs(.voice(voice)) {
                if Task.isCancelled { return [] }
                if document.includesOverlap(run) { continue }
                // A corrected fragment can be surrounded by unconfirmed words
                // with the same speaker number. Never include those neighbours.
                var lower: Int?
                for i in run.lowerBound...(run.upperBound + 1) {
                    if i <= run.upperBound {
                        let index = document.words[i].index
                        if !excluded.contains(index), inferred[id]?.contains(index) != true {
                            if lower == nil { lower = i }
                            continue
                        }
                    }
                    guard let first = lower else { continue }
                    lower = nil
                    let candidate = first...(i - 1)
                    let a = document.words[first].index, b = document.words[i - 1].index
                    guard file.words.indices.contains(a), file.words.indices.contains(b) else { continue }
                    let range = TimeRange(start: file.words[min(a, b)].start, end: file.words[max(a, b)].end)
                    let delta = abs((range.start - start).seconds)
                    let match = !key.isEmpty && candidate.count == selection.count && phrase(candidate) == key
                    guard (match && !exact) || (match == exact && delta < distance),
                          !protected.contains(where: { $0.overlaps(range) }),
                          let value = Self(candidate, in: document, files: files, inferred: inferred) else { continue }
                    best = value
                    exact = match
                    distance = delta
                }
            }
            if let best { options.append(best) }
        }
        return options
    }
}

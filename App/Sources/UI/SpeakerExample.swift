import EditorCore
import Foundation

/// A temporary pointer into the open transcript. Pinning does not confirm a
/// prediction, change any labels, copy audio or persist a voice profile.
struct SpeakerExample: Equatable {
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

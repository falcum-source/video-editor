import EditorCore
import Foundation

/// A temporary pointer into the open transcript. Pinning does not confirm a
/// prediction, change any labels, copy audio or persist a voice profile.
struct SpeakerExample: Equatable, Sendable {
    let documentID: UUID
    let voice: TranscriptDocument.Voice
    let run: ClosedRange<Int>

    // If times change under an open menu, the original row is stale
    // even if the recording, words and speaker number still match.
    private let sourceRange: TimeRange

    enum Restriction: String, Error {
        case selection = "Select consecutive words from one speaker in a single passage."
        case overlap = "Word times overlap. Listen to the selection, then pin a separate passage with no overlapping words."
        case unlabelled = "Choose a labelled passage from this recording, or assign a speaker after listening."
        case detected = "Check the detected speaker and confirm or correct the label before pinning."
        case duration = "Select up to eight seconds of speech for a voice example."
        case stale = "The recording or selection changed. Select the passage again."
    }

    private init(documentID: UUID, voice: TranscriptDocument.Voice, run: ClosedRange<Int>, sourceRange: TimeRange) {
        self.documentID = documentID
        self.voice = voice
        self.run = run
        self.sourceRange = sourceRange
    }

    init?(_ run: ClosedRange<Int>?, in document: TranscriptDocument, files: [UUID: Transcript],
          inferred: [UUID: Set<Int>]) {
        guard case .success(let value) = Self.review(run, in: document, files: files, inferred: inferred) else { return nil }
        self = value
    }

    static func review(_ run: ClosedRange<Int>?, in document: TranscriptDocument, files: [UUID: Transcript],
                       inferred: [UUID: Set<Int>]) -> Result<Self, Restriction> {
        guard let run, document.words.indices.contains(run.lowerBound),
              document.words.indices.contains(run.upperBound) else { return .failure(.selection) }
        guard !document.includesOverlap(run) else { return .failure(.overlap) }
        guard document.position(of: run, in: .all) != nil else { return .failure(.selection) }
        let first = document.words[run.lowerBound]
        guard let speaker = first.speaker, (0..<64).contains(speaker) else { return .failure(.unlabelled) }
        guard let file = files[first.mediaID], file.mediaID == first.mediaID else { return .failure(.stale) }
        var start = Time.zero, end = Time.zero
        for i in run {
            let word = document.words[i]
            guard word.mediaID == first.mediaID, word.speaker == speaker,
                  file.words.indices.contains(word.index) else { return .failure(.stale) }
            let saved = file.words[word.index]
            guard saved.duration > .zero, saved.speaker == speaker, saved.speakerCleared != true,
                  saved.text == word.text else { return .failure(.stale) }
            guard inferred[word.mediaID]?.contains(word.index) != true else { return .failure(.detected) }
            start = i == run.lowerBound ? saved.start : min(start, saved.start)
            end = max(end, saved.end)
        }
        guard end > start, end - start <= Time(seconds: 8) else { return .failure(.duration) }
        return .success(Self(documentID: document.id, voice: .init(mediaID: first.mediaID, speaker: speaker),
                             run: run, sourceRange: TimeRange(start: start, end: end)))
    }

    /// Retain one explicitly chosen, different voice while switching references.
    /// Compare source indices so that a repeat of the target never counts twice.
    func canPair(with other: Self, selection: ClosedRange<Int>?, in document: TranscriptDocument) -> Bool {
        guard let selection, documentID == other.documentID, voice.mediaID == other.voice.mediaID,
              voice != other.voice, canCompare(selection, in: document),
              sourceRange.end <= other.sourceRange.start || other.sourceRange.end <= sourceRange.start
        else { return false }
        let excluded = Set(document.words[run].map(\.index))
        return !document.words[selection].contains { excluded.contains($0.index) }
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

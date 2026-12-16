import EditorCore
import Foundation

/// A snapshot keeps word indices and the text the user selected in sync.
struct TranscriptDocument: Sendable {
    struct Word: Sendable {
        let mediaID: UUID
        let index: Int
        let start: Time
        let text: String
        let speaker: Int?
        let uncertain: Bool
    }

    let id = UUID()
    let timeline: [TimelineWord]
    let words: [Word]
    let usedSpeakers: Set<Int>
    let usedByFile: [UUID: Set<Int>]
    private let appearances: [UUID: [Int: Int]]

    private(set) var text = ""
    private(set) var ranges: [NSRange] = []
    private(set) var passages: [ClosedRange<Int>] = []
    private(set) var unlabelled: [ClosedRange<Int>] = []
    private(set) var detected: [ClosedRange<Int>] = []
    private(set) var headers: [NSRange] = []

    init(timeline: [TimelineWord], source: UUID?, files: [UUID: Transcript], rate: FrameRate,
         inferred: [UUID: Set<Int>] = [:]) {
        // Source documents use timeline occurrences for the review count only.
        self.timeline = source == nil ? timeline : []
        var counts: [UUID: [Int: Int]] = [:]
        for word in timeline {
            counts[word.mediaID, default: [:]][word.index, default: 0] += 1
        }
        appearances = counts
        // A speaker number can be in use in another source, even without an entry in its names.
        // Collect these once while building the snapshot, off the main thread.
        var used: [UUID: Set<Int>] = [:]
        for file in files.values {
            for word in file.words {
                if let speaker = word.speaker, (0..<64).contains(speaker) { used[file.mediaID, default: []].insert(speaker) }
            }
        }
        usedByFile = used
        usedSpeakers = used.values.reduce(into: Set<Int>()) { $0.formUnion($1) }
        if let source {
            words = (files[source]?.words ?? []).enumerated().map { index, word in
                Word(mediaID: source, index: index, start: word.start, text: word.text,
                     speaker: word.speaker, uncertain: word.confidence < 0.5)
            }
        } else {
            words = timeline.map {
                Word(mediaID: $0.mediaID, index: $0.index, start: $0.start, text: $0.text,
                     speaker: $0.speaker, uncertain: $0.confidence < 0.5)
            }
        }

        // UITextView offsets are UTF-16, even for accents and emoji.
        var offset = 0, paragraph = 0
        for (i, word) in words.enumerated() {
            if i == 0 || i - paragraph >= 45 || word.speaker != words[i - 1].speaker ||
                word.mediaID != words[i - 1].mediaID || (!self.timeline.isEmpty && self.timeline[i].clipID != self.timeline[i - 1].clipID) {
                if i > 0 { addPassage(paragraph...(i - 1)) }
                paragraph = i
                var heading = (i == 0 ? "" : "\n\n") + rate.timecode(word.start)
                if let speaker = word.speaker, (0..<64).contains(speaker) {
                    let names = files[word.mediaID]?.speakers ?? []
                    let name = names.indices.contains(speaker) ? names[speaker].trimmingCharacters(in: .whitespacesAndNewlines) : ""
                    heading += "   " + (name.isEmpty ? "Speaker \(speaker + 1)" : name)
                } else {
                    heading += "   Unlabelled"
                }
                heading += "\n"
                headers.append(NSRange(location: offset, length: heading.utf16.count))
                text += heading
                offset += heading.utf16.count
            } else {
                text += " "
                offset += 1
            }
            let length = word.text.utf16.count
            ranges.append(NSRange(location: offset, length: length))
            text += word.text
            offset += length
        }
        if !words.isEmpty { addPassage(paragraph...(words.count - 1)) }

        updateDetected(inferred)
    }

    /// Confirmation preserves the native text view, selection handles and
    /// existing text offsets. Only the navigation ranges need to change.
    mutating func updateDetected(_ inferred: [UUID: Set<Int>]) {
        detected.removeAll()
        // Review only consecutive guesses within one paragraph. Manual words
        // with the same speaker stay out of both the selection and confirmation.
        if !inferred.isEmpty {
            for run in passages {
                var first: Int?
                for i in run {
                    let word = words[i]
                    if let speaker = word.speaker, (0..<64).contains(speaker),
                       inferred[word.mediaID]?.contains(word.index) == true {
                        if first == nil { first = i }
                    } else if let start = first {
                        detected.append(start...(i - 1))
                        first = nil
                    }
                }
                if let first { detected.append(first...run.upperBound) }
            }
        }
    }

    struct Scope: Equatable {
        let recordings: Int
        let sourceWords: Int
        let timelineWords: Int

        var summary: String {
            let words = sourceWords == 1 ? "1 source word" : "\(sourceWords) source words"
            let files = recordings == 1 ? "1 recording" : "\(recordings) recordings"
            let uses = timelineWords == 1 ? "1 word appearance" : "\(timelineWords) word appearances"
            return "\(words) in \(files). \(uses) in this timeline transcript."
        }
    }

    func scope(of run: ClosedRange<Int>) -> Scope {
        var selected: [UUID: Set<Int>] = [:]
        for word in words[run] { selected[word.mediaID, default: []].insert(word.index) }
        return scope(selected)
    }

    func renameScope(_ speaker: Int, in file: Transcript) -> Scope {
        let indices = file.words.indices.filter { file.words[$0].speaker == speaker }
        return scope([file.mediaID: Set(indices)])
    }

    private func scope(_ selected: [UUID: Set<Int>]) -> Scope {
        var count = 0, uses = 0
        for (id, indices) in selected {
            count += indices.count
            for index in indices { uses += appearances[id]?[index] ?? 0 }
        }
        return Scope(recordings: selected.count, sourceWords: count, timelineWords: uses)
    }

    private mutating func addPassage(_ run: ClosedRange<Int>) {
        passages.append(run)
        if let speaker = words[run.lowerBound].speaker, (0..<64).contains(speaker) { return }
        unlabelled.append(run)
    }

    enum ReviewFilter: CaseIterable {
        case all, unlabelled, detected

        var title: String {
            switch self {
            case .all: "All"
            case .unlabelled: "Unlabelled"
            case .detected: "Detected"
            }
        }
    }

    func runs(_ filter: ReviewFilter) -> [ClosedRange<Int>] {
        switch filter {
        case .all: passages
        case .unlabelled: unlabelled
        case .detected: detected
        }
    }

    struct Detection {
        let mediaID: UUID
        let speaker: Int
        let indices: Set<Int>
        let scope: Scope
    }

    func detection(_ run: ClosedRange<Int>) -> Detection? {
        var low = 0, high = detected.count
        while low < high {
            let mid = (low + high) / 2
            if detected[mid].upperBound < run.lowerBound { low = mid + 1 } else { high = mid }
        }
        guard low < detected.count, detected[low].contains(run.lowerBound), detected[low].contains(run.upperBound),
              let speaker = words[run.lowerBound].speaker else { return nil }
        let first = words[run.lowerBound]
        return Detection(mediaID: first.mediaID, speaker: speaker, indices: Set(words[run].map(\.index)),
                         scope: scope(of: run))
    }

    /// Keep a manual word selection intact until the editor moves to another passage.
    /// A corrected paragraph may now share a header with the adjacent speaker.
    func speakerPassage(from selection: ClosedRange<Int>?, forward: Bool,
                        filter: ReviewFilter) -> ClosedRange<Int>? {
        let runs = runs(filter)
        guard let selection else { return forward ? runs.first : runs.last }
        if forward {
            return runs.first { $0.lowerBound > selection.upperBound } ?? runs.first
        }
        return runs.last { $0.upperBound < selection.lowerBound } ?? runs.last
    }

    func selection(_ characters: NSRange) -> ClosedRange<Int>? {
        guard characters.location != NSNotFound, characters.length > 0 else { return nil }
        var low = 0, high = ranges.count
        while low < high {
            let mid = (low + high) / 2
            if NSMaxRange(ranges[mid]) <= characters.location { low = mid + 1 } else { high = mid }
        }
        guard low < ranges.count, ranges[low].location < NSMaxRange(characters) else { return nil }
        var last = low
        while last + 1 < ranges.count && ranges[last + 1].location < NSMaxRange(characters) { last += 1 }
        return low...last
    }
}

extension TranscriptDocument {
    func tapSelection(at offset: Int) -> ClosedRange<Int>? {
        guard offset >= 0, offset != NSNotFound else { return nil }
        if let word = selection(NSRange(location: offset, length: 1)) { return word }
        guard let index = header(at: offset) else { return nil }
        let heading = headers[index]
        // The next heading includes the two line breaks separating it from the previous text.
        guard offset >= heading.location + (index == 0 ? 0 : 2), offset < NSMaxRange(heading) - 1 else { return nil }
        return passages[index]
    }

    func paragraph(containing run: ClosedRange<Int>) -> ClosedRange<Int>? {
        guard ranges.indices.contains(run.lowerBound), let index = header(at: ranges[run.lowerBound].location),
              passages[index].contains(run.upperBound) else { return nil }
        return passages[index]
    }

    private func header(at offset: Int) -> Int? {
        var low = 0, high = headers.count
        while low < high {
            let mid = (low + high) / 2
            if headers[mid].location <= offset { low = mid + 1 } else { high = mid }
        }
        return low == 0 ? nil : low - 1
    }
}

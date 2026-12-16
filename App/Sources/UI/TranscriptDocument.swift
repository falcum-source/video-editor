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

        func speakerLabel(in file: Transcript?) -> String {
            if let speaker, (0..<64).contains(speaker) {
                let names = file?.speakers ?? []
                let name = names.indices.contains(speaker) ? names[speaker].trimmingCharacters(in: .whitespacesAndNewlines) : ""
                return name.isEmpty ? "Speaker \(speaker + 1)" : name
            }
            if let file, file.words.indices.contains(index), file.words[index].speakerCleared == true {
                return "Speaker cleared"
            }
            return "Unlabelled"
        }
    }

    let id = UUID()
    let timeline: [TimelineWord]
    private let playback: TranscriptPlayback
    let words: [Word]
    let usedSpeakers: Set<Int>
    let usedByFile: [UUID: Set<Int>]
    private let appearances: [UUID: [Int: Int]]

    private(set) var text = ""
    private(set) var ranges: [NSRange] = []
    private(set) var passages: [ClosedRange<Int>] = []
    private var reviewPassages: [ClosedRange<Int>] = []
    private(set) var overlaps: [ClosedRange<Int>] = []
    private var byVoice: [Voice: [ClosedRange<Int>]] = [:]
    private(set) var repeatedVoices: [Voice] = []
    private(set) var unlabelled: [ClosedRange<Int>] = []
    private(set) var unresolved: [ClosedRange<Int>] = []
    var separatesCleared: Bool { !unresolved.isEmpty && unresolved.count != unlabelled.count }
    private(set) var detected: [ClosedRange<Int>] = []
    private(set) var headers: [NSRange] = []

    init(timeline: [TimelineWord], source: UUID?, files: [UUID: Transcript], rate: FrameRate,
         inferred: [UUID: Set<Int>] = [:]) {
        // Source documents use timeline occurrences for the review count only.
        self.timeline = source == nil ? timeline : []
        playback = TranscriptPlayback(self.timeline)
        var counts: [UUID: [Int: Int]] = [:]
        for word in timeline {
            counts[word.mediaID, default: [:]][word.index, default: 0] += 1
        }
        appearances = counts
        // A speaker number can be in use in another source, even without an entry in its names.
        // Collect these once while building the snapshot, off the main thread.
        var used: [UUID: Set<Int>] = [:]
        // Transcript timing can overlap even when the other word is outside
        // this cut, or when a clip is reversed. Also check simultaneous clips
        // in timeline order. Neither check claims to identify a second voice.
        var conflicts = Self.overlapping(self.timeline) { $0.range }
        var sourceConflicts: [UUID: Set<Int>] = [:]
        for file in files.values {
            sourceConflicts[file.mediaID] = Self.overlapping(file.words) { $0.range }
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

        for (i, word) in words.enumerated() where sourceConflicts[word.mediaID]?.contains(word.index) == true {
            conflicts.insert(i)
        }
        // UITextView offsets are UTF-16, even for accents and emoji.
        var offset = 0, paragraph = 0
        var wasCleared = false
        for (i, word) in words.enumerated() {
            let original = files[word.mediaID]?.words ?? []
            let cleared = word.speaker == nil && original.indices.contains(word.index) &&
                original[word.index].speakerCleared == true
            if i == 0 || i - paragraph >= 45 || cleared != wasCleared || word.speaker != words[i - 1].speaker ||
                word.mediaID != words[i - 1].mediaID || (!self.timeline.isEmpty && self.timeline[i].clipID != self.timeline[i - 1].clipID) {
                if i > 0 { addPassage(paragraph...(i - 1), files: files, conflicts: conflicts) }
                paragraph = i
                var heading = (i == 0 ? "" : "\n\n") + rate.timecode(word.start)
                heading += "   " + word.speakerLabel(in: files[word.mediaID]) + "\n"
                headers.append(NSRange(location: offset, length: heading.utf16.count))
                text += heading
                offset += heading.utf16.count
            } else {
                text += " "
                offset += 1
            }
            wasCleared = cleared
            let length = word.text.utf16.count
            ranges.append(NSRange(location: offset, length: length))
            text += word.text
            offset += length
        }
        if !words.isEmpty { addPassage(paragraph...(words.count - 1), files: files, conflicts: conflicts) }

        updateDetected(inferred)
    }

    func playingWord(at time: Time) -> Int? { playback.index(at: time) }

    /// Confirmation preserves the native text view, selection handles and
    /// existing text offsets. Only the navigation ranges need to change.
    mutating func updateDetected(_ inferred: [UUID: Set<Int>]) {
        detected.removeAll()
        // Review only consecutive guesses within one paragraph. Manual words
        // with the same speaker stay out of both the selection and confirmation.
        if !inferred.isEmpty {
            for run in reviewPassages {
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

    func sourceWords(in run: ClosedRange<Int>) -> [UUID: Set<Int>] {
        var selected: [UUID: Set<Int>] = [:]
        for word in words[run] { selected[word.mediaID, default: []].insert(word.index) }
        return selected
    }

    func scope(of run: ClosedRange<Int>) -> Scope { scope(sourceWords(in: run)) }

    /// Each detected run is contiguous in one recording, even in reverse.
    /// Remove the intersection at every placement, splitting a longer run
    /// around a partial confirmation without scanning all transcript words.
    mutating func confirmDetected(_ run: ClosedRange<Int>) {
        guard position(of: run, in: .detected) != nil else { return }
        let anchor = words[run.lowerBound], end = words[run.upperBound].index
        let confirmed = min(anchor.index, end)...max(anchor.index, end)
        var remaining: [ClosedRange<Int>] = []
        remaining.reserveCapacity(detected.count)
        for part in detected {
            let first = words[part.lowerBound], last = words[part.upperBound].index
            let source = min(first.index, last)...max(first.index, last)
            guard anchor.mediaID == first.mediaID, confirmed.overlaps(source) else {
                remaining.append(part)
                continue
            }
            let cut = confirmed.clamped(to: source)
            let before = first.index <= last ? cut.lowerBound - first.index : first.index - cut.upperBound
            let after = part.lowerBound + before + cut.count
            if before > 0 { remaining.append(part.lowerBound...(part.lowerBound + before - 1)) }
            if after <= part.upperBound { remaining.append(after...part.upperBound) }
        }
        detected = remaining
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

    /// Keep paragraph selection available for deliberate batch edits. Speaker navigation
    /// and one-tap confirmation use short, consecutive passages in source time, even
    /// on reversed or sped-up clips. A single long word is never cut in two.
    private mutating func addPassage(_ run: ClosedRange<Int>, files: [UUID: Transcript], conflicts: Set<Int>) {
        passages.append(run)
        let first = words[run.lowerBound]
        let labelled = first.speaker.map { (0..<64).contains($0) } ?? false
        let original = files[first.mediaID]?.words ?? []
        let cleared = original.indices.contains(first.index) && original[first.index].speakerCleared == true
        var start = run.lowerBound
        for i in run.dropFirst() {
            let a = words[i - 1].index, b = words[i].index
            let low = min(a, b), high = max(a, b)
            let anchor = words[start].index
            if original.indices.contains(low), original.indices.contains(high), original.indices.contains(anchor),
               high - low == 1, abs(b - anchor) == i - start {
                let earlier = original[low], later = original[high]
                let gap = later.start - earlier.end
                let span = original[max(b, anchor)].end - original[min(b, anchor)].start
                // Isolate both words at a timing overlap. Neither should be swept
                // into a correction of its otherwise unambiguous neighbours.
                if gap >= .zero, gap <= Time(seconds: 1), span <= Time(seconds: 8),
                   !conflicts.contains(i - 1), !conflicts.contains(i) { continue }
            }
            addReview(start...(i - 1), labelled: labelled, cleared: cleared, overlap: conflicts.contains(start))
            start = i
        }
        addReview(start...run.upperBound, labelled: labelled, cleared: cleared, overlap: conflicts.contains(start))
    }

    private mutating func addReview(_ part: ClosedRange<Int>, labelled: Bool, cleared: Bool, overlap: Bool) {
        reviewPassages.append(part)
        if overlap { overlaps.append(part) }
        let first = words[part.lowerBound]
        if labelled, let speaker = first.speaker {
            let voice = Voice(mediaID: first.mediaID, speaker: speaker)
            byVoice[voice, default: []].append(part)
            if byVoice[voice]?.count == 2 { repeatedVoices.append(voice) }
            return
        }
        unlabelled.append(part)
        if !cleared { unresolved.append(part) }
    }

    // Sorted positive-duration intervals. Every interval intersecting the
    // longest active one has already been flagged when it started.
    private static func overlapping<T>(_ items: [T], range: (T) -> TimeRange) -> Set<Int> {
        var result = Set<Int>()
        var latest: (end: Time, index: Int)?
        for (index, item) in items.enumerated() {
            let interval = range(item)
            guard interval.duration > .zero else { continue }
            if let latest, interval.start < latest.end {
                result.insert(latest.index)
                result.insert(index)
            }
            if let latest, interval.end <= latest.end { continue }
            latest = (interval.end, index)
        }
        return result
    }

    private func firstIntersection(_ selection: ClosedRange<Int>, in runs: [ClosedRange<Int>]) -> Int? {
        var low = 0, high = runs.count
        while low < high {
            let mid = (low + high) / 2
            if runs[mid].upperBound < selection.lowerBound { low = mid + 1 } else { high = mid }
        }
        return low < runs.count && runs[low].lowerBound <= selection.upperBound ? low : nil
    }

    func includesOverlap(_ selection: ClosedRange<Int>) -> Bool {
        firstIntersection(selection, in: overlaps) != nil
    }

    func position(of selection: ClosedRange<Int>?, in filter: ReviewFilter) -> Int? {
        let passages = runs(filter)
        guard let selection, let index = firstIntersection(selection, in: passages),
              passages[index].contains(selection.lowerBound), passages[index].contains(selection.upperBound) else { return nil }
        return index + 1
    }

    struct Voice: Hashable, Sendable {
        let mediaID: UUID
        let speaker: Int
    }

    enum ReviewFilter: Hashable, Sendable {
        case all, unlabelled, unresolved, detected, overlap, voice(Voice)

        var isVoice: Bool {
            if case .voice = self { return true }
            return false
        }

        var title: String {
            switch self {
            case .all: "All"
            case .unlabelled: "Unlabelled"
            case .unresolved: "Unresolved"
            case .detected: "Detected"
            case .overlap: "Overlaps"
            case .voice: "Speaker"
            }
        }
    }

    func runs(_ filter: ReviewFilter) -> [ClosedRange<Int>] {
        switch filter {
        case .all: reviewPassages
        case .unlabelled: unlabelled
        case .unresolved: unresolved
        case .detected: detected
        case .overlap: overlaps
        case .voice(let voice): byVoice[voice] ?? []
        }
    }

    func filterOptions(active: ReviewFilter) -> [ReviewFilter] {
        var options: [ReviewFilter] = [.all, .unlabelled]
        if separatesCleared { options.append(.unresolved) }
        if !detected.isEmpty { options.append(.detected) }
        if !overlaps.isEmpty { options.append(.overlap) }
        options += repeatedVoices.map(ReviewFilter.voice)
        // After correcting all but one occurrence, keep the last one reachable.
        if case .voice = active, !options.contains(active), !runs(active).isEmpty { options.append(active) }
        return options
    }

    struct Detection {
        let mediaID: UUID
        let speaker: Int
        let indices: Set<Int>
        let scope: Scope
    }

    func detection(_ run: ClosedRange<Int>) -> Detection? {
        guard position(of: run, in: .detected) != nil, let speaker = words[run.lowerBound].speaker else { return nil }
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
        // The ranges are disjoint and sorted in reading order even on a reverse clip.
        var low = 0, high = runs.count
        while low < high {
            let mid = (low + high) / 2
            let before = forward ? runs[mid].lowerBound <= selection.upperBound : runs[mid].upperBound < selection.lowerBound
            if before { low = mid + 1 } else { high = mid }
        }
        if forward { return low == runs.count ? runs.first : runs[low] }
        return low == 0 ? runs.last : runs[low - 1]
    }

    /// Identify the current passage for VoiceOver without reading an entire
    /// selection. An arbitrary selection can span recordings and speakers.
    func reviewSummary(_ run: ClosedRange<Int>?, files: [UUID: Transcript], rate: FrameRate) -> String {
        guard let run, words.indices.contains(run.lowerBound), words.indices.contains(run.upperBound) else {
            return "No passage selected"
        }
        let first = words[run.lowerBound]
        let count = run.count == 1 ? "1 word" : "\(run.count) words"
        let start = rate.timecode(first.start)
        guard paragraph(containing: run) != nil else { return "\(count) selected, starting at \(start)" }
        let label = first.speakerLabel(in: files[first.mediaID]) + (includesOverlap(run) ? ", overlapping times" : "")
        let sample = words[run].prefix(3).map { $0.text.prefix(48) }.joined(separator: " ").prefix(48)
        return "\(label), \(start), \(count), \(sample)"
    }

    func selection(_ characters: NSRange) -> ClosedRange<Int>? {
        guard characters.location >= 0, characters.length > 0,
              characters.location <= Int.max - characters.length else { return nil }
        var low = 0, high = ranges.count
        while low < high {
            let mid = (low + high) / 2
            if NSMaxRange(ranges[mid]) <= characters.location { low = mid + 1 } else { high = mid }
        }
        let first = low, end = NSMaxRange(characters)
        high = ranges.count
        while low < high {
            let mid = (low + high) / 2
            if ranges[mid].location < end { low = mid + 1 } else { high = mid }
        }
        return first < low ? first...(low - 1) : nil
    }
}

/// Build once with the transcript, off the playback thread. Each word enters
/// and leaves the stack once. When a short interjection ends, the longer word
/// underneath it resumes. Gaps and zero-duration words have no highlight.
private struct TranscriptPlayback: Sendable {
    private var changes: [(start: Time, index: Int?)] = []

    init(_ words: [TimelineWord]) {
        var active: [Int] = []
        var i = 0
        while i < words.count || !active.isEmpty {
            if let top = active.last, i == words.count || words[top].end < words[i].start {
                let end = words[top].end
                while let j = active.last, words[j].end <= end { active.removeLast() }
                changes.append((end, active.last))
                continue
            }
            let first = i, start = words[i].start
            while i < words.count, words[i].start == start { i += 1 }
            // Core orders simultaneous voices with the higher track first.
            while let j = active.last, words[j].end <= start { active.removeLast() }
            for j in (first..<i).reversed() where words[j].end > start { active.append(j) }
            changes.append((start, active.last))
        }
    }

    func index(at time: Time) -> Int? {
        var low = 0, high = changes.count
        while low < high {
            let mid = (low + high) / 2
            if changes[mid].start <= time { low = mid + 1 } else { high = mid }
        }
        return low == 0 ? nil : changes[low - 1].index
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

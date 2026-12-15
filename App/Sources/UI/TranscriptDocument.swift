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
    private(set) var text = ""
    private(set) var ranges: [NSRange] = []
    private(set) var headers: [NSRange] = []

    init(timeline: [TimelineWord], source: UUID?, files: [UUID: Transcript], rate: FrameRate) {
        self.timeline = timeline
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
                word.mediaID != words[i - 1].mediaID || (!timeline.isEmpty && timeline[i].clipID != timeline[i - 1].clipID) {
                paragraph = i
                var heading = (i == 0 ? "" : "\n\n") + rate.timecode(word.start)
                if let speaker = word.speaker {
                    let names = files[word.mediaID]?.speakers ?? []
                    let name = names.indices.contains(speaker) ? names[speaker] : "Speaker \(speaker + 1)"
                    heading += "   " + name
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

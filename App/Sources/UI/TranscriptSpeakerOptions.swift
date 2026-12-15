import EditorCore
import Foundation

struct TranscriptSpeakerOptions {
    struct Choice {
        let index: Int
        let name: String
        let newIn: Set<UUID>
    }

    let media: Set<UUID>
    let shared: [Choice]
    let next: Int?
    let canClear: Bool
    let canRename: Bool

    init(words: ArraySlice<TranscriptDocument.Word>, files: [UUID: Transcript], used: Set<Int>) {
        let ids = Set(words.lazy.map(\.mediaID))
        media = ids
        // Captions can still refer to gaps in the names list. Only append new speakers.
        let namesCount = files.values.lazy.map { $0.speakers.count }.max() ?? 0
        let count = max(namesCount, (used.lazy.filter((0..<64).contains).max() ?? -1) + 1)
        next = count < 64 ? count : nil
        shared = (0..<min(64, count)).compactMap { index in
            let placeholder = "Speaker \(index + 1)"
            var names = Set<String>()
            var missing = ids
            for file in files.values where file.speakers.indices.contains(index) {
                let name = file.speakers[index].trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty, name != placeholder else { continue }
                names.insert(name)
                missing.remove(file.mediaID)
            }
            if names.isEmpty, used.contains(index) {
                // Assignment already creates the default label. No source needs an explicit rename.
                return Choice(index: index, name: placeholder, newIn: [])
            }
            guard names.count == 1, let name = names.first else { return nil }
            return Choice(index: index, name: name, newIn: missing)
        }
        canClear = words.contains { $0.speaker != nil }
        canRename = ids.count == 1 && words.first?.speaker != nil && words.allSatisfy { $0.speaker == words.first?.speaker }
    }
}

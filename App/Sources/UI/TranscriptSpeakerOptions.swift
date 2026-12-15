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

    init(words: ArraySlice<TranscriptDocument.Word>, files: [UUID: Transcript]) {
        let ids = Set(words.lazy.map(\.mediaID))
        media = ids
        // Captions share speaker numbers across the project. Never reuse a number with conflicting names.
        let count = files.values.lazy.map { $0.speakers.count }.max() ?? 0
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
            guard names.count == 1, let name = names.first else { return nil }
            return Choice(index: index, name: name, newIn: missing)
        }
        canClear = words.contains { $0.speaker != nil }
        canRename = ids.count == 1 && words.first?.speaker != nil && words.allSatisfy { $0.speaker == words.first?.speaker }
    }
}

import EditorCore
import Foundation

struct TranscriptSpeakerOptions {
    struct Choice {
        let index: Int
        let name: String
        let newIn: Set<UUID>
        let local: Bool
    }

    let media: Set<UUID>
    let shared: [Choice]
    let next: Int?
    let canClear: Bool
    let canRename: Bool
    let hasConflicts: Bool

    func title(for choice: Choice) -> String {
        shared.contains { $0.index != choice.index && $0.name == choice.name }
            ? "\(choice.name) · Speaker \(choice.index + 1)" : choice.name
    }

    init(words: ArraySlice<TranscriptDocument.Word>, files: [UUID: Transcript],
         used: Set<Int>, usedByFile: [UUID: Set<Int>]) {
        let ids = Set(words.lazy.map(\.mediaID))
        media = ids
        // Captions can still refer to gaps in the names list. Only append new speakers.
        let namesCount = files.values.lazy.map { $0.speakers.count }.max() ?? 0
        let known = ids.reduce(into: used) { $0.formUnion(usedByFile[$1] ?? []) }
        let count = max(namesCount, (known.lazy.filter((0..<64).contains).max() ?? -1) + 1)
        next = count < 64 ? count : nil
        var conflicts = false
        shared = (0..<min(64, count)).compactMap { index in
            let placeholder = "Speaker \(index + 1)"
            var local = Set<String>(), elsewhere = Set<String>()
            var missing = ids
            for file in files.values where file.speakers.indices.contains(index) {
                let name = file.speakers[index].trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty, name != placeholder else { continue }
                if ids.contains(file.mediaID) {
                    local.insert(name)
                    missing.remove(file.mediaID)
                } else {
                    elsewhere.insert(name)
                }
            }
            // A number is local to its recording. Importing a name into an occupied
            // unnamed slot would rename unrelated words outside the selection.
            let occupied = missing.contains { usedByFile[$0]?.contains(index) == true }
            if local.count > 1 || (!local.isEmpty && occupied) {
                conflicts = true
                return nil
            }
            if let name = local.first {
                return Choice(index: index, name: name, newIn: missing, local: true)
            }
            if occupied { return Choice(index: index, name: placeholder, newIn: [], local: true) }
            if elsewhere.count == 1, let name = elsewhere.first {
                return Choice(index: index, name: name, newIn: ids, local: false)
            }
            guard elsewhere.isEmpty, used.contains(index) else { return nil }
            return Choice(index: index, name: placeholder, newIn: [], local: false)
        }.sorted { lhs, rhs in
            lhs.local == rhs.local ? lhs.index < rhs.index : lhs.local
        }
        hasConflicts = conflicts
        canClear = words.contains { $0.speaker != nil }
        canRename = ids.count == 1 && words.first?.speaker != nil && words.allSatisfy { $0.speaker == words.first?.speaker }
    }
}

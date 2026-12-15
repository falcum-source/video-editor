import EditorCore
import Foundation

/// A timeline selection can span files. The engine writes the same speaker number to all of
/// them, but the names attached to that number belong to each file separately.
struct TranscriptSpeakerOptions {
    let media: Set<UUID>
    let shared: [Int]
    let next: Int?
    let canClear: Bool
    let canRename: Bool

    init(words: ArraySlice<TranscriptDocument.Word>, files: [UUID: Transcript]) {
        let ids = Set(words.lazy.map(\.mediaID))
        let lists = ids.map { files[$0]?.speakers ?? [] }
        let count = lists.map(\.count).max() ?? 0
        media = ids
        shared = (0..<min(64, lists.first?.count ?? 0)).filter { index in
            lists.allSatisfy { $0.indices.contains(index) && $0[index] == lists.first?[index] }
        }
        next = count < 64 ? count : nil
        canClear = words.contains { $0.speaker != nil }
        canRename = ids.count == 1 && words.first?.speaker != nil && words.allSatisfy { $0.speaker == words.first?.speaker }
    }
}

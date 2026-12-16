import EditorCore
import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif

/// Private reminders, never an assertion that unmarked lines were confirmed.
/// Store only random clip IDs and SHA-256 digests. Undo can return to a prior
/// line, so leave its digest in place until the user explicitly keeps it.
struct CaptionDraftLedger: Sendable {
    let projectID: UUID
    let file: URL
    private static let lock = NSLock()
    private static let limit = 8 * 1024 * 1024
    private typealias Entries = [String: Data]

    private static func digest(_ data: Data) -> Data {
        #if canImport(CryptoKit)
        Data(SHA256.hash(data: data))
        #else
        Data(TransferHashing.sha256(Array(data)))
        #endif
    }

    private func checksum(_ body: Data) -> Data {
        Self.digest(Data("draft-v1/\(projectID)/".utf8) + body)
    }

    private func load() throws -> Entries {
        guard FileManager.default.fileExists(atPath: file.path) else { return [:] }
        guard let revision = MediaFileIdentity.readOnWorker(file), revision.byteCount <= Self.limit else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let data = try Data(contentsOf: file)
        let body = data.dropFirst(32)
        guard data.prefix(32) == checksum(body), revision == MediaFileIdentity.readOnWorker(file) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return try JSONDecoder().decode(Entries.self, from: body)
    }

    private func write(_ entries: Entries) throws {
        let body = try JSONEncoder().encode(entries)
        guard body.count + 32 <= Self.limit else { throw CocoaError(.fileWriteOutOfSpace) }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try (checksum(body) + body).write(to: file, options: .atomic)
    }

    private func candidates(in project: Project, ids: Set<UUID>) throws -> [(CaptionDraft, Data)] {
        guard project.id == projectID else { throw CaptionDraft.Issue.changed }
        var seen = Set<UUID>()
        var matches: [(CaptionDraft, Data)] = []
        for track in project.tracks {
            for clip in track.clips where ids.contains(clip.id) {
                guard seen.insert(clip.id).inserted else { throw CaptionDraft.Issue.changed }
                guard !track.hidden, !track.locked, clip.isEnabled, clip.graphic == nil,
                      clip.speed == 1, !clip.freeze, !clip.reversed, clip.speedRamp == nil,
                      let title = clip.title else { continue }
                var value = "\(projectID)/\(project.focusedSequence?.uuidString ?? "-")/\(track.id)/\(clip.id)/\(clip.mediaID)/"
                value += "\(clip.start.flicks)/\(clip.sourceStart.flicks)/\(clip.duration.flicks)/\(title.words.count)/"
                for word in title.words {
                    value += "\(word.start.flicks)/\(word.duration.flicks)/\(word.text.utf8.count)/\(word.text)"
                }
                value += title.text
                let row = CaptionDraft(id: clip.id, start: clip.start, text: title.text)
                matches.append((row, Self.digest(Data(value.utf8))))
            }
        }
        return matches
    }

    /// Run on a worker. Serialize read/modify/write across editor windows.
    func record(_ rows: [CaptionDraft], in project: Project) throws {
        guard !rows.isEmpty else { return }
        let matches = try candidates(in: project, ids: Set(rows.map(\.id)))
        guard matches.map(\.0) == rows else { throw CaptionDraft.Issue.changed }
        Self.lock.lock()
        defer { Self.lock.unlock() }
        var entries = try load()
        for (row, digest) in matches { entries[row.id.uuidString] = digest }
        try write(entries)
    }

    func pending(in project: Project) throws -> [CaptionDraft] {
        let entries = try Self.lock.withLock { try load() }
        guard !entries.isEmpty else { return [] }
        let candidates = try candidates(in: project, ids: Set(entries.keys.compactMap(UUID.init(uuidString:))))
        return candidates.compactMap { row, digest in
            entries[row.id.uuidString] == digest ? row : nil
        }.sorted { $0.start < $1.start }
    }

    func keep(_ row: CaptionDraft, in project: Project) throws {
        guard let (candidate, value) = try candidates(in: project, ids: [row.id]).first,
              row == candidate else { throw CaptionDraft.Issue.changed }
        Self.lock.lock()
        defer { Self.lock.unlock() }
        var entries = try load()
        guard let saved = entries.removeValue(forKey: row.id.uuidString) else { return }
        guard value == saved else { throw CaptionDraft.Issue.changed }
        try write(entries)
    }
}

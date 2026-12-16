import EditorCore
import Foundation

/// Files belonging to one pending paste. A destination may be a duplicate of
/// the source, including its media IDs, with different recordings after relink.
struct ClipboardMedia: Sendable {
    var board: ClipClipboard
    private(set) var added: [MediaItem] = []
    private(set) var missing = 0
    private var created: [URL: MediaFileIdentity] = [:]

    /// Clipboard JSON can come from outside the app. Accept only leaf names
    /// and media actually reached through the selected clips and sequences.
    static func validate(_ board: ClipClipboard) throws {
        var children: [UUID: [UUID]] = [:]
        for sequence in board.nested {
            guard children[sequence.id] == nil else { throw CocoaError(.fileReadCorruptFile) }
            children[sequence.id] = sequence.tracks.flatMap(\.clips).map(\.mediaID)
        }
        var pending = board.clips.map(\.mediaID), used = Set<UUID>()
        while let id = pending.popLast() {
            if used.insert(id).inserted, let inner = children[id] { pending += inner }
        }
        guard used.count == board.media.count,
              Set(board.media.map(\.id)) == used,
              Set(board.media.filter { $0.kind == .sequence }.map(\.id)) == Set(children.keys)
        else { throw CocoaError(.fileReadCorruptFile) }
        for item in board.mediaWithFiles where !item.fileName.isEmpty {
            let name = item.fileName
            guard name != ".", name != "..", !name.unicodeScalars.contains("/"), !name.unicodeScalars.contains("\0")
            else { throw CocoaError(.fileReadInvalidFileName) }
        }
    }

    /// Only remove files created by this attempt, never existing destination
    /// media or a recording that somebody has replaced since the copy.
    func discard() {
        for (url, identity) in created where MediaFileIdentity.readOnWorker(url) == identity {
            try? FileManager.default.removeItem(at: url)
        }
    }

    static func prepare(_ board: ClipClipboard, from source: URL, to target: URL,
                        destination: Project) throws -> Self {
        var result = Self(board: board)
        do {
            try result.copyFiles(from: source, to: target, destination: destination)
            return result
        } catch {
            result.discard()
            throw error
        }
    }

    private mutating func copyFiles(from source: URL, to target: URL, destination: Project) throws {
        let files = FileManager.default
        func checkDirectory(_ url: URL) throws {
            if files.fileExists(atPath: url.path),
               try files.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType != .typeDirectory {
                throw CocoaError(.fileReadInvalidFileName)
            }
        }
        for url in [source.deletingLastPathComponent(), source, target.deletingLastPathComponent(), target] {
            try checkDirectory(url)
        }
        var reserved = Set(destination.media.map { $0.fileName.lowercased() })
        var names: [String: String] = [:]
        var remap: [UUID: UUID] = [:]
        for i in board.media.indices {
            try Task.checkCancellation()
            var item = board.media[i]
            guard item.hasFile else { continue }
            let name = item.fileName
            let from = source.appendingPathComponent(name, isDirectory: false)
            let identity = name.isEmpty ? nil : MediaFileIdentity.readOnWorker(from)
            if !name.isEmpty, identity == nil, files.fileExists(atPath: from.path) {
                throw CocoaError(.fileReadInvalidFileName)
            }
            if let existing = destination.mediaItem(item.id) {
                var normalized = item
                normalized.fileName = identity == nil ? "" : existing.fileName
                let local = target.appendingPathComponent(existing.fileName, isDirectory: false)
                if normalized == existing, identity == nil ||
                    (!existing.fileName.isEmpty && MediaFileIdentity.readOnWorker(local) != nil &&
                     files.contentsEqual(atPath: from.path, andPath: local.path)) {
                    continue
                }
                remap[item.id] = UUID()
            }
            if let identity {
                if let copied = names[name] {
                    item.fileName = copied
                } else {
                    if !files.fileExists(atPath: target.path) {
                        // Never recreate a project deleted in another window.
                        try files.createDirectory(at: target, withIntermediateDirectories: false)
                    }
                    let original = target.appendingPathComponent(name, isDirectory: false)
                    if reserved.contains(name.lowercased()) || files.fileExists(atPath: original.path) {
                        let ext = (name as NSString).pathExtension
                        item.fileName = UUID().uuidString + (ext.isEmpty ? "" : "." + ext)
                    }
                    let to = target.appendingPathComponent(item.fileName, isDirectory: false)
                    try files.copyItem(at: from, to: to)
                    created[to] = MediaFileIdentity.readOnWorker(to)
                    guard created[to] != nil, MediaFileIdentity.readOnWorker(from) == identity else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    names[name] = item.fileName
                    reserved.insert(item.fileName.lowercased())
                }
                var opened = item
                opened.id = remap[item.id] ?? item.id
                added.append(opened)
            } else {
                item.fileName = ""
                missing += 1
            }
            board.media[i] = item
        }
        try Task.checkCancellation()
        if !remap.isEmpty { remapReferences(remap, in: destination) }
    }

    private mutating func remapReferences(_ changed: [UUID: UUID], in destination: Project) {
        var ids = changed
        // Reusing a parent sequence already in the project would point its
        // pasted children straight back to the replacement recording.
        var affected = Set(changed.keys)
        var parents: [UUID: [UUID]] = [:]
        for sequence in board.nested {
            for clip in sequence.tracks.flatMap(\.clips) {
                parents[clip.mediaID, default: []].append(sequence.id)
            }
        }
        var pending = Array(affected)
        while let id = pending.popLast() {
            for parent in parents[id] ?? [] where affected.insert(parent).inserted {
                if destination.mediaItem(parent) != nil { ids[parent] = UUID() }
                pending.append(parent)
            }
        }
        func remap(_ id: inout UUID) { if let new = ids[id] { id = new } }
        for i in board.media.indices { remap(&board.media[i].id) }
        for i in board.lanes.indices {
            for c in board.lanes[i].clips.indices { remap(&board.lanes[i].clips[c].mediaID) }
        }
        for i in board.nested.indices {
            remap(&board.nested[i].id)
            for t in board.nested[i].tracks.indices {
                for c in board.nested[i].tracks[t].clips.indices {
                    remap(&board.nested[i].tracks[t].clips[c].mediaID)
                }
            }
        }
    }
}

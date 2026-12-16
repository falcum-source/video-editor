import EditorCore
import Foundation

/// Files belonging to one pending paste. A destination may be a duplicate of
/// the source, including its media IDs, with different recordings after relink.
struct ClipboardMedia: Sendable {
    var board: ClipClipboard
    private(set) var added: [MediaItem] = []
    private(set) var missing = 0
    private var created: [URL: MediaFileIdentity] = [:]
    private var reused: [URL: MediaFileIdentity] = [:]

    /// Playback preparation can suspend while another window or Files
    /// replaces a recording without changing the timeline or its filename.
    var destinationUnchanged: Bool {
        created.allSatisfy { MediaFileIdentity.readOnWorker($0.key) == $0.value } &&
            reused.allSatisfy { MediaFileIdentity.readOnWorker($0.key) == $0.value }
    }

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
        let originals = Set(board.media.map(\.id))
        let sourceID = board.sourceProject
        // Try the original identity first. When a duplicate project has edited
        // it, search the same collision slots on later pastes. Never coalesce
        // unrelated items just because their filenames or content match.
        func slot(_ original: UUID, matches: (MediaItem) -> Bool) throws -> UUID {
            var candidate = original
            while let existing = destination.mediaItem(candidate) {
                try Task.checkCancellation()
                if matches(existing) { return candidate }
                candidate = Self.alternate(sourceID, candidate)
                while originals.contains(candidate) || remap.values.contains(candidate) {
                    candidate = Self.alternate(sourceID, candidate)
                }
            }
            return candidate
        }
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
            let resolved = try slot(item.id) { existing in
                var normalized = item
                normalized.id = existing.id
                normalized.fileName = identity == nil ? "" : existing.fileName
                guard normalized == existing else { return false }
                guard identity != nil else { return true }
                let local = target.appendingPathComponent(existing.fileName, isDirectory: false)
                guard !existing.fileName.isEmpty, let existingFile = MediaFileIdentity.readOnWorker(local),
                      files.contentsEqual(atPath: from.path, andPath: local.path) else { return false }
                reused[local] = existingFile
                return true
            }
            if resolved != item.id { remap[item.id] = resolved }
            if let existing = destination.mediaItem(resolved) {
                if let identity, MediaFileIdentity.readOnWorker(from) != identity {
                    throw CocoaError(.fileReadCorruptFile)
                }
                board.media[i].fileName = existing.fileName
                continue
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
        if !board.nested.isEmpty {
            var comparison = Project(name: "Paste")
            comparison.settings.frameRate = board.frameRate
            comparison.media = board.media
            comparison.nested = board.nested
            try comparison.changeSettings(rate: destination.settings.frameRate)

            // Resolve children first. A changed child also changes each
            // ancestor's clip references, even if all filenames still match.
            var remaining = comparison.nested
            var unresolved = Set(remaining.map(\.id))
            while !remaining.isEmpty {
                let count = remaining.count
                var deferred: [NestedSequence] = []
                for var sequence in remaining {
                    try Task.checkCancellation()
                    if sequence.tracks.contains(where: { $0.clips.contains { unresolved.contains($0.mediaID) } }) {
                        deferred.append(sequence)
                        continue
                    }
                    for t in sequence.tracks.indices {
                        for c in sequence.tracks[t].clips.indices {
                            if let next = remap[sequence.tracks[t].clips[c].mediaID] {
                                sequence.tracks[t].clips[c].mediaID = next
                            }
                        }
                    }
                    let resolved = try slot(sequence.id) { item in
                        guard let current = destination.nestedSequence(item.id) else { return false }
                        return Self.sameEdit(sequence, current)
                    }
                    if resolved != sequence.id { remap[sequence.id] = resolved }
                    unresolved.remove(sequence.id)
                }
                guard deferred.count < count else { throw CocoaError(.fileReadCorruptFile) }
                remaining = deferred
            }
        }
        if !remap.isEmpty { remapReferences(remap) }
    }

    private static func alternate(_ project: UUID, _ previous: UUID) -> UUID {
        var b = TransferHashing.sha256(Array(("paste/" + project.uuidString + "/" + previous.uuidString).utf8))
        b[6] = (b[6] & 0x0f) | 0x80
        b[8] = (b[8] & 0x3f) | 0x80
        return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
                           b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
    }

    /// Core renews clip and effect IDs on the first paste. Compare all
    /// editorial data, including link and group membership, independently of
    /// those fresh IDs. Track IDs are stable and identify multicam angles.
    private static func sameEdit(_ source: NestedSequence, _ existing: NestedSequence) -> Bool {
        var normalized = source
        normalized.id = existing.id
        guard normalized.tracks.count == existing.tracks.count else { return false }
        var links: [UUID: UUID] = [:], groups: [UUID: UUID] = [:]
        func match(_ old: UUID?, _ new: UUID?, in pairs: inout [UUID: UUID]) -> Bool {
            guard let old, let new else { return old == new }
            if let known = pairs[old] { return known == new }
            pairs[old] = new
            return true
        }
        for t in normalized.tracks.indices {
            let clips = existing.tracks[t].clips
            guard normalized.tracks[t].clips.count == clips.count else { return false }
            for i in clips.indices {
                var clip = normalized.tracks[t].clips[i]
                let other = clips[i]
                guard match(clip.linkID, other.linkID, in: &links), match(clip.groupID, other.groupID, in: &groups),
                      clip.effects.count == other.effects.count, clip.audioEffects.count == other.audioEffects.count,
                      clip.masks.count == other.masks.count else { return false }
                clip.id = other.id
                clip.linkID = other.linkID
                clip.groupID = other.groupID
                for j in clip.effects.indices { clip.effects[j].id = other.effects[j].id }
                for j in clip.audioEffects.indices { clip.audioEffects[j].id = other.audioEffects[j].id }
                for j in clip.masks.indices { clip.masks[j].id = other.masks[j].id }
                normalized.tracks[t].clips[i] = clip
            }
        }
        return Set(links.values).count == links.count && Set(groups.values).count == groups.count && normalized == existing
    }

    private mutating func remapReferences(_ ids: [UUID: UUID]) {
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

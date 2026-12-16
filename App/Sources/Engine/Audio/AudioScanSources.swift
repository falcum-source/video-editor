import AVFoundation
import EditorCore
import Foundation

/// A single noise or loudness operation can visit a recording repeatedly
/// across clips and passes. Pin each source once, then check the whole set
/// again before committing any changes. Used only by the measuring task.
final class AudioScanSources {
    private let library: MediaLibrary
    private var entries: [UUID: MediaLibrary.Loaded] = [:]
    private var reverseIDs: [UUID: UUID] = [:]
    private var pending = Set<UUID>()
    private var changed = false

    init(_ library: MediaLibrary) { self.library = library }

    func include(_ item: MediaItem, source: MediaLibrary.Loaded, reverse: UUID? = nil) {
        if let prior = entries[item.id] {
            if prior.loadID != source.loadID { changed = true }
        } else {
            guard source.asset.url.standardizedFileURL == library.url(item).standardizedFileURL,
                  source.matchesCensorTracks(of: item) else {
                changed = true
                return
            }
            entries[item.id] = source
            pending.insert(item.id)
        }
        if let reverse {
            if let prior = reverseIDs[item.id], prior != reverse { changed = true }
            reverseIDs[item.id] = reverse
        }
    }

    /// Check new inputs before reading. Recheck even the first voice in a
    /// batch after the last voice finishes. The path alone can stay unchanged.
    func isCurrent(all: Bool) async -> Bool {
        guard !changed, !Task.isCancelled else { return false }
        let ids = all ? Set(entries.keys) : pending
        do {
            for id in ids {
                guard let entry = entries[id] else { return false }
                try await entry.requireCurrentSpeechSource()
            }
        } catch { return false }
        pending.removeAll(keepingCapacity: true)
        return !Task.isCancelled && ids.allSatisfy { id in
            library.entry(id)?.loadID == entries[id]?.loadID
                && (reverseIDs[id] == nil || library.reversed.entry(id)?.loadID == reverseIDs[id])
        }
    }
}

import EditorCore
import Foundation

/// The recorder and the editor's players share one process-wide audio
/// session. A player created for another window or export must not switch
/// the session to playback-only in the middle of a take.
final class VoiceOverSession {
    static let shared = VoiceOverSession()
    private let lock = NSLock()
    private var owner: UUID?

    func claim(_ id: UUID) -> Bool {
        lock.withLock {
            guard owner == nil else { return false }
            owner = id
            return true
        }
    }

    func release(_ id: UUID) {
        lock.withLock {
            if owner == id { owner = nil }
        }
    }

    func whenIdle(_ update: () -> Void) {
        lock.withLock {
            if owner == nil { update() }
        }
    }
}

struct VoiceOverPlacement {
    let start: Time
    let sequence: UUID?

    enum Result: Equatable {
        case placed, silentMix, binOnly
    }

    /// A take belongs to its original sequence even if another timeline
    /// opens while the file is being finalised. Keep it in the bin if the
    /// sequence disappeared, without adding a clip to a different sequence.
    func insert(_ item: MediaItem, into root: inout Project) throws -> Result {
        if let sequence {
            guard var target = root.focused(on: sequence) else {
                root.media.append(item)
                return .binOnly
            }
            let result = try place(item, in: &target)
            root.absorb(target)
            return result
        }
        return try place(item, in: &root)
    }

    private func place(_ item: MediaItem, in project: inout Project) throws -> Result {
        let rate = project.settings.frameRate
        let range = TimeRange(start: max(.zero, rate.snap(start)), duration: max(rate.frame, rate.floor(item.duration)))
        let available = project.audioTracks.first { track in
            !track.locked && !track.muted && !track.clips.contains { $0.range.overlaps(range) }
                && !project.mixPaths(for: track).isEmpty
        }
        let trackID = available?.id ?? project.addTrack(.audio)
        project.media.append(item)
        _ = try project.insert(media: item.id, inTrack: trackID, at: range.start, mode: .nearestFree)
        guard let track = project.track(trackID), !project.mixPaths(for: track).isEmpty else { return .silentMix }
        return .placed
    }

    static func nextName(in project: Project) -> String {
        let prefix = "Voice-over "
        let numbers = Set(project.media.compactMap { item -> Int? in
            guard item.name.hasPrefix(prefix), let number = Int(item.name.dropFirst(prefix.count)), number > 0
            else { return nil }
            return number
        })
        let highest = numbers.max() ?? 0
        if highest < Int.max { return prefix + String(highest + 1) }
        // Imported names can contain any number, including Int.max.
        var first = 1
        while numbers.contains(first) { first += 1 }
        return prefix + String(first)
    }
}

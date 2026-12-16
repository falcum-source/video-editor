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
                && heard(track, in: project, during: range)
        }
        let trackID = available?.id ?? project.addTrack(.audio)
        project.media.append(item)
        _ = try project.insert(media: item.id, inTrack: trackID, at: range.start, mode: .nearestFree)
        guard let track = project.track(trackID), heard(track, in: project, during: range) else { return .silentMix }
        return .placed
    }

    // mixPaths excludes static mutes, but an automated fader can open only
    // outside this take. At least one path must pass the recording through
    // all its faders together, including any pre-fader sends.
    private func heard(_ track: Track, in project: Project, during range: TimeRange) -> Bool {
        project.mixPaths(for: track).contains { path in
            let curves = path.stages.compactMap { stage in
                stage.gainKeyframes.isEmpty ? nil : Animatable(value: stage.gain, keyframes: stage.gainKeyframes)
            }
            func open(_ time: Time) -> Bool { curves.allSatisfy { $0.value(at: time) > 0 } }
            if open(range.start) { return true }

            // Recorded faders are linear between keys. Two opposite fades
            // can both be open in the middle even if closed at the endpoints.
            var edges = [range.start, range.end]
            for curve in curves {
                for key in curve.keyframes where key.time > range.start && key.time < range.end {
                    edges.append(key.time)
                }
            }
            edges.sort()
            for (a, b) in zip(edges, edges.dropFirst()) where b > a {
                if open(a + Time(flicks: (b - a).flicks / 2)) { return true }
            }
            return false
        }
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

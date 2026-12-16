import EditorCore
import Foundation

/// A clip can keep its ID across a replacement. Don't use the old recording's
/// cuts on a newly trimmed, reversed or replaced clip, even on a cache hit.
struct SceneRead {
    let sequence: [UUID]
    let clip: Clip?
    let item: MediaItem

    func matches(_ project: Project, sequence: [UUID]) -> Bool {
        guard sequence == self.sequence, let current = project.mediaItem(item.id),
              current.kind == .video, current.fileName == item.fileName,
              current.duration == item.duration else { return false }
        guard let clip else { return true }
        return project.clip(clip.id) == clip
    }

    /// A VFR recording can hold the preceding picture for seconds. Include
    /// that picture as a baseline so the first new frame can itself be a cut.
    static func sampleTime(_ time: Time, duration: Time, in range: TimeRange) -> Time? {
        guard time < range.end else { return nil }
        if time >= range.start { return time }
        return duration > range.start - time ? range.start : nil
    }

    /// Cancellation must interrupt the wait too. Ignoring a cancelled sleep
    /// here would repeatedly wake the main actor until the user lifts a finger.
    @MainActor
    static func ready(dragging: () -> Bool, stopped: () -> Bool) async -> Bool {
        while !Task.isCancelled && !stopped() {
            if !dragging() { return true }
            do { try await Task.sleep(for: .milliseconds(100)) }
            catch { return false }
        }
        return false
    }
}

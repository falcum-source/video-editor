import EditorCore

/// One timeline build at a time. On a slow device a new drag may begin
/// before an abandoned drag finishes, without a main-thread rebuild in between.
struct LivePreviewBuild {
    private(set) var generation = 0
    private(set) var busy = false

    mutating func invalidate() { generation &+= 1 }

    mutating func begin() -> Int? {
        guard !busy else { return nil }
        busy = true
        return generation
    }

    /// Show intermediate results during continuous motion, but don't retry
    /// an unchanged target when its media layout can't be swapped in live.
    mutating func finish(_ token: Int, dragging: Bool, shown: Project?, target: Project,
                         current: Project) -> (apply: Bool, follow: Bool) {
        busy = false
        guard dragging, let shown, !Self.samePlaybackInputs(shown, current) else { return (false, false) }
        guard token == generation else { return (false, true) }
        return (true, !Self.samePlaybackInputs(target, current))
    }

    /// Marks and filing change the edit and its history, but never the
    /// picture or sound. Require every other field, including future ones,
    /// to match. The caller still checks which files are open.
    static func samePlaybackInputs(_ a: Project, _ b: Project) -> Bool {
        func inputs(_ project: Project) -> Project {
            var value = project
            value.name = ""
            value.markers = []
            value.inPoint = nil
            value.outPoint = nil
            value.sourceMarks = []
            value.panel = ProjectPanel()
            return value
        }
        return inputs(a) == inputs(b)
    }

    /// Cheap preflight. PlayerEngine still verifies the built media segments.
    /// Compare directly to avoid allocating boxed values for every timeline clip.
    static func sameTiming(_ a: Project, _ b: Project) -> Bool {
        guard a.settings.frameRate == b.settings.frameRate, a.media.count == b.media.count,
              a.tracks.count == b.tracks.count else { return false }
        for i in a.tracks.indices {
            let lhs = a.tracks[i], rhs = b.tracks[i]
            guard lhs.id == rhs.id, lhs.kind == rhs.kind, lhs.hidden == rhs.hidden,
                  lhs.muted == rhs.muted, lhs.clips.count == rhs.clips.count else { return false }
            for j in lhs.clips.indices {
                let x = lhs.clips[j], y = rhs.clips[j]
                guard x.id == y.id, x.mediaID == y.mediaID, x.start == y.start, x.duration == y.duration,
                      x.sourceStart == y.sourceStart, x.speed == y.speed, x.muted == y.muted,
                      x.transitionIn == y.transitionIn, x.speedRamp == y.speedRamp, x.reversed == y.reversed,
                      x.freeze == y.freeze, x.slowMotionQuality == y.slowMotionQuality,
                      x.isEnabled == y.isEnabled, x.audioStream == y.audioStream,
                      audible(x) == audible(y) else { return false }
            }
        }
        return true
    }

    private static func audible(_ clip: Clip) -> Bool {
        clip.volume > 0 || clip.keyframes.volume.contains { $0.value > 0 }
    }
}

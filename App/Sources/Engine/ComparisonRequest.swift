import EditorCore
import Foundation

enum ComparisonSource: String, CaseIterable, Sendable {
    case withoutColour, original
}

/// Only the selected layer contributes to Before. Offsets, selection and
/// file identity are part of the request so an old still can't be reused
/// across a cut, an Undo, or a relink at the same URL.
struct ComparisonRequest: Equatable, Sendable {
    let source: ComparisonSource
    let projectID: UUID
    let path: [UUID]
    let settings: ProjectSettings
    let clip: Clip
    let item: MediaItem
    let time: Time
    let url: URL
    let revision: MediaFileIdentity
    let load: UUID?
    let reverseLoad: UUID?
    var programToneMapsHDR = false

    /// A manual curve on another clip puts the whole SDR sequence in
    /// linear BT.2020 and gives Automatic HDR clips the Natural knee.
    /// Original deliberately drops the sequence and clip treatments.
    func displayPipeline(for isolated: Project) -> ColorPipeline {
        if source == .withoutColour && programToneMapsHDR { return .sdrToneMapped }
        return isolated.colorPipeline(output: .sdr)
    }

    static func target(_ project: Project, selection: UUID?, at time: Time) -> (Clip, MediaItem, Time)? {
        guard let selection, let index = project.locate(selection) else { return nil }
        let track = project.tracks[index.track]
        guard track.kind == .video, !track.hidden else { return nil }
        let clip = track.clips[index.clip]
        // Pausing AVPlayer can land anywhere within a frame. Match
        // TransportTimecode's containing frame, never the nearest edit
        // boundary (which can already belong to the next clip).
        let frame = project.settings.frameRate.floor(time)
        guard clip.isEnabled, clip.start <= frame, time < clip.end,
              let item = project.mediaItem(clip.mediaID), item.kind == .video || item.kind == .image,
              project.settings.width > 0, project.settings.height > 0 else { return nil }
        return (clip, item, frame)
    }

    var elapsed: Time { time - clip.start }

    /// Cap both portrait and landscape. Even sides for the video compositor.
    var size: (width: Int, height: Int) {
        let scale = min(1, 1280 / Double(max(settings.width, settings.height)))
        func side(_ n: Int) -> Int { 2 * max(1, Int((Double(n) * scale / 2).rounded())) }
        return (side(settings.width), side(settings.height))
    }

    /// Shift only the timeline origin. Changing sourceStart or trimming the
    /// clip here would alter ramp integration, shutter samples and fade clocks.
    func isolated() -> Project {
        var picture = clip
        picture.start = .zero
        picture.color = .identity
        picture.transitionIn = nil
        picture.linkID = nil
        picture.groupID = nil
        picture.blendMode = .normal
        picture.muted = true
        if source == .original {
            picture.transform = .identity
            picture.keyframes = .none
            picture.opacity = 1
            picture.fadeIn = .zero
            picture.fadeOut = .zero
            picture.stabilization = nil
            picture.masks.removeAll()
            picture.effects.removeAll()
            picture.slowMotionQuality = .frameSampling
            picture.toneMapping = nil
        }
        var project = Project(name: "Compare", settings: settings)
        project.media = [item]
        project.tracks = [Track(kind: .video, name: "Before", clips: [picture], muted: true)]
        return project
    }
}

/// Only one comparison decoder and compositor at a time, including across
/// windows. Cancelled scrub requests release their place in the queue.
actor ComparisonLane {
    static let shared = ComparisonLane()
    private var busy = false
    private var waiting: [(UUID, CheckedContinuation<Void, Error>)] = []
    var count: Int { waiting.count + (busy ? 1 : 0) }

    func run<Result: Sendable>(_ render: @Sendable () async throws -> Result) async throws -> Result {
        try Task.checkCancellation()
        if busy {
            let id = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { waiting.append((id, $0)) }
            } onCancel: {
                Task { await self.cancel(id) }
            }
        }
        busy = true
        defer {
            if waiting.isEmpty { busy = false }
            else { waiting.removeFirst().1.resume() }
        }
        try Task.checkCancellation()
        let result = try await render()
        try Task.checkCancellation()
        return result
    }

    private func cancel(_ id: UUID) {
        guard let i = waiting.firstIndex(where: { $0.0 == id }) else { return }
        waiting.remove(at: i).1.resume(throwing: CancellationError())
    }
}

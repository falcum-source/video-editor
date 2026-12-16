import AVFoundation
import EditorCore
import Foundation

enum ComparisonError: LocalizedError {
    case sourceChanged, unavailable

    var errorDescription: String? {
        switch self {
        case .sourceChanged: return "The source file changed. Reopen or relink it to compare."
        case .unavailable: return "Couldn’t draw this clip. Try another frame."
        }
    }
}

extension EditorModel {
    /// No decoder, file checks or full timeline build in the view's clock update.
    @MainActor
    func comparisonRequest(source: ComparisonSource) -> ComparisonRequest? {
        guard isOpen, !isGone, !isDragging, !player.isPlaying, !isRecordingVoiceOver else { return nil }
        let timeline = project
        guard let (clip, item, frame) = ComparisonRequest.target(timeline, selection: selection, at: player.time)
        else { return nil }
        let url = library.url(item)
        let video = item.kind == .video ? library.entry(item.id) : nil
        let reverse = item.kind == .video && clip.reversed ? library.reversed.entry(item.id) : nil
        guard let revision = item.kind == .video ? video?.fileIdentity : library.photoRevision(item.fileName)
        else { return nil }
        if item.kind == .video {
            guard video?.video != nil, video?.asset.url.standardizedFileURL == url.standardizedFileURL else { return nil }
            if clip.reversed {
                guard reverse?.video != nil, reverse?.sourceRevision == revision,
                      reverse?.sourceLength == item.duration else { return nil }
            }
        } else if filler?.video == nil { return nil }
        return ComparisonRequest(source: source, projectID: rootProject.id, path: timelinePath,
                                 settings: timeline.settings, clip: clip, item: item, time: frame, url: url,
                                 revision: revision, load: video?.loadID, reverseLoad: reverse?.loadID,
                                 programToneMapsHDR: source == .withoutColour && player.usesManualToneMapping)
    }

    /// Use this from a cancellable task keyed by the complete request. Never
    /// replace the player item, seek, publish a project or write render cache.
    @MainActor
    func comparisonStill(_ request: ComparisonRequest) async throws -> CGImage {
        try Task.checkCancellation()
        guard comparisonRequest(source: request.source) == request else { throw CancellationError() }
        let inputs = ComparisonInputs(request, library: library, filler: filler)
        let image = try await ComparisonLane.shared.run { try await inputs.render() }
        try Task.checkCancellation()
        guard comparisonRequest(source: request.source) == request else { throw CancellationError() }
        return image
    }
}

/// Retain just immutable opened assets and tracks, like the player's build
/// worker. Never use the live library's mutable tables across a suspension.
struct ComparisonInputs: @unchecked Sendable {
    private let request: ComparisonRequest
    private let folder: URL
    private let video: MediaLibrary.Loaded?
    private let reverse: ReversedMedia.Copy?
    private let filler: MediaLibrary.Loaded?

    init(_ request: ComparisonRequest, library: MediaLibrary, filler: MediaLibrary.Loaded?) {
        self.request = request
        folder = library.folder
        video = request.load == nil ? nil : library.entry(request.item.id)
        reverse = request.reverseLoad == nil ? nil : library.reversed.entry(request.item.id)
        self.filler = filler
    }

    func render() async throws -> CGImage {
        try Task.checkCancellation()
        let item = request.item
        let library = MediaLibrary(folder: folder)
        guard library.url(item) == request.url,
              MediaFileIdentity.readOnWorker(request.url) == request.revision else { throw ComparisonError.sourceChanged }
        if item.kind == .video {
            guard let video, video.video != nil, video.loadID == request.load, video.fileIdentity == request.revision,
                  video.asset.url.standardizedFileURL == request.url.standardizedFileURL else { throw ComparisonError.sourceChanged }
            library.install(video, for: item.id)
            if request.clip.reversed {
                guard let reverse, reverse.video != nil, reverse.loadID == request.reverseLoad,
                      reverse.sourceRevision == request.revision, reverse.sourceLength == item.duration else {
                    throw ComparisonError.sourceChanged
                }
                library.reversed.set(reverse, for: item.id)
            }
        }

        let project = request.isolated()
        let rate = request.settings.frameRate
        // Output is a display still. Use the compositor's SDR output policy
        // (Rec.709, with the clip's chosen HDR roll-off when applicable).
        guard let built = CompositionBuilder.build(project, library: library, filler: nil,
                                                    color: request.displayPipeline(for: project)),
              let instruction = built.videoComposition.instructions.first as? FrameInstruction,
              var layer = instruction.layers.first, layer.clip.id == request.clip.id else {
            throw ComparisonError.unavailable
        }
        var at = request.elapsed
        if item.kind == .image {
            // One frame of filler, even for a photograph held for hours.
            // Rebase the layer clock, keeping fade, mask, animation, motion
            // blur and keyframe samples relative to the same clip edges.
            guard let from = filler?.video, let track = built.composition.addMutableTrack(
                withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid
            ) else { throw ComparisonError.unavailable }
            let range = CMTimeRange(start: .zero, duration: rate.frameCM)
            try track.insertTimeRange(range, of: from, at: .zero)
            layer.clip.start = .zero - at
            built.videoComposition.instructions = [
                FrameInstruction(timeRange: range, layers: [layer], frame: rate.frame,
                                 filler: track.trackID, finalQuality: true)
            ]
            at = .zero
        }
        try Task.checkCancellation()
        let size = request.size
        let generator = StillRenderer.generator(built, width: size.width, height: size.height, frameRate: rate)
        let reader = ComparisonReader(generator)
        let image = try await reader.image(at: at.cm)
        try Task.checkCancellation()
        guard MediaFileIdentity.readOnWorker(request.url) == request.revision else { throw ComparisonError.sourceChanged }
        return image
    }
}

/// Each generator is configured once and used for one read. Its only
/// concurrent operation is AVFoundation's request cancellation.
private final class ComparisonReader: @unchecked Sendable {
    let generator: AVAssetImageGenerator
    init(_ generator: AVAssetImageGenerator) { self.generator = generator }

    func image(at time: CMTime) async throws -> CGImage {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await generator.image(at: time).image
        } onCancel: {
            self.generator.cancelAllCGImageGeneration()
        }
    }
}

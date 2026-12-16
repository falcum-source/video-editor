import AVFoundation
import EditorCore
import Foundation
import Vision

extension DialogueTracking {
    struct Result: Sendable {
        let project: Project
        let followed: Int
        let total: Int
        let samples: Int
        let limited: Bool
        let sources: [Source]

        /// A pending drag or transcript check can outlive tracking. Recheck
        /// just the recordings used by the new position keys before publish.
        func validate(in library: MediaLibrary, isolation: isolated (any Actor)? = #isolation) async throws {
            try await DialogueTracking.validate(sources, in: library)
        }
    }

    /// No image generators, face boxes or retained media assets survive
    /// the tracking pass. The load ID changes even on a same-path reopen.
    struct Source: Sendable {
        let id: UUID
        let loadID: UUID
        let revision: MediaFileIdentity
    }

    static func validate(_ sources: [Source], in library: MediaLibrary,
                         isolation: isolated (any Actor)? = #isolation) async throws {
        try Task.checkCancellation()
        for source in sources {
            guard let current = library.entry(source.id), current.loadID == source.loadID else { throw Failure.changed }
            let revision = await MediaFileIdentity.read(current.asset.url)
            try Task.checkCancellation()
            guard revision == source.revision else { throw Failure.changed }
        }
        // A relink can finish while a different file's stat is pending.
        for source in sources {
            guard let current = library.entry(source.id), current.loadID == source.loadID,
                  current.fileIdentity == source.revision else { throw Failure.changed }
        }
    }

    enum Failure: LocalizedError {
        case changed

        var errorDescription: String? {
            "The picture changed during speaker tracking. Reopen the project and try Auto captions again."
        }
    }

    /// One local, upright thumbnail at a time. An exact request prevents a
    /// nearby keyframe of the previous shot from becoming the new anchor.
    private final class Reader: @unchecked Sendable {
        let generator: AVAssetImageGenerator

        init(_ asset: AVAsset) {
            generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: DialogueTracking.thumbnailSide, height: DialogueTracking.thumbnailSide)
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
        }

        func detect(at time: Time) async throws -> Detection {
            let image = await withTaskCancellationHandler(operation: {
                try? await generator.image(at: time.cm).image
            }, onCancel: { generator.cancelAllCGImageGeneration() })
            try Task.checkCancellation()
            guard let image else { return .blocked }
            return autoreleasepool {
                let faces = VNDetectFaceRectanglesRequest()
                let bodies = VNDetectHumanRectanglesRequest()
                bodies.upperBodyOnly = true
                let handler = VNImageRequestHandler(cgImage: image, options: [:])
                guard (try? handler.perform([faces, bodies])) != nil else { return .blocked }
                func box(_ item: VNDetectedObjectObservation) -> PictureBox {
                    let rect = item.boundingBox
                    return PictureBox(lowerLeftX: Double(rect.minX), y: Double(rect.minY),
                                      width: Double(rect.width), height: Double(rect.height))
                }
                let heads = faces.results ?? []
                let people = bodies.results ?? []
                guard heads.allSatisfy({ $0.confidence >= 0.5 }),
                      people.allSatisfy({ $0.confidence >= 0.5 }) else { return .blocked }
                if heads.isEmpty && people.isEmpty { return .empty }
                guard let head = DialogueTracking.subject(faces: heads.map { box($0) },
                                                          people: people.map { box($0) }) else { return .blocked }
                return .head(head)
            }
        }
    }

    private struct SourceFrame: Hashable {
        let media: UUID
        let time: Time
    }

    /// Call on the prepared caption track, before committing the edit.
    /// Missing pictures keep the generated position. A changed recording or
    /// cancellation invalidates the whole result, including earlier shots.
    static func follow(project: Project, trackID: UUID, library: MediaLibrary, style: CaptionStyle? = nil,
                       progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> Result {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(30))
        let plan = try plan(project, trackID: trackID)
        var sources: [UUID: MediaLibrary.Loaded] = [:]
        var snapshots: [Source] = []
        for id in Set(plan.probes.compactMap { $0.target?.mediaID }) {
            guard let item = project.mediaItem(id), let entry = library.entry(id),
                  entry.video != nil, let revision = entry.fileIdentity else { continue }
            guard entry.asset.url.standardizedFileURL == library.url(item).standardizedFileURL else {
                throw Failure.changed
            }
            sources[id] = entry
            snapshots.append(Source(id: id, loadID: entry.loadID, revision: revision))
        }
        try await validate(snapshots, in: library)
        var limited = plan.limited
        var detections: [SourceFrame: Detection] = [:]
        var observations = [Detection](repeating: .blocked, count: plan.probes.count)
        var reader: Reader?
        var current: UUID?
        var lastProgress = -1
        progress(0)
        for (i, probe) in plan.probes.enumerated() {
            try Task.checkCancellation()
            guard clock.now < deadline else { limited = true; break }
            let percent = i * 100 / plan.probes.count
            if percent > lastProgress {
                if percent > 0 { progress(Double(percent) / 100) }
                lastProgress = percent
            }
            guard let clip = probe.target, let time = probe.source, let entry = sources[clip.mediaID],
                  time >= .zero, time < entry.length, let media = project.mediaItem(clip.mediaID),
                  time < media.duration else { continue }
            let cue = project.tracks[plan.track].clips[probe.caption]
            let path = suppliedPath(for: cue, style: style)
            var head: PictureBox
            if let path {
                let previous = i > 0 ? plan.probes[i - 1] : nil
                let next = i + 1 < plan.probes.count ? plan.probes[i + 1] : nil
                guard let box = suppliedHead(path, at: probe, previous: previous, next: next) else {
                    observations[i] = .supplied(nil)
                    continue
                }
                head = box
            } else {
                let key = SourceFrame(media: clip.mediaID, time: time)
                if detections[key] == nil {
                    if current != clip.mediaID {
                        reader = Reader(entry.asset)
                        current = clip.mediaID
                    }
                    detections[key] = try await reader?.detect(at: time)
                }
                let detection = detections[key] ?? .blocked
                guard case .head(let box) = detection else {
                    observations[i] = detection
                    continue
                }
                head = box
            }
            if let setting = clip.stabilization {
                guard let solution = StabilizationLibrary.shared.solution(for: setting) else { continue }
                head = solution.stabilized(head, at: clip.sourceTime(at: probe.time), zoom: setting.crop)
            }
            observations[i] = path == nil ? .head(head) : .supplied(head)
        }
        try Task.checkCancellation()
        let output = try apply(plan, to: project, observations: heads(observations, plan: plan),
                               carryAfterLoss: false) {
            GameDialogue.estimatedWidth(of: $0, in: project.settings)
        }
        try await validate(snapshots, in: library)
        try Task.checkCancellation()
        progress(1)
        return Result(project: output.project, followed: output.followed, total: project.tracks[plan.track].clips.count,
                      samples: detections.count, limited: limited,
                      sources: snapshots.filter { output.sourceIDs.contains($0.id) })
    }
}

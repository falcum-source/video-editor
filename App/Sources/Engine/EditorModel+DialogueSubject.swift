import EditorCore
import UIKit

struct DialogueSubjectShot: Identifiable {
    let id = UUID()
    let image: UIImage
    let request: DialogueSubjectPlan
    let pick: DialogueTracking.Pick

    var time: Time { request.time }
    var name: String { request.name }
    var count: Int { request.count }
    var replacing: Int { request.replacing }
}

extension EditorModel {
    @MainActor
    func dialogueSubject(trackID: UUID, speaker: Int) async throws -> DialogueSubjectShot {
        try Task.checkCancellation()
        guard !isGone, !isDragging, !analysis.isRunning, !captionProgress.isRunning else {
            throw DialogueSubjectPlan.Failure.busy
        }
        let snapshot = project, path = timelinePath, time = player.time
        let prepare = Task.detached(priority: .userInitiated) {
            try DialogueSubjectPlan(project: snapshot, path: path, trackID: trackID, speaker: speaker, at: time)
        }
        let request = try await withTaskCancellationHandler {
            try await prepare.value
        } onCancel: { prepare.cancel() }
        try Task.checkCancellation()
        let pick = try DialogueTracking.Pick(clip: request.shot, at: request.time, project: snapshot, library: library)
        let image = try await pick.preview(in: self)
        try Task.checkCancellation()
        guard !isGone, !isDragging, request.isCurrent(project, path: timelinePath) else {
            throw DialogueSubjectPlan.Failure.stale
        }
        return DialogueSubjectShot(image: image, request: request, pick: pick)
    }

    /// Analyse from the exact frame the editor saw. A relink, edit or sequence
    /// switch invalidates the entire result, including after Vision finishes.
    @MainActor
    func followDialogueSubject(_ shot: DialogueSubjectShot, region: PictureBox, replacing: Bool) async throws -> Int {
        let request = shot.request, pick = shot.pick
        try Task.checkCancellation()
        guard !isGone, !isDragging, request.isCurrent(project, path: timelinePath) else {
            throw DialogueSubjectPlan.Failure.stale
        }
        guard replacing || request.replacing == 0 else { throw DialogueSubjectPlan.Failure.protected }
        guard !captionProgress.isRunning, analysis.begin(.track, clipID: request.shot.id) else {
            throw DialogueSubjectPlan.Failure.busy
        }
        defer { analysis.end() }
        let report = MediaReadProgress.reporter(analysis.reporter())
        let worker = Task { @MainActor [library] in
            let heads = try await pick.observations(for: request.plan.probes, box: region, library: library,
                                                    progress: report)
            try Task.checkCancellation()
            let placement = Task.detached(priority: .userInitiated) {
                try request.apply(heads, replacing: replacing)
            }
            return try await withTaskCancellationHandler {
                try await placement.value
            } onCancel: { placement.cancel() }
        }
        analysis.attach(cancel: { worker.cancel() })
        let result = try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: { worker.cancel() }
        try await DialogueTracking.validate([pick.source], in: library)
        try Task.checkCancellation()
        if analysis.isCancelled { throw CancellationError() }
        guard !isGone, !isDragging, !captionProgress.isRunning, request.isCurrent(project, path: timelinePath) else {
            throw DialogueSubjectPlan.Failure.stale
        }
        guard edit("Follow speaker", { $0 = result.project }) else { throw DialogueSubjectPlan.Failure.same }
        return result.count
    }
}

import Combine
import EditorCore
import Foundation
import Photos
import PhotosUI
import SwiftUI
import os

/// How far bringing items in from the photo gallery (`model.galleryImport`), or pasting or dropping them from other
/// apps (`model.pasteProgress`), has got. Used from the main thread.
final class GalleryImportProgress: ObservableObject {
    /// Items are being copied in (iCloud downloads included).
    @Published private(set) var isRunning = false
    /// 0…1 over all the chosen items.
    @Published private(set) var fraction: Double = 0
    /// Which item is being copied, from 1, and how many there are.
    @Published private(set) var current = 0
    @Published private(set) var total = 0

    @Published private(set) var checking: (index: Int, count: Int)?
    enum FinalStep { case cancelling, finishing }
    @Published private(set) var finalStep: FinalStep?
    private(set) var isFiles = false
    /// Coordination and volume clones do not report byte counts. Animate
    /// while waiting for the provider instead of showing a stuck zero bar.
    var displayedFraction: Double? {
        if checking != nil || finalStep != nil { return nil }
        let completed = Double(max(0, current - 1)) / Double(max(1, total))
        return isFiles && fraction <= completed ? nil : fraction
    }

    @Published private(set) var canCancel = false
    private var job: Task<Void, Never>?
    private(set) var generation = UUID()

    func attach(_ task: Task<Void, Never>) {
        job = task
        canCancel = true
    }

    func cancel(generation expected: UUID? = nil) {
        if let expected, expected != generation || !canCancel { return }
        job?.cancel()
        finishCopying()
    }

    func finishCopying() {
        // Both cancellation and publishing detach the task. Preserve the reason through cleanup.
        if let job { finalStep = job.isCancelled ? .cancelling : .finishing }
        generation = UUID()
        job = nil
        canCancel = false
    }

    func begin(_ count: Int, files: Bool = false) {
        finalStep = nil
        isFiles = files
        generation = UUID()
        total = count; current = 0; fraction = 0; isRunning = true
    }

    func item(_ index: Int) {
        current = index + 1
        set(Double(index) / Double(max(total, 1)))
    }

    func checkingItem(_ index: Int, count: Int) {
        checking = (index + 1, count)
    }

    /// One item's own progress, 0…1.
    func within(_ index: Int, _ part: Double, generation expected: UUID? = nil) {
        // A report that arrives late, after the next item started or the import ended, is dropped.
        guard isRunning, index + 1 == current, expected == nil || expected == generation, part.isFinite else { return }
        set((Double(index) + min(max(part, 0), 1)) / Double(max(total, 1)))
    }

    func end() {
        finishCopying()
        checking = nil
        finalStep = nil
        isRunning = false; fraction = 1
    }

    /// Published only in steps of a percent: downloads report many times a second.
    private func set(_ value: Double) {
        if value - fraction >= 0.01 || value == 1 { fraction = value }
    }
}

extension EditorModel {
    @MainActor
    func importPicked(_ items: [PhotosPickerItem]) async {
        await importPhotos(count: items.count, at: nil, track: nil) { index, report in
            let result = try await PhotoRequest<PickedFile?>.run(discard: { $0?.remove() }) { reply in
                let progress = items[index].loadTransferable(type: PickedFile.self, completionHandler: reply)
                let observation = progress.observe(\.fractionCompleted, options: [.initial, .new]) { progress, _ in
                    report(progress.fractionCompleted)
                }
                return {
                    observation.invalidate()
                    progress.cancel()
                }
            }
            guard let result else { throw GalleryFetch.Failure.noFile }
            return GalleryFetch.File(url: result.url, name: result.url.deletingPathExtension().lastPathComponent)
        }
    }

    @MainActor
    func importFromGallery(_ ids: [String], at time: Time? = nil, track: UUID? = nil) async {
        await importPhotos(count: ids.count, at: time, track: track) { index, report in
            try await GalleryFetch.file(for: ids[index], progress: report)
        }
    }

    /// The picker and gallery both stage files before making a single undoable edit.
    /// The task survives dismissal of its originating view. Only explicit cancellation stops it.
    @MainActor
    private func importPhotos(count: Int, at time: Time?, track: UUID?,
                              fetch: @escaping (Int, @escaping @Sendable (Double) -> Void) async throws -> GalleryFetch.File) async {
        guard count > 0, !isGone else { return }
        let progress = galleryImport
        guard !progress.isRunning else {
            message = "Wait for the current import to finish or cancel it first."
            return
        }
        let destination = time ?? player.time, path = timelinePath
        imports += 1
        progress.begin(count)
        let generation = progress.generation
        defer {
            progress.end()
            imports -= 1
        }
        let job = Task { @MainActor in
            var batch: MediaImportBatch
            do { batch = try MediaImportBatch(root: self.store.root) }
            catch { self.message = "Couldn’t prepare the import. Check available storage."; return }
            defer { batch.cleanUp() }
            var report = PhotoImportReport()
            for index in 0..<count {
                guard !Task.isCancelled, !self.isGone else { break }
                progress.item(index)
                do {
                    let file = try await fetch(index) { part in
                        Task { @MainActor in progress.within(index, part, generation: generation) }
                    }
                    defer { file.remove() }
                    try Task.checkCancellation()
                    guard !self.isGone else { break }
                    try await batch.add(file.url, index: index, name: file.name, moving: true)
                } catch {
                    if Task.isCancelled { break }
                    report.record(error, item: index + 1)
                    if PhotoImportIssue.cancelled(error) { continue }
                    importLog.error("Photos import failed: \(String(describing: error), privacy: .private)")
                    if EditorModel.isOutOfSpace(error) { break }
                }
            }
            let staged = await self.prepareImports(batch, progress: progress) { index, error in
                report.record(error, item: index + 1)
            }
            progress.finishCopying()
            if Task.isCancelled || self.isGone {
                self.discard(staged)
                return
            }
            if let summary = report.message(added: staged.count, total: count) { self.message = summary }
            await self.commitImports(staged, at: destination, track: track, path: path)
        }
        progress.attach(job)
        await job.value
    }
}

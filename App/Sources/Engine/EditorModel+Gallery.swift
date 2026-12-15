import Combine
import EditorCore
import Foundation
import Photos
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

    func begin(_ count: Int) {
        total = count; current = 0; fraction = 0; isRunning = true
    }

    func item(_ index: Int) {
        current = index + 1
        set(Double(index) / Double(max(total, 1)))
    }

    /// One item's own progress, 0…1.
    func within(_ index: Int, _ part: Double) {
        // A report that arrives late, after the next item started or the import ended, is dropped.
        guard isRunning, index + 1 == current else { return }
        set((Double(index) + min(max(part, 0), 1)) / Double(max(total, 1)))
    }

    func end() {
        isRunning = false; fraction = 1
    }

    /// Published only in steps of a percent: downloads report many times a second.
    private func set(_ value: Double) {
        if abs(value - fraction) >= 0.01 || value == 0 { fraction = value }
    }
}

extension EditorModel {
    /// Copies photo library items (`GalleryItem.id`s, in the order chosen) into the project and puts them on the
    /// timeline at the requested drop point or the playhead, as one undo step. `galleryImport`
    /// shows the progress; a failed item is told in `message` and the others still come in.
    @MainActor
    func importFromGallery(_ ids: [String], at time: Time? = nil, track: UUID? = nil) async {
        guard !ids.isEmpty else { return }
        // A task of its own, so the import runs to its end even if the screen that started it goes away.
        await Task { @MainActor in await self.runGalleryImport(ids, at: time, track: track) }.value
    }

    @MainActor
    private func runGalleryImport(_ ids: [String], at time: Time?, track: UUID?) async {
        imports += 1
        defer { imports -= 1 }
        let assets = PhotoGallery.assets(ids)
        if assets.count < ids.count {
            message = ids.count == 1 ? "Couldn't add the item: it is no longer in the photo library."
                : "Some of the chosen items are no longer in the photo library."
        }
        let progress = galleryImport
        progress.begin(assets.count)
        defer { progress.end() }
        var added: [MediaItem] = []
        for (index, asset) in assets.enumerated() {
            if isGone { break }
            progress.item(index)
            let file: GalleryFetch.File
            do {
                file = try await GalleryFetch.file(for: asset) { part in
                    Task { @MainActor in progress.within(index, part) }
                }
            } catch {
                importLog.error("Gallery item failed: \(String(describing: error), privacy: .public)")
                message = "Couldn't add one of the chosen items: \(error.localizedDescription)"
                continue
            }
            // The temporary copy is moved in, not copied again.
            if let media = await importOne(at: file.url, name: file.name, moving: true) { added.append(media) }
            file.remove()
        }
        await add(added, at: time, track: track)
    }
}

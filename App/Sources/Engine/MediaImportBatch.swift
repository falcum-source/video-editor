import EditorCore
import Foundation

/// A slow second provider must not leave the first selection in a durable
/// project. Temporary files stay on the project volume until the final probes.
struct MediaImportBatch {
    struct Input {
        let id: UUID
        let index: Int
        let name: String
        let url: URL
        let revision: MediaFileIdentity
    }

    private let directory: URL
    private(set) var inputs: [Input] = []

    init(root: URL) throws {
        directory = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask,
                                                appropriateFor: root, create: true)
    }

    mutating func add(_ source: URL, index: Int, name: String? = nil, moving: Bool = false,
                      expected: MediaFileIdentity? = nil, progress: (@Sendable (Double) -> Void)? = nil) async throws {
        let id = UUID()
        let ext = source.pathExtension.isEmpty ? "mov" : source.pathExtension.lowercased()
        let url = directory.appendingPathComponent(id.uuidString + "." + ext)
        let revision = try await MediaImportStorage.install(source, at: url, moving: moving,
                                                            expected: expected, progress: progress)
        inputs.append(Input(id: id, index: index, name: name ?? source.deletingPathExtension().lastPathComponent,
                            url: url, revision: revision))
    }

    func cleanUp() {
        let scratch = directory
        Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: scratch) }
    }
}

/// The AV assets must open at their final URLs. Record only generated names
/// before moving them, so a crash mid-probe cannot leak a private selection
/// into a duplicate. A receipt never authorizes deleting a media file.
struct MediaImportReceipt {
    let url: URL
    private let revision: MediaFileIdentity
    private let names: Set<String>

    init(_ batch: MediaImportBatch, in folder: URL) throws {
        names = Set(batch.inputs.map { $0.url.lastPathComponent })
        url = folder.appendingPathComponent(UUID().uuidString + ".json")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        revision = try ProjectWrite.publish(JSONEncoder().encode(names), to: url, replacing: nil)
    }

    /// An explicit version restore may depend on an imported file even when
    /// the saved main timeline no longer uses it. Leave ordinary unused media alone.
    static func unpublished(in folder: URL, saved: Project, restoring: Project?) throws -> Set<String> {
        let files = FileManager.default
        let entries: [URL]
        do { entries = try files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) }
        catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            return []
        }
        var excluded = Set<String>()
        for file in entries where file.pathExtension == "json" {
            let names = try JSONDecoder().decode(Set<String>.self, from: Data(contentsOf: file))
            excluded.formUnion(names.map { $0.lowercased() })
        }
        for item in saved.media + (restoring?.media ?? []) where item.hasFile {
            excluded.remove(item.fileName.lowercased())
        }
        return excluded
    }

    /// Called by the importing editor only. Another scene saving the same
    /// project, or a background save during a drag, can't retire this receipt.
    func retire(saved: Project, media: URL) -> Bool {
        let published = Set(saved.media.filter(\.hasFile).map(\.fileName))
        for name in names where !published.contains(name) {
            // An inaccessible volume while backgrounded is not proof of absence.
            do {
                _ = try FileManager.default.attributesOfItem(atPath: media.appendingPathComponent(name).path)
                return false
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                continue
            } catch { return false }
        }
        if MediaFileIdentity.readOnWorker(url) == revision { try? FileManager.default.removeItem(at: url) }
        return true
    }
}

extension EditorModel {
    @MainActor
    func prepareImports(_ batch: MediaImportBatch, progress: GalleryImportProgress,
                        failed: (Int, Error) -> Void) async -> [MediaLibrary.Staged] {
        guard !isGone, !Task.isCancelled, !batch.inputs.isEmpty else { return [] }
        let receipt: MediaImportReceipt
        do {
            receipt = try MediaImportReceipt(batch, in: store.importReceipts(rootProject.id))
        } catch {
            for input in batch.inputs { failed(input.index, error) }
            return []
        }
        var staged: [MediaLibrary.Staged] = []
        for (index, input) in batch.inputs.enumerated() {
            guard !Task.isCancelled, !isGone else { break }
            progress.checkingItem(index, count: batch.inputs.count)
            do {
                staged.append(try await library.stageImport(at: input.url, name: input.name, moving: true,
                                                            expected: input.revision, id: input.id))
            } catch {
                if Task.isCancelled { break }
                failed(input.index, error)
            }
        }
        if Task.isCancelled || isGone {
            discard(staged)
            staged.removeAll()
        }
        if staged.isEmpty {
            _ = receipt.retire(saved: rootProject, media: library.folder)
        } else {
            pendingImports.append(receipt)
        }
        return staged
    }
}

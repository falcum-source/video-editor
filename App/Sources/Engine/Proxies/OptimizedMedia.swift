import EditorCore
import Foundation

/// A completed optimisation can wait for a timeline drag to finish. Neither
/// filename alone identifies the recording we checked before that wait.
struct OptimizedMedia {
    let original: String
    let sourceRevision: MediaFileIdentity
    let fileName: String
    let revision: MediaFileIdentity
    let rate: FrameRate
    let streams: [MediaAudioStream]

    func unchanged(in folder: URL) -> Bool {
        MediaFileIdentity.readOnWorker(folder.appendingPathComponent(original)) == sourceRevision
            && MediaFileIdentity.readOnWorker(folder.appendingPathComponent(fileName)) == revision
    }

    /// Used only before adoption. Never delete a replacement from Files.
    func discard(in folder: URL) {
        let url = folder.appendingPathComponent(fileName)
        if MediaFileIdentity.readOnWorker(url) == revision { try? FileManager.default.removeItem(at: url) }
    }
}

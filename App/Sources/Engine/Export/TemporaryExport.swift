import Foundation

/// One private directory per direct export. Its owner is the job presented to
/// the share sheet, or the editor holding its last still or frame sequence.
/// Queued files and caller-provided destinations never belong to this object.
final class TemporaryExport: Sendable {
    static let prefix = "DirectExport-"
    let folder: URL

    init(in temporary: URL = FileManager.default.temporaryDirectory) throws {
        folder = temporary.appendingPathComponent(Self.prefix + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    }

    deinit {
        // A sequence can have a thousand frames. Keep removal off the UI thread.
        let directory = folder
        Task.detached(priority: .utility) { try? FileManager.default.removeItem(at: directory) }
    }
}

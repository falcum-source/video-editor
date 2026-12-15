import CoreTransferable
import Foundation
import UniformTypeIdentifiers

/// A video or picture chosen in the photo picker, copied to a temporary file (the picker's own file is gone as
/// soon as its callback returns).
struct PickedFile: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { received in try PickedFile.keep(received.file) }
        FileRepresentation(importedContentType: .image) { received in try PickedFile.keep(received.file) }
    }

    /// Each copy gets a folder of its own, so it keeps the name it had in the photo library ("IMG_0042.MOV", which
    /// becomes the clip's name) and two files with the same name don't collide.
    private static let folderPrefix = "Picked-"

    private static func keep(_ file: URL) throws -> PickedFile {
        let files = FileManager.default
        let folder = files.temporaryDirectory
            .appendingPathComponent(folderPrefix + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        let copy = folder.appendingPathComponent(file.lastPathComponent)
        do {
            try files.copyItem(at: file, to: copy)
        } catch {
            try? files.removeItem(at: folder)
            throw error
        }
        return PickedFile(url: copy)
    }

    /// Removes the temporary copy, once it has been brought into a project (or couldn't be).
    func remove() {
        let files = FileManager.default
        let folder = url.deletingLastPathComponent()
        // Only a folder made by `keep` goes as a whole; a file that lies anywhere else is removed alone.
        if folder.lastPathComponent.hasPrefix(PickedFile.folderPrefix) {
            try? files.removeItem(at: folder)
        } else {
            try? files.removeItem(at: url)
        }
    }
}

import CoreTransferable
import Foundation
import UniformTypeIdentifiers

/// A video or picture chosen in the photo picker, copied to a temporary file (the picker's own file is gone as
/// soon as its callback returns).
struct PickedFile: Transferable {
    let url: URL

    // Each type is listed on its own: a picker item offers exact types (com.apple.quicktime-movie, public.mpeg-4,
    // public.heic…), and a general type alone (.movie) doesn't always match them. The exact ones come first so
    // the picker hands over the file as it is instead of converting it.
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .quickTimeMovie) { try PickedFile.keep($0.file, as: .quickTimeMovie) }
        FileRepresentation(importedContentType: .mpeg4Movie) { try PickedFile.keep($0.file, as: .mpeg4Movie) }
        FileRepresentation(importedContentType: .movie) { try PickedFile.keep($0.file, as: .movie) }
        FileRepresentation(importedContentType: .video) { try PickedFile.keep($0.file, as: .video) }
        FileRepresentation(importedContentType: .audiovisualContent) { try PickedFile.keep($0.file, as: .audiovisualContent) }
        FileRepresentation(importedContentType: .heic) { try PickedFile.keep($0.file, as: .heic) }
        FileRepresentation(importedContentType: .heif) { try PickedFile.keep($0.file, as: .heif) }
        FileRepresentation(importedContentType: .jpeg) { try PickedFile.keep($0.file, as: .jpeg) }
        FileRepresentation(importedContentType: .png) { try PickedFile.keep($0.file, as: .png) }
        FileRepresentation(importedContentType: .image) { try PickedFile.keep($0.file, as: .image) }
    }

    /// Each copy gets a folder of its own, so it keeps the name it had in the photo library ("IMG_0042.MOV", which
    /// becomes the clip's name) and two files with the same name don't collide.
    private static let folderPrefix = "Picked-"

    private static func keep(_ file: URL, as type: UTType) throws -> PickedFile {
        let files = FileManager.default
        let folder = files.temporaryDirectory
            .appendingPathComponent(folderPrefix + UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        var name = file.lastPathComponent.isEmpty ? "Media" : file.lastPathComponent
        // The importer tells pictures from videos by the extension: a file without one gets its type's.
        if (name as NSString).pathExtension.isEmpty {
            name += "." + PickedFile.fileExtension(for: type)
        }
        let copy = folder.appendingPathComponent(name)
        do {
            try MediaImportStorage.copy(file, to: copy)
        } catch {
            try? files.removeItem(at: folder)
            throw error
        }
        return PickedFile(url: copy)
    }

    /// An extension for a type; the general types have none of their own.
    static func fileExtension(for type: UTType) -> String {
        if let ext = type.preferredFilenameExtension { return ext }
        return type.conforms(to: .image) ? "jpg" : "mov"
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

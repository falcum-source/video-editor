import Foundation

/// An exported file with its media, as one folder: `<Name>/<Name>.fcpxml` (or `.xml`, `.edl`) and
/// `<Name>/Media/…`, the paths in the file being relative to it. Written as a zip (to share from a phone) or as a
/// folder.
public enum ExchangePackage {
    /// The folder's name for a project.
    public static func folderName(for export: ExchangeExport) -> String {
        (export.fileName as NSString).deletingPathExtension
    }

    /// The paths in the package, each with what goes there: the exported file's bytes, or a media file on disk.
    /// `files` gives each media id's file (a trimmed copy, or the one in the project); ids without one are left
    /// out (the exported file still names them).
    public static func contents(of export: ExchangeExport, files: [UUID: URL],
                                options: ExchangeOptions = ExchangeOptions()) -> [(path: String, data: Data?, file: URL?)] {
        let folder = folderName(for: export)
        var out: [(path: String, data: Data?, file: URL?)] = [(folder + "/" + export.fileName, export.data, nil)]
        var seen = Set<String>()
        for media in export.media {
            guard let url = files[media.mediaID] else { continue }
            let path = folder + "/" + (options.mediaFolder.isEmpty ? "" : options.mediaFolder + "/") + media.exportedName
            guard ZipPath.isSafe(path), seen.insert(path.lowercased()).inserted else { continue }
            out.append((path, nil, url))
        }
        return out
    }

    /// Writes the package as a zip at `url` (replacing what is there). Media files are stored as they are; the
    /// exported file is deflated when `codec` is given. `progress` gets the bytes written so far.
    public static func writeZip(_ export: ExchangeExport, files: [UUID: URL], to url: URL,
                                options: ExchangeOptions = ExchangeOptions(), codec: ZipDeflateCodec? = nil,
                                progress: ((UInt64) -> Void)? = nil) throws {
        let writer = try ZipWriter(url: url, codec: codec)
        writer.progress = progress
        for entry in contents(of: export, files: files, options: options) {
            if let data = entry.data { try writer.add(path: entry.path, data: data) }
            if let file = entry.file { try writer.add(path: entry.path, file: file) }
        }
        try writer.finish()
    }

    /// Writes the package as a folder inside `parent` (replacing one of the same name); media is copied. Gives the
    /// folder.
    @discardableResult
    public static func writeFolder(_ export: ExchangeExport, files: [UUID: URL], in parent: URL,
                                   options: ExchangeOptions = ExchangeOptions()) throws -> URL {
        let fm = FileManager.default
        let root = parent.appendingPathComponent(folderName(for: export), isDirectory: true)
        try? fm.removeItem(at: root)
        for entry in contents(of: export, files: files, options: options) {
            let target = try ZipPath.components(entry.path).reduce(parent) { $0.appendingPathComponent($1) }
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            if let data = entry.data { try data.write(to: target, options: .atomic) }
            if let file = entry.file { try fm.copyItem(at: file, to: target) }
        }
        return root
    }
}

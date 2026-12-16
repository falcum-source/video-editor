import Foundation

/// The interchange files other editors write that a project can be brought in from. Premiere Pro and LumaFusion's
/// own project files are undocumented, so their edits come in through one of these: FCPXML (Final Cut Pro,
/// LumaFusion, DaVinci Resolve), Final Cut Pro 7 XML (Premiere Pro, Resolve) or a CMX 3600 EDL (any editor).
public enum ImportFormat: String, Sendable, CaseIterable {
    case fcpxml, xmeml, edl

    public var title: String {
        switch self {
        case .fcpxml: return "Final Cut Pro XML (FCPXML)"
        case .xmeml: return "Final Cut Pro 7 XML"
        case .edl: return "EDL (CMX 3600)"
        }
    }

    /// The file name endings the app's file picker should offer. `.fcpxmld` is a folder: the app reads the
    /// `Info.fcpxml` inside it.
    public static let fileExtensions = ["fcpxml", "fcpxmld", "xml", "edl"]

    /// What kind of file this is, from its contents first (an `.xml` can be either XML kind) and its name second.
    public static func detect(data: Data, fileName: String) -> ImportFormat? {
        let head = String(decoding: data.prefix(4096), as: UTF8.self)
        if head.contains("<fcpxml") { return .fcpxml }
        if head.contains("<xmeml") { return .xmeml }
        let ext = (fileName as NSString).pathExtension.lowercased()
        let trimmed = head.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}")))
        if trimmed.hasPrefix("<") {
            // Some other XML: only trust the name.
            return ext == "fcpxml" || ext == "fcpxmld" ? .fcpxml : nil
        }
        if ext == "edl" { return .edl }
        let lines = head.split(whereSeparator: \.isNewline)
        if lines.contains(where: { $0.hasPrefix("TITLE:") || $0.hasPrefix("FCM:") }) { return .edl }
        if lines.contains(where: { EDLImporter.isEventLine(String($0)) }) { return .edl }
        return nil
    }
}

public enum ImportError: Error, Equatable {
    case unknownFormat
    /// The file couldn't be read as its format (broken XML, wrong encoding); the reason is for the user.
    case unreadable(String)
    /// The file holds no timeline to bring in.
    case noSequence
}

/// A file the imported project uses. The project's media item with the same `id` has `fileName` "" until the
/// user points the app at the file (`Project.relink`).
public struct ImportedMedia: Identifiable, Hashable, Sendable {
    /// The `MediaItem` id in the imported project.
    public var id: UUID
    public var name: String
    /// Where the file was on the machine that wrote the project: a `file://` URL or a plain path, as in the file.
    /// Empty when the file doesn't say (an EDL often only names the reel). Its last part is the file's name, for
    /// finding it again.
    public var originalPath: String
    public var kind: MediaKind
    /// The file's length as the project file gives it, if it does.
    public var duration: Time?
    public var width: Int
    public var height: Int
    public var frameRate: FrameRate?
    public var hasAudio: Bool
    /// The tape or camera roll name (EDL, Final Cut Pro 7 XML), when given.
    public var reel: String?
    /// The clips' places in this file are timecodes (an EDL), not times from the file's start: when relinking,
    /// pass the file's own start timecode (`Project.relink(_:to:timecodeStart:)`).
    public var sourceTimesAreTimecode: Bool

    /// The file's own name, from `originalPath` (or `name` when there is no path).
    public var originalFileName: String {
        Self.fileName(in: originalPath) ?? name
    }

    /// Separate the final path component *before* unescaping. An exported
    /// "Take %20.mov" ends in "Take%20%2520.mov", not two spaces. An escaped
    /// slash must not silently redirect relinking to a different basename.
    static func fileName(in path: String) -> String? {
        guard !path.isEmpty else { return nil }
        let drive = path.firstIndex(of: ":") == path.index(after: path.startIndex)
        let posix = path.hasPrefix("/") && !path.hasPrefix("//")
        let normalized = posix ? path : path.replacingOccurrences(of: "\\", with: "/")
        let raw: String
        let encoded: Bool
        let reference = normalized.prefix { $0 != "?" && $0 != "#" }
        if !drive, !normalized.hasPrefix("/"), let colon = reference.firstIndex(of: ":"),
           normalized.lowercased().hasPrefix("file:") || reference[colon...].hasPrefix("://") {
            // Apple and Windows exporters sometimes mix spaces and escapes.
            // URLComponents can re-escape existing % sequences in such paths.
            var location = reference[reference.index(after: colon)...]
            if location.hasPrefix("//") {
                location = location.dropFirst(2).drop { $0 != "/" }
            }
            raw = String(location)
            encoded = true
        } else if drive || normalized.hasPrefix("/") || path.contains("\\") {
            // Absolute POSIX, Windows drive and UNC paths are literal.
            raw = normalized
            encoded = false
        } else {
            // Keep an ordinary filename like "Take #3?.mov" literal. A
            // relative URL can carry a query or fragment after the filename.
            raw = reference.contains("/") || !(String(reference) as NSString).pathExtension.isEmpty
                ? String(reference) : normalized
            encoded = true
        }
        guard let part = raw.split(separator: "/").last else { return nil }
        let leaf = String(part)
        let result = encoded ? (leaf.removingPercentEncoding ?? leaf) : leaf
        guard result != ".", result != "..", !result.unicodeScalars.contains("\0") else { return nil }
        if result.unicodeScalars.contains("/") || result.unicodeScalars.contains("\\") { return leaf }
        return result
    }
}

public struct ImportedProject: Sendable {
    public var format: ImportFormat
    /// Media items keep `fileName` "" until relinked. Titles are part of it but need no file and aren't in `media`.
    public var project: Project
    /// Every file to relink, in the order first used.
    public var media: [ImportedMedia]
    /// What couldn't be brought in, or was changed to fit, in plain words for the user.
    public var warnings: [String]
}

public enum ProjectImporter {
    /// Reads an interchange file into a new project. Nothing unsupported fails the import: it becomes a warning.
    /// `frameRate` is only used for an EDL, which doesn't say its rate (it is guessed otherwise, with a warning).
    public static func importProject(data: Data, fileName: String, frameRate: FrameRate? = nil) throws -> ImportedProject {
        guard let format = ImportFormat.detect(data: data, fileName: fileName) else { throw ImportError.unknownFormat }
        let fallbackName = ((fileName as NSString).lastPathComponent as NSString).deletingPathExtension
        let name = fallbackName.isEmpty ? "Imported" : fallbackName
        let builder: ImportBuilder
        switch format {
        case .fcpxml: builder = try FCPXMLImporter.read(XMLTree.parse(data), name: name)
        case .xmeml: builder = try XMEMLImporter.read(XMLTree.parse(data), name: name)
        case .edl: builder = try EDLImporter.read(data, name: name, frameRate: frameRate)
        }
        var result = builder.build()
        result.format = format
        return result
    }
}

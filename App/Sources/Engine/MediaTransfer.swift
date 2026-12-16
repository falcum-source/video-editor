import Foundation
import UIKit
import UniformTypeIdentifiers

/// Media handed over by another app: pasted (the clipboard) or dropped (iPad Split View, Slide Over). Picks the
/// best kind each item offers and copies it to a temporary file the importer can read. Paste and drop both use it
/// (EditorModel+Paste.swift).
enum MediaTransfer {
    /// What one item turned into.
    struct File {
        /// A temporary copy, in a folder of its own; `remove()` when it has been brought in.
        let url: URL
        /// The name to show, without extension ("Pasted GIF 1", or the file's own name).
        let name: String

        func remove() {
            let folder = url.deletingLastPathComponent()
            if folder.lastPathComponent.hasPrefix(MediaTransfer.folderPrefix) {
                try? FileManager.default.removeItem(at: folder)
            } else {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    enum Failure: LocalizedError, Equatable {
        /// The item has no picture, video, sound, or link to one. `types` are what it offered.
        case unsupported(types: [String])
        /// A link to something that isn't a picture, video or sound (a web page). `contentType`: what the server said.
        case notMedia(contentType: String?)
        /// More than `limit` bytes.
        case tooLarge(limit: Int64)
        /// The other app didn't hand over its file.
        case noFile

        var errorDescription: String? {
            switch self {
            case .unsupported: return "it isn't a picture, video or sound"
            case .notMedia: return "the link doesn't lead to a picture, video or sound"
            case .tooLarge(let limit): return "it is larger than \(ByteCountFormatter.string(fromByteCount: limit, countStyle: .file))"
            case .noFile: return "the other app didn't hand over the file"
            }
        }
    }

    /// The largest download from a pasted or dropped web link.
    static let maxDownloadBytes: Int64 = 1_000_000_000

    // MARK: Which kind

    /// How an item's content is read.
    enum Source: Equatable {
        /// Its own bytes, in this type (a GIF stays a GIF, a PNG keeps its alpha).
        case bytes(UTType)
        /// A file somewhere on the device (the Files app).
        case fileURL
        /// A link to download.
        case webURL
        /// A link to download only if it leads to a GIF, an animation or a video (by its extension): tried before
        /// a still picture, which would lose the motion.
        case motionLink
        /// A picture the system draws for us; loses animation. The last resort.
        case drawnImage
    }

    /// The kind of media a type is, for naming ("Pasted GIF 1").
    enum Kind: CaseIterable {
        case gif, animated, picture, video, sound

        var title: String {
            switch self {
            case .gif: return "GIF"
            case .animated: return "animation"
            case .picture: return "picture"
            case .video: return "video"
            case .sound: return "sound"
            }
        }
    }

    /// APNG has no system type; some apps declare one.
    private static let apng = UTType("public.apng")

    /// The types read as they are, best first. Moving pictures before stills (a GIF copied in Safari often also
    /// comes as a PNG of its first frame), lossless before lossy, exact movie types before the general ones.
    static let byteTypes: [UTType] = {
        var list: [UTType] = [.gif]
        if let apng { list.append(apng) }
        list += [.webP, .png, .heic, .heif, .jpeg]
        list += [.quickTimeMovie, .mpeg4Movie, .movie, .video, .audiovisualContent]
        list += [.mpeg4Audio, .mp3, .wav, .aiff, .audio]
        return list
    }()

    /// Every type identifier paste and drop take, for `UIPasteConfiguration(acceptableTypeIdentifiers:)`, a
    /// SwiftUI `PasteButton(supportedContentTypes:)` and `.onDrop(of:)`.
    static let acceptedTypes: [UTType] = byteTypes + [.fileURL, .url, .image]

    /// How to read one item: the best type it offers, then a file or web link, then a drawn picture. A still that
    /// also comes with a link to a GIF or video tries the link first, as the still would lose the motion.
    static func sources(for provider: NSItemProvider) -> [Source] {
        let offered = provider.registeredTypeIdentifiers.compactMap(UTType.init)
        var out: [Source] = []
        // The first of our list that the item has exactly, else the first it has something conforming to.
        let exact = byteTypes.first { want in offered.contains(want) }
        let conforming = byteTypes.first { want in offered.contains { $0.conforms(to: want) } }
        if let best = exact ?? conforming.flatMap({ want in offered.first { $0.conforms(to: want) } }) {
            out.append(.bytes(best))
        }
        let hasFile = offered.contains { $0.conforms(to: .fileURL) }
        let hasWeb = !hasFile && offered.contains { $0.conforms(to: .url) }
        if case .bytes(let type)? = out.first, kind(of: type) == .picture, hasWeb {
            out.insert(.motionLink, at: 0)
        }
        if hasFile { out.append(.fileURL) }
        if hasWeb, !out.contains(.webURL) { out.append(.webURL) }
        if provider.canLoadObject(ofClass: UIImage.self) { out.append(.drawnImage) }
        return out
    }

    static func kind(of type: UTType) -> Kind? {
        if type.conforms(to: .gif) { return .gif }
        if let apng, type.conforms(to: apng) { return .animated }
        if type.conforms(to: .webP) { return .animated }
        if type.conforms(to: .image) { return .picture }
        if type.conforms(to: .audiovisualContent) || type.conforms(to: .movie) || type.conforms(to: .video) {
            // Audio types conform to audiovisual content too.
            return type.conforms(to: .audio) ? .sound : .video
        }
        if type.conforms(to: .audio) { return .sound }
        return nil
    }

    /// A type the importer reads (by extension): a picture, video or sound.
    static func isMedia(_ type: UTType) -> Bool { kind(of: type) != nil }

    // MARK: Loading

    /// Only an explicit clipboard paste may retry the original PNG. Drops and
    /// paste controls supply their own providers and never read the clipboard.
    @MainActor
    struct PasteboardPNG {
        private let board: UIPasteboard
        private let change: Int

        init(_ board: UIPasteboard) {
            self.board = board
            change = board.changeCount
        }

        func read() -> Data? {
            guard board.changeCount == change, board.numberOfItems == 1 else { return nil }
            let type = UTType.png.identifier
            guard board.contains(pasteboardTypes: [type]) else { return nil }
            let data = board.data(forPasteboardType: type) ?? board.image?.pngData()
            guard board.changeCount == change, let data, !data.isEmpty else { return nil }
            return data
        }
    }

    /// Copies an item's media to a temporary file. `name` is the name to give it when the item has none of its
    /// own (its `suggestedName` or file name wins when there is one). `progress` gets 0…1 during downloads.
    static func load(_ provider: NSItemProvider, pngFallback: PasteboardPNG? = nil, name: (Kind) -> String,
                     progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> File {
        let sources = sources(for: provider)
        guard !sources.isEmpty else { throw Failure.unsupported(types: provider.registeredTypeIdentifiers) }
        var lastError: Error = Failure.unsupported(types: provider.registeredTypeIdentifiers)
        for source in sources {
            do {
                switch source {
                case .bytes(let type):
                    let file = try await copyBytes(provider, type: type, pngFallback: pngFallback)
                    return try finish(file, type: type, own: ownName(provider), name: name)
                case .fileURL:
                    let url = try await loadURL(provider)
                    guard url.isFileURL else { continue }
                    return try await copyFile(at: url, name: name)
                case .webURL:
                    let url = try await loadURL(provider)
                    guard !url.isFileURL else { continue }
                    return try await download(url, name: name, progress: progress)
                case .motionLink:
                    let url = try await loadURL(provider)
                    guard !url.isFileURL, let type = knownType(extension: url.pathExtension),
                          let found = kind(of: type), found != .picture, found != .sound else { continue }
                    return try await download(url, name: name, progress: progress)
                case .drawnImage:
                    return try await drawImage(provider, name: name)
                }
            } catch {
                // Never retry a changed file or an exhausted disk as a full in-memory download.
                if stopsImport(error) { throw error }
                if let failure = error as? Failure, case .tooLarge = failure { throw error }
                lastError = error
            }
        }
        throw lastError
    }

    private static func stopsImport(_ error: Error) -> Bool {
        error is CancellationError || error is MediaImportStorage.Changed ||
            (error as? CocoaError)?.code == .fileWriteOutOfSpace || (error as? POSIXError)?.code == .ENOSPC
    }

    static let folderPrefix = "Transfer-"

    private static func newFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent(folderPrefix + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// The item's own name, unless it is one apps give everything ("image", "Untitled").
    private static func ownName(_ provider: NSItemProvider) -> String? {
        guard var name = provider.suggestedName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty
        else { return nil }
        if knownType(extension: (name as NSString).pathExtension) != nil {
            name = (name as NSString).deletingPathExtension
        }
        let generic: Set<String> = ["image", "untitled", "video", "movie", "file", "media", "pasted", "photo", "unknown"]
        // Some apps name an item after its type ("public.png").
        let isTypeName = UTType(name).map { !$0.isDynamic } ?? false
        guard !name.isEmpty, !generic.contains(name.lowercased()), !isTypeName else { return nil }
        return name.replacingOccurrences(of: "/", with: "_")
    }

    /// The item's bytes in a type. Read as a file: the system writes data-only items to one too, and a large video
    /// isn't held in memory. The file is gone when the callback returns, so it is copied inside it. Falls back to
    /// the data for an item that only gives that.
    private static func copyBytes(_ provider: NSItemProvider, type: UTType, pngFallback: PasteboardPNG?) async throws -> URL {
        let folder = try newFolder()
        let target = folder.appendingPathComponent("item." + fileExtension(for: type))
        do {
            try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
                _ = provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, error in
                    guard let url else {
                        done.resume(throwing: error ?? Failure.noFile)
                        return
                    }
                    do {
                        try MediaImportStorage.copy(url, to: target)
                        done.resume()
                    } catch {
                        done.resume(throwing: error)
                    }
                }
            }
            return target
        } catch {
            do {
                if stopsImport(error) { throw error }
                let data = try await loadBytes(provider, type: type, pngFallback: pngFallback)
                try data.write(to: target, options: .atomic)
                return target
            } catch {
                try? FileManager.default.removeItem(at: folder)
                throw error
            }
        }
    }

    private static func loadBytes(_ provider: NSItemProvider, type: UTType, pngFallback: PasteboardPNG?) async throws -> Data {
        do {
            return try await withCheckedThrowingContinuation { done in
                _ = provider.loadDataRepresentation(forTypeIdentifier: type.identifier) { data, error in
                    if let data, !data.isEmpty { done.resume(returning: data) }
                    else { done.resume(throwing: error ?? Failure.noFile) }
                }
            }
        } catch {
            // UIPasteboard can advertise public.png but fail to vend both
            // provider representations. Preserve alpha via the original paste.
            guard type == .png, let data = await pngFallback?.read() else { throw error }
            return data
        }
    }

    /// Gives a copied file its final name, with an extension that says what it is (the importer goes by it).
    private static func finish(_ file: URL, type: UTType, own: String?, name: (Kind) -> String) throws -> File {
        guard let found = kind(of: type) else { throw Failure.unsupported(types: [type.identifier]) }
        let shown = own ?? name(found)
        let target = file.deletingLastPathComponent()
            .appendingPathComponent(safeFileName(shown) + "." + fileExtension(for: type))
        if target != file { try FileManager.default.moveItem(at: file, to: target) }
        return File(url: target, name: shown)
    }

    /// The type an extension stands for; nil for none or one the system doesn't know (it makes up a "dyn." type).
    static func knownType(extension ext: String) -> UTType? {
        guard !ext.isEmpty, let type = UTType(filenameExtension: ext), !type.isDynamic else { return nil }
        return type
    }

    private static func safeFileName(_ name: String) -> String {
        let cleaned = name.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
        return cleaned.isEmpty ? "Media" : String(cleaned.prefix(120))
    }

    /// An extension for a type; the general types have none of their own.
    static func fileExtension(for type: UTType) -> String {
        if let ext = type.preferredFilenameExtension { return ext }
        switch kind(of: type) {
        case .sound: return "m4a"
        case .video: return "mov"
        case .gif: return "gif"
        case .animated: return "png"
        default: return "jpg"
        }
    }

    private static func loadURL(_ provider: NSItemProvider) async throws -> URL {
        try await withCheckedThrowingContinuation { done in
            _ = provider.loadObject(ofClass: URL.self) { url, error in
                if let url { done.resume(returning: url) } else { done.resume(throwing: error ?? Failure.noFile) }
            }
        }
    }

    /// A file somewhere on the device (another app's, or the Files app's): copied while access is granted.
    private static func copyFile(at url: URL, name: (Kind) -> String) async throws -> File {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let type = knownType(extension: url.pathExtension), isMedia(type) else {
            throw Failure.unsupported(types: [url.pathExtension])
        }
        let folder = try newFolder()
        let target = folder.appendingPathComponent(url.lastPathComponent)
        do {
            try await MediaImportStorage.coordinatedCopy(url, to: target)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        return File(url: target, name: url.deletingPathExtension().lastPathComponent)
    }

    /// A picture the system draws from the item (a TIFF, a picture only another app knows how to read). Saved as
    /// PNG, so transparency stays. Animation is lost: only used when nothing better is offered.
    private static func drawImage(_ provider: NSItemProvider, name: (Kind) -> String) async throws -> File {
        let image: UIImage = try await withCheckedThrowingContinuation { done in
            _ = provider.loadObject(ofClass: UIImage.self) { object, error in
                if let image = object as? UIImage { done.resume(returning: image) } else {
                    done.resume(throwing: error ?? Failure.noFile)
                }
            }
        }
        guard let data = image.pngData() else { throw Failure.noFile }
        let shown = ownName(provider) ?? name(.picture)
        let folder = try newFolder()
        let target = folder.appendingPathComponent(safeFileName(shown) + ".png")
        do {
            try data.write(to: target)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        return File(url: target, name: shown)
    }

    // MARK: Downloading

    /// Downloads a link to a picture, video or sound. Refused before it is fetched when the server says it is
    /// something else or too large, and stopped when it grows past `maxDownloadBytes`.
    static func download(_ url: URL, name: (Kind) -> String, limit: Int64 = maxDownloadBytes,
                         progress: @escaping @Sendable (Double) -> Void = { _ in }) async throws -> File {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else {
            throw Failure.notMedia(contentType: nil)
        }
        let folder = try newFolder()
        let partial = folder.appendingPathComponent("download")
        do {
            let response = try await Download(url: url, to: partial, limit: limit, progress: progress).run()
            // The server's type, else the link's extension (servers often say only "application/octet-stream").
            var type = response.mimeType.flatMap { UTType(mimeType: $0) }
            if type.map(isMedia) != true { type = knownType(extension: url.pathExtension) }
            if type.map(isMedia) != true, let suggested = response.suggestedFilename {
                type = knownType(extension: (suggested as NSString).pathExtension)
            }
            guard let type, isMedia(type) else { throw Failure.notMedia(contentType: response.mimeType) }
            let fromLink = url.deletingPathExtension().lastPathComponent
            let own = fromLink.isEmpty || fromLink == "/" || knownType(extension: url.pathExtension) == nil
                ? nil : fromLink.removingPercentEncoding ?? fromLink
            return try finish(partial, type: type, own: own, name: name)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    /// One download to a file, with a size limit and its type checked as soon as the server answers.
    private final class Download: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        let url: URL
        let target: URL
        let limit: Int64
        let progress: @Sendable (Double) -> Void
        private var handle: FileHandle?
        private var received: Int64 = 0
        private var expected: Int64 = -1
        private var response: URLResponse?
        private var failure: Error?
        private var done: CheckedContinuation<URLResponse, Error>?

        init(url: URL, to target: URL, limit: Int64, progress: @escaping @Sendable (Double) -> Void) {
            self.url = url; self.target = target; self.limit = limit; self.progress = progress
        }

        func run() async throws -> URLResponse {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 30
            // The delegate's calls come one after another on this queue.
            let queue = OperationQueue()
            queue.maxConcurrentOperationCount = 1
            let session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
            defer { session.finishTasksAndInvalidate() }
            return try await withCheckedThrowingContinuation { continuation in
                queue.addOperation {
                    self.done = continuation
                    session.dataTask(with: self.url).resume()
                }
            }
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                failure = URLError(.badServerResponse)
                return completionHandler(.cancel)
            }
            if response.expectedContentLength > limit {
                failure = Failure.tooLarge(limit: limit)
                return completionHandler(.cancel)
            }
            // A web page (text/html…) is refused at once; an unknown type is judged by the extension at the end.
            if let mime = response.mimeType, let type = UTType(mimeType: mime), !MediaTransfer.isMedia(type),
               type.conforms(to: .text) || type.conforms(to: .html) {
                failure = Failure.notMedia(contentType: mime)
                return completionHandler(.cancel)
            }
            do {
                FileManager.default.createFile(atPath: target.path, contents: nil)
                handle = try FileHandle(forWritingTo: target)
            } catch {
                failure = error
                return completionHandler(.cancel)
            }
            self.response = response
            expected = response.expectedContentLength
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            received += Int64(data.count)
            if received > limit {
                failure = Failure.tooLarge(limit: limit)
                dataTask.cancel()
                return
            }
            do { try handle?.write(contentsOf: data) } catch {
                failure = error
                dataTask.cancel()
                return
            }
            if expected > 0 { progress(Double(received) / Double(expected)) }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            try? handle?.close()
            handle = nil
            let continuation = done
            done = nil
            if let failure = failure ?? error {
                continuation?.resume(throwing: failure)
            } else if let response {
                continuation?.resume(returning: response)
            } else {
                continuation?.resume(throwing: URLError(.badServerResponse))
            }
        }
    }
}

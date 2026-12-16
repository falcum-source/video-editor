import AVFoundation
import Foundation
import Photos
import UniformTypeIdentifiers
import os

/// Copies a photo library item to a temporary file the importer can read, downloading it from iCloud if needed.
enum GalleryFetch {
    enum Failure: LocalizedError {
        case notFound, noFile, notAVideoFile

        var errorDescription: String? {
            switch self {
            case .notFound: return "check Photos access or choose the item again."
            case .noFile: return PhotoImportIssue.unavailable
            case .notAVideoFile: return "this kind of video can't be copied"
            }
        }
    }

    /// A temporary copy, in a folder of its own so it keeps its library name ("IMG_0042.MOV").
    struct File {
        let url: URL
        /// The name to show: the original file name without its extension.
        let name: String

        func remove() { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    }

    /// Resolve one ID on the file worker, just before its transfer. Looking
    /// up an entire selection in advance freezes the gallery and holds on
    /// to items that may disappear during a previous iCloud download.
    static func file(for id: String, progress: @escaping @Sendable (Double) -> Void) async throws -> File {
        try await authorizedFile(for: id, access: {
            GalleryAccess(PHPhotoLibrary.authorizationStatus(for: .readWrite))
        }, lookup: { id in
            PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject
        }) { asset in
            switch asset.mediaType {
            case .video: return try await video(asset, progress: progress)
            case .image: return try await picture(asset, progress: progress)
            default: throw Failure.noFile
            }
        }
    }

    /// The system PhotosPicker supplies its own file grants. This additional
    /// check applies only to the gallery and never requests broader access.
    static func authorizedFile<Asset>(for id: String, access: () -> GalleryAccess,
                                      lookup: (String) -> Asset?, download: (Asset) async throws -> File) async throws -> File {
        try Task.checkCancellation()
        guard access().canRead, let asset = lookup(id) else { throw Failure.notFound }
        let copy = try await download(asset)
        do {
            try Task.checkCancellation()
            let current = access()
            guard current == .full || (current == .limited && lookup(id) != nil) else { throw Failure.notFound }
            return copy
        } catch {
            copy.remove()
            throw error
        }
    }

    private static func newFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("Gallery-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// A file name whose extension says what is in it (the importer tells pictures from videos by it). An edited
    /// version can differ from the original (a HEIC photo edited comes back as JPEG), so a known type wins.
    private static func fileName(_ original: String?, type: String?, fallback: String) -> String {
        var name = original.flatMap { $0.isEmpty ? nil : $0 } ?? "Media"
        // A name with a slash in it would point into another folder.
        name = name.replacingOccurrences(of: "/", with: "_")
        let current = (name as NSString).pathExtension
        if let type, let known = UTType(type), let ext = known.preferredFilenameExtension {
            if UTType(filenameExtension: current) != known {
                name = (current.isEmpty ? name : (name as NSString).deletingPathExtension) + "." + ext
            }
        } else if current.isEmpty {
            name += "." + fallback
        }
        return name
    }

    private static func shownName(_ fileName: String) -> String {
        (fileName as NSString).deletingPathExtension
    }

    // MARK: Videos

    private static func video(_ asset: PHAsset, progress: @escaping @Sendable (Double) -> Void) async throws -> File {
        let resources = PHAssetResource.assetResources(for: asset)
        // Slow motion: the original has every frame at full rate (the edited version is a slowed-down render).
        // Anything else: the edited version if it was edited in Photos (trimmed, filtered), else the original.
        let isSlowMotion = asset.mediaSubtypes.contains(.videoHighFrameRate)
        let original = resources.first { $0.type == .video }
        let edited = resources.first { $0.type == .fullSizeVideo }
        let chosen = isSlowMotion ? (original ?? edited) : (edited ?? original)
        // The name is always the original's: an edited version is called "FullSizeRender.mov".
        let name = original?.originalFilename ?? chosen?.originalFilename
        if let chosen {
            let folder = try newFolder()
            let file = folder.appendingPathComponent(fileName(name, type: chosen.uniformTypeIdentifier, fallback: "mov"))
            do {
                try await write(chosen, to: file, progress: progress)
                return File(url: file, name: shownName(file.lastPathComponent))
            } catch {
                try? FileManager.default.removeItem(at: folder)
                try Task.checkCancellation()
                if let failure = error as? PhotoMovieWriter.WriteFailure { throw failure.underlying }
                if PhotoImportIssue.cancelled(error) || PhotoImportIssue.needsDownload(error)
                    || (error as? CocoaError)?.code == .fileWriteOutOfSpace { throw error }
                importLog.error("Video resource copy failed, trying the AVAsset: \(String(describing: error), privacy: .private)")
            }
        }
        return try await videoThroughAVAsset(asset, name: name, slowMotion: isSlowMotion, progress: progress)
    }

    private static func write(_ resource: PHAssetResource, to file: URL,
                              progress: @escaping @Sendable (Double) -> Void) async throws {
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        options.progressHandler = { progress($0) }
        let writer = try PhotoMovieWriter(url: file)
        defer { try? writer.close() }
        try await PhotoRequest<Void>.runStream { reply, abort in
            let manager = PHAssetResourceManager.default()
            let id = manager.requestData(for: resource, options: options, dataReceivedHandler: { data in
                do { try writer.append(data) }
                catch { abort(error) }
            }, completionHandler: { error in
                if let error { reply(.failure(error)) } else { reply(.success(())) }
            })
            return { manager.cancelDataRequest(id) }
        }
        try writer.close()
    }

    private static func missing(_ info: [AnyHashable: Any]?) -> Error {
        if info?[PHImageCancelledKey] as? Bool == true { return CancellationError() }
        if info?[PHImageResultIsInCloudKey] as? Bool == true { return Failure.noFile }
        return info?[PHImageErrorKey] as? Error ?? Failure.noFile
    }

    /// The fallback: asks Photos for the video to play and copies its file.
    private static func videoThroughAVAsset(_ asset: PHAsset, name: String?, slowMotion: Bool,
                                            progress: @escaping @Sendable (Double) -> Void) async throws -> File {
        let options = PHVideoRequestOptions()
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .highQualityFormat
        // The current version of a slow-motion video is a composition, which has no file to copy.
        options.version = slowMotion ? .original : .current
        options.progressHandler = { value, _, _, _ in progress(value) }
        let source = try await PhotoRequest<URL>.run { reply in
            let manager = PHImageManager.default()
            let id = manager.requestAVAsset(forVideo: asset, options: options) { avAsset, _, info in
                if let url = (avAsset as? AVURLAsset)?.url { reply(.success(url)) }
                else if avAsset != nil { reply(.failure(Failure.notAVideoFile)) }
                else { reply(.failure(missing(info))) }
            }
            return { manager.cancelImageRequest(id) }
        }
        try Task.checkCancellation()
        let folder = try newFolder()
        let file = folder.appendingPathComponent(fileName(name ?? source.lastPathComponent, type: nil,
                                                          fallback: source.pathExtension.isEmpty ? "mov" : source.pathExtension))
        do {
            try MediaImportStorage.copy(source, to: file)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        return File(url: file, name: shownName(file.lastPathComponent))
    }

    // MARK: Pictures

    private static func picture(_ asset: PHAsset, progress: @escaping @Sendable (Double) -> Void) async throws -> File {
        let options = PHImageRequestOptions()
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .highQualityFormat
        options.version = .current
        options.progressHandler = { value, _, _, _ in progress(value) }
        // The file's own bytes (HEIC or JPEG, with its orientation inside): nothing is re-encoded.
        let (data, type) = try await PhotoRequest<(Data, String?)>.run { reply in
            let manager = PHImageManager.default()
            let id = manager.requestImageDataAndOrientation(for: asset, options: options) { data, uti, _, info in
                if let data { reply(.success((data, uti))) }
                else { reply(.failure(missing(info))) }
            }
            return { manager.cancelImageRequest(id) }
        }
        try Task.checkCancellation()
        let resources = PHAssetResource.assetResources(for: asset)
        let original = resources.first { $0.type == .photo } ?? resources.first
        let name = fileName(original?.originalFilename, type: type, fallback: "jpg")
        let folder = try newFolder()
        let file = folder.appendingPathComponent(name)
        do {
            try data.write(to: file)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
        return File(url: file, name: shownName(name))
    }
}

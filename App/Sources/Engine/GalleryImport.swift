import AVFoundation
import Foundation
import Photos
import UniformTypeIdentifiers
import os

/// Copies a photo library item to a temporary file the importer can read, downloading it from iCloud if needed.
enum GalleryFetch {
    enum Failure: LocalizedError {
        case notFound, noFile, notAVideoFile, cancelled

        var errorDescription: String? {
            switch self {
            case .notFound: return "it is no longer in the photo library"
            case .noFile: return "the photo library didn't give its file"
            case .notAVideoFile: return "this kind of video can't be copied"
            case .cancelled: return "it was cancelled"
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

    /// `progress` gets 0…1 (from any thread) while the file is downloaded or copied.
    static func file(for asset: PHAsset, progress: @escaping @Sendable (Double) -> Void) async throws -> File {
        switch asset.mediaType {
        case .video: return try await video(asset, progress: progress)
        case .image: return try await picture(asset, progress: progress)
        default: throw Failure.noFile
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
                importLog.error("Video resource copy failed, trying the AVAsset: \(String(describing: error), privacy: .public)")
            }
        }
        return try await videoThroughAVAsset(asset, name: name, slowMotion: isSlowMotion, progress: progress)
    }

    private static func write(_ resource: PHAssetResource, to file: URL,
                              progress: @escaping @Sendable (Double) -> Void) async throws {
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        options.progressHandler = { progress($0) }
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
            PHAssetResourceManager.default().writeData(for: resource, toFile: file, options: options) { error in
                if let error { done.resume(throwing: error) } else { done.resume() }
            }
        }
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
        let source: URL = try await withCheckedThrowingContinuation { done in
            PHImageManager.default().requestAVAsset(forVideo: asset, options: options) { avAsset, _, info in
                if let url = (avAsset as? AVURLAsset)?.url {
                    done.resume(returning: url)
                } else if let error = info?[PHImageErrorKey] as? Error {
                    done.resume(throwing: error)
                } else if (info?[PHImageCancelledKey] as? Bool) == true {
                    done.resume(throwing: Failure.cancelled)
                } else {
                    done.resume(throwing: avAsset == nil ? Failure.noFile : Failure.notAVideoFile)
                }
            }
        }
        let folder = try newFolder()
        let file = folder.appendingPathComponent(fileName(name ?? source.lastPathComponent, type: nil,
                                                          fallback: source.pathExtension.isEmpty ? "mov" : source.pathExtension))
        do {
            try FileManager.default.copyItem(at: source, to: file)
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
        let (data, type): (Data, String?) = try await withCheckedThrowingContinuation { done in
            PHImageManager.default().requestImageDataAndOrientation(for: asset, options: options) { data, uti, _, info in
                if let data {
                    done.resume(returning: (data, uti))
                } else if let error = info?[PHImageErrorKey] as? Error {
                    done.resume(throwing: error)
                } else if (info?[PHImageCancelledKey] as? Bool) == true {
                    done.resume(throwing: Failure.cancelled)
                } else {
                    done.resume(throwing: Failure.noFile)
                }
            }
        }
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

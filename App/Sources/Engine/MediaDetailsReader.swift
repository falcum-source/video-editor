import AVFoundation
import EditorCore
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Reads what the Project panel shows of a media file and the project doesn't keep yet: when it came into the
/// project, when it was taken, its codecs, and (for items from before they were read) its picture size and frame
/// rate.
enum MediaDetailsReader {
    struct Result {
        var details: MediaDetails
        /// Only when the item had none.
        var width: Int?
        var height: Int?
        var frameRate: FrameRate?
        /// Only for videos brought in before HDR was read (`MediaItem.color` nil).
        var color: MediaColorInfo?
    }

    static func read(_ item: MediaItem, at url: URL) async -> Result? {
        guard item.hasFile, !item.fileName.isEmpty, FileManager.default.fileExists(atPath: url.path) else { return nil }
        // The project's copy was made when the file came in.
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        var details = MediaDetails(added: attributes?[.creationDate] as? Date)
        var result = Result(details: details)
        if item.kind == .image {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return result }
            if let type = CGImageSourceGetType(source) as String?, let ext = UTType(type)?.preferredFilenameExtension {
                details.videoCodec = ext.uppercased()
            }
            let index = StillImage.index(source, animated: item.animation?.isAnimated == true)
            let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
            let exif = props?[kCGImagePropertyExifDictionary] as? [CFString: Any]
            let tiff = props?[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
            let taken = (exif?[kCGImagePropertyExifDateTimeOriginal] as? String) ?? (tiff?[kCGImagePropertyTIFFDateTime] as? String)
            details.created = taken.flatMap(exifDate)
            result.details = details
            return result
        }
        let asset = AVURLAsset(url: url)
        if let meta = try? await asset.load(.creationDate) {
            if let date = try? await meta.load(.dateValue) {
                details.created = date
            } else if let text = try? await meta.load(.stringValue) {
                details.created = ISO8601DateFormatter().date(from: text)
            }
        }
        let video = try? await asset.loadTracks(withMediaType: .video).first
        let audio = try? await asset.loadTracks(withMediaType: .audio).first
        if let video, let formats = try? await video.load(.formatDescriptions), let first = formats.first {
            details.videoCodec = MediaCodecName.name(code: CMFormatDescriptionGetMediaSubType(first))
        }
        if let audio, let formats = try? await audio.load(.formatDescriptions), let first = formats.first {
            details.audioCodec = MediaCodecName.name(code: CMFormatDescriptionGetMediaSubType(first))
        }
        result.details = details
        if item.kind == .video, let video, item.width == 0 || item.height == 0 || item.frameRate == nil,
           let (size, transform, rate) = try? await video.load(.naturalSize, .preferredTransform, .nominalFrameRate) {
            if item.width == 0 || item.height == 0,
               let upright = ImportGeometry.upright(width: size.width, height: size.height, a: transform.a,
                                                    b: transform.b, c: transform.c, d: transform.d) {
                result.width = upright.width
                result.height = upright.height
            }
            if item.frameRate == nil, rate.isFinite, rate > 0, Double(rate) < Double(Int64.max) / 1000 {
                result.frameRate = MediaLibrary.frameRate(rate)
            }
        }
        // HDR or not, for videos from before it was read (HDR.swift). A track whose format can't be read counts as
        // SDR, as nil did, so it isn't read again at every open.
        if item.kind == .video, item.color == nil, let video {
            result.color = await MediaLibrary.colorInfo(of: video) ?? .sdr
        }
        return result
    }

    /// EXIF dates: "2026:12:15 18:30:05", in the camera's own clock (read as this device's time zone).
    static func exifDate(_ text: String) -> Date? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return f.date(from: text)
    }
}

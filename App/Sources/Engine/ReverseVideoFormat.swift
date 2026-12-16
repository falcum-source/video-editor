import AVFoundation
import EditorCore
import VideoToolbox

/// A reverse copy is also used for final export. Preserve HLG/PQ as
/// Main10, never as an 8-bit substitute with an HDR label.
struct ReverseVideoFormat: Sendable {
    let color: MediaColorInfo

    var pixelFormat: OSType {
        color.isHDR ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    }

    func settings(width: Int, height: Int, fps: Double, format: CMFormatDescription?,
                  hevc: Bool) -> [String: Any]? {
        guard !color.isHDR || hevc else { return nil }
        var compression: [String: Any] = [
            AVVideoAverageBitRateKey: Double(width * height) * fps * 0.3,
            AVVideoMaxKeyFrameIntervalKey: max(1, Int(fps.rounded())),
            AVVideoAllowFrameReorderingKey: false,
            AVVideoExpectedSourceFrameRateKey: fps,
        ]
        if color.isHDR { compression[AVVideoProfileLevelKey] = kVTProfileLevel_HEVC_Main10_AutoLevel as String }
        var settings: [String: Any] = [
            AVVideoCodecKey: hevc ? AVVideoCodecType.hevc : AVVideoCodecType.h264,
            AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: compression,
        ]
        if color.isHDR {
            guard let properties = ProxyMaker.hdrColorProperties(format: format, transfer: color.transfer) else { return nil }
            settings[AVVideoColorPropertiesKey] = properties
        }
        return settings
    }

    /// Some HEVC descriptions omit bit depth. A contradictory tag or a
    /// different transfer must never turn into a warm cache hit.
    func accepts(_ output: MediaColorInfo) -> Bool {
        guard output.transfer == color.transfer else { return false }
        return !color.isHDR || (output.primaries == color.primaries && (output.bitDepth ?? 10) >= 10)
    }

    func valid(_ file: URL) async -> Bool {
        let asset = AVURLAsset(url: file)
        guard let tracks = try? await asset.loadTracks(withMediaType: .video), let video = tracks.first,
              let output = await MediaLibrary.colorInfo(of: video) else { return false }
        return accepts(output)
    }
}

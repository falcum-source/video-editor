import AVFoundation
import CoreImage
import EditorCore
import VideoToolbox

/// Cancels a running job from another thread.
final class JobFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool { lock.withLock { cancelled } }
    func cancel() { lock.withLock { cancelled = true } }
}

/// A value the job's own thread changes from inside AVFoundation's callbacks (only one thread at a time touches it).
final class JobState<Value>: @unchecked Sendable {
    var value: Value
    init(_ value: Value) { self.value = value }
}

enum ProxyFailure: LocalizedError {
    case noVideo, cantRead, cantWrite, cancelled

    var errorDescription: String? {
        switch self {
        case .noVideo: return "the file has no picture"
        case .cantRead: return "the file can't be read"
        case .cantWrite: return "the copy couldn't be written"
        case .cancelled: return "it was cancelled"
        }
    }
}

/// Makes proxies: a smaller H.264 copy of a video's picture with every frame at the same time as in the original
/// (so the same frame rate, variable or not, and the same start), short key-frame spacing for quick scrubbing, and
/// no frame reordering. The proxy holds no sound: the preview plays the original's sound with it (`MediaManager`),
/// so the sound is the very same.
///
/// HDR files (HLG or PQ) get an HDR proxy: 10-bit HEVC (Main10) tagged with the file's own transfer function,
/// primaries and matrix, holding the same HLG / PQ values scaled down (no colour conversion), so the compositor
/// treats the proxy exactly as the original in every pipeline (HDR projects, tone mapping, or the system's own
/// HDR-to-SDR). Where HEVC can't be written the HDR proxy fails and the preview plays the original.
enum ProxyMaker {
    /// What decides whether a video needs a proxy (`ProxyPolicy`).
    static func traits(of track: AVAssetTrack) async -> VideoTraits? {
        guard let (size, rate, dataRate, formats) = try? await track.load(.naturalSize, .nominalFrameRate,
                                                                            .estimatedDataRate, .formatDescriptions)
        else { return nil }
        var codec = VideoCodecFamily.other
        var bits = 8
        if let format = formats.first {
            switch CMFormatDescriptionGetMediaSubType(format) {
            case kCMVideoCodecType_H264: codec = .h264
            case kCMVideoCodecType_HEVC, kCMVideoCodecType_HEVCWithAlpha: codec = .hevc
            case kCMVideoCodecType_AppleProRes422, kCMVideoCodecType_AppleProRes422HQ, kCMVideoCodecType_AppleProRes422LT,
                 kCMVideoCodecType_AppleProRes422Proxy, kCMVideoCodecType_AppleProRes4444, kCMVideoCodecType_AppleProRes4444XQ,
                 kCMVideoCodecType_AppleProResRAW, kCMVideoCodecType_AppleProResRAWHQ:
                codec = .prores
            default: break
            }
            // Bits per component, where the file says (HEVC Main 10, ProRes). Else 8.
            if let depth = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_BitsPerComponent) as? Int {
                bits = depth
            } else if let transfer = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String,
                      transfer == (kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String)
                        || transfer == (kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String) {
                // HDR is 10-bit even where the depth isn't written down.
                bits = 10
            }
        }
        let transfer = await MediaLibrary.colorInfo(of: track)?.transfer
        if transfer.map({ $0 != .sdr }) == true { bits = max(bits, 10) }
        return VideoTraits(width: Int(abs(size.width).rounded()), height: Int(abs(size.height).rounded()),
                           framesPerSecond: Double(rate), codec: codec, bitsPerComponent: bits,
                           bitsPerSecond: Double(dataRate), transfer: transfer)
    }

    /// The colour tags an HDR proxy is written with: the file's own primaries and matrix (BT.2020 where it says
    /// none), and its transfer function (HLG or PQ). nil for SDR.
    static func hdrColorProperties(format: CMFormatDescription?, transfer: TransferFunction?) -> [String: Any]? {
        guard let transfer, transfer != .sdr else { return nil }
        let ext = format.flatMap { CMFormatDescriptionGetExtensions($0) as? [String: Any] } ?? [:]
        let primaries = ext[kCMFormatDescriptionExtension_ColorPrimaries as String] as? String ?? AVVideoColorPrimaries_ITU_R_2020
        let matrix = ext[kCMFormatDescriptionExtension_YCbCrMatrix as String] as? String
            ?? (primaries == AVVideoColorPrimaries_ITU_R_2020 ? AVVideoYCbCrMatrix_ITU_R_2020 : AVVideoYCbCrMatrix_ITU_R_709_2)
        return [
            AVVideoColorPrimariesKey: primaries,
            AVVideoTransferFunctionKey: transfer == .pq ? AVVideoTransferFunction_SMPTE_ST_2084_PQ : AVVideoTransferFunction_ITU_R_2100_HLG,
            AVVideoYCbCrMatrixKey: matrix,
        ]
    }

    /// Writes the proxy of `track` (of `asset`; `transform` and `range` are the track's own, loaded by the caller)
    /// to `url` (a .mov; replaced if there). `hdrColor` (`hdrColorProperties`): an HDR proxy with these tags; nil
    /// for an 8-bit Rec. 709 one. `progress` 0…1 is called on the job's own thread. Blocks until done: call it off
    /// the main thread.
    static func make(asset: AVAsset, track: AVAssetTrack, transform: CGAffineTransform, range: CMTimeRange,
                     traits: VideoTraits, longSide: Int, hdrColor: [String: Any]? = nil, to url: URL,
                     flag: JobFlag, progress: @escaping (Double) -> Void) throws {
        let hdr = hdrColor != nil
        // HDR needs HEVC Main10; no HDR proxy where it can't be written (the original plays).
        if hdr, !RenderUnitJob.canWriteHEVC { throw ProxyFailure.cantWrite }
        let (width, height) = ProxyPolicy.proxySize(width: traits.width, height: traits.height, longSide: longSide)
        guard width > 0, height > 0 else { throw ProxyFailure.noVideo }
        guard range.isValid, range.duration.isNumeric, range.duration > .zero else { throw ProxyFailure.cantRead }

        try? FileManager.default.removeItem(at: url)
        let reader: AVAssetReader
        do { reader = try AVAssetReader(asset: asset) } catch { throw ProxyFailure.cantRead }
        // 10-bit files are decoded as 10-bit, so Core Image brings them down to Rec. 709 itself (or, for an HDR
        // proxy, keeps every bit).
        let format = traits.bitsPerComponent > 8 || hdr ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: format])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw ProxyFailure.cantRead }
        reader.add(output)

        let writer: AVAssetWriter
        do { writer = try AVAssetWriter(outputURL: url, fileType: .mov) } catch { throw ProxyFailure.cantWrite }
        let fps = traits.framesPerSecond
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: hdr ? AVVideoCodecType.hevc : AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: hdrColor ?? rec709,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: ProxyPolicy.proxyBitsPerSecond(width: width, height: height, framesPerSecond: fps),
                AVVideoMaxKeyFrameIntervalKey: ProxyPolicy.keyFrameInterval(framesPerSecond: fps),
                AVVideoAllowFrameReorderingKey: false,
                AVVideoProfileLevelKey: hdr ? kVTProfileLevel_HEVC_Main10_AutoLevel as String : AVVideoProfileLevelH264HighAutoLevel,
                AVVideoExpectedSourceFrameRateKey: fps > 0 ? fps : 30,
            ] as [String: Any],
        ])
        input.expectsMediaDataInRealTime = false
        // Stored upright the same way as the original, so the compositor turns both alike.
        input.transform = transform
        // An HDR proxy is drawn into 16-bit floating point (as the compositor's HDR frames are) and the encoder
        // turns it into 10-bit 4:2:0.
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: hdr ? HDRRenderer.renderFormat : kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ])
        guard writer.canAdd(input) else { throw ProxyFailure.cantWrite }
        writer.add(input)

        guard reader.startReading() else { throw ProxyFailure.cantRead }
        guard writer.startWriting() else { throw ProxyFailure.cantWrite }
        // Starting at zero (or earlier) keeps every frame at its own time, an empty start included.
        writer.startSession(atSourceTime: min(.zero, range.start))

        // HDR: no colour management at all (the HLG / PQ values are only scaled); SDR: brought to Rec. 709.
        let context = hdr ? CIContext(options: [.cacheIntermediates: false, .workingColorSpace: NSNull()])
            : CIContext(options: [.cacheIntermediates: false])
        let space: CGColorSpace? = hdr ? nil : CGColorSpace(name: CGColorSpace.itur_709) ?? CGColorSpaceCreateDeviceRGB()
        let total = range.duration.seconds
        let failure = JobState<Error?>(nil)
        let done = DispatchSemaphore(value: 0)
        let queue = DispatchQueue(label: "editor.proxy.write", qos: .utility)
        input.requestMediaDataWhenReady(on: queue) {
            while input.isReadyForMoreMediaData {
                if flag.isCancelled { failure.value = ProxyFailure.cancelled }
                guard failure.value == nil, let sample = output.copyNextSampleBuffer() else {
                    input.markAsFinished()
                    done.signal()
                    return
                }
                guard let frame = CMSampleBufferGetImageBuffer(sample) else { continue }
                let time = CMSampleBufferGetPresentationTimeStamp(sample)
                guard let pool = adaptor.pixelBufferPool else { failure.value = ProxyFailure.cantWrite; continue }
                var made: CVPixelBuffer?
                CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made)
                guard let target = made else { failure.value = ProxyFailure.cantWrite; continue }
                let image = hdr ? CIImage(cvPixelBuffer: frame, options: [.colorSpace: NSNull()]) : CIImage(cvPixelBuffer: frame)
                let sx = CGFloat(width) / max(1, image.extent.width), sy = CGFloat(height) / max(1, image.extent.height)
                let scaled = image.transformed(by: CGAffineTransform(scaleX: sx, y: sy), highQualityDownsample: true)
                if let hdrColor { tag(target, hdrColor) }
                context.render(scaled, to: target, bounds: CGRect(x: 0, y: 0, width: width, height: height), colorSpace: space)
                if !adaptor.append(target, withPresentationTime: time) { failure.value = writer.error ?? ProxyFailure.cantWrite }
                if total > 0 { progress(min(1, max(0, (time - range.start).seconds / total))) }
            }
        }
        done.wait()
        if let failed = failure.value {
            reader.cancelReading()
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: url)
            throw failed
        }
        guard reader.status == .completed else {
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: url)
            throw ProxyFailure.cantRead
        }
        // Ends where the original's picture ends, so the last frame lasts as long as it did there.
        writer.endSession(atSourceTime: range.end)
        let finished = DispatchSemaphore(value: 0)
        writer.finishWriting { finished.signal() }
        finished.wait()
        guard writer.status == .completed else {
            try? FileManager.default.removeItem(at: url)
            throw writer.error ?? ProxyFailure.cantWrite
        }
        progress(1)
    }

    /// Says on an HDR proxy's drawn frame what its values are, for the encoder's conversion to 4:2:0.
    private static func tag(_ buffer: CVPixelBuffer, _ color: [String: Any]) {
        if let v = color[AVVideoColorPrimariesKey] as? String {
            CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, v as CFString, .shouldPropagate)
        }
        if let v = color[AVVideoTransferFunctionKey] as? String {
            CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, v as CFString, .shouldPropagate)
        }
        if let v = color[AVVideoYCbCrMatrixKey] as? String {
            CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, v as CFString, .shouldPropagate)
        }
    }

    static let rec709: [String: Any] = [
        AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
        AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
        AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
    ]
}

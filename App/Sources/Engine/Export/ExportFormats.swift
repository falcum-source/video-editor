import AVFoundation
import EditorCore
import VideoToolbox

/// Which codecs this device can write, and how much room there is for the file.
enum ExportCapabilities {
    /// Asked once: the encoders a device has don't change.
    private static let encoders: Set<CMVideoCodecType> = {
        var list: CFArray?
        guard VTCopyVideoEncoderList(nil, &list) == noErr, let entries = list as? [[String: Any]] else { return [] }
        var types = Set<CMVideoCodecType>()
        for entry in entries {
            if let type = entry[kVTVideoEncoderList_CodecType as String] as? NSNumber { types.insert(type.uint32Value) }
        }
        return types
    }()

    /// True when this device has an encoder for the codec. ProRes needs a ProRes encoder (A15 Pro and later
    /// iPhones, M-series iPads); HEVC with transparency isn't offered while the compositor draws opaque frames.
    static func supports(_ codec: ExportCodec) -> Bool {
        switch codec {
        case .h264: return true
        case .hevc: return encoders.contains(kCMVideoCodecType_HEVC) || encoders.isEmpty
        case .hevcAlpha: return false
        case .proRes422: return encoders.contains(kCMVideoCodecType_AppleProRes422)
        case .proRes422HQ: return encoders.contains(kCMVideoCodecType_AppleProRes422HQ)
        }
    }

    static var codecs: [ExportCodec] { ExportCodec.allCases.filter(supports) }

    /// Bytes free for a file the user asked for (the system may clear caches to make that room).
    static func freeSpace(at folder: URL) -> Int64? {
        let values = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey,
                                                          .volumeAvailableCapacityKey])
        if let important = values?.volumeAvailableCapacityForImportantUsage, important > 0 { return important }
        return values?.volumeAvailableCapacity.map(Int64.init)
    }

    /// Room asked for on top of the estimate: estimates can be low, and the phone needs some space left.
    static func spaceNeeded(estimate: Int64) -> Int64 {
        estimate + estimate / 5 + 200_000_000
    }
}

extension ExportCodec {
    var avCodec: AVVideoCodecType {
        switch self {
        case .h264: return .h264
        case .hevc: return .hevc
        case .hevcAlpha: return .hevcWithAlpha
        case .proRes422: return .proRes422
        case .proRes422HQ: return .proRes422HQ
        }
    }
}

extension ExportFileType {
    var avFileType: AVFileType { self == .mp4 ? .mp4 : .mov }
}

enum ExportFormats {
    /// An SDR picture: Rec. 709.
    static let rec709: [String: Any] = [
        AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
        AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
        AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
    ]

    /// The file's colour tags: Rec. 709, or BT.2020 with HLG or PQ for HDR.
    static func colorProperties(_ range: ProjectDynamicRange) -> [String: Any] {
        switch range {
        case .sdr: return rec709
        case .hlg, .pq:
            let tags = HDRRenderer.compositionColor(.hdr(range.transfer))
            return [
                AVVideoColorPrimariesKey: tags.primaries,
                AVVideoTransferFunctionKey: tags.transfer,
                AVVideoYCbCrMatrixKey: tags.matrix,
            ]
        }
    }

    /// What the reader hands the encoder: BGRA for SDR, as before; 10-bit 4:2:0 for HDR (4:2:2 for ProRes, which
    /// is 4:2:2), converted from the compositor's 16-bit frames by AVFoundation with their BT.2020 tags.
    static func readerPixelFormat(_ export: ResolvedExport) -> OSType {
        guard export.dynamicRange.isHDR else { return kCVPixelFormatType_32BGRA }
        return export.codec.isProRes ? kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange
            : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
    }

    static func videoSettings(_ export: ResolvedExport) -> [String: Any] {
        var settings: [String: Any] = [
            AVVideoCodecKey: export.codec.avCodec,
            AVVideoWidthKey: export.width,
            AVVideoHeightKey: export.height,
            AVVideoColorPropertiesKey: colorProperties(export.dynamicRange),
        ]
        // ProRes takes no compression properties (its data rate is fixed, every frame is a key frame).
        guard export.codec.hasBitrate else { return settings }
        var compression: [String: Any] = [
            AVVideoAverageBitRateKey: export.videoBitsPerSecond,
            AVVideoExpectedSourceFrameRateKey: export.frameRate.framesPerSecond,
            AVVideoAllowFrameReorderingKey: true,
        ]
        if let frames = export.keyframeIntervalFrames { compression[AVVideoMaxKeyFrameIntervalKey] = frames }
        if let seconds = export.keyframeIntervalSeconds { compression[AVVideoMaxKeyFrameIntervalDurationKey] = seconds }
        switch export.codec {
        case .h264:
            compression[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel
            compression[AVVideoH264EntropyModeKey] = AVVideoH264EntropyModeCABAC
        case .hevc, .hevcAlpha:
            // HDR needs 10 bits: Main10.
            compression[AVVideoProfileLevelKey] = export.dynamicRange.isHDR
                ? kVTProfileLevel_HEVC_Main10_AutoLevel as String : kVTProfileLevel_HEVC_Main_AutoLevel as String
        case .proRes422, .proRes422HQ:
            break
        }
        settings[AVVideoCompressionPropertiesKey] = compression
        return settings
    }

    private static var stereoLayout: Data {
        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo
        return Data(bytes: &layout, count: MemoryLayout<AudioChannelLayout>.size)
    }

    static func aac(_ rate: AACBitrate) -> [String: Any] {
        [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: rate.rawValue * 1000,
            AVChannelLayoutKey: stereoLayout,
        ]
    }

    /// 24-bit 48 kHz stereo; both what the writer stores and what the reader hands it.
    static var pcm24: [String: Any] {
        [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 24,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
            AVChannelLayoutKey: stereoLayout,
        ]
    }

    /// What the reader hands the AAC encoder: 32-bit float, 48 kHz stereo.
    static var pcmFloat: [String: Any] {
        [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
    }

    /// Writer and reader settings for the sound; nil for none.
    static func audio(_ audio: ExportAudio) -> (writer: [String: Any], reader: [String: Any])? {
        switch audio {
        case .none: return nil
        case .aac(let rate): return (aac(rate), pcmFloat)
        case .pcm: return (pcm24, pcm24)
        }
    }

    static func audio(_ format: AudioExportFormat) -> (writer: [String: Any], reader: [String: Any], type: AVFileType) {
        switch format {
        case .m4a(let rate): return (aac(rate), pcmFloat, .m4a)
        case .wav: return (pcm24, pcm24, .wav)
        }
    }

    /// The timeline's video composition at the export's size and frame rate. The compositor draws at the render
    /// context's size, and places every layer in fractions of it, so a different size (or shape) needs nothing else.
    static func videoComposition(_ built: BuiltTimeline, _ export: ResolvedExport) -> AVVideoComposition {
        let copy = built.videoComposition.mutableCopy() as? AVMutableVideoComposition ?? built.videoComposition
        copy.renderSize = CGSize(width: export.width, height: export.height)
        copy.frameDuration = export.frameRate.frameCM
        // A smaller preview scale is for the player only; the file gets every pixel.
        copy.renderScale = 1
        return copy
    }

    static func request(_ built: BuiltTimeline, _ export: ResolvedExport, to url: URL) -> ExportRequest {
        let audio = audio(export.audio)
        return ExportRequest(asset: built.composition, videoComposition: videoComposition(built, export),
                             audioMix: built.audioMix, timeRange: export.range.cm, url: url,
                             fileType: export.fileType.avFileType, videoSettings: videoSettings(export),
                             audioSettings: audio?.writer, readerAudioSettings: audio?.reader,
                             readerPixelFormat: readerPixelFormat(export),
                             audioSources: audio == nil ? built.exportAudio?.pictureOnly : built.exportAudio)
    }

    static func audioRequest(_ built: BuiltTimeline, _ format: AudioExportFormat, range: TimeRange,
                             to url: URL) -> ExportRequest {
        let audio = audio(format)
        return ExportRequest(asset: built.composition, videoComposition: nil, audioMix: built.audioMix,
                             timeRange: range.cm, url: url, fileType: audio.type, videoSettings: nil,
                             audioSettings: audio.writer, readerAudioSettings: audio.reader, audioSources: built.exportAudio)
    }
}

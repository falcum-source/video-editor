import EditorCore

extension ColorPipeline {
    /// Cached and live frames share the same output transfer. If a device
    /// cannot write HDR, keep playing the live picture for that stretch.
    func cacheRange(hevc: Bool) -> ProjectDynamicRange? {
        switch self {
        case .sdr, .sdrToneMapped: return .sdr
        case .hdr(.hlg): return hevc ? .hlg : nil
        case .hdr(.pq): return hevc ? .pq : nil
        case .hdr(.sdr): return nil
        }
    }
}

/// Main10 at the preview size can be rejected even when an SDR HEVC
/// encoder exists. Cache one exact answer per open preview, never by unit.
struct HDRCacheFormat: Equatable, Sendable {
    let width: Int
    let height: Int
    let frameRate: FrameRate
    let range: ProjectDynamicRange

    init?(settings: RenderCacheSettings, frameRate: FrameRate, range: ProjectDynamicRange) {
        guard range.isHDR else { return nil }
        width = settings.width
        height = settings.height
        self.frameRate = frameRate
        self.range = range
    }
}

struct HDRCacheSupport: Sendable {
    private var last: (format: HDRCacheFormat, supported: Bool)?

    func answer(for format: HDRCacheFormat?) -> Bool? {
        guard let format, last?.format == format else { return nil }
        return last?.supported
    }

    func check(_ format: HDRCacheFormat?, probe: (HDRCacheFormat) -> Bool?) -> Bool? {
        answer(for: format) ?? format.flatMap(probe)
    }

    // A temporary failure creating a writer says nothing about support.
    mutating func record(_ answer: Bool?, for format: HDRCacheFormat?) {
        if let format, let answer { last = (format, answer) }
    }

    mutating func retry() {
        if last?.supported == false { last = nil }
    }
}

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

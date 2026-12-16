import EditorCore

extension MediaColorInfo {
    /// Proxies, reversed clips and optimized recordings retain the source
    /// HDR signal. HEVC may omit bit depth, but a contradictory value is
    /// never safe. SDR proxies intentionally convert wide SDR to Rec. 709.
    func acceptsVideoCopy(_ copy: MediaColorInfo?) -> Bool {
        guard let copy, copy.transfer == transfer else { return false }
        return !isHDR || (copy.primaries == primaries && (copy.bitDepth ?? 10) >= 10)
    }
}

extension ProjectDynamicRange {
    /// Rendered units, unlike source copies, are already in project space.
    func acceptsRender(_ file: MediaColorInfo?) -> Bool {
        let space: ColorPrimariesKind = isHDR ? .rec2020 : .rec709
        return file?.primaries == space &&
            MediaColorInfo(transfer: transfer, primaries: space).acceptsVideoCopy(file)
    }
}

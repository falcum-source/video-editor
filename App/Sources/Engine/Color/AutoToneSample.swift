import EditorCore

enum AutoToneSample {
    /// ScopeTap returns premultiplied Rec. 709 bytes. Ignore empty pixels and
    /// recover straight colour so transparent edges don't darken the histogram.
    static func suggest(_ frame: FramePixels) -> AutoTone? {
        let width = frame.width, height = frame.height, stride = frame.bytesPerRow
        guard width > 0, height > 0, stride > 0, width <= stride / 4, height <= frame.bytes.count / stride else {
            return nil
        }
        let red = frame.layout == .rgba ? 0 : 2
        var colors: [SIMD3<Double>] = []
        colors.reserveCapacity(width * height)
        for y in 0..<height {
            for x in 0..<width {
                let i = y * stride + x * 4
                let alpha = Double(frame.bytes[i + 3])
                guard alpha > 0 else { continue }
                colors.append(SIMD3(Double(frame.bytes[i + red]), Double(frame.bytes[i + 1]),
                                    Double(frame.bytes[i + 2 - red])) / alpha)
            }
        }
        guard !colors.isEmpty else { return nil }
        return AutoTone.suggest(FrameColorStats.measure(colors))
    }
}

import EditorCore

/// Pick in the same Rec. 709 picture the secondary receives. Reading the final render
/// would pick from the mask itself when the editor is checking their selection.
enum SecondarySample {
    static func accepts(_ index: Int, in grade: ColorGrade) -> Bool {
        grade.secondaries.indices.contains(index) || (index == 0 && grade.secondaries.isEmpty)
    }

    static func input(_ color: ColorAdjustment, at sourceTime: Time, before index: Int = 0) -> ColorAdjustment {
        var input = color.at(sourceTime)
        input.grade.secondaries = input.grade.secondaries.prefix(max(0, index)).map { correction in
            var active = correction
            active.showMask = false
            return active
        }
        input.grade.creative.sharpen = 0
        input.grade.vignette = .none
        return input
    }

    /// The first pick can create the initial correction. A missing later slot
    /// means the stack changed, so never redirect a pick to a different slot.
    static func pickedGrade(_ grade: ColorGrade, index: Int, in frame: FramePixels,
                            along points: [SIMD2<Double>]) -> ColorGrade? {
        guard accepts(index, in: grade) else { return nil }
        var updated = grade
        if updated.secondaries.isEmpty { updated.secondaries.append(HSLSecondary()) }
        guard let picked = pick(updated.secondaries[index], in: frame, along: points) else { return nil }
        updated.secondaries[index] = picked
        return updated
    }

    /// Normalized coordinates in the displayed thumbnail, from the top left. Gather
    /// a 3×3 patch to include small variations, skipping fully transparent pixels.
    static func pick(_ key: HSLSecondary, in frame: FramePixels, along points: [SIMD2<Double>]) -> HSLSecondary? {
        let w = frame.width, h = frame.height, stride = frame.bytesPerRow
        guard w > 0, h > 0, stride > 0, w <= stride / 4, h <= frame.bytes.count / stride else { return nil }
        let red = frame.layout == .rgba ? 0 : 2
        var samples: [SIMD3<Double>] = []
        var seen: Set<Int> = []
        for point in points where (0...1).contains(point.x) && (0...1).contains(point.y) {
            let cx = min(w - 1, Int(point.x * Double(w))), cy = min(h - 1, Int(point.y * Double(h)))
            for row in max(0, cy - 1)...min(h - 1, cy + 1) {
                for col in max(0, cx - 1)...min(w - 1, cx + 1) {
                    let i = row * stride + col * 4
                    let alpha = Double(frame.bytes[i + 3])
                    guard alpha > 0, seen.insert(i).inserted else { continue }
                    // Core Image returns premultiplied components.
                    samples.append(SIMD3(Double(frame.bytes[i + red]), Double(frame.bytes[i + 1]),
                                         Double(frame.bytes[i + 2 - red])) / alpha)
                }
            }
        }
        return key.picked(from: samples)
    }
}

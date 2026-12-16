import CoreImage
import EditorCore
import Foundation

/// Shares the compositor's linear working space, including over-white HDR
/// highlights. No readback, separate context or full-size blurred copy.
enum RadiantGlowRenderer {
    private static let halve = kernel("radiantHalve")
    private static let expand = kernel("radiantExpand")
    private static let compose = kernel("radiantCompose")

    private static func kernel(_ name: String) -> CIKernel? {
        EffectRenderer.kernel(name) { try CIKernel(functionName: $0, fromMetalLibraryData: $1) }
    }

    static var available: Bool { halve != nil && expand != nil && compose != nil }

    static func draw(_ effect: Effect, on image: CIImage, at time: Time, pixelScale: CGFloat) -> CIImage {
        let extent = image.extent
        let box = extent.integral
        guard let halve, let expand, let compose, !box.isEmpty, !box.isInfinite,
              box.width.isFinite, box.height.isFinite else { return image }
        let plan = RadiantGlowPlan(effect, at: time, pixels: box.size, pixelScale: pixelScale)
        let local = CGAffineTransform(translationX: -box.minX, y: -box.minY)
        let original = extent == box ? image : image.clampedToExtent().cropped(to: box)
        let picture = original.transformed(by: local)
        var source = picture
        var levels: [CIImage] = []
        levels.reserveCapacity(plan.levels.count)
        for (index, level) in plan.levels.enumerated() {
            let map = GlowSampling(from: source.extent.size, to: level.size, support: 2)
            let options = CIVector(x: plan.threshold, y: plan.knee, z: plan.luminanceOnly ? 1 : 0,
                                   w: index == 0 ? 1 : 0)
            let weight = index == plan.levels.count - 1 ? level.weight : 1
            let output = CGRect(origin: .zero, size: level.size)
            guard let next = halve.apply(extent: output, roiCallback: { _, rect in
                map.region(for: rect)
            }, arguments: [source.clampedToExtent(), CIVector(x: map.x, y: map.y), options, weight]) else {
                return image
            }
            // The same level feeds both the next reduction and a later
            // expansion. Keep the results only for this render.
            source = next.insertingIntermediate(cache: false)
            levels.append(source)
        }
        guard var glow = levels.popLast() else { return image }
        for index in levels.indices.reversed() {
            let level = levels[index]
            let map = GlowSampling(from: glow.extent.size, to: level.extent.size, support: 1)
            guard let up = expand.apply(extent: level.extent, roiCallback: { input, rect in
                input == 0 ? rect : map.region(for: rect)
            }, arguments: [level, glow.clampedToExtent(), CIVector(x: map.x, y: map.y),
                           plan.levels[index].weight]) else { return image }
            glow = up.insertingIntermediate(cache: false)
        }
        let map = GlowSampling(from: glow.extent.size, to: box.size, support: 0, chromatic: plan.chromatic)
        let geometry = CIVector(x: map.x, y: map.y, z: glow.extent.midX, w: glow.extent.midY)
        let light = CIVector(x: plan.gain, y: plan.saturation, z: plan.chromatic, w: plan.glowOnly ? 1 : 0)
        let tint = CIVector(x: plan.tint.x, y: plan.tint.y, z: plan.tint.z, w: plan.tintAmount)
        guard let result = compose.apply(extent: picture.extent, roiCallback: { input, rect in
            input == 0 ? rect : map.region(for: rect)
        }, arguments: [picture, glow.clampedToExtent(), geometry, light, tint, plan.screen ? 1.0 : 0.0]) else {
            return image
        }
        return result.transformed(by: local.inverted()).cropped(to: extent)
    }
}

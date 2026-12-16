import CoreImage
import EditorCore
import Foundation

/// The stabilisation analyses of open projects (`MotionAnalysis`, in each project's Analysis folder as
/// `<id>.motion`) and their solved corrections, for the compositor. Safe from any thread.
final class StabilizationLibrary: @unchecked Sendable {
    static let shared = StabilizationLibrary()

    static let folderName = "Analysis"
    static func file(_ id: UUID, in folder: URL) -> URL { folder.appendingPathComponent(id.uuidString + ".motion") }

    private struct SolutionKey: Hashable {
        let analysis: UUID
        let mode: StabilizationMode
        let smoothness: Double
        let maxZoom: Double
    }

    private let lock = NSLock()
    private var analyses: [UUID: MotionAnalysis] = [:]
    // Explicit saved settings keep opening by analysis ID. Automatic reuse
    // additionally needs the recording we actually measured in this project.
    private struct Source: Equatable {
        let revision: MediaFileIdentity
        let folder: URL
    }
    private var sources: [UUID: Source] = [:]
    /// Folders to look in for an analysis that isn't loaded yet.
    private var folders: [URL] = []
    /// Ids looked for and not found, so a missing file isn't looked for on every frame.
    private var missing: Set<UUID> = []
    private var solutions: [SolutionKey: StabilizationSolution] = [:]

    /// Analyses of this project's folder can be found from now on.
    func register(folder: URL) {
        lock.withLock {
            if !folders.contains(folder) { folders.append(folder) }
            missing.removeAll()
        }
    }

    /// Keeps an analysis in memory and writes it to the folder.
    func save(_ analysis: MotionAnalysis, in folder: URL, revision: MediaFileIdentity? = nil) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try analysis.encoded().write(to: StabilizationLibrary.file(analysis.id, in: folder), options: .atomic)
        lock.withLock {
            analyses[analysis.id] = analysis
            sources[analysis.id] = revision.map { Source(revision: $0, folder: folder) }
            missing.remove(analysis.id)
            if !folders.contains(folder) { folders.append(folder) }
        }
    }

    func analysis(_ id: UUID) -> MotionAnalysis? {
        if let known = lock.withLock({ analyses[id] }) { return known }
        let (places, skip) = lock.withLock { (folders, missing.contains(id)) }
        guard !skip else { return nil }
        for folder in places {
            if let data = try? Data(contentsOf: StabilizationLibrary.file(id, in: folder)),
               let analysis = try? MotionAnalysis.decode(data), analysis.id == id {
                lock.withLock { analyses[id] = analysis }
                return analysis
            }
        }
        _ = lock.withLock { missing.insert(id) }
        return nil
    }

    /// An analysis already made of the same file that covers a stretch of it (so a clip cut from an analysed one
    /// needs no new analysis).
    func analysis(of mediaID: UUID, covering range: TimeRange, in folder: URL,
                  revision: MediaFileIdentity?) -> MotionAnalysis? {
        guard let revision else { return nil }
        let source = Source(revision: revision, folder: folder)
        return lock.withLock {
            analyses.values.first { $0.covers(mediaID: mediaID, range) && sources[$0.id] == source }
        }
    }

    /// The corrections for a clip's stabilisation; nil while its analysis can't be found (the clip is then drawn
    /// unstabilised).
    func solution(for s: Stabilization) -> StabilizationSolution? {
        let key = SolutionKey(analysis: s.analysisID, mode: s.mode, smoothness: s.smoothness, maxZoom: s.maxZoom)
        if let known = lock.withLock({ solutions[key] }) { return known }
        guard let analysis = analysis(s.analysisID) else { return nil }
        let solved = Stabilizer.solve(analysis, mode: s.mode, smoothness: s.smoothness, maxZoom: s.maxZoom)
        lock.withLock {
            // A slider being dragged makes many: only the latest few are kept.
            if solutions.count > 16 { solutions.removeAll() }
            solutions[key] = solved
        }
        return solved
    }
}

/// Draws a clip's stabilisation and its blur and pixelate masks.
enum AnalysisRenderer {
    /// The picture moved, turned and zoomed by its stabilisation at a media time, cut back to its own size (the
    /// zoom hides the edges; without enough zoom they show as clear).
    static func stabilize(_ picture: CIImage, _ s: Stabilization?, sourceTime: Time) -> CIImage {
        let extent = picture.extent
        guard let s, extent.width > 0, extent.height > 0, !extent.isInfinite,
              let solution = StabilizationLibrary.shared.solution(for: s) else { return picture }
        let warp = solution.warp(at: sourceTime, zoom: s.crop)
        let m = warp.pixelAffine(midX: Double(extent.midX), midY: Double(extent.midY), height: Double(extent.height))
        let t = CGAffineTransform(a: m.a, b: m.b, c: m.c, d: m.d, tx: m.tx, ty: m.ty)
        return picture.transformed(by: t, highQualityDownsample: false).cropped(to: extent)
    }

    /// The picture blurred or pixelated where its `.blur` and `.pixelate` masks cover it (their opacity, feather and
    /// inverting included). `pixelScale`: the picture's pixels per pixel of a 1080-high frame.
    static func redact(_ picture: CIImage, masks: [Mask], pixelScale: CGFloat, sourceTime: Time) -> CIImage {
        let extent = picture.extent
        guard extent.width > 0, extent.height > 0, !extent.isInfinite else { return picture }
        var out = picture
        for mask in masks where mask.needsRedaction(at: sourceTime) {
            // Its coverage: the mask applied, as an ordinary one, to plain white.
            var plain = mask
            plain.mode = .cut
            let white = CIImage(color: .white).cropped(to: extent)
            let coverage = MaskRenderer.apply([plain], to: white, pixelScale: pixelScale, sourceTime: sourceTime)
            let amount = max(1, CGFloat(mask.amount) * pixelScale)
            let hidden: CIImage
            switch mask.mode {
            case .blur:
                hidden = out.clampedToExtent().applyingGaussianBlur(sigma: Double(amount)).cropped(to: extent)
            case .pixelate:
                hidden = out.clampedToExtent().applyingFilter("CIPixellate", parameters: [
                    kCIInputScaleKey: max(1, amount),
                    kCIInputCenterKey: CIVector(x: extent.midX, y: extent.midY),
                ]).cropped(to: extent)
            case .cut:
                continue
            }
            out = hidden.applyingFilter("CIBlendWithAlphaMask", parameters: [
                kCIInputBackgroundImageKey: out,
                kCIInputMaskImageKey: coverage,
            ]).cropped(to: extent)
        }
        return out
    }
}

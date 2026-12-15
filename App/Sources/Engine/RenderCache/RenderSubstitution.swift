import AVFoundation
import EditorCore
import ImageIO

/// A rendered unit's file, opened: what the preview plays over that unit's stretch (RenderCacheStore).
struct RenderedFile {
    // AVAssetTrack's back-reference to its asset is weak. Keep the file open for later builds.
    let asset: AVURLAsset
    let video: AVAssetTrack
    /// The picture's stretch of the file's own time (from 0 for files the cache wrote).
    let range: CMTimeRange
    let preferredTransform: CGAffineTransform
}

/// Where a rendered file was put on the player's timeline.
struct RenderPlacement: Hashable {
    let range: TimeRange
    let hash: String
}

/// The rendered files the preview may play instead of drawing a stretch: carried by the player's `MediaResolver`
/// (`rendered`), so export, thumbnails and captions, which pass no resolver, never see them.
struct RenderedUnits {
    let settings: RenderCacheSettings
    /// By unit hash.
    let files: [String: RenderedFile]
    /// The project's units (`RenderCachePlan.units`), kept by the render cache so a build doesn't work them out
    /// again. `hashing` as there.
    var plan: (Project, _ hashing: ((TimeRange) -> Bool)?) -> [RenderUnit]
    /// While a drag is going on: the placements of the timeline the player has. The new timeline puts the same
    /// files in the same places (so `PlayerEngine.update` can swap it in while the finger moves) and plays each only
    /// where the unit there still has that hash.
    var pinned: [RenderPlacement]? = nil
    /// Told what a build (not a pinned one) placed, to pin them during the next drag.
    var placed: (([RenderPlacement]) -> Void)? = nil
}

/// Puts rendered units into the player's timeline: each file on one extra video track at its unit's place, and its
/// stretch drawn as that track's frame alone, as one plain picture stretched to the frame (the compositor's
/// cheapest path, `Compositor.plainLayer`). The clips' own tracks stay in the composition (the sound is never
/// touched), but no frame there asks for them, so they aren't decoded.
enum RenderSubstitution {
    /// The clip a rendered stretch is drawn as: plain, stretched to the frame (the file is the frame's shape at
    /// the cache's size).
    static let mediaID = UUID(uuidString: "5E9DE7ED-0000-4000-8000-0000000000CA") ?? UUID()

    static func apply(_ rendered: RenderedUnits, project: Project, composition: AVMutableComposition,
                      instructions: [FrameInstruction], frame: Time, filler: CMPersistentTrackID) -> [FrameInstruction] {
        let pinned = rendered.pinned
        if pinned?.isEmpty == true || (pinned == nil && rendered.files.isEmpty) {
            if pinned == nil { rendered.placed?([]) }
            return instructions
        }
        let wanted: Set<TimeRange>? = pinned.map { Set($0.map(\.range)) }
        let hashing: ((TimeRange) -> Bool)? = wanted.map { set in { (range: TimeRange) in set.contains(range) } }
        let units = rendered.plan(project, hashing)
        // Units whose file is here, as they are now.
        let current = Set(units.filter { rendered.files[$0.hash] != nil }.map { RenderPlacement(range: $0.range, hash: $0.hash) })
        let placements = pinned ?? current.sorted { $0.range.start < $1.range.start }

        guard let lane = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            if pinned == nil { rendered.placed?([]) }
            return instructions
        }
        var placed: [RenderPlacement] = []
        var orientation: [RenderPlacement: CGImagePropertyOrientation] = [:]
        for placement in placements {
            guard let file = rendered.files[placement.hash], insert(file, at: placement.range, into: lane, frame: frame) else { continue }
            placed.append(placement)
            orientation[placement] = Compositor.orientation(file.preferredTransform)
        }
        if pinned == nil { rendered.placed?(placed) }
        guard !placed.isEmpty else {
            composition.removeTrack(lane)
            return instructions
        }
        // Drawn from the file only where the unit there is (still) the one rendered.
        let shown = placed.filter { current.contains($0) }
        guard !shown.isEmpty else { return instructions }

        // The timeline and the placements (also when pinned from an earlier build) are
        // chronological. Walk both once instead of rescanning every cached file at each cut.
        var remaining = shown[...]
        var out: [FrameInstruction] = []
        for instruction in instructions {
            let whole = TimeRange(start: Time(instruction.timeRange.start), duration: Time(instruction.timeRange.duration))
            while let first = remaining.first, first.range.start < whole.start { remaining.removeFirst() }
            let inside = remaining.prefix { $0.range.end <= whole.end }
            remaining = remaining.dropFirst(inside.count)
            guard !inside.isEmpty else { out.append(instruction); continue }
            var at = whole.start
            for placement in inside {
                if placement.range.start > at {
                    out.append(piece(of: instruction, TimeRange(start: at, end: placement.range.start), frame: frame, filler: filler))
                }
                out.append(FrameInstruction(timeRange: placement.range.cm,
                                            layers: [layer(placement, track: lane.trackID, orientation: orientation[placement] ?? .up)],
                                            frame: frame, filler: filler, finalQuality: instruction.finalQuality))
                at = placement.range.end
            }
            if at < whole.end { out.append(piece(of: instruction, TimeRange(start: at, end: whole.end), frame: frame, filler: filler)) }
        }
        return out
    }

    /// The plain layer a rendered stretch is drawn as.
    static func layer(_ placement: RenderPlacement, track: CMPersistentTrackID,
                      orientation: CGImagePropertyOrientation = .up) -> FrameLayer {
        var clip = Clip(mediaID: mediaID, start: placement.range.start, duration: placement.range.duration)
        clip.transform.fit = .stretch
        return FrameLayer(source: .track(track, orientation: orientation), clip: clip)
    }

    /// The same drawing over part of an instruction's stretch.
    private static func piece(of instruction: FrameInstruction, _ range: TimeRange, frame: Time,
                              filler: CMPersistentTrackID) -> FrameInstruction {
        FrameInstruction(timeRange: range.cm, layers: instruction.layers, frame: frame, filler: filler,
                         finalQuality: instruction.finalQuality)
    }

    /// Puts a file's picture at a unit's place, exactly the unit's length. A file a frame or two short or long
    /// (how an encoder ends its last frame) is fitted to it; one further off isn't the unit's and is left out.
    static func insert(_ file: RenderedFile, at range: TimeRange, into lane: AVMutableCompositionTrack, frame: Time) -> Bool {
        let length = Time(file.range.duration)
        guard length > .zero, range.duration > .zero,
              abs((length - range.duration).flicks) <= 2 * max(frame.flicks, 1) else { return false }
        let source = CMTimeRange(start: file.range.start, duration: min(length, range.duration).cm)
        guard (try? lane.insertTimeRange(source, of: file.video, at: range.start.cm)) != nil else { return false }
        if length < range.duration {
            lane.scaleTimeRange(CMTimeRange(start: range.start.cm, duration: source.duration), toDuration: range.duration.cm)
        }
        return true
    }
}

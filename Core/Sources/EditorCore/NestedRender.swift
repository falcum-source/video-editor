import Foundation

extension RenderPlan {
    /// Marks adjustment layers, and gives each compound clip's layer the layers of its content: a segment is cut
    /// further where something starts or ends inside a compound clip, so each one has the same layers throughout.
    static func finishLayers(_ segments: [RenderSegment], in project: Project) -> [RenderSegment] {
        var kinds: [UUID: MediaKind] = [:]
        for item in project.media where item.kind == .adjustment || item.kind == .sequence { kinds[item.id] = item.kind }
        guard !kinds.isEmpty else { return segments }

        var contents: [UUID: [RenderSegment]] = [:]
        func content(of clip: Clip) -> [RenderSegment] {
            if let made = contents[clip.id] { return made }
            var made: [RenderSegment] = []
            // A sequence that holds itself (never made by the edits) is drawn empty rather than forever.
            if !project.sequence(clip.mediaID, contains: clip.mediaID) {
                var view = project
                view.tracks = project.contentTracks(of: clip, picture: true, sound: false, ids: .derived).compactMap { entry in
                    guard entry.track.kind == .video else { return nil }
                    var t = entry.track
                    if !entry.kept { t.hidden = true }
                    return t
                }
                made = videoSegments(view)
            }
            contents[clip.id] = made
            return made
        }

        var out: [RenderSegment] = []
        for segment in segments {
            var layers = segment.layers
            var compounds: [Int] = []
            for i in layers.indices {
                switch kinds[layers[i].clip.mediaID] {
                case .adjustment?: layers[i].isAdjustment = true
                case .sequence?: compounds.append(i)
                default: break
                }
            }
            guard !compounds.isEmpty else {
                out.append(RenderSegment(range: segment.range, layers: layers))
                continue
            }
            var cuts: Set<Time> = [segment.range.start, segment.range.end]
            for i in compounds {
                for inner in content(of: layers[i].clip) {
                    for t in [inner.range.start, inner.range.end] where t > segment.range.start && t < segment.range.end {
                        cuts.insert(t)
                    }
                }
            }
            let times = cuts.sorted()
            for k in times.indices.dropLast() {
                let piece = TimeRange(start: times[k], end: times[k + 1])
                var pieceLayers = layers
                for i in compounds {
                    let inner = content(of: layers[i].clip).first { $0.range.start <= piece.start && $0.range.end > piece.start }
                    pieceLayers[i].nested = inner?.layers ?? []
                }
                out.append(RenderSegment(range: piece, layers: pieceLayers))
            }
        }
        return out
    }
}

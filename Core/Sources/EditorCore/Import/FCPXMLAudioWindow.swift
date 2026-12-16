import Foundation

extension FCPXMLImporter.Reader {
    /// AudioStart and component times live in the enclosing clip's local
    /// timeline. A split edit moves the sound boundary without slipping its
    /// underlying recording. Keep the two timelines separate until placement.
    private struct SoundWindow {
        var local: TimeRange
        var sourceAtStart: Time
    }

    private static func interval(_ node: XMLNode, start: String, duration: String,
                                 fallback: TimeRange) -> TimeRange? {
        guard let s = node[start] == nil ? fallback.start : ImportTime.rational(node[start]),
              let d = node[duration] == nil ? fallback.duration : ImportTime.rational(node[duration]),
              d > .zero else { return nil }
        return TimeRange(start: s, duration: d)
    }

    /// Time in the wrapper at which the underlying recording would be at
    /// source zero. The same origin applies to split boundaries and gain keys.
    static func audioOrigin(of piece: XMLNode, assetStart: Time) -> Time? {
        guard let offset = piece["offset"] == nil ? .zero : ImportTime.rational(piece["offset"]),
              let from = piece["start"] == nil ? (piece["offset"] == nil ? assetStart : offset)
                : ImportTime.rational(piece["start"]) else { return nil }
        return offset - (from - assetStart)
    }

    private static func soundWindow(_ element: XMLNode, local: TimeRange, source: Time,
                                    piece: XMLNode?, assetStart: Time) -> SoundWindow? {
        guard var base = interval(element, start: "audioStart", duration: "audioDuration", fallback: local) else {
            return nil
        }
        var sourceAtStart = source
        if let piece {
            // A wrapped audio piece can start elsewhere in the source file.
            guard let bounds = interval(piece, start: "offset", duration: "duration",
                                        fallback: TimeRange(start: .zero, end: max(.zero, base.end))),
                  let origin = audioOrigin(of: piece, assetStart: assetStart),
                  piece.child("timeMap") == nil else { return nil }
            base = base.clipped(to: bounds)
            sourceAtStart = local.start - origin
        }
        var common: TimeRange?
        for component in element.children("audio-channel-source")
            where component["enabled"] != "0" && component["active"] != "0" {
            guard let limits = interval(component, start: "start", duration: "duration", fallback: base) else {
                return nil
            }
            let window = limits.clipped(to: base)
            if let common, common != window { return nil }
            common = window
        }
        return SoundWindow(local: common ?? base, sourceAtStart: sourceAtStart)
    }

    /// Return the picture (or primary audio) to its storyline so a transition
    /// never attaches to the wrong side of a J or L cut.
    mutating func addTimed(_ raw: ImportBuilder.RawClip, video: Bool, element: XMLNode, localStart: Time,
                           context ctx: FCPXMLImporter.Context, audioPiece: XMLNode? = nil,
                           assetStart: Time = .zero) -> FCPXMLImporter.Added? {
        guard !raw.muted, audioPiece != nil || element["audioStart"] != nil || element["audioDuration"] != nil ||
                element.children("audio-channel-source").contains(where: { $0["start"] != nil || $0["duration"] != nil })
        else { return add(raw, video: video, ctx) }
        let local = TimeRange(start: localStart, duration: raw.duration)
        var silent = raw
        silent.muted = true
        guard let window = Self.soundWindow(element, local: local, source: raw.sourceStart,
                                            piece: audioPiece, assetStart: assetStart),
              !window.local.isEmpty, ctx.map.speed == 1, element.child("timeMap") == nil else {
            builder.warn("The audio timing on \(raw.name) can’t be represented. Its audio was muted.")
            return add(silent, video: video, ctx)
        }
        if window.local == local, window.sourceAtStart == raw.sourceStart {
            return add(raw, video: video, ctx)
        }
        // Never expose an extra sample by extending the range to a nearby
        // frame. Limit to the known source, nested window and timeline first.
        let rate = builder.settings.frameRate
        let zero = raw.start - window.sourceAtStart
        let requested = TimeRange(start: raw.start + (window.local.start - local.start), duration: window.local.duration)
        let bounded = requested.clipped(to: ctx.window)
        let mediaDuration = raw.media.flatMap { builder.media(for: $0)?.duration }
        let start = rate.ceil(max(.zero, zero, bounded.start))
        let end = rate.floor(min(bounded.end, mediaDuration.map { zero + $0 } ?? bounded.end))
        guard end > start else {
            builder.warn("The audio on \(raw.name) has no complete frame in range. Its audio was muted.")
            return add(silent, video: video, ctx)
        }
        var sound = raw
        sound.start = start
        sound.duration = end - start
        sound.sourceStart = start - zero
        sound.transitionIn = nil
        // Normal lanes have nonnegative audio keys. Use a separate lane for
        // overlapping split edits so the importer's track cleanup keeps both.
        // Keep placement bounded even for a malformed file with thousands of
        // simultaneous lanes. Ordinary alternating cuts reuse the first two.
        let lane = (1...16).lazy.map { -$0 }.first { key in
            guard let last = builder.audio[key]?.clips.last else { return true }
            return last.start + last.duration <= sound.start
        } ?? -(builder.audio.count + 1)
        builder.add(sound, audio: lane)
        if !video {
            return FCPXMLImporter.Added(video: false, key: lane, index: builder.audio[lane]!.clips.count - 1)
        }
        return add(silent, video: true, ctx)
    }
}

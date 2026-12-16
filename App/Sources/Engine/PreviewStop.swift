import EditorCore

/// A display tick can be several frames behind the decoder when a build,
/// an interruption or a tap stops playback. A seek or reverse step, however,
/// already has a newer logical target than the decoder can report.
struct PreviewStop: Equatable {
    let position: Time
    let terminal: Bool

    static func capture(playing: Bool, seeking: Bool, stepping: Bool, reverse: Bool,
                        duration: Time, current: () -> (time: Time, duration: Time?)?) -> Self? {
        guard playing, !seeking, !stepping, duration > .zero, let item = current() else { return nil }
        if reverse {
            return PreviewStop(position: item.time.clamped(.zero, duration), terminal: item.time <= .zero)
        }
        let end = item.duration.flatMap { $0 > .zero ? min(duration, $0) : nil } ?? duration
        if item.time >= end { return PreviewStop(position: duration, terminal: true) }
        return PreviewStop(position: max(.zero, item.time), terminal: false)
    }
}

import Combine
import EditorCore
import Foundation

/// Use the current timeline mix, respecting muted microphones and edits
/// to censored words. A slow seek or a decoder stall must not consume the listening time.
@MainActor
final class CaptionReviewPlayback: ObservableObject {
    @Published private(set) var playing: TimeRange?
    @Published private(set) var problem: String?
    private weak var owner: PlayerEngine?
    private var subscription: AnyCancellable?
    private var generation = 0

    func toggle(_ range: TimeRange, in model: EditorModel) {
        let same = playing == range
        stop()
        guard !same else { return }
        let player = model.player
        guard model.isOpen, !model.isGone, !model.isDragging, !model.isRecordingVoiceOver,
              !model.captionProgress.isRunning, range.start >= .zero, range.start < player.duration, !range.isEmpty else {
            problem = "Timeline playback is unavailable. Check the recording and try again."
            return
        }
        player.pause()
        player.seek(to: range.start)
        player.play()
        guard player.isPlaying else {
            problem = "Couldn’t play the timeline mix. Check the original media."
            return
        }
        owner = player
        playing = range
        // Only the terminal event crosses into the review UI. Scheduling
        // after the current tick avoids pausing inside the playhead setter.
        let current = generation
        subscription = player.$time.filter { !range.contains($0) }.map { _ in () }
            .merge(with: player.$isPlaying.filter { !$0 }.map { _ in () })
            .first()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in
                guard let self, self.generation == current else { return }
                self.stop()
            }
    }

    func stop() {
        generation += 1
        subscription = nil
        owner?.pause()
        owner = nil
        playing = nil
        problem = nil
    }
}

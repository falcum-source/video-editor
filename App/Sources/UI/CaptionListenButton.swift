import EditorCore
import SwiftUI

struct CaptionListenButton: View {
    let model: EditorModel
    @ObservedObject var playback: CaptionReviewPlayback
    let range: TimeRange

    var body: some View {
        let active = playback.playing == range
        let rate = model.project.settings.frameRate
        let stamp = rate.timecode(rate.floor(range.start))
        Button { playback.toggle(range, in: model) } label: {
            Image(systemName: active ? "stop.fill" : "play.fill")
                .foregroundStyle(active ? .orange : Studio.sky)
                .frame(width: 46, height: 46)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(active ? "Stop listening" : "Listen to timeline mix at \(stamp)")
        .accessibilityIdentifier("captions.listen.\(stamp)")
    }
}

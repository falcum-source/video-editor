import Combine
import EditorCore
import SwiftUI

struct AutoToneButton: View {
    let model: EditorModel
    let clip: Clip
    @State private var onClip: Bool?
    @State private var analysis: Task<Void, Never>?

    var body: some View {
        let inside = onClip ?? clip.range.contains(model.player.time)
        let source = inside ? "At playhead" : "Clip midpoint"
        Button {
            guard analysis == nil, model.selection == clip.id, !model.isDragging else { return }
            model.player.pause()
            analysis = Task { @MainActor in
                defer { analysis = nil }
                guard !Task.isCancelled, model.selection == clip.id else { return }
                _ = await model.autoTone()
            }
        } label: {
            HStack(spacing: 6) {
                if analysis != nil {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "sun.max").foregroundStyle(Studio.sky)
                }
                ViewThatFits(in: .horizontal) {
                    HStack {
                        Text("Auto tone").fixedSize()
                        Spacer(minLength: 4)
                        Text(source).fixedSize().foregroundStyle(Studio.muted)
                    }
                    Text("Auto tone")
                }
            }
            .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(StudioButton(emphasized: true))
        .accessibilityLabel("Auto tone")
        .accessibilityValue(analysis == nil ? source : "Measuring")
        .accessibilityHint("Adjusts exposure, contrast, whites, blacks, temperature and tint from the original picture.")
        .disabled(analysis != nil || model.isDragging || model.selection != clip.id)
        .onReceive(model.player.$time.map { [range = clip.range] in range.contains($0) }.removeDuplicates()) {
            if onClip != $0 { onClip = $0 }
        }
        .onDisappear { analysis?.cancel() }
    }
}

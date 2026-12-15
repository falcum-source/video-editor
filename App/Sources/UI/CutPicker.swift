import EditorCore
import SwiftUI

struct TransitionCut: Identifiable {
    let id: UUID
}

struct CutPicker: View {
    @ObservedObject var model: EditorModel
    let clipID: UUID
    @Environment(\.dismiss) private var dismiss
    @State private var kind = TransitionKind.crossDissolve
    @State private var frames: Double = 1
    @State private var failed = false

    var body: some View {
        NavigationStack {
            Form {
                if let at = model.project.locate(clipID), at.clip > 0, model.canHaveTransition(clipID) {
                    let track = model.project.tracks[at.track]
                    let clip = track.clips[at.clip]
                    let previous = track.clips[at.clip - 1]
                    let rate = model.project.settings.frameRate
                    let limit = max(1, rate.frameIndex(at: min(previous.duration, clip.duration)))
                    let length = rate.time(ofFrame: Int64(frames))
                    if track.kind == .video {
                        Picker("Transition", selection: $kind) {
                            ForEach(TransitionKind.allCases, id: \.self) { option in
                                Text(option.title).tag(option)
                            }
                        }
                        .pickerStyle(.inline)
                    } else {
                        Text("Audio crossfade")
                    }
                    Section("Length") {
                        LabeledContent("Duration", value: rate.timecode(length)).monospacedDigit()
                        Slider(value: $frames, in: 1...Double(max(2, limit)), step: 1)
                            .disabled(limit == 1)
                            .frame(minHeight: 44)
                            .accessibilityLabel("Transition length")
                            .accessibilityValue(rate.timecode(length))
                        Stepper("\(Int(frames)) frames", value: $frames, in: 1...Double(limit), step: 1)
                            .frame(minHeight: 44)
                    }
                    if clip.transitionIn != nil {
                        Button("Remove transition", role: .destructive) { save(nil) }
                            .frame(minHeight: 44)
                    }
                    if failed { Text("Couldn’t change this cut. Try again.").foregroundStyle(.red) }
                } else {
                    Text("Choose two touching clips on an unlocked track.")
                }
            }
            .navigationTitle("Transition")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") {
                        let length = model.project.settings.frameRate.time(ofFrame: Int64(frames))
                        save(EditorCore.Transition(kind: kind, duration: length))
                    }
                    .disabled(!model.canHaveTransition(clipID))
                }
            }
        }
        .onAppear {
            guard let at = model.project.locate(clipID), at.clip > 0 else { return }
            let track = model.project.tracks[at.track]
            let clip = track.clips[at.clip]
            let transition = clip.transitionIn ?? EditorCore.Transition()
            kind = track.kind == .audio ? .crossDissolve : transition.kind
            let length = min(transition.duration, clip.duration, track.clips[at.clip - 1].duration)
            frames = Double(max(1, model.project.settings.frameRate.frameIndex(at: length)))
        }
    }

    private func save(_ transition: EditorCore.Transition?) {
        guard model.setTransition(transition, for: clipID) else { failed = true; return }
        dismiss()
    }
}

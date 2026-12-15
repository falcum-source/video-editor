import EditorCore
import SwiftUI

struct TransitionCut: Identifiable {
    let id: UUID
}

struct CutPicker: View {
    @ObservedObject var model: EditorModel
    let clipID: UUID
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var kind = TransitionKind.crossDissolve
    @State private var frames: Double = 1
    @State private var failed = false
    @State private var curve: Easing?
    @State private var editingCurve = false
    @State private var initialized = false
    private var easing: Easing { curve ?? kind.defaultEasing }

    var body: some View {
        if let at = model.project.locate(clipID), at.clip > 0, model.canHaveTransition(clipID) {
            let track = model.project.tracks[at.track]
            let clip = track.clips[at.clip]
            let rate = model.project.settings.frameRate
            let limit = max(1, rate.frameIndex(at: min(track.clips[at.clip - 1].duration, clip.duration)))
            let length = rate.time(ofFrame: min(limit, Int64(frames)))
            let audio = track.kind == .audio
            ClipToolPanel(title: audio ? "Audio crossfade" : "Transition", action: "Apply", enabled: !model.isDragging,
                          height: audio ? 242 : 504, apply: {
                if let original = clip.transitionIn, original.kind == kind, original.duration == length,
                   original.easing != easing {
                    if model.setTransitionEasing(easing, for: clipID) { dismiss() }
                    else { failed = true }
                } else {
                    save(EditorCore.Transition(kind: kind, duration: length, easing: easing))
                }
            }) {
                let controls = timing(rate, limit: limit, length: length, audio: audio, removable: clip.transitionIn != nil)
                if audio {
                    controls
                } else {
                    Section { styles } header: { controls }
                }
            }
            .onAppear {
                guard !initialized else { return }
                initialized = true
                model.player.pause()
                let transition = clip.transitionIn ?? EditorCore.Transition()
                curve = transition.easing == transition.kind.defaultEasing ? nil : transition.easing
                kind = audio ? .crossDissolve : transition.kind
                frames = Double(min(limit, max(1, rate.frameIndex(at: transition.duration))))
            }
            .onChange(of: limit) { _, value in frames = min(frames, Double(value)) }
        } else {
            ClipToolPanel(title: "Transition", action: "Close", enabled: true, height: 160,
                          apply: { dismiss() }) {
                Text("Choose two touching clips on an unlocked track.")
            }
        }
    }

    private func timing(_ rate: FrameRate, limit: Int64, length: Time, audio: Bool, removable: Bool) -> some View {
        VStack(spacing: 6) {
            if failed { Text("Couldn’t change this cut. Try again.").foregroundStyle(.red) }
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(audio ? "Duration" : kind.title).font(.footnote.weight(.medium))
                    Text(rate.timecode(length)).font(.subheadline.monospacedDigit().bold()).foregroundStyle(.tint)
                        .accessibilityLabel("Duration \(rate.timecode(length))")
                }
                Spacer()
                if removable {
                    Button(role: .destructive) { save(nil) } label: {
                        Label("Remove transition", systemImage: "trash")
                            .foregroundStyle(.red).frame(minHeight: 44)
                    }
                }
            }
            Slider(value: $frames, in: 1...Double(max(2, limit)), step: 1)
                .disabled(limit == 1)
                .frame(minHeight: 44)
                .accessibilityLabel("Transition length")
                .accessibilityValue(rate.timecode(length))
            Stepper("\(Int(frames)) frames", value: $frames, in: 1...Double(limit), step: 1)
                .frame(minHeight: 44)
            if !audio {
                Button { editingCurve = true } label: {
                    HStack {
                        Text("Easing")
                        Spacer()
                        Text(easing.title).foregroundStyle(Studio.sky)
                        Image(systemName: "chevron.right").foregroundStyle(Studio.muted)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel("Transition easing")
                .accessibilityValue(easing.title)
                .popover(isPresented: $editingCurve) {
                    ScrollView {
                        TransitionCurve(easing: Binding(get: { easing }, set: { value in
                            curve = value == kind.defaultEasing ? nil : value
                        }), defaultCurve: kind.defaultEasing) { editingCurve = false }
                    }
                    .frame(idealWidth: 330, idealHeight: 390)
                    .presentationDetents([.height(390), .large])
                    .presentationCompactAdaptation(.sheet)
                    .presentationBackground(Studio.panel)
                    .preferredColorScheme(.dark)
                }
            }
        }
        .background(Color(red: 0.106, green: 0.118, blue: 0.149))
    }

    private var styles: some View {
        let column = typeSize.isAccessibilitySize ? GridItem(.flexible()) : GridItem(.adaptive(minimum: 135))
        return LazyVGrid(columns: [column], spacing: 6) {
            ForEach(TransitionKind.allCases, id: \.self) { option in
                let selected = kind == option
                Button { kind = option } label: {
                    HStack(spacing: 6) {
                        Image(systemName: selected ? "checkmark.circle.fill" : icon(option))
                            .foregroundStyle(.tint).frame(width: 18)
                        Text(option.title)
                    }
                }
                .buttonStyle(ClipToolChoice(selected: selected))
                .accessibilityLabel(option.title)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
    }

    private func icon(_ option: TransitionKind) -> String {
        if let direction = option.direction { return "arrow." + direction.rawValue }
        switch option {
        case .zoomIn: return "plus.magnifyingglass"
        case .zoomOut: return "minus.magnifyingglass"
        case .spin: return "arrow.triangle.2.circlepath"
        case .glitch: return "waveform"
        case .flash: return "bolt.fill"
        case .lightLeak: return "sun.max"
        case .wipeLeft: return "arrow.left.to.line"
        case .wipeRight: return "arrow.right.to.line"
        case .dipToBlack: return "moon.fill"
        case .dipToWhite: return "sun.max.fill"
        default: return "circle.lefthalf.filled"
        }
    }

    private func save(_ transition: EditorCore.Transition?) {
        guard model.setTransition(transition, for: clipID) else { failed = true; return }
        dismiss()
    }
}

import EditorCore
import SwiftUI

/// Build the index only when opened. Tracked masks can have a key on every frame.
struct KeyframeTimePicker: View {
    let model: EditorModel
    let clip: Clip
    let track: KeyframeTrack
    let name: String
    @Environment(\.dismiss) private var dismiss
    @State private var allSettings = false

    var body: some View {
        let rate = model.project.settings.frameRate
        let now = rate.snap(model.player.time)
        let times = destinations(rate: rate)
        VStack(spacing: 8) {
            HStack {
                Text("Go to keyframe").font(.headline)
                Text("\(times.count)").font(.caption.monospacedDigit()).foregroundStyle(Studio.muted)
                Spacer()
                Button { dismiss() } label: {
                    Image(systemName: "xmark").frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("Close keyframe list")
            }
            Picker("Keyframes", selection: $allSettings) {
                Text(name).tag(false)
                Text("All settings").tag(true)
            }
            .pickerStyle(.segmented)
            if times.isEmpty {
                Text("No keyframes inside this trim.")
                    .foregroundStyle(Studio.muted)
                    .frame(maxHeight: .infinity)
            } else {
                ScrollViewReader { reader in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(times, id: \.self) { time in
                                row(time, rate: rate, current: now == time)
                            }
                        }
                    }
                    .task(id: allSettings) {
                        if let nearest = times.min(by: { abs(($0 - now).flicks) < abs(($1 - now).flicks) }) {
                            reader.scrollTo(nearest, anchor: .center)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .buttonStyle(.plain)
        .preferredColorScheme(.dark)
        .presentationDetents([.height(360), .large])
        .presentationDragIndicator(.visible)
    }

    private func destinations(rate: FrameRate) -> [Time] {
        if allSettings {
            return KeyframeTrack.destinations(KeyframeTrack.positions(in: clip), in: clip, rate: rate)
        }
        // Check source bounds before inversion on retimed and frozen clips.
        let times = track.keys(in: clip).compactMap { KeyframeTrack.position($0, in: clip) }
        return KeyframeTrack.destinations(times, in: clip, rate: rate)
    }

    private func row(_ time: Time, rate: FrameRate, current: Bool) -> some View {
        Button {
            guard !model.isDragging, KeyframeDragSession.isFocused(model, clip: clip.id),
                  model.project.clip(clip.id) == clip else { dismiss(); return }
            model.player.pause()
            model.editorSeek(time)
            dismiss()
        } label: {
            HStack(spacing: 12) {
                Image(systemName: current ? "diamond.fill" : "diamond")
                    .foregroundStyle(current ? Studio.gold : Studio.sky)
                Text(rate.timecode(time)).font(.subheadline.monospacedDigit())
                Spacer()
                if current { Text("Playhead").font(.caption).foregroundStyle(Studio.gold) }
                Image(systemName: "arrow.right").foregroundStyle(Studio.muted)
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .background(Studio.gold.opacity(current ? 0.1 : 0), in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .accessibilityIdentifier("keyframe.jump.\(time.flicks)")
        .accessibilityAddTraits(current ? .isSelected : [])
    }
}

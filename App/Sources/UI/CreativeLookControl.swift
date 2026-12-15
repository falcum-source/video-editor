import Combine
import EditorCore
import SwiftUI

enum LookPalette {
    static let card = Color(red: 35 / 255, green: 39 / 255, blue: 50 / 255)
    static let secondary = Color(red: 0.67, green: 0.72, blue: 0.80)
    static let accent = Color(red: 0.60, green: 0.82, blue: 1)
}

struct CreativeLookControl: View {
    @ObservedObject var model: EditorModel
    let clip: Clip
    let controls: Bool
    let revealControls: () -> Void
    @State private var browsing = false
    @State private var applied = false

    var body: some View {
        let look = clip.color.lut
        HStack(spacing: 0) {
            Button {
                model.player.pause()
                browsing = true
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "camera.filters").foregroundStyle(LookPalette.accent)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Looks (LUTs)").font(.footnote.weight(.semibold))
                        if let look {
                            Text(look.name).font(.caption).lineLimit(1).foregroundStyle(LookPalette.secondary)
                        }
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").font(.caption)
                }
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
            }
            .accessibilityLabel("Browse looks")
            .accessibilityValue(look?.name ?? "None")
            if controls, look != nil {
                Button {
                    model.player.pause()
                    model.setLUT(nil)
                } label: {
                    Image(systemName: "xmark.circle").frame(width: 44, height: 44)
                }
                .accessibilityLabel("Remove look")
            }
        }
        .buttonStyle(.plain)
        .padding(.leading, 8)
        .padding(.trailing, controls && look != nil ? 0 : 8)
        .background(LookPalette.card, in: RoundedRectangle(cornerRadius: 5))
        .sheet(isPresented: $browsing, onDismiss: {
            if applied && !controls { revealControls() }
            applied = false
        }) {
            LookBrowser(model: model, clipID: clip.id) {
                applied = true
                browsing = false
            }
        }
        if controls, let look {
            LookIntensity(model: model, player: model.player, clip: clip, look: look)
            Divider()
        }
    }
}

private struct LookIntensity: View {
    let model: EditorModel
    let player: PlayerEngine
    let clip: Clip
    let look: LUTReference
    @State private var dragging = false
    @State private var displayedFrame: Time?

    var body: some View {
        let rate = model.project.settings.frameRate
        let time = displayedFrame ?? rate.snap(player.time)
        let amount = look.intensity(at: clip.sourceTime(at: time))
        let reading = amount.formatted(.percent.precision(.fractionLength(0)))
        let animated = !look.intensityKeyframes.isEmpty
        // An unanimated control needs only the clip boundaries for keyframe availability.
        let start = clip.start, end = clip.end
        let frames = player.clock.$time.map { stamp -> Time in
            let frame = rate.snap(stamp)
            if frame < start { return start - rate.frame }
            if frame > end { return end + rate.frame }
            return animated ? frame : start
        }.removeDuplicates()
        let outside = !(clip.start...clip.end).contains(time)
        VStack(spacing: 0) {
            LabeledContent("Intensity", value: reading).font(.footnote.monospacedDigit())
            Slider(value: Binding(get: { amount }, set: { value in
                guard model.selection == clip.id else { return }
                model.setLUTIntensity(value)
            }), in: 0...1, step: 0.01) { editing in
                if editing {
                    player.pause()
                    dragging = true
                    model.beginDrag()
                } else {
                    finish()
                }
            }
            .frame(minHeight: 44)
            .disabled(outside && animated)
            .accessibilityLabel("Look intensity")
            .accessibilityValue(reading)
            KeyframeControls(model: model, player: player, clip: clip, track: .lookIntensity, name: "Look intensity")
            if outside {
                Button("Go to clip") {
                    player.pause()
                    model.editorSeek(clip.start)
                }
                .frame(minHeight: 44)
            }
        }
        .tint(LookPalette.accent)
        .onReceive(frames) { frame in
            if displayedFrame != frame { displayedFrame = frame }
        }
        .onDisappear { finish() }
    }

    private func finish() {
        guard dragging else { return }
        dragging = false
        model.endDrag("Look intensity")
    }
}

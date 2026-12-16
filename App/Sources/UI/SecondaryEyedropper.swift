import EditorCore
import SwiftUI

struct SecondaryEyedropper: View {
    @ObservedObject var model: EditorModel
    let clip: Clip
    let index: Int
    private struct Target: Equatable {
        let clip: Clip
        let index: Int
        let path: [UUID]
        let file: String?
    }
    private var target: Target {
        Target(clip: clip, index: index, path: model.timelinePath, file: model.project.mediaItem(clip.mediaID)?.fileName)
    }
    @State private var playhead: Time?
    @State private var sample: (pixels: FramePixels, image: CGImage, target: Target)?
    @State private var hint: String?
    @State private var stroke: [CGPoint] = []
    @GestureState private var drawing = false

    var body: some View {
        Button {
            if playhead == nil {
                model.player.pause()
                playhead = model.player.time
            } else {
                reset()
            }
        } label: {
            Label(playhead == nil ? "Pick colour" : "Cancel eyedropper",
                  systemImage: playhead == nil ? "eyedropper" : "xmark")
                .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.plain)
        if let sampledTime = playhead {
            let onClip = clip.range.contains(sampledTime)
            let time = onClip ? sampledTime : clip.start + clip.duration.scaled(by: 0.5)
            VStack(spacing: 4) {
                if let sample, sample.target == target {
                    Image(decorative: sample.image, scale: 1)
                        .resizable().aspectRatio(contentMode: .fit)
                        .overlay { samplingGesture(sample.pixels) }
                        .frame(maxHeight: 200)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Pick centre colour")
                        .accessibilityIdentifier("grade.sample.frame")
                        .accessibilityAddTraits(.isButton)
                        .accessibilityAction { pick(sample.pixels, along: [SIMD2(0.5, 0.5)]) }
                } else if hint == nil {
                    ProgressView("Reading frame…")
                }
                Text(hint ?? instructions(onClip: onClip))
                    .font(.caption).foregroundStyle(.secondary)
            }
            .task(id: time) { await load(at: time) }
            .onChange(of: target) { _, _ in reset() }
        }
    }

    private func instructions(onClip: Bool) -> String {
        let frame = onClip ? "Tap or drag" : "Tap or drag on the middle frame"
        return index == 0 ? "\(frame) to sample before HSL." : "\(frame) to sample before correction \(index + 1)."
    }

    private func reset() {
        playhead = nil
        stroke = []
        sample = nil
        hint = nil
    }

    private func samplingGesture(_ pixels: FramePixels) -> some View {
        GeometryReader { proxy in
            Path { path in path.addLines(stroke) }
                .stroke(.white, lineWidth: 2)
                .shadow(radius: 1)
                .frame(width: proxy.size.width, height: proxy.size.height)
                .clipped()
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0)
                    .updating($drawing) { _, active, _ in active = true }
                    .onChanged { value in
                        if stroke.count < 512 { stroke.append(value.location) }
                    }
                    .onEnded { value in
                        let points = (stroke + [value.location]).map {
                            SIMD2(Double($0.x / proxy.size.width), Double($0.y / proxy.size.height))
                        }
                        stroke = []
                        pick(pixels, along: points)
                    })
                .onChange(of: drawing) { _, active in
                    if !active { stroke = [] }
                }
        }
    }

    @MainActor private func load(at time: Time) async {
        let request = target
        let frame = await model.secondaryFrame(of: clip, at: time, before: index)
        guard !Task.isCancelled, request == target else { return }
        sample = frame.map { ($0.pixels, $0.image, request) }
        if frame == nil {
            hint = "Frame unavailable. Move the playhead and reopen the eyedropper."
        }
    }

    private func pick(_ pixels: FramePixels, along points: [SIMD2<Double>]) {
        guard sample?.target == target, model.selection == clip.id, model.project.clip(clip.id) == clip,
              !model.isGone, !model.isDragging else { return }
        guard let grade = SecondarySample.pickedGrade(clip.color.grade, index: index, in: pixels, along: points) else {
            hint = "Tap a visible colour."
            return
        }
        guard model.adjustGrade("Pick HSL colour", { $0 = grade }) else {
            hint = "Unlock the track to pick a colour."
            return
        }
        reset()
    }
}

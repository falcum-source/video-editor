import EditorCore
import SwiftUI

struct MaskTreatment: View {
    let model: EditorModel
    let clipID: UUID
    let mask: EditorCore.Mask
    @State private var sliding = false

    var body: some View {
        Menu {
            ForEach(MaskMode.allCases, id: \.self) { mode in
                Button(mode.title) {
                    update("Mask treatment") { $0.mode = mode }
                }
            }
        } label: {
            LabeledContent("Treatment", value: mask.mode.title)
                .frame(minHeight: 44).contentShape(Rectangle())
        }
        .accessibilityLabel("Mask treatment")
        .accessibilityValue(mask.mode.title)
        if mask.mode != .cut {
            MaskStrength(amount: Binding(
                get: { mask.amount },
                set: { amount in update("Mask strength") { $0.amount = amount } }
            ), edit: drag)
            .onDisappear { drag(false) }
        }
    }

    private func update(_ name: String, _ apply: (inout EditorCore.Mask) -> Void) {
        guard model.selection == clipID, !model.isDragging || sliding else { return }
        model.edit(name) { try $0.updateMask(mask.id, in: clipID, apply) }
    }

    private func drag(_ active: Bool) {
        guard active != sliding, !active || !model.isDragging else { return }
        sliding = active
        if active {
            model.player.pause()
            model.beginDrag()
        } else {
            model.endDrag("Mask strength")
        }
    }
}

private struct MaskStrength: View {
    @Binding var amount: Double
    var edit: (Bool) -> Void = { _ in }

    var body: some View {
        let value = "\(Int(amount.rounded())) px"
        VStack(spacing: 0) {
            LabeledContent("Strength", value: value).monospacedDigit()
            Slider(value: $amount, in: EditorCore.Mask.amountRange, step: 1, onEditingChanged: edit)
                .frame(minHeight: 44)
                .accessibilityLabel("Mask strength")
                .accessibilityValue(value)
        }
    }
}

/// A selected mask follows the object under the playhead. Without a mask,
/// Vision scans the clip and creates one editable mask per detected path.
struct MaskAnalysisButton: View {
    let model: EditorModel
    let clip: Clip
    let mask: EditorCore.Mask?
    @ObservedObject var progress: AnalysisProgress
    @Environment(\.dynamicTypeSize) private var textSize
    @State private var showing = false
    @State private var running = false
    @State private var cancelling = false
    @State private var followSize = true
    @State private var backwards = true
    @State private var mode = MaskMode.blur
    @State private var amount = EditorCore.Mask.defaultAmount

    private var title: String { mask == nil ? "Blur faces" : "Track mask" }

    private var ready: Bool {
        !running && !progress.isRunning && !model.isDragging && model.isOpen && model.selection == clip.id
            && !model.isImporting && !model.isRecordingVoiceOver && !model.exporter.isExporting
            && model.project.mediaItem(clip.mediaID)?.fileName.isEmpty == false
    }

    private var matches: Bool {
        running && progress.kind == (mask == nil ? AnalysisKind.faces : .track) && progress.clipID == clip.id
    }

    var body: some View {
        Button {
            model.player.pause()
            guard mask == nil || clip.range.contains(model.player.time) else {
                model.message = "Move the playhead inside this clip before tracking."
                return
            }
            showing = true
        } label: {
            Label(title, systemImage: mask == nil ? "face.dashed" : "viewfinder")
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(Studio.sky.opacity(0.13), in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
        }
        .disabled(!ready)
        .popover(isPresented: $showing) {
            panel
                .frame(idealWidth: 350, idealHeight: 364)
                .presentationCompactAdaptation(.sheet)
                .presentationDetents(textSize.isAccessibilitySize ? [.large] : [.height(364), .large])
                .presentationBackground(Studio.panel)
                .preferredColorScheme(.dark)
                .interactiveDismissDisabled(running)
        }
    }

    private var panel: some View {
        VStack(spacing: 0) {
            HStack {
                Text(title).font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                Button("Close") { showing = false }
                    .frame(minWidth: 44, minHeight: 44)
                    .disabled(running)
            }
            Divider()
            if running {
                Spacer()
                ProgressView(mask == nil ? "Finding faces" : "Tracking mask", value: matches ? progress.fraction : 0)
                Button(cancelling ? "Cancelling…" : "Cancel tracking", role: .cancel) {
                    guard matches, !cancelling else { return }
                    cancelling = true
                    model.cancelAnalysis()
                }
                .frame(minHeight: 44)
                .disabled(!matches || cancelling)
                Spacer()
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        if let mask {
                            tracking(mask)
                        } else {
                            faceOptions
                        }
                        Text("Review every frame before sharing. Tracking can miss a face or lose the subject. Undo reverses this scan in one step.")
                            .foregroundStyle(Studio.gold)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.vertical, 8)
                }
                Button(action: start) {
                    Text(mask == nil ? "Find and cover faces" : "Start tracking")
                        .fontWeight(.semibold)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .foregroundStyle(Studio.canvas)
                        .background(Studio.sky, in: RoundedRectangle(cornerRadius: 8))
                }
                .disabled(!ready)
            }
        }
        .font(.footnote)
        .buttonStyle(.plain)
        .tint(Studio.sky)
        .padding(.horizontal, 14)
        .padding(.bottom, 12)
    }

    private var faceOptions: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                ForEach([MaskMode.blur, .pixelate], id: \.self) { style in
                    Button { mode = style } label: {
                        Text(style.title)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .background(mode == style ? Studio.sky.opacity(0.2) : Studio.card, in: RoundedRectangle(cornerRadius: 7))
                    }
                    .accessibilityAddTraits(mode == style ? .isSelected : [])
                }
            }
            MaskStrength(amount: $amount)
            Text("Scan this clip on device. Each detected face gets an editable mask. Existing masks stay in place.")
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private func tracking(_ mask: EditorCore.Mask) -> some View {
        Text("Follow the subject from the playhead through later source frames. Stabilise first if needed.")
        Toggle("Include earlier source frames", isOn: $backwards).frame(minHeight: 44)
        Toggle("Follow size", isOn: $followSize).frame(minHeight: 44)
        if mask.centerX.isAnimated || mask.centerY.isAnimated || (followSize && (mask.width.isAnimated || mask.height.isAnimated)) {
            Text(followSize ? "Tracking replaces position and size keyframes in the tracked range."
                            : "Tracking replaces position keyframes in the tracked range.")
                .foregroundStyle(Studio.gold)
        }
    }

    private func start() {
        guard ready else { return }
        let time = model.player.time
        running = true
        cancelling = false
        Task { @MainActor in
            defer { running = false; showing = false }
            guard !progress.isRunning, !model.isDragging, model.selection == clip.id,
                  model.project.clip(clip.id) == clip else { return }
            if let mask {
                await model.trackMask(clipID: clip.id, maskID: mask.id, from: time, backwards: backwards, followSize: followSize)
            } else {
                await model.blurFaces(clipID: clip.id, mode: mode, amount: amount)
            }
        }
    }
}

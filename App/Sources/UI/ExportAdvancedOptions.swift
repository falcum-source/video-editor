import EditorCore
import SwiftUI

struct ExportAdvancedOptions: View {
    @Binding var draft: ExportDraft
    let codecs: [ExportCodec]
    @FocusState private var editing: String?

    var body: some View {
        Picker("Codec", selection: $draft.codec) {
            ForEach(codecs) { Text($0.title).tag($0) }
        }
        .frame(minHeight: 44)
        .toolbar {
            ToolbarItem(placement: .keyboard) {
                Button("Done") { editing = nil }.frame(minHeight: 44)
            }
        }
        Picker("Dynamic range", selection: $draft.dynamicRange) {
            ForEach(ExportDynamicRange.allCases) { Text($0.title).tag($0) }
        }.frame(minHeight: 44)
        Picker("Resolution", selection: $draft.resolution) {
            ForEach(ExportResolution.named, id: \.self) { Text($0.title).tag(Optional($0)) }
            Text("Custom").tag(nil as ExportResolution?)
        }
        .frame(minHeight: 44)
        if draft.resolution == nil {
            numericField("Width in pixels", value: $draft.width)
            numericField("Height in pixels", value: $draft.height)
            note("A different shape reframes clips using their fit settings.")
        }
        Picker("Frame rate", selection: $draft.frameRate) {
            ForEach(ExportFrameRate.allCases) { Text($0.title).tag($0) }
        }
        .frame(minHeight: 44)
        if draft.codec.hasBitrate {
            Toggle("Limit file size", isOn: $draft.capEnabled).frame(minHeight: 44)
            if draft.capEnabled {
                numericField("Target MB", value: $draft.capMB, decimal: true)
                Toggle("Lower resolution if needed", isOn: $draft.lowerResolution).frame(minHeight: 44)
                note("The estimate uses the selected duration. Add to queue for a second pass if the first file is too large.")
            }
            Picker("Bitrate", selection: $draft.quality) {
                ForEach(ExportQuality.allCases) { Text("Auto · \($0.title)").tag(Optional($0)) }
                Text("Custom").tag(nil as ExportQuality?)
            }
            .frame(minHeight: 44)
            if draft.quality == nil {
                numericField("Mbps", value: $draft.mbps, decimal: true)
            }
            Picker("Keyframe interval", selection: $draft.keyframeInterval) {
                Text("Automatic").tag(0.0)
                ForEach([0.5, 1, 2, 4], id: \.self) { seconds in
                    Text("\(seconds.formatted()) s").tag(seconds)
                }
            }
            .frame(minHeight: 44)
        }
        Picker("Audio", selection: $draft.audio) {
            Text(ExportAudio.none.title).tag(ExportAudio.none)
            ForEach(AACBitrate.allCases) { rate in
                Text(ExportAudio.aac(rate).title).tag(ExportAudio.aac(rate))
            }
            Text(ExportAudio.pcm.title).tag(ExportAudio.pcm)
        }
        .frame(minHeight: 44)
        if draft.audio != .none {
            Picker("Loudness", selection: $draft.loudness) {
                Text("As mixed").tag(nil as LoudnessTarget?)
                ForEach(LoudnessTarget.presets, id: \.self) { Text($0.title).tag(Optional($0)) }
            }.frame(minHeight: 44)
        }
        if draft.needsMOV {
            LabeledContent("File type", value: ExportFileType.mov.title)
            note("This codec or audio format requires MOV.")
        } else {
            Picker("File type", selection: $draft.fileType) {
                ForEach(ExportFileType.allCases) { Text($0.title).tag($0) }
            }
            .frame(minHeight: 44)
        }
    }

    private func numericField(_ caption: String, value: Binding<String>, decimal: Bool = false) -> some View {
        LabeledContent(caption) {
            TextField(caption, text: value)
                .focused($editing, equals: caption)
                .keyboardType(decimal ? .decimalPad : .numberPad)
                .multilineTextAlignment(.trailing)
                .monospacedDigit()
                .accessibilityLabel(caption)
                .frame(minWidth: 80, minHeight: 44)
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.footnote).foregroundStyle(.secondary)
    }
}

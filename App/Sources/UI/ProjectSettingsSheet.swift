import EditorCore
import SwiftUI

struct ProjectSettingsSheet: View {
    private struct Canvas: Hashable {
        let width: Int
        let height: Int

        init(_ settings: ProjectSettings) {
            width = settings.width
            height = settings.height
        }

        var label: String { "\(width) × \(height)" }
    }

    let model: EditorModel
    @Environment(\.dismiss) private var dismiss
    @State private var canvas: Canvas
    @State private var rate: FrameRate
    @State private var audioLayout: AudioStreamLayout
    @State private var failed = false

    init(model: EditorModel) {
        self.model = model
        _audioLayout = State(initialValue: model.audioStreamLayout)
        _canvas = State(initialValue: Canvas(model.project.settings))
        _rate = State(initialValue: model.project.settings.frameRate)
    }

    private var sizes: [Canvas] {
        let current = Canvas(model.project.settings)
        let presets = CanvasShape.allCases.flatMap { shape in
            [false, true].map { Canvas(shape.settings(highResolution: $0, rate: rate)) }
        }
        // Keep the original media dimensions available even if they aren't a preset.
        return presets.contains(current) ? presets : [current] + presets
    }

    var body: some View {
        let settings = model.project.settings
        let rates = FrameRate.standard.contains(settings.frameRate)
            ? FrameRate.standard : [settings.frameRate] + FrameRate.standard
        NavigationStack {
            Form {
                Section {
                    Picker("Canvas", selection: $canvas) {
                        ForEach(sizes, id: \.self) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.menu)
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("project.canvas")
                    Picker("Frame rate", selection: $rate) {
                        ForEach(rates, id: \.self) { value in
                            Text("\(value.framesPerSecond.formatted(.number.precision(.fractionLength(0...3)))) fps")
                                .tag(value)
                        }
                    }
                    .pickerStyle(.menu)
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("project.rate")
                } header: {
                    Text(model.project.name)
                } footer: {
                    Text("Changing the frame rate moves clips and markers to the nearest frame. You can undo both settings together.")
                }
                Section {
                    Picker("Add audio as", selection: $audioLayout) {
                        Text("Separate tracks").tag(AudioStreamLayout.separate)
                        Text("One merged clip").tag(AudioStreamLayout.merged)
                    }
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("project.streamLayout")
                } header: {
                    Text("Files with multiple audio tracks")
                } footer: {
                    Text("Applies to new clips. Existing clips stay as they are.")
                }
                if failed { Text("Couldn’t change project settings.").foregroundStyle(.red) }
            }
            .navigationTitle("Project settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.frame(minHeight: 44)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") {
                        let canvasChanged = canvas != Canvas(settings) || rate != settings.frameRate
                        let applied = !canvasChanged || model.setProjectSettings(
                            width: canvas.width, height: canvas.height, frameRate: rate)
                        if applied && (audioLayout == model.audioStreamLayout || model.setAudioStreamLayout(audioLayout)) {
                            dismiss()
                        } else {
                            failed = true
                        }
                    }
                    .frame(minHeight: 44)
                    .disabled(canvas == Canvas(settings) && rate == settings.frameRate && audioLayout == model.audioStreamLayout)
                }
            }
        }
    }
}

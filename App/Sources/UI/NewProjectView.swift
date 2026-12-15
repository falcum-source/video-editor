import EditorCore
import SwiftUI

enum CanvasShape: String, CaseIterable {
    case landscape = "16:9", portrait = "9:16", square = "1:1", feed = "4:5"

    func settings(highResolution: Bool, rate: FrameRate) -> ProjectSettings {
        let size: (Int, Int)
        switch self {
        case .landscape: size = (1920, 1080)
        case .portrait: size = (1080, 1920)
        case .square: size = (1080, 1080)
        case .feed: size = (1080, 1350)
        }
        let factor = highResolution ? 2 : 1
        return ProjectSettings(width: size.0 * factor, height: size.1 * factor, frameRate: rate)
    }
}

struct NewProjectView: View {
    let create: (String, ProjectSettings) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var shape = CanvasShape.landscape
    @State private var rate = FrameRate.fps30
    @State private var matchSize = true
    @State private var defaultFit = FitMode.fit
    @State private var highResolution = false
    @State private var problem: String?

    private var settings: ProjectSettings {
        var result = matchSize ? ProjectSettings(frameRate: rate)
            : shape.settings(highResolution: highResolution, rate: rate)
        result.sizeChosen = !matchSize
        result.defaultFit = defaultFit
        return result
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField("Project name", text: $name).frame(minHeight: 44)
                Section {
                    Toggle("Match first video size", isOn: $matchSize)
                        .frame(minHeight: 44)
                    if !matchSize {
                        Picker("Shape", selection: $shape) {
                            ForEach(CanvasShape.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                        }
                        Picker("Resolution", selection: $highResolution) {
                            Text("1080p").tag(false)
                            Text("4K").tag(true)
                        }
                        LabeledContent("Canvas", value: "\(settings.width) × \(settings.height)")
                    }
                    Picker("Fit for new clips", selection: $defaultFit) {
                        ForEach(FitMode.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    Picker("Starting frame rate", selection: $rate) {
                        ForEach(FrameRate.standard, id: \.self) { value in
                            Text("\(value.framesPerSecond.formatted(.number.precision(.fractionLength(0...3)))) fps")
                                .tag(value)
                        }
                    }
                } header: {
                    Text("Picture")
                } footer: {
                    Text("If you start with a video, the project uses its frame rate. Fit controls how new clips cover the canvas.")
                }
                if let problem { Text(problem).foregroundStyle(.red) }
            }
            .navigationTitle("New Project")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create") {
                        do { try create(name, settings) }
                        catch { problem = error.localizedDescription }
                    }
                }
            }
        }
    }
}

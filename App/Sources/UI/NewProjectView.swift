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
    @State private var highResolution = false
    @State private var problem: String?

    private let rates: [FrameRate] = [.ntsc24, .fps24, .fps25, .ntsc30, .fps30, .fps50, .ntsc60, .fps60]

    var body: some View {
        let settings = shape.settings(highResolution: highResolution, rate: rate)
        NavigationStack {
            Form {
                TextField("Project name", text: $name).frame(minHeight: 44)
                Section("Picture") {
                    Picker("Shape", selection: $shape) {
                        ForEach(CanvasShape.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    Picker("Resolution", selection: $highResolution) {
                        Text("1080p").tag(false)
                        Text("4K").tag(true)
                    }
                    LabeledContent("Canvas", value: "\(settings.width) × \(settings.height)")
                    Picker("Frame rate", selection: $rate) {
                        ForEach(rates, id: \.self) { value in
                            Text("\(value.framesPerSecond.formatted(.number.precision(.fractionLength(0...3)))) fps")
                                .tag(value)
                        }
                    }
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

import Combine
import EditorCore
import Observation
import SwiftUI

/// Comparing an original without masks is an explicit choice for one
/// recording. Do not carry that choice to a new selection or playback.
@Observable
final class ProgramComparison {
    struct Selection: Equatable {
        let project: UUID
        let clip: UUID
        let media: UUID
        let revision: MediaFileIdentity
        let path: [UUID]
        var source: ComparisonSource
        var mode: ProgramComparisonMode

        func matches(_ request: ComparisonRequest) -> Bool {
            project == request.projectID && clip == request.clip.id && media == request.item.id && revision == request.revision &&
                path == request.path && source == request.source
        }
    }

    private(set) var choice: Selection?
    var share: CGFloat = 0.5

    func show(_ mode: ProgramComparisonMode, request: ComparisonRequest) {
        if choice?.matches(request) != true { share = 0.5 }
        choice = Selection(project: request.projectID, clip: request.clip.id, media: request.item.id, revision: request.revision,
                           path: request.path, source: request.source, mode: mode)
    }

    /// A menu may outlive a relink. A layout change alone must never
    /// grant permission to view a different recording without its masks.
    func canReuse(_ request: ComparisonRequest) -> Bool {
        request.source == .withoutColour || choice?.matches(request) == true
    }

    func close() {
        choice = nil
        share = 0.5
    }
}

struct ProgramComparisonMenu: View {
    let model: EditorModel
    let inspection: ProgramInspection
    var nested = false
    private var comparison: ProgramComparison { inspection.comparison }

    var body: some View {
        let choice = comparison.choice
        Menu {
            Section("Compare selected clip") {
                Button("Off") { comparison.close() }
                ForEach(ProgramComparisonMode.allCases, id: \.self) { mode in
                    Button {
                        show(mode)
                    } label: {
                        if choice?.mode == mode { Label(mode.rawValue, systemImage: "checkmark") }
                        else { Text(mode.rawValue) }
                    }
                    .accessibilityIdentifier("program.compare." + mode.rawValue)
                }
            }
            Section {
                Button {
                    show(choice?.mode ?? .split, source: .withoutColour)
                } label: {
                    if choice?.source == .withoutColour { Label("Without colour", systemImage: "checkmark") }
                    else { Text("Without colour") }
                }
                Button {
                    show(choice?.mode ?? .split, source: .original)
                } label: {
                    if choice?.source == .original { Label("Original file (no masks)", systemImage: "checkmark") }
                    else { Text("Original file (no masks)") }
                }
            } header: {
                Text("Before")
            } footer: {
                Text("Pause on a selected picture. Before shows that clip alone in SDR. Program shows the full edit.")
            }
        } label: {
            if nested {
                Label("Compare clip", systemImage: "rectangle.split.2x1")
            } else {
                WorkspaceIcon(symbol: "rectangle.split.2x1", pointSize: 16)
                    .foregroundStyle(choice == nil ? Studio.muted : Studio.sky)
                    .background(choice == nil ? .clear : Studio.sky.opacity(0.13), in: Rectangle().inset(by: 5))
            }
        }
        .menuOrder(.fixed)
        .accessibilityLabel("Compare clip")
        .accessibilityValue(choice?.mode.rawValue ?? "Off")
        .help("Compare a paused clip with the edit")
    }

    private func show(_ mode: ProgramComparisonMode, source: ComparisonSource? = nil) {
        let preferred = source ?? comparison.choice?.source ?? .withoutColour
        var current = model.comparisonRequest(source: preferred)
        if source == nil, let candidate = current, !comparison.canReuse(candidate) {
            current = model.comparisonRequest(source: .withoutColour)
        }
        guard let request = current else {
            comparison.close()
            model.message = "Pause on a selected video or photo to compare. For reversed video, wait for the copy to finish."
            return
        }
        inspection.set(.fit)
        comparison.show(mode, request: request)
    }
}

struct ComparisonPlate {
    let selection: ProgramComparison.Selection
    let image: CGImage?
    let problem: String?
    let comparison: ProgramComparison
}

/// Only an active comparison subscribes to seeks. Keep a single player
/// surface when opening, closing and changing the type of comparison.
struct ProgramMonitor<Surface: View, Handles: View>: View {
    @ObservedObject var model: EditorModel
    let view: ProgramInspection
    let pixels: CGSize
    let guides: Set<ProgramGuide>
    @ViewBuilder let surface: () -> Surface
    @ViewBuilder let handles: () -> Handles

    @State private var response: Response?
    @State private var cursor: Time?
    @Environment(\.scenePhase) private var phase

    private struct Response {
        let key: ComparisonRequest
        let image: CGImage?
        let problem: String?
        let watch: ComparisonSourceWatch?
    }

    var body: some View {
        let choice = view.comparison.choice
        let key = request(choice, cursor: cursor)
        let plate = choice.map { selection in
            let result = key == response?.key && response?.watch?.isCurrent != false ? response : nil
            return ComparisonPlate(selection: selection, image: result?.image,
                                   problem: key == nil ? "Pause on the selected picture." : result?.problem,
                                   comparison: view.comparison)
        }
        ProgramPicture(view: view, pixels: pixels, guides: guides, plate: plate, surface: surface, handles: handles)
            .overlay {
                if choice != nil {
                    Color.clear.allowsHitTesting(false)
                        .onReceive(model.player.clock.$time.removeDuplicates()) { cursor = $0 }
                        .onReceive(model.player.$isPlaying) { if $0 { endComparison() } }
                }
            }
            .task(id: key) { await render(key) }
            .onChange(of: response?.watch?.isCurrent) { _, current in
                if current == false {
                    endComparison()
                    model.message = ComparisonError.sourceChanged.localizedDescription
                }
            }
            .onChange(of: model.selection) { _, _ in endComparison() }
            .onChange(of: model.timelinePath) { _, _ in endComparison() }
            .onChange(of: phase) { _, phase in if phase != .active { endComparison() } }
            .onDisappear { endComparison() }
    }

    private func request(_ choice: ProgramComparison.Selection?, cursor: Time?) -> ComparisonRequest? {
        guard phase == .active, let choice, let request = model.comparisonRequest(source: choice.source),
              choice.matches(request), cursor == nil || cursor == model.player.time else { return nil }
        return request
    }

    private func endComparison() {
        if view.comparison.choice != nil { view.comparison.close() }
        response = nil
        cursor = nil
    }

    @MainActor
    private func render(_ request: ComparisonRequest?) async {
        guard !Task.isCancelled else { return }
        response = nil
        guard let request else { return }
        do {
            // Let a continuous scrub pass without opening one decoder per frame.
            try await Task.sleep(nanoseconds: 90_000_000)
            let watch = try await request.watchSource()
            let image = try await model.comparisonStill(request)
            guard watch.isCurrent else { throw ComparisonError.sourceChanged }
            guard !Task.isCancelled, view.comparison.choice?.matches(request) == true else { return }
            response = Response(key: request, image: image, problem: nil, watch: watch)
        } catch {
            guard !Task.isCancelled, view.comparison.choice?.matches(request) == true else { return }
            if case ComparisonError.sourceChanged = error {
                endComparison()
                model.message = ComparisonError.sourceChanged.localizedDescription
            } else {
                response = Response(key: request, image: nil, problem: "Comparison unavailable. Check the source.", watch: nil)
            }
        }
    }
}

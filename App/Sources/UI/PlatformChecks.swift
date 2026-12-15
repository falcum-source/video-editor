import EditorCore
import SwiftUI

struct PlatformChecks: View {
    @ObservedObject var model: EditorModel
    let preset: PlatformPreset
    let settings: ExportSettings
    @State private var warnings: [SafeZoneWarning]?
    @State private var expanded = false

    private struct Request: Equatable {
        let project: Project
        let platform: SocialPlatform
        let settings: ExportSettings
    }

    var body: some View {
        let request = Request(project: model.rootProject, platform: preset.platform, settings: settings)
        let zones = model.safeZones(for: preset.platform, settings: settings)
        let canvas = request.project.settings
        let size = settings.resolution.size(projectWidth: canvas.width, projectHeight: canvas.height)
        Section("Site checks") {
            if !preset.note.isEmpty { Text(preset.note).font(.footnote).foregroundStyle(.secondary) }
            ForEach(model.platformWarnings(preset, settings: settings), id: \.self) { issue in
                Label(issue.message, systemImage: issue.isBlocking ? "exclamationmark.triangle" : "info.circle")
                    .font(.footnote).foregroundStyle(issue.isBlocking ? Color.orange : Color.secondary)
            }
            DisclosureGroup(isExpanded: $expanded) {
                Canvas { context, bounds in
                    func rect(_ box: NormalizedRect) -> CGRect {
                        CGRect(x: bounds.width * box.x, y: bounds.height * box.y,
                               width: bounds.width * box.width, height: bounds.height * box.height)
                    }
                    for area in zones.covered {
                        context.fill(Path(rect(area.rect)), with: .color(.orange.opacity(0.42)))
                    }
                    context.stroke(Path(rect(zones.actionSafe)), with: .color(.white.opacity(0.5)),
                                   style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                    context.stroke(Path(rect(zones.titleSafe)), with: .color(Studio.sky), lineWidth: 1.5)
                }
                .aspectRatio(CGFloat(size.width) / CGFloat(max(1, size.height)), contentMode: .fit)
                .background(Color.black, in: RoundedRectangle(cornerRadius: 5))
                .frame(maxWidth: .infinity, maxHeight: 235)
                .accessibilityHidden(true)
                Text("Keep titles inside blue and action inside the dotted line. Orange marks areas covered by the app.")
                    .font(.footnote)
                ForEach(zones.covered) { Text($0.title).font(.caption).foregroundStyle(.orange) }
                if let warnings {
                    if warnings.isEmpty {
                        Label("No text conflicts found", systemImage: "checkmark.circle").font(.footnote)
                    }
                    ForEach(Array(warnings.enumerated()), id: \.offset) { _, issue in
                        Label(issue.message, systemImage: "exclamationmark.triangle").font(.footnote)
                    }
                } else { ProgressView("Checking titles…") }
            } label: {
                Label("Safe zones", systemImage: "viewfinder").frame(minHeight: 44)
            }
            .task(id: request) {
                warnings = nil
                let result = await Task.detached(priority: .utility) {
                    request.project.safeZoneWarnings(for: request.platform, settings: request.settings)
                }.value
                guard !Task.isCancelled else { return }
                warnings = result
                if !result.isEmpty { expanded = true }
            }
        }
    }
}

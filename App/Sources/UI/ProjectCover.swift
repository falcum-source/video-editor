import EditorCore
import SwiftUI

struct ProjectCover: View {
    let model: EditorModel
    let project: ProjectSummary
    @Environment(\.scenePhase) private var phase
    @State private var picture: UIImage?
    private struct Request: Equatable {
        let project: ProjectSummary
        let active: Bool
    }

    var body: some View {
        Color.black.opacity(0.55)
            .overlay {
                if phase == .active, let picture {
                    Image(uiImage: picture).resizable().scaledToFill()
                } else {
                    Image(systemName: project.clipCount == 0 ? "film" : "rectangle.stack")
                        .font(.largeTitle).foregroundStyle(.secondary)
                }
            }
            .clipped()
            .accessibilityHidden(true)
            .task(id: Request(project: project, active: phase == .active)) {
                picture = nil
                guard phase == .active else { return }
                let image = await model.projectThumbnail(project.id, size: CGSize(width: 300, height: 110))
                guard !Task.isCancelled else { return }
                picture = image
            }
    }
}

// Done in the engine: EditorModel+ProjectHome.swift (dates from the store's summaries, copies with their media,
// pictures of closed projects too).
protocol ProjectHomeSupport {
    @MainActor func duplicateProject(_ id: UUID) async throws -> Project
    @MainActor func projectModifiedDate(_ id: UUID) -> Date?
    @MainActor func projectThumbnail(_ id: UUID, size: CGSize) async -> UIImage?
}

extension EditorModel: ProjectHomeSupport {}

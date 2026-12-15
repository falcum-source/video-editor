import EditorCore
import SwiftUI

struct ProjectCover: View {
    let model: EditorModel
    let project: Project
    @State private var picture: UIImage?

    var body: some View {
        Color.black.opacity(0.55)
            .overlay {
                if let picture {
                    Image(uiImage: picture).resizable().scaledToFill()
                } else {
                    Image(systemName: project.isEmpty ? "film" : "rectangle.stack")
                        .font(.largeTitle).foregroundStyle(.secondary)
                }
            }
            .clipped()
            .accessibilityHidden(true)
            .task(id: project) {
                let image = await model.projectThumbnail(project.id, size: CGSize(width: 600, height: 330))
                guard !Task.isCancelled else { return }
                picture = image
            }
    }
}

// NEEDS ENGINE: remove these defaults once the store reports dates, supplies artwork
// for closed projects and can duplicate media independently of the original.
protocol ProjectHomeSupport {
    @MainActor func duplicateProject(_ id: UUID) async throws -> Project
    @MainActor func projectModifiedDate(_ id: UUID) -> Date?
    @MainActor func projectThumbnail(_ id: UUID, size: CGSize) async -> UIImage?
}

extension EditorModel: ProjectHomeSupport {}

extension ProjectHomeSupport where Self: EditorModel {
    @MainActor func projectModifiedDate(_ id: UUID) -> Date? { nil }

    @MainActor func duplicateProject(_ id: UUID) async throws -> Project {
        throw ProjectCopyUnavailable()
    }

    @MainActor func projectThumbnail(_ id: UUID, size: CGSize) async -> UIImage? {
        guard id == project.id else { return nil }
        for track in project.tracks where track.kind == .video && !track.hidden {
            guard let clip = track.clips.first, let item = project.mediaItem(clip.mediaID),
                  item.kind == .video || item.kind == .image else { continue }
            return await withCheckedContinuation { result in
                timelineThumbnail(for: item, at: clip.sourceStart) { result.resume(returning: $0) }
            }
        }
        return nil
    }
}

private struct ProjectCopyUnavailable: LocalizedError {
    var errorDescription: String? { "This version cannot copy project media yet." }
}

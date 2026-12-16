import SwiftUI

/// Keep the review with Export, without covering the editor on first open.
/// Closing Export lets the editor play the private original before consent.
struct ExportRecordingReview: View {
    let model: EditorModel
    @Binding var reviews: [RecordingReview]
    @State private var pending: RecordingReview?
    @State private var selected: UUID?
    @State private var error: String?

    var body: some View {
        Section {
            DisclosureGroup {
                Text("Only exports using these edits need a check. Close Export to play the timeline first.")
                    .font(.footnote).foregroundStyle(.secondary)
                ForEach(reviews) { row in
                    VStack(alignment: .leading, spacing: 5) {
                        Text(row.title).font(.subheadline.bold())
                        if !row.source.name.isEmpty && row.title != row.source.name {
                            Text(row.source.name).font(.caption).foregroundStyle(.secondary)
                        }
                        Text(row.reason).font(.footnote)
                        if !row.available {
                            Text(row.isAudio ? "Censored audio" : "Tracked masks").font(.caption)
                        }
                        if row.available {
                            if selected == row.id {
                                Text(row.isAudio
                                     ? "Check every mic for exposed speech in this recording."
                                     : "Check that the masks still cover the right areas throughout this recording.")
                                    .font(.footnote).foregroundStyle(.secondary)
                                HStack {
                                    Button { selected = nil } label: { Text("Cancel").frame(minHeight: 44) }
                                    Spacer()
                                    Button { pending = row } label: {
                                        Text(row.isAudio ? "I checked the audio" : "I checked the masks")
                                            .fontWeight(.semibold).frame(minHeight: 44)
                                    }
                                    .accessibilityIdentifier("export.review.confirm")
                                }
                                .frame(minHeight: 44)
                            } else {
                                Button { selected = row.id } label: {
                                    Text(row.isAudio ? "Review censored audio" : "Review tracked masks")
                                        .frame(minHeight: 44)
                                }
                            }
                        }
                    }
                    .buttonStyle(.borderless)
                    .padding(.vertical, 3)
                }
            } label: {
                Label("Check recordings (\(reviews.count))", systemImage: "exclamationmark.shield")
                    .frame(minHeight: 44)
            }
            .accessibilityIdentifier("export.review")
            if let error { Text(error).font(.footnote).foregroundStyle(.red) }
        }
        .disabled(pending != nil)
        .task(id: pending?.id) { @MainActor in
            guard let review = pending else { return }
            defer { pending = nil }
            do {
                try await model.confirmRecording(review)
                error = nil
            } catch is CancellationError {
                return
            } catch {
                self.error = (error as? ExportError)?.errorDescription ?? "Couldn’t save the review. Check free space and try again."
            }
            selected = nil
            let refreshed = await model.pendingRecordingReviews(review.scope)
            if !Task.isCancelled { reviews = refreshed }
        }
    }
}

extension View {
    /// Load on the screen itself so an initially empty section never needs
    /// to become visible before it can discover its first review.
    @MainActor
    func loadRecordingReviews(_ model: EditorModel, scope: RecordingReviewScope,
                              into rows: Binding<[RecordingReview]>) -> some View {
        modifier(RecordingReviewLoader(model: model, scope: scope, rows: rows))
    }
}

private struct RecordingReviewLoader: ViewModifier {
    let model: EditorModel
    let scope: RecordingReviewScope
    @Binding var rows: [RecordingReview]
    @Environment(\.scenePhase) private var phase

    func body(content: Content) -> some View {
        content.task(id: phase == .active ? scope : nil) { @MainActor in
            rows = []
            guard phase == .active else { return }
            await model.open()
            guard !Task.isCancelled else { return }
            let refreshed = await model.pendingRecordingReviews(scope)
            if !Task.isCancelled { rows = refreshed }
        }
    }
}

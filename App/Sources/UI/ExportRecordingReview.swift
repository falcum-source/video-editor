import SwiftUI

/// Keep the review with Export, without covering the editor on first open.
/// Closing Export lets the editor play the private original before consent.
struct ExportRecordingReview: View {
    let model: EditorModel
    @Binding var reviews: [RecordingReview]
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
                                    Button { confirm(row) } label: {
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
    }

    private func confirm(_ review: RecordingReview) {
        do {
            try model.confirmRecording(review)
            error = nil
        } catch {
            self.error = (error as? ExportError)?.errorDescription ?? "Couldn’t save the review. Check free space and try again."
        }
        refresh()
    }

    private func refresh() {
        selected = nil
        reviews = model.pendingRecordingReviews()
    }
}

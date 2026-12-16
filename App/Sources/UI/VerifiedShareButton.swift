import SwiftUI
import UIKit

/// Wait for the copy only after the user taps. SwiftUI cancels the task when
/// the row disappears. A sheet also supplies the presentation context on iPad.
struct VerifiedShareButton<Content: View>: View {
    let files: [PublishedFile]
    var saveCopy = false
    @ViewBuilder let label: () -> Content
    @State private var preparing = false
    @State private var prepared: VerifiedShare?
    @State private var failure: String?

    var body: some View {
        Button { preparing = true } label: {
            if preparing {
                ProgressView("Preparing…").frame(minHeight: 44)
            } else {
                label()
            }
        }
        .disabled(preparing)
        .task(id: preparing) { @MainActor in
            guard preparing else { return }
            defer { preparing = false }
            do {
                let copy = try await VerifiedShare.prepare(files)
                try Task.checkCancellation()
                prepared = copy
            } catch {
                if !Task.isCancelled { failure = VerifiedShare.message(for: error) }
            }
        }
        .sheet(item: $prepared) { copy in
            if saveCopy, let url = copy.urls.first {
                ArchiveCopyPicker(url: url, isPresented: Binding(get: { prepared != nil },
                                                               set: { if !$0 { prepared = nil } }))
            } else {
                VerifiedActivitySheet(copy: copy)
            }
        }
        .alert("Can’t share this file", isPresented: Binding(get: { failure != nil },
            set: { if !$0 { failure = nil } })) {
            Button("OK", role: .cancel) { failure = nil }
        } message: { Text(failure ?? "") }
    }
}

private struct VerifiedActivitySheet: UIViewControllerRepresentable {
    let copy: VerifiedShare

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: copy.urls, applicationActivities: nil)
        controller.completionWithItemsHandler = { [copy] _, _, _, _ in withExtendedLifetime(copy) {} }
        return controller
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

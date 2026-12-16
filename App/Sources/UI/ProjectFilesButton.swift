import SwiftUI

/// Reuse the editor's importer so closing a panel cannot dismiss a file
/// selection, and every route supports multiple files and the same formats.
struct ProjectFilesButton: View {
    @ObservedObject var model: EditorModel
    var compact = false

    var body: some View {
        Button {
            _ = model.requestInterface("file.import", nil)
        } label: {
            if compact {
                WorkspaceIcon(symbol: "folder.badge.plus")
            } else {
                MediaEntryLabel(title: "Import files", short: "Files", symbol: "folder.badge.plus")
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(Studio.sky)
        .accessibilityLabel("Import files")
        .accessibilityIdentifier("browser.files")
        .accessibilityHint("Choose videos, audio or images to add at the playhead.")
        .help("Import files")
        .disabled(!model.isOpen || model.isImporting || model.isDragging || model.isRecordingVoiceOver)
    }
}

struct MediaEntryLabel: View {
    let title: String
    let short: String
    let symbol: String

    var body: some View {
        ViewThatFits(in: .horizontal) {
            Label(title, systemImage: symbol).fixedSize()
            Text(title).fixedSize()
            Text(short).fixedSize()
            Image(systemName: symbol).font(.system(size: 16))
        }
        .font(.footnote.weight(.semibold))
        .foregroundStyle(Studio.sky)
        .padding(.horizontal, 5)
        .frame(minWidth: 44, maxWidth: .infinity, minHeight: 44)
        .background(Studio.card)
        .overlay { Rectangle().strokeBorder(WorkspaceStrip.edge).allowsHitTesting(false) }
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
    }
}

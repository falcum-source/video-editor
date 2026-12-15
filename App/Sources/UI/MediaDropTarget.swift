import SwiftUI
import UniformTypeIdentifiers

struct MediaPasteButton: View {
    @ObservedObject var model: EditorModel
    let identifier: String

    var body: some View {
        // Only the system control supplies clipboard data, after the user taps.
        PasteButton(supportedContentTypes: EditorModel.acceptedMediaTypes) { providers in
            guard model.isOpen, !model.isImporting, !providers.isEmpty else { return }
            model.player.pause()
            Task { @MainActor in await model.pasteMedia(providers) }
        }
        .labelStyle(.iconOnly)
        .controlSize(.large)
        .frame(minWidth: 44, minHeight: 44)
        .disabled(!model.isOpen || model.isImporting)
        .accessibilityLabel("Paste media at playhead")
        .accessibilityIdentifier(identifier)
    }
}

struct MediaDropTarget: ViewModifier {
    @ObservedObject var model: EditorModel
    @State private var hovering = false

    func body(content: Content) -> some View {
        let available = model.isOpen && !model.isImporting
        content
            .onDrop(of: available ? EditorModel.acceptedMediaTypes : [], isTargeted: $hovering) { providers in
                guard model.isOpen, !model.isImporting, !providers.isEmpty else { return false }
                model.player.pause()
                // Keep the drop position even if the user scrubs while a link downloads.
                let playhead = model.player.time
                Task { @MainActor in await model.importDropped(providers, at: playhead, track: nil) }
                return true
            }
            .overlay {
                if hovering && available {
                    let sky = Color(red: 0.49, green: 0.75, blue: 1)
                    ZStack {
                        Rectangle().fill(sky.opacity(0.14))
                        Rectangle().strokeBorder(sky, lineWidth: 2)
                        Label("Add at playhead", systemImage: "plus.rectangle.on.rectangle")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(sky)
                            .padding(8)
                            .background(Color.black.opacity(0.85), in: RoundedRectangle(cornerRadius: 5))
                    }
                    .allowsHitTesting(false)
                }
            }
    }
}

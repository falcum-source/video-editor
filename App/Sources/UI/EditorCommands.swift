import EditorCore
import SwiftUI
import UniformTypeIdentifiers

enum EditorCommandSheet: String, Identifiable {
    case palette, shortcuts, export, captions
    var id: String { rawValue }
}

struct EditorCommands: ViewModifier {
    @ObservedObject var model: EditorModel
    @Binding var sheet: EditorCommandSheet?
    @Binding var voiceOver: Bool
    let blocked: Bool
    @State private var pending: (String, ActionArgument?)?
    @State private var importing = false
    @State private var requestedInput: EditorAction?
    @Environment(\.scenePhase) private var phase

    private var available: Bool {
        phase == .active && !blocked && !voiceOver && !importing && sheet == nil &&
            model.message == nil && !model.isDragging && !model.isImporting && model.isOpen
    }

    func body(content: Content) -> some View {
        content
            .modifier(EditorKeyboard(model: model, enabled: available, run: { run($0, nil) }))
            .onReceive(model.interfaceRequests) { request in
                guard available else { return }
                switch request.actionID {
                case "view.commandPalette": sheet = .palette
                case "view.shortcuts": sheet = .shortcuts
                case "file.export":
                    model.player.pause()
                    sheet = .export
                case "file.import":
                    model.player.pause()
                    importing = true
                default: break
                }
            }
            .sheet(item: $sheet, onDismiss: runPending) { target in
                switch target {
                case .palette:
                    CommandPalette(model: model, input: requestedInput) { id, argument in
                        pending = (id, argument)
                        sheet = nil
                    }
                case .shortcuts: ShortcutEditor(model: model)
                case .export: ExportSheet(model: model, exporter: model.exporter)
                case .captions: AutoCaptionSheet(model: model, progress: model.captionProgress)
                }
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.movie, .audio, .image, .gif, .webP],
                          allowsMultipleSelection: true) { result in
                switch result {
                case .success(let urls): Task { await model.importFiles(urls) }
                case .failure(let error): model.message = error.localizedDescription
                }
            }
    }

    // Present the next sheet only once the search field and its keyboard have gone.
    private func runPending() {
        requestedInput = nil
        guard let command = pending else { return }
        pending = nil
        run(command.0, command.1)
    }

    private func run(_ id: String, _ argument: ActionArgument?) {
        guard available else { return }
        if argument == nil, let action = model.action(id), action.parameter?.required == true {
            guard CommandPalette.available(action, in: model) else { return }
            requestedInput = action
            sheet = .palette
            return
        }
        guard model.canPerform(actionID: id, argument: argument) else { return }
        switch id {
        case "audio.voiceOver":
            model.player.pause()
            voiceOver = true
        case "text.captions":
            model.player.pause()
            sheet = .captions
        case "transcript.removeFillers", "transcript.transcribe":
            // Open the language or cut preview first, including for reassigned keys.
            model.player.pause()
            _ = model.requestInterface(id, argument)
        default:
            model.perform(actionID: id, argument: argument)
        }
    }
}

import EditorCore
import SwiftUI
import UniformTypeIdentifiers

enum EditorCommandSheet: Hashable, Identifiable {
    case palette(inputID: String?), shortcuts, export
    case exchange(ExchangeFormat)
    var id: Self { self }
}

struct EditorCommands: ViewModifier {
    @ObservedObject var model: EditorModel
    @Binding var sheet: EditorCommandSheet?
    @Binding var voiceOver: Bool
    @Binding var captions: Bool
    let blocked: Bool
    private enum Choice {
        case command(String, ActionArgument?)
        case paste([NSItemProvider])
    }

    @State private var pending: (target: EditorCommandTarget, choice: Choice)?
    @State private var importing = false
    @Environment(\.scenePhase) private var phase

    private var available: Bool {
        phase == .active && !blocked && !voiceOver && !captions && !importing && sheet == nil &&
            model.keyboardReady
    }

    func body(content: Content) -> some View {
        content
            .modifier(EditorKeyboard(model: model, enabled: available, run: { run($0, nil) }))
            .onReceive(model.interfaceRequests) { request in
                guard available else { return }
                switch request.actionID {
                case "view.commandPalette": sheet = .palette(inputID: nil)
                case "view.shortcuts": sheet = .shortcuts
                case "text.captions":
                    model.player.pause()
                    captions = true
                case "file.export":
                    model.player.pause()
                    sheet = .export
                case "file.import":
                    model.player.pause()
                    importing = true
                default:
                    if let format = ExchangeFormat(actionID: request.actionID) {
                        model.player.pause()
                        sheet = .exchange(format)
                    }
                }
            }
            .sheet(item: $sheet, onDismiss: runPending) { target in
                switch target {
                case .palette(let inputID):
                    CommandPalette(model: model, input: inputID.flatMap { model.action($0) }, paste: { providers in
                        pending = (model.commandTarget, .paste(providers))
                        sheet = nil
                    }) { id, argument in
                        pending = (model.commandTarget, .command(id, argument))
                        sheet = nil
                    }
                case .exchange(let format): EditorExchangeSheet(model: model, format: format)
                case .shortcuts: ShortcutEditor(model: model)
                case .export: ExportSheet(model: model, exporter: model.exporter)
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
        guard let command = pending else { return }
        pending = nil
        guard available, command.target == model.commandTarget else { return }
        switch command.choice {
        case let .command(id, argument):
            run(id, argument)
        case let .paste(providers):
            Task { @MainActor in
                guard available, command.target == model.commandTarget else { return }
                await model.pasteMedia(providers)
            }
        }
    }

    private func run(_ id: String, _ argument: ActionArgument?) {
        guard available else { return }
        if argument == nil, let action = model.action(id), action.parameter?.required == true {
            guard CommandPalette.available(action, in: model) else { return }
            sheet = .palette(inputID: id)
            return
        }
        guard model.canPerform(actionID: id, argument: argument) else { return }
        switch id {
        case "audio.voiceOver":
            model.player.pause()
            voiceOver = true
        case "text.captions":
            model.player.pause()
            captions = true
        case "transcript.removeFillers", "transcript.transcribe":
            // Open the language or cut preview first, including for reassigned keys.
            model.player.pause()
            _ = model.requestInterface(id, argument)
        default:
            model.perform(actionID: id, argument: argument)
        }
    }
}

import EditorCore
import SwiftUI
import UIKit

extension EditorModel {
    var keyboardReady: Bool {
        isOpen && !retired && !isDragging && !isImporting && !isRecordingVoiceOver &&
            !exporter.isExporting && message == nil
    }

    var commandTarget: EditorCommandTarget {
        EditorCommandTarget(editor: ObjectIdentifier(self), project: rootProject, path: timelinePath,
                            primary: selection, selection: selectedClipIDs)
    }
}

struct EditorKeyboard: ViewModifier {
    let model: EditorModel
    let enabled: Bool
    var scope: EditorCommandScope = .sequence
    let run: (String) -> Void

    func body(content: Content) -> some View {
        content.background {
            EditorKeyTarget(model: model, shortcuts: model.shortcuts, enabled: enabled, scope: scope, run: run)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        }
    }
}

private struct EditorKeyTarget: UIViewRepresentable {
    let model: EditorModel
    @ObservedObject var shortcuts: ShortcutSettings
    let enabled: Bool
    let scope: EditorCommandScope
    let run: (String) -> Void

    func makeUIView(context: Context) -> EditorKeyResponder {
        EditorKeyResponder(frame: .zero)
    }

    func updateUIView(_ view: EditorKeyResponder, context: Context) {
        if view.scope != scope {
            view.scope = scope
            view.pasteConfiguration = scope == .sequence
                ? UIPasteConfiguration(acceptableTypeIdentifiers: EditorModel.pasteableTypeIdentifiers) : nil
        }
        view.model = model
        view.run = enabled ? run : nil
        let singleClip = model.selectedClipIDs.count == 1
        if view.bindings != shortcuts.map || view.singleClip != singleClip {
            view.singleClip = singleClip
            view.bindings = shortcuts.map
            UIMenuSystem.main.setNeedsRebuild()
        }
        view.updateFocus()
    }

    static func dismantleUIView(_ view: EditorKeyResponder, coordinator: ()) {
        view.run = nil
        view.updateFocus()
    }
}

// Shift-E is a contextual editor command outside the shared action catalogue.
// A user binding takes precedence, even if UIKit still has an old command.
@MainActor
enum ClipEnableShortcut {
    static let key = KeyShortcut("e", .shift)

    static func available(in model: EditorModel, bindings: ShortcutMap) -> Bool {
        model.selection != nil && model.selectedClipIDs.count == 1 && !model.isDragging &&
            !model.isRecordingVoiceOver && !model.isImporting && !model.exporter.isExporting &&
            bindings.action(for: key) == nil
    }

    @discardableResult
    static func perform(in model: EditorModel, bindings: ShortcutMap) -> Bool {
        guard available(in: model, bindings: bindings), let clip = model.selectedClip else { return false }
        return model.setClipEnabled(clip.id, to: !clip.isEnabled)
    }
}

@MainActor
enum EditorTextFocus {
    // Search only the touched window. A text field in a different scene can
    // still be first responder, even for a second editor of the same project.
    static func responder(in view: UIView) -> UIView? {
        if view.isFirstResponder { return view }
        for child in view.subviews {
            if let active = responder(in: child) { return active }
        }
        return nil
    }

    // Do not change the inspected clip under an unfinished
    // IME composition or a field that refuses to resign (for example validation).
    enum Handoff { case idle, blocked, ended }

    static func leaveField(in view: UIView) -> Handoff {
        guard let active = responder(in: view), let input = active as? UITextInput else { return .idle }
        guard input.markedTextRange == nil, active.resignFirstResponder() else { return .blocked }
        return .ended
    }
}

// A sibling of the editor controls, never an ancestor of a text field. When a
// field takes focus this view leaves the responder chain, including for Space.
private final class EditorKeyResponder: UIView {
    weak var model: EditorModel?
    var scope: EditorCommandScope?
    var run: ((String) -> Void)?
    var bindings: ShortcutMap?
    var singleClip = false
    private var waitingForFocus = false

    override func didMoveToWindow() {
        super.didMoveToWindow()
        let center = NotificationCenter.default
        for name in [UIWindow.didBecomeKeyNotification, UIScene.didActivateNotification,
                     UITextField.textDidEndEditingNotification,
                     UITextView.textDidEndEditingNotification] {
            center.removeObserver(self, name: name, object: nil)
            if window != nil {
                center.addObserver(self, selector: #selector(resume(_:)), name: name, object: nil)
            }
        }
        updateFocus()
    }

    @objc private func resume(_ notification: Notification) {
        guard let window else { return }
        if let scene = notification.object as? UIWindowScene {
            guard scene === window.windowScene else { return }
        } else {
            guard let view = notification.object as? UIView, view === window || view.window === window else { return }
        }
        updateFocus()
    }

    override var canBecomeFirstResponder: Bool {
        guard run != nil, model?.keyboardReady == true, let window, window.isKeyWindow,
              window.windowScene?.activationState == .foregroundActive else { return false }
        return window.rootViewController?.presentedViewController == nil
    }

    func updateFocus() {
        guard run != nil else {
            if isFirstResponder { resignFirstResponder() }
            return
        }
        guard !isFirstResponder, !waitingForFocus else { return }
        waitingForFocus = true
        // Let UIKit finish switching between fields or dismissing a sheet first.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.waitingForFocus = false
            guard self.run != nil, let window = self.window, window.isKeyWindow else { return }
            if let sheet = window.rootViewController?.presentedViewController {
                if sheet.isBeingDismissed {
                    sheet.transitionCoordinator?.animate(alongsideTransition: nil) { [weak self] _ in
                        self?.updateFocus()
                    }
                }
                return
            }
            if self.canBecomeFirstResponder && EditorTextFocus.responder(in: window) == nil { self.becomeFirstResponder() }
        }
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        let id: String
        switch action {
        case #selector(UIResponderStandardEditActions.copy(_:)): id = "edit.copy"
        case #selector(UIResponderStandardEditActions.cut(_:)): id = "edit.cut"
        case #selector(UIResponderStandardEditActions.selectAll(_:)): id = "edit.selectAll"
        case #selector(UIResponderStandardEditActions.paste(_:)): id = "media.paste"
        default: return super.canPerformAction(action, withSender: sender)
        }
        // The engine checks only the clipboard types when validating Paste.
        return accepts(id, from: sender) && model?.canPerform(actionID: id) == true
    }

    private func accepts(_ id: String, from sender: Any?) -> Bool {
        guard isFirstResponder, canBecomeFirstResponder, scope?.accepts(id) == true else { return false }
        // UIKit can still offer its default keys after the user reassigns them.
        guard let command = sender as? UIKeyCommand else { return true }
        return matches(command, id: id)
    }

    override func copy(_ sender: Any?) { performEdit("edit.copy", sender) }
    override func cut(_ sender: Any?) { performEdit("edit.cut", sender) }
    override func selectAll(_ sender: Any?) { performEdit("edit.selectAll", sender) }

    private func performEdit(_ id: String, _ sender: Any?) {
        guard accepts(id, from: sender) else { return }
        model?.perform(actionID: id)
    }

    override func paste(_ sender: Any?) {
        guard accepts("media.paste", from: sender), let model, model.canPaste else { return }
        let target = model.commandTarget
        let change = UIPasteboard.general.changeCount
        Task { @MainActor [weak self] in
            guard self?.accepts("media.paste", from: nil) == true, self?.model === model,
                  target == model.commandTarget, change == UIPasteboard.general.changeCount else { return }
            await model.paste()
        }
    }

    override func paste(itemProviders: [NSItemProvider]) {
        guard accepts("media.paste", from: nil), let model, !itemProviders.isEmpty else { return }
        // Consume only what UIKit handed us for this paste, without rereading the clipboard.
        let target = model.commandTarget
        Task { @MainActor [weak self] in
            guard self?.accepts("media.paste", from: nil) == true, self?.model === model,
                  target == model.commandTarget else { return }
            await model.pasteMedia(itemProviders)
        }
    }

    override var keyCommands: [UIKeyCommand]? {
        guard isFirstResponder, canBecomeFirstResponder, let model else { return nil }
        let keys = model.keyCommands(action: #selector(invoke(_:)))
        if scope == .inspector { return keys.filter { currentID($0) != nil } }
        for command in keys {
            guard let id = command.propertyList as? String, let action = model.action(id),
                  action.parameter?.required == true else { continue }
            // The engine cannot run a parameterised action until the palette collects its argument.
            if CommandPalette.available(action, in: model) { command.attributes.remove(.disabled) }
        }
        var commands = model.shortcuts.conflicts.isEmpty ? keys : keys.filter { currentID($0) != nil }
        if ClipEnableShortcut.available(in: model, bindings: model.shortcuts.map) {
            let key = ClipEnableShortcut.key
            let command = UIKeyCommand(input: key.keyCommandInput, modifierFlags: key.keyCommandModifiers,
                                       action: #selector(toggleClip(_:)))
            command.discoverabilityTitle = "Enable or disable clip"
            commands.append(command)
        }
        return commands
    }

    @objc private func toggleClip(_ command: UIKeyCommand) {
        guard scope == .sequence, isFirstResponder, canBecomeFirstResponder, let model else { return }
        ClipEnableShortcut.perform(in: model, bindings: model.shortcuts.map)
    }

    // Resetting one binding can expose a conflict with a custom key. Use the
    // same winning action as the engine and reject commands cached before a remap.
    private func matches(_ command: UIKeyCommand, id: String) -> Bool {
        guard let model, let key = model.shortcut(for: id) else { return false }
        return key.keyCommandInput == command.input && key.keyCommandModifiers == command.modifierFlags &&
            model.shortcuts.actionID(for: key) == id
    }

    private func currentID(_ command: UIKeyCommand) -> String? {
        guard let id = command.propertyList as? String, scope?.accepts(id) == true, matches(command, id: id) else { return nil }
        return id
    }

    @objc private func invoke(_ command: UIKeyCommand) {
        guard isFirstResponder, canBecomeFirstResponder, let id = currentID(command),
              let model, let action = model.action(id), CommandPalette.available(action, in: model) else { return }
        run?(id)
    }
}

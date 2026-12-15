import EditorCore
import SwiftUI
import UIKit

struct EditorKeyboard: ViewModifier {
    let model: EditorModel
    let enabled: Bool
    let run: (String) -> Void

    func body(content: Content) -> some View {
        content.background {
            EditorKeyTarget(model: model, shortcuts: model.shortcuts, enabled: enabled, run: run)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        }
    }
}

private struct EditorKeyTarget: UIViewRepresentable {
    let model: EditorModel
    @ObservedObject var shortcuts: ShortcutSettings
    let enabled: Bool
    let run: (String) -> Void

    func makeUIView(context: Context) -> EditorKeyResponder {
        EditorKeyResponder(frame: .zero)
    }

    func updateUIView(_ view: EditorKeyResponder, context: Context) {
        view.model = model
        view.run = enabled ? run : nil
        if view.bindings != shortcuts.map {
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

// A sibling of the editor controls, never an ancestor of a text field. When a
// field takes focus this view leaves the responder chain, including for Space.
private final class EditorKeyResponder: UIView {
    weak var model: EditorModel?
    var run: ((String) -> Void)?
    var bindings: ShortcutMap?
    private var waitingForFocus = false

    override func didMoveToWindow() {
        super.didMoveToWindow()
        let center = NotificationCenter.default
        for name in [UIWindow.didBecomeKeyNotification, UITextField.textDidEndEditingNotification,
                     UITextView.textDidEndEditingNotification] {
            center.removeObserver(self, name: name, object: nil)
            if window != nil {
                center.addObserver(self, selector: #selector(resume(_:)), name: name, object: nil)
            }
        }
        updateFocus()
    }

    @objc private func resume(_ notification: Notification) {
        guard let view = notification.object as? UIView, view === window || view.window === window else { return }
        updateFocus()
    }

    override var canBecomeFirstResponder: Bool {
        guard run != nil, let window, window.isKeyWindow,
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
            if self.canBecomeFirstResponder && !self.hasFocus(in: window) { self.becomeFirstResponder() }
        }
    }

    private func hasFocus(in view: UIView) -> Bool {
        view.isFirstResponder || view.subviews.contains { hasFocus(in: $0) }
    }

    override var keyCommands: [UIKeyCommand]? {
        guard isFirstResponder, canBecomeFirstResponder, let model else { return nil }
        let keys = model.keyCommands(action: #selector(invoke(_:)))
        for command in keys {
            guard let id = command.propertyList as? String, let action = model.action(id),
                  action.parameter?.required == true else { continue }
            // The engine cannot run a parameterised action until the palette collects its argument.
            if CommandPalette.available(action, in: model) { command.attributes.remove(.disabled) }
        }
        return model.shortcuts.conflicts.isEmpty ? keys : keys.filter { currentID($0) != nil }
    }

    // Resetting one binding can expose a conflict with a custom key. Use the
    // same winning action as the engine and reject commands cached before a remap.
    private func currentID(_ command: UIKeyCommand) -> String? {
        guard let model, let id = command.propertyList as? String, let key = model.shortcut(for: id),
              key.keyCommandInput == command.input, key.keyCommandModifiers == command.modifierFlags,
              model.shortcuts.actionID(for: key) == id else { return nil }
        return id
    }

    @objc private func invoke(_ command: UIKeyCommand) {
        guard isFirstResponder, canBecomeFirstResponder, let id = currentID(command),
              let model, let action = model.action(id), CommandPalette.available(action, in: model) else { return }
        run?(id)
    }
}

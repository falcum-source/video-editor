import Combine
import EditorCore
import SwiftUI
import UIKit

/// Keep native selection handles and text scrolling. Only repaint two words on a playback change.
struct TranscriptReader: UIViewRepresentable {
    let model: EditorModel
    let document: TranscriptDocument
    @Binding var selection: ClosedRange<Int>?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.backgroundColor = .clear
        view.isEditable = false
        view.isSelectable = true
        view.keyboardDismissMode = .onDrag
        view.accessibilityLabel = "Transcript words"
        view.accessibilityHint = "Select words to edit. Tap a timeline word to seek."
        view.delegate = context.coordinator
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tapped(_:)))
        tap.delegate = context.coordinator
        tap.cancelsTouchesInView = false
        view.addGestureRecognizer(tap)
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        let delegate = context.coordinator
        delegate.reader = self
        delegate.updating = true
        defer { delegate.updating = false }
        if delegate.id != document.id { delegate.load(view) }
        guard let selection, document.ranges.indices.contains(selection.upperBound) else {
            if view.selectedRange.length > 0 { view.selectedRange = NSRange(location: 0, length: 0) }
            return
        }
        // Updating the native range during a drag would interrupt the selection handles.
        if document.selection(view.selectedRange) != selection {
            let range = NSUnionRange(document.ranges[selection.lowerBound], document.ranges[selection.upperBound])
            view.selectedRange = range
            view.scrollRangeToVisible(range)
        }
    }

    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate, UIGestureRecognizerDelegate {
        var reader: TranscriptReader
        var id: UUID?
        var updating = false
        private var playback: AnyCancellable?
        private var highlighted: NSRange?

        init(_ reader: TranscriptReader) { self.reader = reader }

        func load(_ view: UITextView) {
            playback = nil
            highlighted = nil
            let doc = reader.document
            id = doc.id
            let text = NSMutableAttributedString(string: doc.text, attributes: [
                .font: UIFont.preferredFont(forTextStyle: .body), .foregroundColor: UIColor.label
            ])
            for header in doc.headers {
                text.addAttributes([.font: UIFont.preferredFont(forTextStyle: .caption1),
                                    .foregroundColor: UIColor.secondaryLabel], range: header)
            }
            for i in doc.words.indices where doc.words[i].uncertain {
                text.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: doc.ranges[i])
            }
            view.attributedText = text
            view.setContentOffset(.zero, animated: false)
            guard !doc.timeline.isEmpty else { return }
            let model = reader.model
            playback = model.player.$time
                .map { model.transcriptWordIndex(at: $0, in: doc.timeline) }
                .removeDuplicates()
                .sink { [weak self, weak view] index in
                    guard let self, let view else { return }
                    if let highlighted { view.textStorage.removeAttribute(.backgroundColor, range: highlighted) }
                    highlighted = index.map { doc.ranges[$0] }
                    if let highlighted {
                        view.textStorage.addAttribute(.backgroundColor, value: UIColor.systemBlue.withAlphaComponent(0.55),
                                                      range: highlighted)
                        if model.editorIsPlaying && !view.isDragging && view.selectedRange.length == 0 {
                            view.scrollRangeToVisible(highlighted)
                        }
                    }
                }
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            otherGestureRecognizer is UITapGestureRecognizer
        }

        @objc func tapped(_ gesture: UITapGestureRecognizer) {
            guard let view = gesture.view as? UITextView,
                  let range = view.characterRange(at: gesture.location(in: view)) else { return }
            let offset = view.offset(from: view.beginningOfDocument, to: range.start)
            guard let word = reader.document.selection(NSRange(location: offset, length: 1)) else { return }
            reader.selection = word
            if !reader.document.timeline.isEmpty {
                reader.model.player.pause()
                reader.model.editorSeek(reader.document.words[word.lowerBound].start)
            }
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            guard !updating, textView.selectedRange.length > 0 else { return }
            reader.selection = reader.document.selection(textView.selectedRange)
        }
    }
}

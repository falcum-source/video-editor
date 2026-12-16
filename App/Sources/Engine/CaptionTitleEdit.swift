import EditorCore

extension CaptionDraft {
    /// Always derive word slots from the title at the start of editing.
    /// A transient extra space while typing must not retime the final caption.
    static func titleEdit(_ draft: TitleContent, original: Clip, previous: Clip?, live: Clip?) throws -> TitleContent {
        guard live == (previous ?? original), let initial = original.title else { throw Issue.changed }
        guard !initial.words.isEmpty, original.graphic == nil else { return draft }
        if draft.text == initial.text { return initial.withLook(of: draft) }
        let row = Self(id: original.id, start: original.start, text: initial.text)
        var corrected = try row.corrected(draft.text, in: original)
        // Keep intentional whitespace in titles. The draft editor trims it.
        corrected.text = draft.text
        return corrected.withLook(of: draft)
    }
}

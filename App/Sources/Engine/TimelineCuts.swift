import EditorCore

extension Track {
    /// A visible slice retains its indices in the original track, including its off-screen neighbour.
    func acceptsIncomingTransition(at index: Int) -> Bool {
        !locked && index > 0 && clips.indices.contains(index) && clips[index - 1].end == clips[index].start
    }
}

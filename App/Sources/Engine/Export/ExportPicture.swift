import EditorCore

extension Project {
    /// Inspector overlays travel with editable projects and old queue snapshots.
    /// Remove them only from the copy used to draw a finished movie or still.
    func withoutGradePreviews() -> Project {
        var picture = self
        func hideMasks(_ tracks: inout [Track]) {
            for i in tracks.indices {
                for j in tracks[i].clips.indices {
                    var keys = tracks[i].clips[j].color.grade.secondaries
                    guard keys.contains(where: \.showMask) else { continue }
                    for k in keys.indices { keys[k].showMask = false }
                    tracks[i].clips[j].color.grade.secondaries = keys
                }
            }
        }
        hideMasks(&picture.tracks)
        // Nested and multicam tracks share the project's flat sequence table.
        for i in picture.nested.indices { hideMasks(&picture.nested[i].tracks) }
        return picture
    }
}

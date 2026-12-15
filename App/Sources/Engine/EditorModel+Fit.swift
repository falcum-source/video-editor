import EditorCore

extension EditorModel {
    /// How the selected clip's picture is sized to the frame (fit inside, fill, stretch, original size). Its own
    /// scale, position and turn stay as they are. One undo step.
    func setFit(_ fit: FitMode) {
        adjustSelection("Change fit") { $0.transform.fit = fit }
    }

    /// How clips placed from now on are sized to the frame. Clips already on the timeline keep theirs. One undo step.
    func setDefaultFit(_ fit: FitMode) {
        edit("Default fit") { $0.settings.defaultFit = fit }
    }
}

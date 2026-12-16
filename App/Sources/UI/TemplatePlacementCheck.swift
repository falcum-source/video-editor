import EditorCore

/// At the last source frame an entrance can be completely transparent. Never
/// silently lengthen the sequence or place an overlay that can't appear.
enum TemplatePlacementCheck {
    static func needsMoreTime(_ template: GraphicTemplate, options: TemplateOptions,
                              settings: ProjectSettings, duration: Time) -> Bool {
        guard duration <= settings.frameRate.frame else { return false }
        let width = Double(max(1, settings.width)), height = Double(max(1, settings.height))
        let parts = template.parts(options, aspect: width / height, duration: duration)
        for part in parts {
            let words = part.graphic?.words(part.title, atClipTime: .zero, clipDuration: duration) ?? part.title
            if !words.text.isEmpty {
                let state = words.layout(at: .zero, clipDuration: duration)
                if state.opacity > 0.001 && state.scale > 0.001 &&
                    (state.words.isEmpty || state.words.contains(where: { $0.opacity > 0.001 })) {
                    return false
                }
            }
            for shape in part.graphic?.shapes ?? [] {
                let state = shape.state(at: .zero, clipProgress: 0, frameWidth: width, frameHeight: height)
                if state.opacity > 0.001 && state.reveal > 0.0001 { return false }
            }
        }
        return true
    }
}

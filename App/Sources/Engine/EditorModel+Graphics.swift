import EditorCore
import Foundation

// Shapes, graphics and templates for the screens (Core: Graphics.swift, GraphicTemplates.swift). A graphic is a
// title clip with shapes (`clip.graphic`), so moving, trimming, transform, opacity, effects and the title's words
// work on it as on any title. Each call is one undo step; false (with `message` for the placing ones) when the edit
// isn't possible.
extension EditorModel {
    /// The templates, in the order to offer them (`title` is the name to show).
    static var graphicTemplates: [GraphicTemplate] { GraphicTemplate.allCases }

    /// The template groups, in the order to offer them (`title` is the name to show), and each one's templates.
    static var templateCategories: [TemplateCategory] { TemplateCategory.allCases }
    static func graphicTemplates(in category: TemplateCategory) -> [GraphicTemplate] { GraphicTemplate.all(in: category) }

    /// Templates matching a search field's words (title, group and tags), best first; all of them when empty.
    static func searchTemplates(_ query: String, in category: TemplateCategory? = nil) -> [GraphicTemplate] {
        GraphicTemplate.search(query, in: category)
    }

    /// A template's parts as they would be placed now: laid out for the project's frame shape, with its moves
    /// stretched to `duration` (nil: its own length). For a preview tile or the form's live preview.
    func templatePreview(_ template: GraphicTemplate, options: TemplateOptions? = nil,
                         duration: Time? = nil) -> [TemplatePart] {
        let settings = project.settings
        return template.parts(options ?? TemplateOptions.defaults(for: template),
                              aspect: Double(settings.width) / Double(max(1, settings.height)), duration: duration)
    }

    /// A new graphic at the playhead, on the highest unlocked video track above the lowest one (a track is added
    /// when there is none), selected ("Add graphic"). `title`: words over the shapes (a button's label).
    @discardableResult
    func addGraphic(_ content: GraphicContent, title: TitleContent? = nil) -> Bool {
        let time = player.time
        var made: UUID?
        let done = edit("Add graphic") { project in
            var track = project.videoTracks.dropFirst().last(where: { !$0.locked })?.id
            if track == nil { track = project.addTrack(.video) }
            guard let track else { throw EditError.trackLocked }
            made = try project.insertGraphic(content, title: title, inTrack: track, at: time).id
        }
        if done, let made { selection = made }
        if !done { message = "Couldn't add a graphic here." }
        return done
    }

    /// A template at the playhead: its parts on video tracks of their own above the lowest one, linked (or nested
    /// into one compound clip with `nest`). The first part is selected. "Add template".
    @discardableResult
    func addTemplate(_ template: GraphicTemplate, options: TemplateOptions? = nil, duration: Time? = nil,
                     nest: Bool = false) -> Bool {
        let time = player.time
        var made: [UUID] = []
        let done = proEdit("Add \(template.title.lowercased())") { p in
            made = try p.addTemplate(template, options: options, at: time, duration: duration, nest: nest)
        }
        if done, let first = made.first { selection = first }
        return done
    }

    /// The selected clip's shapes, nil when it isn't a graphic.
    var selectedGraphic: GraphicContent? { selectedClip?.graphic }

    /// Changes the selected graphic's shapes (colours, kinds, adding or removing shapes, the counter). For a drag
    /// or typing, wrap in `beginDrag()` … `endDrag("Edit graphic")`.
    func setSelectedGraphic(_ content: GraphicContent) {
        guard let id = selection else { return }
        edit("Edit graphic") { try $0.setGraphic(id, content) }
    }

    /// Sets a shape's number: without keyframes its value; with keyframes the keyframe at the playhead ("Shape").
    @discardableResult
    func setShapeParameter(_ parameter: GraphicParameter, of shapeID: UUID, in clipID: UUID, to value: Double) -> Bool {
        let time = player.time
        return edit("Shape") { try $0.setShapeParameter(parameter, of: shapeID, in: clipID, to: value, at: time) }
    }

    /// Turns animation of a shape's number on (a keyframe at the playhead) or off ("Keyframes").
    @discardableResult
    func setShapeKeyframing(_ on: Bool, _ parameter: GraphicParameter, of shapeID: UUID, in clipID: UUID) -> Bool {
        let time = player.time
        return edit("Keyframes") { try $0.setShapeKeyframing(on, parameter: parameter, of: shapeID, in: clipID, at: time) }
    }

    /// Removes a shape's keyframe at a timeline time ("Remove keyframe").
    @discardableResult
    func removeShapeKeyframe(_ parameter: GraphicParameter, of shapeID: UUID, in clipID: UUID, at time: Time) -> Bool {
        edit("Remove keyframe") { try $0.removeShapeKeyframe(parameter, of: shapeID, in: clipID, at: time) }
    }

    /// Changes how a shape's number goes on from its keyframe at a timeline time ("Keyframe easing").
    @discardableResult
    func setShapeKeyframeEasing(_ easing: Easing, _ parameter: GraphicParameter, of shapeID: UUID, in clipID: UUID,
                                at time: Time) -> Bool {
        edit("Keyframe easing") { try $0.setShapeKeyframeEasing(easing, parameter, of: shapeID, in: clipID, at: time) }
    }
}

import AVFoundation
import EditorCore
import Foundation

/// The export queue, the presets for each site, and the safe zones the preview draws: what the export screens call.
/// Docs: docs/effects-and-keyframes.md, "Export".
extension EditorModel {
    // MARK: The queue

    /// Queues an export of the whole project as it is now (also while a nested sequence is open), with `settings`
    /// (their range: `.whole`, `.range(markedRange)` for in to out, `.clip(id)`). Later edits don't change it. Throws
    /// `ExportSettingsError` (readable) when it can't be exported, and refuses codecs this device can't write.
    @MainActor
    @discardableResult
    func queueExport(settings: ExportSettings, title: String, presetID: String? = nil) throws -> ExportQueueItem {
        guard ExportCapabilities.supports(settings.codec) else { throw ExportError.codecNotSupported(settings.codec) }
        return try exportQueue.add(project: rootProject, settings: settings, title: title, presetID: presetID) { [library] item in
            if item.kind == .image { return library.photoRevision(item.fileName) }
            guard let opened = library.entry(item.id),
                  opened.asset.url.standardizedFileURL == library.url(item).standardizedFileURL else { return nil }
            return opened.fileIdentity
        }
    }

    /// Queues a site's preset, for a range of the timeline (default: all of it).
    @MainActor
    @discardableResult
    func queueExport(preset: PlatformPreset, range: ExportRange = .whole) throws -> ExportQueueItem {
        var settings = preset.settings
        settings.range = range
        return try queueExport(settings: settings, title: preset.title, presetID: preset.id)
    }

    /// Queues another project on the device (from the projects list) as it is saved now. The open project is taken
    /// as it is in the editor.
    @MainActor
    @discardableResult
    func queueExport(projectID: UUID, settings: ExportSettings, title: String, presetID: String? = nil) throws -> ExportQueueItem {
        if projectID == rootProject.id { return try queueExport(settings: settings, title: title, presetID: presetID) }
        guard ExportCapabilities.supports(settings.codec) else { throw ExportError.codecNotSupported(settings.codec) }
        let project = try store.open(projectID)
        return try exportQueue.add(project: project, settings: settings, title: title, presetID: presetID)
    }

    // MARK: Presets for each site

    /// The site presets this device can make, in the order to show them.
    var platformPresets: [PlatformPreset] { PlatformPreset.all.filter { ExportCapabilities.supports($0.settings.codec) } }

    /// What the site would object to for this project (too long, wrong shape, too large…); `settings` when the user
    /// changed the preset's (a range, a target size). Show `warning.message`; `isBlocking` ones before exporting.
    func platformWarnings(_ preset: PlatformPreset, settings: ExportSettings? = nil) -> [PlatformWarning] {
        preset.warnings(for: rootProject, settings: settings)
    }

    // MARK: Safe zones

    /// What to draw over the preview for a site (nil: title-safe and action-safe only), in fractions of the
    /// picture from its top-left corner. `settings`: the export's shape decides whether a tall site's covered areas
    /// apply (default: the project's own shape).
    func safeZones(for platform: SocialPlatform?, settings: ExportSettings? = nil) -> SafeZones {
        guard let platform else { return .standard }
        let s = rootProject.settings
        let size = (settings?.resolution ?? .project).size(projectWidth: s.width, projectHeight: s.height)
        return SafeZones.zones(for: platform, width: size.width, height: size.height)
    }

    /// Titles and captions under a site's buttons and captions, or too near the edge (nil: the edge only). Each
    /// warning names its clip (`warning.item.clipID`) so the screen can select it.
    func safeZoneWarnings(for platform: SocialPlatform?, settings: ExportSettings = ExportSettings()) -> [SafeZoneWarning] {
        rootProject.safeZoneWarnings(for: platform, settings: settings)
    }
}

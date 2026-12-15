import EditorCore
import UIKit

/// HDR for the screens (Core/Sources/EditorCore/HDR.swift, docs/effects-and-keyframes.md, "HDR"): the project's
/// dynamic range, the suggestion when the first video is HDR, and each HDR clip's tone mapping. Each change is one
/// undo step.
extension EditorModel {
    /// What the project draws and exports in.
    var dynamicRange: ProjectDynamicRange { project.settings.dynamicRange }

    /// HDR to offer when the first video on the timeline is HDR and nobody has picked yet ("This video is HDR.
    /// Make the project HDR?"): accept with `setDynamicRange(_:)`, decline with `declineHDRSuggestion()`. nil: no
    /// question to ask.
    var suggestedDynamicRange: ProjectDynamicRange? { rootProject.suggestedDynamicRange }

    /// Sets the project's dynamic range (it counts as picked from then on). The preview redraws in it.
    func setDynamicRange(_ range: ProjectDynamicRange) {
        guard range != dynamicRange || !project.settings.dynamicRangeChosen else { return }
        edit(range.isHDR ? "Make project HDR" : "Make project SDR") { $0.setDynamicRange(range) }
    }

    /// Keeps the project SDR and stops suggesting HDR.
    func declineHDRSuggestion() { setDynamicRange(.sdr) }

    /// Whether a media item is HDR video, and what it is ("HDR (Dolby Vision, HLG)"), for a badge in the media
    /// list and the inspector.
    func mediaColor(_ mediaID: UUID) -> MediaColorInfo? { project.mediaItem(mediaID)?.color }

    /// True when the selected clip is HDR video: show its tone mapping choice (it matters in SDR projects and
    /// SDR exports).
    var selectedClipIsHDR: Bool {
        guard let clip = selectedClip else { return false }
        return project.mediaItem(clip.mediaID)?.isHDR ?? false
    }

    /// The selected clip's tone mapping (`.automatic` when none was chosen).
    var selectedToneMapping: HDRToneMapping { selectedClip?.toneMapping ?? .automatic }

    /// Sets how the selected HDR clip is brought down to SDR.
    func setToneMapping(_ method: HDRToneMapping) {
        guard let id = selection else { return }
        setToneMapping(method, for: id)
    }

    func setToneMapping(_ method: HDRToneMapping, for clipID: UUID) {
        edit("Tone mapping") { try $0.setToneMapping(method, for: clipID) }
    }

    /// Whether this device's screen shows HDR (an iPad Pro's or a recent iPhone's): the preview then shows an HDR
    /// project's highlights; elsewhere they look as the system shows HDR on an SDR screen.
    @MainActor
    var screenShowsHDR: Bool { UIScreen.main.potentialEDRHeadroom > 1 }
}

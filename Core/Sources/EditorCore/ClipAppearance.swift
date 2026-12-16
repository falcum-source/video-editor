import Foundation

// How a clip is shown and whether it plays, apart from what it holds (as Premiere's Enable, Rename and Label):
// - `isEnabled` false: the clip keeps its place and length but isn't drawn, heard or exported. It's shown dimmed.
//   Like a link's other edits it acts on the whole link group (a picture and its sound go off together).
// - `name`: its own name for the timeline; empty text clears it.
// - `label`: one of a few colours, to tell clips apart.

/// The colours a clip can be labelled with, in the order to offer them.
public enum ClipLabel: String, Codable, CaseIterable, Sendable {
    case red, orange, yellow, green, teal, blue, purple, pink

    public var title: String { rawValue.prefix(1).uppercased() + rawValue.dropFirst() }
}

extension Clip {
    /// The longest name a clip takes (longer is cut).
    public static let longestName = 120
}

extension Project {
    /// Switches a clip and its link group on or off. One edit.
    public mutating func setClipEnabled(_ clipID: UUID, to enabled: Bool) throws {
        for at in try unlockedGroup(clipID) { tracks[at.track].clips[at.clip].isEnabled = enabled }
    }

    /// Names a clip; text that is empty once trimmed clears the name. The clip alone, not its link group.
    public mutating func renameClip(_ clipID: UUID, to name: String?) throws {
        let at = try located(clipID)
        guard !tracks[at.track].locked else { throw EditError.trackLocked }
        let text = (name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        tracks[at.track].clips[at.clip].name = text.isEmpty ? nil : String(text.prefix(Clip.longestName))
    }

    /// Labels a clip (nil: no label). The clip alone.
    public mutating func setClipLabel(_ clipID: UUID, to label: ClipLabel?) throws {
        let at = try located(clipID)
        guard !tracks[at.track].locked else { throw EditError.trackLocked }
        tracks[at.track].clips[at.clip].label = label
    }

    /// The project as it plays: switched-off clips stay in place but are silent and, for pictures, left out of the
    /// render plan (RenderPlan.swift).
    func silencingDisabledClips() -> Project {
        guard tracks.contains(where: { $0.clips.contains { !$0.isEnabled } }) else { return self }
        var out = self
        for t in out.tracks.indices {
            for c in out.tracks[t].clips.indices where !out.tracks[t].clips[c].isEnabled { out.tracks[t].clips[c].muted = true }
        }
        return out
    }
}

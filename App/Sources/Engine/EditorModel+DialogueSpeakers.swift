import EditorCore
import Foundation

/// Caption words keep only a speaker number. Never rename a
/// recording's transcript based on that number. Keep local names beside the
/// project, outside the folders that travel with a shared project archive.
struct DialogueSpeakerNames: Sendable {
    let file: URL
    let values: [Int: String]

    init(folder: URL, sequence: UUID?, track: UUID) throws {
        file = folder.appendingPathComponent("CaptionNames-\(sequence?.uuidString ?? "main")-\(track).json")
        values = try Self.read(file)
    }

    private static func read(_ file: URL) throws -> [Int: String] {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  let bytes = attributes[.size] as? NSNumber, bytes.intValue <= 64 * 1024 else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let values = try JSONDecoder().decode([Int: String].self, from: Data(contentsOf: file))
            guard values.allSatisfy({ (0..<64).contains($0.key) && Self.valid($0.value) }) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return values
        } catch CocoaError.fileReadNoSuchFile { return [:] }
    }

    static func valid(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 256 && value.rangeOfCharacter(from: .controlCharacters) == nil
            && value.rangeOfCharacter(from: .newlines) == nil
    }

    /// Only re-read on an explicit action, never during menu layout.
    var current: Bool { (try? Self.read(file)) == values }

    /// The number stays stable when names look alike or a corrected word
    /// no longer matches the recording. Never write this label to WebVTT.
    static func choice(_ id: Int, names: [Int: String]) -> String {
        guard (0..<64).contains(id) else { return "Unknown" }
        let number = "Speaker \(id + 1)"
        guard let name = names[id], name != number else { return number }
        return "\(name) · \(number)"
    }

    /// The caller commits the colour edit only if this last step succeeds.
    /// Two windows can be editing the same names at the same time.
    func replacing(_ id: Int, with name: String) throws {
        guard (0..<64).contains(id), name.isEmpty || Self.valid(name),
              try Self.read(file) == values else { throw CocoaError(.fileWriteUnknown) }
        var result = values
        result[id] = name.isEmpty ? nil : name
        if result != values { try JSONEncoder().encode(result).write(to: file, options: .atomic) }
    }
}

/// A snapshot of one track, including any voices present only in mixed lines.
/// Only the primary speaker controls a whole line's colour, as in caption export.
struct DialogueSpeakers: Sendable {
    struct Scope: Equatable, Sendable {
        let projectID: UUID
        let sequence: UUID?
        let track: Track
    }

    struct Voice: Identifiable, Sendable {
        let id: Int
        var example: TitleContent?
        var count = 0
        var mixedColors = false
        var hasDialogue = false

        var color: RGBA? { mixedColors ? nil : example.map(DialogueSpeakers.color) }
    }

    let scope: Scope
    let aliases: DialogueSpeakerNames
    private(set) var voices: [Int: Voice] = [:]
    private(set) var hasUnassigned = false

    init(scope: Scope, folder: URL) throws {
        self.scope = scope
        aliases = try DialogueSpeakerNames(folder: folder, sequence: scope.sequence, track: scope.track.id)
        for clip in scope.track.clips {
            try Task.checkCancellation()
            guard let title = clip.title, !title.words.isEmpty, clip.graphic == nil else { continue }
            for word in title.words {
                guard let id = word.speaker, (0..<64).contains(id) else { hasUnassigned = true; continue }
                if voices[id] == nil { voices[id] = Voice(id: id) }
            }
            guard let id = GameDialogue.primary(in: title), var voice = voices[id] else { continue }
            if let first = voice.example {
                if Self.color(first) != Self.color(title) { voice.mixedColors = true }
            } else {
                voice.example = title
            }
            voice.count += 1
            if GameDialogue.matches(title) { voice.hasDialogue = true }
            voices[id] = voice
        }
    }

    static func color(_ title: TitleContent) -> RGBA {
        if GameDialogue.matches(title), let outline = title.outline { return outline }
        return title.color
    }

    static func defaultColor(_ id: Int, for title: TitleContent) -> RGBA {
        if GameDialogue.matches(title) { return GameDialogue.color(for: id) }
        let palette = CaptionSpeakerStyle.palette
        return palette[max(0, id) % palette.count]
    }

    func assignment(_ id: Int?, for clip: Clip) -> CaptionStyle? {
        guard var title = clip.title, !title.words.isEmpty, clip.graphic == nil else { return nil }
        var style = CaptionStyle(title: title, verticalPosition: clip.transform.y)
        if let id {
            guard (0..<64).contains(id) else { return nil }
            // A plain preset's white face says nothing about a new dialogue outline.
            let useExisting = !GameDialogue.matches(title) || voices[id]?.hasDialogue == true
            let color = (useExisting ? voices[id]?.color : nil) ?? Self.defaultColor(id, for: title)
            style.speakerStyles = [GameDialogue.matches(title)
                ? GameDialogue.speakerStyle(id, ink: color) : CaptionSpeakerStyle(speaker: id, color: color)]
        } else if GameDialogue.matches(title) {
            GameDialogue.apply(GameDialogue.color(for: nil), to: &title)
            style.title = title
        } else if let old = GameDialogue.primary(in: title), (0..<64).contains(old),
                  title.color == Self.defaultColor(old, for: title) {
            style.title.color = .white
        }
        return style
    }

    static func apply(_ color: RGBA, to title: inout TitleContent) {
        if GameDialogue.matches(title) { GameDialogue.apply(color, to: &title) }
        else { title.color = color }
    }

    /// A single pass preserves word timing, tracking, mixed lines' other IDs,
    /// title media names and every individual font, position and animation.
    func apply(id: Int, name: String, color: RGBA?, to project: inout Project) throws {
        guard let voice = voices[id], project.id == scope.projectID, project.focusedSequence == scope.sequence,
              let t = project.tracks.firstIndex(where: { $0.id == scope.track.id }),
              !scope.track.locked, project.tracks[t] == scope.track else { throw EditError.noSuchTrack }
        if let color {
            guard voice.count > 0, color.alpha == 1,
                  [color.red, color.green, color.blue].allSatisfy({ (0...1).contains($0) }) else {
                throw EditError.outOfRange
            }
            let style = CaptionStyle(speakerStyles: [CaptionSpeakerStyle(speaker: id, color: color)])
            let chosen = style.look(for: id).title.color
            for i in scope.track.clips.indices {
                let clip = scope.track.clips[i]
                guard clip.graphic == nil, var title = clip.title, GameDialogue.primary(in: title) == id else { continue }
                Self.apply(chosen, to: &title)
                project.tracks[t].clips[i].title = title
            }
        }
        try aliases.replacing(id, with: name.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

extension EditorModel {
    @MainActor
    func dialogueSpeakers(_ scope: DialogueSpeakers.Scope) async throws -> DialogueSpeakers {
        let folder = store.folder(scope.projectID)
        let job = Task.detached(priority: .userInitiated) {
            try DialogueSpeakers(scope: scope, folder: folder)
        }
        return try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
    }

    func changeDialogueSpeaker(_ id: Int, name: String, color: RGBA?, in list: DialogueSpeakers) -> Bool {
        guard !isGone, !isDragging, !captionProgress.isRunning, saveConflict == nil else { return false }
        player.pause()
        return edit("Speaker colour") { try list.apply(id: id, name: name, color: color, to: &$0) }
    }
}

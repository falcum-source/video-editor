import EditorCore
import Foundation

/// Core indexes waveforms by media ID. Two cuts from the same recording can
/// play different streams, so give each distinct choice its own temporary
/// media ID in an analysis copy. Only the music track ever leaves this copy.
struct DuckingInput: Sendable {
    struct Route: Hashable, Sendable {
        let mediaID: UUID
        let streams: [Int]
    }

    private let analysis: Project
    private let dialogue: UUID
    private let musicIndex: Int
    let routes: [Route: UUID]

    init(_ project: Project, dialogue: UUID, music: UUID) throws {
        guard dialogue != music, let d = project.tracks.firstIndex(where: { $0.id == dialogue }),
              let m = project.tracks.firstIndex(where: { $0.id == music && $0.kind == .audio }) else {
            throw EditError.noSuchTrack
        }
        guard !project.tracks[m].locked else { throw EditError.trackLocked }
        var copy = project
        var keys: [Route: UUID] = [:]
        let track = project.tracks[d]
        if !project.mixPaths(for: track).isEmpty {
            for (index, clip) in track.clips.enumerated() {
                guard clip.isEnabled, !clip.muted, project.playsOwnSound(clip) else { continue }
                let route = Route(mediaID: clip.mediaID, streams: project.audioStreams(of: clip))
                guard !route.streams.isEmpty, var item = project.mediaItem(clip.mediaID) else { throw EditError.noSound }
                if keys[route] == nil {
                    item.id = UUID()
                    copy.media.append(item)
                    keys[route] = item.id
                }
                if let id = keys[route] { copy.tracks[d].clips[index].mediaID = id }
            }
        }
        self.dialogue = dialogue
        musicIndex = m
        analysis = copy
        routes = keys
    }

    func duck(_ waves: [UUID: Waveform], settings: DuckingSettings) throws -> Track? {
        guard routes.values.allSatisfy({ waves[$0]?.isEmpty == false }) else { throw EditError.noSound }
        guard !routes.isEmpty else { return nil }
        var copy = analysis
        let music = copy.tracks[musicIndex]
        let regions = try copy.autoDuck(dialogueTrack: dialogue, musicTrack: music.id, waveforms: waves,
                                        settings: settings)
        guard !regions.isEmpty else { return nil }
        var result = copy.tracks[musicIndex]
        for i in music.clips.indices where !music.clips[i].isEnabled || music.clips[i].muted {
            result.clips[i] = music.clips[i]
        }
        return result
    }
}
